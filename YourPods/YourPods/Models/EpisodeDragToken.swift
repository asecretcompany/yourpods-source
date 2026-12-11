import CoreTransferable
import Foundation
import UniformTypeIdentifiers

nonisolated extension UTType {
    static let episodeDrag = UTType(exportedAs: "com.asecretcompany.yourpods.episode-drag", conformingTo: .data)
}

/// Opaque identity for an episode drag retained inside this process.
nonisolated struct EpisodeDragToken: Codable, Identifiable, Sendable, Transferable {
    let id: UUID

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .episodeDrag) { token in
            try JSONEncoder().encode(token)
        } importing: { data in
            try JSONDecoder().decode(EpisodeDragToken.self, from: data)
        }
        .visibility(.ownProcess)
    }
}
