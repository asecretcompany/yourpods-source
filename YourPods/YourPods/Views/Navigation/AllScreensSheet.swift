#if os(iOS)
import SwiftUI

/// What touching and holding the Home tab opens: every screen the user has switched on, as the web's sidebar lists them.
/// A pick only opens the screen; it never moves it into the tab bar. The host routes the pick after this
/// sheet has closed (`ContentView.routeAllScreensPick()`). "Reorder or Hide Screens" opens the tab bar editor, which owns the
/// synced order and switches; this sheet never writes them.
struct AllScreensSheet: View {
    let destinations: [TabDestination]
    /// The screen showing now, marked in the list.
    let selection: TabDestination
    let onPick: (TabDestination) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(destinations) { destination in
                        Button { onPick(destination) } label: {
                            HStack {
                                Label { Text(destination.title) } icon: { Image(systemName: destination.systemImage) }
                                Spacer()
                                if destination == selection {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                        .accessibilityHidden(true)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(destination == selection ? .isSelected : [])
                    }
                } footer: {
                    Text(String(localized: "allScreens.footer", defaultValue: "The tab bar shows the first five.",
                                comment: "Footer under the list in the All Screens sheet. Explains that the first five screens in the list are the ones in the tab bar."))
                }
                Section {
                    NavigationLink {
                        TabBarLayoutSettingsView()
                            .toolbar { ToolbarItem(placement: .confirmationAction) { doneButton } }
                    } label: {
                        Label(String(localized: "allScreens.edit", defaultValue: "Reorder or Hide Screens",
                                     comment: "Button at the bottom of the All Screens sheet. Opens the editor where the user reorders the screens and switches them on or off."),
                              systemImage: "arrow.up.arrow.down")
                    }
                }
            }
            .navigationTitle(String(localized: "allScreens.title", defaultValue: "All Screens",
                                    comment: "Title of the sheet that opens when the user touches and holds the Home tab. It lists every screen the user has switched on, like the web app's sidebar."))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { doneButton } }
        }
        .presentationDetents([.medium, .large])
    }

    private var doneButton: some View {
        Button(String(localized: "common.done", defaultValue: "Done",
                      comment: "Button that closes a sheet the user is finished with.")) { dismiss() }
    }
}
#endif
