import SwiftUI
import SkyRayCore

/// The Android Home (res/layout/activity_home.xml) on the gradient ground: the hero with its two buttons, the account
/// tiles — 20 pt at the sides, 24 pt below. The screen is filled from both ends: the content is at least as tall as
/// the screen and the hero takes whatever height the phone has to spare (HeroView centres itself in it and grows a
/// little), so the last button sits at the bottom on every model; a phone too short for everything scrolls.
struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    private let poll = Timer.publish(every: 10, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { screen in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    if model.hasSubscription {
                        HeroView()
                        AccountCard().padding(.top, 12)
                    } else {
                        EmptyCard().padding(.top, 12)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 24)
                .frame(minHeight: screen.size.height, alignment: .top)
            }
        }
        .background(Ground())
        .onReceive(poll) { _ in
            if model.isConnected { Task { await model.pollStatus() } }
        }
        .sheet(isPresented: $model.showServers) { ServersSheet().environmentObject(model) }   // the Servers sheet (3.0.0)
        .alert(item: $model.devicesLimit) { d in   // the device limit's refusal (3.0.0)
            Alert(title: Text(L("devices.title")), message: Text(L("devices.text", String(d.active), String(d.limit))),
                  primaryButton: .default(Text(L("devices.bot"))) { if let u = URL(string: model.snapshot?.info.supportURL ?? Etha.supportURL) { UIApplication.shared.open(u) } },
                  secondaryButton: .cancel())
        }
        .overlay(UpdateGate())   // the update screen (3.0.0): the box says this version is below what it supports
    }
}

/// The update screen (3.0.0): the box's X-Etha-App-Min is above this build. A gate: it comes back when the app returns from the
/// store without the update, and it waits while the Servers sheet or the device-limit alert is up (one presentation at a time).
///
/// 3.1.1 — a way past it to Connect. Until 3.1.0 its one button was the App Store, and the gate stood in front of Connect: a
/// phone that was not connected when it was told to update could not connect from the app, though the store may need the
/// connection. While the VPN is down the gate says "connect first" and has Connect beside Update; it steps aside while that
/// connect is on its way and is back with its outcome — connected, as the gate it always was.
private struct UpdateGate: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var shown = false
    @State private var offline = false   // the form the alert was raised in: the VPN down — Connect beside Update
    var body: some View {
        Color.clear
            .alert(isPresented: $shown) {
                let update = Alert.Button.default(Text(L("update.now"))) {
                    if let u = URL(string: Etha.appStoreURL) { UIApplication.shared.open(u) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { rearm() }
                }
                if offline {
                    return Alert(title: Text(L("update.title")), message: Text(L("update.text.offline")),
                                 primaryButton: .default(Text(L("connect"))) {
                                     Task {
                                         await model.connectPastUpdate()
                                         rearm()   // nothing started (no line, the system refused): the gate again; a connect on its way holds it back
                                     }
                                 },
                                 secondaryButton: update)
                }
                return Alert(title: Text(L("update.title")), message: Text(L("update.text")), dismissButton: update)
            }
            .onAppear { rearm() }
            .onChange(of: model.updateDue) { _ in rearm() }
            .onChange(of: model.showServers) { _ in rearm() }
            .onChange(of: model.devicesLimit) { _ in rearm() }
            .onChange(of: model.phase) { _ in rearm() }                 // a connect made past the gate has its outcome
            .onChange(of: model.isConnected) { _ in reform() }           // the VPN came up, or went, under the gate
            .onChange(of: scenePhase) { if $0 == .active { rearm() } }
            .allowsHitTesting(false)
    }
    private func rearm() {
        guard model.updateDue, !model.showServers, model.devicesLimit == nil, model.phase != .connecting, !shown else { return }
        offline = !model.isConnected
        shown = true
    }
    /// The alert's form follows the VPN's state: an alert cannot be changed while it is up, so it is taken down and raised again.
    private func reform() {
        guard shown, offline == model.isConnected else { rearm(); return }
        shown = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { rearm() }
    }
}
