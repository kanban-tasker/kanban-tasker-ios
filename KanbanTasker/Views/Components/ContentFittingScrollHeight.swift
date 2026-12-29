import SwiftUI

/// Let short choice lists fit their content without giving large, paged lists
/// an unbounded viewport. This changes layout only, not scroll identity/paging.
private struct ContentFittingScrollHeight: ViewModifier {
    let maximum: CGFloat
    @State private var contentHeight: CGFloat = 44

    func body(content: Content) -> some View {
        content
            .frame(height: min(maximum, contentHeight))
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                min(maximum, max(44, ceil(geometry.contentSize.height)))
            } action: { _, height in
                contentHeight = height
            }
    }
}

extension View {
    func ktContentFittingScrollHeight(maximum: CGFloat) -> some View {
        modifier(ContentFittingScrollHeight(maximum: maximum))
    }
}
