import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var engine: YouTubeMusicEngine?

    func applicationWillFinishLaunching(_ notification: Notification) {
        if terminateIfDuplicateInstanceRunning() {
            return
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if terminateIfDuplicateInstanceRunning() {
            return
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        DiagnosticLogger.shared.info(
            "App",
            "Launched Lollipop \(version) (\(build)) bundle=\(Bundle.main.bundlePath)"
        )
        // Force modern floating overlay scrollbars (no legacy gray track frame)
        UserDefaults.standard.set(
            AppConstants.scrollBarsWhenScrolling,
            forKey: AppConstants.scrollBarsDefaultsKey
        )
        NSApp.setActivationPolicy(.regular)
        if let iconPath = Bundle.main.path(
            forResource: AppConstants.appIconName,
            ofType: AppConstants.appIconExtension
        ),
           let icon = NSImage(contentsOfFile: iconPath) {
            NSApp.applicationIconImage = icon
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagnosticLogger.shared.info("App", "Application terminating")
        engine?.shutdown()
    }

    private func terminateIfDuplicateInstanceRunning() -> Bool {
        guard let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty else {
            return false
        }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let existingInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
        guard let existing = existingInstances.first else {
            return false
        }
        DiagnosticLogger.shared.warning(
            "App",
            "Duplicate instance detected (existing pid=\(existing.processIdentifier)); activating existing and terminating"
        )
        existing.activate(options: [.activateAllWindows])
        NSApp.terminate(nil)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        guard let engine else { return menu }
        let state = engine.playerState

        // Now Playing header
        if state.hasTrack {
            let titleItem = NSMenuItem(
                title: state.title.isEmpty ? L10n.notPlaying : state.title,
                action: nil,
                keyEquivalent: ""
            )
            titleItem.isEnabled = false
            menu.addItem(titleItem)

            if !state.artist.isEmpty {
                let artistItem = NSMenuItem(title: state.artist, action: nil, keyEquivalent: "")
                artistItem.isEnabled = false
                menu.addItem(artistItem)
            }
        } else {
            let idleItem = NSMenuItem(title: L10n.notPlaying, action: nil, keyEquivalent: "")
            idleItem.isEnabled = false
            menu.addItem(idleItem)
        }

        menu.addItem(.separator())

        // Transport controls
        let playPauseItem = NSMenuItem(
            title: state.isPlaying ? L10n.pause : L10n.play,
            action: #selector(dockTogglePlayPause),
            keyEquivalent: ""
        )
        playPauseItem.target = self
        playPauseItem.isEnabled = state.hasTrack
        menu.addItem(playPauseItem)

        let nextItem = NSMenuItem(
            title: L10n.nextTrack,
            action: #selector(dockNextTrack),
            keyEquivalent: ""
        )
        nextItem.target = self
        nextItem.isEnabled = state.hasTrack
        menu.addItem(nextItem)

        let prevItem = NSMenuItem(
            title: L10n.previousTrack,
            action: #selector(dockPreviousTrack),
            keyEquivalent: ""
        )
        prevItem.target = self
        prevItem.isEnabled = state.hasTrack
        menu.addItem(prevItem)

        menu.addItem(.separator())

        // Like, Shuffle, Repeat
        if state.hasTrack {
            let isLiked = engine.isLiked(videoId: state.videoId)
            let likeItem = NSMenuItem(
                title: isLiked ? L10n.unlike : L10n.like,
                action: #selector(dockToggleLike),
                keyEquivalent: ""
            )
            likeItem.target = self
            likeItem.state = isLiked ? .on : .off
            menu.addItem(likeItem)
        }

        let shuffleItem = NSMenuItem(
            title: L10n.shuffle,
            action: #selector(dockToggleShuffle),
            keyEquivalent: ""
        )
        shuffleItem.target = self
        shuffleItem.state = state.isShuffled ? .on : .off
        menu.addItem(shuffleItem)

        let repeatTitle: String
        switch state.repeatMode {
        case .off: repeatTitle = L10n.repeatOff
        case .all: repeatTitle = L10n.repeatAll
        case .one: repeatTitle = L10n.repeatOne
        }
        let repeatItem = NSMenuItem(
            title: repeatTitle,
            action: #selector(dockCycleRepeat),
            keyEquivalent: ""
        )
        repeatItem.target = self
        repeatItem.state = state.repeatMode == .off ? .off : .on
        menu.addItem(repeatItem)

        return menu
    }

    @objc private func dockTogglePlayPause() {
        engine?.togglePlayPause()
    }

    @objc private func dockNextTrack() {
        engine?.nextTrack()
    }

    @objc private func dockPreviousTrack() {
        engine?.previousTrack()
    }

    @objc private func dockToggleLike() {
        engine?.toggleLike()
    }

    @objc private func dockToggleShuffle() {
        engine?.toggleShuffle()
    }

    @objc private func dockCycleRepeat() {
        engine?.cycleRepeat()
    }
}

@main
struct LollipopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @ViewState private var engine = YouTubeMusicEngine()
    @ViewState private var updateChecker = UpdateChecker()
    @ViewState private var showInspector = false
    @ViewState private var inspectorTab: InspectorTab = .queue

    var body: some Scene {
        Window(AppConstants.appName, id: "main") {
            MainView(
                engine: engine,
                updateChecker: updateChecker,
                showInspector: $showInspector,
                inspectorTab: $inspectorTab
            )
            .frame(
                minWidth: AppMetrics.mainWindowMinWidth,
                minHeight: AppMetrics.mainWindowMinHeight
            )
            .onAppear {
                appDelegate.engine = engine
                engine.startIfNeeded()
            }
            .task {
                appDelegate.engine = engine
                engine.startIfNeeded()
                updateChecker.checkOnLaunchIfNeeded()
            }
        }
        .defaultSize(
            width: AppMetrics.mainWindowDefaultWidth,
            height: AppMetrics.mainWindowDefaultHeight
        )
        .windowStyle(.hiddenTitleBar)
        .commands {
            AppCommands(
                engine: engine,
                updateChecker: updateChecker,
                showInspector: $showInspector,
                inspectorTab: $inspectorTab
            )
        }
    }
}
