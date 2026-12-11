import Foundation
import XCTest

/// The shared conformance vectors of the Markdown episode export.
///
/// `Fixtures/episode-export/vectors.json` is hand-written from the spec and is the copy of record for the web,
/// which vendors the file and runs the same vectors. XcodeGen bundles every file under `YourPodsTests`, and the
/// bundle is flat, so the file is found by name with no subdirectory (like the other `Fixtures/*.json`).
///
/// JSON cannot carry NaN or infinity, so a `Double` field may be the string `"NaN"`, `"Infinity"` or
/// `"-Infinity"`.
enum EpisodeExportVectors {
    /// Decodes the file as `File`. A group that `File` does not name is ignored, so each test class decodes
    /// only its own groups.
    static func decode<File: Decodable>(_ type: File.Type) throws -> File {
        guard let url = Bundle(for: BundleToken.self).url(forResource: "vectors", withExtension: "json") else {
            throw VectorsError.missing
        }
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        return try decoder.decode(File.self, from: Data(contentsOf: url))
    }
}

private final class BundleToken {}

private enum VectorsError: Error, CustomStringConvertible {
    case missing

    var description: String {
        "vectors.json is not in the test bundle (it lives in YourPodsTests/Fixtures/episode-export and XcodeGen bundles it)"
    }
}

/// Compares two strings byte for byte, and names the vector in the failure.
///
/// Swift's `==` treats a precomposed and a decomposed accent as equal, so `XCTAssertEqual` alone cannot pin the
/// bytes of an NFC or NFD vector. When the strings are `==` but differ in scalars, this fails too.
func assertSameBytes(_ actual: String, _ expected: String, _ label: @autoclosure () -> String,
                     file: StaticString = #filePath, line: UInt = #line) {
    if actual != expected {
        XCTAssertEqual(actual, expected, label(), file: file, line: line)
    } else {
        XCTAssertEqual(actual.unicodeScalars.map(\.value), expected.unicodeScalars.map(\.value),
                       "\(label()): equal as Strings but not byte-identical (Unicode normalization)", file: file, line: line)
    }
}
