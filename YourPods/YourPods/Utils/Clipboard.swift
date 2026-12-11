import OSLog
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The one place the app puts text on the system clipboard: Copy Link on a show's page, Copy Line and Copy Transcript on a
/// transcript.
enum Clipboard {
    #if canImport(UIKit)
    typealias Pasteboard = UIPasteboard
    #elseif canImport(AppKit)
    typealias Pasteboard = NSPasteboard
    #endif

    private static let log = Logger(subsystem: "com.yourpods", category: "copy")

    /// Replaces the pasteboard's contents with `text`. `what` names the copy in the `⟦copy⟧` log line; the text itself is the
    /// listener's and is never logged, only its length.
    @MainActor
    static func copy(_ text: String, what: StaticString, to pasteboard: Pasteboard = .general) {
        #if canImport(UIKit)
        pasteboard.string = text
        #elseif canImport(AppKit)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        #endif
        log.notice("⟦copy⟧ \(what.description, privacy: .public) (\(text.count) characters)")
    }
}
