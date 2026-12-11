import XCTest
import SwiftUI
@testable import YourPods

/// Construction and external-binding checks for RevealableSecureField.
/// These tests do not install SwiftUI state or exercise the reveal toggle.
@MainActor
final class RevealableSecureFieldTests: XCTestCase {
    @MainActor private final class TextValue {
        var value: String
        init(_ value: String) { self.value = value }
    }

    /// Construction accepts a nonempty external binding.
    func testConstructsWithNonemptyText() {
        // Given
        let text = TextValue("secret123")
        let binding = Binding(get: { text.value }, set: { text.value = $0 })

        // When
        let sut = RevealableSecureField(label: "Password", text: binding)

        // Then — construction preserves the supplied value.
        XCTAssertEqual(sut.text, "secret123")
    }

    /// The label should be forwarded correctly.
    func testLabelIsForwarded() {
        // Given
        let text = TextValue("")
        let binding = Binding(get: { text.value }, set: { text.value = $0 })

        // When
        let sut = RevealableSecureField(label: "Create a password (6+ characters)", text: binding)

        // Then
        XCTAssertEqual(sut.label, "Create a password (6+ characters)")
    }

    /// The text binding should be readable.
    func testTextBindingReadsValue() {
        // Given
        let text = TextValue("myP@ssw0rd")
        let binding = Binding(get: { text.value }, set: { text.value = $0 })

        // When
        let sut = RevealableSecureField(label: "Password", text: binding)

        // Then — the binding should reflect the original value
        XCTAssertEqual(sut.text, "myP@ssw0rd")
    }

    /// The text binding should be writable.
    func testTextBindingWritesValue() {
        // Given
        let text = TextValue("old")
        let binding = Binding(get: { text.value }, set: { text.value = $0 })
        let sut = RevealableSecureField(label: "Password", text: binding)

        // When
        sut.text = "new"

        // Then
        XCTAssertEqual(text.value, "new")
    }

    /// The component should accept an empty string.
    func testEmptyTextIsValid() {
        // Given
        let text = TextValue("")
        let binding = Binding(get: { text.value }, set: { text.value = $0 })

        // When
        let sut = RevealableSecureField(label: "Password", text: binding)

        // Then
        XCTAssertEqual(sut.text, "")
    }
}
