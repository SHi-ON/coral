import ApplicationServices
import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

@Suite struct LuLuWindowsTests {
    private static let lulu = ProcessIdentity(pid: 500, startSeconds: 10, startMicroseconds: 20)
    private static let otherLulu = ProcessIdentity(pid: 501, startSeconds: 11, startMicroseconds: 20)

    private final class FakeNode: AXNode {
        var roleValue = ""
        var roleFailure: AXFailure?
        var fields: [String: String] = [:]
        var flags: [String: Bool] = [:]
        var failures: [String: AXFailure] = [:]
        var kids: [any AXNode] = []
        var listedWindows: [any AXNode] = []
        var focusedValue: (any AXNode)?
        var onRead: (() -> Void)?
        var readCount = 0
        var childrenCount = 0

        init(_ role: String) {
            roleValue = role
        }

        func matches(_ other: any AXNode) -> Bool {
            (other as? FakeNode) === self
        }

        func role() -> Result<String, AXFailure> {
            readCount += 1
            onRead?()
            if let roleFailure { return .failure(roleFailure) }
            return .success(roleValue)
        }

        func string(_ attribute: String) -> Result<String?, AXFailure> {
            readCount += 1
            onRead?()
            if let failure = failures[attribute] { return .failure(failure) }
            return .success(fields[attribute])
        }

        func bool(_ attribute: String) -> Result<Bool?, AXFailure> {
            readCount += 1
            onRead?()
            if let failure = failures[attribute] { return .failure(failure) }
            return .success(flags[attribute])
        }

        func children() -> Result<[any AXNode], AXFailure> {
            childrenCount += 1
            return .success(kids)
        }

        func windows() -> Result<[any AXNode], AXFailure> {
            .success(listedWindows)
        }

        func focusedElement() -> Result<(any AXNode)?, AXFailure> {
            .success(focusedValue)
        }
    }

    private final class FakeSource: AXSource {
        var permitted = true
        var prompts = 0
        var identity: ProcessIdentity? = LuLuWindowsTests.lulu
        var app: FakeNode?
        var onScreen = false

        func isPermitted(prompt: Bool) -> Bool {
            if prompt { prompts += 1 }
            return permitted
        }

        func luluIdentity() -> ProcessIdentity? {
            identity
        }

        func application(pid: Int32) -> (any AXNode)? {
            identity?.pid == pid ? app : nil
        }

        func focused(in app: any AXNode) -> (any AXNode)? {
            (app as? FakeNode)?.focusedValue
        }

        func alertOnScreen(pid: Int32) -> Bool {
            onScreen
        }
    }

    @Test(
        "A real window list entry of an alert counts, at both levels LuLu uses",
        arguments: [(0, true), (101, true), (103, false), (25, false)])
    func windowListEntry(layer: Int, counts: Bool) {
        // The keys of CGWindowListCopyWindowInfo on macOS 27.3, without Screen Recording access.
        let entry: NSDictionary = [
            "kCGWindowOwnerPID": 4242, "kCGWindowLayer": layer, "kCGWindowNumber": 7,
            "kCGWindowBounds": ["X": 955, "Y": 234, "Width": 650, "Height": 489],
        ]
        #expect(RealAXSource.couldBeAlert(entry, pid: 4242) == counts)
        #expect(!RealAXSource.couldBeAlert(entry, pid: 4243))
    }

    private struct AlertTree {
        var root: FakeNode
        var scope: FakeNode
        var radios: [FakeNode]
        var reverseDNS: FakeNode
    }

    private func element(
        _ role: String, title: String? = nil, value: String? = nil, placeholder: String? = nil,
        enabled: Bool = true
    ) -> FakeNode {
        let node = FakeNode(role)
        if let title { node.fields["AXTitle"] = title }
        if let value { node.fields["AXValue"] = value }
        if let placeholder { node.fields["AXPlaceholderValue"] = placeholder }
        node.flags["AXEnabled"] = enabled
        return node
    }

    private func text(_ value: String) -> FakeNode {
        element("AXStaticText", value: value)
    }

    private func area(_ value: String) -> FakeNode {
        element("AXTextArea", value: value)
    }

    private func button(_ title: String) -> FakeNode {
        element("AXButton", title: title)
    }

    private func alertTree(
        title: String? = "LuLu Alert", scope: String = "Process", selected: String = "Always",
        struck: Bool = false
    ) -> AlertTree {
        let radios = ["Always", "Process lifetime", "Once", "Expires in:"].map { name in
            let enabled = !struck || (name != "Always" && name != "Expires in:")
            return element(
                "AXRadioButton", title: name, value: name == selected ? "1" : "0", enabled: enabled)
        }
        let scopeNode = element("AXPopUpButton", value: scope)
        let reverse = area("host.example.net")
        let details: [any AXNode] =
            [
                text("pid:"), text("args:"), text("path:"), text("4242"),
                text("port/protocol:"), text("ip address:"), text("Connection:"), text("(reverse) dns:"),
                scopeNode,
                text("Rule Scope:"), text("Rule Duration:"),
            ] + radios + [
                text("Process:"), text("--fetch"), text("192.0.2.10"), text("443 (TCP)"),
                element("AXTextField", value: "", placeholder: "HH"),
                area("/opt/tools/tool"),
                reverse,
                text(":"),
                element("AXTextField", value: "", placeholder: "mm"),
                text("Time stamp: 09:05:59"),
            ]
        let root = FakeNode("AXWindow")
        if let title { root.fields["AXTitle"] = title }
        root.kids =
            [
                element("AXCheckBox"),
                element("AXDisclosureTriangle", value: "1"),
                text("Details & Options"),
                element("AXCheckBox"),
                element("AXCheckBox"),
                text("tool"),
                button("Block"),
            ] + details + [
                element("AXImage"),
                area("is connecting to example.com"),
                button("Allow"),
            ]
        return AlertTree(root: root, scope: scopeNode, radios: radios, reverseDNS: reverse)
    }

    private func collapsedTree() -> FakeNode {
        let root = FakeNode("AXWindow")
        root.fields["AXTitle"] = "LuLu Alert"
        root.kids = [
            element("AXCheckBox"),
            element("AXDisclosureTriangle", value: "0"),
            text("Details & Options"),
            element("AXCheckBox"),
            element("AXCheckBox"),
            text("tool"),
            button("Block"),
            element("AXImage"),
            area("is connecting to example.com"),
            button("Allow"),
        ]
        return root
    }

    private func makeDriver(
        _ windows: [FakeNode], clock: FakeClock = FakeClock()
    ) -> (LuLuWindows, FakeSource, FakeClock) {
        let source = FakeSource()
        let app = FakeNode("AXApplication")
        app.listedWindows = windows
        source.app = app
        return (LuLuWindows(clock: clock, source: source), source, clock)
    }

    private func listed(_ driver: LuLuWindows) -> WindowList? {
        if case .success(let list) = driver.list() { return list }
        return nil
    }

    private func fullSnapshot(_ read: WindowRead) -> AlertSnapshot? {
        if case .reading(.full(let snapshot)) = read { return snapshot }
        return nil
    }

    private func isUnreadable(_ read: WindowRead) -> Bool {
        if case .reading(.unreadable) = read { return true }
        return false
    }

    @Test("A full window is listed, then read through the parser")
    func fullWindow() {
        let tree = alertTree()
        let (driver, _, _) = makeDriver([tree.root])
        guard let list = listed(driver), list.windows.count == 1, list.complete,
            let snapshot = fullSnapshot(driver.read(list.windows[0]))
        else {
            Issue.record("no full reading")
            return
        }
        #expect(list.lulu == Self.lulu)
        #expect(snapshot.id.window == list.windows[0])
        #expect(snapshot.pid == 4242)
        #expect(snapshot.path == "/opt/tools/tool")
        #expect(snapshot.endpoint.shown == "example.com")
        #expect(snapshot.endpoint.address == "192.0.2.10")
        #expect(snapshot.endpoint.port == 443)
        #expect(snapshot.scope == .process)
        #expect(snapshot.duration == .always)
    }

    @Test("Closed details read as collapsed, an unparseable window as unreadable")
    func collapsedAndUnparseable() {
        let collapsed = collapsedTree()
        let (driver, _, _) = makeDriver([collapsed])
        guard let list = listed(driver) else {
            Issue.record("no list")
            return
        }
        guard case .reading(.collapsed(let window, let name, let endpoint)) = driver.read(list.windows[0])
        else {
            Issue.record("not collapsed")
            return
        }
        #expect(window == list.windows[0])
        #expect(name == "tool")
        #expect(endpoint == "example.com")

        let broken = alertTree()
        broken.root.kids = broken.root.kids.map { node in
            guard let node = node as? FakeNode, node.roleValue == "AXTextArea",
                node.fields["AXValue"]?.hasPrefix("is connecting to") == true
            else { return node }
            node.fields["AXValue"] = "connects somewhere else"
            return node
        }
        let (second, _, _) = makeDriver([broken.root])
        guard let secondList = listed(second) else {
            Issue.record("no second list")
            return
        }
        #expect(isUnreadable(second.read(secondList.windows[0])))
    }

    @Test("A struck-through path preselects Process lifetime and disables the other timed choices")
    func struckThrough() {
        let tree = alertTree(selected: "Process lifetime", struck: true)
        let (driver, _, _) = makeDriver([tree.root])
        guard let list = listed(driver),
            let snapshot = fullSnapshot(driver.read(list.windows[0]))
        else {
            Issue.record("struck-through window was not read")
            return
        }
        #expect(snapshot.duration == .processLifetime)
        #expect(tree.radios[0].flags["AXEnabled"] == false)
        #expect(tree.radios[3].flags["AXEnabled"] == false)
    }

    @Test("Only scope, duration or reverse DNS changing keeps the same alert")
    func sameAlertAfterDisplayChanges() {
        let tree = alertTree()
        let (driver, _, _) = makeDriver([tree.root])
        guard let list = listed(driver),
            let first = fullSnapshot(driver.read(list.windows[0]))
        else {
            Issue.record("no first reading")
            return
        }
        tree.scope.fields["AXValue"] = "Remote Endpoint"
        tree.reverseDNS.fields["AXValue"] = "other.example.net"
        for radio in tree.radios {
            radio.fields["AXValue"] = radio.fields["AXTitle"] == "Once" ? "1" : "0"
        }
        guard let second = fullSnapshot(driver.read(list.windows[0])) else {
            Issue.record("no second reading")
            return
        }
        #expect(second.id == first.id)
        #expect(second.scope == .remoteEndpoint)
        #expect(second.duration == .once)
    }

    @Test("The application element listed as a window refuses the whole list")
    func applicationElementListed() {
        let app = FakeNode("AXApplication")
        let window = alertTree().root
        app.listedWindows = [window, app]
        let source = FakeSource()
        source.app = app
        let driver = LuLuWindows(clock: FakeClock(), source: source)
        guard case .failure(.unreadable) = driver.list() else {
            Issue.record("the list was not refused")
            return
        }
    }

    @Test("A window without the window role is refused when listing and when reading")
    func nonWindowRole() {
        let tree = alertTree()
        tree.root.roleValue = "AXGroup"
        let (driver, _, _) = makeDriver([tree.root])
        guard case .failure(.unreadable) = driver.list() else {
            Issue.record("a group was listed as a window")
            return
        }

        let second = alertTree()
        let (secondDriver, _, _) = makeDriver([second.root])
        guard let list = listed(secondDriver) else {
            Issue.record("no list")
            return
        }
        second.root.roleValue = "AXGroup"
        #expect(isUnreadable(secondDriver.read(list.windows[0])))
    }

    @Test("A child loop is refused")
    func childLoop() {
        let root = alertTree().root
        let a = FakeNode("AXGroup")
        let b = FakeNode("AXGroup")
        a.kids = [b]
        b.kids = [a]
        root.kids.append(a)
        let (driver, _, _) = makeDriver([root])
        guard let list = listed(driver) else {
            Issue.record("no list")
            return
        }
        #expect(isUnreadable(driver.read(list.windows[0])))
    }

    @Test("One hundred thousand children are refused without reading them")
    func hugeChildren() {
        let root = FakeNode("AXWindow")
        root.fields["AXTitle"] = "LuLu Alert"
        let leaves = (0..<100_000).map { _ in FakeNode("AXStaticText") }
        root.kids = leaves
        let (driver, _, _) = makeDriver([root])
        guard let list = listed(driver) else {
            Issue.record("no list")
            return
        }
        #expect(isUnreadable(driver.read(list.windows[0])))
        #expect(leaves.allSatisfy { $0.readCount == 0 })
    }

    @Test("A tree deeper than the limit and a tree with too many elements are refused")
    func depthAndElementLimits() {
        let deepRoot = FakeNode("AXWindow")
        deepRoot.fields["AXTitle"] = "LuLu Alert"
        var deep: any AXNode = FakeNode("AXStaticText")
        for _ in 0..<30 {
            let group = FakeNode("AXGroup")
            group.kids = [deep]
            deep = group
        }
        deepRoot.kids = [deep]
        let (deepDriver, _, _) = makeDriver([deepRoot])
        guard let deepList = listed(deepDriver) else {
            Issue.record("no deep list")
            return
        }
        #expect(isUnreadable(deepDriver.read(deepList.windows[0])))

        let wideRoot = FakeNode("AXWindow")
        wideRoot.fields["AXTitle"] = "LuLu Alert"
        wideRoot.kids = (0..<9).map { _ -> any AXNode in
            let group = FakeNode("AXGroup")
            group.kids = (0..<512).map { _ in FakeNode("AXStaticText") }
            return group
        }
        let (wideDriver, _, _) = makeDriver([wideRoot])
        guard let wideList = listed(wideDriver) else {
            Issue.record("no wide list")
            return
        }
        #expect(isUnreadable(wideDriver.read(wideList.windows[0])))
    }

    @Test("A window read that passes its time limit is unreadable")
    func readDeadline() {
        let clock = FakeClock()
        let tree = alertTree()
        for node in tree.root.kids {
            (node as? FakeNode)?.onRead = { clock.advance(by: .milliseconds(200)) }
        }
        let (driver, _, _) = makeDriver([tree.root], clock: clock)
        guard let list = listed(driver) else {
            Issue.record("no list")
            return
        }
        #expect(isUnreadable(driver.read(list.windows[0])))
        #expect(clock.now >= Instant(.milliseconds(900)))
    }

    @Test("Refused permission is fresh, never cached, and listing never prompts")
    func permissionIsFresh() {
        let tree = alertTree()
        let (driver, source, _) = makeDriver([tree.root])
        source.permitted = false
        guard case .failure(.noPermission) = driver.list() else {
            Issue.record("a list without permission succeeded")
            return
        }
        #expect(!driver.isPermitted())
        source.permitted = true
        #expect(listed(driver) != nil)
        source.permitted = false
        guard case .failure(.noPermission) = driver.list() else {
            Issue.record("permission loss was remembered as granted")
            return
        }
        #expect(source.prompts == 0)
        driver.requestPermission()
        #expect(source.prompts == 1)
    }

    @Test("Permission refused during a read is unreadable, not a vanished window")
    func permissionDeniedDuringRead() {
        let tree = alertTree()
        let (driver, _, _) = makeDriver([tree.root])
        guard let list = listed(driver) else {
            Issue.record("no list")
            return
        }
        guard
            let message = tree.root.kids.compactMap({ $0 as? FakeNode }).first(where: {
                $0.fields["AXValue"]?.hasPrefix("Time stamp:") == true
            })
        else {
            Issue.record("no time stamp element")
            return
        }
        message.failures["AXValue"] = .permissionDenied
        #expect(isUnreadable(driver.read(list.windows[0])))
    }

    @Test("LuLu dying during a read makes the element invalid")
    func luluDyingMidRead() {
        let tree = alertTree()
        let (driver, _, _) = makeDriver([tree.root])
        guard let list = listed(driver) else {
            Issue.record("no list")
            return
        }
        guard
            let message = tree.root.kids.compactMap({ $0 as? FakeNode }).first(where: {
                $0.fields["AXValue"]?.hasPrefix("Time stamp:") == true
            })
        else {
            Issue.record("no time stamp element")
            return
        }
        message.roleFailure = .invalidElement
        #expect(driver.read(list.windows[0]) == .invalid)
    }

    @Test("A new LuLu process invalidates old tokens and a missing LuLu clears them")
    func luluReplacedAndGone() {
        let first = alertTree()
        let (driver, source, _) = makeDriver([first.root])
        guard let firstList = listed(driver) else {
            Issue.record("no first list")
            return
        }
        let oldToken = firstList.windows[0]

        let second = alertTree()
        let newApp = FakeNode("AXApplication")
        newApp.listedWindows = [second.root]
        source.app = newApp
        source.identity = Self.otherLulu
        #expect(driver.read(oldToken) == .invalid)
        guard let secondList = listed(driver) else {
            Issue.record("no second list")
            return
        }
        #expect(secondList.lulu == Self.otherLulu)
        #expect(secondList.windows.first?.lulu == Self.otherLulu)
        #expect(secondList.windows.first?.number != oldToken.number)
        #expect(driver.read(oldToken) == .invalid)
        #expect(fullSnapshot(driver.read(secondList.windows[0])) != nil)

        source.identity = nil
        guard case .failure(.noLuLu) = driver.list() else {
            Issue.record("missing LuLu was not reported")
            return
        }
        #expect(driver.read(secondList.windows[0]) == .invalid)
    }

    @Test("Titled non-alert windows are not walked; untitled windows are")
    func titleRule() {
        let alert = alertTree()
        let untitled = alertTree(title: nil)
        let rules = FakeNode("AXWindow")
        rules.fields["AXTitle"] = "Rules"
        rules.kids = (0..<1000).map { _ in FakeNode("AXStaticText") }
        let (driver, _, _) = makeDriver([alert.root, rules, untitled.root])
        guard let list = listed(driver) else {
            Issue.record("no list")
            return
        }
        #expect(list.windows.count == 2)
        #expect(rules.childrenCount == 0)
        #expect(list.windows.allSatisfy { fullSnapshot(driver.read($0)) != nil })
    }

    @Test("Listing rotates its starting window and keeps token numbers")
    func rotationAndStableTokens() {
        let trees = [alertTree().root, alertTree().root, alertTree().root]
        let (driver, _, _) = makeDriver(trees)
        guard let first = listed(driver), let second = listed(driver), let third = listed(driver)
        else {
            Issue.record("a list failed")
            return
        }
        #expect(Set(first.windows) == Set(second.windows))
        #expect(second.windows.first == first.windows.dropFirst().first)
        #expect(third.windows.first == second.windows.dropFirst().first)
        #expect(driver.read(WindowToken(lulu: Self.lulu, number: 999)) == .invalid)
    }

    @Test("The list carries the second window list answer and the listing time")
    func listMetadata() {
        let clock = FakeClock()
        let (driver, source, _) = makeDriver([], clock: clock)
        source.onScreen = true
        clock.advance(by: .seconds(2))
        guard let list = listed(driver) else {
            Issue.record("no list")
            return
        }
        #expect(list.windows.isEmpty)
        #expect(list.complete)
        #expect(list.alertOnScreen)
        #expect(list.listedAt == clock.uptimeTicks)
    }

    @Test("S3: every real element gets the 0.5 s messaging timeout when it is created")
    func messagingTimeoutOnEveryElement() {
        let timeouts = Locked<[Float]>([])
        let previous = RealAXNode.timeoutApplier.current()
        RealAXNode.timeoutApplier.set { _, timeout in timeouts.update { $0.append(timeout) } }
        defer { RealAXNode.timeoutApplier.set(previous) }

        let element = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let node = RealAXNode(element)
        #expect(node.element === element)
        #expect(timeouts.value == [0.5])
    }
}
