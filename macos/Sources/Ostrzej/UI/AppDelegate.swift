import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

/// Stan okna ustawień.
final class Model: ObservableObject {
    @Published var settings: Settings
    @Published var status = EngineStatus(state: .starting)
    @Published var autostart = SMAppService.mainApp.status == .enabled
    @Published var takenHotkeys: [String] = []
    @Published var autostartError = ""
    let engine: UpscaleEngine

    init(_ settings: Settings) {
        self.settings = settings
        engine = UpscaleEngine(settings)
    }

    func apply() {
        settings.save()
        engine.reconfigure(settings)
    }

    func nextMode() {
        let all = Mode.allCases
        settings.mode = all[((all.firstIndex(of: settings.mode) ?? 0) + 1) % all.count]
        apply()
    }

    /// Uruchamianie przy logowaniu działa tylko dla programu w paczce .app.
    func setAutostart(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            autostartError = ""
        } catch { autostartError = "Nie udało się zmienić uruchamiania przy logowaniu: \(error.localizedDescription)" }
        autostart = SMAppService.mainApp.status == .enabled
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let showSignal = Notification.Name("io.github.sp3edqq.ostrzej.pokaz")
    private let background: Bool
    private var model: Model!
    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private let hotkeys = Hotkeys()

    init(background: Bool) { self.background = background }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Drugie uruchomienie tylko pokazuje okno już działającego programu.
        if let id = Bundle.main.bundleIdentifier,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { $0.processIdentifier != getpid() }) {
            DistributedNotificationCenter.default().postNotificationName(Self.showSignal, object: nil, deliverImmediately: true)
            other.activate()
            NSApp.terminate(nil)
            return
        }

        DistributedNotificationCenter.default().addObserver(self, selector: #selector(showWindow), name: Self.showSignal, object: nil)

        model = Model(Settings.load())
        model.engine.onStatus = { [weak self] s in self?.model.status = s }

        let hosting = NSHostingController(rootView: MainView(model: model))
        window = NSWindow(contentViewController: hosting)
        window.title = "Ostrzej"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false // zamknięcie okna zostawia program na pasku menu
        window.center()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "Ostrzej")
        let menu = NSMenu()
        menu.addItem(withTitle: "Pokaż okno", action: #selector(showWindow), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Zakończ Ostrzej", action: #selector(quit), keyEquivalent: "q").target = self
        statusItem.menu = menu

        let keys: [(UInt32, Int, String, () -> Void)] = [
            (1, kVK_F10, "F10", { [weak self] in self?.model.engine.toggle() }),
            (2, kVK_F11, "F11", { [weak self] in self?.model.engine.toggleCompare() }),
            (3, kVK_F12, "F12", { [weak self] in self?.model.nextMode() }),
        ]
        model.takenHotkeys = keys.filter { !hotkeys.register(id: $0.0, key: $0.1, $0.3) }.map { $0.2 }

        // System pyta o zgodę tylko raz; później trzeba ją włączyć w Ustawieniach systemowych.
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        model.engine.start()

        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == kAEOpenApplication && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !background && !atLogin { showWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) { model?.engine.stop() }

    @objc private func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
