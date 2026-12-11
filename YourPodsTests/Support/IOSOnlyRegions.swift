// YourPodsTests/Support/IOSOnlyRegions.swift
import Foundation

/// Which lines of a Swift source compile only on iOS: those inside an `#if os(iOS)` branch,
/// at any nesting depth. The `#else` or `#elseif` of an `#if os(iOS)` is not iOS-only. Tests
/// use it to pin what the Mac shows.
enum IOSOnlyRegions {
    static func iOSOnlyLines(of source: String) -> [Bool] {
        var branches: [Bool] = []   // one per open #if: is its current branch iOS-only?
        var result: [Bool] = []
        for raw in source.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#if ") {
                branches.append(line.hasPrefix("#if os(iOS)") && !line.contains("||"))
            } else if line.hasPrefix("#elseif") || line.hasPrefix("#else") {
                if !branches.isEmpty { branches[branches.count - 1] = false }
            } else if line.hasPrefix("#endif") {
                if !branches.isEmpty { branches.removeLast() }
            }
            result.append(branches.contains(true))
        }
        return result
    }

    /// Whether the first line containing `marker` is iOS-only; nil when no line contains it.
    static func isIOSOnly(_ marker: String, in source: String) -> Bool? {
        let lines = source.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { $0.contains(marker) }) else { return nil }
        return iOSOnlyLines(of: source)[index]
    }
}
