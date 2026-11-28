import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    /// The first-open declaration screen (DeclarationView) is not shown since Apple's review asked for it to go
    /// (2026-10-29): the app collects nothing to declare. The screen, its texts and the accepted flag stay in the
    /// code; AppModel marks the flag accepted at launch so the first-open imports still run.
    var body: some View {
        MainView()
    }
}

/// The toolbar: the app's name in the middle, the menu button at the end (3.1.0; the settings gear until then) — Settings opens
/// as its own screen with a back arrow — and, while the App Store carries a newer version, "Update the app" at the start.
struct MainView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showSettings = false

    var body: some View {
        NavigationView {
            HomeView()
                .navigationTitle(model.updateAvailable && UIScreen.main.bounds.width < 375 ? "" : "SkyRay")   // a 320-point screen has no room for the capsule and the name: the name gives way
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        if model.updateAvailable { UpdatePill() }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { showSettings = true } label: { MenuGlyph() }
                            .accessibilityLabel(Text(L("settings")))
                    }
                }
                .background(
                    NavigationLink(destination: SettingsView(), isActive: $showSettings) { EmptyView() }.hidden()
                )
        }
        .navigationViewStyle(.stack)
        .overlay(alignment: .top) { BannerView() }
    }
}
