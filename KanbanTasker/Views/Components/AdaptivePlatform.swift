import SwiftUI

#if os(iOS)
import UIKit
#endif

enum KTDeviceClass: Sendable, Equatable {
    case phone
    case tablet
    case desktop
}

enum KTLayoutWidth: Sendable, Equatable {
    case compact
    case regular
}

struct KTPlatformContext: Sendable, Equatable {
    let deviceClass: KTDeviceClass
    let layoutWidth: KTLayoutWidth

    var usesSidebarNavigation: Bool {
        switch deviceClass {
        case .phone:
            false
        case .tablet:
            layoutWidth == .regular
        case .desktop:
            true
        }
    }

    var isDesktop: Bool {
        deviceClass == .desktop
    }

    static func current(horizontalSizeClass: UserInterfaceSizeClass?) -> KTPlatformContext {
        #if os(macOS)
        return KTPlatformContext(deviceClass: .desktop, layoutWidth: .regular)
        #else
        let deviceClass: KTDeviceClass = UIDevice.current.userInterfaceIdiom == .pad ? .tablet : .phone
        let layoutWidth: KTLayoutWidth = horizontalSizeClass == .compact ? .compact : .regular
        return KTPlatformContext(deviceClass: deviceClass, layoutWidth: layoutWidth)
        #endif
    }
}

private struct KTPlatformContextKey: EnvironmentKey {
    static let defaultValue = KTPlatformContext.current(horizontalSizeClass: nil)
}

extension EnvironmentValues {
    var ktPlatformContext: KTPlatformContext {
        get { self[KTPlatformContextKey.self] }
        set { self[KTPlatformContextKey.self] = newValue }
    }
}

private struct KTAdaptiveSheetSizing: ViewModifier {
    @Environment(\.ktPlatformContext) private var platform

    let minimumWidth: CGFloat
    let idealWidth: CGFloat
    let maximumWidth: CGFloat
    let minimumHeight: CGFloat
    let idealHeight: CGFloat
    let maximumHeight: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if platform.isDesktop {
            let boundedIdealHeight = min(idealHeight, 760)
            let boundedMaximumHeight = min(maximumHeight, 820)
            content.frame(
                minWidth: minimumWidth,
                idealWidth: idealWidth,
                maxWidth: maximumWidth,
                minHeight: minimumHeight,
                idealHeight: boundedIdealHeight,
                maxHeight: boundedMaximumHeight
            )
        } else {
            content
        }
    }
}

extension View {
    /// Inset native desktop forms without changing touch-platform form chrome.
    @ViewBuilder
    func ktInsetDesktopForm() -> some View {
        #if os(macOS)
        formStyle(.grouped)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #else
        self
        #endif
    }

    func ktAdaptiveSheetSizing(
        minimumWidth: CGFloat = 520,
        idealWidth: CGFloat = 680,
        maximumWidth: CGFloat = 900,
        minimumHeight: CGFloat = 520,
        idealHeight: CGFloat = 740,
        maximumHeight: CGFloat = 1_000
    ) -> some View {
        modifier(KTAdaptiveSheetSizing(
            minimumWidth: minimumWidth,
            idealWidth: idealWidth,
            maximumWidth: maximumWidth,
            minimumHeight: minimumHeight,
            idealHeight: idealHeight,
            maximumHeight: maximumHeight
        ))
    }
}

struct KTDesktopSectionSurface<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }
}

private struct KTDesktopInputSurfaceModifier: ViewModifier {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let isFocused: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(
                Color.ktGroupedBackground,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                if isFocused {
                    shape.strokeBorder(Color.accentColor, lineWidth: 2)
                } else if colorSchemeContrast == .increased {
                    shape.strokeBorder(Color.primary.opacity(0.42), lineWidth: 1)
                } else {
                    shape.strokeBorder(.separator.opacity(0.55), lineWidth: 1)
                }
            }
    }
}

extension View {
    func ktDesktopInputSurface(
        isFocused: Bool,
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 8
    ) -> some View {
        modifier(KTDesktopInputSurfaceModifier(
            isFocused: isFocused,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding
        ))
    }
}
