import AppKit
import Darwin
import Foundation

// MARK: - Headless Offscreen Preview Renderer (Zero Focus Steal / Zero Shield)

@MainActor
private func renderOffscreenPreviews(to outDir: String) -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let fm = FileManager.default
    do {
        try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    } catch {
        fputs("Failed to create output directory: \(error)\n", stderr)
        return 1
    }

    let style = ThemeStyle.gruvboxDark
    let appearance = NSAppearance(named: style.isDark ? .darkAqua : .aqua)

    let samples: [(filename: String, mode: AskpassMode, prompt: String)] = [
        (
            "preview-touch.png",
            .touch,
            "Confirm user presence for key ED25519-SK SHA256:DzP8vl1HKuFfr3VBk373vgrxWEq91fq7vtXJEA0POD5"
        ),
        (
            "preview-pin.png",
            .pin,
            "Enter PIN and confirm user presence for ED25519-SK key SHA256:DzP8vl1HKuFfr3VBk373vgrxWEq91fq7vtXJEA0POD5: "
        ),
        (
            "preview-confirm.png",
            .confirm,
            "Allow use of key github-yk5-nano-a?\nKey fingerprint SHA256:DzP8vl1HKuFfr3VBk373vgrxWEq91fq7vtXJEA0POD5."
        ),
    ]

    let canvasSize = AskpassConstants.previewCanvasSize
    let dummyTarget = NSObject()

    for sample in samples {
        let parsed = ParsedPrompt(raw: sample.prompt, trustedCaller: true)
        let container = NSView(frame: NSRect(origin: .zero, size: canvasSize))
        container.wantsLayer = true
        container.appearance = appearance
        container.layer?.backgroundColor = style.previewBackdropColor.cgColor

        let card = PromptCardView(
            mode: sample.mode,
            parsed: parsed,
            style: style,
            target: dummyTarget,
            cancelAction: #selector(NSObject.description),
            confirmAction: #selector(NSObject.description),
            submitAction: #selector(NSObject.description),
            retrySecureInputAction: #selector(NSObject.description),
            animatePulse: false
        )
        card.appearance = appearance
        container.addSubview(card)

        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: AskpassConstants.cardWidth),
            card.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])

        let offscreen = NSWindow(
            contentRect: NSRect(origin: .zero, size: canvasSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        offscreen.appearance = appearance
        offscreen.contentView = container
        container.layoutSubtreeIfNeeded()

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(canvasSize.width * 2),
            pixelsHigh: Int(canvasSize.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            fputs("Failed to allocate bitmap rep for \(sample.filename)\n", stderr)
            return 1
        }
        let srgbRep = rep.retagging(with: .sRGB) ?? rep
        srgbRep.size = canvasSize
        container.cacheDisplay(in: container.bounds, to: srgbRep)

        guard let pngData = srgbRep.representation(using: .png, properties: [:]) else {
            fputs("Failed to encode PNG for \(sample.filename)\n", stderr)
            return 1
        }

        let outURL = URL(fileURLWithPath: outDir).appendingPathComponent(sample.filename)
        do {
            try pngData.write(to: outURL)
        } catch {
            fputs("Failed to write \(outURL.path): \(error)\n", stderr)
            return 1
        }
    }

    return 0
}

// MARK: - Split Pure & AppKit Self-Tests (Status Strictly to stderr)

private func failTest(_ message: String) -> Int32 {
    fputs("FAIL: \(message)\n", stderr)
    return 1
}

/// Zero-NSApp pure value & POSIX security self-tests (safe even in headless SSH/CI sessions).
private func runPureSelfTests() -> Int32 {
    // 1. C1: SIGTERM fail-closed policy across all modes
    guard sigTermExitCode(for: .touch) == 0,
          sigTermExitCode(for: .watchSkHelper(agentPID: 2, previousAppPID: nil)) == 0,
          sigTermExitCode(for: .confirm) == 1,
          sigTermExitCode(for: .pin) == 1
    else {
        return failTest("SIGTERM fail-closed exit code invariant violated")
    }

    // 2. FocusRateLimiter anti-thrash cap (5 attempts / 2.0s)
    var limiter = FocusRateLimiter(windowSeconds: 2.0, maxAttempts: 5)
    for i in 0..<5 {
        guard limiter.allowAutoFocus(now: 10.0 + Double(i) * 0.2) else {
            return failTest("FocusRateLimiter unexpectedly rejected attempt \(i)")
        }
    }
    guard !limiter.allowAutoFocus(now: 11.0) else {
        return failTest("FocusRateLimiter failed to cap 6th attempt within 2.0s")
    }
    guard limiter.allowAutoFocus(now: 13.5) else {
        return failTest("FocusRateLimiter failed to recover after window expired")
    }

    // 3. M2/M3: CLI launch parser invariants (without NSApp)
    let nonCliSelfTest = parseLaunchDecision(args: ["--self-test"], env: [:], origPPID: 100)
    guard case .runModal(let nonCliCfg) = nonCliSelfTest, nonCliCfg.promptText == "--self-test" else {
        return failTest("M3 violation: --self-test honored without YUBIKEY_ASKPASS_CLI=1")
    }
    let envBlockedSelfTest = parseLaunchDecision(
        args: ["--self-test"],
        env: ["YUBIKEY_ASKPASS_CLI": "1", "SSH_ASKPASS_PROMPT": "none"],
        origPPID: 100
    )
    guard case .runModal = envBlockedSelfTest else {
        return failTest("M3 violation: --self-test honored when SSH_ASKPASS_PROMPT was set")
    }
    let badTimeout = parseLaunchDecision(
        args: ["--timeout", "notanint", "Enter PIN"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    )
    guard case .invalidArguments = badTimeout else {
        return failTest("Invalid --timeout value did not return .invalidArguments")
    }
    let missingPromptAfterTimeout = parseLaunchDecision(
        args: ["--timeout", "10"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    )
    guard case .invalidArguments = missingPromptAfterTimeout else {
        return failTest("M2 violation: --timeout 10 without prompt did not return .invalidArguments")
    }
    let clampedHigh = parseLaunchDecision(
        args: ["--timeout", "999", "Enter PIN for authenticator:"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    )
    guard case .runModal(let highCfg) = clampedHigh, highCfg.timeoutSeconds == 120 else {
        return failTest("--timeout upper clamp failed")
    }
    let clampedLow = parseLaunchDecision(
        args: ["--timeout", "0", "Enter PIN for authenticator:"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    )
    guard case .runModal(let lowCfg) = clampedLow, lowCfg.timeoutSeconds == 1 else {
        return failTest("--timeout lower clamp failed")
    }
    let watchBlockedByPromptEnv = parseLaunchDecision(
        args: ["--watch-sk-helper", "42"],
        env: ["SSH_ASKPASS_PROMPT": "confirm"],
        origPPID: 100
    )
    guard case .runModal(let blockedWatchCfg) = watchBlockedByPromptEnv,
          case .confirm = blockedWatchCfg.mode
    else {
        return failTest("--watch-sk-helper was not blocked when SSH_ASKPASS_PROMPT is set")
    }
    let emptyTouchDecision = parseLaunchDecision(
        args: [],
        env: ["SSH_ASKPASS_PROMPT": "none"],
        origPPID: 100
    )
    guard case .runModal(let emptyTouchCfg) = emptyTouchDecision, emptyTouchCfg.isSynthesizedFallback else {
        return failTest("Empty prompt did not set isSynthesizedFallback")
    }
    let emptyPinDecision = parseLaunchDecision(args: [], env: [:], origPPID: 100)
    guard case .runModal(let emptyPinCfg) = emptyPinDecision,
          emptyPinCfg.promptText == "Enter passphrase or PIN:"
    else {
        return failTest("Empty PIN fallback was not neutralized")
    }

    // L1: Unknown CLI flags, arity checks, trailing args, `--` terminator, & bare `--watch-sk-helper`
    guard case .invalidArguments = parseLaunchDecision(
        args: ["--help"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    ) else {
        return failTest("L1 violation: unknown --help CLI option was not rejected")
    }
    guard case .invalidArguments = parseLaunchDecision(
        args: ["--self-test", "extra"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    ) else {
        return failTest("L1 violation: --self-test with extra arg was not rejected")
    }
    guard case .invalidArguments = parseLaunchDecision(
        args: ["--render-preview"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    ) else {
        return failTest("L1 violation: --render-preview missing output-dir was not rejected")
    }
    guard case .invalidArguments = parseLaunchDecision(
        args: ["Enter PIN:", "trailing"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    ) else {
        return failTest("L1 violation: trailing CLI argument after prompt was not rejected")
    }
    let dashTerminated = parseLaunchDecision(
        args: ["--timeout", "15", "--", "--literal-prompt"],
        env: ["YUBIKEY_ASKPASS_CLI": "1"],
        origPPID: 100
    )
    guard case .runModal(let dashCfg) = dashTerminated,
          dashCfg.promptText == "--literal-prompt",
          dashCfg.timeoutSeconds == 15
    else {
        return failTest("L1 violation: `--` option terminator failed to preserve leading-dash prompt")
    }
    guard case .earlyExit(0) = parseLaunchDecision(args: ["--watch-sk-helper"], env: [:], origPPID: 100) else {
        return failTest("L1 violation: bare --watch-sk-helper did not return .earlyExit(0)")
    }

    // 4. H2/M1: Real OpenSSH 10.6p2 prompt matrix, comment/FP spoofing, Bidi/control stripping & size cap
    let touchCert = ParsedPrompt(
        raw: "Confirm user presence for key ECDSA-SK-CERT SHA256:DzP8vl1HKuFfr3VBk373vgrxWEq91fq7vtXJEA0POD5\nfor github.com",
        trustedCaller: true
    )
    guard touchCert.isTrustedLocalPrompt && touchCert.isHardwareFidoKey && !touchCert.isUntrustedPrompt,
          touchCert.keyType == "ECDSA-SK-CERT",
          touchCert.contextLine == "for github.com"
    else {
        return failTest("ECDSA-SK-CERT touch prompt parsing failed")
    }

    // Trailing spoof text on touch line 1 must fail strict '$' anchor
    let touchTrailing = ParsedPrompt(
        raw: "Confirm user presence for key ED25519-SK SHA256:AAAA spoofed-extra",
        trustedCaller: true
    )
    guard touchTrailing.isUntrustedPrompt else {
        return failTest("M1 violation: touchRegex allowed trailing text on line 1")
    }

    // Leading newline must NOT be stripped before line-1 matching
    let leadingNL = ParsedPrompt(
        raw: "\nConfirm user presence for key ED25519-SK SHA256:AAAA",
        trustedCaller: true
    )
    guard leadingNL.isUntrustedPrompt else {
        return failTest("M1 violation: leading newline bypassed byte-0 anchor")
    }

    // Bidi U+202E and ANSI ESC must be stripped; >4096-byte prompts clamped
    let dirty = "Enter passphrase for \u{202E}evil\u{1B}[31mhost: "
    let sanitizedDirty = sanitizePromptText(dirty)
    guard !sanitizedDirty.contains("\u{202E}") && !sanitizedDirty.contains("\u{1B}") else {
        return failTest("M1 violation: Bidi or ESC survived sanitizePromptText")
    }
    let huge = String(repeating: "A", count: 20_000)
    guard sanitizePromptText(huge).utf8.count <= AskpassConstants.maxPromptBytes else {
        return failTest("M1 violation: >4096-byte prompt was not clamped")
    }

    // L2: Multi-byte UTF-8 boundary truncation must never emit U+FFFD replacement chars
    let multiByteSample = "ABCDé•🔑XYZ" // 'é' (2B), '•' (3B), '🔑' (4B)
    for limit in 1...16 {
        let truncated = sanitizePromptText(multiByteSample, maxUTF8Bytes: limit)
        guard truncated.utf8.count <= limit, !truncated.contains("\u{FFFD}") else {
            return failTest("L2 violation: UTF-8 boundary truncation at \(limit)B emitted U+FFFD or exceeded limit")
        }
    }
    let boundary4096 = String(repeating: "A", count: AskpassConstants.maxPromptBytes - 2) + "🔑"
    let clamped4096 = sanitizePromptText(boundary4096)
    guard clamped4096.utf8.count == AskpassConstants.maxPromptBytes - 2, !clamped4096.contains("\u{FFFD}") else {
        return failTest("L2 violation: 4096-byte mid-emoji truncation emitted U+FFFD")
    }

    // Standalone ssh-keygen -Y sign PIN prompt (no fingerprint) & ssh-add -K authenticator PIN badge
    let standaloneSkPin = ParsedPrompt(raw: "Enter PIN for ED25519-SK key: ", trustedCaller: true)
    guard standaloneSkPin.isTrustedLocalPrompt && standaloneSkPin.isHardwareFidoKey,
          standaloneSkPin.isPINPrompt && !standaloneSkPin.requiresTouchAfterPIN,
          standaloneSkPin.keyType == "ED25519-SK" && standaloneSkPin.fingerprint == nil
    else {
        return failTest("H2 violation: standalone ssh-keygen -Y sign PIN prompt failed")
    }
    let authPin = ParsedPrompt(raw: "Enter PIN for authenticator: ", trustedCaller: true)
    let authPinVM = PromptCardViewModel(mode: .pin, parsed: authPin)
    guard authPin.isTrustedLocalPrompt && authPin.isHardwareFidoKey && authPin.isAuthenticatorPIN,
          authPinVM.badgePrimary == "FIDO2" && authPinVM.badgeSuffix == "•  OpenSSH FIDO2"
    else {
        return failTest("L2 violation: authenticator PIN prompt missing FIDO2 badge")
    }

    // Other 4 real OpenSSH 10.6p2 local prompts
    let badPassRetry = ParsedPrompt(raw: "Bad passphrase, try again for /Users/u/.ssh/id_ed25519: ", trustedCaller: true)
    let caPin = ParsedPrompt(raw: "Enter PIN for CA key: ", trustedCaller: true)
    let pkcsPin = ParsedPrompt(raw: "Enter PIN for 'YubiKey PIV': ", trustedCaller: true)
    let barePass = ParsedPrompt(raw: "Enter passphrase: ", trustedCaller: true)
    guard badPassRetry.isTrustedLocalPrompt && !badPassRetry.isUntrustedPrompt,
          caPin.isTrustedLocalPrompt && caPin.isPINPrompt,
          pkcsPin.isTrustedLocalPrompt && pkcsPin.isPINPrompt,
          barePass.isTrustedLocalPrompt && !barePass.isUntrustedPrompt
    else {
        return failTest("H2 violation: one of the 4 real OpenSSH 10.6p2 local prompts failed")
    }

    // H2: confirm_key comment spoofing & fingerprint isolation
    let spoofConfirm = ParsedPrompt(
        raw: "Allow use of key fake-ED25519-SK SHA256:FAKEFP?\nKey fingerprint SHA256:REALFP.",
        trustedCaller: true
    )
    guard spoofConfirm.isTrustedLocalPrompt && !spoofConfirm.isHardwareFidoKey && spoofConfirm.isConfirmPrompt,
          spoofConfirm.keyType == nil,
          spoofConfirm.keyComment == "fake-ED25519-SK SHA256:FAKEFP",
          spoofConfirm.fingerprint == "SHA256:REALFP"
    else {
        return failTest("H2 violation: confirm_key comment spoofed FIDO2 badge or fingerprint")
    }

    let universalConfirm = ParsedPrompt(
        raw: "Allow use of key universal-deploy-key?\nKey fingerprint SHA256:REALFP2.\nvia bastion.example",
        trustedCaller: true
    )
    guard universalConfirm.keyType == nil && universalConfirm.keyComment == "universal-deploy-key",
          universalConfirm.fingerprint == "SHA256:REALFP2",
          universalConfirm.contextLine == "via bastion.example"
    else {
        return failTest("H2 violation: universal-deploy-key mis-parsed as RSA or lost comment")
    }

    let emptyCommentConfirm = ParsedPrompt(
        raw: "Allow use of key ?\nKey fingerprint SHA256:EMPTYCOMMENT.",
        trustedCaller: true
    )
    guard emptyCommentConfirm.isTrustedLocalPrompt && !emptyCommentConfirm.isUntrustedPrompt,
          emptyCommentConfirm.keyComment == "(no comment)",
          emptyCommentConfirm.fingerprint == "SHA256:EMPTYCOMMENT"
    else {
        return failTest("H2 violation: empty-comment confirm_key falsely flagged as phishing")
    }

    let confirmVM = PromptCardViewModel(mode: .confirm, parsed: universalConfirm)
    guard confirmVM.badgePrimary == "universal-deploy-key" && confirmVM.badgeSuffix == "•  OpenSSH Agent Confirm" else {
        return failTest("confirm ViewModel badge mismatch")
    }

    // Untrusted fallback must still be untrusted
    let untrustedFallback = ParsedPrompt(raw: emptyTouchCfg.promptText, trustedCaller: false, isSynthesizedFallback: true)
    guard untrustedFallback.isUntrustedPrompt else {
        return failTest("M2 violation: synthesized fallback trusted an untrusted caller")
    }

    let phish = ParsedPrompt(
        raw: "(user@evil.host) Enter PIN and confirm user presence for ED25519-SK key SHA256:DzP8vl1HKuFfr3VBk373vgrxWEq91fq7vtXJEA0POD5: ",
        trustedCaller: true
    )
    guard !phish.isTrustedLocalPrompt && phish.isUntrustedPrompt && !phish.requiresTouchAfterPIN && phish.keyType == nil else {
        return failTest("Phishing keyboard-interactive prompt bypassed anchored attestation!")
    }

    // 5. Built-in Gruvbox Dark theme & typography invariants (zero runtime config I/O)
    let gruvbox = ThemeStyle.gruvboxDark
    guard gruvbox.isDark,
          gruvbox.sourceLabel == "Gruvbox Dark",
          !gruvbox.fontFamilies.isEmpty,
          gruvbox.cardBackground != gruvbox.surfaceBackground,
          gruvbox.accent != gruvbox.danger,
          gruvbox.hardwareAccent != gruvbox.danger,
          gruvbox.monoFont(size: 13, weight: .medium).pointSize == 13,
          gruvbox.uiFont(size: 16, weight: .bold).pointSize == 16
    else {
        return failTest("Built-in Gruvbox Dark ThemeStyle invariant check failed")
    }

    return 0
}

@MainActor
private func runAppKitSelfTests() -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard app.activationPolicy() == .accessory else {
        return failTest("Expected .accessory activation policy, got \(app.activationPolicy().rawValue)")
    }

    let legit = ParsedPrompt(
        raw: "Enter PIN and confirm user presence for ED25519-SK key SHA256:DzP8vl1HKuFfr3VBk373vgrxWEq91fq7vtXJEA0POD5: ",
        trustedCaller: true
    )
    let style = ThemeStyle.gruvboxDark
    let frame = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    let overlay = OverlayWindow(
        frame: frame,
        isPrimary: true,
        mode: .pin,
        backdropColor: style.backdropColor
    )
    let dummy = NSObject()
    let card = PromptCardView(
        mode: .pin,
        parsed: legit,
        style: style,
        target: dummy,
        cancelAction: #selector(NSObject.description),
        confirmAction: #selector(NSObject.description),
        submitAction: #selector(NSObject.description),
        retrySecureInputAction: #selector(NSObject.description),
        animatePulse: false
    )
    overlay.backdropView.addSubview(card)

    guard overlay.level == .screenSaver else {
        return failTest("Expected OverlayWindow.level == .screenSaver (1000), got \(overlay.level.rawValue)")
    }
    guard overlay.canBecomeKey && !overlay.hidesOnDeactivate else {
        return failTest("Expected primary OverlayWindow canBecomeKey=true and hidesOnDeactivate=false")
    }
    guard card.window === overlay && card.isDescendant(of: overlay.backdropView) else {
        return failTest("Expected PromptCardView to be hosted directly inside OverlayWindow.backdropView")
    }

    // H3: Verify NSSecureTextView field editor disables NSUndoManager and records zero undo actions
    guard let field = card.pinField,
          let editor = overlay.fieldEditor(true, for: field) as? NSTextView
    else {
        return failTest("Failed to acquire NSSecureTextView field editor")
    }
    _ = field.cell?.setUpFieldEditorAttributes(editor)
    configureSecureFieldEditor(editor)
    editor.insertText("987654", replacementRange: NSRange(location: 0, length: 0))
    guard !editor.allowsUndo,
          !(editor.undoManager?.canUndo ?? false),
          !editor.isAutomaticSpellingCorrectionEnabled,
          !editor.isAutomaticTextReplacementEnabled
    else {
        return failTest("H3 violation: NSSecureTextView undo or text replacement remained active")
    }
    wipeSecureField(field, in: overlay)

    // Write status strictly to stderr (never stdout password pipe)
    fputs("macos/yubikey-ssh-askpass self-test passed (level=\(overlay.level.rawValue), policy=accessory, anti-phish=ok, undo=disabled, sigterm=fail-closed)\n", stderr)
    return 0
}

// MARK: - Entry Point

@main
struct YubiKeyAskpassMain {
    static func main() {
        hardenProcessStartup()

        let env = ProcessInfo.processInfo.environment
        let args = Array(CommandLine.arguments.dropFirst())
        let origPPID = getppid()

        let decision = parseLaunchDecision(args: args, env: env, origPPID: origPPID)
        let config: LaunchConfig

        switch decision {
        case .selfTest:
            let pureStatus = runPureSelfTests()
            if pureStatus != 0 {
                Darwin._exit(pureStatus)
            }
            let appKitStatus = MainActor.assumeIsolated {
                runAppKitSelfTests()
            }
            Darwin._exit(appKitStatus)
        case .renderPreview(let outDir):
            let status = MainActor.assumeIsolated {
                renderOffscreenPreviews(to: outDir)
            }
            Darwin._exit(status)
        case .invalidArguments(let msg):
            fputs("Error: \(msg)\n", stderr)
            Darwin._exit(2)
        case .earlyExit(let code):
            Darwin._exit(code)
        case .runModal(let parsedConfig):
            config = parsedConfig
        }

        // H1: Authenticate --watch-sk-helper agentPID BEFORE arming watchdogs or polling ssh-sk-helper
        var effectivePrompt = config.promptText
        var effectiveFallback = config.isSynthesizedFallback
        let trustedCaller: Bool

        if case .watchSkHelper(let agentPID, _) = config.mode {
            guard isTrustedOpenSSHCaller(ppid: agentPID, cliMode: false) else {
                if let fd = config.watchPromptFD { _ = Darwin.close(fd) }
                Darwin._exit(0)
            }
            trustedCaller = true
            if let fd = config.watchPromptFD, let pipePrompt = readWatchPromptPipe(fd: fd),
               !pipePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                effectivePrompt = pipePrompt
                effectiveFallback = false
            } else {
                effectivePrompt = "Confirm user presence for key ED25519-SK"
                effectiveFallback = true
            }
        } else {
            trustedCaller = isTrustedOpenSSHCaller(ppid: origPPID, cliMode: config.isCliMode)
        }

        // Arm signal, parent-PID, and wall-clock watchdogs BEFORE debounce or AppKit init
        Lifecycle.installWatchdogs(
            mode: config.mode,
            watchedPPID: config.watchedPPID,
            checkDirectPPID: config.checkDirectPPID,
            timeoutSeconds: config.timeoutSeconds
        )

        // Pre-AppKit debounce (zero WindowServer/SecureInput/focus churn on short pre-flights)
        var latchedHelper: SkHelperTarget?
        switch config.mode {
        case .touch:
            usleep(AskpassConstants.touchDebounceMicros)
        case .watchSkHelper(let agentPID, _):
            var found: SkHelperTarget?
            for _ in 0..<AskpassConstants.watchPollAttempts {
                if let candidate = findLiveSkHelper(parentPID: agentPID) {
                    found = candidate
                    break
                }
                usleep(AskpassConstants.watchPollMicros)
            }
            guard let sk = found else { Darwin._exit(0) }
            usleep(AskpassConstants.watchSettleMicros)
            guard isSameLiveProcess(sk) else { Darwin._exit(0) }
            latchedHelper = sk
        case .confirm, .pin:
            break
        }

        // Launch AppKit event loop on @MainActor
        let parsed = ParsedPrompt(
            raw: effectivePrompt,
            trustedCaller: trustedCaller,
            isSynthesizedFallback: effectiveFallback
        )
        let finalLatched = latchedHelper

        MainActor.assumeIsolated {
            let style = ThemeStyle.gruvboxDark
            let app = NSApplication.shared
            let controller = AskpassController(
                mode: config.mode,
                parsed: parsed,
                style: style,
                origPPID: origPPID,
                trustedCaller: trustedCaller,
                isCliMode: config.isCliMode,
                latchedSkHelper: finalLatched
            )
            app.delegate = controller
            app.run()
        }
    }
}
