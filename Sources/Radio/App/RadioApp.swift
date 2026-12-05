import AppKit
import SwiftUI

@main
struct RadioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Radio", id: "main") {
            ContentView(model: delegate.model)
                .frame(minWidth: 820, minHeight: 560)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Recording…") { delegate.openPanel() }
                    .keyboardShortcut("o")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor let model = RadioModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Recordings given at launch (absolute paths).
        let files = CommandLine.arguments.dropFirst()
            .filter { !$0.hasPrefix("-") }
            .map(URL.init(fileURLWithPath:))
        MainActor.assumeIsolated {
            if !files.isEmpty { model.open(Array(files)) }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { model.open(urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { model.stop() }
    }

    @MainActor func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { model.open(panel.urls) }
    }
}
