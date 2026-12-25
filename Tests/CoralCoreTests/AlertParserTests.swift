import CoralCore
import Testing

@Suite struct AlertParserTests {
    private static let window = WindowToken(
        lulu: ProcessIdentity(pid: 500, startSeconds: 1, startMicroseconds: 2), number: 3)

    private static func text(_ value: String) -> AlertElement {
        AlertElement(role: "AXStaticText", value: value)
    }

    private static func area(_ value: String) -> AlertElement {
        AlertElement(role: "AXTextArea", value: value)
    }

    private static func button(_ title: String) -> AlertElement {
        AlertElement(role: "AXButton", title: title)
    }

    private static func radio(_ title: String, _ value: String) -> AlertElement {
        AlertElement(role: "AXRadioButton", title: title, value: value)
    }

    private static let header: [AlertElement] = [
        AlertElement(role: "AXCheckBox"),
        AlertElement(role: "AXDisclosureTriangle", value: "0"),
        text("Details & Options"),
        AlertElement(role: "AXCheckBox"),
        AlertElement(role: "AXCheckBox"),
        text("tool"),
        button("Block"),
    ]

    private static let footer: [AlertElement] = [
        AlertElement(role: "AXImage"),
        area("is connecting to example.com"),
        button("Allow"),
    ]

    private static let details: [AlertElement] = [
        text("pid:"), text("args:"), text("path:"), text("4242"),
        text("port/protocol:"), text("ip address:"), text("Connection:"), text("(reverse) dns:"),
        AlertElement(role: "AXPopUpButton", value: "Process"),
        text("Rule Scope:"), text("Rule Duration:"),
        radio("Always", "1"), radio("Process lifetime", "0"), radio("Once", "0"), radio("Expires in:", "0"),
        text("Process:"), text("--fetch"), text("192.0.2.10"), text("443 (TCP)"),
        AlertElement(role: "AXTextField", value: "", placeholder: "HH"),
        area("/opt/tools/tool"),
        area("host.example.net"),
        text(":"),
        AlertElement(role: "AXTextField", value: "", placeholder: "mm"),
        text("Time stamp: 09:05:59"),
    ]

    private static let full = header + details + footer

    private static func replacing(_ old: String, _ new: String) -> [AlertElement] {
        full.map { element in
            var element = element
            if element.value == old { element.value = new }
            if element.title == old { element.title = new }
            return element
        }
    }

    private static func read(_ elements: [AlertElement], title: String = "LuLu Alert") -> WindowReading {
        AlertParser.read(window, title: title, elements: elements)
    }

    private static func snapshot(_ elements: [AlertElement]) -> AlertSnapshot? {
        guard case .full(let snapshot) = read(elements) else { return nil }
        return snapshot
    }

    @Test func openWindow() throws {
        let snapshot = try #require(Self.snapshot(Self.full))
        let endpoint = Endpoint(shown: "example.com", address: "192.0.2.10", port: 443, transport: "TCP")
        #expect(snapshot.pid == 4242)
        #expect(snapshot.name == "tool")
        #expect(snapshot.path == "/opt/tools/tool")
        #expect(snapshot.args == "--fetch")
        #expect(snapshot.timeStamp == "09:05:59")
        #expect(snapshot.endpoint == endpoint)
        #expect(snapshot.scope == .process)
        #expect(snapshot.duration == .always)
        #expect(snapshot.id.window == Self.window)
        #expect(
            snapshot.id.fingerprint
                == AlertID.fingerprint(
                    pid: 4242, path: "/opt/tools/tool", endpoint: endpoint, timeStamp: "09:05:59"))
    }

    @Test func closedWindow() {
        #expect(
            Self.read(Self.header + Self.footer)
                == .collapsed(Self.window, name: "tool", endpoint: "example.com"))
    }

    @Test("Opening the details completes the same alert: same window and binding")
    func collapsedThenOpen() throws {
        guard case .collapsed(let window, let name, let endpoint) = Self.read(Self.header + Self.footer)
        else {
            Issue.record("closed window was not read as collapsed")
            return
        }
        let snapshot = try #require(Self.snapshot(Self.full))
        #expect(window == Self.window)
        #expect(snapshot.id.window == window)
        #expect(name == snapshot.name)
        #expect(endpoint == snapshot.endpoint.shown)
        #expect(AlertID.collapsed(window).fingerprint == "")
        #expect(snapshot.id.fingerprint.isEmpty == false)
    }

    @Test("F26: a deleted program's window, with Always and Expires disabled, is read")
    func deletedProgram() throws {
        let elements = Self.full.map { element in
            var element = element
            if element.title == "Always" || element.title == "Expires in:" { element.enabled = false }
            return element
        }
        #expect(try #require(Self.snapshot(elements)).pid == 4242)
        #expect(Self.snapshot(elements)?.disabled == [.always, .expires])
    }

    @Test("F51: scope, duration and reverse DNS do not change the alert")
    func sameAlert() throws {
        var elements = Self.replacing("host.example.net", "other.example.net")
        elements = elements.map { element in
            var element = element
            if element.role == "AXPopUpButton" { element.value = "Remote Endpoint" }
            if element.title == "Always" { element.value = "0" }
            if element.title == "Expires in:" { element.value = "1" }
            if element.placeholder == "HH" { element.value = "2" }
            return element
        }
        let changed = try #require(Self.snapshot(elements))
        #expect(changed.scope == .remoteEndpoint)
        #expect(changed.duration == .expires(hours: 2, minutes: nil))
        #expect(changed.id == Self.snapshot(Self.full)?.id)
    }

    /// A reading equal to the last one does not end the rest of refusing controls.
    @Test("a reverse DNS name that arrives late gives an equal reading")
    func lateReverseName() throws {
        let late = try #require(Self.snapshot(Self.replacing("host.example.net", "other.example.net")))
        #expect(late == Self.snapshot(Self.full))
    }

    @Test func openScopeMenu() throws {
        var elements = Self.full
        let popUp = try #require(elements.firstIndex { $0.role == "AXPopUpButton" })
        elements.insert(
            contentsOf: ["Process", "Process + Kids", "Remote Endpoint"].map {
                AlertElement(role: "AXMenuItem", title: $0)
            }, at: popUp + 1)
        #expect(Self.snapshot(elements)?.scope == .process)
    }

    @Test(
        "F53: unknown, addresses and the stray colon are endpoints",
        arguments: ["unknown", "2001:db8::1", "2001:db8:4240:200:::", "my_host-1.example"])
    func endpoints(shown: String) {
        let elements = Self.replacing("is connecting to example.com", "is connecting to \(shown)")
        #expect(Self.snapshot(elements)?.endpoint.shown == shown)
    }

    @Test func unknownAddressIsNone() throws {
        let snapshot = try #require(Self.snapshot(Self.replacing("192.0.2.10", "unknown")))
        #expect(snapshot.endpoint.address == nil)
    }

    @Test(
        "F25: damaged values are refused",
        arguments: [
            ("4242", "0"), ("4242", "+1"), ("4242", "99999999999"), ("4242", "١"),
            ("443 (TCP)", "0 (TCP)"), ("443 (TCP)", "65536 (TCP)"), ("443 (TCP)", "443"),
            ("443 (TCP)", "443 (T1)"),
            ("is connecting to example.com", "is connecting to a b"),
            ("is connecting to example.com", "is connecting to a..example"),
            ("is connecting to example.com", "is connecting to "),
            ("is connecting to example.com", "is connecting to \(String(repeating: "a", count: 254))"),
            ("192.0.2.10", "192.0.2.10 extra"),
            ("tool", "to\u{202E}ol"), ("tool", "to\u{2028}ol"), ("--fetch", "a\nb"),
            ("/opt/tools/tool", "/opt/\u{200B}tool"),
            ("/opt/tools/tool", ""), ("host.example.net", "a\u{7}b"),
            ("Time stamp: 09:05:59", "Time stamp: 9:05:59"), ("Time stamp: 09:05:59", "Time stamp: 24:00:00"),
            ("Time stamp: 09:05:59", "Time stamp: 09:05:60"),
            ("Process", "Something else"), ("Once", "Twice"),
            ("pid:", "process id:"), ("Process:", "Prozess:"), ("Block", "Blockieren"), ("Allow", "Erlauben"),
        ])
    func damagedValue(old: String, new: String) {
        guard case .unreadable(Self.window, _) = Self.read(Self.replacing(old, new)) else {
            Issue.record("accepted \(new)")
            return
        }
    }

    @Test(
        "F25: a missing or doubled element is refused",
        arguments: [
            "AXPopUpButton", "AXRadioButton", "AXTextField", "AXTextArea", "AXButton",
        ])
    func damagedShape(role: String) throws {
        let index = try #require(Self.full.firstIndex { $0.role == role })
        var missing = Self.full
        missing.remove(at: index)
        var doubled = Self.full
        doubled.insert(Self.full[index], at: index)
        for elements in [missing, doubled] {
            guard case .unreadable = Self.read(elements) else {
                Issue.record("accepted \(role)")
                continue
            }
        }
    }

    @Test func radioValueOtherThanZeroOrOne() {
        var elements = Self.full
        let radio = elements.firstIndex { $0.role == "AXRadioButton" && $0.value == "0" }!
        elements[radio].value = "2"
        guard case .unreadable(Self.window, _) = Self.read(elements) else {
            Issue.record("accepted a radio value of 2")
            return
        }
    }

    @Test("Expires in needs both time fields")
    func expiresNeedsMinutes() {
        var elements = Self.full.map { element in
            var element = element
            if element.title == "Always" { element.value = "0" }
            if element.title == "Expires in:" { element.value = "1" }
            return element
        }
        elements.removeAll { $0.placeholder == "mm" }
        guard case .unreadable(Self.window, _) = Self.read(elements) else {
            Issue.record("accepted Expires in without a minutes field")
            return
        }
    }

    @Test func twoSelectedDurations() {
        let elements = Self.full.map { element in
            var element = element
            if element.title == "Once" { element.value = "1" }
            return element
        }
        guard case .unreadable = Self.read(elements) else {
            Issue.record("accepted two selections")
            return
        }
    }

    @Test(
        "Closed windows with a missing or doubled part are refused",
        arguments: [1, 2, 6])
    func damagedClosed(index: Int) {
        var missing = Self.header
        missing.remove(at: index)
        var doubled = Self.header
        doubled.insert(Self.header[index], at: index)
        for header in [missing, doubled] {
            guard case .unreadable = Self.read(header + Self.footer) else {
                Issue.record("accepted element \(index)")
                continue
            }
        }
    }

    @Test("Localized or foreign windows are refused", arguments: ["LuLu-Warnung", "Rules"])
    func otherTitle(title: String) {
        guard case .unreadable(Self.window, _) = Self.read(Self.full, title: title) else {
            Issue.record("accepted \(title)")
            return
        }
    }
}
