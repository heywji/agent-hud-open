import Foundation
import XCTest
@testable import AgentHUDCore

final class KimiSignInFileTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var now: Date { Self.now }

    /// A home holding an expired sign-in as the Kimi CLI writes it.
    private func home(access: String = "access-0", refresh: String = "refresh-0", expiresAt: Double = 1) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: signIn(home).deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(home, access: access, refresh: refresh, expiresAt: expiresAt)
        return home
    }
    private func signIn(_ home: URL) -> URL { home.appendingPathComponent(".kimi-code/credentials/kimi-code.json") }
    private func lock(_ home: URL) -> URL { home.appendingPathComponent(".kimi-code/oauth/kimi-code.lock") }
    private func write(_ home: URL, access: String, refresh: String, expiresAt: Double) throws {
        try Data(#"{"access_token":"\#(access)","refresh_token":"\#(refresh)","expires_at":\#(expiresAt),"scope":"kimi-code","token_type":"Bearer","expires_in":900,"later_field":"kept"}"#.utf8)
            .write(to: signIn(home))
    }
    private func stored(_ home: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: signIn(home))) as? [String: Any])
    }
    private func credentials(_ home: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: signIn(home).deletingLastPathComponent().path)) ?? []).sorted()
    }

    func testRenewalIsSavedAsTheCLISavesIt() async throws {
        let home = try home(), server = Server()
        let fresh = try await KimiSignInFile(url: signIn(home)).renew(known: "refresh-0", held: "refresh-0", now: now) {
            try await server.renew($0, now: Self.now)
        }
        XCTAssertEqual(fresh.origin, .saved)
        let file = try stored(home)
        XCTAssertEqual(file["access_token"] as? String, "access-1")
        XCTAssertEqual(file["refresh_token"] as? String, "refresh-1")
        XCTAssertEqual(file["expires_at"] as? Int, 1_800_000_900)
        XCTAssertEqual(file["expires_in"] as? Int, 900)
        XCTAssertEqual(file["scope"] as? String, "kimi-code", "kept where the answer names none")
        XCTAssertEqual(file["later_field"] as? String, "kept", "a newer CLI's field survives")
        let mode = try FileManager.default.attributesOfItem(atPath: signIn(home).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(credentials(home), ["kimi-code.json"], "no draft is left")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock(home).path))
    }

    /// The app and the bridge find the same token expired: one asks Kimi, the other takes what it saved.
    func testConcurrentRenewalsSpendTheRefreshTokenOnce() async throws {
        let home = try home(), server = Server(delay: .milliseconds(300)), file = KimiSignInFile(url: signIn(home)), now = now
        let renewals = try await withThrowingTaskGroup(of: OpenAgentQuotaClient.Renewal.self) { group in
            for _ in 0..<4 {
                group.addTask { try await file.renew(known: "refresh-0", held: "refresh-0", now: now) { try await server.renew($0, now: now) } }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        let used = await server.used
        XCTAssertEqual(used, ["refresh-0"])
        XCTAssertEqual(Set(renewals.map(\.token)), ["access-1"])
        XCTAssertEqual(renewals.filter { $0.origin == .saved }.count, 1)
        XCTAssertEqual(renewals.filter { $0.origin == .replaced }.count, 3)
    }

    func testTheFilesTokenIsRenewedOverTheOneDiscovered() async throws {
        let home = try home(refresh: "refresh-cli"), server = Server()
        let fresh = try await KimiSignInFile(url: signIn(home)).renew(known: "refresh-0", held: "refresh-0", now: now) {
            try await server.renew($0, now: Self.now)
        }
        let used = await server.used
        XCTAssertEqual(used, ["refresh-cli"])
        XCTAssertEqual(fresh.origin, .replaced, "it may be another account's")
    }

    func testARefusedOrFailedRenewalLeavesTheFileAlone() async throws {
        for failure: Error in [ProviderHTTPError(status: 400, code: "invalid_grant"), URLError(.timedOut)] {
            let home = try home(), before = try Data(contentsOf: signIn(home))
            do {
                _ = try await KimiSignInFile(url: signIn(home)).renew(known: "refresh-0", held: "refresh-0", now: now) { _ in throw failure }
                XCTFail("the failure is passed on")
            } catch { XCTAssertEqual(OpenAgentQuotaClient.isSignedOut(error), failure is ProviderHTTPError) }
            XCTAssertEqual(try Data(contentsOf: signIn(home)), before)
            XCTAssertEqual(credentials(home), ["kimi-code.json"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: lock(home).path))
        }
    }

    func testNothingIsRenewedThatCannotBeSavedOrWasSignedOut() async throws {
        let server = Server(), sealed = try home(), folder = signIn(sealed).deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        let signedOut = try home(access: "", refresh: "", expiresAt: 0)
        for (home, refused) in [(sealed, false), (signedOut, true)] {
            do {
                _ = try await KimiSignInFile(url: signIn(home)).renew(known: "refresh-0", held: "refresh-0", now: now) {
                    try await server.renew($0, now: Self.now)
                }
                XCTFail("nothing to renew or nowhere to keep it")
            } catch { XCTAssertEqual(OpenAgentQuotaClient.isSignedOut(error), refused) }
        }
        let used = await server.used
        XCTAssertEqual(used, [])
    }

    func testAHeldLockIsWaitedForAndAnAbandonedOneTaken() async throws {
        let home = try home(), path = lock(home)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        var held = KimiSignInLock(directory: path)
        held.patience = 0.3
        do { try await held.withLock { XCTFail("another holds it") } } catch { XCTAssertTrue(error is KimiSignInLock.Busy) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path), "another's lock is left alone")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-6)], ofItemAtPath: path.path)
        let ran = try await held.withLock { true }
        XCTAssertTrue(ran)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    /// The quota survives the HUD's restarts: each renewal is in the file, so the next process goes on from it. The
    /// server refuses every refresh token but its latest, as Kimi does in time.
    func testTheSignInOutlivesTheProcess() async throws {
        let home = try home(access: "access-0", expiresAt: 1_800_000_900), server = Server(strict: true), clock = Clock(now)
        let cache = home.appendingPathComponent("identities.json")
        func provider() -> RetainedUsageProvider {
            let client = OpenAgentQuotaClient(http: ProviderHTTP(send: { try await server.answer($0, now: clock.now) }))
            return RetainedUsageProvider(provider: OpenAgentUsageProvider(
                credentials: { OpenAgentCredentials.discover(home: home, environment: [:], now: clock.now) }, sessions: { _ in .init() },
                fetchQuota: { try await client.fetch($0, now: $1) }, history: QuotaHistoryStore(),
                identify: { try await client.identify($0) }, clock: { clock.now }, identityCacheURL: cache,
                renew: { try await client.renewInFile($0, refreshToken: $1, now: $2) }))
        }
        var running = provider()
        let first = try await running.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(first.snapshots.count, 2)
        for restart in [false, true, false, true] {
            clock.advance(restart ? 36_000 : 900)
            if restart { running = provider() }
            let report = try await running.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
            XCTAssertTrue(report.snapshots.allSatisfy { $0.updatedAt == clock.now })
            XCTAssertEqual(report.snapshots.count, 2)
            XCTAssertEqual(report.discoveredAgents.map(\.id), first.discoveredAgents.map(\.id))
            XCTAssertNil(report.sourceNotices["Kimi"])
            // Discovery now reads the renewed token as the CLI's own, under the account already known.
            clock.advance(60)
            let next = try await running.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
            XCTAssertEqual(next.discoveredAgents.map(\.id), first.discoveredAgents.map(\.id))
        }
        let used = await server.used, profiles = await server.profiles
        XCTAssertEqual(used, ["refresh-0", "refresh-1", "refresh-2", "refresh-3"])
        XCTAssertEqual(profiles, 1, "a token Kimi gave for a known one needs no second look at whose it is")
        let saved = try String(contentsOf: cache, encoding: .utf8)
        XCTAssertFalse(saved.contains("access-") || saved.contains("refresh-"))
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    private actor Server {
        let delay: Duration, strict: Bool
        /// The refresh token each renewal was asked with.
        var used: [String] = []
        var profiles = 0
        init(delay: Duration = .zero, strict: Bool = false) { self.delay = delay; self.strict = strict }
        func renew(_ refresh: String, now: Date) async throws -> OpenAgentQuotaClient.Renewal {
            if strict, refresh != "refresh-\(used.count)" { throw ProviderHTTPError(status: 400, code: "invalid_grant") }
            used.append(refresh)
            let count = used.count
            try await Task.sleep(for: delay)
            return .init(token: "access-\(count)", refreshToken: "refresh-\(count)", expiresAt: now.addingTimeInterval(900)) // notsecret: test placeholders
        }
        func answer(_ request: URLRequest, now: Date) async throws -> Data {
            switch request.url?.lastPathComponent {
            case "token":
                let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                let fresh = try await renew(String(form.split(separator: "=").last ?? ""), now: now)
                return Data(#"{"access_token":"\#(fresh.token)","refresh_token":"\#(fresh.refreshToken ?? "")","expires_in":900,"scope":"kimi-code","token_type":"Bearer"}"#.utf8)
            case "me":
                profiles += 1
                return Data(#"{"user_id":"fixture-account","region":"REGION_CN"}"#.utf8)
            default:
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer access-\(used.count)" else { throw ProviderHTTPError(status: 401) }
                return Data(#"{"usage":{"limit":"100","used":"10","resetTime":"2027-01-21T00:00:00Z"},"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"100","used":"20"}}]}"#.utf8)
            }
        }
    }
}
