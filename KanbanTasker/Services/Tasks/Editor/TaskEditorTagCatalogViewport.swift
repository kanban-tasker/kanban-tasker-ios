import Foundation
import Observation

/// An editor draft is independent of both discovery membership and read ownership.
@MainActor
@Observable
final class EditorTagEditDraft {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private enum CreateWritePhase { case inFlight, unknown, confirmed(Int) }
    private struct CreateWrite {
        let token: UUID
        let context: String
        let selection: UUID
        let request: TaskTag
        var phase: CreateWritePhase
    }
    private var createWrite: CreateWrite?
    private(set) var selected: TaskTag?
    private(set) var tagID = 0
    private(set) var name = ""
    private(set) var colorHex = "#0C66E4"
    private(set) var selectionIdentity = UUID()
    private(set) var intentIdentity = UUID()
    private(set) var deletionReceiptIdentity: UUID?
    var isDirty: Bool { !EditorTagDraftNames.same(name, selected?.name ?? "") || colorHex != (selected?.colorHex ?? "#0C66E4") }

    func canSave(in context: String?) -> Bool {
        guard let write = createWrite else { return true }
        guard context == write.context, selectionIdentity == write.selection else { return false }
        if case .confirmed(let id) = write.phase { return tagID == id }
        return false
    }

    func writeAdmissionMessage(in context: String?) -> String? {
        guard let write = createWrite else { return nil }
        if context != write.context { return "This draft belongs to its original workspace. Return there to reconcile it." }
        if selectionIdentity != write.selection { return "An earlier create on this draft still owns its receipt. Reconcile it before starting another tag." }
        switch write.phase {
        case .inFlight: return "The original tag create is awaiting confirmation."
        case .unknown: return "The tag create was not confirmed. Refresh its original workspace to reconcile it; it will not be created again automatically."
        case .confirmed: return nil
        }
    }

    fileprivate func beginCreateWrite(context: String, request: TaskTag) -> UUID? {
        guard createWrite == nil else { return nil }
        let token = UUID()
        createWrite = CreateWrite(token: token, context: context, selection: selectionIdentity, request: request, phase: .inFlight)
        return token
    }

    fileprivate func finishCreateWrite(_ token: UUID, saved: TaskTag?) {
        guard var write = createWrite, write.token == token else { return }
        if saved != nil, selectionIdentity != write.selection {
            // A deliberately replaced draft did not submit this request. Its
            // receipt resolves the old slot without adopting the old tag ID.
            createWrite = nil; return
        }
        if let saved { write.phase = .confirmed(saved.id) }
        else { write.phase = .unknown }
        createWrite = write
        if let saved { acknowledgeIdentity(saved.id, selection: write.selection) }
    }

    fileprivate var unresolvedCreate: (token: UUID, context: String, request: TaskTag)? {
        guard let write = createWrite, case .unknown = write.phase else { return nil }
        return (write.token, write.context, write.request)
    }

    func choose(_ tag: TaskTag?) {
        // A deliberate new selection may retire a resolved receipt, but can
        // never erase an in-flight or unknown original create.
        if let write = createWrite, case .confirmed = write.phase { createWrite = nil }
        selectionIdentity = UUID(); intentIdentity = UUID(); deletionReceiptIdentity = nil
        selected = tag; tagID = tag?.id ?? 0
        name = tag?.name ?? ""; colorHex = tag?.colorHex ?? "#0C66E4"
    }

    func updateName(_ value: String) { if !EditorTagDraftNames.same(name, value) { name = value; intentIdentity = UUID() } }
    func updateColor(_ value: String) { if colorHex != value { colorHex = value; intentIdentity = UUID() } }
    func clearProtectedMetadata() { selected = nil }

    func reconcile(_ tag: TaskTag) {
        guard tagID == tag.id else { return }
        let dirty = isDirty
        selected = tag
        if !dirty { name = tag.name; colorHex = tag.colorHex }
    }

    func acknowledge(_ tag: TaskTag, selection: UUID, intent: UUID) {
        guard selectionIdentity == selection else { return }
        selected = tag; tagID = tag.id
        if intentIdentity == intent { name = tag.name; colorHex = tag.colorHex }
    }

    func retireIdentity(_ id: Int, selection: UUID, intent: UUID? = nil) {
        guard tagID == id, selectionIdentity == selection else { return }
        if intent == intentIdentity { choose(nil); deletionReceiptIdentity = intent }
        else { selected = nil; tagID = 0; selectionIdentity = UUID() }
    }

    func acknowledgeIdentity(_ id: Int, selection: UUID) {
        guard selectionIdentity == selection else { return }
        tagID = id
    }

    func discardChanges() { if let selected { name = selected.name; colorHex = selected.colorHex; intentIdentity = UUID() } }
    var request: TaskTag {
        TaskTag(id: tagID, workspaceId: nil, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            normalizedName: nil, colorHex: ColorParser.normalizedHex(colorHex), createdAt: nil, updatedAt: nil)
    }
}

/// Color metadata is owned by actual visible rows, not the workspace snapshot.
/// One flight batches raw names; finite admission overflow leaves labels intact
/// with neutral colors, never a fabricated authority denial or catalog fallback.
@MainActor
@Observable
final class VisibleTagMetadataCoordinator {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    static let registrationLimit = 300
    static let workspaceLimit = 4
    static let namesPerWorkspaceLimit = 300
    private struct Registration { let workspace: Int; let names: [String] }
    private struct Metadata { let tag: TaskTag? }
    private var cache: [Int: [Data: Metadata]] = [:]
    private(set) var deniedWorkspaces: Set<Int> = []
    @ObservationIgnored private var suspendedWorkspaces: Set<Int> = []
    @ObservationIgnored private var failureOrder: [Int] = []
    @ObservationIgnored private var registrations: [UUID: Registration] = [:]
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private var attempted: [Int: Set<Data>] = [:]
    @ObservationIgnored private var context: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var api: (any TaskEditorTagCatalogAPIProviding)?
    @ObservationIgnored private var ensureOwner: (() throws -> Void)?
    @ObservationIgnored private var flight: Task<Void, Never>?
    @ObservationIgnored private var flightID: UUID?

    var registrationCount: Int { registrations.count }
    var retainedMetadataCount: Int { cache.values.reduce(0) { $0 + $1.count } }
    var retainedWorkspaceCount: Int { cache.count }

    func configure(api: any TaskEditorTagCatalogAPIProviding, ownerIdentity: String, ensureOwner: @escaping () throws -> Void) {
        if context != ownerIdentity { close(); context = ownerIdentity }
        self.api = api; self.ensureOwner = ensureOwner
    }

    func close() {
        generation = UUID(); flight?.cancel(); flight = nil; flightID = nil
        context = nil; api = nil; ensureOwner = nil
        registrations = [:]; order = []; cache = [:]; attempted = [:]; deniedWorkspaces = []; suspendedWorkspaces = []; failureOrder = []
    }

    @discardableResult
    func register(_ id: UUID, workspace: Int, names: [String]) -> Bool {
        guard context != nil, workspace > 0, !names.isEmpty,
              EditorTagDraftNames.serialize(names).utf16.count <= 2000 else {
            unregister(id); return false
        }
        guard registrations[id] != nil || registrations.count < Self.registrationLimit else { return false }
        if registrations[id] == nil { order.append(id) }
        registrations[id] = Registration(workspace: workspace, names: names)
        schedule(); return true
    }

    func unregister(_ id: UUID) {
        registrations.removeValue(forKey: id); order.removeAll { $0 == id }
        schedule()
    }

    func metadata(workspace: Int, rawName: String) -> TaskTag? {
        guard context != nil, let ensureOwner, !deniedWorkspaces.contains(workspace) else { return nil }
        do { try ensureOwner() } catch { return nil }
        return cache[workspace]?[Data(rawName.utf8)]?.tag
    }

    func invalidate(workspace: Int) {
        generation = UUID(); flight?.cancel(); flight = nil; flightID = nil
        cache.removeValue(forKey: workspace)
        // Cancellation also retires unresolved names in other partitions.
        // Accepted cache entries prevent repeats; suspended/denied partitions
        // remain blocked until their own explicit invalidation.
        attempted = [:]
        deniedWorkspaces.remove(workspace); suspendedWorkspaces.remove(workspace)
        failureOrder.removeAll { $0 == workspace }; schedule()
    }

    /// Also used by deterministic source tests to await the same coalesced work.
    func flush() async { await flight?.value }

    private func schedule() {
        guard flight == nil, context != nil else { return }
        let token = generation, id = UUID(); flightID = id
        flight = Task { [weak self] in
            // Rows enter visibility together. This finite turn collects them
            // before taking the first bounded raw-name snapshot.
            do { try await Task.sleep(nanoseconds: 20_000_000) } catch { return }
            guard let self, self.generation == token else { return }
            await self.drain(owner: token)
            if self.flightID == id { self.flight = nil; self.flightID = nil }
        }
    }

    private func admittedNames() -> [(Int, [String])] {
        var workspaces: [Int] = [], names: [Int: [String]] = [:], seen: [Int: Set<Data>] = [:]
        for id in order {
            guard let row = registrations[id] else { continue }
            if names[row.workspace] == nil {
                guard workspaces.count < Self.workspaceLimit else { continue }
                workspaces.append(row.workspace); names[row.workspace] = []; seen[row.workspace] = []
            }
            for name in row.names {
                let key = Data(name.utf8)
                guard names[row.workspace, default: []].count < Self.namesPerWorkspaceLimit,
                      seen[row.workspace, default: []].insert(key).inserted else { continue }
                names[row.workspace, default: []].append(name)
            }
        }
        return workspaces.map { ($0, names[$0] ?? []) }
    }

    private func nextBatch() -> (Int, String)? {
        let admitted = admittedNames(), workspaces = Set(admitted.map { $0.0 })
        cache = cache.filter { workspaces.contains($0.key) }
        attempted = attempted.filter { workspaces.contains($0.key) }
        for (workspace, names) in admitted where !deniedWorkspaces.contains(workspace) && !suspendedWorkspaces.contains(workspace) {
            let keys = Set(names.map { Data($0.utf8) })
            cache[workspace] = (cache[workspace] ?? [:]).filter { keys.contains($0.key) }
            attempted[workspace] = (attempted[workspace] ?? []).intersection(keys)
            var batch: [String] = []
            for name in names where cache[workspace]?[Data(name.utf8)] == nil && !(attempted[workspace]?.contains(Data(name.utf8)) ?? false) {
                guard let appended = EditorTagDraftNames.appending(name, to: batch) else { break }
                batch = appended
            }
            if !batch.isEmpty { return (workspace, EditorTagDraftNames.serialize(batch)) }
        }
        return nil
    }

    private func drain(owner: UUID) async {
        guard let api, let ensureOwner else { return }
        while generation == owner, !Task.isCancelled, let (workspace, text) = nextBatch() {
            let keys = Set(EditorTagDraftNames.distinctInput(text).map { Data($0.utf8) })
            attempted[workspace, default: []].formUnion(keys)
            do {
                try ensureOwner(); try Task.checkCancellation()
                let result = try await api.getEditorTagSelection(workspaceID: workspace, tags: text)
                try ensureOwner(); try Task.checkCancellation()
                guard generation == owner else { return }
                try EditorTagCatalogValidation.validateSelection(result, workspaceID: workspace, input: text)
                let current = Set(admittedNames().first(where: { $0.0 == workspace })?.1.map { Data($0.utf8) } ?? [])
                for item in result.items where current.contains(Data(item.name.utf8)) {
                    cache[workspace, default: [:]][Data(item.name.utf8)] = Metadata(tag: item.selected)
                }
            } catch {
                guard generation == owner, !Task.isCancelled else { return }
                do { try ensureOwner() } catch { close(); return }
                suspendedWorkspaces.insert(workspace)
                if !failureOrder.contains(workspace) { failureOrder.append(workspace) }
                if failureOrder.count > Self.workspaceLimit {
                    let retired = failureOrder.removeFirst()
                    suspendedWorkspaces.remove(retired); deniedWorkspaces.remove(retired)
                }
                if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true {
                    cache.removeValue(forKey: workspace); deniedWorkspaces.insert(workspace)
                }
                // A failed/429 batch is not automatically replayed on row
                // layout changes. Explicit refresh/receipt invalidates it.
            }
        }
    }
}

@MainActor
@Observable
final class TaskEditorTagCatalogViewport {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    let picker = EditorCatalogChoices<TaskTag>()
    let catalog = EditorCatalogChoices<TaskTag>()
    let editor = EditorTagEditDraft()
    private(set) var workspaceID = 0
    private(set) var hasLostAuthority = false
    private(set) var isWriting = false
    private(set) var requiresWriteRefresh = false
    private(set) var errorMessage: String?
    private(set) var selectedNames = ""
    private(set) var selection: EditorTagSelection?
    @ObservationIgnored private var api: (any TaskEditorTagCatalogAPIProviding)?
    // Views gate all catalog reads on this identity. Initial configuration and
    // retirement must invalidate that gate even before a window is observed.
    private var context: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var selectedGeneration = UUID()
    @ObservationIgnored private var pickerReadIdentity = UUID()
    @ObservationIgnored private var catalogReadIdentity = UUID()
    @ObservationIgnored private var unconfirmedAuthority = false
    @ObservationIgnored private var confirmedMissingID: Int?
    @ObservationIgnored private var didMutate: (() -> Void)?
    @ObservationIgnored private var selectedNameError: String?
    @ObservationIgnored private var mutationError: String?
    @ObservationIgnored private var writeIdentity: UUID?
    @ObservationIgnored private var mutationReadEpoch = UUID()
    @ObservationIgnored private var selectionReadIdentity = UUID()

    var ownerIdentity: UUID { generation }
    var contextIdentity: String? { context }
    var canWrite: Bool { owns(generation) && !isWriting && !requiresWriteRefresh }
    var pickerSelectionIsCurrent: Bool {
        picker.window?.collectionVersion != nil && picker.window?.collectionVersion == selection?.collectionVersion
    }
    func owns(_ owner: UUID) -> Bool { generation == owner && context != nil && !hasLostAuthority }

    func close() {
        generation = UUID(); selectedGeneration = UUID(); pickerReadIdentity = UUID(); catalogReadIdentity = UUID(); context = nil; api = nil; didMutate = nil
        picker.close(); catalog.close(); editor.choose(nil)
        workspaceID = 0; selectedNames = ""; selection = nil
        hasLostAuthority = false; isWriting = false; requiresWriteRefresh = false; errorMessage = nil; unconfirmedAuthority = false
        confirmedMissingID = nil
        selectedNameError = nil; mutationError = nil
        writeIdentity = nil
        mutationReadEpoch = UUID()
        selectionReadIdentity = UUID()
    }

    func configure(api: any TaskEditorTagCatalogAPIProviding, workspaceID: Int, ownerIdentity: String,
                   initialNames: String, didMutate: @escaping () -> Void) {
        let next = "\(ownerIdentity):\(workspaceID)"
        if context != next { close(); context = next; selectedNames = initialNames }
        else if hasLostAuthority {
            generation = UUID(); selectedGeneration = UUID(); hasLostAuthority = false; unconfirmedAuthority = false
        }
        self.api = api; self.workspaceID = workspaceID; self.didMutate = didMutate
    }

    func metadata(forRawName name: String) -> TaskTag? {
        guard !hasLostAuthority else { return nil }
        return selection?.items.first(where: { EditorTagDraftNames.same($0.name, name) })?.selected
    }

    func selectedRawNames(for tagID: Int) -> [String] {
        selection?.items.filter { $0.selected?.id == tagID }.map(\.name) ?? []
    }

    func synchronizeDraftNames(_ names: [String]) async {
        // The view echoes its initial draft when this context becomes observable.
        // Do not supersede the opening metadata read (or rewrite raw stored tags)
        // unless the user actually changed the selection. Explicit refresh remains
        // separate so retries and authority reconciliation are never suppressed.
        // Accept both exact draft echoes and the parsed initial representation;
        // backend name identity uses raw UTF-8, not Swift canonical equality.
        guard !EditorTagDraftNames.same(EditorTagDraftNames.serialize(names), selectedNames),
              names.map({ Data($0.utf8) }) != EditorTagDraftNames.distinctInput(selectedNames).map({ Data($0.utf8) }) else { return }
        _ = await updateSelectedNames(names)
    }

    @discardableResult
    func updateSelectedNames(_ names: [String]) async -> Bool {
        selectedNames = EditorTagDraftNames.serialize(names)
        selectedGeneration = UUID()
        return await refreshSelection()
    }

    @discardableResult
    func refreshSelection() async -> Bool {
        guard let api, workspaceID > 0, !hasLostAuthority else { return false }
        let owner = generation, draft = selectedGeneration, text = selectedNames, workspace = workspaceID, epoch = mutationReadEpoch
        let read = UUID(); selectionReadIdentity = read
        do {
            let result = try await api.getEditorTagSelection(workspaceID: workspace, tags: text)
            guard owns(owner), selectedGeneration == draft, selectionReadIdentity == read else { return false }
            try EditorTagCatalogValidation.validateSelection(result, workspaceID: workspace, input: text)
            selection = result; selectedNameError = nil; synchronizeFailures(); return true
        } catch is CancellationError { return false }
        catch {
            guard generation == owner, mutationReadEpoch == epoch else { return false }
            retireIfDenied(error)
            if selectedGeneration == draft, selectionReadIdentity == read { selectedNameError = APIError.userFacingMessage(for: error); synchronizeFailures() }
            return false
        }
    }

    @discardableResult
    func refresh() async -> Bool {
        let owner = generation, epoch = mutationReadEpoch
        let selected = await refreshSelection()
        guard owns(owner), mutationReadEpoch == epoch else { return false }
        var loaded = selected
        if picker.window != nil { loaded = await loadPicker(query: picker.query, force: true) && loaded }
        guard owns(owner), mutationReadEpoch == epoch else { return false }
        if catalog.window != nil { loaded = await loadCatalog(query: catalog.query, force: true) && loaded }
        if loaded, owns(owner), mutationReadEpoch == epoch { requiresWriteRefresh = false; mutationError = nil; synchronizeFailures() }
        return loaded && owns(owner) && mutationReadEpoch == epoch
    }

    @discardableResult
    func loadPicker(query: String, force: Bool = false) async -> Bool {
        let owner = generation, read = UUID()
        pickerReadIdentity = read
        for attempt in 0..<2 {
            let loaded = await loadChoices(picker, query: query, selectedID: nil, force: force || attempt > 0)
            guard owns(owner), pickerReadIdentity == read, loaded else { return false }
            let selected = await refreshSelection()
            guard owns(owner), pickerReadIdentity == read, selected else { return false }
            if pickerSelectionIsCurrent { return true }
        }
        selectedNameError = "Tags changed while loading. Refresh workspace options."
        synchronizeFailures(); return false
    }

    @discardableResult
    func loadCatalog(query: String, force: Bool = false) async -> Bool {
        let owner = generation, read = UUID()
        catalogReadIdentity = read
        let result = await loadChoices(catalog, query: query, selectedID: editor.tagID > 0 ? editor.tagID : nil, force: force)
        guard owns(owner), catalogReadIdentity == read else { return false }
        if let selected = catalog.selected { editor.reconcile(selected) }
        if let missing = confirmedMissingID, editor.tagID == missing {
            editor.retireIdentity(missing, selection: editor.selectionIdentity); catalog.choose(nil)
        }
        confirmedMissingID = nil
        return result
    }

    func continuePicker(previous: Bool) async {
        guard let window = picker.window else { return }
        let owner = generation, query = picker.query, read = pickerReadIdentity
        if previous { await window.loadPrevious() } else { await window.loadNext() }
        guard owns(owner), picker.window === window, pickerReadIdentity == read, EditorTagDraftNames.same(picker.query, query) else { return }
        synchronizeFailures()
        guard !hasLostAuthority else { return }
        let selected = await refreshSelection()
        guard owns(owner), picker.window === window, pickerReadIdentity == read,
              EditorTagDraftNames.same(picker.query, query) else { return }
        if selected, !pickerSelectionIsCurrent { _ = await loadPicker(query: query, force: true) }
    }

    func continueCatalog(previous: Bool) async {
        guard let window = catalog.window else { return }
        let owner = generation
        if previous { await window.loadPrevious() } else { await window.loadNext() }
        if owns(owner), catalog.window === window { synchronizeFailures() }
    }

    func selectForEditing(_ tag: TaskTag?) { catalog.choose(tag); editor.choose(tag) }

    @discardableResult
    func saveDraft(_ draft: EditorTagEditDraft) async -> TaskTag? {
        guard let scope = context, canWrite, draft.canSave(in: scope) else { return nil }
        let selection = draft.selectionIdentity, intent = draft.intentIdentity, owner = generation, request = draft.request
        guard !request.name.isEmpty else { return nil }
        let create = request.id == 0 ? draft.beginCreateWrite(context: scope, request: request) : nil
        if request.id == 0, create == nil { return nil }
        let saved = await save(request)
        if let create { draft.finishCreateWrite(create, saved: saved) }
        guard let saved else { return nil }
        guard owns(owner) else { draft.acknowledgeIdentity(saved.id, selection: selection); return saved }
        draft.acknowledge(saved, selection: selection, intent: intent)
        if draft === editor, draft.selectionIdentity == selection { catalog.choose(saved) }
        return saved
    }

    /// Explicit read-only recovery of an unknown create in its original scope.
    /// A missing selection cannot prove a write did not commit and never admits a replay.
    func reconcileDraftWrite(_ draft: EditorTagEditDraft) async -> Bool {
        guard let pending = draft.unresolvedCreate else { return draft.canSave(in: context) }
        guard let api, owns(generation), context == pending.context else { return false }
        let owner = generation, workspace = workspaceID
        let text = EditorTagDraftNames.serialize([pending.request.name])
        do {
            let result = try await api.getEditorTagSelection(workspaceID: workspace, tags: text)
            guard owns(owner), context == pending.context, draft.unresolvedCreate?.token == pending.token else { return false }
            try Task.checkCancellation()
            try EditorTagCatalogValidation.validateSelection(result, workspaceID: workspace, input: text)
            guard let saved = result.items.first(where: { EditorTagDraftNames.same($0.name, pending.request.name) })?.selected else { return false }
            draft.finishCreateWrite(pending.token, saved: saved)
            return draft.canSave(in: context)
        } catch {
            guard owns(owner), context == pending.context, draft.unresolvedCreate?.token == pending.token else { return false }
            retireIfDenied(error)
            return false
        }
    }

    @discardableResult
    func save(_ tag: TaskTag) async -> TaskTag? {
        guard let api, canWrite, !tag.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let owner = generation, workspace = workspaceID
        let write = UUID(); writeIdentity = write
        isWriting = true; errorMessage = nil
        defer { if writeIdentity == write { isWriting = false; writeIdentity = nil } }
        do {
            let saved = try await api.saveEditorTag(tag, workspaceID: workspace)
            // A confirmed write is never replayed because its subsequent read
            // failed or its presentation was replaced while awaiting the receipt.
            guard owns(owner) else { return saved }
            invalidateReceiptReads()
            picker.window?.invalidateAcknowledgedCatalogRead()
            catalog.window?.invalidateAcknowledgedCatalogRead()
            _ = picker.window?.retireAcknowledgedItem(tag.id)
            _ = catalog.window?.retireAcknowledgedItem(tag.id)
            didMutate?()
            _ = await refresh()
            return saved
        } catch {
            guard generation == owner else { return nil }
            requiresWriteRefresh = true
            retireIfDenied(error)
            mutationError = "The tag save could not be confirmed. Refresh before retrying; your draft is preserved."
            synchronizeFailures()
            return nil
        }
    }

    @discardableResult
    func delete(_ draft: EditorTagEditDraft) async -> Bool {
        guard let api, canWrite, draft.tagID > 0 else { return false }
        let owner = generation, workspace = workspaceID, id = draft.tagID
        let write = UUID(); writeIdentity = write
        let selection = draft.selectionIdentity, intent = draft.intentIdentity
        isWriting = true; errorMessage = nil
        defer { if writeIdentity == write { isWriting = false; writeIdentity = nil } }
        do {
            try await api.deleteEditorTag(tagID: id, workspaceID: workspace)
            guard owns(owner) else { return true }
            invalidateReceiptReads()
            draft.retireIdentity(id, selection: selection, intent: intent)
            if draft === editor, catalog.selected?.id == id { catalog.choose(nil) }
            picker.window?.retireAcknowledgedCatalogItem(id)
            catalog.window?.retireAcknowledgedCatalogItem(id)
            didMutate?()
            _ = await refresh()
            return true
        } catch {
            guard generation == owner else { return false }
            requiresWriteRefresh = true
            retireIfDenied(error)
            mutationError = "The tag deletion could not be confirmed. Refresh before retrying; your draft is preserved."
            synchronizeFailures()
            return false
        }
    }

    private func loadChoices(_ choices: EditorCatalogChoices<TaskTag>, query: String, selectedID: Int?, force: Bool) async -> Bool {
        guard let api, workspaceID > 0, !hasLostAuthority else { return false }
        // String equality normalizes canonically equivalent Unicode. The
        // provider owns this query and can distinguish its exact raw bytes.
        if choices.window != nil, !EditorTagDraftNames.same(choices.query, query) {
            let selected = choices.selected
            choices.close(); choices.choose(selected)
        }
        let owner = generation, workspace = workspaceID
        let selectionRead = catalogReadIdentity
        let result = await choices.load(query: query, selectedID: selectedID, force: force, read: { [weak self, weak choices] search, page in
            guard let self, let choices, let window = choices.window else { throw CancellationError() }
            return try await self.readPage(api: api, workspace: workspace, owner: owner, query: search, page: page,
                isCurrent: { choices.window === window && EditorTagDraftNames.same(choices.query, search) })
        }, resolve: { [weak self, weak choices] id in
            guard let self, let choices, let window = choices.window else { throw CancellationError() }
            let rawQuery = choices.query
            let page = try await self.readPage(api: api, workspace: workspace, owner: owner, query: "",
                page: BoardPageRequest(pageSize: 1, anchorID: id), selectedLookupRead: selectionRead,
                isCurrent: { self.catalogReadIdentity == selectionRead && choices.window === window
                    && EditorTagDraftNames.same(choices.query, rawQuery) })
            guard let selected = page.items.first, selected.id == id else { throw APIError.requestFailed(502, "The selected tag is unavailable.") }
            return selected
        })
        guard generation == owner else { return false }
        synchronizeFailures(); return result && !hasLostAuthority
    }

    private func readPage(api: any TaskEditorTagCatalogAPIProviding, workspace: Int, owner: UUID,
                          query: String, page: BoardPageRequest, selectedLookupRead: UUID? = nil,
                          isCurrent: () -> Bool) async throws -> CollectionPageResponse<TaskTag> {
        guard owns(owner), isCurrent() else { throw CancellationError() }
        let epoch = mutationReadEpoch
        do {
            let result = try await api.getEditorTagPage(workspaceID: workspace, query: query, page: page)
            guard owns(owner), mutationReadEpoch == epoch, isCurrent() else { throw CancellationError() }
            try EditorTagCatalogValidation.validatePage(result, workspaceID: workspace, request: page)
            return result
        } catch {
            guard owns(owner), mutationReadEpoch == epoch, isCurrent() else { throw CancellationError() }
            if (error as? APIError)?.statusCode == 404, page.anchorID != nil || page.beforeID != nil {
                do {
                    let request = BoardPageRequest(pageSize: 1)
                    let proof = try await api.getEditorTagPage(workspaceID: workspace, query: query, page: request)
                    guard owns(owner), mutationReadEpoch == epoch, isCurrent() else { throw CancellationError() }
                    try EditorTagCatalogValidation.validatePage(proof, workspaceID: workspace, request: request)
                    if selectedLookupRead == catalogReadIdentity { confirmedMissingID = page.anchorID }
                } catch {
                    guard generation == owner, mutationReadEpoch == epoch, isCurrent() else { throw CancellationError() }
                    unconfirmedAuthority = true; throw error
                }
            } else { retireIfDenied(error) }
            throw error
        }
    }

    private func invalidateReceiptReads() {
        mutationReadEpoch = UUID()
        selectionReadIdentity = UUID()
        selectedGeneration = UUID(); pickerReadIdentity = UUID(); catalogReadIdentity = UUID()
        confirmedMissingID = nil; selection = nil; selectedNameError = nil
        // Keep independent choices, but prevent a held point resolve from
        // acknowledging its pre-receipt scalar into either current draft.
        picker.choose(picker.selected)
        catalog.choose(catalog.selected)
    }

    func synchronizeFailures() {
        if unconfirmedAuthority || picker.window?.authorityDenied == true || catalog.window?.authorityDenied == true {
            retireAuthority()
        } else {
            let pickerError = picker.errorMessage ?? picker.window?.errorMessage
            let catalogError = catalog.errorMessage ?? catalog.window?.errorMessage
            errorMessage = mutationError ?? selectedNameError ?? pickerError ?? catalogError
        }
    }

    func retireAuthority() {
        hasLostAuthority = true; unconfirmedAuthority = true
        picker.close(); catalog.close(); selection = nil; editor.clearProtectedMetadata()
        errorMessage = "Tag access could not be confirmed. Your draft is preserved. Retry workspace options."
    }

    private func retireIfDenied(_ error: any Error) {
        if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403, 404].contains($0) }) == true { retireAuthority() }
    }
}
