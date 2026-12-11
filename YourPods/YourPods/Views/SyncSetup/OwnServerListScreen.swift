import SwiftUI

/// Screen 3b: Nextcloud, gpodder.net, other gPodder server. Picking one opens the unlock sheet when sync is
/// locked, before any server detail.
struct OwnServerListScreen: View {
    let flow: SyncSetupFlow

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                SyncSetupHeader(title: SyncChoiceCopy.ownServerScreenTitle, subtitle: SyncChoiceCopy.ownServerScreenLine)
                ForEach(OwnServerKind.allCases, id: \.self) { kind in
                    SyncChoiceButton(title: SyncChoiceCopy.serverTitle(kind), line: SyncChoiceCopy.serverLine(kind),
                                     tag: nil, symbol: SyncChoiceCopy.serverSymbol(kind),
                                     isEnabled: !flow.isWorking) { flow.pickServer(kind) }
                }
                SyncUnlockFooter()
            }
            .padding()
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
    }
}
