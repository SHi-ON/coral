import AppKit
import ApplicationServices
import CoralCore
import Darwin
import Foundation

/// Why one accessibility read failed.
enum AXFailure: Error, Equatable {
    /// The element no longer exists.
    case invalidElement
    case permissionDenied
    case failed(String)
}

/// One accessibility element, as the bounded walk needs it. No element leaves `LuLuWindows`.
protocol AXNode: AnyObject {
    func matches(_ other: any AXNode) -> Bool
    func role() -> Result<String, AXFailure>
    func string(_ attribute: String) -> Result<String?, AXFailure>
    func bool(_ attribute: String) -> Result<Bool?, AXFailure>
    func children() -> Result<[any AXNode], AXFailure>
    func windows() -> Result<[any AXNode], AXFailure>
    func focusedElement() -> Result<(any AXNode)?, AXFailure>
}

/// The macOS calls behind the walk, so tests can use a fake element tree.
protocol AXSource {
    func isPermitted(prompt: Bool) -> Bool
    func luluIdentity() -> ProcessIdentity?
    func application(pid: Int32) -> (any AXNode)?
    func focused(in app: any AXNode) -> (any AXNode)?
    func alertOnScreen(pid: Int32) -> Bool
}

/// LuLu's windows. Used by one listener only; calls block and no element leaves it.
///
/// Permission is for LuLu only and is checked fresh at every use, never remembered. Listing comes
/// first; each window is then read on its own, so other work fits between reads. A token stays bound
/// to its element and to one LuLu process: a new LuLu process makes every old token invalid.
/// Changing a window is in `LuLuControls.swift`: each change re-reads the bound window and compares
/// it with the last reading cached for its token.
public final class LuLuWindows: WindowDriver {
    static let bundleIdentifier = "com.objective-see.lulu.app"
    static let maxDepth = 24
    static let maxElements = 4096
    static let maxChildren = 512
    static let windowLimit: Duration = .milliseconds(900)

    struct Bound {
        var token: WindowToken
        var window: any AXNode
        var app: any AXNode
    }

    private enum WalkError: Error {
        case invalid
        case unreadable(String)
    }

    let source: any AXSource
    let clock: any MonotonicClock
    let ownerInput: any OwnerInputSource
    let luluIsVerified: (Int32) -> Bool
    let wait: (Duration) -> Void
    var bound: [UInt64: Bound] = [:]
    var current: ProcessIdentity?
    var lastReading: [UInt64: WindowReading] = [:]
    var pressedAlerts: Set<PressedKey> = []
    var pointerTracks: [UInt64: PointerTrack] = [:]
    var lastButtonDownAt: Instant?
    private var nextNumber: UInt64 = 1
    private var round = 0

    static let realWait: @Sendable (Duration) -> Void = {
        Thread.sleep(forTimeInterval: $0 / .seconds(1))
    }

    public convenience init(clock: any MonotonicClock) {
        let verifier = SystemProgramVerifier()
        self.init(
            clock: clock, source: RealAXSource(), ownerInput: RealOwnerInputSource(),
            luluIsVerified: { verifier.isVerifiedLuLu(pid: $0) }, wait: Self.realWait)
    }

    convenience init(clock: any MonotonicClock, source: any AXSource) {
        let verifier = SystemProgramVerifier()
        self.init(
            clock: clock, source: source, ownerInput: RealOwnerInputSource(),
            luluIsVerified: { verifier.isVerifiedLuLu(pid: $0) }, wait: Self.realWait)
    }

    init(
        clock: any MonotonicClock, source: any AXSource, ownerInput: any OwnerInputSource,
        luluIsVerified: @escaping (Int32) -> Bool, wait: @escaping (Duration) -> Void
    ) {
        self.clock = clock
        self.source = source
        self.ownerInput = ownerInput
        self.luluIsVerified = luluIsVerified
        self.wait = wait
    }

    public func isPermitted() -> Bool {
        source.isPermitted(prompt: false)
    }

    public func requestPermission() {
        _ = source.isPermitted(prompt: true)
    }

    public func list() -> Result<WindowList, WindowsUnavailable> {
        guard isPermitted() else { return .failure(.noPermission) }
        guard let lulu = source.luluIdentity() else {
            bound.removeAll()
            lastReading.removeAll()
            current = nil
            return .failure(.noLuLu)
        }
        if current != lulu {
            bound.removeAll()
            lastReading.removeAll()
            current = lulu
        }
        guard let app = source.application(pid: lulu.pid) else {
            return .failure(.unreadable("no LuLu application element"))
        }
        let nodes: [any AXNode]
        switch app.windows() {
        case .success(let listed): nodes = listed
        case .failure(let failure): return .failure(Self.listFailure(failure))
        }
        var tokens: [WindowToken] = []
        var kept: [UInt64: Bound] = [:]
        for node in nodes {
            if node.matches(app) {
                return .failure(.unreadable("the application element is listed as a window"))
            }
            switch node.role() {
            case .failure(let failure): return .failure(Self.listFailure(failure))
            case .success(let role):
                guard role == "AXWindow" else {
                    return .failure(.unreadable("a LuLu window does not have the window role"))
                }
            }
            let title: String?
            switch node.string("AXTitle") {
            case .failure(let failure): return .failure(Self.listFailure(failure))
            case .success(let value): title = value
            }
            // A titled window that is not an alert, such as LuLu's Rules window, is never walked.
            if let title, !title.isEmpty, title != "LuLu Alert" { continue }
            if kept.values.contains(where: { $0.window.matches(node) }) { continue }
            if let existing = bound.values.first(where: { $0.window.matches(node) }) {
                kept[existing.token.number] = existing
                tokens.append(existing.token)
                continue
            }
            let token = WindowToken(lulu: lulu, number: nextNumber)
            nextNumber += 1
            kept[token.number] = Bound(token: token, window: node, app: app)
            tokens.append(token)
        }
        // A window missing from one complete list keeps its bound token for this LuLu
        // process: dropping it would rebirth the number when the window returns, and a
        // pressed alert could then be pressed twice under a fresh identity. Entries go
        // only on an invalid read (in `read`) or a LuLu change (above).
        bound = bound.merging(kept) { _, new in new }
        // Start at another window each round, so no window is always read last.
        let ordered: [WindowToken]
        if tokens.isEmpty {
            ordered = []
        } else {
            let start = round % tokens.count
            ordered = Array(tokens[start...]) + tokens[..<start]
            round += 1
        }
        return .success(
            WindowList(
                lulu: lulu, windows: ordered, complete: true,
                alertOnScreen: source.alertOnScreen(pid: lulu.pid), listedAt: clock.uptimeTicks))
    }

    public func read(_ window: WindowToken) -> WindowRead {
        guard let boundWindow = bound[window.number], boundWindow.token == window else { return .invalid }
        guard isPermitted() else { return .reading(.unreadable(window, "no permission for LuLu")) }
        guard current == window.lulu, source.luluIdentity() == window.lulu else {
            bound.removeAll()
            lastReading.removeAll()
            current = nil
            return .invalid
        }
        if boundWindow.window.matches(boundWindow.app) {
            return .reading(.unreadable(window, "the application element is not a window"))
        }
        let deadline = clock.now.advanced(by: Self.windowLimit)
        let focusedElement = source.focused(in: boundWindow.app)
        var elements: [AlertElement] = []
        var visited = 0
        var windowTitle = ""
        func walk(_ node: any AXNode, _ ancestors: [any AXNode], _ depth: Int) throws {
            if clock.now >= deadline { throw WalkError.unreadable("window read timed out") }
            visited += 1
            if visited > Self.maxElements { throw WalkError.unreadable("too many elements in the window") }
            if depth > Self.maxDepth { throw WalkError.unreadable("window is too deep") }
            let role = try node.role().mapError(Self.walkError).get()
            if depth == 0, role != "AXWindow" {
                throw WalkError.unreadable("the window does not have the window role")
            }
            let title = try Self.attribute(node, "AXTitle", "AXDescription")
            if depth == 0 { windowTitle = title ?? "" }
            let value = try node.string("AXValue").mapError(Self.walkError).get()
            let placeholder = try node.string("AXPlaceholderValue").mapError(Self.walkError).get()
            let enabled = try node.bool("AXEnabled").mapError(Self.walkError).get() ?? true
            let selected = try node.bool("AXSelected").mapError(Self.walkError).get() ?? false
            var focused = try node.bool("AXFocused").mapError(Self.walkError).get() ?? false
            if !focused, let focusedElement, node.matches(focusedElement) {
                focused = true
            }
            if depth > 0 {
                elements.append(
                    AlertElement(
                        role: role, title: title, value: value, placeholder: placeholder,
                        enabled: enabled, selected: selected, focused: focused))
            }
            let children = try node.children().mapError(Self.walkError).get()
            if children.count > Self.maxChildren {
                throw WalkError.unreadable("too many elements in the window")
            }
            let chain = ancestors + [node]
            for child in children {
                if chain.contains(where: { child.matches($0) }) {
                    throw WalkError.unreadable("element loop in the window")
                }
                try walk(child, chain, depth + 1)
            }
        }
        do {
            try walk(boundWindow.window, [boundWindow.app], 0)
        } catch let error as WalkError {
            switch error {
            case .invalid:
                // The one prune besides a LuLu change: the element itself is gone.
                bound.removeValue(forKey: window.number)
                lastReading.removeValue(forKey: window.number)
                return .invalid
            case .unreadable(let reason): return .reading(.unreadable(window, reason))
            }
        } catch {
            return .reading(.unreadable(window, "the window could not be read"))
        }
        let reading = AlertParser.read(window, title: windowTitle, elements: elements)
        if case .full = reading {
            lastReading[window.number] = reading
        } else if case .collapsed = reading {
            lastReading[window.number] = reading
        }
        return .reading(reading)
    }

    /// The same LuLu process, by pid and start time. A new process, or none, is a change.
    public func isUnchanged(lulu: ProcessIdentity) -> Bool {
        source.luluIdentity() == lulu
    }

    private static func listFailure(_ failure: AXFailure) -> WindowsUnavailable {
        switch failure {
        case .permissionDenied: .noPermission
        case .invalidElement: .unreadable("a LuLu element is invalid")
        case .failed(let reason): .unreadable(reason)
        }
    }

    private static func walkError(_ failure: AXFailure) -> WalkError {
        switch failure {
        case .invalidElement: .invalid
        case .permissionDenied: .unreadable("no permission for LuLu")
        case .failed(let reason): .unreadable(reason)
        }
    }

    private static func attribute(
        _ node: any AXNode, _ name: String, _ fallback: String
    ) throws -> String? {
        let value = try node.string(name).mapError(walkError).get()
        if value != nil { return value }
        return try node.string(fallback).mapError(walkError).get()
    }
}

/// The real accessibility calls. Each call times out after half a second.
struct RealAXSource: AXSource {
    /// Bounds for a window that could be an alert in the second window list.
    private static let maxAlertWidth = 1000.0
    private static let maxAlertHeight = 800.0

    func isPermitted(prompt: Bool) -> Bool {
        guard #available(macOS 27.3, *) else { return false }
        var options: [String: Any] = [
            "AXTrustedCheckOptionTargetBundleIdentifier": LuLuWindows.bundleIdentifier
        ]
        if prompt { options["AXTrustedCheckOptionPrompt"] = true }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    func luluIdentity() -> ProcessIdentity? {
        let pids = NSRunningApplication.runningApplications(
            withBundleIdentifier: LuLuWindows.bundleIdentifier
        ).map(\.processIdentifier).filter { $0 > 0 }
        guard let pid = pids.min() else { return nil }
        return Self.identity(pid: pid)
    }

    func application(pid: Int32) -> (any AXNode)? {
        RealAXNode(AXUIElementCreateApplication(pid))
    }

    func focused(in app: any AXNode) -> (any AXNode)? {
        if case .success(let element) = app.focusedElement() { return element }
        return nil
    }

    func alertOnScreen(pid: Int32) -> Bool {
        guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) else {
            return false
        }
        for index in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, index) else { continue }
            let object = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
            guard CFGetTypeID(object) == CFDictionaryGetTypeID() else { continue }
            let dictionary = unsafeDowncast(object, to: CFDictionary.self) as NSDictionary
            if Self.couldBeAlert(dictionary, pid: pid) { return true }
        }
        return false
    }

    /// LuLu 4.6.0 shows an alert at the normal level and raises it to the pop-up menu level two
    /// seconds later. The name is missing without Screen Recording access.
    static func couldBeAlert(_ window: NSDictionary, pid: Int32) -> Bool {
        func number(_ dictionary: NSDictionary, _ key: CFString) -> Double? {
            (dictionary[key as String] as? NSNumber)?.doubleValue
        }
        let levels = [CGWindowLevelKey.normalWindow, .popUpMenuWindow].map {
            Double(CGWindowLevelForKey($0))
        }
        guard number(window, kCGWindowOwnerPID) == Double(pid),
            let layer = number(window, kCGWindowLayer), levels.contains(layer)
        else { return false }
        if let name = window[kCGWindowName as String] as? String, !name.isEmpty, name != "LuLu Alert" {
            return false
        }
        guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
            let width = (bounds["Width"] as? NSNumber)?.doubleValue,
            let height = (bounds["Height"] as? NSNumber)?.doubleValue
        else { return false }
        return width > 0 && height > 0 && width <= maxAlertWidth && height <= maxAlertHeight
    }

    static func identity(pid: Int32) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessIdentity(
            pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
    }
}

final class RealAXNode: AXNode {
    let element: AXUIElement

    /// Every element bounds its calls at half a second (spec-live §2.1), not only the
    /// application element: walk budgets are checked between calls, so one slow child
    /// call must not stall the listener for the system-default timeout. The applier is a
    /// seam for tests; production always applies the real call.
    static let messagingTimeout: Float = 0.5
    static let timeoutApplier = MessagingTimeoutApplier()

    /// The timeout setter behind a lock, so tests can record instead of applying.
    final class MessagingTimeoutApplier: @unchecked Sendable {
        private let lock = NSLock()
        private var apply: (AXUIElement, Float) -> Void = { element, timeout in
            _ = AXUIElementSetMessagingTimeout(element, timeout)
        }

        func current() -> (AXUIElement, Float) -> Void {
            lock.lock()
            defer { lock.unlock() }
            return apply
        }

        func set(_ apply: @escaping (AXUIElement, Float) -> Void) {
            lock.lock()
            defer { lock.unlock() }
            self.apply = apply
        }

        func call(_ element: AXUIElement, _ timeout: Float) {
            current()(element, timeout)
        }
    }

    init(_ element: AXUIElement) {
        self.element = element
        Self.timeoutApplier.call(element, Self.messagingTimeout)
    }

    func matches(_ other: any AXNode) -> Bool {
        guard let other = other as? RealAXNode else { return false }
        return CFEqual(element, other.element)
    }

    func role() -> Result<String, AXFailure> {
        switch string("AXRole") {
        case .success(let value):
            if let value { return .success(value) }
            return .failure(.failed("the element has no role"))
        case .failure(let failure): return .failure(failure)
        }
    }

    func string(_ attribute: String) -> Result<String?, AXFailure> {
        copy(attribute).map { value in value.flatMap(Self.text) }
    }

    func bool(_ attribute: String) -> Result<Bool?, AXFailure> {
        copy(attribute).map { value in value.flatMap(Self.flag) }
    }

    func children() -> Result<[any AXNode], AXFailure> {
        elements("AXChildren")
    }

    func windows() -> Result<[any AXNode], AXFailure> {
        elements("AXWindows")
    }

    func focusedElement() -> Result<(any AXNode)?, AXFailure> {
        switch copy("AXFocusedUIElement") {
        case .success(let value):
            guard let value else { return .success(nil) }
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
                return .failure(.failed("the focused element is not an element"))
            }
            return .success(RealAXNode(unsafeDowncast(value, to: AXUIElement.self)))
        case .failure(let failure): return .failure(failure)
        }
    }

    private func elements(_ attribute: String) -> Result<[any AXNode], AXFailure> {
        switch copy(attribute) {
        case .success(let value):
            guard let value else { return .success([]) }
            guard CFGetTypeID(value) == CFArrayGetTypeID() else {
                return .failure(.failed("the element list is not a list"))
            }
            let array = unsafeDowncast(value, to: CFArray.self)
            var nodes: [any AXNode] = []
            nodes.reserveCapacity(CFArrayGetCount(array))
            for index in 0..<CFArrayGetCount(array) {
                guard let raw = CFArrayGetValueAtIndex(array, index) else { continue }
                let object = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
                nodes.append(RealAXNode(unsafeDowncast(object, to: AXUIElement.self)))
            }
            return .success(nodes)
        case .failure(let failure): return .failure(failure)
        }
    }

    func copy(_ attribute: String) -> Result<CFTypeRef?, AXFailure> {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        switch error {
        case .success: return .success(value)
        case .apiDisabled: return .failure(.permissionDenied)
        case .invalidUIElement: return .failure(.invalidElement)
        case .attributeUnsupported, .noValue: return .success(nil)
        default: return .failure(.failed("accessibility error \(error.rawValue)"))
        }
    }

    private static func text(_ value: CFTypeRef) -> String? {
        if CFGetTypeID(value) == CFStringGetTypeID() {
            return unsafeDowncast(value, to: CFString.self) as String
        }
        if CFGetTypeID(value) == CFNumberGetTypeID() {
            let number = unsafeDowncast(value, to: CFNumber.self)
            var double = 0.0
            if CFNumberGetValue(number, .float64Type, &double), double == double.rounded(),
                Int64(exactly: double) != nil
            {
                return String(Int64(double))
            }
            return (number as NSNumber).stringValue
        }
        return nil
    }

    private static func flag(_ value: CFTypeRef) -> Bool? {
        guard CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
        return (unsafeDowncast(value, to: CFNumber.self) as NSNumber).boolValue
    }
}
