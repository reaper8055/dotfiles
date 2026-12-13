import AppKit
import Carbon.HIToolbox
import Darwin
import Foundation

// MARK: - Deterministic Anti-Thrash Focus Rate Limiter

struct FocusRateLimiter: Sendable {
    private var recentTimestamps: [TimeInterval] = []
    let windowSeconds: TimeInterval
    let maxAttempts: Int

    init(
        windowSeconds: TimeInterval = AskpassConstants.focusWindowSeconds,
        maxAttempts: Int = AskpassConstants.maxAutoFocusAttempts
    ) {
        self.windowSeconds = windowSeconds
        self.maxAttempts = maxAttempts
    }

    mutating func allowAutoFocus(now: TimeInterval) -> Bool {
        recentTimestamps = recentTimestamps.filter { now - $0 < windowSeconds }
        if recentTimestamps.count >= maxAttempts {
            return false
        }
        recentTimestamps.append(now)
        return true
    }

    mutating func reset() {
        recentTimestamps.removeAll()
    }
}

// MARK: - Main Askpass Application Controller

@MainActor
final class AskpassController: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private let mode: AskpassMode
    private let parsed: ParsedPrompt
    private let style: ThemeStyle
    private let origPPID: pid_t
    private let trustedCaller: Bool
    private let isCliMode: Bool
    private let latchedSkHelper: SkHelperTarget?

    private var previousFrontmostApp: NSRunningApplication?
    private var overlays: [OverlayWindow] = []
    private var primaryOverlay: OverlayWindow?
    private var cardView: PromptCardView?
    private var focusTimer: Timer?
    private var focusAttempts: Int = 0
    private var focusLimiter = FocusRateLimiter()
    private var focusReassertPending: Bool = false
    private var didAcquireSecureInputRef: Bool = false
    private var secureInputActive: Bool = false
    private var didPromoteToRegular: Bool = false
    private var skHelperExitSource: DispatchSourceProcess?
    private var observers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    init(
        mode: AskpassMode,
        parsed: ParsedPrompt,
        style: ThemeStyle,
        origPPID: pid_t,
        trustedCaller: Bool,
        isCliMode: Bool,
        latchedSkHelper: SkHelperTarget?
    ) {
        self.mode = mode
        self.parsed = parsed
        self.style = style
        self.origPPID = origPPID
        self.trustedCaller = trustedCaller
        self.isCliMode = isCliMode
        self.latchedSkHelper = latchedSkHelper
        super.init()
        Lifecycle.registerTeardownHandler { [weak self] code, isCancel in
            self?.teardownAndExit(code: code, isExplicitCancel: isCancel)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        switch mode {
        case .watchSkHelper(_, let prevPID):
            if let pid = prevPID, isSameUIDProcess(pid) {
                self.previousFrontmostApp = NSRunningApplication(processIdentifier: pid)
            } else {
                self.previousFrontmostApp = NSWorkspace.shared.frontmostApplication
            }
        default:
            self.previousFrontmostApp = NSWorkspace.shared.frontmostApplication
        }

        // Propagate actual pending exitCode (never hardcoded 0, preventing fail-open on confirm)
        if let pendingExit = Lifecycle.activateAppKitOrPendingExit() {
            Darwin._exit(pendingExit)
        }

        installEditMenu()

        // Enable Secure Keyboard Entry (protects both PIN typing & touch modal from CGEventTaps)
        let secStatus = EnableSecureEventInput()
        if secStatus == noErr {
            didAcquireSecureInputRef = true
            Lifecycle.setSecureInputEnabled(true)
        } else {
            logDiagnostic("EnableSecureEventInput failed with OSStatus \(secStatus)")
        }
        secureInputActive = (secStatus == noErr && IsSecureEventInputEnabled())

        buildUI()
        installSystemObservers()
        installSkHelperWatcherIfNeeded()
        activateAndLock()
    }

    private func installEditMenu() {
        // Omit Cut & Copy to minimize pasteboard surface; keep Paste & Select All for password managers.
        let mainMenu = NSMenu()
        mainMenu.addItem(NSMenuItem())

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    private func buildUI() {
        let card = PromptCardView(
            mode: mode,
            parsed: parsed,
            style: style,
            target: self,
            cancelAction: #selector(handleCancelButton),
            confirmAction: #selector(handleConfirmButton),
            submitAction: #selector(handleSubmitPIN),
            retrySecureInputAction: #selector(handleRetrySecureInput),
            animatePulse: true
        )
        card.pinField?.delegate = self
        card.widthAnchor.constraint(equalToConstant: AskpassConstants.cardWidth).isActive = true
        self.cardView = card

        reconcileOverlays()
        hardenFieldEditor()
    }

    private func hardenFieldEditor() {
        guard let overlay = primaryOverlay, let field = cardView?.pinField else { return }
        if let editor = overlay.fieldEditor(true, for: field) as? NSTextView {
            configureSecureFieldEditor(editor)
        }
    }

    /// Reconciles overlays in-place on display hotplug WITHOUT detaching cardView or closing primaryOverlay,
    /// preserving NSSecureTextView field editor, partial PIN, and exact HIToolbox EnableSecureEventInput refcount.
    private func reconcileOverlays() {
        let screens = NSScreen.screens
        guard let primaryScreen = targetScreen(from: screens) else { return }
        let appearance = NSAppearance(named: style.isDark ? .darkAqua : .aqua)

        if let existingPrimary = primaryOverlay {
            existingPrimary.setFrame(primaryScreen.frame, display: true)
            for overlay in overlays where overlay !== existingPrimary {
                overlay.orderOut(nil)
                overlay.close()
            }
            overlays = [existingPrimary]
        } else {
            let primary = OverlayWindow(
                screen: primaryScreen,
                isPrimary: true,
                mode: mode,
                backdropColor: style.backdropColor
            )
            primary.appearance = appearance
            primary.backdropView.onBackgroundClick = { [weak self] in
                self?.reassertFocus(isAutomatic: false)
            }
            if let card = cardView {
                card.appearance = appearance
                primary.backdropView.addSubview(card)
                NSLayoutConstraint.activate([
                    card.centerXAnchor.constraint(equalTo: primary.backdropView.centerXAnchor),
                    card.centerYAnchor.constraint(equalTo: primary.backdropView.centerYAnchor),
                ])
            }
            primary.onCancel = { [weak self] in
                self?.teardownAndExit(code: 1, isExplicitCancel: true)
            }
            primary.onConfirm = { [weak self] in
                self?.teardownAndExit(code: 0, isExplicitCancel: false)
            }
            self.primaryOverlay = primary
            self.overlays = [primary]
        }

        for screen in screens where screen != primaryScreen {
            let secondary = OverlayWindow(
                screen: screen,
                isPrimary: false,
                mode: mode,
                backdropColor: style.backdropColor
            )
            secondary.appearance = appearance
            secondary.backdropView.onBackgroundClick = { [weak self] in
                self?.reassertFocus(isAutomatic: false)
            }
            overlays.append(secondary)
        }
    }

    private func targetScreen(from screens: [NSScreen]) -> NSScreen? {
        guard !screens.isEmpty else { return nil }
        let mouse = NSEvent.mouseLocation
        if let underMouse = screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return underMouse
        }
        return NSScreen.main ?? screens.first
    }

    private func activateAndLock() {
        // 1. Order all OverlayWindows front while still .accessory (prevents Fullscreen Space swoosh)
        for overlay in overlays where overlay !== primaryOverlay {
            overlay.orderFrontRegardless()
        }
        primaryOverlay?.orderFrontRegardless()

        // 2. Stage-Manager-aware process-switch locking
        let stageManagerOn = (UserDefaults(suiteName: "com.apple.WindowManager")?.bool(forKey: "GloballyEnabled") == true)
        if !stageManagerOn {
            if NSApp.setActivationPolicy(.regular) {
                didPromoteToRegular = true
            }
            NSApp.activate(ignoringOtherApps: true)
            var opts: NSApplication.PresentationOptions = [
                .hideDock,
                .hideMenuBar,
                .disableAppleMenu,
                .disableProcessSwitching,
                .disableHideApplication,
                .disableCursorLocationAssistance,
            ]
            if #available(macOS 27.0, *) {
                opts.insert(.disableScreenCornerInteractions)
            }
            NSApp.presentationOptions = opts
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

        primaryOverlay?.makeKeyAndOrderFront(nil)
        updatePinFieldEditability()

        focusAttempts = 0
        focusTimer = Timer.scheduledTimer(
            timeInterval: AskpassConstants.startupFocusTimerInterval,
            target: self,
            selector: #selector(handleFocusTimerTick(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    @objc private func handleFocusTimerTick(_ timer: Timer) {
        focusAttempts += 1
        if focusAttempts > AskpassConstants.startupFocusTimerTicks {
            timer.invalidate()
            focusTimer = nil
            return
        }
        if !NSApp.isActive || !(primaryOverlay?.isKeyWindow ?? false) {
            reassertFocus(isAutomatic: true)
        } else {
            updatePinFieldEditability()
        }
    }

    private func updatePinFieldEditability() {
        guard let overlay = primaryOverlay, let field = cardView?.pinField else { return }
        let focused = NSApp.isActive && overlay.isKeyWindow
        field.isEditable = focused
        if focused {
            hardenFieldEditor()
            if overlay.firstResponder !== field.currentEditor() {
                overlay.makeFirstResponder(field)
                hardenFieldEditor()
            }
        }
        cardView?.updateSecurityState(secureInputActive: secureInputActive, focusPaused: !focused)
    }

    private func reassertFocus(isAutomatic: Bool) {
        guard !Lifecycle.isExiting() else { return }

        if isAutomatic {
            // Coalesce didResignKey + didResignActive within the same runloop turn into 1 token
            if focusReassertPending { return }
            focusReassertPending = true
            DispatchQueue.main.async { [weak self] in
                self?.focusReassertPending = false
            }
            if !focusLimiter.allowAutoFocus(now: ProcessInfo.processInfo.systemUptime) {
                cardView?.pinField?.isEditable = false
                cardView?.updateSecurityState(secureInputActive: secureInputActive, focusPaused: true)
                return
            }
        } else {
            focusLimiter.reset()
        }

        NSApp.activate(ignoringOtherApps: true)
        guard let overlay = primaryOverlay else { return }
        overlay.orderFrontRegardless()
        overlay.makeKeyAndOrderFront(nil)
        updatePinFieldEditability()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        hardenFieldEditor()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        configureSecureFieldEditor(textView)
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            teardownAndExit(code: 1, isExplicitCancel: true)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            handleSubmitPIN()
            return true
        }
        return false
    }

    private func installSystemObservers() {
        let nc = NotificationCenter.default
        let wnc = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()

        observers.append(
            nc.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.reconcileOverlays()
                    for overlay in self.overlays where overlay !== self.primaryOverlay {
                        overlay.orderFrontRegardless()
                    }
                    self.reassertFocus(isAutomatic: false)
                }
            }
        )

        observers.append(
            nc.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.cardView?.pinField?.isEditable = false
                    self.cardView?.updateSecurityState(secureInputActive: self.secureInputActive, focusPaused: true)
                    self.reassertFocus(isAutomatic: true)
                }
            }
        )

        observers.append(
            nc.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !(self.primaryOverlay?.isKeyWindow ?? false) else { return }
                    self.cardView?.pinField?.isEditable = false
                    self.cardView?.updateSecurityState(secureInputActive: self.secureInputActive, focusPaused: true)
                    self.reassertFocus(isAutomatic: true)
                }
            }
        )

        observers.append(
            nc.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updatePinFieldEditability()
                }
            }
        )

        observers.append(
            nc.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updatePinFieldEditability()
                }
            }
        )

        observers.append(
            wnc.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.teardownAndExit(code: 1, isExplicitCancel: true)
                }
            }
        )

        distributedObservers.append(
            dnc.addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.teardownAndExit(code: 1, isExplicitCancel: true)
                }
            }
        )
    }

    private func installSkHelperWatcherIfNeeded() {
        guard case .watchSkHelper = mode, let target = latchedSkHelper else { return }
        let src = DispatchSource.makeProcessSource(
            identifier: target.pid,
            eventMask: .exit,
            queue: .main
        )
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.teardownAndExit(code: 0, isExplicitCancel: false)
            }
        }
        src.resume()
        self.skHelperExitSource = src

        // TOCTOU re-check after .resume()
        if !isSameLiveProcess(target) {
            teardownAndExit(code: 0, isExplicitCancel: false)
        }
    }

    @objc private func handleRetrySecureInput() {
        guard !secureInputActive else { return }
        if didAcquireSecureInputRef {
            secureInputActive = IsSecureEventInputEnabled()
        } else {
            let secStatus = EnableSecureEventInput()
            if secStatus == noErr {
                didAcquireSecureInputRef = true
                Lifecycle.setSecureInputEnabled(true)
            } else {
                logDiagnostic("Retry EnableSecureEventInput failed with OSStatus \(secStatus)")
            }
            secureInputActive = (secStatus == noErr && IsSecureEventInputEnabled())
        }
        updatePinFieldEditability()
    }

    @objc private func handleCancelButton() {
        teardownAndExit(code: 1, isExplicitCancel: true)
    }

    @objc private func handleConfirmButton() {
        teardownAndExit(code: 0, isExplicitCancel: false)
    }

    @objc private func handleSubmitPIN() {
        guard let field = cardView?.pinField else {
            teardownAndExit(code: 1, isExplicitCancel: false)
            return
        }
        guard NSApp.isActive && (primaryOverlay?.isKeyWindow ?? false) else {
            return
        }

        let writeSucceeded = extractAndEmitPIN(from: field, in: primaryOverlay)
        guard writeSucceeded else {
            teardownAndExit(code: 1, isExplicitCancel: false)
            return
        }

        // For verified -O verify-required keys from a real OpenSSH caller, spawn detached post-PIN touch watcher
        if parsed.requiresTouchAfterPIN,
           trustedCaller,
           !isCliMode,
           let execPath = resolveSelfExecutablePath(),
           origPPID > 1
        {
            spawnDetachedWatcher(
                executablePath: execPath,
                agentPID: origPPID,
                prompt: parsed.raw,
                previousAppPID: previousFrontmostApp?.processIdentifier
            )
        }

        teardownAndExit(code: 0, isExplicitCancel: false)
    }

    private func terminateSiblingSkHelperIfApplicable() {
        switch mode {
        case .touch:
            guard origPPID > 1, getppid() == origPPID else { return }
            if let target = findLiveSkHelper(parentPID: origPPID),
               getppid() == origPPID,
               isSameLiveProcess(target)
            {
                _ = Darwin.kill(target.pid, SIGTERM)
            }
        case .watchSkHelper:
            if let target = latchedSkHelper, isSameLiveProcess(target) {
                _ = Darwin.kill(target.pid, SIGTERM)
            }
        case .confirm, .pin:
            break
        }
    }

    func teardownAndExit(code: Int32, isExplicitCancel: Bool) {
        guard Lifecycle.beginExit(code: code) else { return }

        focusTimer?.invalidate()
        focusTimer = nil
        skHelperExitSource?.cancel()
        skHelperExitSource = nil

        if isExplicitCancel {
            terminateSiblingSkHelperIfApplicable()
        }

        // Wipe any residual uncommitted PIN text before resigning first responder
        if let field = cardView?.pinField {
            wipeSecureField(field, in: primaryOverlay)
        }

        // 1. Resign first responder FIRST so NSSecureTextView decrements HIToolbox refcount (2 -> 1)
        primaryOverlay?.makeFirstResponder(nil)

        // 2. Hide overlay windows
        for overlay in overlays {
            overlay.orderOut(nil)
        }

        // 3. Release our own Secure Event Input refcount (1 -> 0 -> synchronous SLSSetSecureEventInput false)
        if Lifecycle.consumeSecureInputEnabled() {
            _ = DisableSecureEventInput()
        }

        // 4. Release presentationOptions if promoted to .regular
        if didPromoteToRegular {
            NSApp.presentationOptions = []
        }

        // 5. Cooperatively restore focus to same-UID previous app (e.g. Fullscreen Ghostty) with zero Space swoosh
        if let prev = previousFrontmostApp,
           !prev.isTerminated,
           prev.processIdentifier != getpid(),
           isSameUIDProcess(prev.processIdentifier)
        {
            NSApp.yieldActivation(to: prev)
            _ = prev.activate(options: [])
        }

        fflush(stdout)
        Darwin._exit(code)
    }
}
