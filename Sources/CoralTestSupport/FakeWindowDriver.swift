import CoralCore

public final class FakeWindowDriver: WindowDriver, Sendable {
    public enum Call: Hashable, Sendable {
        case permission, list, read, unchanged, activity, openDetails, selectScope, setDuration, putBack,
            press
    }

    public struct State: Sendable {
        public var lulu = ProcessIdentity(pid: 100, startSeconds: 1, startMicroseconds: 0)
        /// In list order. A window without a reading here is invalid.
        public var windows: [WindowReading] = []
        public var unavailable: WindowsUnavailable?
        public var complete = true
        /// nil: as long as `windows` is not empty.
        public var alertOnScreen: Bool?
        public var permitted = true
        public var luluUnchanged = true
        public var activity: OwnerActivity?
        /// The result of the control methods when no fault is set.
        public var control = ControlResult.done
        public var closesOnPress = true
        /// Every change asked for, in order.
        public var changes: [Change] = []
    }

    public enum Change: Hashable, Sendable {
        case requestPermission
        case openDetails(WindowToken)
        case selectRemoteEndpoint(WindowToken)
        case setDuration(RuleDuration, WindowToken)
        case putBack(ShownDuration, WindowToken)
        case press(RuleAction, WindowToken)
    }

    public let faults: Faults<Call>
    public let state = Locked(State())
    private let clock: FakeClock

    public init(clock: FakeClock) {
        self.clock = clock
        faults = Faults(clock: clock)
    }

    public func isPermitted() -> Bool { faults.enterBlocking(.permission) == nil && state.value.permitted }

    public func requestPermission() { state.update { $0.changes.append(.requestPermission) } }

    public func list() -> Result<WindowList, WindowsUnavailable> {
        if let message = faults.enterBlocking(.list) { return .failure(.unreadable(message)) }
        let state = state.value
        if let unavailable = state.unavailable { return .failure(unavailable) }
        return .success(
            WindowList(
                lulu: state.lulu, windows: state.windows.map(\.window), complete: state.complete,
                alertOnScreen: state.alertOnScreen ?? !state.windows.isEmpty, listedAt: clock.uptimeTicks))
    }

    public func read(_ window: WindowToken) -> WindowRead {
        if let message = faults.enterBlocking(.read) { return .reading(.unreadable(window, message)) }
        return state.value.windows.first { $0.window == window }.map(WindowRead.reading) ?? .invalid
    }

    public func isUnchanged(lulu: ProcessIdentity) -> Bool {
        faults.enterBlocking(.unchanged) == nil && state.value.luluUnchanged && state.value.lulu == lulu
    }

    /// A fault reads as a busy owner.
    public func ownerActivity(_ window: WindowToken) -> OwnerActivity? {
        faults.enterBlocking(.activity) == nil ? state.value.activity : .buttonPressed
    }

    public func openDetails(_ window: WindowToken) -> ControlResult {
        change(.openDetails, .openDetails(window))
    }

    public func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
        change(.selectScope, .selectRemoteEndpoint(window))
    }

    public func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult {
        change(.setDuration, .setDuration(duration, window))
    }

    public func putBack(
        _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
    ) -> ControlResult {
        change(.putBack, .putBack(original, window))
    }

    /// A fault is an `AXPress` error after the press was sent; whether it landed is `closesOnPress`.
    public func press(
        _ action: RuleAction, in window: WindowToken, unless refusal: () -> String?
    ) -> PressAttempt {
        let error = faults.enterBlocking(.press)
        if let why = refusal() { return .changed(why) }
        state.update {
            $0.changes.append(.press(action, window))
            if $0.closesOnPress { $0.windows.removeAll { $0.window == window } }
        }
        return .performed(error: error)
    }

    private func change(_ call: Call, _ change: Change) -> ControlResult {
        if let message = faults.enterBlocking(call) { return .refused(message) }
        return state.update {
            $0.changes.append(change)
            return $0.control
        }
    }
}
