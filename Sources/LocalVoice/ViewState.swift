import Combine
import SwiftUI

/// View-local state without SwiftUI's `@State` macro.
///
/// From the macOS 27 SDK on, `@State` is implemented by the `SwiftUIMacros` compiler plugin, which
/// ships only with Xcode, not with the Command Line Tools this package builds with. This wrapper keeps
/// identical semantics (storage owned by the view's identity, initial value used once) by backing the
/// value with a `@StateObject` box.
@MainActor
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    final class Box: ObservableObject {
        @Published var value: Value
        init(_ value: Value) { self.value = value }
    }

    @StateObject private var box: Box

    init(wrappedValue: Value) {
        _box = StateObject(wrappedValue: Box(wrappedValue))
    }

    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.value = newValue }
    }

    var projectedValue: Binding<Value> { $box.value }
}
