import AppKit
import ShotPromptCore

// The app's own instances. Swift builds a global outside main.swift at its first
// use, so launch order lives in Launch and tests can load the module without starting it.
let config = Config(
    environment: ProcessInfo.processInfo.environment,
    home: FileManager.default.homeDirectoryForCurrentUser,
    screenshotLocation: UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"))

// build.sh's LaunchAgent starts this app and restarts it; it needs no login item.
let runByLaunchAgent = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "io.github.aliir74.shot-prompt"

let controller = Controller(
    captureDirs: config.captureDirs, initialFolder: defaultFolder(), replyPasteboard: { .general })
// Reduce Motion, read each time. Tests set both values.
var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
let settingsMenu = SettingsMenu()
let settingsWindow = SettingsWindow()

struct LaunchServices {
    var configuration: Config
    var defaults: UserDefaults
    var staging: URL
    var phoneImages: URL
    var bundlePath: String
    var bundleID: String?
    var launchAgent: Bool
    var login: LoginItem
    var alreadyRunning: (String) -> Bool
    var welcome: (String) -> Void
    var watchCaptures: () -> Void
    var openServer: (MacReceiver) throws -> ReceiverServer
    var probe: (String, String) -> Bool = { probeReceiver($0, token: $1) }

    static var system: Self {
        Self(
            configuration: config, defaults: .standard, staging: stagedRoot,
            phoneImages: FileManager.default.temporaryDirectory.appendingPathComponent("ShotPrompt-phone"),
            bundlePath: Bundle.main.bundlePath, bundleID: Bundle.main.bundleIdentifier,
            launchAgent: runByLaunchAgent, login: .system,
            alreadyRunning: { id in
                NSRunningApplication.runningApplications(withBundleIdentifier: id)
                    .contains { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            },
            welcome: { showWelcome($0) },
            watchCaptures: {
                controller.start()
                settingsMenu.start()
            },
            openServer: { endpoint in
                try ReceiverServer(
                    port: endpoint.port,
                    onReply: { NSLog("ShotPrompt receiver: %@", replyLogLine($0, $1)) },
                    handler: endpoint.respond)
            })
    }
}

// Everything the app does before its run loop, in order. Nil when another copy already runs.
final class Launch {
    let pruneTimer: Timer
    let receiver: ReceiverServer?

    init?(_ services: LaunchServices) {
        // One copy at a time: a login item and the LaunchAgent could both start one.
        guard !services.alreadyRunning(services.bundleID ?? "") else {
            NSLog("ShotPrompt is already running")
            return nil
        }
        // Screenshots sent to a CLI or chat app go after a day, also while the app keeps running.
        let prune = { pruneStaged(in: services.staging, now: Date(), maxAge: 24 * 3600) }
        prune()
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in prune() }
        let inApplications = isInApplicationsFolder(services.bundlePath, home: services.configuration.home)
        configureFirstLaunch(
            defaults: services.defaults, launchAgent: services.launchAgent, inApplications: inApplications,
            bundled: services.bundleID != nil, login: services.login
        ) {
            services.welcome(welcomeText(target: currentTarget(), inApplications: inApplications))
        }
        watchHitches()
        // receiverOnly: a stand-in Mac serves the phone and nothing else.
        if !services.defaults.bool(forKey: receiverOnlyKey) { services.watchCaptures() }
        receiver = Self.startReceiver(services)
    }

    // The phone receiver (ios/README.md): on only when receiverPort and
    // receiverToken are set. Read once at launch; restart the agent after a change.
    private static func startReceiver(_ services: LaunchServices) -> ReceiverServer? {
        guard
            let endpoint = MacReceiver(
                config: services.configuration, defaults: services.defaults,
                imageDirectory: services.phoneImages, probe: services.probe)
        else { return nil }
        do {
            let server = try services.openServer(endpoint)
            server.start { error in
                NSLog("ShotPrompt receiver on 127.0.0.1:%d: %@", Int(endpoint.port), error ?? "listening")
            }
            return server
        } catch {
            NSLog("ShotPrompt receiver could not start: %@", error.localizedDescription)
            return nil
        }
    }
}

// Once the run loop is up, so the alert comes forward like any app's.
func showWelcome(
    _ text: String,
    present: @escaping (NSAlert) -> Void = { alert in
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
) {
    DispatchQueue.main.async {
        let alert = NSAlert()
        alert.messageText = "ShotPrompt is running"
        alert.informativeText = text
        present(alert)
    }
}
