// YourPodsTests/TestBox.swift
import Foundation

/// A mutable value an escaping or `@MainActor` closure can update. Swift 6 rejects mutating a captured
/// local `var` from a sendable closure.
@MainActor
final class TestBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
