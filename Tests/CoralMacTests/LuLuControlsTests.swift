import CoralCore
import CoralTestSupport
import Testing

@testable import CoralMac

@Suite struct LuLuControlsTests {
    private static let lulu = ProcessIdentity(pid: 500, startSeconds: 10, startMicroseconds: 20)

    private final class ActionLog {
        var entries: [String] = []
        func count(_ entry: String) -> Int { entries.filter { $0 == entry }.count }
        func contains(_ entry: String) -> Bool { entries.contains(entry) }
    }

    private final class FakeNode: AXNode, AXControlNode {
        var roleValue: String
        var roleFailure: AXFailure?
        var fields: [String: String] = [:]
        var flags: [String: Bool] = [:]
        var failures: [String: AXFailure] = [:]
        var kids: [any AXNode] = []
        var listedWindows: [any AXNode] = []
        var focusedValue: (any AXNode)?
        var menuValue: (any AXNode)?
        var point: (x: Double, y: Double)?
        var boundsSize: (width: Double, height: Double)?
        var onPress: (() -> Void)?
        var onCancel: (() -> Void)?
        var onChildren: (() -> Void)?
        var pressFailure: AXFailure?
        var ignoresSetValue = false
        var log: ActionLog?
        var name = ""

        init(_ role: String) { roleValue = role }

        func matches(_ other: any AXNode) -> Bool { (other as? FakeNode) === self }

        func role() -> Result<String, AXFailure> {
            if let roleFailure { return .failure(roleFailure) }
            return .success(roleValue)
        }

        func string(_ attribute: String) -> Result<String?, AXFailure> {
            if let failure = failures[attribute] { return .failure(failure) }
            return .success(fields[attribute])
        }

        func bool(_ attribute: String) -> Result<Bool?, AXFailure> {
            if let failure = failures[attribute] { return .failure(failure) }
            return .success(flags[attribute])
        }

        func children() -> Result<[any AXNode], AXFailure> {
            onChildren?()
            return .success(kids)
        }

        func windows() -> Result<[any AXNode], AXFailure> { .success(listedWindows) }

        func focusedElement() -> Result<(any AXNode)?, AXFailure> { .success(focusedValue) }

        func press() -> Result<Void, AXFailure> {
            log?.entries.append("press:\(name)")
            if let pressFailure { return .failure(pressFailure) }
            onPress?()
            return .success(())
        }

        func cancel() -> Result<Void, AXFailure> {
            log?.entries.append("cancel:\(name)")
            onCancel?()
            return .success(())
        }

        func setValue(_ text: String) -> Result<Void, AXFailure> {
            log?.entries.append("set:\(name)=\(text)")
            if !ignoresSetValue { fields["AXValue"] = text }
            return .success(())
        }

        func position() -> Result<(x: Double, y: Double)?, AXFailure> { .success(point) }

        func size() -> Result<(width: Double, height: Double)?, AXFailure> { .success(boundsSize) }

        func menu() -> Result<(any AXNode)?, AXFailure> { .success(menuValue) }
    }

    private final class FakeSource: AXSource {
        var app: FakeNode?
        var permitted = true

        func isPermitted(prompt: Bool) -> Bool { permitted }

        func luluIdentity() -> ProcessIdentity? { LuLuControlsTests.lulu }

        func application(pid: Int32) -> (any AXNode)? { pid == LuLuControlsTests.lulu.pid ? app : nil }

        func focused(in app: any AXNode) -> (any AXNode)? { (app as? FakeNode)?.focusedValue }

        func alertOnScreen(pid: Int32) -> Bool { false }
    }

    private final class FakeInput: OwnerInputSource {
        var point: (x: Double, y: Double)?
        var button = false

        func pointerLocation() -> (x: Double, y: Double)? { point }

        func mouseButtonDown() -> Bool { button }
    }

    private final class WaitLog {
        var entries: [Duration] = []
    }

    private final class BoolFlag {
        var value = true
    }

    /// A simulated alert window. Coral's actions go through the nodes; the owner's moves do not log.
    private final class FakeWindow {
        let log = ActionLog()
        let root = FakeNode("AXWindow")
        let triangle = FakeNode("AXDisclosureTriangle")
        let popup = FakeNode("AXPopUpButton")
        let menu = FakeNode("AXMenu")
        var remoteItem = FakeNode("AXMenuItem")
        let hoursField = FakeNode("AXTextField")
        let minutesField = FakeNode("AXTextField")
        let allowButton = FakeNode("AXButton")
        let blockButton = FakeNode("AXButton")
        let stamp = FakeNode("AXStaticText")
        let message = FakeNode("AXTextArea")
        var radios: [FakeNode] = []
        var items: [FakeNode] = []

        var itemsAfterPolls = 0
        var itemPressChangesValue = true
        var itemPressClosesMenu = true
        var cancelClosesMenu = true
        var radioPressWorks = true
        var onItemPress: (() -> Void)?
        var flipEndpointOnOpen = false
        private var menuPolls = 0
        private var fullKids: [any AXNode] = []

        var scope: String { popup.fields["AXValue"] ?? "" }
        var selectedDuration: String {
            radios.first(where: { $0.fields["AXValue"] == "1" })?.fields["AXTitle"] ?? ""
        }
        var menuOpen: Bool { popup.menuValue != nil }

        init(
            collapsed: Bool = false, scope: String = "Process", selected: String = "Always",
            struck: Bool = false
        ) {
            root.name = "window"
            root.log = log
            root.point = (100, 100)
            root.boundsSize = (400, 300)
            root.fields["AXTitle"] = "LuLu Alert"

            func node(
                _ role: String, _ name: String, title: String? = nil, value: String? = nil,
                placeholder: String? = nil, enabled: Bool = true
            ) -> FakeNode {
                let element = FakeNode(role)
                element.name = name
                element.log = log
                if let title { element.fields["AXTitle"] = title }
                if let value { element.fields["AXValue"] = value }
                if let placeholder { element.fields["AXPlaceholderValue"] = placeholder }
                element.flags["AXEnabled"] = enabled
                return element
            }
            func text(_ value: String) -> FakeNode {
                node("AXStaticText", value, value: value)
            }
            func area(_ value: String) -> FakeNode {
                node("AXTextArea", "area", value: value)
            }

            triangle.name = "triangle"
            triangle.log = log
            triangle.fields["AXValue"] = collapsed ? "0" : "1"
            triangle.flags["AXEnabled"] = true

            popup.name = "popup"
            popup.log = log
            popup.fields["AXValue"] = scope
            popup.flags["AXEnabled"] = true

            menu.name = "menu"
            menu.log = log
            items = ["Process", "Process + Kids", "Remote Endpoint"].map { title in
                let item = FakeNode("AXMenuItem")
                item.name = title == "Remote Endpoint" ? "item-remote" : "item-\(title)"
                item.log = log
                item.fields["AXTitle"] = title
                item.flags["AXEnabled"] = true
                return item
            }
            remoteItem = items[2]

            radios = ["Always", "Process lifetime", "Once", "Expires in:"].map { title in
                let enabled = !struck || (title != "Always" && title != "Expires in:")
                let radio = node(
                    "AXRadioButton", "radio-\(title)", title: title,
                    value: title == selected ? "1" : "0", enabled: enabled)
                radio.onPress = { [weak self] in
                    guard let self, self.radioPressWorks else { return }
                    self.select(title)
                }
                return radio
            }

            hoursField.name = "hours"
            hoursField.log = log
            hoursField.fields["AXValue"] = ""
            hoursField.fields["AXPlaceholderValue"] = "HH"
            hoursField.flags["AXEnabled"] = true
            minutesField.name = "minutes"
            minutesField.log = log
            minutesField.fields["AXValue"] = ""
            minutesField.fields["AXPlaceholderValue"] = "mm"
            minutesField.flags["AXEnabled"] = true

            allowButton.name = "allow"
            allowButton.log = log
            allowButton.fields["AXTitle"] = "Allow"
            allowButton.flags["AXEnabled"] = true
            blockButton.name = "block"
            blockButton.log = log
            blockButton.fields["AXTitle"] = "Block"
            blockButton.flags["AXEnabled"] = true

            stamp.name = "stamp"
            stamp.log = log
            stamp.fields["AXValue"] = "Time stamp: 09:05:59"
            stamp.flags["AXEnabled"] = true
            message.name = "message"
            message.log = log
            message.fields["AXValue"] = "is connecting to example.com"
            message.flags["AXEnabled"] = true

            let details: [any AXNode] =
                [
                    text("pid:"), text("args:"), text("path:"), text("4242"),
                    text("port/protocol:"), text("ip address:"), text("Connection:"), text("(reverse) dns:"),
                    popup, text("Rule Scope:"), text("Rule Duration:"),
                ] + radios + [
                    text("Process:"), text("--fetch"), text("192.0.2.10"), text("443 (TCP)"),
                    hoursField, area("/opt/tools/tool"), area("host.example.net"), text(":"),
                    minutesField, stamp,
                ]
            let head: [any AXNode] = [
                node("AXCheckBox", "check"), triangle, text("Details & Options"),
                node("AXCheckBox", "check"), node("AXCheckBox", "check"), text("tool"), blockButton,
            ]
            let tail: [any AXNode] = [node("AXImage", "image"), message, allowButton]
            fullKids = head + details + tail
            root.kids = collapsed ? head + tail : fullKids

            triangle.onPress = { [weak self] in
                guard let self else { return }
                self.triangle.fields["AXValue"] = "1"
                self.root.kids = self.fullKids
                if self.flipEndpointOnOpen {
                    self.message.fields["AXValue"] = "is connecting to other.example.net"
                }
            }
            popup.onPress = { [weak self] in self?.openMenu() }
            menu.onChildren = { [weak self] in
                guard let self else { return }
                self.menuPolls += 1
                self.menu.kids = self.menuPolls > self.itemsAfterPolls ? self.items : []
            }
            let close = { [weak self] in
                guard let self, self.cancelClosesMenu else { return }
                self.closeMenu()
            }
            menu.onCancel = close
            popup.onCancel = close
            remoteItem.onPress = { [weak self] in
                guard let self else { return }
                if self.itemPressChangesValue { self.popup.fields["AXValue"] = "Remote Endpoint" }
                if self.itemPressClosesMenu { self.closeMenu() }
                self.onItemPress?()
            }
        }

        func openMenu() {
            popup.menuValue = menu
            popup.kids = [menu]
        }

        func closeMenu() {
            popup.menuValue = nil
            popup.kids = []
        }

        func select(_ title: String) {
            for radio in radios {
                radio.fields["AXValue"] = radio.fields["AXTitle"] == title ? "1" : "0"
            }
        }

        /// The owner changing a control does not go through Coral's action log.
        func ownerSelect(_ title: String) {
            select(title)
        }

        func radio(_ title: String) -> FakeNode {
            radios.first(where: { $0.fields["AXTitle"] == title })!
        }
    }

    private final class Harness {
        let window: FakeWindow
        let app = FakeNode("AXApplication")
        let source = FakeSource()
        let clock = FakeClock()
        let input = FakeInput()
        let waits = WaitLog()
        let luluVerifiedFlag = BoolFlag()
        let driver: LuLuWindows

        init(_ window: FakeWindow) {
            self.window = window
            app.listedWindows = [window.root]
            source.app = app
            let waits = self.waits
            let clock = self.clock
            let flag = luluVerifiedFlag
            driver = LuLuWindows(
                clock: clock, source: source, ownerInput: input,
                luluIsVerified: { _ in flag.value },
                wait: { duration in
                    waits.entries.append(duration)
                    clock.advance(by: duration)
                })
        }

        func token() -> WindowToken? {
            if case .success(let list) = driver.list(), let first = list.windows.first { return first }
            return nil
        }

        func full(_ token: WindowToken) -> AlertSnapshot? {
            if case .reading(.full(let snapshot)) = driver.read(token) { return snapshot }
            return nil
        }

        func boundFull() -> (WindowToken, AlertSnapshot)? {
            guard let token = token(), let snapshot = full(token) else { return nil }
            return (token, snapshot)
        }

        func focus(_ node: FakeNode?) {
            for element in window.radios + [
                window.popup, window.allowButton, window.blockButton, window.triangle,
            ] {
                element.flags["AXFocused"] = false
            }
            node?.flags["AXFocused"] = true
            app.focusedValue = node
        }
    }

    private func isRefused(_ result: ControlResult) -> Bool {
        if case .refused = result { return true }
        return false
    }

    private func isChanged(_ result: ControlResult) -> Bool {
        if case .changed = result { return true }
        return false
    }

    private func refusedText(_ result: ControlResult) -> String? {
        if case .refused(let text) = result { return text }
        return nil
    }

    @Test("P01: scope already Remote Endpoint opens no menu")
    func scopeAlreadyRemote() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.selectRemoteEndpoint(token) == .done)
        #expect(!harness.window.log.contains("press:popup"))
        #expect(harness.waits.entries.isEmpty)
    }

    @Test("P02: a menu that neither cancel closes stops Coral with no press")
    func menuNeverCloses() {
        let window = FakeWindow()
        window.itemPressClosesMenu = false
        window.cancelClosesMenu = false
        let harness = Harness(window)
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.selectRemoteEndpoint(token) == .menuStuck)
        let entries = window.log.entries
        #expect(window.log.contains("press:popup"))
        #expect(window.log.contains("press:item-remote"))
        #expect(window.log.contains("cancel:menu"))
        #expect(window.log.contains("cancel:popup"))
        if let menuCancel = entries.firstIndex(of: "cancel:menu"),
            let popupCancel = entries.firstIndex(of: "cancel:popup")
        {
            #expect(menuCancel < popupCancel)
        } else {
            Issue.record("a cancel is missing")
        }
        #expect(harness.waits.entries.contains(.milliseconds(150)))
        #expect(!window.log.contains("press:allow"))
        #expect(!window.log.contains("press:block"))
    }

    @Test("A menu left open by the item press closes on AXCancel of the menu")
    func menuClosesOnCancel() {
        let window = FakeWindow()
        window.itemPressClosesMenu = false
        let harness = Harness(window)
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.selectRemoteEndpoint(token) == .done)
        #expect(window.scope == "Remote Endpoint")
        #expect(window.log.contains("cancel:menu"))
        #expect(!window.log.contains("cancel:popup"))
    }

    @Test("Menu items appearing late are found within ten tries")
    func lateMenuItems() {
        let window = FakeWindow()
        window.itemsAfterPolls = 3
        let harness = Harness(window)
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.selectRemoteEndpoint(token) == .done)
        #expect(window.scope == "Remote Endpoint")
        #expect(harness.waits.entries.filter { $0 == .milliseconds(100) }.count == 3)
    }

    @Test("P46: no menu item in ten tries refuses and closes the menu")
    func menuItemNotFound() {
        let window = FakeWindow()
        window.itemsAfterPolls = 99
        let harness = Harness(window)
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        let result = harness.driver.selectRemoteEndpoint(token)
        #expect(refusedText(result) == "no Remote Endpoint menu item")
        #expect(window.log.contains("cancel:menu"))
        #expect(!window.menuOpen)
        #expect(!window.log.contains("press:item-remote"))
        #expect(harness.waits.entries.filter { $0 == .milliseconds(100) }.count == 9)
    }

    @Test("P03: scope reading back wrong is refused and the menu is closed")
    func scopeReadsBackWrong() {
        let window = FakeWindow()
        window.itemPressChangesValue = false
        let harness = Harness(window)
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        let result = harness.driver.selectRemoteEndpoint(token)
        #expect(refusedText(result) == "the scope read back wrong")
        #expect(window.scope == "Process")
        #expect(!window.menuOpen)
        #expect(!window.log.contains("press:allow"))
    }

    @Test("P03: duration reading back wrong is refused; put back does not invent Coral's value")
    func durationReadsBackWrong() {
        let window = FakeWindow(scope: "Remote Endpoint")
        window.radioPressWorks = false
        let harness = Harness(window)
        guard let (token, snapshot) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(isChanged(harness.driver.setDuration(.once, in: token)))
        #expect(window.selectedDuration == "Always")
        let actions = window.log.entries.count
        #expect(isChanged(harness.driver.putBack(.always, ifStill: .once, in: token)))
        #expect(window.log.entries.count == actions)
        #expect(snapshot.duration == .always)
    }

    @Test("P03: putting back restores the duration and never widens the scope again")
    func putBackRestoresWithoutWideningScope() {
        let harness = Harness(FakeWindow())
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.selectRemoteEndpoint(token) == .done)
        #expect(harness.driver.setDuration(.once, in: token) == .done)
        #expect(harness.window.selectedDuration == "Once")
        let popupPresses = harness.window.log.count("press:popup")
        #expect(harness.driver.putBack(.always, ifStill: .once, in: token) == .done)
        #expect(harness.window.selectedDuration == "Always")
        #expect(harness.window.scope == "Remote Endpoint")
        #expect(harness.window.log.count("press:popup") == popupPresses)
    }

    @Test("P09: focus inside the window holds every change; focus on Allow is fine")
    func focusInsideHolds() {
        let harness = Harness(FakeWindow())
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.focus(harness.window.radio("Once"))
        #expect(harness.driver.selectRemoteEndpoint(token) == .held(.focusInAlert))
        #expect(harness.driver.setDuration(.once, in: token) == .held(.focusInAlert))
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .held(.focusInAlert))
        #expect(harness.window.log.entries.isEmpty)
        harness.focus(harness.window.allowButton)
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .performed(error: nil))
        #expect(harness.window.log.contains("press:allow"))
    }

    @Test("The owner changing a control is not overwritten")
    func ownerChangeNotOverwritten() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.window.ownerSelect("Once")
        #expect(isChanged(harness.driver.setDuration(.always, in: token)))
        #expect(harness.window.selectedDuration == "Once")
        #expect(!harness.window.log.entries.contains(where: { $0.hasPrefix("press:radio") }))
    }

    @Test("P10: the owner picking a duration while the menu is open keeps his choice")
    func ownerPicksDurationWhileMenuOpen() {
        let window = FakeWindow()
        window.onItemPress = { window.ownerSelect("Once") }
        let harness = Harness(window)
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(isChanged(harness.driver.selectRemoteEndpoint(token)))
        #expect(window.selectedDuration == "Once")
        #expect(!window.log.entries.contains(where: { $0.hasPrefix("press:radio") }))
    }

    @Test("The owner changing the set duration stops the put back")
    func ownerChangeStopsPutBack() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.setDuration(.once, in: token) == .done)
        harness.window.ownerSelect("Always")
        let actions = harness.window.log.entries.count
        #expect(isChanged(harness.driver.putBack(.always, ifStill: .once, in: token)))
        #expect(harness.window.selectedDuration == "Always")
        #expect(harness.window.log.entries.count == actions)
    }

    @Test("F26: a disabled duration of a deleted executable is refused")
    func disabledDuration() {
        let harness = Harness(
            FakeWindow(scope: "Remote Endpoint", selected: "Process lifetime", struck: true))
        guard let (token, snapshot) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(snapshot.duration == .processLifetime)
        #expect(refusedText(harness.driver.setDuration(.always, in: token)) != nil)
        #expect(isRefused(harness.driver.setDuration(.hours(2), in: token)))
        #expect(harness.window.selectedDuration == "Process lifetime")
        #expect(harness.driver.setDuration(.once, in: token) == .done)
    }

    @Test("A second press on the same element is refused, also after an AXPress error")
    func secondPressRefused() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .performed(error: nil))
        #expect(
            harness.driver.press(.allow, in: token, unless: { nil })
                == .notPerformed("this alert was already pressed"))
        #expect(
            harness.driver.press(.block, in: token, unless: { nil })
                == .notPerformed("this alert was already pressed"))
        #expect(harness.window.log.count("press:allow") == 1)

        let failing = Harness(FakeWindow(scope: "Remote Endpoint"))
        failing.window.allowButton.pressFailure = .failed("boom")
        guard let (failingToken, _) = failing.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(failing.driver.press(.allow, in: failingToken, unless: { nil }) == .performed(error: "boom"))
        #expect(
            failing.driver.press(.allow, in: failingToken, unless: { nil })
                == .notPerformed("this alert was already pressed"))
        #expect(failing.window.log.count("press:allow") == 1)
    }

    @Test("S1: a window absent from one list and returned keeps its token, so it is never pressed twice")
    func tokenRebirthRefused() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .performed(error: nil))
        // A complete list transiently omits the still-closing window.
        harness.app.listedWindows = []
        guard case .success(let empty) = harness.driver.list(), empty.windows.isEmpty else {
            Issue.record("expected a complete empty list")
            return
        }
        // The window returns. It keeps its token (and with it the pressed mark), and a
        // second press is refused instead of landing as a fresh alert.
        harness.app.listedWindows = [harness.window.root]
        guard let returned = harness.token() else {
            Issue.record("the window did not return")
            return
        }
        _ = harness.full(returned)
        #expect(returned == token)
        #expect(
            harness.driver.press(.allow, in: returned, unless: { nil })
                == .notPerformed("this alert was already pressed"))
        #expect(harness.window.log.count("press:allow") == 1)
    }

    @Test("the same window showing another alert is pressed again, the pressed one never")
    func anotherAlertInThePressedWindow() throws {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        let (token, first) = try #require(harness.boundFull())
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .performed(error: nil))
        let stamp = harness.window.stamp.fields
        harness.window.stamp.fields["AXValue"] = "Time stamp: 23:59:59"
        #expect(try #require(harness.full(token)).id != first.id)
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .performed(error: nil))
        harness.window.stamp.fields = stamp
        #expect(try #require(harness.full(token)).id == first.id)
        #expect(
            harness.driver.press(.allow, in: token, unless: { nil })
                == .notPerformed("this alert was already pressed"))
        #expect(harness.window.log.count("press:allow") == 2)
    }

    @Test("only another shown host in the pressed window is not pressed again")
    func anotherShownHostInThePressedWindow() throws {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        let (token, first) = try #require(harness.boundFull())
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .performed(error: nil))
        harness.window.message.fields["AXValue"] = "is connecting to other.example"
        #expect(try #require(harness.full(token)).id != first.id)
        #expect(
            harness.driver.press(.allow, in: token, unless: { nil })
                == .notPerformed("this alert was already pressed"))
        #expect(harness.window.log.count("press:allow") == 1)
    }

    @Test("S2: permission lost during the prepared walk refuses before the button is pressed")
    func permissionLostDuringWalk() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.window.root.onChildren = { [weak harness] in harness?.source.permitted = false }
        #expect(
            harness.driver.press(.allow, in: token, unless: { nil })
                == .notPerformed("no permission for LuLu"))
        #expect(!harness.window.log.contains("press:allow"))
        #expect(!harness.window.log.contains("press:block"))
    }

    @Test("S2: the caller's refusal is asked after the walk and leaves the window unpressed")
    func refusalAfterWalk() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        var walked = false
        harness.window.root.onChildren = { walked = true }
        var walkedWhenAsked = false
        #expect(
            harness.driver.press(.allow, in: token) {
                walkedWhenAsked = walked
                return "no longer"
            } == .changed("no longer"))
        #expect(walkedWhenAsked)
        #expect(!harness.window.log.contains("press:allow"))
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .performed(error: nil))
    }

    @Test("An element going invalid mid-operation refuses without pressing a button")
    func invalidMidOperation() {
        let window = FakeWindow()
        window.onItemPress = { window.root.roleFailure = .invalidElement }
        let harness = Harness(window)
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(isChanged(harness.driver.selectRemoteEndpoint(token)))
        #expect(!window.log.contains("press:allow"))
        #expect(!window.log.contains("press:block"))

        let second = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (secondToken, _) = second.boundFull() else {
            Issue.record("no full reading")
            return
        }
        second.window.root.roleFailure = .invalidElement
        #expect(isChanged(second.driver.setDuration(.once, in: secondToken)))
        #expect(second.window.log.entries.isEmpty)
    }

    @Test("A changed fingerprint refuses before anything is pressed")
    func fingerprintChanged() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.window.stamp.fields["AXValue"] = "Time stamp: 10:00:00"
        #expect(isChanged(harness.driver.setDuration(.once, in: token)))
        #expect(harness.window.log.entries.isEmpty)
    }

    @Test("Without a verified full reading nothing is changed or pressed")
    func noPriorReading() {
        let harness = Harness(FakeWindow())
        guard let token = harness.token() else {
            Issue.record("no token")
            return
        }
        #expect(isRefused(harness.driver.selectRemoteEndpoint(token)))
        #expect(isRefused(harness.driver.setDuration(.once, in: token)))
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) != .performed(error: nil))
        #expect(harness.window.log.entries.isEmpty)
    }

    @Test("Opening details presses the triangle once and binds the full reading")
    func openDetails() {
        let harness = Harness(FakeWindow(collapsed: true))
        guard let token = harness.token() else {
            Issue.record("no token")
            return
        }
        guard case .reading(.collapsed) = harness.driver.read(token) else {
            Issue.record("not collapsed")
            return
        }
        #expect(harness.driver.openDetails(token) == .done)
        #expect(harness.window.log.count("press:triangle") == 1)
        #expect(harness.full(token)?.scope == .process)
        #expect(harness.driver.selectRemoteEndpoint(token) == .done)
    }

    @Test("A disabled or doubled triangle is refused without a press")
    func triangleRefused() {
        let disabled = Harness(FakeWindow(collapsed: true))
        disabled.window.triangle.flags["AXEnabled"] = false
        guard let token = disabled.token() else {
            Issue.record("no token")
            return
        }
        _ = disabled.driver.read(token)
        #expect(isRefused(disabled.driver.openDetails(token)))
        #expect(!disabled.window.log.contains("press:triangle"))

        let doubled = Harness(FakeWindow(collapsed: true))
        let extra = FakeNode("AXDisclosureTriangle")
        extra.fields["AXValue"] = "0"
        extra.flags["AXEnabled"] = true
        doubled.window.root.kids.insert(extra, at: 2)
        guard let secondToken = doubled.token() else {
            Issue.record("no token")
            return
        }
        _ = doubled.driver.read(secondToken)
        #expect(isRefused(doubled.driver.openDetails(secondToken)))
        #expect(!doubled.window.log.contains("press:triangle"))
    }

    @Test("A binding that differs after opening is refused")
    func bindingChangedAfterOpening() {
        let window = FakeWindow(collapsed: true)
        window.flipEndpointOnOpen = true
        let harness = Harness(window)
        guard let token = harness.token() else {
            Issue.record("no token")
            return
        }
        _ = harness.driver.read(token)
        #expect(isChanged(harness.driver.openDetails(token)))
    }

    @Test("Hours are set within range and read back; out of range is refused untouched")
    func setHours() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(isRefused(harness.driver.setDuration(.hours(0), in: token)))
        #expect(isRefused(harness.driver.setDuration(.hours(24), in: token)))
        #expect(harness.window.log.entries.isEmpty)
        #expect(harness.driver.setDuration(.hours(5), in: token) == .done)
        #expect(harness.window.selectedDuration == "Expires in:")
        #expect(harness.window.hoursField.fields["AXValue"] == "5")
        #expect(harness.window.minutesField.fields["AXValue"] == "0")
        #expect(harness.full(token)?.duration == .expires(hours: 5, minutes: 0))
    }

    @Test("A time field that does not take the value is refused")
    func timeFieldReadBackWrong() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        harness.window.hoursField.ignoresSetValue = true
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(isChanged(harness.driver.setDuration(.hours(5), in: token)))
    }

    @Test("Put back waits while any focus is inside, even on Allow")
    func putBackFocusOutsideOnly() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.setDuration(.once, in: token) == .done)
        harness.focus(harness.window.allowButton)
        #expect(harness.driver.putBack(.always, ifStill: .once, in: token) == .held(.focusInAlert))
        #expect(harness.window.selectedDuration == "Once")
        harness.focus(nil)
        #expect(harness.driver.putBack(.always, ifStill: .once, in: token) == .done)
        #expect(harness.window.selectedDuration == "Always")
    }

    @Test("Put back restores an expiry with its hours and minutes")
    func putBackExpiry() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        harness.window.hoursField.fields["AXValue"] = "7"
        harness.window.minutesField.fields["AXValue"] = "30"
        harness.window.ownerSelect("Expires in:")
        guard let (token, snapshot) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(snapshot.duration == .expires(hours: 7, minutes: 30))
        #expect(harness.driver.setDuration(.once, in: token) == .done)
        #expect(
            harness.driver.putBack(.expires(hours: 7, minutes: 30), ifStill: .once, in: token) == .done)
        #expect(harness.window.selectedDuration == "Expires in:")
        #expect(harness.window.hoursField.fields["AXValue"] == "7")
        #expect(harness.window.minutesField.fields["AXValue"] == "30")
    }

    @Test("Block presses the Block button; a disabled Allow is not performed")
    func pressButtons() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(harness.driver.press(.block, in: token, unless: { nil }) == .performed(error: nil))
        #expect(harness.window.log.contains("press:block"))

        let disabled = Harness(FakeWindow(scope: "Remote Endpoint"))
        disabled.window.allowButton.flags["AXEnabled"] = false
        guard let (disabledToken, _) = disabled.boundFull() else {
            Issue.record("no full reading")
            return
        }
        #expect(
            disabled.driver.press(.allow, in: disabledToken, unless: { nil })
                == .notPerformed("the Allow button is disabled"))
        #expect(disabled.window.log.entries.isEmpty)
    }

    @Test("P06: a resting pointer over the alert does not count as owner activity")
    func restingPointer() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.input.point = (150, 150)
        for _ in 0..<3 {
            #expect(harness.driver.ownerActivity(token) == nil)
            harness.clock.advance(by: .milliseconds(500))
        }
    }

    @Test("P05: pointer movement over the alert holds for 1.5 s; 2 pixels do not")
    func pointerMoved() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.input.point = (150, 150)
        #expect(harness.driver.ownerActivity(token) == nil)
        harness.input.point = (152, 150)
        #expect(harness.driver.ownerActivity(token) == nil)
        harness.input.point = (142, 150)
        #expect(harness.driver.ownerActivity(token) == .pointerMoved)
        #expect(harness.driver.press(.allow, in: token, unless: { nil }) == .held(.pointerMoved))
        #expect(!harness.window.log.contains("press:allow"))
        harness.clock.advance(by: .milliseconds(1500))
        #expect(harness.driver.ownerActivity(token) == nil)
    }

    @Test("A mouse button pressed anywhere holds for 1.5 s")
    func buttonPressedAnywhere() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.input.point = (1000, 1000)
        harness.input.button = true
        #expect(harness.driver.ownerActivity(token) == .buttonPressed)
        harness.input.button = false
        harness.clock.advance(by: .milliseconds(1400))
        #expect(harness.driver.ownerActivity(token) == .buttonPressed)
        harness.clock.advance(by: .milliseconds(200))
        #expect(harness.driver.ownerActivity(token) == nil)
    }

    @Test("Owner activity follows focus and the bound window; unknown counts as busy")
    func ownerActivityFocus() {
        let harness = Harness(FakeWindow(scope: "Remote Endpoint"))
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.focus(harness.window.radio("Always"))
        #expect(harness.driver.ownerActivity(token) == .focusInAlert)
        harness.focus(harness.window.allowButton)
        #expect(harness.driver.ownerActivity(token) == nil)
        harness.focus(nil)
        #expect(harness.driver.ownerActivity(token) == nil)
        #expect(
            harness.driver.ownerActivity(WindowToken(lulu: Self.lulu, number: 999))
                == .buttonPressed)
    }

    @Test("An unverified LuLu binds no change and no press, but reading still works")
    func unverifiedLuLu() {
        let harness = Harness(FakeWindow())
        guard let (token, _) = harness.boundFull() else {
            Issue.record("no full reading")
            return
        }
        harness.luluVerifiedFlag.value = false
        #expect(harness.full(token) != nil)
        #expect(isChanged(harness.driver.selectRemoteEndpoint(token)))
        #expect(isChanged(harness.driver.setDuration(.once, in: token)))
        #expect(
            harness.driver.press(.allow, in: token, unless: { nil })
                == .changed("LuLu did not pass its signature check"))
        #expect(harness.window.log.entries.isEmpty)

        let collapsed = Harness(FakeWindow(collapsed: true))
        guard let collapsedToken = collapsed.token() else {
            Issue.record("no token")
            return
        }
        _ = collapsed.driver.read(collapsedToken)
        collapsed.luluVerifiedFlag.value = false
        #expect(isChanged(collapsed.driver.openDetails(collapsedToken)))
        #expect(!collapsed.window.log.contains("press:triangle"))
    }
}
