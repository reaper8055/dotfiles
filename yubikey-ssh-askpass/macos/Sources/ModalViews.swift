import AppKit
import Carbon.HIToolbox
import Foundation

// MARK: - Secure Field Editor Hardening (Zero UndoManager PIN Residue)

@MainActor
func configureSecureFieldEditor(_ editor: NSTextView) {
    editor.allowsUndo = false
    editor.undoManager?.removeAllActions()
    editor.isAutomaticSpellingCorrectionEnabled = false
    editor.isAutomaticTextReplacementEnabled = false
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
    editor.isAutomaticTextCompletionEnabled = false
}

// MARK: - Pure Card ViewModel (Single Source of Truth for Copy & Styling)

struct PromptCardViewModel: Equatable, Sendable {
    let titleText: String
    let subtitleText: String
    let symbolName: String
    let badgePrimary: String?
    let badgeSuffix: String
    let placeholderText: String?
    let hintText: String
    let cancelTitle: String
    let primaryButtonTitle: String?
    let showsPulse: Bool
    let isDanger: Bool
    let usesHardwareTint: Bool

    init(mode: AskpassMode, parsed: ParsedPrompt) {
        self.isDanger = parsed.isUntrustedPrompt
        if let kt = parsed.keyType {
            self.badgePrimary = kt
            self.badgeSuffix = "•  OpenSSH FIDO2"
        } else if let comment = parsed.keyComment {
            self.badgePrimary = comment
            self.badgeSuffix = "•  OpenSSH Agent Confirm"
        } else if parsed.isAuthenticatorPIN {
            self.badgePrimary = "FIDO2"
            self.badgeSuffix = "•  OpenSSH FIDO2"
        } else {
            self.badgePrimary = nil
            self.badgeSuffix = "•  OpenSSH Key"
        }

        switch mode {
        case .touch, .watchSkHelper:
            self.usesHardwareTint = !parsed.isUntrustedPrompt
            self.showsPulse = !parsed.isUntrustedPrompt
            self.placeholderText = nil
            self.hintText = "Input locked • Touch sensor or press Esc"
            self.cancelTitle = "Cancel"
            self.primaryButtonTitle = nil
        case .confirm:
            self.usesHardwareTint = false
            self.showsPulse = false
            self.placeholderText = nil
            self.hintText = "Return allow • Esc deny"
            self.cancelTitle = "Deny"
            self.primaryButtonTitle = "Allow"
        case .pin:
            self.usesHardwareTint = false
            self.showsPulse = false
            if parsed.isUntrustedPrompt {
                self.placeholderText = "Enter password (NOT your YubiKey PIN)…"
            } else if parsed.isPINPrompt {
                self.placeholderText = "Enter YubiKey PIN…"
            } else {
                self.placeholderText = "Enter SSH passphrase…"
            }
            self.hintText = "Secure input • Esc cancels"
            self.cancelTitle = "Cancel"
            self.primaryButtonTitle = parsed.isUntrustedPrompt ? "Submit" : "Unlock"
        }

        if parsed.isUntrustedPrompt {
            self.symbolName = "exclamationmark.triangle.fill"
            self.titleText = "Untrusted / Remote Prompt"
            self.subtitleText = "Not a local YubiKey PIN request — do NOT enter your YubiKey PIN"
        } else {
            switch mode {
            case .touch, .watchSkHelper:
                self.symbolName = "touchid"
                self.titleText = "Touch your YubiKey"
                self.subtitleText = "Waiting for physical user presence to authorize SSH"
            case .confirm:
                self.symbolName = "checkmark.shield"
                self.titleText = "Authorize SSH Key"
                self.subtitleText = "Confirm use of this SSH identity"
            case .pin:
                self.symbolName = "key.fill"
                self.titleText = parsed.isPINPrompt ? "YubiKey PIN Required" : "SSH Passphrase Required"
                if parsed.requiresTouchAfterPIN {
                    self.subtitleText = "Enter PIN — physical touch will follow"
                } else if parsed.isAuthenticatorPIN {
                    self.subtitleText = "Enter your FIDO2 authenticator PIN"
                } else {
                    self.subtitleText = "Unlock SSH identity to continue"
                }
            }
        }
    }
}

// MARK: - Custom Styled UI Components

@MainActor
private final class StyledActionButton: NSButton {
    private let bgColor: NSColor
    private let borderColor: NSColor
    private let textColor: NSColor

    init(
        title: String,
        font: NSFont,
        backgroundColor: NSColor,
        borderColor: NSColor,
        textColor: NSColor,
        target: AnyObject?,
        action: Selector,
        minWidth: CGFloat = 102,
        height: CGFloat = 36
    ) {
        self.bgColor = backgroundColor
        self.borderColor = borderColor
        self.textColor = textColor
        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.isBordered = false
        self.wantsLayer = true
        self.target = target
        self.action = action
        self.setButtonType(.momentaryPushIn)
        self.focusRingType = .none
        self.refusesFirstResponder = true

        let para = NSMutableParagraphStyle()
        para.alignment = .center
        self.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: font,
                .foregroundColor: textColor,
                .paragraphStyle: para,
            ]
        )

        self.layer?.cornerRadius = 8
        self.layer?.borderWidth = 1
        self.layer?.backgroundColor = backgroundColor.cgColor
        self.layer?.borderColor = borderColor.cgColor

        NSLayoutConstraint.activate([
            self.heightAnchor.constraint(equalToConstant: height),
            self.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = bgColor.cgColor
        layer?.borderColor = borderColor.cgColor
    }
}

@MainActor
final class PromptCardView: NSView {
    let pinField: NSSecureTextField?
    private let mode: AskpassMode
    private let style: ThemeStyle
    private let viewModel: PromptCardViewModel
    private var pulseLayer: CALayer?
    private var pinInputContainer: NSView?
    private var degradedBanner: NSView?
    private var hintLabel: NSTextField?

    init(
        mode: AskpassMode,
        parsed: ParsedPrompt,
        style: ThemeStyle,
        target: AnyObject?,
        cancelAction: Selector,
        confirmAction: Selector,
        submitAction: Selector,
        retrySecureInputAction: Selector,
        animatePulse: Bool
    ) {
        let vm = PromptCardViewModel(mode: mode, parsed: parsed)
        self.mode = mode
        self.style = style
        self.viewModel = vm

        if let placeholder = vm.placeholderText {
            let field = NSSecureTextField(frame: .zero)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.allowsCharacterPickerTouchBarItem = false
            field.isAutomaticTextCompletionEnabled = false
            field.allowsEditingTextAttributes = false
            (field.cell as? NSSecureTextFieldCell)?.echosBullets = true
            field.font = style.monoFont(size: 14, weight: .medium)
            field.textColor = style.primaryText
            field.placeholderAttributedString = NSAttributedString(
                string: placeholder,
                attributes: [
                    .font: style.monoFont(size: 13, weight: .regular),
                    .foregroundColor: style.secondaryText.withAlphaComponent(0.65),
                ]
            )
            field.target = target
            field.action = submitAction
            self.pinField = field
        } else {
            self.pinField = nil
        }

        super.init(frame: .zero)
        self.translatesAutoresizingMaskIntoConstraints = false
        self.wantsLayer = true
        self.layer?.cornerRadius = 14
        self.layer?.borderWidth = 1.5
        self.layer?.backgroundColor = style.cardBackground.cgColor

        let borderTint = resolvedAccentColor()
        self.layer?.borderColor = borderTint.withAlphaComponent(vm.isDanger ? 0.80 : 0.45).cgColor

        let cardShadow = NSShadow()
        cardShadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        cardShadow.shadowBlurRadius = 28
        cardShadow.shadowOffset = NSSize(width: 0, height: -8)
        self.shadow = cardShadow

        buildLayout(
            mode: mode,
            parsed: parsed,
            target: target,
            cancelAction: cancelAction,
            confirmAction: confirmAction,
            submitAction: submitAction,
            retrySecureInputAction: retrySecureInputAction,
            animatePulse: animatePulse
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    /// Updates degraded Secure Event Input banner & focus-paused feedback in .pin mode.
    func updateSecurityState(secureInputActive: Bool, focusPaused: Bool) {
        guard case .pin = mode else { return }
        degradedBanner?.isHidden = secureInputActive
        pinInputContainer?.alphaValue = focusPaused ? 0.50 : 1.0

        if focusPaused {
            hintLabel?.stringValue = "Focus paused • Click window to resume"
            hintLabel?.textColor = style.danger
        } else if !secureInputActive {
            hintLabel?.stringValue = "Degraded input • Esc cancels"
            hintLabel?.textColor = style.danger
        } else {
            hintLabel?.stringValue = viewModel.hintText
            hintLabel?.textColor = style.secondaryText.withAlphaComponent(0.85)
        }
    }

    private func resolvedAccentColor() -> NSColor {
        if viewModel.isDanger { return style.danger }
        return viewModel.usesHardwareTint ? style.hardwareAccent : style.accent
    }

    private func buildLayout(
        mode: AskpassMode,
        parsed: ParsedPrompt,
        target: AnyObject?,
        cancelAction: Selector,
        confirmAction: Selector,
        submitAction: Selector,
        retrySecureInputAction: Selector,
        animatePulse: Bool
    ) {
        let rootStack = NSStackView()
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 14
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -22),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
        ])

        let iconColor = resolvedAccentColor()

        // 1. Header row (Icon + Title/Subtitle)
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 14

        let iconContainer = NSView()
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.wantsLayer = true
        iconContainer.layer?.cornerRadius = 22
        iconContainer.layer?.backgroundColor = iconColor.withAlphaComponent(0.16).cgColor
        iconContainer.layer?.borderWidth = 1
        iconContainer.layer?.borderColor = iconColor.withAlphaComponent(0.45).cgColor

        NSLayoutConstraint.activate([
            iconContainer.widthAnchor.constraint(equalToConstant: 44),
            iconContainer.heightAnchor.constraint(equalToConstant: 44),
        ])

        if animatePulse && viewModel.showsPulse {
            addPulseRing(to: iconContainer, color: iconColor)
        }

        if let sym = NSImage(systemSymbolName: viewModel.symbolName, accessibilityDescription: viewModel.titleText) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
            let imgView = NSImageView(image: sym.withSymbolConfiguration(cfg) ?? sym)
            imgView.translatesAutoresizingMaskIntoConstraints = false
            imgView.contentTintColor = iconColor
            iconContainer.addSubview(imgView)
            NSLayoutConstraint.activate([
                imgView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
                imgView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            ])
        }

        let titleStack = NSStackView()
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 3

        let titleLabel = makeLabel(
            viewModel.titleText,
            font: style.uiFont(size: 16, weight: .bold),
            color: viewModel.isDanger ? style.danger : style.primaryText
        )
        let subtitleLabel = makeLabel(
            viewModel.subtitleText,
            font: style.uiFont(size: 11.5, weight: .regular),
            color: style.secondaryText
        )
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.cell?.truncatesLastVisibleLine = true

        titleStack.addArrangedSubview(titleLabel)
        titleStack.addArrangedSubview(subtitleLabel)

        headerRow.addArrangedSubview(iconContainer)
        headerRow.addArrangedSubview(titleStack)
        rootStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        // 2. Identity / Fingerprint Surface Pill
        let pill = NSView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 9
        pill.layer?.backgroundColor = style.surfaceBackground.cgColor
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = (viewModel.isDanger ? style.danger : style.border)
            .withAlphaComponent(0.75).cgColor

        let pillStack = NSStackView()
        pillStack.translatesAutoresizingMaskIntoConstraints = false
        pillStack.orientation = .vertical
        pillStack.alignment = .leading
        pillStack.spacing = 4
        pill.addSubview(pillStack)

        NSLayoutConstraint.activate([
            pillStack.topAnchor.constraint(equalTo: pill.topAnchor, constant: 10),
            pillStack.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -10),
            pillStack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12),
            pillStack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -12),
        ])

        if parsed.isTrustedLocalPrompt, let badgePrimary = viewModel.badgePrimary {
            let metaRow = NSStackView()
            metaRow.orientation = .horizontal
            metaRow.alignment = .centerY
            metaRow.spacing = 8

            let typeTag = makeLabel(
                badgePrimary,
                font: style.monoFont(size: 10.5, weight: .bold),
                color: iconColor
            )
            typeTag.lineBreakMode = .byTruncatingTail
            typeTag.maximumNumberOfLines = 1
            typeTag.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let modeTag = makeLabel(
                viewModel.badgeSuffix,
                font: style.monoFont(size: 10.5, weight: .regular),
                color: style.secondaryText
            )
            modeTag.setContentCompressionResistancePriority(.required, for: .horizontal)

            metaRow.addArrangedSubview(typeTag)
            metaRow.addArrangedSubview(modeTag)
            pillStack.addArrangedSubview(metaRow)
            metaRow.widthAnchor.constraint(lessThanOrEqualTo: pillStack.widthAnchor).isActive = true

            if let fp = parsed.fingerprint {
                let fpLabel = makeLabel(
                    fp,
                    font: style.monoFont(size: 11.5, weight: .medium),
                    color: style.primaryText
                )
                fpLabel.lineBreakMode = .byTruncatingMiddle
                fpLabel.maximumNumberOfLines = 1
                pillStack.addArrangedSubview(fpLabel)
                fpLabel.widthAnchor.constraint(lessThanOrEqualTo: pillStack.widthAnchor).isActive = true
            }

            if let ctx = parsed.contextLine {
                let ctxLabel = makeLabel(
                    ctx,
                    font: style.monoFont(size: 10.5, weight: .regular),
                    color: style.secondaryText
                )
                ctxLabel.maximumNumberOfLines = 2
                ctxLabel.lineBreakMode = .byWordWrapping
                ctxLabel.cell?.truncatesLastVisibleLine = true
                pillStack.addArrangedSubview(ctxLabel)
            }
        } else {
            // Render verbatim without stripping line 1 (prevents server spoofing of hardware badges)
            let rawLabel = makeLabel(
                parsed.raw.trimmingCharacters(in: .whitespacesAndNewlines),
                font: style.monoFont(size: 11.5, weight: .regular),
                color: style.primaryText
            )
            rawLabel.maximumNumberOfLines = 4
            rawLabel.lineBreakMode = .byWordWrapping
            rawLabel.cell?.truncatesLastVisibleLine = true
            pillStack.addArrangedSubview(rawLabel)
        }

        rootStack.addArrangedSubview(pill)
        pill.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true

        // 3. Mode-specific interactive body (PIN input + degraded warning banner ONLY in .pin mode)
        if let field = pinField {
            let banner = NSView()
            banner.translatesAutoresizingMaskIntoConstraints = false
            banner.wantsLayer = true
            banner.layer?.cornerRadius = 8
            banner.layer?.backgroundColor = style.danger.withAlphaComponent(0.14).cgColor
            banner.layer?.borderWidth = 1
            banner.layer?.borderColor = style.danger.withAlphaComponent(0.60).cgColor
            banner.isHidden = true

            let bannerRow = NSStackView()
            bannerRow.translatesAutoresizingMaskIntoConstraints = false
            bannerRow.orientation = .horizontal
            bannerRow.alignment = .centerY
            bannerRow.spacing = 8
            banner.addSubview(bannerRow)

            let warnLbl = makeLabel(
                "Secure Keyboard Input unavailable — protection degraded",
                font: style.uiFont(size: 10.5, weight: .medium),
                color: style.danger
            )
            warnLbl.maximumNumberOfLines = 2
            warnLbl.lineBreakMode = .byWordWrapping

            let retryBtn = StyledActionButton(
                title: "Retry",
                font: style.uiFont(size: 11, weight: .semibold),
                backgroundColor: style.surfaceBackground,
                borderColor: style.danger,
                textColor: style.danger,
                target: target,
                action: retrySecureInputAction,
                minWidth: 64,
                height: 26
            )
            bannerRow.addArrangedSubview(warnLbl)
            bannerRow.addArrangedSubview(retryBtn)

            NSLayoutConstraint.activate([
                bannerRow.topAnchor.constraint(equalTo: banner.topAnchor, constant: 8),
                bannerRow.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -8),
                bannerRow.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 10),
                bannerRow.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -10),
            ])

            rootStack.addArrangedSubview(banner)
            banner.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
            self.degradedBanner = banner

            let inputContainer = NSView()
            inputContainer.translatesAutoresizingMaskIntoConstraints = false
            inputContainer.wantsLayer = true
            inputContainer.layer?.cornerRadius = 8
            inputContainer.layer?.backgroundColor = style.surfaceBackground.cgColor
            inputContainer.layer?.borderWidth = 1.5
            inputContainer.layer?.borderColor = (viewModel.isDanger ? style.danger : style.accent)
                .withAlphaComponent(0.85).cgColor
            inputContainer.addSubview(field)

            NSLayoutConstraint.activate([
                inputContainer.heightAnchor.constraint(equalToConstant: 40),
                field.leadingAnchor.constraint(equalTo: inputContainer.leadingAnchor, constant: 12),
                field.trailingAnchor.constraint(equalTo: inputContainer.trailingAnchor, constant: -12),
                field.centerYAnchor.constraint(equalTo: inputContainer.centerYAnchor),
            ])

            rootStack.addArrangedSubview(inputContainer)
            inputContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
            self.pinInputContainer = inputContainer
        }

        // 4. Footer status / action buttons
        let footerRow = NSStackView()
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 10

        let hintLbl = makeLabel(
            viewModel.hintText,
            font: style.monoFont(size: 10, weight: .regular),
            color: style.secondaryText.withAlphaComponent(0.85)
        )
        hintLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.hintLabel = hintLbl

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        footerRow.addArrangedSubview(hintLbl)
        footerRow.addArrangedSubview(spacer)

        let cancelBtn = StyledActionButton(
            title: viewModel.cancelTitle,
            font: style.uiFont(size: 12.5, weight: .medium),
            backgroundColor: style.surfaceBackground,
            borderColor: style.border,
            textColor: style.primaryText,
            target: target,
            action: cancelAction
        )
        footerRow.addArrangedSubview(cancelBtn)

        if let primaryTitle = viewModel.primaryButtonTitle {
            let action: Selector
            let btnColor: NSColor
            switch mode {
            case .confirm:
                action = confirmAction
                btnColor = style.accent
            case .pin:
                action = submitAction
                btnColor = viewModel.isDanger ? style.danger : style.accent
            case .touch, .watchSkHelper:
                action = cancelAction
                btnColor = style.accent
            }
            let primaryBtn = StyledActionButton(
                title: primaryTitle,
                font: style.uiFont(size: 12.5, weight: .semibold),
                backgroundColor: btnColor,
                borderColor: btnColor,
                textColor: style.accentText,
                target: target,
                action: action
            )
            footerRow.addArrangedSubview(primaryBtn)
        }

        rootStack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func addPulseRing(to container: NSView, color: NSColor) {
        let ring = CALayer()
        ring.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        ring.cornerRadius = 22
        ring.borderWidth = 2
        ring.borderColor = color.withAlphaComponent(0.75).cgColor
        container.layer?.addSublayer(ring)

        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 0.95
        anim.toValue = 0.20
        anim.duration = 0.9
        anim.autoreverses = true
        anim.repeatCount = .infinity
        ring.add(anim, forKey: "pulse")
        self.pulseLayer = ring
    }

    private func makeLabel(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = font
        label.textColor = color
        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.drawsBackground = false
        return label
    }
}

// MARK: - Unified Full-Screen Overlay Window (Zero Z-Order Inversion)

@MainActor
final class OverlayBackdropView: NSView {
    var onBackgroundClick: (() -> Void)?

    init(frame: NSRect, backdropColor: NSColor) {
        super.init(frame: frame)
        self.autoresizingMask = [.width, .height]
        self.wantsLayer = true
        self.layer?.backgroundColor = backdropColor.cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func mouseDown(with event: NSEvent) {
        onBackgroundClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onBackgroundClick?()
    }

    override func otherMouseDown(with event: NSEvent) {
        onBackgroundClick?()
    }
}

@MainActor
final class OverlayWindow: NSWindow {
    let isPrimary: Bool
    private let mode: AskpassMode
    let backdropView: OverlayBackdropView
    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?

    convenience init(screen: NSScreen, isPrimary: Bool, mode: AskpassMode, backdropColor: NSColor) {
        self.init(frame: screen.frame, isPrimary: isPrimary, mode: mode, backdropColor: backdropColor)
    }

    init(frame: NSRect, isPrimary: Bool, mode: AskpassMode, backdropColor: NSColor) {
        self.isPrimary = isPrimary
        self.mode = mode
        self.backdropView = OverlayBackdropView(
            frame: NSRect(origin: .zero, size: frame.size),
            backdropColor: backdropColor
        )
        super.init(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.setFrame(frame, display: false)
        // Strictly above normal windows (0), floating panels (3), Dock (20), Menu Bar (24), PopUp menus (101).
        self.level = .screenSaver
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = false
        self.sharingType = .none
        self.animationBehavior = .none
        self.hidesOnDeactivate = false
        self.canHide = false
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
            .fullScreenDisallowsTiling,
            .canJoinAllApplications,
        ]
        self.contentView = self.backdropView
    }

    override var canBecomeKey: Bool { isPrimary }
    override var canBecomeMain: Bool { isPrimary }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    private func consumeModalShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Esc, Cmd+., Ctrl+C always cancel explicitly
        if event.keyCode == UInt16(kVK_Escape)
            || (flags == .command && chars == ".")
            || (flags == .control && chars == "c")
        {
            onCancel?()
            return true
        }

        // In touch / watch modes swallow all remaining keys so Return/Space cannot dismiss or leak
        switch mode {
        case .touch, .watchSkHelper:
            return true
        case .confirm:
            if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) {
                onConfirm?()
                return true
            }
            return true
        case .pin:
            return false
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if consumeModalShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if consumeModalShortcut(event) { return }
        super.keyDown(with: event)
    }
}
