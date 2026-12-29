import XCTest
import SwiftUI
@testable import KanbanTasker

#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

@MainActor
final class AdaptivePlatformTests: XCTestCase {
    #if os(iOS)
    func testFloatingTabClearanceFollowsNativeToolbarPlacement() {
        XCTAssertEqual(KTFloatingTabClearance.bottom(verticalEdge: nil), 92,
            "Keep the existing bottom-tab layout unchanged")
        XCTAssertEqual(KTFloatingTabClearance.bottom(verticalEdge: .leading), 0)
        XCTAssertEqual(KTFloatingTabClearance.bottom(verticalEdge: .trailing), 0)
        XCTAssertEqual(KTFloatingTabClearance.bottom(verticalEdge: nil), 92,
            "Returning to bottom-mounted tabs restores their clearance")
    }
    #endif

    func testListSummaryStacksWhenLabelsCannotFitAndKeepsWideRow() throws {
        for scheme in [ColorScheme.light, .dark] {
            for width: CGFloat in [280, 760] {
                for textSize in [DynamicTypeSize.large, .accessibility3] {
                    let renderer = ImageRenderer(content:
                        AdaptiveListSummary(open: 59, today: 59, completed: 6)
                            .environment(\.colorScheme, scheme)
                            .environment(\.dynamicTypeSize, textSize)
                            .frame(width: width)
                            .background(scheme == .dark ? Color.black : Color.white)
                    )
                    #if os(iOS)
                    let image = try XCTUnwrap(renderer.uiImage)
                    #else
                    let image = try XCTUnwrap(renderer.nsImage)
                    #endif
                    XCTAssertEqual(image.size.width, width, accuracy: 1)
                    if width == 280 {
                        XCTAssertGreaterThanOrEqual(image.size.height, 192,
                            "Narrow summary must stack instead of truncating three metric labels")
                    } else if textSize == .large {
                        XCTAssertLessThan(image.size.height, 100, "Wide summary should remain one row")
                    }
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "Lists summary \(scheme) \(textSize) width \(Int(width))"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }

    func testListSummaryAdaptationPreservesPhoneLayout() {
        #if os(iOS)
        XCTAssertEqual(AdaptiveListSummary.usesAdaptiveLayout, UIDevice.current.userInterfaceIdiom == .pad)
        #else
        XCTAssertTrue(AdaptiveListSummary.usesAdaptiveLayout)
        #endif
    }

    func testBillingPlanComparisonRendersAtCompactAndWideWidths() throws {
        let billing = BillingStore(configuration: .current)
        billing.apply(overview: BillingOverview(
            plans: [], status: nil,
            entitlements: BackendBillingEntitlements(
                productCode: "kanban_tasker", accountId: "contrast-fixture", planCode: "free",
                subscriptionStatus: "inactive", features: [:]
            ),
            usageSummary: nil, storageUsage: nil, aiCredits: nil
        ))
        if AppConfiguration.independent {
            XCTAssertEqual(billing.independentPlan?.name, "free")
            XCTAssertEqual(billing.planResolution, .unknown)
        } else {
            XCTAssertTrue(billing.isFreeCloudPlan)
        }
        for scheme in [ColorScheme.light, .dark] {
            for width: CGFloat in [320, 760] {
                for size in [DynamicTypeSize.large, .accessibility3] {
                    let renderer = ImageRenderer(content:
                        BillingPlanComparisonView()
                            .environment(billing)
                            .environment(\.colorScheme, scheme)
                            .environment(\.dynamicTypeSize, size)
                            .padding(16)
                            .frame(width: width)
                            .background(scheme == .dark ? Color.black : Color.white)
                    )
                    #if os(iOS)
                    let image = try XCTUnwrap(renderer.uiImage)
                    #else
                    let image = try XCTUnwrap(renderer.nsImage)
                    #endif
                    XCTAssertEqual(image.size.width, width, accuracy: 1)
                    XCTAssertGreaterThan(image.size.height, 300)
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "Plans \(scheme) width \(Int(width)) \(size)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }

    func testBillingSecondaryTextContrastOnGroupedSurfaces() throws {
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            let color = BillingSecondaryTextStyle().resolve(in: environment)
            let components: (Double, Double, Double)
            #if os(iOS)
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            XCTAssertTrue(UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha))
            XCTAssertEqual(alpha, 1)
            components = (Double(red), Double(green), Double(blue))
            #else
            let rgb = try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB))
            XCTAssertEqual(rgb.alphaComponent, 1)
            components = (Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent))
            #endif
            func linear(_ value: Double) -> Double {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            let luminance = 0.2126 * linear(components.0)
                + 0.7152 * linear(components.1) + 0.0722 * linear(components.2)
            // Include the gray grouped surfaces, not only pure white/black.
            for background in scheme == .light ? [1.0, 0.95, 0.90] : [0.0, 0.12, 0.18] {
                let backgroundLuminance = linear(background)
                let contrast = (max(luminance, backgroundLuminance) + 0.05)
                    / (min(luminance, backgroundLuminance) + 0.05)
                XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(scheme), background \(background)")
            }
        }
    }

    func testPhoneAlwaysKeepsTabNavigation() {
        let compact = KTPlatformContext(deviceClass: .phone, layoutWidth: .compact)
        let regular = KTPlatformContext(deviceClass: .phone, layoutWidth: .regular)

        let compactUsesSidebar = compact.usesSidebarNavigation
        let regularUsesSidebar = regular.usesSidebarNavigation
        let compactIsDesktop = compact.isDesktop

        XCTAssertFalse(compactUsesSidebar)
        XCTAssertFalse(regularUsesSidebar)
        XCTAssertFalse(compactIsDesktop)
    }

    func testTabletNavigationAdaptsToWindowWidth() {
        let compact = KTPlatformContext(deviceClass: .tablet, layoutWidth: .compact)
        let regular = KTPlatformContext(deviceClass: .tablet, layoutWidth: .regular)

        let compactUsesSidebar = compact.usesSidebarNavigation
        let regularUsesSidebar = regular.usesSidebarNavigation
        let regularIsDesktop = regular.isDesktop

        XCTAssertFalse(compactUsesSidebar)
        XCTAssertTrue(regularUsesSidebar)
        XCTAssertFalse(regularIsDesktop)
    }

    func testDesktopAlwaysUsesSidebarNavigation() {
        let desktop = KTPlatformContext(deviceClass: .desktop, layoutWidth: .regular)

        let usesSidebar = desktop.usesSidebarNavigation
        let isDesktop = desktop.isDesktop

        XCTAssertTrue(usesSidebar)
        XCTAssertTrue(isDesktop)
    }

    func testCurrentBillingModalLoadsProductsWithoutInvalidatingWorkspaceAccess() {
        let strategy = SubscriptionInitialLoadPolicy.resolve(
            presentationContext: .modal,
            overviewState: .current
        )

        XCTAssertEqual(strategy, .productsOnly)
    }

    func testNoncurrentBillingModalStillPerformsAuthoritativeRefresh() {
        let unavailableIssue = BillingAvailabilityIssue(
            message: "Billing is temporarily unavailable.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: nil
        )
        let noncurrentStates: [BillingOverviewState] = [
            .disabled,
            .unresolved,
            .refreshing,
            .unavailable(unavailableIssue)
        ]

        for state in noncurrentStates {
            let strategy = SubscriptionInitialLoadPolicy.resolve(
                presentationContext: .modal,
                overviewState: state
            )

            XCTAssertEqual(strategy, .refreshBillingAndWorkspaceAccess)
        }
    }

    func testStandalonePlansPageKeepsFullRefreshBehavior() {
        let strategy = SubscriptionInitialLoadPolicy.resolve(
            presentationContext: .standalone,
            overviewState: .current
        )

        XCTAssertEqual(strategy, .refreshBillingAndWorkspaceAccess)
    }

    func testFeedbackSheetKeepsNativeFormOnPhoneAndTablet() {
        let contexts = [
            KTPlatformContext(deviceClass: .phone, layoutWidth: .compact),
            KTPlatformContext(deviceClass: .phone, layoutWidth: .regular),
            KTPlatformContext(deviceClass: .tablet, layoutWidth: .compact),
            KTPlatformContext(deviceClass: .tablet, layoutWidth: .regular)
        ]

        for context in contexts {
            let policy = SendFeedbackLayoutPolicy.resolve(for: context)

            XCTAssertEqual(policy.contentStyle, .nativeForm)
            XCTAssertFalse(policy.showsFormTitle(at: .large))
            XCTAssertFalse(policy.showsFormTitle(at: .xxxLarge))
            XCTAssertTrue(policy.showsFormTitle(at: .accessibility1))
            XCTAssertTrue(policy.showsFormTitle(at: .accessibility5))
            XCTAssertNil(policy.sheetBounds)
            XCTAssertNil(policy.contentMaximumWidth)
            XCTAssertEqual(policy.editorMinimumHeight, 150)
            XCTAssertNil(policy.editorMaximumHeight)
        }
    }

    func testFeedbackSheetUsesBoundedStackedLayoutOnDesktop() throws {
        let policy = SendFeedbackLayoutPolicy.resolve(
            for: KTPlatformContext(deviceClass: .desktop, layoutWidth: .regular)
        )
        let bounds = try XCTUnwrap(policy.sheetBounds)
        let contentMaximumWidth = try XCTUnwrap(policy.contentMaximumWidth)
        let editorMaximumHeight = try XCTUnwrap(policy.editorMaximumHeight)

        XCTAssertEqual(policy.contentStyle, .desktopStackedScroll)
        XCTAssertFalse(policy.showsFormTitle(at: .large))
        XCTAssertFalse(policy.showsFormTitle(at: .accessibility5))
        XCTAssertLessThanOrEqual(bounds.minimumWidth, bounds.idealWidth)
        XCTAssertLessThanOrEqual(bounds.idealWidth, bounds.maximumWidth)
        XCTAssertLessThanOrEqual(bounds.minimumHeight, bounds.idealHeight)
        XCTAssertLessThanOrEqual(bounds.idealHeight, bounds.maximumHeight)
        XCTAssertGreaterThan(contentMaximumWidth, 0)
        XCTAssertLessThanOrEqual(
            contentMaximumWidth + (policy.horizontalPadding * 2),
            bounds.maximumWidth
        )
        XCTAssertLessThanOrEqual(policy.editorMinimumHeight, editorMaximumHeight)
    }

    func testFeedbackSheetDesktopLayoutDoesNotLeakToRegularWidthTablet() {
        let tabletPolicy = SendFeedbackLayoutPolicy.resolve(
            for: KTPlatformContext(deviceClass: .tablet, layoutWidth: .regular)
        )

        XCTAssertEqual(tabletPolicy.contentStyle, .nativeForm)
        XCTAssertNil(tabletPolicy.sheetBounds)
    }

    func testFeedbackSheetDesktopEditorUsesStableBoundedPresentationAtEveryWindowWidth() throws {
        for layoutWidth in [KTLayoutWidth.compact, .regular] {
            let policy = SendFeedbackLayoutPolicy.resolve(
                for: KTPlatformContext(deviceClass: .desktop, layoutWidth: layoutWidth)
            )
            let bounds = try XCTUnwrap(policy.sheetBounds)

            XCTAssertEqual(policy.contentStyle, .desktopStackedScroll)
            XCTAssertEqual(policy.editorMinimumHeight, 180)
            XCTAssertEqual(policy.editorMaximumHeight, 180)
            XCTAssertEqual(policy.contentMaximumWidth, 680)
            XCTAssertEqual(policy.horizontalPadding, 24)
            XCTAssertEqual(policy.sectionSpacing, 16)
            XCTAssertEqual(bounds.minimumWidth, 620)
            XCTAssertEqual(bounds.idealWidth, 720)
            XCTAssertEqual(bounds.maximumWidth, 820)
            XCTAssertEqual(bounds.minimumHeight, 600)
            XCTAssertEqual(bounds.idealHeight, 720)
            XCTAssertEqual(bounds.maximumHeight, 820)
        }
    }

    func testTagCatalogRowVisibilityAdmitsPartialEdgesButNotOffscreenRows() {
        let viewport = CGRect(x: 100, y: 200, width: 500, height: 300)
        XCTAssertTrue(TagCatalogRowVisibility.isVisible(CGRect(x: 100, y: 180, width: 500, height: 44), in: viewport))
        XCTAssertTrue(TagCatalogRowVisibility.isVisible(CGRect(x: 100, y: 499, width: 500, height: 44), in: viewport))
        XCTAssertFalse(TagCatalogRowVisibility.isVisible(CGRect(x: 100, y: 500, width: 500, height: 44), in: viewport))
        XCTAssertFalse(TagCatalogRowVisibility.isVisible(CGRect(x: 100, y: 100, width: 500, height: 44), in: viewport))
        XCTAssertFalse(TagCatalogRowVisibility.isVisible(CGRect(x: 700, y: 220, width: 500, height: 44), in: viewport))
    }

    func testTagCatalogRowVisibilityRejectsUnmeasuredAndCollapsedGeometry() {
        let row = CGRect(x: 0, y: 0, width: 400, height: 44)
        XCTAssertFalse(TagCatalogRowVisibility.isVisible(row, in: .null))
        XCTAssertFalse(TagCatalogRowVisibility.isVisible(.null, in: row))
        XCTAssertFalse(TagCatalogRowVisibility.isVisible(row, in: .zero))
        XCTAssertFalse(TagCatalogRowVisibility.isVisible(.zero, in: row))
    }

    func testTagsDesktopLayoutUsesNarrowAndNormalHorizontalPadding() {
        let narrow = TagsDesktopLayoutPolicy.resolve(for: 639)
        let normal = TagsDesktopLayoutPolicy.resolve(for: 640)
        let wide = TagsDesktopLayoutPolicy.resolve(for: 1_200)

        XCTAssertEqual(narrow.maximumContentWidth, 1_600)
        XCTAssertEqual(narrow.horizontalPadding, 16)
        XCTAssertEqual(normal.maximumContentWidth, 1_600)
        XCTAssertEqual(normal.horizontalPadding, 24)
        XCTAssertEqual(wide.maximumContentWidth, 1_600)
        XCTAssertEqual(wide.horizontalPadding, 32)
        XCTAssertEqual(narrow.catalogWidth(for: 639), 607)
        XCTAssertEqual(normal.catalogWidth(for: 640), 592)
        XCTAssertEqual(wide.catalogWidth(for: 1_200), 1_136)
        XCTAssertEqual(wide.catalogWidth(for: 1_800), 1_536)
        XCTAssertEqual(TagsDesktopLayoutPolicy.catalogCornerRadius, 10)
        XCTAssertEqual(TagsDesktopLayoutPolicy.preferredCatalogHeight(rowCount: 0), 2)
        XCTAssertEqual(TagsDesktopLayoutPolicy.preferredCatalogHeight(rowCount: 9), 398)
        XCTAssertFalse(TagsPresentationPolicy.usesBoundedSheet(showsDoneButton: false))
        XCTAssertTrue(TagsPresentationPolicy.usesBoundedSheet(showsDoneButton: true))
    }

    func testTagCatalogSortsNamesNaturallyAndUsesIDToBreakNameTies() {
        let presentation = TagCatalogPresentation.resolve(
            catalog: [
                tag(id: 20, name: "Tag 10"),
                tag(id: 9, name: "Tag 2"),
                tag(id: 7, name: "Tag 2")
            ],
            query: "",
            isLoading: false,
            errorMessage: nil
        )

        XCTAssertEqual(presentation.state, .catalog)
        XCTAssertEqual(presentation.visibleTags.map(\.id), [7, 9, 20])
        XCTAssertEqual(presentation.countText, "3 tags")
    }

    func testTagCatalogFiltersTrimmedQueryAndReportsVisibleAndTotalCounts() {
        let catalog = [
            tag(id: 1, name: "Alpha"),
            tag(id: 2, name: "Alpine"),
            tag(id: 3, name: "Beta")
        ]

        let filtered = TagCatalogPresentation.resolve(
            catalog: catalog,
            query: "  Al  ",
            isLoading: false,
            errorMessage: nil
        )
        let singular = TagCatalogPresentation.resolve(
            catalog: [tag(id: 4, name: "Only")],
            query: "",
            isLoading: false,
            errorMessage: nil
        )

        XCTAssertEqual(filtered.state, .catalog)
        XCTAssertEqual(filtered.visibleTags.map(\.name), ["Alpha", "Alpine"])
        XCTAssertEqual(filtered.countText, "2 of 3 tags")
        XCTAssertEqual(singular.countText, "1 tag")
    }

    func testTagCatalogShowsInitialLoadingStateWithoutCachedContent() {
        let presentation = TagCatalogPresentation.resolve(
            catalog: [],
            query: "",
            isLoading: true,
            errorMessage: nil
        )

        XCTAssertEqual(presentation.state, .loading)
        XCTAssertTrue(presentation.visibleTags.isEmpty)
        XCTAssertEqual(presentation.countText, "Loading tags")
        XCTAssertTrue(presentation.showsRefreshProgress)
        XCTAssertNil(presentation.warningMessage)
    }

    func testTagCatalogRefreshKeepsCachedContentVisible() {
        let presentation = TagCatalogPresentation.resolve(
            catalog: [tag(id: 1, name: "Cached")],
            query: "",
            isLoading: true,
            errorMessage: nil
        )

        XCTAssertEqual(presentation.state, .catalog)
        XCTAssertEqual(presentation.visibleTags.map(\.name), ["Cached"])
        XCTAssertEqual(presentation.countText, "1 tag")
        XCTAssertTrue(presentation.showsRefreshProgress)
        XCTAssertNil(presentation.warningMessage)
    }

    func testTagCatalogShowsEmptyStateAfterLoadingCompletes() {
        let presentation = TagCatalogPresentation.resolve(
            catalog: [],
            query: "",
            isLoading: false,
            errorMessage: nil
        )

        XCTAssertEqual(presentation.state, .empty)
        XCTAssertTrue(presentation.visibleTags.isEmpty)
        XCTAssertEqual(presentation.countText, "0 tags")
        XCTAssertFalse(presentation.showsRefreshProgress)
        XCTAssertNil(presentation.warningMessage)
    }

    func testTagCatalogShowsNoResultsForTrimmedQuery() {
        let presentation = TagCatalogPresentation.resolve(
            catalog: [tag(id: 1, name: "Alpha")],
            query: "  Missing  ",
            isLoading: false,
            errorMessage: nil
        )

        XCTAssertEqual(presentation.state, .noResults(query: "Missing"))
        XCTAssertTrue(presentation.visibleTags.isEmpty)
        XCTAssertEqual(presentation.countText, "0 of 1 tags")
        XCTAssertFalse(presentation.showsRefreshProgress)
        XCTAssertNil(presentation.warningMessage)
    }

    func testTagCatalogFailureWithoutCachedContentIsUnavailable() {
        let presentation = TagCatalogPresentation.resolve(
            catalog: [],
            query: "",
            isLoading: false,
            errorMessage: "Could not load tags."
        )

        XCTAssertEqual(presentation.state, .unavailable(message: "Could not load tags."))
        XCTAssertTrue(presentation.visibleTags.isEmpty)
        XCTAssertEqual(presentation.countText, "Tags unavailable")
        XCTAssertFalse(presentation.showsRefreshProgress)
        XCTAssertNil(presentation.warningMessage)
    }

    func testTagCatalogFailureKeepsCachedContentAndShowsWarning() {
        let presentation = TagCatalogPresentation.resolve(
            catalog: [tag(id: 1, name: "Cached")],
            query: "",
            isLoading: false,
            errorMessage: "Refresh failed."
        )

        XCTAssertEqual(presentation.state, .catalog)
        XCTAssertEqual(presentation.visibleTags.map(\.name), ["Cached"])
        XCTAssertEqual(presentation.countText, "1 tag")
        XCTAssertFalse(presentation.showsRefreshProgress)
        XCTAssertEqual(presentation.warningMessage, "Refresh failed.")
    }

    func testTagCatalogSelectionClearsWhenTheSelectedTagIsNotVisible() {
        XCTAssertNil(
            TagCatalogSelectionPolicy.reconciledSelection(
                2,
                visibleTagIDs: [1, 3]
            )
        )
        XCTAssertEqual(
            TagCatalogSelectionPolicy.reconciledSelection(
                2,
                visibleTagIDs: [1, 2, 3]
            ),
            2
        )
    }

    func testTagCatalogKeyboardTargetNeverReturnsAnInvisibleSelection() {
        XCTAssertNil(
            TagCatalogSelectionPolicy.keyboardTargetID(
                selectedTagID: 8,
                visibleTagIDs: [3, 5]
            )
        )
        XCTAssertEqual(
            TagCatalogSelectionPolicy.keyboardTargetID(
                selectedTagID: 5,
                visibleTagIDs: [3, 5]
            ),
            5
        )
    }

    func testTagCatalogKeepsAQueryWhenSavedTagStillMatches() {
        let state = TagCatalogSelectionPolicy.revealSavedTag(
            tag(id: 7, name: "Planning"),
            currentQuery: "  plan  "
        )

        XCTAssertEqual(state.query, "  plan  ")
        XCTAssertEqual(state.selectedTagID, 7)
    }

    func testTagCatalogClearsAQueryBeforeSelectingANonmatchingSavedTag() {
        let state = TagCatalogSelectionPolicy.revealSavedTag(
            tag(id: 9, name: "Released"),
            currentQuery: "Planning"
        )

        XCTAssertEqual(state.query, "")
        XCTAssertEqual(state.selectedTagID, 9)
    }

    func testTaskEditorDesktopWorkspaceCardOnlyAppearsForCrossWorkspaceTasks() {
        XCTAssertFalse(
            TaskEditorDesktopLayoutPolicy.showsWorkspaceContext(
                editorUsesSelectedWorkspace: true
            )
        )
        XCTAssertTrue(
            TaskEditorDesktopLayoutPolicy.showsWorkspaceContext(
                editorUsesSelectedWorkspace: false
            )
        )
    }

    #if os(macOS)
    func testMacDateTimeFieldUsesWideNativeTextFieldAndStepperAndTwoWayBinding() throws {
        var value = Date(timeIntervalSince1970: 1_000)
        let binding = Binding<Date>(
            get: { value },
            set: { value = $0 }
        )
        let field = MacDateTimeField(title: "Due date and time", date: binding)
        // Install the representable so its environment values are real, not
        // SwiftUI's out-of-view defaults (diagnosed by the Xcode 27 runtime).
        let host = NSHostingView(rootView: field)
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 44)
        host.layoutSubtreeIfNeeded()
        func datePicker(in view: NSView) -> NSDatePicker? {
            if let picker = view as? NSDatePicker { return picker }
            return view.subviews.lazy.compactMap { datePicker(in: $0) }.first
        }
        let picker = try XCTUnwrap(datePicker(in: host))
        let coordinator = try XCTUnwrap(picker.target as? MacDateTimeField.Coordinator)

        XCTAssertEqual(MacDateTimeField.preferredWidth, 320)
        XCTAssertEqual(MacDateTimeField.rowHeight, 44)
        XCTAssertEqual(picker.datePickerStyle, .textFieldAndStepper)
        XCTAssertEqual(picker.datePickerMode, .single)
        XCTAssertTrue(picker.datePickerElements.contains(.yearMonthDay))
        XCTAssertTrue(picker.datePickerElements.contains(.hourMinute))
        XCTAssertTrue(picker.isContinuous)
        XCTAssertTrue(picker.isEnabled)
        XCTAssertTrue(picker.target === coordinator)
        XCTAssertEqual(picker.action, #selector(MacDateTimeField.Coordinator.dateChanged(_:)))
        XCTAssertEqual(picker.accessibilityLabel(), "Due date and time")

        let nextValue = Date(timeIntervalSince1970: 2_000)
        picker.dateValue = nextValue
        coordinator.dateChanged(picker)

        XCTAssertEqual(value, nextValue)

        let container = MacDateTimeField.ContainerView(
            frame: NSRect(x: 0, y: 0, width: 320, height: 44)
        )
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.intrinsicContentSize.width, 320)
        XCTAssertEqual(container.intrinsicContentSize.height, 44)
        XCTAssertEqual(
            container.datePicker.alignmentRect(forFrame: container.datePicker.frame).width,
            320,
            accuracy: 0.5
        )
    }
    func testMacDateTimeFieldPreservesDSTInstantsAcrossTimezoneAndLocaleEnvironments() throws {
        let parser = ISO8601DateFormatter()
        let firstFold = try XCTUnwrap(parser.date(from: "2026-11-01T05:30:00Z"))
        let secondFold = try XCTUnwrap(parser.date(from: "2026-11-01T06:30:00Z"))
        let spring = try XCTUnwrap(parser.date(from: "2026-03-08T07:30:00Z"))
        for zoneName in ["America/Detroit", "UTC", "Asia/Tokyo"] {
            let zone = try XCTUnwrap(TimeZone(identifier: zoneName))
            for localeName in ["en_US", "en_GB"] {
                var value = firstFold
                let field = MacDateTimeField(title: "Due date and time",
                    date: Binding(get: { value }, set: { value = $0 }))
                    .environment(\.timeZone, zone)
                    .environment(\.locale, Locale(identifier: localeName))
                let host = NSHostingView(rootView: field)
                host.frame = NSRect(x: 0, y: 0, width: 320, height: 44)
                host.layoutSubtreeIfNeeded()
                func findPicker(in view: NSView) -> NSDatePicker? {
                    if let picker = view as? NSDatePicker { return picker }
                    return view.subviews.lazy.compactMap { findPicker(in: $0) }.first
                }
                let picker = try XCTUnwrap(findPicker(in: host))
                let coordinator = try XCTUnwrap(picker.target as? MacDateTimeField.Coordinator)
                XCTAssertEqual(picker.timeZone, zone)
                XCTAssertEqual(picker.locale?.identifier, localeName)
                XCTAssertEqual(picker.dateValue, firstFold)
                for instant in [secondFold, spring] {
                    picker.dateValue = instant
                    coordinator.dateChanged(picker)
                    XCTAssertEqual(value, instant, "Native picker must not reinterpret an absolute instant")
                    XCTAssertEqual(picker.dateValue, instant)
                }
                XCTAssertEqual(secondFold.timeIntervalSince(firstFold), 3_600)
                // AppKit's bezel extends beyond its layout alignment rect;
                // compare the same content bounds used by Auto Layout.
                let aligned = picker.alignmentRect(forFrame: picker.frame)
                XCTAssertGreaterThan(aligned.width, 0)
                XCTAssertLessThanOrEqual(aligned.width, host.frame.width)
            }
        }
    }
    #endif

    func testTaskDragPayloadRoundTripsWithoutFullTaskData() throws {
        let payload = KanbanTaskDragPayload(
            workspaceId: 7,
            boardId: 11,
            taskId: 13,
            sourceColumnId: 17
        )

        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(KanbanTaskDragPayload.self, from: encoded)

        XCTAssertEqual(decoded, payload)
        XCTAssertEqual(payload.id, payload)
    }

    func testHostedWorkspaceResolverKeepsUnresolvedBillingInCheckingState() {
        let presentation = hostedWorkspacePresentation(
            workspaceState: .subscriptionRequired(message: "Subscribe."),
            billingAccess: .checking,
            billingIssue: nil
        )

        XCTAssertEqual(presentation, .checking)
        XCTAssertTrue(presentation.isChecking)
        XCTAssertFalse(presentation.showsSubscriptionActions)
    }

    func testHostedWorkspaceResolverKeepsAuthenticationFailureOutOfBillingOutageCopy() {
        let message = "Kanban could not load your account right now. Try again."
        let presentation = hostedWorkspacePresentation(
            workspaceState: .available,
            billingAccess: .checking,
            billingIssue: nil,
            accountVerificationErrorMessage: message
        )

        XCTAssertEqual(presentation, .workspaceUnavailable(message: message))
        XCTAssertTrue(presentation.isTemporarilyUnavailable)
        XCTAssertFalse(presentation.isBillingUnavailable)
        XCTAssertFalse(presentation.showsSubscriptionActions)
    }

    func testHostedWorkspaceResolverGivesBillingFailureHighestPrecedence() {
        let issue = BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: "billing-trace"
        )
        let presentation = hostedWorkspacePresentation(
            workspaceState: .subscriptionRequired(message: "Subscribe."),
            billingAccess: .unavailable,
            billingIssue: issue,
            revalidationState: .failed(message: "Workspace failed.")
        )

        XCTAssertEqual(presentation, .billingUnavailable(message: issue.message))
        XCTAssertTrue(presentation.blocksWorkspaceContent)
        XCTAssertTrue(presentation.isBillingUnavailable)
        XCTAssertFalse(presentation.showsSubscriptionActions)
    }

    func testHostedWorkspaceResolverKeepsWorkspaceBillingOutageAuthoritativeDuringRevalidation() {
        let staleIssue = BillingAvailabilityIssue(
            message: "Stale Billing outage.",
            statusCode: 503,
            code: "billing_service_unavailable",
            traceId: nil
        )

        XCTAssertEqual(
            hostedWorkspacePresentation(
                workspaceState: .billingUnavailable(staleIssue),
                billingAccess: .allowed,
                billingIssue: nil,
                revalidationState: .checking
            ),
            .checking
        )
        XCTAssertEqual(
            hostedWorkspacePresentation(
                workspaceState: .billingUnavailable(staleIssue),
                billingAccess: .allowed,
                billingIssue: nil,
                revalidationState: .failed(message: "Kanban could not refresh the workspace.")
            ),
            .billingUnavailable(message: staleIssue.message)
        )
    }

    func testHostedWorkspaceResolverOnlyOffersPlansForAuthoritativeDenial() {
        let presentation = hostedWorkspacePresentation(
            workspaceState: .available,
            billingAccess: .requiresPersonal,
            billingIssue: nil
        )

        XCTAssertEqual(
            presentation,
            .subscriptionRequired(message: AppConfiguration.independent
                ? "This account does not have workspace access on this server."
                : "This workspace requires an active Personal plan.")
        )
        XCTAssertTrue(presentation.blocksWorkspaceContent)
        XCTAssertTrue(presentation.showsSubscriptionActions)
        XCTAssertFalse(presentation.isTemporarilyUnavailable)
    }

    func testHostedWorkspaceResolverLetsCurrentSubscriptionDenialReplaceStaleOutage() {
        let staleIssue = BillingAvailabilityIssue(
            message: "Billing status is temporarily unavailable. Try again shortly.",
            statusCode: 402,
            code: "billing_service_unavailable",
            traceId: nil
        )

        let presentation = hostedWorkspacePresentation(
            workspaceState: .billingUnavailable(staleIssue),
            billingAccess: .requiresPersonal,
            billingIssue: nil
        )

        XCTAssertEqual(
            presentation,
            .subscriptionRequired(message: AppConfiguration.independent
                ? "This account does not have workspace access on this server."
                : "This workspace requires an active Personal plan.")
        )
        XCTAssertTrue(presentation.showsSubscriptionActions)
        XCTAssertFalse(presentation.isTemporarilyUnavailable)
    }

    func testHostedWorkspaceResolverAllowsOnlyFullyValidatedAccess() {
        let presentation = hostedWorkspacePresentation(
            workspaceState: .available,
            billingAccess: .allowed,
            billingIssue: nil
        )

        XCTAssertEqual(presentation, .available)
        XCTAssertFalse(presentation.blocksWorkspaceContent)
        XCTAssertFalse(presentation.showsSubscriptionActions)
    }

    #if os(macOS)
    private func makeMacDropTrace(
        taskID: Int = 13,
        token: Int = 1
    ) -> KanbanDropTrace {
        KanbanDropTrace(
            token: token,
            taskID: taskID,
            startUptime: 0
        )
    }

    private func makeMacDragPayload(
        taskID: Int = 13,
        sourceColumnID: Int = 17
    ) -> KanbanTaskDragPayload {
        KanbanTaskDragPayload(
            workspaceId: 7,
            boardId: 11,
            taskId: taskID,
            sourceColumnId: sourceColumnID
        )
    }

    func testMacDropStateBeginsDragAndUpdatesVisualTarget() throws {
        let payload = makeMacDragPayload()
        let trace = makeMacDropTrace()
        let target = KanbanTaskMacDropTarget(
            columnID: 19,
            beforeTaskID: 23,
            location: CGPoint(x: 140, y: 220)
        )
        var state = KanbanTaskMacDropState()

        state.beginDrag(payload, trace: trace)
        let drag = try XCTUnwrap(state.activeDrag)

        XCTAssertEqual(drag.payload, payload)
        XCTAssertEqual(drag.trace, trace)
        XCTAssertEqual(state.acceptableDrag, drag)
        XCTAssertTrue(
            state.updateTarget(
                dragID: drag.id,
                target: target
            )
        )
        XCTAssertEqual(state.visualTarget, target)
        XCTAssertEqual(
            state.visualTarget?.location,
            CGPoint(x: 140, y: 220)
        )
        XCTAssertFalse(
            state.updateTarget(
                dragID: UUID(),
                target: target
            )
        )
    }

    func testMacDropStateTracksLatestLiveGhostLocation() throws {
        var state = KanbanTaskMacDropState()
        state.beginDrag(
            makeMacDragPayload(),
            trace: makeMacDropTrace()
        )
        let drag = try XCTUnwrap(state.activeDrag)

        XCTAssertTrue(
            state.updateTarget(
                dragID: drag.id,
                target: KanbanTaskMacDropTarget(
                    columnID: 19,
                    beforeTaskID: 23,
                    location: CGPoint(x: 120, y: 180)
                )
            )
        )
        XCTAssertTrue(
            state.updateTarget(
                dragID: drag.id,
                target: KanbanTaskMacDropTarget(
                    columnID: 19,
                    beforeTaskID: 23,
                    location: CGPoint(x: 132, y: 206)
                )
            )
        )

        XCTAssertEqual(
            state.visualTarget,
            KanbanTaskMacDropTarget(
                columnID: 19,
                beforeTaskID: 23,
                location: CGPoint(x: 132, y: 206)
            )
        )
    }

    func testMacDropStateClearsOnlyMatchingColumnTarget() throws {
        let target = KanbanTaskMacDropTarget(
            columnID: 19,
            beforeTaskID: 23
        )
        var state = KanbanTaskMacDropState()

        state.beginDrag(
            makeMacDragPayload(),
            trace: makeMacDropTrace()
        )
        let drag = try XCTUnwrap(state.activeDrag)
        XCTAssertTrue(
            state.updateTarget(
                dragID: drag.id,
                target: target
            )
        )

        state.clearTarget(columnID: 20)

        XCTAssertEqual(state.visualTarget, target)
        XCTAssertEqual(state.activeDrag, drag)

        state.clearTarget(columnID: 19)

        XCTAssertNil(state.visualTarget)
        XCTAssertEqual(state.activeDrag, drag)
    }

    func testMacDropStateReleaseClearsOnlyMatchingDragVisuals() throws {
        let target = KanbanTaskMacDropTarget(
            columnID: 19,
            beforeTaskID: 23
        )
        var state = KanbanTaskMacDropState()

        state.beginDrag(
            makeMacDragPayload(),
            trace: makeMacDropTrace()
        )
        let drag = try XCTUnwrap(state.activeDrag)
        XCTAssertTrue(
            state.updateTarget(
                dragID: drag.id,
                target: target
            )
        )

        state.clearVisualTarget(dragID: UUID())
        XCTAssertEqual(state.visualTarget, target)

        state.clearVisualTarget(dragID: drag.id)
        XCTAssertNil(state.visualTarget)
        XCTAssertEqual(state.activeDrag, drag)
    }

    func testMacDropStateClaimsEachDragExactlyOnce() throws {
        let target = KanbanTaskMacDropTarget(
            columnID: 19,
            beforeTaskID: 23
        )
        var state = KanbanTaskMacDropState()

        state.beginDrag(
            makeMacDragPayload(),
            trace: makeMacDropTrace()
        )
        let drag = try XCTUnwrap(state.activeDrag)
        XCTAssertTrue(
            state.updateTarget(
                dragID: drag.id,
                target: target
            )
        )

        XCTAssertFalse(state.claim(dragID: UUID()))
        XCTAssertTrue(state.claim(dragID: drag.id))
        XCTAssertFalse(state.claim(dragID: drag.id))
        XCTAssertNil(state.acceptableDrag)
        XCTAssertNil(state.visualTarget)
        XCTAssertFalse(state.didCommit(dragID: drag.id))
    }

    func testMacDropStateFinishTracksCommitAndOneShotRenderTrace() throws {
        let trace = makeMacDropTrace()
        var state = KanbanTaskMacDropState()

        state.beginDrag(
            makeMacDragPayload(),
            trace: trace
        )
        let drag = try XCTUnwrap(state.activeDrag)
        XCTAssertTrue(state.claim(dragID: drag.id))

        state.finishPerform(
            dragID: drag.id,
            didMove: true,
            destinationColumnID: 19
        )

        XCTAssertTrue(state.didCommit(dragID: drag.id))
        XCTAssertNil(
            state.takeRenderTrace(taskID: 13, columnID: 20)
        )
        XCTAssertEqual(
            state.takeRenderTrace(taskID: 13, columnID: 19),
            trace
        )
        XCTAssertNil(
            state.takeRenderTrace(taskID: 13, columnID: 19)
        )
    }

    func testMacDropStateFailedMoveDoesNotCreateRenderTrace() throws {
        var state = KanbanTaskMacDropState()

        state.beginDrag(
            makeMacDragPayload(),
            trace: makeMacDropTrace()
        )
        let drag = try XCTUnwrap(state.activeDrag)
        XCTAssertTrue(state.claim(dragID: drag.id))

        state.finishPerform(
            dragID: drag.id,
            didMove: false,
            destinationColumnID: 19
        )

        XCTAssertFalse(state.didCommit(dragID: drag.id))
        XCTAssertNil(
            state.takeRenderTrace(taskID: 13, columnID: 19)
        )
    }

    func testMacDropStateStaleTransferCompletionCannotClearNewerDrag() throws {
        var state = KanbanTaskMacDropState()

        state.beginDrag(
            makeMacDragPayload(),
            trace: makeMacDropTrace()
        )
        let firstDrag = try XCTUnwrap(state.activeDrag)

        let secondPayload = makeMacDragPayload(
            taskID: 29,
            sourceColumnID: 31
        )
        let secondTrace = makeMacDropTrace(
            taskID: 29,
            token: 2
        )
        let secondTarget = KanbanTaskMacDropTarget(
            columnID: 37,
            beforeTaskID: nil
        )
        state.beginDrag(secondPayload, trace: secondTrace)
        let secondDrag = try XCTUnwrap(state.activeDrag)
        XCTAssertTrue(
            state.updateTarget(
                dragID: secondDrag.id,
                target: secondTarget
            )
        )

        state.completeTransfer(dragID: firstDrag.id)

        XCTAssertEqual(state.activeDrag, secondDrag)
        XCTAssertEqual(state.acceptableDrag, secondDrag)
        XCTAssertEqual(state.visualTarget, secondTarget)

        state.completeTransfer(dragID: secondDrag.id)

        XCTAssertNil(state.activeDrag)
        XCTAssertNil(state.acceptableDrag)
        XCTAssertNil(state.visualTarget)
    }

    func testMacDragProviderAdvertisesAndLoadsCustomPayload() async throws {
        let payload = makeMacDragPayload()
        let provider = KanbanTaskMacDragProvider.make(for: payload)
        let typeIdentifier = UTType.kanbanTaskDragPayload.identifier

        XCTAssertTrue(
            provider.registeredTypeIdentifiers.contains(typeIdentifier)
        )

        let data: Data = try await withCheckedThrowingContinuation {
            continuation in
            provider.loadDataRepresentation(
                forTypeIdentifier: typeIdentifier
            ) { data, error in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(
                        throwing: error ?? CocoaError(.fileReadUnknown)
                    )
                }
            }
        }
        let decoded = try JSONDecoder().decode(
            KanbanTaskDragPayload.self,
            from: data
        )

        XCTAssertEqual(decoded, payload)
    }
    #endif

    func testTaskEditorPresentationModeKeepsItsOriginalTitle() {
        let createMode = TaskEditorPresentationMode.create
        let editMode = TaskEditorPresentationMode.edit(taskID: 42)

        XCTAssertEqual(createMode.title, "New Task")
        XCTAssertEqual(editMode.title, "Task Details")
    }

    #if os(macOS)
    func testMacNewTaskUsesLiveRouteWhilePreviousPageStillOwnsFocus() {
        var route = AppSplitNavigationState(page: .scheduler)
        var drafts: [String] = []
        let context = WorkspaceCommandContext(
            pages: AppPage.primaryPages, navigation: Binding(get: { route }, set: { route = $0 }),
            navigate: { route.selectPage($0) }, newTask: { drafts.append("plain") })
        let scheduler = PageTaskCommand(route: route, enabled: true) { drafts.append("start") }
        context.taskAction(for: scheduler)?()
        context.navigate(.today)
        context.taskAction(for: scheduler)?()
        context.navigate(.calendar)
        XCTAssertNil(context.taskAction(for: scheduler))
        XCTAssertNil(context.taskAction(for: nil))
        let calendar = PageTaskCommand(route: route, enabled: true) { drafts.append("due") }
        context.taskAction(for: calendar)?()
        context.navigate(.today)
        context.taskAction(for: calendar)?()
        XCTAssertEqual(drafts, ["start", "plain", "due", "plain"])
    }

    func testMacNewTaskHonorsBoardIdentityAndDisabledState() {
        let route = AppSplitNavigationState(page: .boards, selectedBoardID: 42)
        let context = WorkspaceCommandContext(pages: [.boards], navigation: .constant(route),
                                              navigate: { _ in }, newTask: { XCTFail("Unexpected fallback") })
        let other = AppSplitNavigationState(page: .boards, selectedBoardID: 41)
        XCTAssertNil(context.taskAction(for: PageTaskCommand(route: other, enabled: true) {}))
        XCTAssertNil(context.taskAction(for: PageTaskCommand(route: route, enabled: false) {}))
        XCTAssertNotNil(context.taskAction(for: PageTaskCommand(route: route, enabled: true) {}))
    }
    #endif

    func testSplitNavigationOpensAndClosesBoardWithoutTypedPath() {
        var navigation = AppSplitNavigationState()

        navigation.openBoard(42)

        XCTAssertEqual(navigation.page, .boards)
        XCTAssertEqual(navigation.selectedBoardID, 42)

        navigation.closeBoard()

        XCTAssertEqual(navigation.page, .boards)
        XCTAssertNil(navigation.selectedBoardID)
    }

    func testSplitNavigationClearsBoardBeforeChangingSidebarPage() {
        var navigation = AppSplitNavigationState(page: .boards, selectedBoardID: 42)

        navigation.selectPage(.settings)

        XCTAssertEqual(navigation.page, .settings)
        XCTAssertNil(navigation.selectedBoardID)
    }

    func testSplitNavigationCanClearBoardForWorkspaceChange() {
        var navigation = AppSplitNavigationState(page: .boards, selectedBoardID: 42)

        navigation.closeBoard()

        XCTAssertEqual(navigation.page, .boards)
        XCTAssertNil(navigation.selectedBoardID)
    }

    func testTaskDropGeometryUsesCardMidpointsForExactPlacement() {
        let frames = [
            10: CGRect(x: 0, y: 100, width: 300, height: 80),
            20: CGRect(x: 0, y: 189, width: 300, height: 80),
            30: CGRect(x: 0, y: 278, width: 300, height: 80)
        ]

        XCTAssertEqual(
            TaskDropGeometry.beforeTaskID(taskIDs: [10, 20, 30], frames: frames, dropY: 120),
            10
        )
        XCTAssertEqual(
            TaskDropGeometry.beforeTaskID(taskIDs: [10, 20, 30], frames: frames, dropY: 180),
            20
        )
        XCTAssertNil(
            TaskDropGeometry.beforeTaskID(taskIDs: [10, 20, 30], frames: frames, dropY: 340)
        )
    }

    func testTaskDropPolicyRemovesDraggedTaskBeforeCalculatingSameColumnNeighbors() {
        XCTAssertEqual(
            TaskDropPolicy.neighbors(
                draggedTaskID: 20,
                requestedBeforeTaskID: 10,
                destinationTaskIDs: [10, 20, 30]
            ),
            TaskDropNeighbors(beforeTaskID: 10, afterTaskID: nil)
        )
        XCTAssertEqual(
            TaskDropPolicy.neighbors(
                draggedTaskID: 20,
                requestedBeforeTaskID: 30,
                destinationTaskIDs: [10, 20, 30]
            ),
            TaskDropNeighbors(beforeTaskID: 30, afterTaskID: 10)
        )
        XCTAssertEqual(
            TaskDropPolicy.neighbors(
                draggedTaskID: 20,
                requestedBeforeTaskID: nil,
                destinationTaskIDs: [10, 20, 30]
            ),
            TaskDropNeighbors(beforeTaskID: nil, afterTaskID: 30)
        )
    }

    func testTaskDropPolicyAcceptsCurrentBoardAndWorkspaceAcrossColumns() {
        let payload = KanbanTaskDragPayload(
            workspaceId: 7,
            boardId: 42,
            taskId: 100,
            sourceColumnId: 1
        )

        XCTAssertTrue(
            TaskDropPolicy.accepts(
                payload: payload,
                destinationBoardID: 42,
                selectedWorkspaceID: 7,
                availableTaskIDs: [100, 200]
            )
        )
    }

    func testTaskDropPolicyRejectsMissingTaskOrForeignBoardAndWorkspace() {
        let payload = KanbanTaskDragPayload(
            workspaceId: 7,
            boardId: 42,
            taskId: 100,
            sourceColumnId: 1
        )

        XCTAssertFalse(
            TaskDropPolicy.accepts(
                payload: payload,
                destinationBoardID: 42,
                selectedWorkspaceID: 7,
                availableTaskIDs: [200]
            )
        )
        XCTAssertFalse(
            TaskDropPolicy.accepts(
                payload: payload,
                destinationBoardID: 99,
                selectedWorkspaceID: 7,
                availableTaskIDs: [100]
            )
        )
        XCTAssertFalse(
            TaskDropPolicy.accepts(
                payload: payload,
                destinationBoardID: 42,
                selectedWorkspaceID: 8,
                availableTaskIDs: [100]
            )
        )
    }

    private func tag(id: Int, name: String) -> TaskTag {
        TaskTag(
            id: id,
            workspaceId: 1,
            name: name,
            normalizedName: name.lowercased(),
            colorHex: "#0A84FF",
            createdAt: nil,
            updatedAt: nil
        )
    }
}

@MainActor
private func hostedWorkspacePresentation(
    workspaceState: WorkspaceAccessState,
    billingAccess: BillingFeatureAccess,
    billingIssue: BillingAvailabilityIssue?,
    accountVerificationErrorMessage: String? = nil,
    revalidationState: HostedWorkspaceRevalidationState = .idle
) -> HostedWorkspaceAccessPresentation {
    HostedWorkspaceAccessResolver.resolve(HostedWorkspaceAccessResolver.Input(
        isAuthenticated: true,
        billingIsEnabled: true,
        billingAccess: billingAccess,
        billingIssue: billingIssue,
        accountVerificationErrorMessage: accountVerificationErrorMessage,
        workspaceState: workspaceState,
        bootstrapState: .ready,
        hasCompletedInitialAccessCheck: true,
        revalidationState: revalidationState
    )).presentation
}
