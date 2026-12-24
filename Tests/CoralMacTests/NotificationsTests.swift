import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

private final class FakeCenter: NotificationCenterDriving {
    struct State: Sendable {
        var authorization: CenterAuthorization = .authorized
        var insideAppBundle = true
        var submitted: [(title: String, body: String)] = []
        var authorizationCalls = 0
        var authorizationRequests = 0
        var requestResult = true
        var hangSubmit = false
        var hangRequest = false
        var submitError: String?
    }

    let state = Locked(State())

    var insideAppBundle: Bool { state.value.insideAppBundle }

    func authorization() async -> CenterAuthorization {
        state.update { $0.authorizationCalls += 1 }
        return state.value.authorization
    }

    func requestAuthorization() async throws -> Bool {
        state.update { $0.authorizationRequests += 1 }
        if state.value.hangRequest { try await Task.sleep(for: .seconds(600)) }
        return state.value.requestResult
    }

    func submit(title: String, body: String) async throws {
        if state.value.hangSubmit { try await Task.sleep(for: .seconds(600)) }
        if let message = state.value.submitError { throw NotificationError(message) }
        state.update { $0.submitted.append((title, body)) }
    }
}

private func rule(host: String) -> LuLuRule {
    LuLuRule(uuid: "u", key: "k", path: "/p", name: "n", host: host, port: "443", action: .allow)
}

@MainActor
@Suite struct NotificationsTests {
    private func notifier(
        _ center: FakeCenter, clock: FakeClock, postTimeout: Duration = .seconds(5)
    ) -> SystemNotifier {
        SystemNotifier(
            center: center, clock: clock, postTimeout: postTimeout, authorizationTimeout: .seconds(120))
    }

    @Test("Status comes from the center, or is unavailable outside the app")
    func status() async {
        let clock = FakeClock()
        let center = FakeCenter()
        let notifier = notifier(center, clock: clock)
        for (authorization, expected) in [
            (CenterAuthorization.notDetermined, NotificationStatus.notDetermined),
            (.denied, .denied),
            (.authorized, .authorized),
            (.provisional, .authorized),
            (.other, .unavailable),
        ] {
            center.state.update { $0.authorization = authorization }
            #expect(await notifier.status() == expected)
        }
        center.state.update {
            $0.insideAppBundle = false
            $0.authorizationCalls = 0
        }
        #expect(await notifier.status() == .unavailable)
        #expect(center.state.value.authorizationCalls == 0)
    }

    @Test("Each notice posts its title and body, cleaned and cut to length")
    func texts() async throws {
        let clock = FakeClock()
        let center = FakeCenter()
        let notifier = notifier(center, clock: clock)
        let longReason = String(repeating: "a\u{1B}[31mb\n", count: 100)
        try await notifier.post(.stopped(longReason))
        try await notifier.post(.permissionLost)
        try await notifier.post(.judgeUnreachable("the judge failed: boom"))
        try await notifier.post(.judgeUnreachable(""))
        try await notifier.post(
            .luluRestarted(newAllowRules: [rule(host: "one.example.com"), rule(host: "*.example.org")]))
        try await notifier.post(.luluRestarted(newAllowRules: []))
        try await notifier.post(.policyRefused("allow[0]: bad host"))

        let submitted = center.state.value.submitted
        #expect(submitted.count == 7)
        #expect(submitted[0].title == "Coral stopped acting")
        #expect(submitted[0].body.unicodeScalars.count == 240)
        #expect(submitted[0].body.hasSuffix("…"))
        #expect(!submitted[0].body.contains("\u{1B}"))
        #expect(!submitted[0].body.contains("\n"))
        #expect(submitted[1].title == "Coral cannot press LuLu alerts")
        #expect(submitted[1].body.contains("coral permission"))
        #expect(submitted[2].title == "Coral cannot reach the judge")
        #expect(submitted[2].body.contains("the judge failed: boom"))
        #expect(submitted[2].body.contains("coral doctor"))
        #expect(submitted[3].body.contains("10 minutes"))
        #expect(submitted[4].title == "LuLu restarted")
        #expect(submitted[4].body.contains("one.example.com"))
        #expect(submitted[4].body.contains("*.example.org"))
        #expect(submitted[5].body.contains("No new allow rules"))
        #expect(submitted[6].title == "Coral refused the policy")
        #expect(submitted[6].body.contains("allow[0]: bad host"))
        #expect(submitted[6].body.contains("Nothing is pressed"))
        #expect(center.state.value.authorizationRequests == 0)
    }

    @Test("Posting submits only when authorized or provisional, and never asks")
    func postingAuthorization() async throws {
        let clock = FakeClock()
        let center = FakeCenter()
        let notifier = notifier(center, clock: clock)
        for authorization in [CenterAuthorization.notDetermined, .denied, .other] {
            center.state.update { $0.authorization = authorization }
            try await notifier.post(.permissionLost)
        }
        center.state.update { $0.insideAppBundle = false }
        try await notifier.post(.permissionLost)
        #expect(center.state.value.submitted.isEmpty)
        #expect(center.state.value.authorizationRequests == 0)

        center.state.update {
            $0.insideAppBundle = true
            $0.authorization = .provisional
        }
        try await notifier.post(.permissionLost)
        #expect(center.state.value.submitted.count == 1)
        #expect(center.state.value.authorizationRequests == 0)
    }

    @Test("Asking happens only through requestAuthorization, inside the app")
    func requesting() async throws {
        let clock = FakeClock()
        let center = FakeCenter()
        let notifier = notifier(center, clock: clock)
        center.state.update { $0.authorization = .notDetermined }
        #expect(try await notifier.requestAuthorization())
        #expect(center.state.value.authorizationRequests == 1)

        center.state.update {
            $0.requestResult = false
            $0.insideAppBundle = false
        }
        await #expect(throws: NotificationError.outsideAppBundle) {
            try await notifier.requestAuthorization()
        }
        #expect(center.state.value.authorizationRequests == 1)
    }

    @Test("A submission error reaches the caller")
    func submitError() async {
        let clock = FakeClock()
        let center = FakeCenter()
        center.state.update { $0.submitError = "center gone" }
        let notifier = notifier(center, clock: clock)
        await #expect(throws: NotificationError("center gone")) {
            try await notifier.post(.permissionLost)
        }
    }

    @Test("A hanging submission times out on the clock and does not block the caller")
    func hangingSubmit() async {
        let clock = FakeClock()
        let center = FakeCenter()
        center.state.update { $0.hangSubmit = true }
        let notifier = notifier(center, clock: clock)
        let post = Task { try await notifier.post(.permissionLost) }
        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(5))
        await #expect(throws: NotificationError.timedOut) {
            try await post.value
        }
        #expect(center.state.value.submitted.isEmpty)
    }

    @Test("A hanging authorization request times out")
    func hangingRequest() async {
        let clock = FakeClock()
        let center = FakeCenter()
        center.state.update { $0.hangRequest = true }
        let notifier = notifier(center, clock: clock)
        let request = Task { try await notifier.requestAuthorization() }
        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(120))
        await #expect(throws: NotificationError.timedOut) {
            try await request.value
        }
    }
}
