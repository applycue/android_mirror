import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    var session: MirrorSession?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure keyboard focus, Dock icon, and menu bar work even when launched via `swift run`
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            session?.disconnect(manual: false)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct AndroidMirrorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var session = MirrorSession()

    var body: some Scene {
        WindowGroup("Android Mirror") {
            MainMirrorView(session: session)
                .onAppear {
                    appDelegate.session = session
                }
        }
        .defaultSize(width: 540, height: 920)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Zoom In") {
                    session.zoomIn()
                }
                .keyboardShortcut("=", modifiers: [.command])

                Button("Zoom Out") {
                    session.zoomOut()
                }
                .keyboardShortcut("-", modifiers: [.command])

                Button("Actual Size (100%)") {
                    session.resetZoom()
                }
                .keyboardShortcut("0", modifiers: [.command])
                .disabled(!session.isZoomedIn)

                Divider()

                Button("Standard Window (1×)") {
                    session.applyWindowScale(.standard)
                }
                .keyboardShortcut("1", modifiers: [.command])

                Button("Large Window (1.25×)") {
                    session.applyWindowScale(.large)
                }
                .keyboardShortcut("2", modifiers: [.command])

                Button("Extra-Large Window (1.5×)") {
                    session.applyWindowScale(.extraLarge)
                }
                .keyboardShortcut("3", modifiers: [.command])

                Button("Fit Mac Screen Height") {
                    session.applyWindowScale(.fitDisplay)
                }
                .keyboardShortcut("z", modifiers: [.command, .control])
            }

            CommandMenu("Device") {
                Button("Navigate Back") {
                    session.navigateBack()
                }
                .keyboardShortcut("[", modifiers: [.command])
                .disabled(!session.isStreaming)

                Button("Navigate Home") {
                    session.navigateHome()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(!session.isStreaming)

                Button("Recent Apps") {
                    session.navigateRecents()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!session.isStreaming)

                Divider()

                Button("Wake Screen") {
                    session.wakeScreen()
                }
                .keyboardShortcut("k", modifiers: [.command])
                .disabled(!session.isStreaming)

                Button("Expand Notifications") {
                    session.expandNotifications()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!session.isStreaming)

                Button("Paste Mac Clipboard to Device") {
                    session.pasteMacClipboard()
                }
                .keyboardShortcut("v", modifiers: [.command])
                .disabled(!session.isStreaming)

                Button("Save Screenshot…") {
                    session.saveScreenshot()
                }
                .keyboardShortcut("s", modifiers: [.command])
                .disabled(!session.isStreaming)

                Divider()

                Button("Refresh USB Devices") {
                    Task { await session.refreshDevices() }
                }
                .keyboardShortcut("r", modifiers: [.command])
            }
        }
    }
}
