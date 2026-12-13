import AppKit
import Darwin
import Foundation

// MARK: - Prompt Clamping, Control/Bidi Sanitization & OpenSSH 10.x Attestation

/// Truncates prompts to `maxUTF8Bytes`, normalizes CRLF/CR -> LF, and strips Unicode Bidi
/// overrides and C0/C1 control characters (preserving `\n`) to block UI spoofing and layout DoS.
func sanitizePromptText(
    _ raw: String,
    maxUTF8Bytes: Int = AskpassConstants.maxPromptBytes
) -> String {
    let bounded: String
    if maxUTF8Bytes <= 0 {
        bounded = ""
    } else if raw.utf8.count <= maxUTF8Bytes {
        bounded = raw
    } else {
        var bytes = Array(raw.utf8.prefix(maxUTF8Bytes))
        var contCount = 0
        while contCount < bytes.count && (bytes[bytes.count - 1 - contCount] & 0xC0) == 0x80 {
            contCount += 1
        }
        if contCount == bytes.count {
            bytes.removeAll()
        } else {
            let leadIdx = bytes.count - 1 - contCount
            let lead = bytes[leadIdx]
            let expectedLen: Int
            if lead < 0x80 {
                expectedLen = 1
            } else if (lead & 0xE0) == 0xC0 {
                expectedLen = 2
            } else if (lead & 0xF0) == 0xE0 {
                expectedLen = 3
            } else if (lead & 0xF8) == 0xF0 {
                expectedLen = 4
            } else {
                expectedLen = Int.max
            }
            if contCount + 1 < expectedLen {
                bytes.removeSubrange(leadIdx..<bytes.count)
            }
        }
        bounded = String(decoding: bytes, as: UTF8.self)
    }
    var scalars = String.UnicodeScalarView()
    scalars.reserveCapacity(bounded.unicodeScalars.count)

    var prevWasCR = false
    for s in bounded.unicodeScalars {
        let v = s.value
        if v == 0x0D { // '\r'
            scalars.append("\n")
            prevWasCR = true
            continue
        }
        if v == 0x0A { // '\n'
            if !prevWasCR {
                scalars.append("\n")
            }
            prevWasCR = false
            continue
        }
        prevWasCR = false

        // Strip C0/DEL/C1 controls
        if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
            continue
        }
        // Strip Unicode Bidi override / isolate / mark characters & Unicode line separators
        if (v >= 0x202A && v <= 0x202E)
            || (v >= 0x2066 && v <= 0x2069)
            || v == 0x200E || v == 0x200F || v == 0x061C
            || v == 0x2028 || v == 0x2029
        {
            continue
        }
        scalars.append(s)
    }
    return String(scalars)
}

struct ParsedPrompt: Sendable, Equatable {
    private static let touchRegex = try! NSRegularExpression(
        pattern: #"^Confirm user presence for key ((?:ED25519-SK|ECDSA-SK)(?:-CERT)?)(?: (SHA256:[A-Za-z0-9+/=]{1,128}))?\s*$"#,
        options: [.caseInsensitive]
    )
    private static let fidoPinRegex = try! NSRegularExpression(
        pattern: #"^Enter PIN (and confirm user presence )?for ((?:ED25519-SK|ECDSA-SK)(?:-CERT)?) key(?: (SHA256:[A-Za-z0-9+/=]{1,128}))?:\s*$"#,
        options: [.caseInsensitive]
    )
    private static let authPinRegex = try! NSRegularExpression(
        pattern: #"^Enter PIN for authenticator:\s*$"#,
        options: []
    )
    private static let confirmLine1Regex = try! NSRegularExpression(
        pattern: #"^Allow use of key (.*)\?$"#,
        options: []
    )
    private static let confirmLine2Regex = try! NSRegularExpression(
        pattern: #"^Key fingerprint (SHA256:[A-Za-z0-9+/=]{1,128})\.$"#,
        options: []
    )
    private static let softPassRegex = try! NSRegularExpression(
        pattern: #"^(?:Enter passphrase(?:\s+for\b.*|:)|Bad passphrase, try again for .+:)\s*$"#,
        options: []
    )
    private static let localPinRegex = try! NSRegularExpression(
        pattern: #"^Enter PIN for (?:CA key|'[^'\n]+'):\s*$"#,
        options: []
    )

    let raw: String
    let keyType: String?
    let keyComment: String?
    let fingerprint: String?
    let contextLine: String?
    let requiresTouchAfterPIN: Bool
    let isPINPrompt: Bool
    let isAuthenticatorPIN: Bool
    let isConfirmPrompt: Bool
    let isTrustedLocalPrompt: Bool
    let isHardwareFidoKey: Bool
    let isUntrustedPrompt: Bool

    init(
        raw: String,
        trustedCaller: Bool,
        isSynthesizedFallback: Bool = false
    ) {
        let sanitized = sanitizePromptText(raw)
        self.raw = sanitized

        // Split strictly on '\n' WITHOUT dropping leading blank lines so '^' anchors to byte 0
        let rawLines = sanitized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let firstLine = rawLines.first ?? ""

        var matchedLocal = false
        var matchedHardware = false
        var confirmPrompt = false
        var foundKeyType: String?
        var foundKeyComment: String?
        var foundFP: String?
        var touchAfterPIN = false
        var pinPrompt = false
        var authPIN = false
        var extraSourceLines: [String] = []

        // Strictly anchored OpenSSH 10.x local prompt templates (anti-phishing)
        if trustedCaller {
            if let m = Self.matchGroups(Self.touchRegex, in: firstLine) {
                matchedLocal = true
                matchedHardware = true
                foundKeyType = m.count > 1 ? m[1].uppercased() : nil
                let fp = m.count > 2 ? m[2] : ""
                foundFP = fp.isEmpty ? nil : fp
                extraSourceLines = Array(rawLines.dropFirst())
            } else if let m = Self.matchGroups(Self.fidoPinRegex, in: firstLine) {
                matchedLocal = true
                matchedHardware = true
                pinPrompt = true
                touchAfterPIN = (m.count > 1 && !m[1].isEmpty)
                foundKeyType = m.count > 2 ? m[2].uppercased() : nil
                let fp = m.count > 3 ? m[3] : ""
                foundFP = fp.isEmpty ? nil : fp
                extraSourceLines = Array(rawLines.dropFirst())
            } else if Self.matchGroups(Self.authPinRegex, in: firstLine) != nil {
                matchedLocal = true
                matchedHardware = true
                pinPrompt = true
                authPIN = true
            } else if rawLines.count >= 2,
                      let m1 = Self.matchGroups(Self.confirmLine1Regex, in: firstLine),
                      let m2 = Self.matchGroups(Self.confirmLine2Regex, in: rawLines[1])
            {
                // OpenSSH ssh-agent.c:confirm_key passes id->comment on line 1 (NEVER key algorithm!)
                // and verified fingerprint strictly on line 2.
                matchedLocal = true
                confirmPrompt = true
                let rawComment = (m1.count > 1 ? m1[1] : "").trimmingCharacters(in: .whitespaces)
                foundKeyComment = rawComment.isEmpty ? "(no comment)" : rawComment
                foundFP = m2.count > 1 ? m2[1] : nil
                extraSourceLines = Array(rawLines.dropFirst(2))
            } else if Self.matchGroups(Self.softPassRegex, in: firstLine) != nil {
                matchedLocal = true
            } else if Self.matchGroups(Self.localPinRegex, in: firstLine) != nil {
                matchedLocal = true
                pinPrompt = true
            } else if isSynthesizedFallback {
                matchedLocal = true
                let lower = firstLine.lowercased()
                matchedHardware = lower.contains("-sk")
                if lower.contains("pin") && !lower.contains("passphrase") {
                    pinPrompt = true
                }
            }
        }

        self.isTrustedLocalPrompt = matchedLocal
        self.isHardwareFidoKey = matchedHardware
        self.isUntrustedPrompt = !matchedLocal
        self.keyType = matchedLocal ? foundKeyType : nil
        self.keyComment = matchedLocal ? foundKeyComment : nil
        self.fingerprint = matchedLocal ? foundFP : nil
        self.requiresTouchAfterPIN = matchedHardware && touchAfterPIN
        self.isPINPrompt = matchedLocal && pinPrompt
        self.isAuthenticatorPIN = matchedHardware && authPIN
        self.isConfirmPrompt = matchedLocal && confirmPrompt

        if !extraSourceLines.isEmpty {
            let trimmedExtra = extraSourceLines
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            self.contextLine = trimmedExtra.isEmpty ? nil : trimmedExtra.joined(separator: " • ")
        } else {
            self.contextLine = nil
        }
    }

    private static func matchGroups(_ regex: NSRegularExpression, in text: String) -> [String]? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        var groups: [String] = []
        groups.reserveCapacity(match.numberOfRanges)
        for idx in 0..<match.numberOfRanges {
            let r = match.range(at: idx)
            if r.location != NSNotFound {
                groups.append(ns.substring(with: r))
            } else {
                groups.append("")
            }
        }
        return groups
    }
}

// MARK: - Built-In Gruvbox Dark Theme (Zero Runtime Config I/O)

struct ThemeStyle {
    let cardBackground: NSColor
    let surfaceBackground: NSColor
    let backdropColor: NSColor
    let previewBackdropColor: NSColor
    let primaryText: NSColor
    let secondaryText: NSColor
    let border: NSColor
    let accent: NSColor
    let accentText: NSColor
    let hardwareAccent: NSColor
    let danger: NSColor
    let isDark: Bool
    let fontFamilies: [String]
    let sourceLabel: String

    /// Canonical Gruvbox Dark palette matching the Linux GTK modal 1:1 with zero filesystem I/O.
    static var gruvboxDark: ThemeStyle {
        ThemeStyle(
            cardBackground: srgb(0x282828),        // bg0
            surfaceBackground: srgb(0x3C3836),     // bg1
            backdropColor: srgb(0x141617, alpha: 0.55),
            previewBackdropColor: srgb(0x141617),
            primaryText: srgb(0xEBDBB2),           // fg1
            secondaryText: srgb(0xBDAE93),         // fg3
            border: srgb(0x665C54),                // bg3
            accent: srgb(0x83A598),                // bright_blue
            accentText: srgb(0x1D2021),            // bg0_h
            hardwareAccent: srgb(0x8EC07C),        // bright_aqua
            danger: srgb(0xFB4934),                // bright_red
            isDark: true,
            fontFamilies: [
                "JetBrainsMono Nerd Font",
                "JetBrainsMono NF",
                "JetBrains Mono",
            ],
            sourceLabel: "Gruvbox Dark"
        )
    }

    func monoFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let weightValue: Int
        let traits: NSFontTraitMask
        switch weight {
        case .bold, .heavy, .black:
            weightValue = 9
            traits = .boldFontMask
        case .semibold, .medium:
            weightValue = 7
            traits = .boldFontMask
        default:
            weightValue = 5
            traits = []
        }

        for family in fontFamilies where !family.isEmpty {
            if let matched = NSFontManager.shared.font(
                withFamily: family,
                traits: traits,
                weight: weightValue,
                size: size
            ) {
                return matched
            }
            if let named = NSFont(name: family, size: size) {
                return named
            }
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }

    func uiFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        if !fontFamilies.isEmpty {
            return monoFont(size: size, weight: weight)
        }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    static func srgb(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
}
