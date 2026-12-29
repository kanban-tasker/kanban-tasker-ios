import SwiftUI

/// A page owns navigation when used as a tab/sidebar root, but reuses the
/// caller's stack when pushed from More. Sheets keep their own explicit stacks.
struct PageNavigationContainer<Content: View>: View {
    let usesExistingNavigation: Bool
    @ViewBuilder var content: Content

    var body: some View {
        if usesExistingNavigation {
            content
        } else {
            NavigationStack { content }
        }
    }
}
