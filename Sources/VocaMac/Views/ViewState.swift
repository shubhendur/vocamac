// ViewState.swift
// VocaMac
//
// Drop-in replacement for SwiftUI's `@State`.
//
// Recent macOS SDKs implement `@State` as a compiler macro whose plugin ships
// only with Xcode, so building with just the Command Line Tools fails with
// "plugin for module 'SwiftUIMacros' not found". This wrapper stores a plain
// `SwiftUI.State` value (no macro), which SwiftUI manages identically because
// the wrapper is a `DynamicProperty`.

import SwiftUI

@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    private var storage: SwiftUI.State<Value>

    init(wrappedValue: Value) {
        storage = SwiftUI.State(initialValue: wrappedValue)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> { storage.projectedValue }
}
