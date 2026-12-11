import SwiftUI
import UniformTypeIdentifiers

/// Immutable UTF-8 payload passed to SwiftUI's system file exporter.
struct TranscriptExportDocument: FileDocument {
    let payload: Data

    static let readableContentTypes: [UTType] = supportedContentTypes
    static let writableContentTypes: [UTType] = supportedContentTypes

    /// Our export formats, and every format a podcast's own transcript file can be saved in.
    private static let supportedExtensions: [String] = TranscriptExportFormat.allCases.map(\.fileExtension)
        + TranscriptFormat.allCases.map(\.fileExtension).filter { ext in
            !TranscriptExportFormat.allCases.contains { $0.fileExtension == ext }
        }

    private static let supportedContentTypes: [UTType] = supportedExtensions.map { contentType(forExtension: $0) }

    init(payload: Data) {
        self.payload = payload
    }

    init(configuration: ReadConfiguration) throws {
        payload = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: payload)
    }

    static func contentType(for format: TranscriptExportFormat) -> UTType {
        contentType(forExtension: format.fileExtension)
    }

    static func contentType(forExtension fileExtension: String) -> UTType {
        guard let type = UTType(filenameExtension: fileExtension) else { return .plainText }
        let isSupportedExtension = supportedExtensions.contains(fileExtension)
        return isSupportedExtension || !type.isDynamic ? type : .plainText
    }
}
