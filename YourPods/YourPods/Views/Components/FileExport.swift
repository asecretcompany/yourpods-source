// YourPods/YourPods/Views/Components/FileExport.swift
import SwiftUI
import UniformTypeIdentifiers
import os

extension View {
    /// Hands the user a file the app has already written: the share sheet on iPhone
    /// and iPad, a save panel on the Mac. It is shown while `url` is non-nil, and dismissing it
    /// sets `url` back to nil.
    func fileExport(url: Binding<URL?>) -> some View {
        modifier(FileExportModifier(url: url))
    }
}

private struct FileExportModifier: ViewModifier {
    @Binding var url: URL?

    private var isPresented: Binding<Bool> {
        Binding(get: { url != nil }, set: { if !$0 { url = nil } })
    }

    func body(content: Content) -> some View {
        #if os(iOS)
        content.sheet(isPresented: isPresented) {
            if let url { ShareSheet(url: url) }
        }
        #else
        // Its own view: SwiftUI has shown only one file panel per view, and callers already carry .fileImporter.
        content.background {
            Color.clear.fileExporter(isPresented: isPresented,
                                     document: url.map(ExportedFile.init(url:)),
                                     contentType: url.map(ExportedFile.contentType(for:)) ?? .data,
                                     defaultFilename: url?.lastPathComponent) { result in
                if case .failure(let error) = result {
                    Logger(subsystem: "com.yourpods", category: "export")
                        .error("Export failed: \(error.localizedDescription, privacy: .public)")
                }
                url = nil
            }
        }
        #endif
    }
}

/// A file the app already wrote, handed to SwiftUI's save panel. A `FileDocument`
/// by design: the macOS 27 SDK marks these overloads `deprecated: 100000.0`, which warns
/// nothing today, and `WritableDocument` needs macOS 27.
struct ExportedFile: FileDocument {
    static let opml = UTType(filenameExtension: "opml") ?? .xml
    static let markdown = UTType(filenameExtension: "md") ?? .plainText

    /// Export only: the app never opens a document through this type.
    static var readableContentTypes: [UTType] { [] }
    static var writableContentTypes: [UTType] { [opml, markdown, .json, .data] }

    let url: URL

    init(url: URL) { self.url = url }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.featureUnsupported)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try fileWrapper()
    }

    /// The written file, read now so the save panel never sees a half-moved temporary file.
    func fileWrapper() throws -> FileWrapper {
        try FileWrapper(url: url, options: .immediate)
    }

    /// The type the save panel offers, from the written file's extension.
    static func contentType(for url: URL) -> UTType {
        writableContentTypes.first { $0.preferredFilenameExtension == url.pathExtension } ?? .data
    }
}
