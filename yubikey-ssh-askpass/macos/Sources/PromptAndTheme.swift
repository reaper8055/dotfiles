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
    let bounded = String(decoding: raw.utf8.prefix(maxUTF8Bytes), as: UTF8.self)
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

// MARK: - Safe POSIX File Reader & Pure Ghostty Config Parser

func isValidThemeName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 128 else { return false }
    if name.hasPrefix(".") { return false }
    if name.contains("/") || name.contains("\\") || name.contains("..") || name.contains("\0") {
        return false
    }
    return true
}

/// Non-blocking, symlink-safe, size-bounded regular-file reader (prevents FIFO hang, binary NUL, & OOM DoS).
func readSmallRegularFile(
    at path: String,
    maxBytes: Int = AskpassConstants.maxConfigBytes
) -> String? {
    let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    defer { _ = Darwin.close(fd) }

    var st = stat()
    guard Darwin.fstat(fd, &st) == 0 else { return nil }
    guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    let uid = getuid()
    guard st.st_uid == uid || st.st_uid == 0 else { return nil }
    guard st.st_size >= 0 && Int(st.st_size) <= maxBytes else { return nil }

    let cap = max(Int(st.st_size), 1)
    var data = Data()
    data.reserveCapacity(cap)
    var chunk = [UInt8](repeating: 0, count: 4096)

    while data.count <= maxBytes {
        let n = chunk.withUnsafeMutableBytes { rawBuf in
            Darwin.read(fd, rawBuf.baseAddress, rawBuf.count)
        }
        if n > 0 {
            if data.count + n > maxBytes { return nil }
            data.append(contentsOf: chunk[..<n])
        } else if n == 0 {
            break
        } else if errno == EINTR {
            continue
        } else {
            return nil
        }
    }
    // Reject binary files containing NUL bytes while allowing non-ASCII text comments
    if data.contains(0) { return nil }
    return String(decoding: data, as: UTF8.self)
}

struct GhosttyConfigData: Equatable, Sendable {
    var values: [String: String] = [:]
    var palette: [Int: String] = [:]
    var firstFontFamily: String?
}

enum GhosttyConfigParser {
    static func parse(content: String) -> GhosttyConfigData {
        var result = GhosttyConfigData()
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            var val = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if val.count >= 2 && ((val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'"))) {
                val = String(val.dropFirst().dropLast())
            }
            if key == "palette" {
                if let pEq = val.firstIndex(of: "=") {
                    let idxStr = val[..<pEq].trimmingCharacters(in: .whitespaces)
                    let hexStr = val[val.index(after: pEq)...].trimmingCharacters(in: .whitespaces)
                    if let idx = Int(idxStr) {
                        result.palette[idx] = hexStr
                    }
                }
            } else if key == "font-family" {
                if result.firstFontFamily == nil && !val.isEmpty {
                    result.firstFontFamily = val
                }
            } else if !key.isEmpty && !val.isEmpty {
                result.values[key] = val
            }
        }
        return result
    }

    static func parseFile(at path: String) -> GhosttyConfigData? {
        guard let content = readSmallRegularFile(at: path) else { return nil }
        return parse(content: content)
    }

    static func resolveConditionalTheme(_ raw: String, isDark: Bool) -> String {
        guard raw.contains("dark:") || raw.contains("light:") else { return raw }
        let wantedPrefix = isDark ? "dark:" : "light:"
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        for part in parts where part.hasPrefix(wantedPrefix) {
            return String(part.dropFirst(wantedPrefix.count)).trimmingCharacters(in: .whitespaces)
        }
        if let first = parts.first {
            if let colon = first.firstIndex(of: ":") {
                return String(first[first.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            }
            return first
        }
        return raw
    }

    static func deduplicatedPaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(paths.count)
        for p in paths where seen.insert(p).inserted {
            out.append(p)
        }
        return out
    }
}

// MARK: - Dynamic Theme Style (Zero Hardcoded Palettes)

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
    let fontFamily: String?
    let sourceLabel: String

    static func resolve(cliMode: Bool = false) -> ThemeStyle {
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let xdgConfig = env["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.config"
        let systemDark = (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")

        var rawCandidates: [String] = []
        if cliMode, let overridePath = env["GHOSTTY_CONFIG_PATH"], !overridePath.isEmpty {
            rawCandidates.append(overridePath)
        }
        rawCandidates.append(contentsOf: [
            "\(xdgConfig)/ghostty/config",
            "\(home)/.config/ghostty/config",
            "\(home)/Library/Application Support/com.mitchellh.ghostty/config",
        ])
        let configCandidates = GhosttyConfigParser.deduplicatedPaths(rawCandidates)

        var themeName: String?
        var fontFamily: String?
        var directValues: [String: String] = [:]
        var directPalette: [Int: String] = [:]

        for path in configCandidates {
            if let parsed = GhosttyConfigParser.parseFile(at: path) {
                themeName = parsed.values["theme"]
                fontFamily = parsed.firstFontFamily
                directValues = parsed.values
                directPalette = parsed.palette
                break
            }
        }

        if let rawTheme = themeName {
            themeName = GhosttyConfigParser.resolveConditionalTheme(rawTheme, isDark: systemDark)
        }

        var themeValues: [String: String] = [:]
        var themePalette: [Int: String] = [:]
        var resolvedThemeName: String?

        if let name = themeName, isValidThemeName(name) {
            let themeDirs = GhosttyConfigParser.deduplicatedPaths([
                "\(xdgConfig)/ghostty/themes",
                "\(home)/.config/ghostty/themes",
                "\(home)/Library/Application Support/com.mitchellh.ghostty/themes",
                "/Applications/Ghostty.app/Contents/Resources/ghostty/themes",
                "\(home)/Applications/Ghostty.app/Contents/Resources/ghostty/themes",
                "/opt/homebrew/share/ghostty/themes",
            ])
            for dir in themeDirs {
                let candidate = "\(dir)/\(name)"
                if let parsed = GhosttyConfigParser.parseFile(at: candidate) {
                    themeValues = parsed.values
                    themePalette = parsed.palette
                    resolvedThemeName = name
                    break
                }
            }
        }

        // Direct config overrides take precedence over theme file
        for (k, v) in directValues { themeValues[k] = v }
        for (k, v) in directPalette { themePalette[k] = v }

        let bgHex = themeValues["background"]
        let fgHex = themeValues["foreground"]

        if let bg = bgHex.flatMap(colorFromHex), let fg = fgHex.flatMap(colorFromHex) {
            let isDark = relativeLuminance(bg) < 0.5
            let surface = blend(bg, toward: fg, fraction: isDark ? 0.08 : 0.06)
            let border = themePalette[8].flatMap(colorFromHex) ?? blend(bg, toward: fg, fraction: 0.22)
            let cursorColor = themeValues["cursor-color"].flatMap(colorFromHex)
            let accent = themePalette[4].flatMap(colorFromHex) ?? cursorColor ?? NSColor.controlAccentColor
            let hardwareAccent = themePalette[6].flatMap(colorFromHex)
                ?? themePalette[2].flatMap(colorFromHex)
                ?? accent
            let danger = themePalette[1].flatMap(colorFromHex) ?? NSColor.systemRed
            let accentLum = relativeLuminance(accent)
            let accentText = accentLum > 0.45 ? blend(bg, toward: .black, fraction: 0.25) : NSColor.white
            let previewBackdrop = isDark
                ? blend(bg, toward: .black, fraction: 0.60)
                : blend(bg, toward: .black, fraction: 0.35)
            let backdrop = isDark
                ? previewBackdrop.withAlphaComponent(0.50)
                : NSColor.black.withAlphaComponent(0.42)

            return ThemeStyle(
                cardBackground: bg,
                surfaceBackground: surface,
                backdropColor: backdrop,
                previewBackdropColor: previewBackdrop,
                primaryText: fg,
                secondaryText: fg.withAlphaComponent(0.72),
                border: border,
                accent: accent,
                accentText: accentText,
                hardwareAccent: hardwareAccent,
                danger: danger,
                isDark: isDark,
                fontFamily: fontFamily,
                sourceLabel: resolvedThemeName ?? "Ghostty"
            )
        }

        // Pure native macOS semantic fallback (zero hardcoded colors)
        return ThemeStyle(
            cardBackground: .windowBackgroundColor,
            surfaceBackground: .controlBackgroundColor,
            backdropColor: NSColor.black.withAlphaComponent(0.48),
            previewBackdropColor: .underPageBackgroundColor,
            primaryText: .labelColor,
            secondaryText: .secondaryLabelColor,
            border: .separatorColor,
            accent: .controlAccentColor,
            accentText: .white,
            hardwareAccent: .controlAccentColor,
            danger: .systemRed,
            isDark: systemDark,
            fontFamily: fontFamily,
            sourceLabel: "System"
        )
    }

    func monoFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        if let family = fontFamily, !family.isEmpty {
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
        if let family = fontFamily, !family.isEmpty {
            return monoFont(size: size, weight: weight)
        }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    static func colorFromHex(_ raw: String) -> NSColor? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    static func relativeLuminance(_ color: NSColor) -> CGFloat {
        guard let c = color.usingColorSpace(.sRGB) else { return 0.2 }
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
    }

    static func blend(_ a: NSColor, toward b: NSColor, fraction: CGFloat) -> NSColor {
        guard let ca = a.usingColorSpace(.sRGB), let cb = b.usingColorSpace(.sRGB) else {
            return a
        }
        return ca.blended(withFraction: fraction, of: cb) ?? ca
    }
}
