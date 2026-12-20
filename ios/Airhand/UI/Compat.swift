import SwiftUI

/// iOS 18 `onGeometryChange(for: CGSize.self) { $0.size } action:` 在 iOS 16 上的等价实现
private struct SizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

private struct SizeChangeModifier: ViewModifier {
    let onChange: (CGSize) -> Void

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { geo in
                Color.clear.preference(key: SizePreferenceKey.self, value: geo.size)
            })
            .onPreferenceChange(SizePreferenceKey.self) { size in onChange(size) }
    }
}

extension View {
    func onSizeChange(_ onChange: @escaping (CGSize) -> Void) -> some View {
        modifier(SizeChangeModifier(onChange: onChange))
    }
}
