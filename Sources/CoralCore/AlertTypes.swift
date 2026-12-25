/// One alert window of one verified LuLu process. The number is unique within one listener run and is
/// never given to another window.
public struct WindowToken: Hashable, Sendable {
    public var lulu: ProcessIdentity
    public var number: UInt64

    public init(lulu: ProcessIdentity, number: UInt64) {
        self.lulu = lulu
        self.number = number
    }
}

/// What stays of an alert that was pressed in this run. In its window only another process id or another
/// LuLu time stamp makes a new alert: where just the shown text changed, it is the pressed one.
public struct PressedKey: Hashable, Sendable {
    public var window: WindowToken
    public var pid: Int32
    public var timeStamp: String

    public init(_ snapshot: AlertSnapshot) {
        window = snapshot.id.window
        pid = snapshot.pid
        timeStamp = snapshot.timeStamp
    }
}

/// One alert. The same window with another fingerprint is another alert.
public struct AlertID: Hashable, Sendable {
    public var window: WindowToken
    /// Empty while the details are closed. Opening them completes this alert; it does not replace it.
    public var fingerprint: String

    public init(window: WindowToken, fingerprint: String) {
        self.window = window
        self.fingerprint = fingerprint
    }

    public static func collapsed(_ window: WindowToken) -> AlertID {
        AlertID(window: window, fingerprint: "")
    }

    /// Covers what says which connection is asked about; not scope, duration or reverse DNS.
    public static func fingerprint(pid: Int32, path: String, endpoint: Endpoint, timeStamp: String) -> String
    {
        Fingerprint.of(fields: [
            String(pid), path, endpoint.address ?? "", String(endpoint.port), endpoint.shown, timeStamp,
        ])
    }
}

/// The scope the alert's menu shows.
public enum RuleScope: Hashable, Sendable {
    case process, processAndChildren, remoteEndpoint
}

/// The duration the alert shows selected.
public enum ShownDuration: Hashable, Sendable {
    case always, processLifetime, once
    /// nil for an empty field.
    case expires(hours: Int?, minutes: Int?)
}

/// A control a press may need.
public enum AlertControl: Hashable, Sendable {
    case allow, block, scope, always, once, expires
}

/// A completely read alert. All texts come from strangers.
public struct AlertSnapshot: Hashable, Sendable {
    public var id: AlertID
    public var pid: Int32
    /// Shown by LuLu; proves nothing about the program.
    public var name: String
    public var path: String
    public var args: String
    public var timeStamp: String
    public var endpoint: Endpoint
    public var scope: RuleScope
    public var duration: ShownDuration
    /// The controls this reading showed disabled.
    public var disabled: Set<AlertControl>

    public init(
        id: AlertID, pid: Int32, name: String, path: String, args: String, timeStamp: String,
        endpoint: Endpoint, scope: RuleScope, duration: ShownDuration, disabled: Set<AlertControl> = []
    ) {
        self.id = id
        self.pid = pid
        self.name = name
        self.path = path
        self.args = args
        self.timeStamp = timeStamp
        self.endpoint = endpoint
        self.scope = scope
        self.duration = duration
        self.disabled = disabled
    }
}

public enum WindowReading: Hashable, Sendable {
    case full(AlertSnapshot)
    /// Details closed: only the name and endpoint can be read.
    case collapsed(WindowToken, name: String, endpoint: String)
    /// Says nothing about whether the alert is still open.
    case unreadable(WindowToken, String)

    public var window: WindowToken {
        switch self {
        case .full(let snapshot): snapshot.id.window
        case .collapsed(let window, _, _), .unreadable(let window, _): window
        }
    }
}

public enum WindowRead: Hashable, Sendable {
    case reading(WindowReading)
    /// The element reports itself invalid.
    case invalid
}

/// The alert windows of a verified LuLu at one moment.
public struct WindowList: Hashable, Sendable {
    public var lulu: ProcessIdentity
    public var windows: [WindowToken]
    /// Every window is listed: only then does a missing window count towards "gone".
    public var complete: Bool
    /// `CGWindowListCopyWindowInfo` shows a window that could be an alert.
    public var alertOnScreen: Bool
    /// `MonotonicClock.uptimeTicks` when the list was taken.
    public var listedAt: UInt64

    public init(
        lulu: ProcessIdentity, windows: [WindowToken], complete: Bool, alertOnScreen: Bool, listedAt: UInt64
    ) {
        self.lulu = lulu
        self.windows = windows
        self.complete = complete
        self.alertOnScreen = alertOnScreen
        self.listedAt = listedAt
    }
}

/// Why there is no window list. None of these says that an alert is gone.
public enum WindowsUnavailable: Error, Hashable, Sendable {
    case noLuLu
    case untrustedLuLu(String)
    case noPermission
    case unreadable(String)
}

/// The owner is using the alert or the mouse.
public enum OwnerActivity: Hashable, Sendable {
    /// More than 2 pixels inside the alert within 1.5 seconds.
    case pointerMoved
    /// Any mouse button anywhere within 1.5 seconds.
    case buttonPressed
    /// Keyboard focus on anything in the alert but Allow.
    case focusInAlert
}

/// The result of changing something in a window.
public enum ControlResult: Hashable, Sendable {
    case done
    case held(OwnerActivity)
    /// The control is missing, disabled, not unique or did not take the value.
    case refused(String)
    /// The window, its fingerprint or its controls differ from the bound reading, or the element is invalid.
    case changed(String)
    /// The scope menu could not be closed. Coral stops.
    case menuStuck
}

public enum PressAttempt: Hashable, Sendable {
    /// `AXPress` was called. An error from it proves nothing either way.
    case performed(error: String?)
    case notPerformed(String)
    case held(OwnerActivity)
    case changed(String)
}
