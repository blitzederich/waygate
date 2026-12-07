import SwiftUI
import AppKit

private struct FittingHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct FittingScroll<Content: View>: View {
    let minHeight: CGFloat
    let maxHeight: CGFloat
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat = 0

    init(minHeight: CGFloat = 40, maxHeight: CGFloat, @ViewBuilder content: @escaping () -> Content) {
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.content = content
    }

    private let focusRingInset: CGFloat = 5

    var body: some View {
        ScrollView {
            content()
                .padding(focusRingInset)
                .background(GeometryReader { g in Color.clear.preference(key: FittingHeightKey.self, value: g.size.height) })
        }
        .frame(height: SheetLayout.height(
            content: contentHeight,
            max: maxHeight + focusRingInset * 2,
            min: minHeight + focusRingInset * 2
        ))
        .padding(-focusRingInset)
        .onPreferenceChange(FittingHeightKey.self) { contentHeight = $0 }
    }
}

enum SheetLayout {
    static func height(content: CGFloat, max m: CGFloat, min floor: CGFloat = 40) -> CGFloat {
        min(Swift.max(content, floor), m)
    }

    static func screenLimit(chrome: CGFloat = 170, cap: CGFloat = 700) -> CGFloat {
        let h = NSScreen.main?.visibleFrame.height ?? 800
        return Swift.max(240, min(cap, h - chrome - 120))
    }
}
