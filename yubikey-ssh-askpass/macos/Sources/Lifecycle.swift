import Darwin
import Foundation
import os

// MARK: - Diagnostics & Centralized Constants

private let askpassLog = Logger(subsystem: "com.grimreaper.yubikey-askpass", category: "askpass")

/// Emits static, secret-free failure diagnostics to unified logging (never stdout).
func logDiagnostic(_ message: String) {
    askpassLog.error("\(message, privacy: .public)")
}

enum AskpassConstants {
    static let maxPromptBytes: Int = 4_096
    static let watchPipeEnvKey: String = "_YUBIKEY_WATCH_FD"

    static let minTimeoutSeconds: Int = 1
    static let maxTimeoutSeconds: Int = 120
    static let defaultTouchTimeoutSeconds: Int = 35
    static let defaultConfirmTimeoutSeconds: Int = 35
    static let defaultPinTimeoutSeconds: Int = 65

    static let touchDebounceMicros: useconds_t = 60_000
    static let watchPollAttempts: Int = 100
    static let watchPollMicros: useconds_t = 5_000
    static let watchSettleMicros: useconds_t = 70_000

    static let boundedExitFallbackMs: Int = 200
    static let focusWindowSeconds: TimeInterval = 2.0
    static let maxAutoFocusAttempts: Int = 5
    static let startupFocusTimerInterval: TimeInterval = 0.25
    static let startupFocusTimerTicks: Int = 4

    static let cardWidth: CGFloat = 468
    static let previewCanvasSize = NSSize(width: 640, height: 380)

    static let trustedBinaryPrefixes: [String] = [
        "/opt/homebrew/bin/",
        "/opt/homebrew/Cellar/openssh/",
        "/opt/homebrew/opt/openssh/",
        "/usr/local/bin/",
        "/usr/local/Cellar/openssh/",
        "/usr/local/opt/openssh/",
        "/usr/bin/",
        "/usr/libexec/",
        "/nix/store/",
        "/run/current-system/sw/",
    ]

    static let trustedSkHelperPrefixes: [String] = [
        "/opt/homebrew/Cellar/openssh/",
        "/opt/homebrew/opt/openssh/",
        "/usr/local/Cellar/openssh/",
        "/usr/local/opt/openssh/",
        "/usr/libexec/",
        "/nix/store/",
        "/run/current-system/sw/",
    ]
}

// MARK: - Operational Modes & Pure CLI / Environment Parsing

enum AskpassMode: Sendable, Equatable {
    case touch
    case confirm
    case pin
    case watchSkHelper(agentPID: pid_t, previousAppPID: pid_t?)
}

/// Fail-closed SIGTERM policy: ONLY OpenSSH notify_complete() (.touch / .watchSkHelper)
/// expects exit 0 on SIGTERM. In .confirm (ssh-add -c) and .pin modes, SIGTERM MUST exit 1.
func sigTermExitCode(for mode: AskpassMode) -> Int32 {
    switch mode {
    case .touch, .watchSkHelper:
        return 0
    case .confirm, .pin:
        return 1
    }
}

struct LaunchConfig: Sendable, Equatable {
    let mode: AskpassMode
    let promptText: String
    let isSynthesizedFallback: Bool
    let isCliMode: Bool
    let watchedPPID: pid_t
    let checkDirectPPID: Bool
    let timeoutSeconds: Int
    let watchPromptFD: Int32?
}

enum LaunchDecision: Sendable, Equatable {
    case selfTest
    case renderPreview(outputDir: String)
    case invalidArguments(String)
    case earlyExit(Int32)
    case runModal(LaunchConfig)
}

/// Pure, side-effect-free launch parser so all CLI gating, timeout clamping,
/// watcher validation, and fallback defaults are unit-testable without NSApp.
func parseLaunchDecision(
    args: [String],
    env: [String: String],
    origPPID: pid_t
) -> LaunchDecision {
    let isCliMode = (env["YUBIKEY_ASKPASS_CLI"] == "1")
    let hasAskpassPromptEnv = (env["SSH_ASKPASS_PROMPT"] != nil)

    // CLI-only headless self-test & offscreen preview modes (gated behind YUBIKEY_ASKPASS_CLI=1)
    if isCliMode && !hasAskpassPromptEnv {
        if args.first == "--self-test" {
            guard args.count == 1 else {
                return .invalidArguments("Unexpected arguments after --self-test")
            }
            return .selfTest
        }
        if args.first == "--render-preview" {
            guard args.count == 2, !args[1].isEmpty else {
                return .invalidArguments("Usage: --render-preview <output-dir>")
            }
            return .renderPreview(outputDir: args[1])
        }
    }

    let mode: AskpassMode
    var promptText = ""
    var timeoutOverride: Int?
    var watchPromptFD: Int32?

    if !hasAskpassPromptEnv, args.first == "--watch-sk-helper" {
        guard args.count >= 2, let agentPID = pid_t(args[1]), agentPID > 1 else {
            return .earlyExit(0)
        }
        let prevPID: pid_t? = (args.count >= 3 ? pid_t(args[2]) : nil).flatMap { $0 > 1 ? $0 : nil }
        mode = .watchSkHelper(agentPID: agentPID, previousAppPID: prevPID)
        watchPromptFD = env[AskpassConstants.watchPipeEnvKey]
            .flatMap { Int32($0) }
            .flatMap { $0 >= 3 ? $0 : nil }
    } else {
        if isCliMode {
            var idx = 0
            var sawTimeoutOption = false
            var foundPromptArg = false
            while idx < args.count {
                let arg = args[idx]
                if arg == "--timeout" {
                    sawTimeoutOption = true
                    guard idx + 1 < args.count, let secs = Int(args[idx + 1]) else {
                        return .invalidArguments("Invalid or missing integer value for --timeout")
                    }
                    timeoutOverride = min(
                        max(secs, AskpassConstants.minTimeoutSeconds),
                        AskpassConstants.maxTimeoutSeconds
                    )
                    idx += 2
                } else if !hasAskpassPromptEnv && arg == "--" {
                    idx += 1
                    if idx < args.count {
                        promptText = args[idx]
                        foundPromptArg = true
                        idx += 1
                    }
                    break
                } else if !hasAskpassPromptEnv && arg.hasPrefix("--") {
                    return .invalidArguments("Unknown CLI option: \(arg)")
                } else {
                    promptText = arg
                    foundPromptArg = true
                    idx += 1
                    break
                }
            }
            if !hasAskpassPromptEnv && idx < args.count {
                return .invalidArguments("Unexpected trailing argument: \(args[idx])")
            }
            if sawTimeoutOption && !foundPromptArg {
                return .invalidArguments("Missing prompt argument after --timeout")
            }
        } else {
            // Never interpret argv[1] as --flags when invoked by OpenSSH
            promptText = args.first ?? ""
        }

        let hint = env["SSH_ASKPASS_PROMPT"]?.lowercased() ?? ""
        if hint == "none" {
            mode = .touch
        } else if hint == "confirm" {
            mode = .confirm
        } else {
            mode = .pin
        }
    }

    let isSynthesizedFallback: Bool
    if case .watchSkHelper = mode {
        // Actual prompt text is read from the inherited anonymous pipe fd in main()
        isSynthesizedFallback = false
    } else {
        let trimmedPrompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        isSynthesizedFallback = trimmedPrompt.isEmpty
        if isSynthesizedFallback {
            switch mode {
            case .touch, .watchSkHelper:
                promptText = "Confirm user presence for key ED25519-SK"
            case .confirm:
                promptText = "Allow use of SSH key?"
            case .pin:
                promptText = "Enter passphrase or PIN:"
            }
        }
    }

    let watchedPPID: pid_t
    let checkDirectPPID: Bool
    let defaultTimeout: Int

    switch mode {
    case .watchSkHelper(let agentPID, _):
        watchedPPID = agentPID
        checkDirectPPID = false
        defaultTimeout = AskpassConstants.defaultTouchTimeoutSeconds
    case .touch:
        guard origPPID > 1 else { return .earlyExit(1) }
        watchedPPID = origPPID
        checkDirectPPID = true
        defaultTimeout = AskpassConstants.defaultTouchTimeoutSeconds
    case .confirm:
        guard origPPID > 1 else { return .earlyExit(1) }
        watchedPPID = origPPID
        checkDirectPPID = true
        defaultTimeout = AskpassConstants.defaultConfirmTimeoutSeconds
    case .pin:
        guard origPPID > 1 else { return .earlyExit(1) }
        watchedPPID = origPPID
        checkDirectPPID = true
        defaultTimeout = AskpassConstants.defaultPinTimeoutSeconds
    }

    return .runModal(
        LaunchConfig(
            mode: mode,
            promptText: promptText,
            isSynthesizedFallback: isSynthesizedFallback,
            isCliMode: isCliMode,
            watchedPPID: watchedPPID,
            checkDirectPPID: checkDirectPPID,
            timeoutSeconds: timeoutOverride ?? defaultTimeout,
            watchPromptFD: watchPromptFD
        )
    )
}

// MARK: - Encapsulated Process Lifecycle, Signals & Watchdogs

private struct LifecycleState: Sendable {
    var appKitActive: Bool = false
    var exiting: Bool = false
    var exitCode: Int32 = 1
    var didEnableSecureInput: Bool = false
    var sources: [any DispatchSourceProtocol & Sendable] = []
    var teardownHandler: (@MainActor @Sendable (Int32, Bool) -> Void)?
}

private let gLifecycle = OSAllocatedUnfairLock(initialState: LifecycleState())
private let gWatchdogQueue = DispatchQueue(
    label: "com.grimreaper.yubikey-askpass.watchdog",
    qos: .userInteractive
)

enum Lifecycle {
    static func registerTeardownHandler(_ handler: @escaping @MainActor @Sendable (Int32, Bool) -> Void) {
        gLifecycle.withLock { $0.teardownHandler = handler }
    }

    /// Marks AppKit active or returns the pending exit code if a signal/watchdog raced launch.
    static func activateAppKitOrPendingExit() -> Int32? {
        gLifecycle.withLock { state in
            if state.exiting { return state.exitCode }
            state.appKitActive = true
            return nil
        }
    }

    static func beginExit(code: Int32) -> Bool {
        gLifecycle.withLock { state in
            if state.exiting { return false }
            state.exiting = true
            state.exitCode = code
            return true
        }
    }

    static func isExiting() -> Bool {
        gLifecycle.withLock { $0.exiting }
    }

    static func setSecureInputEnabled(_ enabled: Bool) {
        gLifecycle.withLock { $0.didEnableSecureInput = enabled }
    }

    static func consumeSecureInputEnabled() -> Bool {
        gLifecycle.withLock { state in
            let had = state.didEnableSecureInput
            state.didEnableSecureInput = false
            return had
        }
    }

    static func triggerBoundedExit(code: Int32, isExplicitCancel: Bool) {
        let (appActive, handler) = gLifecycle.withLock { state -> (Bool, (@MainActor @Sendable (Int32, Bool) -> Void)?) in
            if !state.appKitActive {
                state.exiting = true
                state.exitCode = code
                return (false, nil)
            }
            return (true, state.teardownHandler)
        }

        if !appActive {
            Darwin._exit(code)
        }

        // Kernel-level fallback independent of @MainActor so notify_complete() waitpid never hangs
        gWatchdogQueue.asyncAfter(deadline: .now() + .milliseconds(AskpassConstants.boundedExitFallbackMs)) {
            Darwin._exit(code)
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let handler {
                    handler(code, isExplicitCancel)
                } else {
                    Darwin._exit(code)
                }
            }
        }
    }

    static func installWatchdogs(
        mode: AskpassMode,
        watchedPPID: pid_t,
        checkDirectPPID: Bool,
        timeoutSeconds: Int
    ) {
        Darwin.signal(SIGTERM, SIG_IGN)
        Darwin.signal(SIGINT, SIG_IGN)
        Darwin.signal(SIGHUP, SIG_IGN)

        var installed: [any DispatchSourceProtocol & Sendable] = []

        let termCode = sigTermExitCode(for: mode)
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: gWatchdogQueue)
        sigTerm.setEventHandler { triggerBoundedExit(code: termCode, isExplicitCancel: false) }
        sigTerm.resume()
        installed.append(sigTerm)

        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: gWatchdogQueue)
        sigInt.setEventHandler { triggerBoundedExit(code: 1, isExplicitCancel: true) }
        sigInt.resume()
        installed.append(sigInt)

        let sigHup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: gWatchdogQueue)
        sigHup.setEventHandler { triggerBoundedExit(code: 1, isExplicitCancel: true) }
        sigHup.resume()
        installed.append(sigHup)

        if watchedPPID > 1 {
            let procSrc = DispatchSource.makeProcessSource(
                identifier: watchedPPID,
                eventMask: .exit,
                queue: gWatchdogQueue
            )
            procSrc.setEventHandler { triggerBoundedExit(code: 1, isExplicitCancel: false) }
            procSrc.resume()
            installed.append(procSrc)

            // TOCTOU re-check immediately after resuming process exit monitor
            if checkDirectPPID && getppid() != watchedPPID {
                Darwin._exit(1)
            }
            if Darwin.kill(watchedPPID, 0) != 0 && errno == ESRCH {
                Darwin._exit(1)
            }
        }

        let clampedTimeout = min(
            max(timeoutSeconds, AskpassConstants.minTimeoutSeconds),
            AskpassConstants.maxTimeoutSeconds
        )
        let timer = DispatchSource.makeTimerSource(queue: gWatchdogQueue)
        timer.schedule(deadline: .now() + .seconds(clampedTimeout))
        timer.setEventHandler { triggerBoundedExit(code: 1, isExplicitCancel: false) }
        timer.resume()
        installed.append(timer)

        let sourcesSnapshot = installed
        gLifecycle.withLock { $0.sources.append(contentsOf: sourcesSnapshot) }
    }
}
