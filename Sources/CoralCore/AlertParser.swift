/// One element of an alert window, as the driver read it. Elements are listed in the window's order, a
/// parent before its children.
public struct AlertElement: Hashable, Sendable {
    /// The accessibility role, such as `AXStaticText`.
    public var role: String
    /// The title, or the description if there is no title.
    public var title: String?
    /// Numbers as text: a selected radio button is `1`.
    public var value: String?
    public var placeholder: String?
    public var enabled, selected, focused: Bool

    public init(
        role: String, title: String? = nil, value: String? = nil, placeholder: String? = nil,
        enabled: Bool = true, selected: Bool = false, focused: Bool = false
    ) {
        self.role = role
        self.title = title
        self.value = value
        self.placeholder = placeholder
        self.enabled = enabled
        self.selected = selected
        self.focused = focused
    }

    /// What a text shows: its value, else its title.
    fileprivate var text: String {
        if let value, !value.isEmpty { return value }
        return title ?? ""
    }
}

/// From the elements of one window to what the alert says. Anything unexpected is refused, not guessed.
public enum AlertParser {
    public static func read(_ window: WindowToken, title: String, elements: [AlertElement]) -> WindowReading {
        do {
            return try parse(window, title: title, elements: elements)
        } catch {
            return .unreadable(window, error.reason)
        }
    }

    private struct Refusal: Error {
        var reason: String
    }

    private static let labels = [
        "pid:", "args:", "path:", "port/protocol:", "ip address:", "(reverse) dns:",
    ]
    private static let scopes: [String: RuleScope] = [
        "Process": .process, "Process + Kids": .processAndChildren, "Remote Endpoint": .remoteEndpoint,
    ]
    private static let durations = ["Always", "Process lifetime", "Once", "Expires in:"]
    private static let messagePrefix = "is connecting to "
    private static let timePrefix = "Time stamp: "

    private static func parse(
        _ window: WindowToken, title: String, elements: [AlertElement]
    ) throws(Refusal) -> WindowReading {
        guard title.isEmpty || title == "LuLu Alert" else { throw Refusal(reason: "not a LuLu alert") }
        var texts: [String: [Int]] = [:]
        for (index, element) in elements.enumerated() where element.role == "AXStaticText" {
            texts[element.text, default: []].append(index)
        }

        let message = try only(
            elements.indices.filter {
                elements[$0].role == "AXTextArea" && elements[$0].text.hasPrefix(messagePrefix)
            }, "message")
        let shown = try clean(String(elements[message].text.dropFirst(messagePrefix.count)), "endpoint")
        guard IPAddress(shown) != nil || isHostName(shown) else { throw Refusal(reason: "bad endpoint") }

        let block = try only(buttons("Block", in: elements), "Block button")
        _ = try only(buttons("Allow", in: elements), "Allow button")
        guard block > 0, elements[block - 1].role == "AXStaticText" else {
            throw Refusal(reason: "no process name")
        }
        let name = try clean(elements[block - 1].text, "process name")

        if labels.allSatisfy({ texts[$0] == nil }) {
            _ = try only(
                elements.indices.filter { elements[$0].role == "AXDisclosureTriangle" }, "details triangle")
            _ = try only(texts["Details & Options"] ?? [], "details title")
            return .collapsed(window, name: name, endpoint: shown)
        }

        var label: [String: Int] = [:]
        for name in labels { label[name] = try only(texts[name] ?? [], "label \(name)") }

        /// The static text `offset` places after `index`.
        func text(_ offset: Int, after index: Int, _ what: String) throws(Refusal) -> String {
            let position = index + offset
            guard position < elements.count, elements[position].role == "AXStaticText" else {
                throw Refusal(reason: "no \(what)")
            }
            return try clean(elements[position].text, what)
        }

        let pidText = try text(1, after: label["path:"]!, "pid")
        guard isDigits(pidText), let pid = Int32(pidText), pid > 0 else { throw Refusal(reason: "bad pid") }

        let process = try only(texts["Process:"] ?? [], "label Process:")
        let args = try text(1, after: process, "arguments")
        let addressText = try text(2, after: process, "address")
        let address = IPAddress(addressText)
        guard address != nil || isHostName(addressText) else { throw Refusal(reason: "bad address") }
        let (port, transport) = try port(try text(3, after: process, "port"))

        let hours = try only(fields("HH", in: elements), "hours field")
        let areas = elements[(hours + 1)...].filter { $0.role == "AXTextArea" }
        guard areas.count == 3 else { throw Refusal(reason: "not three text areas after the hours field") }
        let path = try clean(areas[0].text, "path")
        guard !path.isEmpty else { throw Refusal(reason: "empty path") }
        _ = try clean(areas[1].text, "reverse DNS")

        let timeStamp = try timeStamp(elements)
        let endpoint = Endpoint(
            shown: shown, address: address?.description, port: port, transport: transport)
        let id = AlertID(
            window: window,
            fingerprint: AlertID.fingerprint(pid: pid, path: path, endpoint: endpoint, timeStamp: timeStamp))
        return .full(
            AlertSnapshot(
                id: id, pid: pid, name: name, path: path, args: args, timeStamp: timeStamp,
                endpoint: endpoint, scope: try scope(elements),
                duration: try duration(elements, hoursField: hours), disabled: disabled(elements)))
    }

    private static func disabled(_ elements: [AlertElement]) -> Set<AlertControl> {
        var found: Set<AlertControl> = []
        for element in elements where !element.enabled {
            switch (element.role, element.title) {
            case ("AXButton", "Allow"): found.insert(.allow)
            case ("AXButton", "Block"): found.insert(.block)
            case ("AXPopUpButton", _): found.insert(.scope)
            case ("AXRadioButton", "Always"): found.insert(.always)
            case ("AXRadioButton", "Once"): found.insert(.once)
            case ("AXRadioButton", "Expires in:"): found.insert(.expires)
            default: break
            }
        }
        return found
    }

    private static func scope(_ elements: [AlertElement]) throws(Refusal) -> RuleScope {
        let popUp = try only(
            elements.indices.filter { elements[$0].role == "AXPopUpButton" }, "scope button")
        let value = elements[popUp].value ?? ""
        let items = elements.filter { $0.role == "AXMenuItem" }.map { $0.title ?? "" }
        guard items.isEmpty || items.sorted() == scopes.keys.sorted(), let scope = scopes[value] else {
            throw Refusal(reason: "unknown rule scope")
        }
        return scope
    }

    private static func duration(
        _ elements: [AlertElement], hoursField: Int
    ) throws(Refusal) -> ShownDuration {
        let radios = elements.filter { $0.role == "AXRadioButton" }
        let on = radios.filter { $0.value == "1" }
        guard radios.allSatisfy({ $0.value == "0" || $0.value == "1" }),
            radios.map({ $0.title ?? "" }).sorted() == durations.sorted(), on.count == 1
        else {
            throw Refusal(reason: "unknown rule duration")
        }
        switch on[0].title {
        case "Always": return .always
        case "Process lifetime": return .processLifetime
        case "Once": return .once
        default:
            let minutesField = try only(fields("mm", in: elements), "minutes field")
            return .expires(
                hours: try number(elements[hoursField]), minutes: try number(elements[minutesField]))
        }
    }

    /// nil for an empty field.
    private static func number(_ field: AlertElement) throws(Refusal) -> Int? {
        let text = field.value ?? ""
        if text.isEmpty { return nil }
        guard isDigits(text), let number = Int(text) else { throw Refusal(reason: "bad expiry time") }
        return number
    }

    /// `HH:mm:ss` of the one `Time stamp:` text.
    private static func timeStamp(_ elements: [AlertElement]) throws(Refusal) -> String {
        let stamps = elements.filter { $0.role == "AXStaticText" && $0.text.hasPrefix(timePrefix) }
        guard stamps.count == 1 else { throw Refusal(reason: "no single time stamp") }
        let stamp = try clean(String(stamps[0].text.dropFirst(timePrefix.count)), "time stamp")
        let parts = stamp.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
            zip(parts, [23, 59, 59]).allSatisfy({ part, highest in
                part.utf8.count == 2 && isDigits(part) && Int(part)! <= highest
            })
        else { throw Refusal(reason: "bad time stamp") }
        return stamp
    }

    /// `443 (TCP)`.
    private static func port(_ text: String) throws(Refusal) -> (UInt16, String) {
        let parts = text.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2, isDigits(parts[0]), let port = UInt16(parts[0]), port > 0,
            parts[1].hasPrefix("("), parts[1].hasSuffix(")")
        else { throw Refusal(reason: "bad port") }
        let transport = parts[1].dropFirst().dropLast()
        guard !transport.isEmpty, transport.utf8.allSatisfy(isLetter) else {
            throw Refusal(reason: "bad port")
        }
        return (port, String(transport))
    }

    private static func only(_ found: [Int], _ what: String) throws(Refusal) -> Int {
        guard found.count == 1 else {
            throw Refusal(reason: found.isEmpty ? "no \(what)" : "more than one \(what)")
        }
        return found[0]
    }

    private static func buttons(_ title: String, in elements: [AlertElement]) -> [Int] {
        elements.indices.filter { elements[$0].role == "AXButton" && elements[$0].title == title }
    }

    private static func fields(_ placeholder: String, in elements: [AlertElement]) -> [Int] {
        elements.indices.filter {
            elements[$0].role == "AXTextField" && elements[$0].placeholder == placeholder
        }
    }

    private static func clean(_ text: String, _ what: String) throws(Refusal) -> String {
        let hidden = text.unicodeScalars.contains { scalar in
            let category = scalar.properties.generalCategory
            return category == .control || category == .format || category == .lineSeparator
                || category == .paragraphSeparator
        }
        if hidden { throw Refusal(reason: "control characters in the \(what)") }
        return text
    }

    /// At most 253 characters of `A-Z a-z 0-9 . _ -` without empty labels.
    private static func isHostName(_ text: String) -> Bool {
        text.utf8.count <= 253
            && text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                !label.isEmpty
                    && label.utf8.allSatisfy {
                        isLetter($0) || (48...57).contains($0) || $0 == UInt8(ascii: "-")
                            || $0 == UInt8(ascii: "_")
                    }
            }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func isDigits(_ text: some StringProtocol) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) }
    }
}
