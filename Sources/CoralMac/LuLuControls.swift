import AppKit
import ApplicationServices
import CoralCore
import Foundation

/// Where the pointer is and whether a mouse button is down, read without posting anything.
protocol OwnerInputSource {
    func pointerLocation() -> (x: Double, y: Double)?
    func mouseButtonDown() -> Bool
}

/// Polling the system state. A click released between two polls is missed; the press flow polls at
/// every guard, and anything unreadable counts as busy.
struct RealOwnerInputSource: OwnerInputSource {
    func pointerLocation() -> (x: Double, y: Double)? {
        guard let event = CGEvent(source: nil) else { return nil }
        let point = event.location
        return (point.x, point.y)
    }

    func mouseButtonDown() -> Bool {
        NSEvent.pressedMouseButtons != 0
    }
}

/// One element that can be acted on. Only `AXPress`, `AXCancel` and setting a value are ever used;
/// no clicks or keys are posted.
protocol AXControlNode: AXNode {
    func press() -> Result<Void, AXFailure>
    func cancel() -> Result<Void, AXFailure>
    func setValue(_ text: String) -> Result<Void, AXFailure>
    func position() -> Result<(x: Double, y: Double)?, AXFailure>
    func size() -> Result<(width: Double, height: Double)?, AXFailure>
    func menu() -> Result<(any AXNode)?, AXFailure>
}

extension RealAXNode: AXControlNode {
    func press() -> Result<Void, AXFailure> {
        perform("AXPress")
    }

    func cancel() -> Result<Void, AXFailure> {
        perform("AXCancel")
    }

    func setValue(_ text: String) -> Result<Void, AXFailure> {
        switch AXUIElementSetAttributeValue(element, "AXValue" as CFString, text as CFString) {
        case .success: return .success(())
        case .apiDisabled: return .failure(.permissionDenied)
        case .invalidUIElement: return .failure(.invalidElement)
        case let error: return .failure(.failed("accessibility error \(error.rawValue)"))
        }
    }

    func position() -> Result<(x: Double, y: Double)?, AXFailure> {
        switch copy("AXPosition") {
        case .failure(let failure): return .failure(failure)
        case .success(nil): return .success(nil)
        case .success(let value?):
            guard CFGetTypeID(value) == AXValueGetTypeID() else {
                return .failure(.failed("the position is not a value"))
            }
            var point = CGPoint.zero
            let axValue = unsafeDowncast(value, to: AXValue.self)
            guard AXValueGetValue(axValue, .cgPoint, &point) else {
                return .failure(.failed("the position could not be read"))
            }
            return .success((point.x, point.y))
        }
    }

    func size() -> Result<(width: Double, height: Double)?, AXFailure> {
        switch copy("AXSize") {
        case .failure(let failure): return .failure(failure)
        case .success(nil): return .success(nil)
        case .success(let value?):
            guard CFGetTypeID(value) == AXValueGetTypeID() else {
                return .failure(.failed("the size is not a value"))
            }
            var size = CGSize.zero
            let axValue = unsafeDowncast(value, to: AXValue.self)
            guard AXValueGetValue(axValue, .cgSize, &size) else {
                return .failure(.failed("the size could not be read"))
            }
            return .success((size.width, size.height))
        }
    }

    func menu() -> Result<(any AXNode)?, AXFailure> {
        switch copy("AXMenu") {
        case .failure(let failure): return .failure(failure)
        case .success(nil): return .success(nil)
        case .success(let value?):
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
                return .failure(.failed("the menu is not an element"))
            }
            return .success(RealAXNode(unsafeDowncast(value, to: AXUIElement.self)))
        }
    }

    private func perform(_ action: String) -> Result<Void, AXFailure> {
        switch AXUIElementPerformAction(element, action as CFString) {
        case .success: return .success(())
        case .apiDisabled: return .failure(.permissionDenied)
        case .invalidUIElement: return .failure(.invalidElement)
        case let error: return .failure(.failed("accessibility error \(error.rawValue)"))
        }
    }
}

/// Pointer movement of one window across `ownerActivity` calls.
struct PointerTrack {
    var lastInside: (x: Double, y: Double, at: Instant)?
    var movedAt: Instant?
}

enum TreeWalkError: Error {
    case invalid
    case unreadable(String)
}

/// A helper step: either a value, or the control result to return as it is.
enum ControlStep<Value> {
    case value(Value)
    case stop(ControlResult)
}

/// One bound window as walked for a control operation: the nodes and what the parser makes of them.
struct ControlTree {
    struct Info {
        var node: any AXNode
        var role: String
        var title: String?
        var value: String?
        var placeholder: String?
        var enabled: Bool
        var focused: Bool

        var text: String {
            if let value, !value.isEmpty { return value }
            return title ?? ""
        }
    }

    var infos: [Info]
    var reading: WindowReading
}

struct PreparedWindow {
    var bound: LuLuWindows.Bound
    var tree: ControlTree
    var snapshot: AlertSnapshot
}

extension LuLuWindows {
    // MARK: - Owner activity

    public func ownerActivity(_ window: WindowToken) -> OwnerActivity? {
        guard let boundWindow = bound[window.number], boundWindow.token == window else {
            return .buttonPressed
        }
        guard isPermitted(), current == window.lulu, source.luluIdentity() == window.lulu else {
            return .buttonPressed
        }
        if let activity = sampleActivity(boundWindow) { return activity }
        switch walkTree(boundWindow) {
        case .stop:
            return .buttonPressed
        case .value(let tree):
            guard let focused = focusedInfo(tree) else { return nil }
            return isAllowButton(focused) ? nil : .focusInAlert
        }
    }

    /// Samples the pointer and button once. Movement needs two samples inside the window, at most
    /// 1.5 s apart, more than 2 pixels apart; it then counts for 1.5 s. A resting pointer never counts.
    func sampleActivity(_ boundWindow: Bound) -> OwnerActivity? {
        let now = clock.now
        if ownerInput.mouseButtonDown() { lastButtonDownAt = now }
        var track = pointerTracks[boundWindow.token.number] ?? PointerTrack()
        var inside = false
        if let point = ownerInput.pointerLocation() {
            switch windowBounds(boundWindow) {
            case .failure:
                pointerTracks[boundWindow.token.number] = track
                return .buttonPressed
            case .success(let bounds):
                inside =
                    bounds.map {
                        point.x >= $0.x && point.x < $0.x + $0.width && point.y >= $0.y
                            && point.y < $0.y + $0.height
                    } ?? false
                if inside {
                    if let last = track.lastInside {
                        let dx = point.x - last.x
                        let dy = point.y - last.y
                        if (dx * dx + dy * dy).squareRoot() > 2,
                            last.at.duration(to: now) <= .milliseconds(1500)
                        {
                            track.movedAt = now
                        }
                    }
                    track.lastInside = (point.x, point.y, now)
                } else {
                    track.lastInside = nil
                }
            }
        }
        pointerTracks[boundWindow.token.number] = track
        if let down = lastButtonDownAt, down.duration(to: now) < .milliseconds(1500) {
            return .buttonPressed
        }
        if let moved = track.movedAt, moved.duration(to: now) < .milliseconds(1500) {
            return .pointerMoved
        }
        return nil
    }

    func windowBounds(
        _ boundWindow: Bound
    ) -> Result<(x: Double, y: Double, width: Double, height: Double)?, AXFailure> {
        guard let windowNode = boundWindow.window as? any AXControlNode else {
            return .failure(.failed("the window cannot be measured"))
        }
        let position: (x: Double, y: Double)?
        switch windowNode.position() {
        case .failure(let failure): return .failure(failure)
        case .success(let value): position = value
        }
        let size: (width: Double, height: Double)?
        switch windowNode.size() {
        case .failure(let failure): return .failure(failure)
        case .success(let value): size = value
        }
        guard let position, let size else { return .success(nil) }
        return .success((position.x, position.y, size.width, size.height))
    }

    // MARK: - Preparation: bound window, re-read, fingerprint, controls, focus, owner quiet

    func boundWindow(_ window: WindowToken) -> ControlStep<Bound> {
        guard let boundWindow = bound[window.number], boundWindow.token == window else {
            return .stop(.changed("the window is not bound"))
        }
        guard isPermitted() else { return .stop(.refused("no permission for LuLu")) }
        guard current == window.lulu, source.luluIdentity() == window.lulu else {
            return .stop(.changed("LuLu changed"))
        }
        guard luluIsVerified(window.lulu.pid) else {
            return .stop(.changed("LuLu did not pass its signature check"))
        }
        guard !boundWindow.window.matches(boundWindow.app) else {
            return .stop(.changed("the application element is not a window"))
        }
        return .value(boundWindow)
    }

    func fullExpectation(_ window: WindowToken) -> ControlStep<AlertSnapshot> {
        switch lastReading[window.number] {
        case .full(let snapshot): return .value(snapshot)
        case .collapsed: return .stop(.refused("the details are closed"))
        case .unreadable, nil:
            return .stop(.refused("no verified full reading of this window"))
        }
    }

    func walkTree(_ boundWindow: Bound) -> ControlStep<ControlTree> {
        let deadline = clock.now.advanced(by: Self.windowLimit)
        let focusedElement = source.focused(in: boundWindow.app)
        var infos: [ControlTree.Info] = []
        var elements: [AlertElement] = []
        var visited = 0
        var windowTitle = ""
        func walk(_ node: any AXNode, _ ancestors: [any AXNode], _ depth: Int) throws {
            if clock.now >= deadline { throw TreeWalkError.unreadable("window read timed out") }
            visited += 1
            if visited > Self.maxElements {
                throw TreeWalkError.unreadable("too many elements in the window")
            }
            if depth > Self.maxDepth { throw TreeWalkError.unreadable("window is too deep") }
            let role = try node.role().mapError(Self.treeError).get()
            if depth == 0, role != "AXWindow" {
                throw TreeWalkError.unreadable("the window does not have the window role")
            }
            let title = try Self.treeAttribute(node, "AXTitle", "AXDescription")
            if depth == 0 { windowTitle = title ?? "" }
            let value = try node.string("AXValue").mapError(Self.treeError).get()
            let placeholder = try node.string("AXPlaceholderValue").mapError(Self.treeError).get()
            let enabled = try node.bool("AXEnabled").mapError(Self.treeError).get() ?? true
            let selected = try node.bool("AXSelected").mapError(Self.treeError).get() ?? false
            var focused = try node.bool("AXFocused").mapError(Self.treeError).get() ?? false
            if !focused, let focusedElement, node.matches(focusedElement) { focused = true }
            infos.append(
                ControlTree.Info(
                    node: node, role: role, title: title, value: value, placeholder: placeholder,
                    enabled: enabled, focused: focused))
            if depth > 0 {
                elements.append(
                    AlertElement(
                        role: role, title: title, value: value, placeholder: placeholder,
                        enabled: enabled, selected: selected, focused: focused))
            }
            let children = try node.children().mapError(Self.treeError).get()
            if children.count > Self.maxChildren {
                throw TreeWalkError.unreadable("too many elements in the window")
            }
            let chain = ancestors + [node]
            for child in children {
                if chain.contains(where: { child.matches($0) }) {
                    throw TreeWalkError.unreadable("element loop in the window")
                }
                try walk(child, chain, depth + 1)
            }
        }
        do {
            try walk(boundWindow.window, [boundWindow.app], 0)
        } catch let error as TreeWalkError {
            switch error {
            case .invalid: return .stop(.changed("the window element is invalid"))
            case .unreadable(let reason): return .stop(.refused(reason))
            }
        } catch {
            return .stop(.refused("the window could not be read"))
        }
        let reading = AlertParser.read(boundWindow.token, title: windowTitle, elements: elements)
        return .value(ControlTree(infos: infos, reading: reading))
    }

    static func treeError(_ failure: AXFailure) -> TreeWalkError {
        switch failure {
        case .invalidElement: .invalid
        case .permissionDenied: .unreadable("no permission for LuLu")
        case .failed(let reason): .unreadable(reason)
        }
    }

    static func treeAttribute(
        _ node: any AXNode, _ name: String, _ fallback: String
    ) throws -> String? {
        let value = try node.string(name).mapError(treeError).get()
        if value != nil { return value }
        return try node.string(fallback).mapError(treeError).get()
    }

    func focusedInfo(_ tree: ControlTree) -> ControlTree.Info? {
        tree.infos.first { $0.focused }
    }

    func isAllowButton(_ info: ControlTree.Info) -> Bool {
        info.role == "AXButton" && info.title == "Allow"
    }

    /// Focus may only be absent, or on Allow where LuLu puts it. With `anywhere` even Allow counts.
    func focusHeld(_ tree: ControlTree, anywhere: Bool) -> ControlResult? {
        guard let focused = focusedInfo(tree) else { return nil }
        if !anywhere, isAllowButton(focused) { return nil }
        return .held(.focusInAlert)
    }

    func quietHeld(_ boundWindow: Bound, _ tree: ControlTree, anywhere: Bool) -> ControlResult? {
        if let held = focusHeld(tree, anywhere: anywhere) { return held }
        if let activity = sampleActivity(boundWindow) { return .held(activity) }
        return nil
    }

    /// The re-read must still be the bound alert: same fingerprint, scope and duration as expected.
    func verifiedSnapshot(
        _ tree: ControlTree, fingerprint: String, scope: RuleScope, duration: ShownDuration
    ) -> ControlStep<AlertSnapshot> {
        switch tree.reading {
        case .full(let snapshot):
            guard snapshot.id.fingerprint == fingerprint else {
                return .stop(.changed("the alert changed"))
            }
            guard snapshot.scope == scope else {
                return .stop(.changed("the scope changed"))
            }
            guard snapshot.duration == duration else {
                return .stop(.changed("the duration changed"))
            }
            return .value(snapshot)
        case .collapsed:
            return .stop(.changed("the details were closed"))
        case .unreadable(_, let reason):
            return .stop(.refused("the window could not be read: \(reason)"))
        }
    }

    func prepared(
        _ window: WindowToken, expect: AlertSnapshot
    ) -> ControlStep<PreparedWindow> {
        let boundWindow: Bound
        switch self.boundWindow(window) {
        case .stop(let result): return .stop(result)
        case .value(let value): boundWindow = value
        }
        let tree: ControlTree
        switch walkTree(boundWindow) {
        case .stop(let result): return .stop(result)
        case .value(let value): tree = value
        }
        let snapshot: AlertSnapshot
        switch verifiedSnapshot(
            tree, fingerprint: expect.id.fingerprint, scope: expect.scope, duration: expect.duration)
        {
        case .stop(let result): return .stop(result)
        case .value(let value): snapshot = value
        }
        if tree.infos.contains(where: { $0.role == "AXMenuItem" }) {
            return .stop(.changed("the scope menu is open"))
        }
        if let held = quietHeld(boundWindow, tree, anywhere: false) { return .stop(held) }
        return .value(PreparedWindow(bound: boundWindow, tree: tree, snapshot: snapshot))
    }

    func storeReading(_ snapshot: AlertSnapshot) {
        lastReading[snapshot.id.window.number] = .full(snapshot)
    }

    func failureText(_ failure: AXFailure) -> String {
        switch failure {
        case .invalidElement: "the element is invalid"
        case .permissionDenied: "no permission for LuLu"
        case .failed(let reason): reason
        }
    }

    func controlNode(_ info: ControlTree.Info) -> (any AXControlNode)? {
        info.node as? any AXControlNode
    }

    func onlyInfo(
        _ tree: ControlTree, role: String, title: String? = nil, placeholder: String? = nil
    ) -> ControlTree.Info? {
        let found = tree.infos.filter { info in
            info.role == role
                && (title == nil || info.title == title)
                && (placeholder == nil || info.placeholder == placeholder)
        }
        return found.count == 1 ? found[0] : nil
    }

    // MARK: - Details triangle

    public func openDetails(_ window: WindowToken) -> ControlResult {
        let boundWindow: Bound
        switch self.boundWindow(window) {
        case .stop(let result): return result
        case .value(let value): boundWindow = value
        }
        guard case .collapsed(_, let name, let endpoint) = lastReading[window.number] else {
            return .refused("the details are not closed in the bound reading")
        }
        let tree: ControlTree
        switch walkTree(boundWindow) {
        case .stop(let result): return result
        case .value(let value): tree = value
        }
        switch tree.reading {
        case .collapsed(_, let shownName, let shownEndpoint):
            guard shownName == name, shownEndpoint == endpoint else {
                return .changed("the binding changed")
            }
        case .full:
            return .changed("the details are already open")
        case .unreadable(_, let reason):
            return .refused("the window could not be read: \(reason)")
        }
        if let held = quietHeld(boundWindow, tree, anywhere: false) { return held }
        let triangles = tree.infos.filter { $0.role == "AXDisclosureTriangle" }
        guard triangles.count == 1 else { return .refused("not exactly one details triangle") }
        guard triangles[0].enabled else { return .refused("the details triangle is disabled") }
        guard triangles[0].value == "0" else { return .refused("the details are not closed") }
        guard let triangle = controlNode(triangles[0]) else {
            return .refused("the details triangle cannot be pressed")
        }
        switch triangle.press() {
        case .failure(let failure): return .refused(failureText(failure))
        case .success: break
        }
        let reopened: ControlTree
        switch walkTree(boundWindow) {
        case .stop(let result): return result
        case .value(let value): reopened = value
        }
        switch reopened.reading {
        case .full(let snapshot):
            guard snapshot.name == name, snapshot.endpoint.shown == endpoint else {
                return .changed("the binding changed after opening")
            }
            storeReading(snapshot)
            return .done
        case .collapsed:
            return .refused("the details did not open")
        case .unreadable(_, let reason):
            return .refused("the window could not be read: \(reason)")
        }
    }

    // MARK: - Scope menu

    func menuNode(of popup: any AXControlNode) -> (any AXControlNode)? {
        if case .success(let menu?) = popup.menu(), let node = menu as? any AXControlNode {
            return node
        }
        guard case .success(let children) = popup.children() else { return nil }
        for child in children {
            if case .success(let role) = child.role(), role == "AXMenu",
                let node = child as? any AXControlNode
            {
                return node
            }
        }
        return nil
    }

    func menuItems(
        of popup: any AXControlNode
    ) -> [(node: any AXControlNode, title: String, enabled: Bool)] {
        var nodes: [any AXNode] = []
        if let menu = menuNode(of: popup), case .success(let inside) = menu.children() {
            nodes += inside
        }
        if case .success(let own) = popup.children() { nodes += own }
        var items: [(node: any AXControlNode, title: String, enabled: Bool)] = []
        for node in nodes {
            guard case .success(let role) = node.role(), role == "AXMenuItem",
                let control = node as? any AXControlNode,
                !items.contains(where: { $0.node.matches(control) })
            else { continue }
            let title = (try? node.string("AXTitle").get()) ?? nil
            let shown = title ?? (try? node.string("AXDescription").get()) ?? nil
            let enabled = (try? node.bool("AXEnabled").get()) ?? nil
            items.append((control, shown ?? "", enabled ?? true))
        }
        return items
    }

    /// `AXCancel` on the menu, then on its button, 150 ms each. Closed is checked by looking again.
    func closeMenu(of popup: any AXControlNode) -> ControlResult {
        guard let menu = menuNode(of: popup) else { return .done }
        _ = menu.cancel()
        wait(.milliseconds(150))
        if menuNode(of: popup) == nil { return .done }
        _ = popup.cancel()
        wait(.milliseconds(150))
        return menuNode(of: popup) == nil ? .done : .menuStuck
    }

    func popupValue(_ popup: any AXControlNode) -> String {
        if case .success(let value?) = popup.string("AXValue"), !value.isEmpty { return value }
        if case .success(let title?) = popup.string("AXTitle") { return title }
        if case .success(let description?) = popup.string("AXDescription") { return description }
        return ""
    }

    public func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
        let expect: AlertSnapshot
        switch fullExpectation(window) {
        case .stop(let result): return result
        case .value(let value): expect = value
        }
        let preparedWindow: PreparedWindow
        switch prepared(window, expect: expect) {
        case .stop(let result): return result
        case .value(let value): preparedWindow = value
        }
        if preparedWindow.snapshot.scope == .remoteEndpoint { return .done }
        guard let popupInfo = onlyInfo(preparedWindow.tree, role: "AXPopUpButton") else {
            return .refused("no unique scope button")
        }
        guard popupInfo.enabled else { return .refused("the scope button is disabled") }
        guard let popup = controlNode(popupInfo) else {
            return .refused("the scope button cannot be pressed")
        }
        switch popup.press() {
        case .failure(let failure): return .refused(failureText(failure))
        case .success: break
        }
        var item: (any AXControlNode)?
        var ambiguous = false
        for attempt in 1...10 {
            let matches = menuItems(of: popup).filter {
                $0.title == "Remote Endpoint" && $0.enabled
            }
            if matches.count == 1 {
                item = matches[0].node
                break
            }
            if matches.count > 1 { ambiguous = true }
            if attempt < 10 { wait(.milliseconds(100)) }
        }
        guard let item else {
            let closed = closeMenu(of: popup)
            if closed == .menuStuck { return .menuStuck }
            return .refused(
                ambiguous ? "more than one Remote Endpoint item" : "no Remote Endpoint menu item")
        }
        switch item.press() {
        case .failure(let failure):
            let closed = closeMenu(of: popup)
            if closed == .menuStuck { return .menuStuck }
            return .refused(failureText(failure))
        case .success: break
        }
        var settled = false
        for _ in 0..<20 {
            if popupValue(popup) == "Remote Endpoint", menuNode(of: popup) == nil {
                settled = true
                break
            }
            wait(.milliseconds(100))
        }
        if !settled, menuNode(of: popup) != nil {
            if closeMenu(of: popup) == .menuStuck { return .menuStuck }
        }
        guard popupValue(popup) == "Remote Endpoint" else {
            return .refused("the scope read back wrong")
        }
        let tree: ControlTree
        switch walkTree(preparedWindow.bound) {
        case .stop(let result): return result
        case .value(let value): tree = value
        }
        switch verifiedSnapshot(
            tree, fingerprint: expect.id.fingerprint, scope: .remoteEndpoint,
            duration: expect.duration)
        {
        case .stop(let result): return result
        case .value(let snapshot):
            if let held = focusHeld(tree, anywhere: false) { return held }
            storeReading(snapshot)
            return .done
        }
    }

    // MARK: - Duration

    func shownDuration(_ duration: RuleDuration) -> ShownDuration {
        switch duration {
        case .always: .always
        case .once: .once
        case .hours(let hours): .expires(hours: hours, minutes: 0)
        }
    }

    func durationTitle(_ duration: RuleDuration) -> String {
        switch duration {
        case .always: "Always"
        case .once: "Once"
        case .hours: "Expires in:"
        }
    }

    func selectRadio(_ title: String, in tree: ControlTree) -> ControlResult {
        guard let info = onlyInfo(tree, role: "AXRadioButton", title: title) else {
            return .refused("no unique \(title) duration")
        }
        guard info.enabled else { return .refused("the \(title) duration is disabled") }
        if info.value == "1" { return .done }
        guard let radio = controlNode(info) else {
            return .refused("the \(title) duration cannot be pressed")
        }
        switch radio.press() {
        case .failure(let failure): return .refused(failureText(failure))
        case .success: return .done
        }
    }

    func setTimeField(_ placeholder: String, _ text: String, in tree: ControlTree) -> ControlResult {
        guard let info = onlyInfo(tree, role: "AXTextField", placeholder: placeholder) else {
            return .refused("no unique \(placeholder) field")
        }
        guard let field = controlNode(info) else {
            return .refused("the \(placeholder) field cannot be set")
        }
        switch field.setValue(text) {
        case .failure(let failure): return .refused(failureText(failure))
        case .success: return .done
        }
    }

    public func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult {
        if case .hours(let hours) = duration, !(1...23).contains(hours) {
            return .refused("hours out of range")
        }
        let expect: AlertSnapshot
        switch fullExpectation(window) {
        case .stop(let result): return result
        case .value(let value): expect = value
        }
        let preparedWindow: PreparedWindow
        switch prepared(window, expect: expect) {
        case .stop(let result): return result
        case .value(let value): preparedWindow = value
        }
        let title = durationTitle(duration)
        if case .refused(let why) = selectRadio(title, in: preparedWindow.tree) {
            return .refused(why)
        }
        if case .hours(let hours) = duration {
            if case .refused(let why) = setTimeField("HH", "\(hours)", in: preparedWindow.tree) {
                return .refused(why)
            }
            if case .refused(let why) = setTimeField("mm", "0", in: preparedWindow.tree) {
                return .refused(why)
            }
        }
        let tree: ControlTree
        switch walkTree(preparedWindow.bound) {
        case .stop(let result): return result
        case .value(let value): tree = value
        }
        switch verifiedSnapshot(
            tree, fingerprint: expect.id.fingerprint, scope: expect.scope,
            duration: shownDuration(duration))
        {
        case .stop(let result): return result
        case .value(let snapshot):
            if let held = focusHeld(tree, anywhere: false) { return held }
            storeReading(snapshot)
            return .done
        }
    }

    // MARK: - Putting a duration back

    public func putBack(
        _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
    ) -> ControlResult {
        if case .hours(let hours) = ours, !(1...23).contains(hours) {
            return .refused("hours out of range")
        }
        let expect: AlertSnapshot
        switch fullExpectation(window) {
        case .stop(let result): return result
        case .value(let value): expect = value
        }
        let boundWindow: Bound
        switch self.boundWindow(window) {
        case .stop(let result): return result
        case .value(let value): boundWindow = value
        }
        let tree: ControlTree
        switch walkTree(boundWindow) {
        case .stop(let result): return result
        case .value(let value): tree = value
        }
        switch verifiedSnapshot(
            tree, fingerprint: expect.id.fingerprint, scope: expect.scope,
            duration: shownDuration(ours))
        {
        case .stop(let result): return result
        case .value: break
        }
        if tree.infos.contains(where: { $0.role == "AXMenuItem" }) {
            return .changed("the scope menu is open")
        }
        // Only while the owner is outside the window; the scope is never touched here.
        if let held = quietHeld(boundWindow, tree, anywhere: true) { return held }
        if original == shownDuration(ours) { return .done }
        func restore(_ result: ControlResult) -> ControlResult? {
            if case .refused(let why) = result { return .refused(why) }
            return result == .done ? nil : result
        }
        switch original {
        case .always:
            if let failed = restore(selectRadio("Always", in: tree)) { return failed }
        case .processLifetime:
            if let failed = restore(selectRadio("Process lifetime", in: tree)) { return failed }
        case .once:
            if let failed = restore(selectRadio("Once", in: tree)) { return failed }
        case .expires(let hours, let minutes):
            if let failed = restore(selectRadio("Expires in:", in: tree)) { return failed }
            if let failed = restore(setTimeField("HH", hours.map(String.init) ?? "", in: tree)) {
                return failed
            }
            if let failed = restore(setTimeField("mm", minutes.map(String.init) ?? "", in: tree)) {
                return failed
            }
        }
        let restored: ControlTree
        switch walkTree(boundWindow) {
        case .stop(let result): return result
        case .value(let value): restored = value
        }
        switch verifiedSnapshot(
            restored, fingerprint: expect.id.fingerprint, scope: expect.scope, duration: original)
        {
        case .stop(let result): return result
        case .value(let snapshot):
            if let held = focusHeld(restored, anywhere: true) { return held }
            storeReading(snapshot)
            return .done
        }
    }

    // MARK: - Press

    public func press(
        _ action: RuleAction, in window: WindowToken, unless refusal: () -> String?
    ) -> PressAttempt {
        let expect: AlertSnapshot
        switch fullExpectation(window) {
        case .stop(let result): return pressOutcome(result)
        case .value(let value): expect = value
        }
        guard !pressedAlerts.contains(PressedKey(expect)) else {
            return .notPerformed("this alert was already pressed")
        }
        let preparedWindow: PreparedWindow
        switch prepared(window, expect: expect) {
        case .stop(let result): return pressOutcome(result)
        case .value(let value): preparedWindow = value
        }
        let title = action == .allow ? "Allow" : "Block"
        guard let info = onlyInfo(preparedWindow.tree, role: "AXButton", title: title) else {
            return .notPerformed("no unique \(title) button")
        }
        guard info.enabled else { return .notPerformed("the \(title) button is disabled") }
        guard let button = controlNode(info) else {
            return .notPerformed("the \(title) button cannot be pressed")
        }
        // Last look before dispatch: the prepared walk above may have taken seconds
        // (a LuLu verification miss), and permission or the caller's grounds may be gone.
        guard isPermitted() else {
            return .notPerformed("no permission for LuLu")
        }
        if let why = refusal() {
            return .changed(why)
        }
        pressedAlerts.insert(PressedKey(expect))
        switch button.press() {
        case .success: return .performed(error: nil)
        case .failure(let failure): return .performed(error: failureText(failure))
        }
    }

    func pressOutcome(_ result: ControlResult) -> PressAttempt {
        switch result {
        case .done: return .notPerformed("the press was not prepared")
        case .held(let activity): return .held(activity)
        case .refused(let why): return .notPerformed(why)
        case .changed(let why): return .changed(why)
        case .menuStuck: return .notPerformed("the scope menu is stuck")
        }
    }
}
