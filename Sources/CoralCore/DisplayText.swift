import Foundation

/// Text from strangers made safe to show.
public enum DisplayText {
    /// Removes ANSI escape sequences and invisible characters, turns controls and line separators into
    /// spaces and collapses whitespace. With a `limit`, a longer text ends in `…` and has exactly that
    /// many Unicode scalars.
    public static func clean(_ text: some StringProtocol, limit: Int? = nil) -> String {
        var kept = String.UnicodeScalarView()
        var space = false
        var rest = Substring(text).unicodeScalars
        while let scalar = rest.popFirst() {
            if scalar == "\u{1B}" {
                skipEscape(&rest, introducer: rest.popFirst())
                continue
            }
            if scalar == "\u{9B}" {
                skipEscape(&rest, introducer: "[")
                continue
            }
            let properties = scalar.properties
            if properties.generalCategory == .control || properties.isWhitespace {
                space = !kept.isEmpty
            } else if properties.generalCategory != .format && !properties.isDefaultIgnorableCodePoint {
                if space {
                    kept.append(" ")
                    space = false
                }
                kept.append(scalar)
            }
        }
        guard let limit else { return String(kept) }
        if limit <= 0 { return "" }
        guard kept.count > limit else { return String(kept) }
        return String(String.UnicodeScalarView(kept.prefix(limit - 1))) + "…"
    }

    /// `clean` for text that is shown inside double quotes: `"` becomes `'`.
    public static func quotable(_ text: some StringProtocol, limit: Int? = nil) -> String {
        clean(text, limit: limit).replacing("\"", with: "'")
    }

    public static func signer(_ signer: Signer) -> String {
        switch signer {
        case .apple: return "Apple"
        case .adHoc: return "ad-hoc"
        case .unsigned: return "unsigned"
        case .developer(let authority):
            let name = quotable(authority)
            return name.isEmpty ? "Developer" : name
        }
    }

    /// `host:port (signer) "name" "path"`. The host comes first, because the program chooses its name.
    public static func connection(
        host: String, port: String, signer: Signer, name: String, path: String
    ) -> String {
        var shownPath = quotable(path)
        if shownPath.unicodeScalars.count > 59 {
            shownPath = "…" + String(String.UnicodeScalarView(shownPath.unicodeScalars.suffix(59)))
        }
        return "\(clean(host)):\(clean(port)) (\(Self.signer(signer))) "
            + "\"\(quotable(name, limit: 40))\" \"\(shownPath)\""
    }

    /// `YYYY-MM-DD HH:MM:SS` in local time.
    public static func time(_ date: Date, in zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d", parts.year!, parts.month!, parts.day!, parts.hour!,
            parts.minute!, parts.second!)
    }

    /// CSI ends at a byte from `@` to `~`, OSC at BEL or `ESC \`; any other sequence is two characters.
    private static func skipEscape(_ rest: inout Substring.UnicodeScalarView, introducer: Unicode.Scalar?) {
        switch introducer {
        case "[":
            while let next = rest.popFirst() {
                if ("\u{40}"..."\u{7E}").contains(next) { return }
            }
        case "]":
            while let next = rest.popFirst() {
                if next == "\u{07}" { return }
                if next == "\u{1B}" {
                    _ = rest.popFirst()
                    return
                }
            }
        default: return
        }
    }
}
