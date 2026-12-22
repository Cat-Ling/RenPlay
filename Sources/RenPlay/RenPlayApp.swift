// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import CRenPlayBridge
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    @objc var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        renplay_install_sdl_scene_bridge()
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        switch renplay_get_preferred_orientation() {
        case 1: return .landscapeLeft
        case 2: return .landscapeRight
        case 3: return [.portrait, .portraitUpsideDown]
        case 4: return .landscape
        default: return .allButUpsideDown
        }
    }
}

@main
struct RenPlayApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView(appState: appState)
        }
    }
}

struct ContentView: View {
    @Bindable var appState: AppState
    @State private var archivePasswordInput = ""

    var body: some View {
        TabView {
            LibraryView(appState: appState)
                .tabItem {
                    Label("Library", systemImage: "books.vertical.fill")
                }

            GlobalSavesView(appState: appState)
                .tabItem {
                    Label("Saves", systemImage: "externaldrive.fill")
                }

            SettingsView(appState: appState)
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
        }
        .alert(
            appState.activeAlert?.title ?? appState.activeErrorTitle,
            isPresented: Binding(
                get: { appState.activeAlert != nil || appState.activeError != nil },
                set: { if !$0 { appState.dismissActiveAlert() } }
            ),
            presenting: appState.activeAlert
        ) { alert in
            if let retryID = alert.retryGameID,
               let target = appState.games.first(where: { $0.id == retryID }) {
                Button("Retry") {
                    let slot = alert.retrySlot
                    appState.dismissActiveAlert()
                    appState.launch(game: target, autoloadSlot: slot)
                }
            }
            if let resyncID = alert.smbResyncGameID,
               let target = appState.games.first(where: { $0.id == resyncID }) {
                Button("Sync Scripts") {
                    appState.dismissActiveAlert()
                    Task { await appState.refreshRemoteSMBGame(target) }
                }
            }
            if let editID = alert.smbEditGameID {
                Button("Edit SMB Source") {
                    appState.dismissActiveAlert()
                    appState.smbEditSheetGameID = editID
                }
            }
            Button("OK", role: .cancel) {
                appState.dismissActiveAlert()
            }
        } message: { alert in
            Text(alert.message)
        }
        .sheet(isPresented: Binding(
            get: { appState.smbEditSheetGameID != nil },
            set: { if !$0 { appState.smbEditSheetGameID = nil } }
        )) {
            if let editID = appState.smbEditSheetGameID {
                SMBGameSourceEditorSheet(appState: appState, gameID: editID)
            }
        }
        .alert(
            "Password Required",
            isPresented: Binding(
                get: { appState.pendingArchivePassword != nil },
                set: { if !$0 { archivePasswordInput = ""; appState.cancelArchivePasswordPrompt() } }
            ),
            presenting: appState.pendingArchivePassword
        ) { _ in
            SecureField("Archive password", text: $archivePasswordInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Unlock & Import") {
                let pw = archivePasswordInput
                archivePasswordInput = ""
                appState.submitArchivePassword(pw)
            }
            Button("Cancel", role: .cancel) {
                archivePasswordInput = ""
                appState.cancelArchivePasswordPrompt()
            }
        } message: { prompt in
            if let hint = prompt.errorHint {
                Text("\(hint)\n\(prompt.item.url.lastPathComponent)")
            } else {
                Text("Enter the password to extract '\(prompt.item.url.lastPathComponent)'.")
            }
        }
        .overlay {
            if appState.isImporting {
                let clamped = min(1.0, max(0.0, appState.importProgress))
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea()
                    VStack(spacing: 12) {
                        Text(appState.importTitle)
                            .font(.headline)
                        ProgressView(value: clamped)
                            .progressViewStyle(.linear)
                        HStack {
                            Text(appState.importStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Text("\(Int((clamped * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 320)
                    .background(.regularMaterial)
                    .clipShape(.rect(cornerRadius: 16))
                }
            } else if appState.isLaunching {
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(appState.launchStatus)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .background(.regularMaterial)
                    .clipShape(.rect(cornerRadius: 16))
                }
            }
        }
        .onOpenURL { url in
            appState.importFiles([url])
        }
    }
}
#endif
