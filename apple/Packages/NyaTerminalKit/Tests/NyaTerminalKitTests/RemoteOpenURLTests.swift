import Foundation
@testable import NyaApp
@testable import NyaCore
@testable import NyaTerminalUI
import XCTest

final class RemoteOpenURLTests: XCTestCase {
    func testParseAcceptsValidHTTPAndHTTPSAndFormatsDisplayHost() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let r1 = try XCTUnwrap(
            RemoteOpenURLRequest.parse("  HTTPS://GitHub.COM/openai/codex?tab=1#top  ", now: now)
        )
        XCTAssertEqual(r1.rawURL, "https://GitHub.COM/openai/codex?tab=1#top")
        XCTAssertEqual(r1.displayHost, "github.com")
        XCTAssertEqual(r1.expiresAt, now.addingTimeInterval(60))

        // Default ports are omitted from displayHost; non-default ports are preserved.
        let r2 = try XCTUnwrap(
            RemoteOpenURLRequest.parse("https://example.com:443/docs", now: now)
        )
        XCTAssertEqual(r2.displayHost, "example.com")

        let r3 = try XCTUnwrap(
            RemoteOpenURLRequest.parse("http://localhost:8080/oauth/callback", now: now)
        )
        XCTAssertEqual(r3.displayHost, "localhost:8080")

        let r4 = try XCTUnwrap(
            RemoteOpenURLRequest.parse("http://[::1]:3000/auth", now: now)
        )
        XCTAssertEqual(r4.displayHost, "[::1]:3000")
    }

    func testParseRejectsDangerousSchemesSpoofedAuthorityAndOversizedURLs() {
        let badInputs = [
            "",
            "   ",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "mailto:user@example.com",
            "ssh://root@1.2.3.4",
            "raycast://extensions/run",
            "vscode://file/etc/passwd",
            "https://github.com@evil.com/login",
            "https://user:pass@evil.com/login",
            "https://evil.com\\@github.com",
            "https://example.com/has space",
            "https://example.com/has\nnewline",
            "https://example.com/has\u{0007}bell",
            "https://",
            "https://.example.com",
            "https://example..com",
            "https://example.com:0/path",
            "https://example.com:70000/path",
            "https://example.com/" + String(repeating: "a", count: RemoteOpenURLRequest.maxURLBytes),
            "https://example.com/\u{202E}gpj.exe",
            "https://example.com/\u{200B}hidden",
            "https://example.com/\u{FEFF}bom",
            "https://аррӏе.com/login",
            "https://[not-an-ipv6]/auth",
        ]
        for raw in badInputs {
            XCTAssertNil(
                RemoteOpenURLRequest.parse(raw),
                "expected remote URL to be rejected: \(raw)"
            )
        }

        // Valid ASCII Punycode hostname is accepted cleanly.
        let puny = RemoteOpenURLRequest.parse("https://xn--80ak6aa92e.com/login")
        XCTAssertEqual(puny?.displayHost, "xn--80ak6aa92e.com")
    }

    @MainActor
    func testSettingsApproveURLSameOriginValidation() {
        // Matching origins with wss->https and ws->http normalization + default port equivalence.
        XCTAssertNotNil(SettingsWindowView.validatedSameOriginApproveURL(
            "https://relay.example.com/enroll?code=ABC",
            relayURL: "wss://relay.example.com"
        ))
        XCTAssertNotNil(SettingsWindowView.validatedSameOriginApproveURL(
            "https://relay.example.com:443/enroll",
            relayURL: "https://relay.example.com"
        ))
        XCTAssertNotNil(SettingsWindowView.validatedSameOriginApproveURL(
            "http://127.0.0.1:8080/enroll",
            relayURL: "ws://127.0.0.1:8080/ws"
        ))

        // Cross-origin, scheme downgrade, port mismatch, userinfo, and non-HTTP schemes rejected.
        XCTAssertNil(SettingsWindowView.validatedSameOriginApproveURL(
            "https://evil.example.com/enroll",
            relayURL: "https://relay.example.com"
        ))
        XCTAssertNil(SettingsWindowView.validatedSameOriginApproveURL(
            "http://relay.example.com/enroll",
            relayURL: "https://relay.example.com"
        ))
        XCTAssertNil(SettingsWindowView.validatedSameOriginApproveURL(
            "https://relay.example.com:8443/enroll",
            relayURL: "https://relay.example.com"
        ))
        XCTAssertNil(SettingsWindowView.validatedSameOriginApproveURL(
            "https://relay.example.com@evil.com/enroll",
            relayURL: "https://relay.example.com"
        ))
        XCTAssertNil(SettingsWindowView.validatedSameOriginApproveURL(
            "file:///etc/passwd",
            relayURL: "https://relay.example.com"
        ))
    }

    func testQueueFIFOEnforcesDedupeCapAndExpiration() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var q = RemoteOpenURLQueue()

        // Invalid URL is ignored.
        XCTAssertNil(q.enqueue("file:///etc/passwd", now: t0))
        XCTAssertNil(q.current)
        XCTAssertEqual(q.pendingCount, 0)

        // Enqueue 3 distinct URLs (maxPendingCount == 3).
        let u1 = q.enqueue("https://a.example.com/1", now: t0, ttl: 60)
        let u2 = q.enqueue("https://b.example.com/2", now: t0.addingTimeInterval(5), ttl: 60)
        let u3 = q.enqueue("https://c.example.com/3", now: t0.addingTimeInterval(10), ttl: 60)
        XCTAssertNotNil(u1)
        XCTAssertNotNil(u2)
        XCTAssertNotNil(u3)
        XCTAssertEqual(q.pendingCount, 3)
        XCTAssertEqual(q.current?.rawURL, "https://a.example.com/1")

        // Duplicate URLs (matching current or queued) are ignored.
        XCTAssertNil(q.enqueue("https://a.example.com/1", now: t0.addingTimeInterval(11), ttl: 60))
        XCTAssertNil(q.enqueue("https://b.example.com/2", now: t0.addingTimeInterval(11), ttl: 60))

        // 4th distinct URL while at cap is rejected without evicting existing entries.
        XCTAssertNil(q.enqueue("https://d.example.com/4", now: t0.addingTimeInterval(12), ttl: 60))
        XCTAssertEqual(q.pendingCount, 3)
        XCTAssertEqual(q.current?.rawURL, "https://a.example.com/1")

        // Dismiss advances FIFO to b.
        q.dismissCurrent(now: t0.addingTimeInterval(15))
        XCTAssertEqual(q.current?.rawURL, "https://b.example.com/2")
        XCTAssertEqual(q.pendingCount, 2)

        // At t0 + 66s, b (expires at t0 + 65s) has expired, while c (expires at t0 + 70s) is still live!
        let consumed = q.consumeCurrent(now: t0.addingTimeInterval(66))
        XCTAssertEqual(consumed?.rawURL, "https://c.example.com/3")
        XCTAssertNil(q.current)
        XCTAssertEqual(q.pendingCount, 0)

        // Enqueue and verify clearAll resets cleanly.
        _ = q.enqueue("https://e.example.com/5", now: t0.addingTimeInterval(70), ttl: 60)
        XCTAssertEqual(q.pendingCount, 1)
        q.clearAll()
        XCTAssertNil(q.current)
        XCTAssertEqual(q.pendingCount, 0)
    }

    @MainActor
    func testSessionGatingRespectsPreferenceActiveStateAndDetach() {
        let store = FleetStore()
        let prevPolicy = store.preferences.remoteOpenURL
        defer { store.preferences.remoteOpenURL = prevPolicy }

        store.preferences.remoteOpenURL = .ask
        let session = GhosttyWindowSession(store: store, nodeId: "node-1", windowId: "win-1")
        defer { session.detach() }

        // Inactive window must drop remote open-URL requests silently.
        session.setActiveInUI(false)
        session.enqueueRemoteOpenURL("https://github.com/openai/codex")
        XCTAssertNil(session.pendingOpenURLRequest)

        // Active window with `.deny` policy must drop requests silently.
        session.setActiveInUI(true)
        store.preferences.remoteOpenURL = .deny
        session.enqueueRemoteOpenURL("https://github.com/openai/codex")
        XCTAssertNil(session.pendingOpenURLRequest)

        // Active window with `.ask` policy queues validated HTTPS request for confirmation.
        store.preferences.remoteOpenURL = .ask
        session.enqueueRemoteOpenURL("https://github.com/openai/codex")
        XCTAssertEqual(session.pendingOpenURLRequest?.displayHost, "github.com")
        XCTAssertEqual(session.pendingOpenURLRequest?.rawURL, "https://github.com/openai/codex")

        // Dismiss clears current request cleanly.
        session.resolveOpenURLRequest(action: .dismiss)
        XCTAssertNil(session.pendingOpenURLRequest)

        // Detach clears any pending requests.
        session.enqueueRemoteOpenURL("https://example.com/auth")
        XCTAssertNotNil(session.pendingOpenURLRequest)
        session.detach()
        XCTAssertNil(session.pendingOpenURLRequest)
    }
}
