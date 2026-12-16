import AppKit
import ONTTheWireCore
import SwiftUI

@main
struct ONTTheWireApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("ONT The Wire", id: "main") {
            RootView(controller: appDelegate.controller, phone: appDelegate.phone, navigation: appDelegate.navigation)
                // The SIP Caller's two test columns need this width.
                .frame(minWidth: 1180, minHeight: 640)
                .updateAlert(appDelegate.updater, controller: appDelegate.controller)
        }
        // Room for every card of the SIP Caller, results included, on a 13"
        // laptop screen.
        .defaultSize(AppDelegate.preferredWindowSize)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Controlla aggiornamenti…") {
                    Task { await appDelegate.updater.check(userInitiated: true) }
                }
                .disabled(appDelegate.updater.isWorking)
            }
            CommandGroup(replacing: .help) {
                Button("Manuale di ONT The Wire") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/\(UpdateFeed.repository)/blob/main/docs/MANUALE.md")!)
                }
                Button("Pagina del progetto su GitHub") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/\(UpdateFeed.repository)")!)
                }
            }
        }
    }
}

/// Section and tabs on screen. Kept only while the app runs: every launch
/// opens on the PPPoE connection, and the SIP Caller on its tests.
@MainActor
@Observable
final class Navigation {
    enum Section { case pppoe, sip }
    enum SessionTab { case summary, log }
    enum SIPTab { case tests, log, trace }

    var section = Section.pppoe
    var sessionTab = SessionTab.summary
    var sipTab = SIPTab.tests
}

/// The two sections of the window, switched from the toolbar.
private struct RootView: View {
    let controller: ConnectionController
    let phone: SIPPhone
    @Bindable var navigation: Navigation

    private typealias Section = Navigation.Section

    var body: some View {
        Group {
            switch navigation.section {
            case .pppoe: ContentView(controller: controller, navigation: navigation)
            case .sip: SIPCallerView(phone: phone, controller: controller, navigation: navigation)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Sezione", selection: $navigation.section) {
                    Label("Connessione PPPoE", systemImage: "cable.connector").tag(Section.pppoe)
                    Label("SIP Caller", systemImage: "phone").tag(Section.sip)
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleAndIcon)
                .labelsHidden()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = ConnectionController()
    lazy var phone = SIPPhone()
    let navigation = Navigation()
    lazy var updater = Updater(log: controller.log)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (`swift run`) rather than
        // from the .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        // One administrator authorization per app run, asked up front.
        Task { await controller.authorize() }
        // Every launch: a newer signed release is downloaded in the background
        // and offered once it is ready.
        Task { await updater.check(userInitiated: false) }
        // macOS restores the size the window had when it was closed, maybe
        // from a version with less to show: grow it to the default if smaller.
        DispatchQueue.main.async { Self.growMainWindow() }
    }

    static let preferredWindowSize = CGSize(width: 1280, height: 860)

    private static func growMainWindow() {
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }),
              let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var frame = window.frame
        let width = min(max(frame.width, preferredWindowSize.width), visible.width)
        let height = min(max(frame.height, preferredWindowSize.height), visible.height)
        guard width > frame.width || height > frame.height else { return }
        // Keep the top-left corner, but stay on screen.
        frame.origin.y += frame.height - height
        frame.size = CGSize(width: width, height: height)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - height)
        window.setFrame(frame, display: true, animate: false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // An update the user postponed replaces the app now, without relaunch.
        _ = updater.scheduleInstall(relaunch: false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controller.needsTerminationWork || phone.needsShutdown else { return .terminateNow }
        Task {
            // Unregister first, while the PPPoE link may still carry it.
            await phone.shutdown()
            await controller.prepareForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
