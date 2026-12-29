import Foundation
import Observation

@MainActor
private final class MyPlateChoiceAuthorityFence { var unconfirmed = false }

@MainActor
@Observable
final class MyPlateBoardChoices {
    // Keep teardown off the early-iOS-26 isolated-deinit runtime path (swift#88036).
    // Cancellation and authority retirement remain explicit lifecycle operations.
    nonisolated deinit {}
    private(set) var window: AgendaItemWindow<MyPlateBoardChoice>?
    private(set) var selected: MyPlateBoardChoice?
    private(set) var errorMessage: String?
    @ObservationIgnored private var owner: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var selectionGeneration = UUID()
    @ObservationIgnored private var authorityFence = MyPlateChoiceAuthorityFence()

    func close() {
        generation = UUID(); selectionGeneration = UUID(); owner = nil
        window?.close(); window = nil; selected = nil
        errorMessage = nil; authorityFence = MyPlateChoiceAuthorityFence()
    }

    func load(api: any MyPlatePagingAPIProviding, query: MyPlatePageQuery, accountIdentity: String,
              selectedID: Int, retainedSelection: MyPlateBoardChoice?, force: Bool = false) async {
        guard !Task.isCancelled else { return }
        // A new selection is not pageable until its summary has pinned a version.
        guard query.collectionVersion?.isEmpty == false else {
            close()
            return
        }
        var choices = query
        choices.query = ""; choices.boardID = nil; choices.priority = ""; choices.includeArchived = false; choices.grouping = .due
        let identity = "\(accountIdentity):\(choices.selectionIdentity):\(choices.collectionVersion ?? "")"
        if force && authorityFence.unconfirmed { close() }
        if owner != identity {
            close(); owner = identity
            selected = retainedSelection?.id == selectedID ? retainedSelection : nil
            let pinned = choices
            let authority = authorityFence
            window = AgendaItemWindow(readPage: { page in
                try await Self.readPage(api: api, query: pinned, page: page, authority: authority)
            })
        }
        let captured = generation
        let selectedOwner = selectionGeneration
        guard let window else { return }
        if force || window.items.isEmpty, await window.refresh() { errorMessage = nil }
        guard generation == captured else { return }
        synchronizeFailures()
        guard !window.authorityDenied, !authorityFence.unconfirmed, selectionGeneration == selectedOwner else { return }
        if selectedID > 0, selected?.id != selectedID {
            if let row = window.items.first(where: { $0.id == selectedID }) { selected = row }
            else {
                do {
                    let page = try await Self.readPage(api: api, query: choices,
                        page: BoardPageRequest(anchorID: selectedID), authority: authorityFence)
                    guard generation == captured, selectionGeneration == selectedOwner else { return }
                    selected = page.items.first(where: { $0.id == selectedID })
                } catch {
                    guard generation == captured else { return }
                    if authorityFence.unconfirmed {
                        selected = nil; window.close(); owner = nil; errorMessage = APIError.userFacingMessage(for: error)
                        return
                    }
                    guard selectionGeneration == selectedOwner || error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403].contains($0) }) == true else { return }
                    if error is AuthError || (error as? APIError)?.statusCode.map({ [401, 402, 403].contains($0) }) == true {
                        selected = nil; window.close(); owner = nil
                    } else if (error as? APIError)?.statusCode == 404 {
                        selected = nil
                    }
                    errorMessage = APIError.userFacingMessage(for: error)
                }
            }
        }
    }

    func choose(_ row: MyPlateBoardChoice?) { selectionGeneration = UUID(); selected = row }

    func synchronizeFailures() {
        if window?.authorityDenied == true || authorityFence.unconfirmed {
            selected = nil
            errorMessage = window?.errorMessage
            if authorityFence.unconfirmed { window?.close() }
        }
    }

    private static func readPage(api: any MyPlatePagingAPIProviding, query: MyPlatePageQuery,
                                  page: BoardPageRequest, authority: MyPlateChoiceAuthorityFence) async throws -> CollectionPageResponse<MyPlateBoardChoice> {
        do { return try await api.getMyPlateBoardChoicePage(query, page: page) }
        catch {
            if error is AuthError { authority.unconfirmed = true; throw error }
            let failure = error as? APIError
            guard failure?.statusCode == 404, failure?.problemCode == "paging_resource_not_found",
                  page.anchorID != nil || page.beforeID != nil else { throw error }
            do { _ = try await api.getMyPlateSummary(query) }
            catch { authority.unconfirmed = true; throw error }
            throw error
        }
    }
}
