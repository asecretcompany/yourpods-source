import Foundation

enum IdentityReorder {
    static func arguments<ID: Hashable>(moving sourceIDs: [ID], before destinationID: ID?, in orderedIDs: [ID]) -> (from: IndexSet, to: Int)? {
        guard !orderedIDs.isEmpty,
              !sourceIDs.isEmpty,
              Set(orderedIDs).count == orderedIDs.count,
              Set(sourceIDs).count == sourceIDs.count,
              let firstSource = sourceIDs.first,
              orderedIDs.contains(firstSource),
              sourceIDs.allSatisfy(orderedIDs.contains),
              destinationID.map({ orderedIDs.contains($0) }) ?? true,
              destinationID.map({ !sourceIDs.contains($0) }) ?? true else {
            return nil
        }

        let movingIDs = Set(sourceIDs)
        let offsets = IndexSet(orderedIDs.indices.filter { movingIDs.contains(orderedIDs[$0]) })
        let destination = destinationID.flatMap { id in orderedIDs.firstIndex(of: id) } ?? orderedIDs.count
        var reorderedIDs = orderedIDs
        reorderedIDs.move(fromOffsets: offsets, toOffset: destination)
        guard reorderedIDs != orderedIDs else { return nil }

        return (offsets, destination)
    }
}
