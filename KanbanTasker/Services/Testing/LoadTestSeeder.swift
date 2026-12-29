import Foundation

private struct LoadTestAccountContext {
    let operationID: UUID
    let accountGeneration: UInt
    let api: any KanbanAPIProviding
    let workspaceId: Int
}

extension WorkspaceStore {
    static let loadTestBoardName = "Home Renovation"

    func seedLoadTestBoard() async {
        guard !isSeedingLoadTestData else { return }
        guard let workspaceId = try? requireSelectedWorkspaceId() else {
            loadTestSeedMessage = "Select a workspace before creating load test data."
            return
        }
        let operationID = UUID()
        let context = LoadTestAccountContext(
            operationID: operationID,
            accountGeneration: captureAccountOperationGeneration(),
            api: api,
            workspaceId: workspaceId
        )
        activeLoadTestSeedID = operationID
        isSeedingLoadTestData = true
        loadTestSeedMessage = "Creating realistic boards and tasks..."
        defer {
            if activeLoadTestSeedID == operationID {
                activeLoadTestSeedID = nil
                isSeedingLoadTestData = false
            }
        }
        await run { [self] in
            do {
                try ensureLoadTestContextIsCurrent(context)
                try await seedRealisticTags(context: context)

                var loadedBoards = try await context.api.getBoards(workspaceId: context.workspaceId)
                try ensureLoadTestContextIsCurrent(context)
                var firstBoardId = 0

                for spec in RealisticBoardSeedSpec.all {
                    try ensureLoadTestContextIsCurrent(context)
                    let board = if let existing = loadedBoards.first(where: { $0.name == spec.name }) {
                        existing
                    } else {
                        try await context.api.saveBoard(
                            Board(
                                id: 0,
                                name: spec.name,
                                notes: spec.notes,
                                description: spec.notes,
                                createdAt: nil,
                                archivedAt: nil,
                                tasks: nil
                            ),
                            workspaceId: context.workspaceId
                        )
                    }
                    try ensureLoadTestContextIsCurrent(context)

                    let columns = try await normalizeRealisticColumns(
                        boardId: board.id,
                        context: context
                    )
                    try await seedTasks(
                        for: board,
                        spec: spec,
                        columns: columns,
                        context: context
                    )
                    try ensureLoadTestContextIsCurrent(context)

                    if firstBoardId == 0 {
                        firstBoardId = board.id
                    }
                    loadedBoards = try await context.api.getBoards(workspaceId: context.workspaceId)
                    try ensureLoadTestContextIsCurrent(context)
                }

                try await loadWorkspace(forceBoardId: firstBoardId)
                try ensureLoadTestContextIsCurrent(context)
                loadTestSeedMessage = "Load test board ready."
            } catch {
                try ensureLoadTestContextIsCurrent(context)
                throw error
            }
        }

        guard !Task.isCancelled,
              isCurrentWorkspaceLoad(accountGeneration: context.accountGeneration),
              activeLoadTestSeedID == context.operationID else {
            return
        }
        if let errorMessage {
            loadTestSeedMessage = "Load test board could not be seeded. \(errorMessage)"
        } else if loadTestSeedMessage == "Creating realistic boards and tasks..." {
            loadTestSeedMessage = nil
        }
    }

    private func seedRealisticTags(context: LoadTestAccountContext) async throws {
        try ensureLoadTestContextIsCurrent(context)
        var existingTags = try await context.api.getTags(workspaceId: context.workspaceId)
        try ensureLoadTestContextIsCurrent(context)
        for tag in RealisticTagSeedSpec.all where !existingTags.contains(where: { $0.name.caseInsensitiveCompare(tag.name) == .orderedSame }) {
            let saved = try await context.api.saveTag(
                TaskTag(
                    id: 0,
                    workspaceId: context.workspaceId,
                    name: tag.name,
                    normalizedName: tag.name.lowercased(),
                    colorHex: tag.colorHex,
                    createdAt: nil,
                    updatedAt: nil
                ),
                workspaceId: context.workspaceId
            )
            try ensureLoadTestContextIsCurrent(context)
            existingTags.append(saved)
        }
    }

    private func normalizeRealisticColumns(
        boardId: Int,
        context: LoadTestAccountContext
    ) async throws -> [KanbanColumn] {
        let specs = RealisticColumnSeedSpec.standard
        try ensureLoadTestContextIsCurrent(context)
        let columnSession = try await ConfiguredColumnSeedSession(api: context.api,
            workspaceID: context.workspaceId, boardID: boardId)
        let existingColumns = columnSession.items.sorted {
            if $0.position == $1.position {
                return $0.id < $1.id
            }
            return $0.position < $1.position
        }
        try ensureLoadTestContextIsCurrent(context)

        var normalizedColumns: [KanbanColumn] = []
        for (index, spec) in specs.enumerated() {
            if existingColumns.indices.contains(index) {
                var column = existingColumns[index]
                column.columnName = spec.name
                column.position = index
                column.maxTaskLimit = 0
                column.colorHex = spec.colorHex
                column.isArchive = spec.isDone
                column.isCompleted = spec.isDone
                column.isFuture = false
                normalizedColumns.append(
                    try await columnSession.write(column)
                )
            } else {
                normalizedColumns.append(
                    try await columnSession.write(
                        KanbanColumn(
                            id: 0,
                            boardId: boardId,
                            columnName: spec.name,
                            position: index,
                            maxTaskLimit: 0,
                            width: nil,
                            colorHex: spec.colorHex,
                            isArchive: spec.isDone,
                            isCompleted: spec.isDone,
                            isFuture: false
                        )
                    )
                )
            }
            try ensureLoadTestContextIsCurrent(context)
        }

        for column in existingColumns.dropFirst(specs.count) {
            try ensureLoadTestContextIsCurrent(context)
            try await columnSession.remove(column.id)
            try ensureLoadTestContextIsCurrent(context)
        }

        let orderedIds = normalizedColumns.map(\.id)
        if orderedIds.count == specs.count {
            try await columnSession.order(orderedIds)
            try ensureLoadTestContextIsCurrent(context)
        }
        return columnSession.items.filter { column in
            specs.contains(where: { $0.name == column.columnName })
        }
    }

    private func seedTasks(
        for board: Board,
        spec: RealisticBoardSeedSpec,
        columns: [KanbanColumn],
        context: LoadTestAccountContext
    ) async throws {
        try ensureLoadTestContextIsCurrent(context)
        let currentTasks = try await context.api.getTasks(
            options: TaskSearchOptions(boardId: board.id, includeArchived: true),
            workspaceId: context.workspaceId
        )
        try ensureLoadTestContextIsCurrent(context)
        var existingTitles = Set(currentTasks.map(\.title))
        let columnsByName = Dictionary(uniqueKeysWithValues: columns.map { ($0.columnName, $0) })

        for columnSpec in RealisticColumnSeedSpec.standard {
            guard let column = columnsByName[columnSpec.name], let taskTemplates = spec.tasksByColumn[columnSpec.name] else { continue }
            for (index, template) in taskTemplates.enumerated() {
                try ensureLoadTestContextIsCurrent(context)
                guard !existingTitles.contains(template.title) else { continue }

                let dates = seedDates(boardIndex: spec.index, columnName: columnSpec.name, itemIndex: index)
                let priority = seedPriority(boardIndex: spec.index, columnIndex: column.position, itemIndex: index)
                let selectedTags = spec.tags(for: columnSpec.name, itemIndex: index)
                var task = KanbanTask.blank(boardId: board.id, columnName: column.columnName)
                task.title = template.title
                task.description = template.description
                task.category = column.columnName
                task.positionKey = Int64((index + 1) * 1_000_000)
                task.priority = priority.rawValue
                task.colorKey = priority.rawValue
                task.tags = TagFormatting.join(selectedTags)
                task.startAt = dates.start
                task.dueAt = dates.due
                task.endAt = dates.end
                task.finishedAt = columnSpec.isDone ? dates.due : nil
                task.recurrenceKind = template.recurrenceKind
                task.recurrenceInterval = template.recurrenceInterval

                let saved = try await context.api.saveTask(
                    task,
                    workspaceId: context.workspaceId
                )
                try ensureLoadTestContextIsCurrent(context)
                existingTitles.insert(template.title)

                for (stepIndex, stepTitle) in template.steps.enumerated() {
                    try ensureLoadTestContextIsCurrent(context)
                    let isComplete = completedStepCount(columnName: columnSpec.name, stepCount: template.steps.count, itemIndex: index) > stepIndex
                    _ = try await context.api.saveStep(
                        TaskStep(
                            id: 0,
                            taskId: saved.id,
                            title: stepTitle,
                            isComplete: isComplete,
                            position: stepIndex,
                            completedAt: isComplete ? Date() : nil
                        ),
                        workspaceId: context.workspaceId
                    )
                    try ensureLoadTestContextIsCurrent(context)
                }
            }
        }
    }

    private func ensureLoadTestContextIsCurrent(
        _ context: LoadTestAccountContext
    ) throws {
        try ensureAccountOperationIsCurrent(context.accountGeneration)
        guard activeLoadTestSeedID == context.operationID else {
            throw CancellationError()
        }
    }

    private func seedDates(boardIndex: Int, columnName: String, itemIndex: Int) -> (start: Date?, due: Date?, end: Date?) {
        let calendar = Calendar.current
        let now = Date()
        let dueOffsets = [-28, -14, -7, -3, -1, 0, 1, 2, 4, 7, 10, 14, 21, 30, 45]
        let shouldBeUnscheduled = columnName == "Backlog" && itemIndex.isMultiple(of: 5)
        guard !shouldBeUnscheduled else { return (nil, nil, nil) }

        let dueOffset = dueOffsets[(boardIndex * 3 + itemIndex) % dueOffsets.count]
        let dueBase = calendar.date(byAdding: .day, value: dueOffset, to: now) ?? now
        let due = calendar.date(bySettingHour: 17, minute: 0, second: 0, of: dueBase)
        let start = due.flatMap { calendar.date(byAdding: .day, value: -max(1, min(5, (itemIndex % 6) + 1)), to: $0) }
        let end = due.flatMap { calendar.date(byAdding: .hour, value: 1 + (itemIndex % 5), to: $0) }
        return (start, due, end)
    }

    private func seedPriority(boardIndex: Int, columnIndex: Int, itemIndex: Int) -> Priority {
        let priorities: [Priority] = [.high, .medium, .low, .none, .medium, .low]
        return priorities[(boardIndex + columnIndex + itemIndex) % priorities.count]
    }

    private func completedStepCount(columnName: String, stepCount: Int, itemIndex: Int) -> Int {
        switch columnName {
        case "Done":
            return stepCount
        case "In Progress":
            return max(1, min(stepCount - 1, itemIndex % stepCount))
        case "Waiting":
            return min(1, stepCount)
        default:
            return itemIndex.isMultiple(of: 4) ? 1 : 0
        }
    }
}

private struct RealisticTagSeedSpec {
    var name: String
    var colorHex: String

    static let all: [RealisticTagSeedSpec] = [
        .init(name: "Errand", colorHex: "#0A84FF"),
        .init(name: "Budget", colorHex: "#30D158"),
        .init(name: "Blocked", colorHex: "#FF453A"),
        .init(name: "Design", colorHex: "#BF5AF2"),
        .init(name: "Review", colorHex: "#FF9F0A"),
        .init(name: "Urgent", colorHex: "#FF375F"),
        .init(name: "Client", colorHex: "#64D2FF"),
        .init(name: "Family", colorHex: "#FFD60A"),
        .init(name: "QA", colorHex: "#5E5CE6"),
        .init(name: "Waiting", colorHex: "#8E8E93")
    ]
}

private struct RealisticColumnSeedSpec {
    var name: String
    var colorHex: String
    var isDone: Bool

    static let standard: [RealisticColumnSeedSpec] = [
        .init(name: "Backlog", colorHex: "#8E8E93", isDone: false),
        .init(name: "Ready", colorHex: "#0A84FF", isDone: false),
        .init(name: "In Progress", colorHex: "#FF9F0A", isDone: false),
        .init(name: "Waiting", colorHex: "#BF5AF2", isDone: false),
        .init(name: "Done", colorHex: "#30D158", isDone: true)
    ]
}

private struct RealisticTaskTemplate {
    var title: String
    var description: String
    var steps: [String]
    var recurrenceKind: String?
    var recurrenceInterval: Int?
}

private struct RealisticBoardSeedSpec {
    var index: Int
    var name: String
    var notes: String
    var tagPool: [String]
    var tasksByColumn: [String: [RealisticTaskTemplate]]

    func tags(for columnName: String, itemIndex: Int) -> [String] {
        let columnTag: String
        switch columnName {
        case "Backlog": columnTag = "Review"
        case "Ready": columnTag = "Budget"
        case "In Progress": columnTag = "Urgent"
        case "Waiting": columnTag = "Waiting"
        default: columnTag = "QA"
        }
        let first = tagPool[itemIndex % tagPool.count]
        let second = itemIndex.isMultiple(of: 3) ? columnTag : tagPool[(itemIndex + 2) % tagPool.count]
        return first == second ? [first] : [first, second]
    }

    static let all: [RealisticBoardSeedSpec] = [
        homeRenovation,
        freelanceClientLaunch,
        familyPersonalAdmin,
        mobileAppRelease
    ]
}

private extension RealisticTaskTemplate {
    static func task(_ title: String, _ description: String, _ steps: [String], recurrenceKind: String? = nil, recurrenceInterval: Int? = nil) -> RealisticTaskTemplate {
        RealisticTaskTemplate(title: title, description: description, steps: steps, recurrenceKind: recurrenceKind, recurrenceInterval: recurrenceInterval)
    }
}

private extension RealisticBoardSeedSpec {
    static let homeRenovation = RealisticBoardSeedSpec(
        index: 0,
        name: "Home Renovation",
        notes: "A practical home project board for coordinating rooms, contractors, purchases, inspections, and family decisions.",
        tagPool: ["Errand", "Budget", "Blocked", "Review", "Family"],
        tasksByColumn: [
            "Backlog": [
                .task("Measure laundry room for cabinet quote", "Confirm wall width, ceiling height, appliance clearance, and door swing before requesting built-in storage estimates.", ["Measure left wall and back wall", "Photograph outlets and plumbing", "Send dimensions to cabinet vendor"]),
                .task("Compare quartz remnants for powder room vanity", "Look for remnant slabs that fit the small vanity and stay within the renovation allowance.", ["Call two stone yards", "Save photos of available remnants", "Confirm fabrication minimums"]),
                .task("Research low-profile ceiling fans for guest rooms", "Find quiet fans with dimmable LED lights that work with existing switch wiring.", ["Check blade span requirements", "Compare flush-mount models", "Add top three options to budget sheet"]),
                .task("Decide whether to refinish or replace stair railing", "Estimate time, cost, and finish quality for refinishing existing railing versus installing a new one.", ["Photograph current railing condition", "Ask contractor for refinishing labor estimate", "Price two replacement styles"]),
                .task("Price smart leak sensors for basement utility area", "Choose a basic water leak sensor setup for the sump pump, water heater, and washer.", ["Compare hub requirements", "Check HomeKit compatibility", "Add preferred kit to shopping list"]),
                .task("Collect paint samples for upstairs hallway", "Pick a warmer neutral that works with the landing light and bedroom trim.", ["Choose six sample cards", "Paint sample patches", "Review samples in morning and evening light"]),
                .task("Plan temporary kitchen setup during cabinet install", "Create a backup cooking and dishwashing station for the week cabinets are unavailable.", ["Choose microwave and coffee station location", "Set aside paper goods", "Move daily dishes to dining room hutch"]),
                .task("Evaluate garage shelving options", "Choose shelving that fits storage bins, paint cans, and seasonal decorations without blocking the car door.", ["Measure garage wall run", "Compare metal rack depths", "Confirm anchoring hardware"]),
                .task("List permit questions for inspector", "Prepare concise permit and inspection questions before calling the city building office.", ["Review city remodel checklist", "Write permit scope questions", "Save inspector phone number"]),
                .task("Check attic insulation rebate requirements", "Determine whether the utility rebate applies before scheduling insulation work.", ["Find current rebate PDF", "Confirm contractor certification", "Note required before photos"]),
                .task("Choose cabinet hardware finish", "Pick pulls and knobs that match faucets, lighting, and door handles across renovated spaces.", ["Compare brushed nickel and matte black", "Order two sample pulls", "Review against cabinet door sample"]),
                .task("Inventory tools before demolition weekend", "Make sure safety gear, pry bars, contractor bags, and dust protection are ready.", ["Check respirator filters", "Buy contractor bags", "Lay out tools by room"]),
                .task("Draft renovation budget contingency", "Set aside a realistic buffer for surprises without derailing other household plans.", ["Review current estimates", "Add 12 percent contingency line", "Flag optional upgrades"]),
                .task("Pick mudroom bench cushion fabric", "Find durable washable fabric that coordinates with the floor tile and wall color.", ["Request three fabric swatches", "Check cleaning instructions", "Confirm cushion dimensions"]),
                .task("Schedule donation pickup for old furniture", "Move usable furniture out before flooring work begins.", ["List items for donation", "Book pickup window", "Label items in garage"])
            ],
            "Ready": [
                .task("Order bathroom exhaust fan", "Purchase the selected quiet fan so it arrives before the electrician rough-in.", ["Confirm ceiling opening size", "Check duct diameter", "Place order with delivery buffer"]),
                .task("Book flooring measurement appointment", "Have the flooring company measure the living room, hall, and stairs before final quote approval.", ["Call flooring showroom", "Choose appointment window", "Send gate code and parking note"]),
                .task("Send tile layout preference to contractor", "Share the shower niche height and subway tile pattern before tile work starts.", ["Mark niche height on photo", "Confirm grout color", "Send layout notes in one message"]),
                .task("Approve updated electrical estimate", "Review the added outlets, dimmers, and recessed lights before signing the change order.", ["Compare estimate to requested scope", "Ask about permit fee", "Approve in writing"]),
                .task("Buy primer and ceiling paint", "Pick up supplies needed before the weekend painting sprint.", ["Confirm square footage", "Choose primer type", "Buy rollers and tray liners"]),
                .task("Confirm appliance delivery window", "Make sure refrigerator and range delivery aligns with flooring completion.", ["Call delivery scheduler", "Confirm old appliance haul-away", "Share loading instructions"]),
                .task("Request final cabinet shop drawing", "Get the cabinet layout with exact drawer stacks and appliance openings for final review.", ["Ask for PDF elevation", "Check pull-out trash location", "Approve or mark revisions"]),
                .task("Reserve dumpster for demo weekend", "Book the smallest dumpster that still fits tile, drywall, and cabinet debris.", ["Estimate debris volume", "Confirm driveway placement", "Schedule Friday drop-off"]),
                .task("Select laundry room faucet", "Choose a durable faucet compatible with the utility sink and cabinet depth.", ["Verify sink hole count", "Compare pull-down options", "Order matching supply lines"]),
                .task("Prepare contractor access instructions", "Write instructions for keypad, parking, pets, and rooms that should stay closed.", ["Create access note", "Move valuables from work areas", "Share emergency contact"]),
                .task("Purchase under-cabinet lighting kit", "Order lights and transformer approved by the electrician.", ["Confirm color temperature", "Count cabinet runs", "Place order"]),
                .task("Confirm backsplash grout color", "Pick a grout color that hides daily kitchen splatter without making the tile look heavy.", ["Compare sample sticks", "View against tile in daylight", "Text choice to installer"]),
                .task("Pick up stair tread samples", "Bring home stain and material samples before deciding on the stair finish.", ["Call showroom for availability", "Pick up samples", "Compare against flooring"]),
                .task("Schedule HVAC vent relocation", "Move the vent before the new built-in bench is installed.", ["Send room photo to HVAC tech", "Confirm vent path", "Book service window"]),
                .task("Order mudroom hooks", "Buy sturdy hooks that match hardware and fit the planned spacing.", ["Confirm stud locations", "Choose hook finish", "Order extra screws"])
            ],
            "In Progress": [
                .task("Patch drywall around new pantry opening", "Finish the pantry wall repair so primer can go on before cabinet delivery.", ["Apply second coat of joint compound", "Sand smooth", "Prime repaired area"]),
                .task("Install temporary dust barrier", "Keep sanding dust away from bedrooms and the home office during the next work phase.", ["Hang zipper barrier", "Tape floor edges", "Place air purifier near hallway"]),
                .task("Label breaker panel circuits", "Update breaker labels while the electrician is mapping kitchen and laundry circuits.", ["Test each outlet run", "Write new labels", "Photograph final panel"]),
                .task("Compare final countertop quotes", "Review quartz, fabrication, sink cutout, and install costs before selecting the vendor.", ["Enter quotes into budget sheet", "Clarify sink cutout fee", "Choose preferred installer"]),
                .task("Build weekend punch list", "Collect small fixes from every room before the next contractor walkthrough.", ["Walk each room", "Group by trade", "Send consolidated list"]),
                .task("Prep trim for paint", "Clean, sand, and tape trim in the hallway before finish painting.", ["Wipe down baseboards", "Fill nail holes", "Tape floor edge"]),
                .task("Assemble garage storage rack", "Build the first storage rack and test bin fit before buying more.", ["Sort hardware", "Assemble frame", "Anchor to wall"]),
                .task("Update renovation budget tracker", "Enter receipts, change orders, and upcoming payments so the budget is current.", ["Add this week's receipts", "Mark paid invoices", "Update remaining allowance"], recurrenceKind: "Weekly", recurrenceInterval: 1),
                .task("Test paint sample wall", "Paint larger swatches in the hallway and mudroom to compare undertones.", ["Roll two coats", "Label each sample", "Review under evening light"]),
                .task("Install cabinet door sample pulls", "Mock up hardware placement before drilling every cabinet door.", ["Tape template to door", "Install two sample pulls", "Check hand clearance"]),
                .task("Clear basement staging area", "Make space for cabinets and materials arriving next week.", ["Move holiday bins", "Sweep staging area", "Mark fragile items"]),
                .task("Confirm plumbing rough-in measurements", "Measure sink, dishwasher, and refrigerator water line positions before drywall closes.", ["Take photos with tape measure", "Compare to cabinet plan", "Send notes to plumber"]),
                .task("Clean old tile adhesive from floor", "Remove remaining adhesive ridges so floor prep can continue.", ["Scrape high spots", "Vacuum dust", "Mark areas needing patch"]),
                .task("Review lighting placement with electrician", "Stand in the room and confirm recessed light spacing before holes are cut.", ["Mark center lines", "Check cabinet shadow areas", "Approve placement"]),
                .task("Organize renovation receipts", "Group receipts by room and vendor for warranty tracking and budgeting.", ["Scan paper receipts", "Rename digital files", "Upload to project folder"])
            ],
            "Waiting": [
                .task("Wait for cabinet delivery date confirmation", "Cabinet shop is confirming the production slot and expected delivery week.", ["Follow up with cabinet shop", "Update contractor schedule", "Block delivery day"]),
                .task("Await city permit approval", "The permit application has been submitted and needs approval before rough-in inspection.", ["Check portal status", "Save permit number", "Notify contractor when approved"]),
                .task("Hold for countertop template appointment", "Countertop vendor needs installed cabinets before scheduling the exact template.", ["Confirm cabinets are level", "Send install photos", "Book template date"]),
                .task("Waiting on tile sample shipment", "The alternate backsplash sample is in transit and needed before final material decision.", ["Track shipment", "Compare to main sample", "Return rejected sample"]),
                .task("Contractor reviewing change order", "The contractor is pricing extra pantry shelving and vent trim work.", ["Ask for line-item pricing", "Decide must-have items", "Approve final scope"]),
                .task("Appliance rebate pending review", "Utility rebate form was submitted and may need invoice clarification.", ["Check rebate portal", "Save confirmation email", "Respond to any document request"]),
                .task("Painter availability confirmation", "Painter is checking schedule for the hallway and trim finish work.", ["Follow up Thursday", "Confirm number of rooms", "Ask about paint purchase"]),
                .task("Flooring backorder update", "Selected stair nosing is backordered and the vendor is checking alternatives.", ["Ask for ETA", "Review substitute profile", "Confirm return policy"]),
                .task("Insurance question on water shutoff", "Waiting for insurance agent response about premium discount for leak sensors.", ["Forward sensor model list", "Ask about documentation", "Save response"]),
                .task("HOA exterior color approval", "Exterior door color change is waiting on HOA approval.", ["Upload paint chip", "Check meeting date", "Save approval letter"]),
                .task("Electrician sourcing dimmer switches", "The preferred dimmers are low stock and the electrician is checking supplier availability.", ["Confirm compatible model", "Accept alternate if needed", "Update purchase list"]),
                .task("Plumber waiting on utility sink", "Plumber needs final sink model before setting supply and drain height.", ["Send sink spec sheet", "Confirm faucet height", "Schedule rough-in"]),
                .task("Donation pickup date pending", "Donation center is assigning a pickup window for old furniture.", ["Check email confirmation", "Move furniture to garage", "Label donated items"]),
                .task("Window treatment quote pending", "Installer is preparing quote for guest room and living room shades.", ["Review fabric samples", "Confirm blackout need", "Compare warranty"]),
                .task("Permit inspection callback", "Waiting for inspector to return call with available rough-in inspection times.", ["Leave voicemail if needed", "Offer two windows", "Notify contractor"])
            ],
            "Done": [
                .task("Finalize kitchen faucet selection", "Selected the pull-down faucet that matches the sink and cabinet hardware.", ["Compared finishes", "Checked clearance", "Saved model number"]),
                .task("Remove old hallway light fixture", "Safely removed the dated fixture before electrician installs the new one.", ["Turned off breaker", "Removed fixture", "Capped wires safely"]),
                .task("Donate extra dining chairs", "Cleared unused chairs before the flooring work starts.", ["Listed items", "Scheduled pickup", "Moved chairs out"]),
                .task("Choose mudroom tile pattern", "Approved the straight-stack tile pattern for a cleaner mudroom look.", ["Reviewed layout photos", "Confirmed grout width", "Sent approval"]),
                .task("Buy contractor bags and tape", "Purchased supplies needed for demolition and dust containment.", ["Bought heavy bags", "Bought painter tape", "Stored supplies near entry"]),
                .task("Measure pantry shelf depth", "Confirmed the shelf depth works for bins and small appliances.", ["Measured appliances", "Checked door swing", "Updated pantry note"]),
                .task("Approve door hardware finish", "Chose a consistent finish for new interior door handles.", ["Compared samples", "Matched hinges", "Approved order"]),
                .task("Set up renovation folder", "Created a shared folder for quotes, receipts, drawings, and photos.", ["Created folder", "Added vendor subfolders", "Shared with household"]),
                .task("Confirm pet plan during demo", "Arranged a quiet pet setup away from noisy work areas.", ["Moved beds", "Packed food and bowls", "Shared plan with family"]),
                .task("Review first cabinet estimate", "Reviewed the initial cabinet estimate and flagged scope questions.", ["Checked layout", "Marked upgrades", "Sent questions"]),
                .task("Patch test stain on stair sample", "Tested stain choices on spare wood before choosing a finish.", ["Applied two stains", "Let dry overnight", "Picked preferred tone"]),
                .task("Clear kitchen counters", "Packed counter items before demolition prep began.", ["Packed small appliances", "Labeled boxes", "Stored daily items"]),
                .task("Pick shower valve trim", "Selected trim that matches the bathroom faucet finish.", ["Checked valve compatibility", "Compared styles", "Added to order list"]),
                .task("Order sample cabinet door", "Ordered the final cabinet color sample for approval.", ["Selected finish", "Paid sample fee", "Tracked shipment"]),
                .task("Take before photos", "Captured room photos before demolition for records and comparison.", ["Photographed each wall", "Saved photos to folder", "Shared album"])
            ]
        ]
    )

    static let freelanceClientLaunch = RealisticBoardSeedSpec(
        index: 1,
        name: "Freelance Client Launch",
        notes: "A client launch board covering strategy, content, design, QA, stakeholder review, and handoff tasks.",
        tagPool: ["Client", "Design", "Review", "Budget", "Blocked"],
        tasksByColumn: [
            "Backlog": [
                .task("Audit current landing page analytics", "Review current conversion sources, drop-off points, and top visitor paths before redesign decisions.", ["Export last 90 days of analytics", "Identify top entry pages", "Summarize conversion gaps"]),
                .task("Create launch risk register", "List major delivery, content, legal, technical, and stakeholder risks before kickoff.", ["Draft risk categories", "Score likelihood and impact", "Share with client lead"]),
                .task("Outline customer testimonial request", "Prepare a friendly request template for client-approved customer testimonials.", ["Draft email copy", "List target customers", "Add approval deadline"]),
                .task("Research competitor onboarding flows", "Capture how comparable products introduce pricing, trial signup, and product proof.", ["Review five competitors", "Screenshot relevant sections", "Summarize patterns"]),
                .task("Define post-launch support window", "Clarify what support is included after launch and where extra work becomes a change request.", ["Draft support scope", "Set response expectations", "Review with client"]),
                .task("Plan case study angle", "Choose a case study story that supports the launch positioning.", ["Review customer outcomes", "Pick strongest result", "Draft interview questions"]),
                .task("Map integration partner mentions", "Identify approved partner logos and references for the launch page.", ["Collect partner list", "Check logo permissions", "Confirm link destinations"]),
                .task("Build launch asset checklist", "Create a master checklist for copy, design, analytics, legal, and production assets.", ["List asset types", "Assign owners", "Add due dates"]),
                .task("Review brand voice examples", "Collect current client copy samples to keep the launch language consistent.", ["Pull three examples", "Highlight tone patterns", "Note forbidden phrases"]),
                .task("Estimate animation effort", "Decide whether small motion touches are worth the implementation time.", ["List candidate animations", "Estimate hours", "Ask client for priority"]),
                .task("Draft pricing FAQ questions", "Write FAQ questions customers may ask before buying.", ["Review sales objections", "Draft answers", "Flag legal review items"]),
                .task("Identify missing product screenshots", "Find screenshot gaps for the final landing page and email campaign.", ["Review wireframes", "List needed states", "Assign screenshot owner"]),
                .task("Set up client feedback rules", "Create simple guidelines for consolidated review rounds and decision ownership.", ["Draft review process", "Define approvers", "Share before first review"]),
                .task("Collect launch benchmark examples", "Gather examples of strong launch pages for visual and messaging reference.", ["Save five examples", "Tag useful patterns", "Share inspiration board"]),
                .task("Draft stakeholder kickoff agenda", "Prepare a kickoff agenda focused on decisions, milestones, and review expectations.", ["List agenda topics", "Add decision points", "Send invite notes"])
            ],
            "Ready": [
                .task("Write hero section copy", "Draft a sharp headline, subhead, and primary CTA options for client review.", ["Draft three headline options", "Write supporting copy", "Add CTA variants"]),
                .task("Create homepage wireframe", "Build the first-page structure for proof, features, CTA, and objection handling.", ["Sketch content blocks", "Map CTA placement", "Share wireframe link"]),
                .task("Set up analytics event plan", "Define tracking for CTA clicks, form starts, submissions, and pricing interactions.", ["List events", "Choose naming convention", "Send to developer"]),
                .task("Prepare client content request", "Ask the client for missing copy, customer logos, product screenshots, and legal approvals.", ["Write request email", "Attach asset checklist", "Set response deadline"]),
                .task("Build launch timeline", "Create a schedule with design, content, build, QA, approval, and release milestones.", ["Add project milestones", "Add review buffers", "Share timeline"]),
                .task("Draft email announcement", "Write the first version of the customer announcement email.", ["Draft subject lines", "Write body copy", "Add CTA link placeholder"]),
                .task("Create design token checklist", "Document colors, type scale, spacing, buttons, and components needed for the launch.", ["Audit current brand kit", "List missing tokens", "Share with designer"]),
                .task("Set up staging environment brief", "Write exactly what the developer needs for staging access and environment setup.", ["List domains", "Add credentials owner", "Document deployment steps"]),
                .task("Prepare QA test matrix", "Create a QA matrix for devices, browsers, forms, analytics, performance, and accessibility.", ["List test devices", "Add critical flows", "Assign testers"]),
                .task("Draft legal review packet", "Bundle copy and claims that need approval from legal or compliance.", ["Extract claims", "Add source notes", "Send review packet"]),
                .task("Create social launch copy", "Write LinkedIn, X, and newsletter social snippets for launch week.", ["Draft platform variants", "Add image specs", "Route for approval"]),
                .task("Plan product screenshot session", "Schedule capture of final product screens for the landing page.", ["List required screens", "Clean demo data", "Book capture window"]),
                .task("Define handoff documentation outline", "Plan the post-launch handoff guide for the client team.", ["List admin tasks", "Add editing instructions", "Assign documentation owner"]),
                .task("Prepare design review agenda", "Set up the first design review around decisions instead of scattered comments.", ["Choose review questions", "Add feedback rules", "Send agenda"]),
                .task("Create launch day checklist", "Draft the go-live checklist for DNS, forms, analytics, email, social, and rollback.", ["List launch tasks", "Assign owners", "Set launch order"])
            ],
            "In Progress": [
                .task("Design pricing section", "Create the pricing area with plan comparison, guarantee note, and FAQ entry points.", ["Create desktop layout", "Create mobile layout", "Add copy placeholders"]),
                .task("Refine feature proof blocks", "Turn rough feature notes into benefit-led sections with evidence and screenshots.", ["Rewrite feature labels", "Match screenshots", "Add proof points"]),
                .task("Build CMS content model", "Configure editable fields for hero, features, testimonials, FAQs, and CTA sections.", ["Create content types", "Add validation rules", "Test editor preview"]),
                .task("Implement signup CTA tracking", "Add analytics events around signup CTA clicks and form progress.", ["Add click tracking", "Verify event names", "Test in staging"]),
                .task("Write first testimonial story", "Draft the first approved customer testimonial block with measurable outcome language.", ["Review interview notes", "Draft quote", "Send for approval"]),
                .task("Optimize launch page mobile spacing", "Tune vertical rhythm, CTA placement, and screenshot cropping on small screens.", ["Inspect mobile wireframe", "Adjust spacing tokens", "Check sticky CTA behavior"]),
                .task("Prepare onboarding email sequence", "Draft the first three onboarding emails for new launch signups.", ["Write email one", "Write email two", "Write email three"]),
                .task("Run accessibility pass on prototype", "Check color contrast, heading order, form labels, and keyboard focus.", ["Run contrast checks", "Review heading structure", "Log accessibility fixes"]),
                .task("Create founder quote module", "Design and write a short founder quote for the launch narrative.", ["Draft quote", "Choose portrait crop", "Get approval"]),
                .task("Configure form error states", "Make sure validation and error copy are clear before launch.", ["List form errors", "Write helper text", "Test invalid submissions"]),
                .task("Update client project budget", "Track completed work, estimate remaining scope, and flag change requests.", ["Enter latest hours", "Compare to retainer", "Flag scope changes"], recurrenceKind: "Weekly", recurrenceInterval: 1),
                .task("Test page performance budget", "Measure image weight, script size, and Core Web Vitals on staging.", ["Run Lighthouse", "Compress large images", "Record performance notes"]),
                .task("Design thank-you page", "Create the post-form destination with next steps and calendar link.", ["Draft thank-you copy", "Add calendar CTA", "Design mobile state"]),
                .task("Build stakeholder feedback summary", "Condense comments from the last review into decisions and action items.", ["Group comments", "Mark accepted changes", "Send summary"]),
                .task("Prepare final image exports", "Export optimized page images, social images, and email graphics.", ["Export desktop images", "Export mobile crops", "Compress assets"])
            ],
            "Waiting": [
                .task("Await client approval on positioning", "Client leadership is reviewing the positioning statement and value proposition.", ["Follow up with client lead", "Capture requested edits", "Update hero copy"]),
                .task("Waiting for legal claim review", "Legal needs to approve performance claims before the page can go live.", ["Send source links", "Track claim decisions", "Replace rejected claims"]),
                .task("Hold for customer logo permissions", "Several customer logos are waiting on permission confirmation.", ["Check permission emails", "Swap unapproved logos", "Update logo grid"]),
                .task("Await product screenshot access", "Client is preparing a clean demo account for final screenshots.", ["Confirm demo credentials", "Verify sample data", "Schedule capture"]),
                .task("Waiting on domain DNS access", "Launch cannot proceed until DNS access is granted or delegated.", ["Ask for registrar owner", "Confirm required records", "Document rollback plan"]),
                .task("Client reviewing design round two", "The second design review is with stakeholders for consolidated comments.", ["Send reminder", "Collect comments", "Clarify conflicting feedback"]),
                .task("Await invoice approval", "The next milestone invoice needs approval before additional out-of-scope work begins.", ["Send invoice copy", "Ask finance contact", "Update budget tracker"]),
                .task("Waiting on integration partner copy", "Partner description and logo usage copy are pending from the partner team.", ["Follow up with partner", "Confirm copy length", "Update partner module"]),
                .task("Hold for analytics property access", "The client admin must add access before event testing can be completed.", ["Send account email", "Request admin role", "Verify access"]),
                .task("Await customer quote approval", "The customer contact needs to approve the edited testimonial quote.", ["Send quote for approval", "Offer shorter alternative", "Track response"]),
                .task("Waiting for final brand files", "Designer is delivering final logo and icon exports for production.", ["Confirm file formats", "Check dark-mode logo", "Upload assets"]),
                .task("Await sales FAQ answers", "Sales team is reviewing FAQ answers for accuracy and objections.", ["Follow up with sales lead", "Resolve conflicts", "Update FAQ copy"]),
                .task("Hold for staging bug fix", "Developer is fixing a staging issue before final QA can continue.", ["Check bug status", "Retest fix", "Update QA matrix"]),
                .task("Await launch date confirmation", "Client leadership is deciding between two launch windows.", ["List tradeoffs", "Block both dates", "Confirm final date"]),
                .task("Waiting on compliance footer copy", "Compliance needs to approve final footer disclaimers.", ["Send current footer", "Ask for required language", "Apply approved copy"])
            ],
            "Done": [
                .task("Complete discovery call notes", "Summarized discovery call decisions, risks, and next steps for the project record.", ["Cleaned notes", "Marked decisions", "Shared recap"]),
                .task("Set up project workspace", "Created the shared project workspace with tasks, files, and client access.", ["Created folders", "Added client users", "Pinned timeline"]),
                .task("Confirm primary launch goal", "Aligned the team on qualified signups as the main launch conversion goal.", ["Reviewed options", "Documented goal", "Shared with team"]),
                .task("Collect current brand assets", "Received the logo, brand colors, typefaces, and image guidelines.", ["Downloaded logo files", "Checked color values", "Stored brand guide"]),
                .task("Approve kickoff timeline", "Client approved the initial delivery timeline and review cadence.", ["Sent timeline", "Collected approval", "Added calendar holds"]),
                .task("Create first content inventory", "Cataloged existing pages, copy blocks, downloadable assets, and reuse candidates.", ["Audited site", "Tagged reusable content", "Flagged stale pages"]),
                .task("Set weekly status meeting", "Scheduled recurring status meetings with client stakeholders.", ["Found time slot", "Sent invite", "Added agenda template"], recurrenceKind: "Weekly", recurrenceInterval: 1),
                .task("Define decision owner", "Confirmed who can approve copy, design, budget, and launch timing.", ["Listed decision areas", "Confirmed owner", "Shared approval path"]),
                .task("Review contract scope", "Reviewed included deliverables and identified optional launch support items.", ["Read contract", "Flagged exclusions", "Noted change request process"]),
                .task("Collect product demo recording", "Received a product walkthrough recording for messaging and screenshot planning.", ["Downloaded recording", "Marked useful timestamps", "Shared with copywriter"]),
                .task("Create launch Slack channel", "Opened a dedicated launch coordination channel with the client team.", ["Created channel", "Added stakeholders", "Pinned project links"]),
                .task("Set file naming convention", "Established naming rules for design exports, copy docs, and QA screenshots.", ["Drafted convention", "Shared examples", "Updated folder notes"]),
                .task("Confirm analytics baseline", "Captured baseline metrics before launch work begins.", ["Exported baseline report", "Saved CSV", "Shared summary"]),
                .task("Review current signup form", "Tested the existing signup form and documented friction points.", ["Submitted test lead", "Checked email trigger", "Logged issues"]),
                .task("Agree on review cadence", "Confirmed two structured review rounds plus final approval.", ["Presented cadence", "Answered questions", "Added deadlines"])
            ]
        ]
    )

    static let familyPersonalAdmin = RealisticBoardSeedSpec(
        index: 2,
        name: "Family & Personal Admin",
        notes: "A household admin board for errands, school forms, appointments, finances, travel, and recurring family tasks.",
        tagPool: ["Family", "Errand", "Budget", "Urgent", "Waiting"],
        tasksByColumn: [
            "Backlog": [
                .task("Compare summer camp options", "Review schedules, costs, pickup logistics, and registration deadlines for summer programs.", ["List camp options", "Compare weekly costs", "Check registration dates"]),
                .task("Organize family emergency binder", "Create a binder with medical, school, insurance, and household emergency details.", ["Gather contacts", "Print insurance cards", "Add medication notes"]),
                .task("Plan garage sale weekend", "Choose a weekend and prep items that should be sold or donated.", ["Pick target date", "Sort items by category", "Draft neighborhood post"]),
                .task("Research new pediatric dentist", "Find an in-network dentist with good scheduling availability and convenient location.", ["Check insurance directory", "Read reviews", "Call top two offices"]),
                .task("Create holiday travel budget", "Estimate flights, lodging, pet care, gifts, and food for the holiday trip.", ["Estimate travel costs", "Add gift budget", "Set savings target"]),
                .task("Digitize old family photos", "Plan a small batch process for scanning and organizing older family photos.", ["Choose first photo box", "Test scanner app", "Create folder structure"]),
                .task("Review subscription renewals", "Audit streaming, apps, delivery services, and memberships before annual renewals.", ["Export card charges", "Cancel unused services", "Update budget"]),
                .task("Make home maintenance calendar", "Create recurring reminders for filters, batteries, gutters, and seasonal checks.", ["List maintenance tasks", "Add recurrence", "Assign owner"], recurrenceKind: "Monthly", recurrenceInterval: 1),
                .task("Research weekend getaway ideas", "Find a low-stress two-night trip that works around school and work schedules.", ["Pick distance radius", "Save lodging options", "Estimate total cost"]),
                .task("Build donation list for closets", "Identify clothes and toys ready to donate before the next season.", ["Sort each closet", "Bag donation items", "Schedule drop-off"]),
                .task("Set up password manager audit", "Review important shared accounts and ensure recovery options are current.", ["List critical accounts", "Check recovery emails", "Update shared vault"]),
                .task("Plan family photo session", "Choose a photographer, location, outfits, and backup date.", ["Research photographers", "Pick location ideas", "Check family calendar"]),
                .task("Review life insurance coverage", "Check whether current coverage still fits family needs and income changes.", ["Find policy documents", "Estimate coverage need", "Book advisor call"]),
                .task("Create school lunch rotation", "Make a repeatable lunch plan to reduce weekday decision fatigue.", ["List favorite lunches", "Create grocery list", "Add prep reminders"], recurrenceKind: "Weekly", recurrenceInterval: 1),
                .task("Research new washer warranty", "Compare warranty coverage and repair options before the appliance warranty expires.", ["Find warranty date", "Call service provider", "Save terms"])
            ],
            "Ready": [
                .task("Submit school field trip form", "Complete and return the field trip permission slip before the deadline.", ["Fill parent section", "Add payment", "Put form in backpack"]),
                .task("Schedule annual physical", "Book annual checkup and add appointment details to the family calendar.", ["Call doctor office", "Choose appointment time", "Add calendar reminder"]),
                .task("Pay property tax installment", "Pay the property tax installment and store confirmation with household records.", ["Verify amount due", "Submit payment", "Save receipt"]),
                .task("Renew vehicle registration", "Complete vehicle registration renewal before the expiration date.", ["Check mileage", "Pay renewal fee", "Print temporary registration"]),
                .task("Order birthday party supplies", "Buy decorations, paper goods, and party favors for the birthday weekend.", ["Confirm guest count", "Pick theme items", "Place order"]),
                .task("Book pet grooming appointment", "Schedule grooming before the family trip.", ["Call groomer", "Confirm vaccination record", "Add appointment"]),
                .task("Return library books", "Return books and pick up the next hold before the due date.", ["Find all books", "Check library hours", "Drop off books"]),
                .task("Buy teacher appreciation gifts", "Pick up small gifts and cards before appreciation week.", ["Choose gift cards", "Buy cards", "Have kids sign cards"]),
                .task("Update family shared calendar", "Add school events, appointments, travel holds, and recurring reminders.", ["Add school dates", "Add appointments", "Invite family members"], recurrenceKind: "Weekly", recurrenceInterval: 1),
                .task("Send RSVP for neighborhood cookout", "Reply to the invite and note what dish the family will bring.", ["Confirm attendance", "Choose side dish", "Text host"]),
                .task("Schedule furnace maintenance", "Book seasonal service before the schedule fills up.", ["Call HVAC company", "Choose appointment", "Add filter size note"]),
                .task("Pick up prescription refill", "Collect the refill before the current medication runs out.", ["Confirm pharmacy status", "Pick up refill", "Update medication drawer"]),
                .task("Update emergency contact at school", "Make sure school forms have current phone numbers and backup contacts.", ["Log into portal", "Update contacts", "Submit changes"]),
                .task("Order replacement lunchbox", "Replace the broken lunchbox with a durable washable option.", ["Compare options", "Check delivery date", "Place order"]),
                .task("Set savings transfer", "Schedule the monthly transfer into the vacation savings account.", ["Confirm amount", "Schedule transfer", "Update budget"], recurrenceKind: "Monthly", recurrenceInterval: 1)
            ],
            "In Progress": [
                .task("Prepare monthly budget review", "Review spending, upcoming bills, savings progress, and budget adjustments.", ["Categorize transactions", "Compare to budget", "Note next month changes"], recurrenceKind: "Monthly", recurrenceInterval: 1),
                .task("Clean out pantry shelves", "Remove expired items and reorganize staples before the next grocery run.", ["Pull items by shelf", "Discard expired food", "Group staples"]),
                .task("Plan weekly grocery list", "Build the grocery list from meal plans, pantry gaps, and school lunch needs.", ["Check pantry", "Choose dinners", "Add lunch supplies"], recurrenceKind: "Weekly", recurrenceInterval: 1),
                .task("Sort medical receipts", "Organize medical receipts for reimbursement and tax records.", ["Gather receipts", "Match to EOBs", "Upload documents"]),
                .task("Coordinate carpool schedule", "Confirm driving days and pickup details with other parents.", ["Text carpool group", "Add calendar events", "Save backup contact"]),
                .task("Pack donation boxes", "Box sorted clothes, toys, and household goods for donation drop-off.", ["Label boxes", "Load trunk", "Schedule drop-off"]),
                .task("Update household inventory photos", "Photograph valuable items for insurance records.", ["Photograph electronics", "Photograph jewelry", "Upload to cloud folder"]),
                .task("Plan birthday party menu", "Choose snacks, cake, drinks, and allergy-safe options for the party.", ["Confirm allergies", "Pick menu", "Create shopping list"]),
                .task("Review school supply list", "Check what supplies are already at home before buying more.", ["Print supply list", "Inventory supplies", "Mark items to buy"]),
                .task("Prepare travel packing list", "Create a packing list for the family weekend trip.", ["List clothing needs", "Add toiletries", "Add chargers and medicine"]),
                .task("Set up new chore chart", "Create a simple chore chart with age-appropriate tasks and weekly reset.", ["Choose chart format", "Assign chores", "Add reset reminder"], recurrenceKind: "Weekly", recurrenceInterval: 1),
                .task("Compare auto insurance quotes", "Collect quotes to see whether current coverage is still competitive.", ["Gather current policy", "Request two quotes", "Compare deductibles"]),
                .task("Clean out kids' art bin", "Sort art projects into keepsakes, photos, and recycling.", ["Pick favorites", "Photograph large projects", "Recycle extras"]),
                .task("Plan weekend errands route", "Group errands by location to avoid extra driving.", ["List errands", "Map order", "Check store hours"]),
                .task("Prepare tax document folder", "Start collecting W-2s, 1099s, donation receipts, and property tax documents.", ["Create folder", "Add received forms", "List missing items"])
            ],
            "Waiting": [
                .task("Wait for dentist appointment callback", "The dentist office is checking availability for a new patient slot.", ["Follow up Friday", "Ask about insurance", "Add tentative appointment"]),
                .task("Await school portal password reset", "The school portal reset email has not arrived yet.", ["Check spam folder", "Request reset again", "Save new password"]),
                .task("Hold for warranty claim response", "Appliance warranty claim is under review with the service provider.", ["Check claim number", "Upload requested photos", "Track response"]),
                .task("Waiting on soccer schedule", "The league has not posted practice and game times yet.", ["Check league site", "Add schedule when posted", "Coordinate carpool"]),
                .task("Await medical bill correction", "Provider is correcting a billing error before payment is due.", ["Save call notes", "Check updated statement", "Pay corrected balance"]),
                .task("Hold for passport renewal status", "Passport renewal application is processing and needs monitoring.", ["Check status portal", "Save tracking number", "Update travel plan"]),
                .task("Waiting for party venue confirmation", "The venue is confirming the birthday party room and time slot.", ["Call venue", "Confirm deposit", "Send invitations"]),
                .task("Await reimbursement approval", "Flexible spending reimbursement is pending review.", ["Check portal", "Upload missing receipt", "Record approved amount"]),
                .task("Hold for teacher conference signup", "Teacher conference slots are not open yet.", ["Check signup link", "Choose time", "Add appointment"]),
                .task("Waiting on contractor quote for fence repair", "Fence repair quote is pending after inspection.", ["Follow up with contractor", "Compare repair options", "Schedule work"]),
                .task("Await travel refund", "Airline refund request is still processing.", ["Check refund status", "Save case number", "Confirm card credit"]),
                .task("Hold for pharmacy stock update", "Prescription is delayed because the pharmacy is waiting on stock.", ["Call pharmacy", "Ask about alternate location", "Update pickup plan"]),
                .task("Waiting for bank document upload", "Bank needs to post year-end tax documents to the portal.", ["Check document center", "Download forms", "Add to tax folder"]),
                .task("Await daycare invoice", "Monthly daycare invoice has not been sent yet.", ["Check email", "Ask office manager", "Schedule payment"]),
                .task("Hold for neighborhood event details", "The neighborhood association is finalizing event time and volunteer needs.", ["Watch group message", "Choose volunteer slot", "Add calendar event"])
            ],
            "Done": [
                .task("Pay utility bills", "Paid electric, gas, water, and internet bills for the month.", ["Reviewed balances", "Submitted payments", "Saved confirmations"], recurrenceKind: "Monthly", recurrenceInterval: 1),
                .task("Schedule dentist cleaning", "Booked routine dental cleaning and added reminder to the family calendar.", ["Called dentist", "Picked appointment", "Added reminder"]),
                .task("Return online clothing order", "Returned items that did not fit and saved return tracking.", ["Printed label", "Dropped package", "Saved receipt"]),
                .task("Update pet vaccination records", "Uploaded updated pet vaccination records to the groomer and boarding portal.", ["Scanned record", "Uploaded file", "Confirmed acceptance"]),
                .task("Buy birthday card", "Picked up a birthday card and gift bag for the weekend party.", ["Chose card", "Bought gift bag", "Stored with gift"]),
                .task("Clean refrigerator shelves", "Cleaned refrigerator shelves before grocery restock.", ["Removed items", "Wiped shelves", "Checked expired food"]),
                .task("Renew library cards", "Renewed family library cards and updated PINs.", ["Visited library", "Updated cards", "Saved PINs"]),
                .task("File insurance documents", "Filed updated home and auto insurance documents in household records.", ["Downloaded PDFs", "Renamed files", "Uploaded to folder"]),
                .task("Confirm school picture order", "Submitted school picture order before the deadline.", ["Picked package", "Paid order", "Saved confirmation"]),
                .task("Pack sports bag", "Packed cleats, water bottle, uniform, and snacks for the game.", ["Washed uniform", "Packed gear", "Refilled bottle"]),
                .task("Update address book", "Updated family contacts with recent address and phone changes.", ["Edited contacts", "Merged duplicates", "Synced shared list"]),
                .task("Cancel unused trial", "Canceled an unused subscription trial before billing started.", ["Found account", "Canceled trial", "Saved confirmation"]),
                .task("Print travel itinerary", "Printed and saved travel itinerary for the upcoming trip.", ["Printed flights", "Printed lodging", "Shared PDF"]),
                .task("Organize medicine cabinet", "Sorted medicine cabinet and safely discarded expired items.", ["Checked dates", "Bagged expired items", "Restocked basics"]),
                .task("Set up bill reminder", "Added a recurring reminder for the mortgage and credit card payment checks.", ["Created reminder", "Set recurrence", "Shared with spouse"], recurrenceKind: "Monthly", recurrenceInterval: 1)
            ]
        ]
    )

    static let mobileAppRelease = RealisticBoardSeedSpec(
        index: 3,
        name: "Mobile App Release",
        notes: "A release board for shipping the Kanban Tasker mobile app with UX polish, QA, backend validation, store readiness, and launch tasks.",
        tagPool: ["QA", "Design", "Urgent", "Review", "Blocked"],
        tasksByColumn: [
            "Backlog": [
                .task("Review onboarding empty states", "Audit first-run screens for users with no boards, no tasks, and no tags.", ["Open empty workspace", "Capture screenshots", "Write UX notes"]),
                .task("Plan offline mode research", "Document what local-only mode would require before committing to architecture.", ["List local features", "Identify sync conflicts", "Estimate model duplication"]),
                .task("Evaluate widget ideas", "Explore Today, overdue, and quick-add widget concepts for a later release.", ["Sketch widget states", "Check widget data needs", "Prioritize v1 options"]),
                .task("Research App Store subscription messaging", "Clarify how local-only paid users and backend subscribers should be positioned.", ["Review pricing scenarios", "Draft copy options", "Flag policy questions"]),
                .task("Map accessibility audit checklist", "Create an audit list for VoiceOver, Dynamic Type, contrast, focus order, and reduce motion.", ["List key screens", "Add audit steps", "Assign testing pass"]),
                .task("Define analytics privacy stance", "Decide what analytics, if any, the mobile app should collect.", ["List useful events", "Remove sensitive data", "Draft privacy note"]),
                .task("Explore quick-capture task flow", "Design a fast capture flow for adding a task without choosing every field.", ["Sketch quick add", "Define defaults", "List required fields"]),
                .task("Plan iPad keyboard shortcuts", "Identify keyboard shortcuts that help power users on iPad and Mac.", ["List common actions", "Choose shortcut keys", "Document help screen"]),
                .task("Review competitor mobile board patterns", "Look at how mobile task apps handle columns, filters, and dense task lists.", ["Capture examples", "Note strengths", "Summarize recommendations"]),
                .task("Define release rollback notes", "Write a plan for handling a bad API or auth issue after release.", ["List rollback triggers", "Add contact path", "Draft incident steps"]),
                .task("Plan tag color accessibility rules", "Decide how tag colors should remain readable in dark and light modes.", ["Check contrast", "Pick fallback text color", "Document constraints"]),
                .task("Evaluate AI task linking edge cases", "Identify how AI responses should link tasks when IDs, titles, or board names are missing.", ["List response formats", "Define matching rules", "Write fallback behavior"]),
                .task("Draft beta tester survey", "Prepare short questions for testers about navigation, task editing, and performance.", ["Write survey questions", "Add rating scales", "Share test plan"]),
                .task("Review app icon options", "Compare icon directions for App Store and home screen readability.", ["Export variants", "View on device", "Pick top two"]),
                .task("Create launch support FAQ", "Write support answers for login, backend connection, local dev mode, and data sync expectations.", ["List top questions", "Draft answers", "Review tone"])
            ],
            "Ready": [
                .task("Run clean backend seed test", "Reset local API data and seed realistic boards to validate high-volume UI.", ["Back up dev database", "Reset database", "Run seed action"]),
                .task("Build iPhone simulator release smoke", "Run a simulator build and inspect the most important mobile flows.", ["Build app", "Launch simulator", "Record issues"]),
                .task("Verify task delete confirmation copy", "Check archive and delete confirmations for clarity and safety.", ["Open task editor", "Trigger archive dialog", "Trigger delete dialog"]),
                .task("Validate column no-limit editing", "Confirm new and existing columns can save with no task limit.", ["Create no-limit column", "Edit existing column", "Refresh board"]),
                .task("Test tag custom color picker", "Create tags with preset and arbitrary picker colors and verify chips render correctly.", ["Open tags view", "Pick custom color", "Refresh tag list"]),
                .task("Review My Plate filters in dark mode", "Check search, filters sheet, active chips, and grouping control in dark mode.", ["Open My Plate", "Change filters", "Capture screenshot"]),
                .task("Check Calendar selected-day rows", "Ensure selected-day tasks show board, column, due date, checklist, and tags.", ["Open Calendar", "Choose busy day", "Open a task"]),
                .task("Verify Kora composer keyboard behavior", "Type short and long prompts and make sure the composer avoids the keyboard.", ["Open Kora", "Type long prompt", "Dismiss keyboard"]),
                .task("Prepare App Store screenshot checklist", "List the screens needed for iPhone, iPad, dark mode, and feature highlights.", ["Choose screen list", "Note sample data", "Add capture sizes"]),
                .task("Review macOS sidebar navigation", "Make sure the multiplatform app still behaves cleanly on Mac.", ["Build Mac app", "Open sidebar", "Check editor sheet"]),
                .task("Test board column grouped list", "Open each seeded board and verify long column groups remain usable.", ["Open Boards", "Select seeded board", "Scroll each column"]),
                .task("Verify settings API base URL editing", "Make sure debug settings still make it easy to point at local backend.", ["Open Settings", "Edit base URL", "Restore default"]),
                .task("Check task editor save disabled state", "Confirm Save is disabled only when appropriate and looks intentional.", ["Open new task", "Edit title", "Clear title"]),
                .task("Create beta release notes draft", "Write concise notes for the first external test build.", ["List improvements", "List known limits", "Add feedback request"]),
                .task("Run accessibility Dynamic Type spot check", "Increase text size and inspect Today, My Plate, Task Editor, and AI.", ["Change text size", "Inspect screens", "Log clipping"])
            ],
            "In Progress": [
                .task("Polish AI task result cards", "Improve assistant task result rows so linked tasks are readable and tappable.", ["Parse task IDs", "Render task cards", "Open editor on tap"]),
                .task("Tune compact task row spacing", "Balance readable metadata with high-volume density across Today, My Plate, Board, and Calendar.", ["Inspect Today", "Inspect My Plate", "Adjust row spacing"]),
                .task("Validate backend auth headers", "Confirm local dev header and bearer auth paths do not regress while testing.", ["Call boards endpoint", "Call tasks endpoint", "Check request headers"]),
                .task("Build realistic seed data", "Replace synthetic task names with real-world boards, task titles, descriptions, tags, and steps.", ["Write board specs", "Add checklist templates", "Make seed idempotent"]),
                .task("Test task move sheet", "Move tasks between columns from mobile board detail and confirm backend state updates.", ["Open board task", "Move to new column", "Refresh board"]),
                .task("Review Today high-volume grouping", "Check overdue, today, upcoming, and high-priority sections with many realistic tasks.", ["Open Today", "Expand sections", "Open task"]),
                .task("Inspect tab bar safe areas", "Confirm floating tab bar does not hide list content on dense screens.", ["Scroll to bottom", "Check last row", "Switch tabs"]),
                .task("Verify Scheduler task ordering", "Review day, week, month, and timeline planning views with seeded date ranges.", ["Open Scheduler", "Change mode", "Open scheduled task"]),
                .task("Clean up stale synthetic seed copy", "Remove old KT Load wording from settings and debug messages.", ["Search old copy", "Update status text", "Build app"]),
                .task("Test repeated seed idempotency", "Run seed action twice and confirm generated tasks are not duplicated.", ["Seed once", "Seed twice", "Count tasks"]),
                .task("Review iPad board layout", "Inspect the richer board layout on iPad sizing with realistic data.", ["Launch iPad simulator", "Open board", "Check column width"]),
                .task("Check delete confirmation refresh", "Verify delete removes a task from all views after confirmation.", ["Create disposable task", "Delete task", "Confirm refresh"]),
                .task("Prepare GitHub push checklist", "Review changed files, run builds, and prepare final commit once validation is done.", ["Check git status", "Run builds", "Write summary"]),
                .task("Improve empty error states", "Make sure empty, loading, and API error states feel consistent across tabs.", ["Force empty filter", "Inspect error banner", "Adjust copy"]),
                .task("Test long tag names", "Confirm tag chips do not break compact task rows when names are longer.", ["Create long tag", "Assign to task", "Inspect row"])
            ],
            "Waiting": [
                .task("Waiting on full Xcode build environment", "Build validation depends on Xcode command line tools pointing at full Xcode.", ["Check xcode-select", "Switch developer dir if needed", "Retry build"]),
                .task("Await backend migration result", "Need the API migration to recreate SQLite after resetting the dev database.", ["Start backend", "Watch startup logs", "Verify boards endpoint"]),
                .task("Hold for Kora backend availability", "Kora validation depends on the backend AI endpoint responding or failing gracefully.", ["Send prompt", "Check response", "Capture disabled state"]),
                .task("Waiting on App Store pricing decision", "The release plan needs a product decision around paid download versus subscription access.", ["List user scenarios", "Compare pricing models", "Document recommendation"]),
                .task("Await MSAL production app registration", "Production auth requires final Entra client ID, redirect URI, and scopes.", ["Confirm app registration", "Update config", "Test login"]),
                .task("Hold for final app icon choice", "App Store metadata cannot be finalized until the app icon direction is selected.", ["Review icon variants", "Pick final", "Export assets"]),
                .task("Waiting on privacy policy copy", "Store submission requires final privacy policy language around backend and local data.", ["Draft policy", "Review data collection", "Publish URL"]),
                .task("Await TestFlight tester list", "External beta setup needs tester groups and email list.", ["Collect emails", "Create group", "Send invite"]),
                .task("Hold for subscription entitlement plan", "Backend account access needs a clear entitlement model for mobile subscribers.", ["Define tiers", "Map entitlements", "Review App Store rules"]),
                .task("Waiting on support email setup", "Store listing needs a support contact that is ready for beta and launch.", ["Create support inbox", "Add auto-reply", "Test email"]),
                .task("Await final screenshots", "Store listing screenshots should be captured after UI polish and seed data are stable.", ["Prepare data", "Capture screenshots", "Review crops"]),
                .task("Hold for macOS signing settings", "Mac build validation may need signing team and bundle ID confirmation.", ["Check signing", "Select team", "Retry archive"]),
                .task("Waiting on backend deployment URL", "Production config needs the final API base URL before release.", ["Confirm host", "Update release config", "Smoke test"]),
                .task("Await beta feedback window", "Next polish pass should wait for tester feedback on navigation and task density.", ["Send beta build", "Collect feedback", "Triage issues"]),
                .task("Hold for local-only architecture decision", "Local data mode is deferred until product and sync tradeoffs are decided.", ["Document options", "Estimate work", "Choose direction"])
            ],
            "Done": [
                .task("Implement Today 2x2 summary grid", "Updated compact iPhone Today metrics so labels like Overdue remain readable.", ["Changed layout", "Built app", "Checked simulator"]),
                .task("Add task archive confirmation", "Archive actions now require confirmation before hiding active tasks.", ["Added dialog", "Tested editor", "Tested row menu"]),
                .task("Add permanent delete confirmation", "Permanent task delete now requires an explicit confirmation.", ["Added destructive dialog", "Called delete API", "Refreshed workspace"]),
                .task("Improve compact task metadata rows", "Task rows now show title, board, column, due date, checklist, priority, and tags more clearly.", ["Split metadata rows", "Adjusted tags", "Verified dense list"]),
                .task("Add arbitrary tag color picker", "Tag management supports preset swatches and a native color picker.", ["Added ColorPicker", "Saved hex color", "Verified chip color"]),
                .task("Support no-limit columns", "Column management now saves max task limit zero for unlimited columns.", ["Added toggle", "Updated display copy", "Saved edits"]),
                .task("Redesign My Plate filters", "Replaced awkward inline filters with a compact Filters sheet and active chips.", ["Added filter button", "Added sheet rows", "Restyled grouping"]),
                .task("Seed 150 synthetic tasks", "Created the first high-volume debug seeder before replacing it with realistic data.", ["Seeded boards", "Checked My Plate", "Reviewed Today"]),
                .task("Hide tab bar in Kora", "Kora now behaves like a focused detail screen on iPhone.", ["Applied tab bar hidden", "Checked navigation", "Adjusted composer"]),
                .task("Improve calendar task rows", "Calendar selected-day list now uses the same compact readable task rows.", ["Changed row style", "Built app", "Checked busy day"]),
                .task("Add local dev auth setting", "Simulator testing can use the local dev header without production MSAL login.", ["Added setting", "Saved config", "Loaded workspace"]),
                .task("Create Swift API client", "Implemented async API client calls for boards, columns, tasks, tags, steps, and AI.", ["Mapped endpoints", "Added auth headers", "Handled errors"]),
                .task("Build board grouped mobile view", "iPhone boards use vertical column groups instead of cramped horizontal kanban.", ["Added grouped list", "Added add task", "Added move flow"]),
                .task("Create task editor structure", "Task editor supports board, column, priority, description, dates, tags, and steps.", ["Built form", "Added save flow", "Added checklists"]),
                .task("Add Settings seed entry", "Debug Settings includes a seed action for high-volume test data.", ["Added button", "Added progress state", "Added status message"])
            ]
        ]
    )
}
