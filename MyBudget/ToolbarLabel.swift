import SwiftUI

extension View {
    /// Draws a toolbar button's label in the primary text color, as bright as
    /// the window's other text, instead of the toolbar's dimmer default. A
    /// disabled button keeps the dimmed look. Apply it to the label, not the
    /// button: the toolbar's button style overrides a style set outside it.
    func brightToolbarLabel() -> some View {
        modifier(BrightToolbarLabel())
    }
}

private struct BrightToolbarLabel: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        // `Color.primary` is the label color itself. The hierarchical
        // `.primary` would resolve against the toolbar's grey and change
        // nothing, so a disabled button uses it to keep the toolbar's look.
        content.foregroundStyle(isEnabled ? AnyShapeStyle(Color.primary) : AnyShapeStyle(.primary))
    }
}

/// An empty item in the middle of the toolbar. The window shows no title, and
/// without one `.primaryAction` items sit right after the leading items;
/// something in the middle is what pushes them to the trailing edge. Pages
/// with nothing of their own in the middle add this.
struct TrailingActionsSpacer: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Color.clear.frame(width: 0, height: 0)
        }
    }
}
