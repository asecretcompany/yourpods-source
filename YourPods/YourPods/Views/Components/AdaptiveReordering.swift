import SwiftUI

extension DynamicViewContent {
    @ViewBuilder
    func adaptiveReorderable(legacyMove: @escaping (IndexSet, Int) -> Void) -> some View {
        if #available(iOS 27, macOS 27, *) {
            self.reorderable()
        } else {
            self.onMove(perform: legacyMove)
        }
    }
}

extension View {
    @ViewBuilder
    func adaptiveReorderContainer<Item, ID: Hashable & Sendable>(
        for item: Item.Type,
        itemID: KeyPath<Item, ID>,
        isEnabled: Bool,
        move: @escaping ([ID], ID?) -> Void
    ) -> some View {
        if #available(iOS 27, macOS 27, *) {
            self.reorderContainer(for: item, itemID: itemID, isEnabled: isEnabled) { difference in
                let destinationID: ID?
                switch difference.destination.position {
                case .before(let id):
                    destinationID = id
                case .end:
                    destinationID = nil
                }
                move(difference.sources, destinationID)
            }
        } else {
            self
        }
    }
}
