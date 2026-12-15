import Foundation
import XCTest
@testable import AgentHUDCore

final class KimiQuotaIdentityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    // Redacted shape of the live OAuth /me response: domain is omitted.
    private static let profile = #"{"user_id":"fixture-account","region":"REGION_CN"}"#
    private static let usage = #"{"usage":{"limit":"100","used":"10","resetTime":"2027-01-21T00:00:00Z"},"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"100","used":"20"}}],"membership":{"level":"Allegretto"}}"#

    private func credential(_ key: String, client: String = "Kimi", expiresAt: Date? = nil) -> OpenAgentCredential {
        OpenAgentCredentials.credential(.kimi, token: key, client: client, expiresAt: expiresAt)
    }
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }
    private func provider(_ input: Inputs, _ server: Server, identityCache: URL? = nil, notices: [String: String] = [:],
                          renewer: Renewer? = nil) -> OpenAgentUsageProvider {
        let client = OpenAgentQuotaClient(http: ProviderHTTP(send: { try await server.send($0) }))
        var renew: (@Sendable (OpenAgentCredential, String, Date) async throws -> OpenAgentQuotaClient.Renewal)?
        if let renewer { renew = { try await renewer.renew($0, refreshToken: $1, now: $2) } }
        return OpenAgentUsageProvider(credentials: { input.credentials }, sessions: { _ in .init(notices: notices) },
            fetchQuota: { try await client.fetch($0, now: $1) }, history: QuotaHistoryStore(),
            identify: { try await client.identify($0) }, clock: { input.now }, identityCacheURL: identityCache, renew: renew)
    }
    /// The CLI's sign-in file as discovery reads it once its access token has expired.
    private func dormant(_ token: String, refresh: String) -> OpenAgentCredential {
        var value = credential(token, expiresAt: now.addingTimeInterval(-1))
        value.dormant = true
        value.refreshToken = refresh
        return value
    }

    func testDifferentKeysWithSameOfficialIdentityFetchOnlyTwoWindowsOnce() async throws {
        L10n.setLanguage(.en)
        defer { L10n.setLanguage(.system) }
        let input = Inputs(now: now, credentials: [credential("first-key"), credential("second-key", client: "Pi")])
        let server = Server()
        let report = try await provider(input, server).fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(report.snapshots.count, 2)
        // A window is named by its period and plan, and its pool names the account.
        XCTAssertEqual(report.discoveredAgents.map(\.name), ["Weekly quota · Allegretto", "5-hour quota · Allegretto"])
        XCTAssertEqual(report.discoveredAgents.map(\.shortName), ["Weekly", "5h"])
        let pool = try XCTUnwrap(report.discoveredAgents.first?.billingPool)
        XCTAssertEqual(report.accounts?["Kimi"]?.map(\.displayName), [pool.label])
        XCTAssertTrue(pool.label.hasPrefix("CN · PLAN · Account "), pool.label)
        XCTAssertEqual(Set(report.snapshots.compactMap(\.windowDuration)), [604800, 18000])
        XCTAssertEqual(report.activeQuotaPoolIDs?["Kimi"]?.count, 1)
        XCTAssertTrue(report.discoveredAgents.allSatisfy { $0.source == "Kimi, Pi" && $0.billingPool?.evidence == .account })
        let requests = await server.requests
        XCTAssertEqual(requests.filter { $0 == "me" }.count, 2)
        XCTAssertEqual(requests.filter { $0 == "usages" }.count, 1)
    }

    func testEachIdentityFieldAndDeploymentSeparatesAccounts() async throws {
        func identify(_ profile: String, service: OpenAgentCredential.Service = .kimi) async throws -> BillingPool {
            let client = OpenAgentQuotaClient(http: ProviderHTTP(send: { _ in Data(profile.utf8) }))
            return try await client.identify(OpenAgentCredentials.credential(service, token: "fixture-key", client: "Kimi")).pool
        }
        let canonical = try await identify(Self.profile)
        for profile in [#"{"user_id":"fixture-account","domain":0,"region":"REGION_CN"}"#,
                        #"{"user_id":"fixture-account","domain":"0","region":"REGION_CN"}"#,
                        #"{"user_id":"fixture-account","domain":null,"region":"REGION_CN"}"#] {
            let defaultDomain = try await identify(profile)
            XCTAssertEqual(canonical, defaultDomain)
        }
        for profile in [
            #"{"user_id":"other-account","domain":0,"region":"REGION_CN"}"#,
            #"{"user_id":"fixture-account","domain":1,"region":"REGION_CN"}"#,
            #"{"user_id":"fixture-account","domain":0,"region":"REGION_GLOBAL"}"#,
        ] {
            let other = try await identify(profile)
            XCTAssertNotEqual(canonical.id, other.id)
        }
        let global = try await identify(Self.profile, service: .kimiGlobal)
        XCTAssertNotEqual(canonical.id, global.id)
        for profile in [#"{"user_id":"fixture-account","domain":0}"#,
                        #"{"user_id":"","domain":1,"region":"REGION_CN"}"#,
                        #"{"user_id":"fixture-account","domain":1.5,"region":"REGION_CN"}"#,
                        #"{"user_id":"fixture-account","domain":"invalid","region":"REGION_CN"}"#] {
            do { _ = try await identify(profile); XCTFail("Incomplete identities must not merge") }
            catch { XCTAssertEqual(error.localizedDescription, ProviderFailure.format.localizedDescription) }
        }
    }

    @MainActor
    func testFailedIdentityStaysSeparateThenPromotionRemovesCredentialRows() async throws {
        let input = Inputs(now: now, credentials: [credential("first-key"), credential("second-key", client: "Pi")])
        let server = Server()
        await server.rejectProfile("second-key")
        let retained = RetainedUsageProvider(provider: provider(input, server))
        let first = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(first.snapshots.count, 4) // Identical quota values are not identity proof.
        XCTAssertNotNil(first.sourceNotices["Kimi"])
        XCTAssertEqual(first.accounts?["Kimi"]?.compactMap(\.readingIssue?.kind), [.unverified],
                       "a reading whose account could not be confirmed is unverified")
        XCTAssertEqual(Set(first.discoveredAgents.compactMap { $0.billingPool?.evidence }), [.account, .credential])
        let suite = "KimiQuotaIdentityTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, defaultAgents: [])
        settings.mergeDiscovered(first.discoveredAgents, activeQuotaPoolIDs: first.activeQuotaPoolIDs)
        XCTAssertEqual(settings.agents.count, 4)
        await server.allowProfiles()
        input.advance(121)
        let second = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        settings.mergeDiscovered(second.discoveredAgents, activeQuotaPoolIDs: second.activeQuotaPoolIDs)
        XCTAssertEqual(second.snapshots.count, 2)
        XCTAssertEqual(second.discoveredAgents.count, 2)
        XCTAssertEqual(second.subscriptions.count, 1)
        XCTAssertEqual(second.consumerIdsByQuota.count, 2)
        XCTAssertEqual(settings.agents.count, 2)
        XCTAssertNil(second.sourceNotices["Kimi"])
    }

    func testVerifiedIdentitySurvivesRestartWithoutPersistingTokensOrProfile() async throws {
        let cache = try directory().appendingPathComponent("identities.json")
        let input = Inputs(now: now, credentials: [credential("first-key"), credential("second-key", client: "Pi")])
        let server = Server()
        let first = try await provider(input, server, identityCache: cache).fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        let stored = try String(contentsOf: cache, encoding: .utf8)
        for secret in ["first-key", "second-key", "fixture-account"] { XCTAssertFalse(stored.contains(secret)) }
        await server.rejectProfile("first-key")
        await server.rejectProfile("second-key")
        let second = try await provider(input, server, identityCache: cache).fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(second.snapshots, first.snapshots)
        XCTAssertEqual(second.activeQuotaPoolIDs, first.activeQuotaPoolIDs)
        XCTAssertNil(second.sourceNotices["Kimi"])
        let requests = await server.requests
        XCTAssertEqual(requests.filter { $0 == "me" }.count, 2)
    }

    @MainActor
    func testExpiryRetiresTheQuotaAndSettingsAtOnce() async throws {
        let input = Inputs(now: now, credentials: [credential("expiring", expiresAt: now.addingTimeInterval(62))])
        let server = Server()
        let retained = RetainedUsageProvider(provider: provider(input, server))
        let suite = "KimiExpiryTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, defaultAgents: [])
        let store = UsageStore(provider: retained, settings: settings)
        await retained.refreshAccountUsage(historyHours: UsageStore.historyHours)
        await store.refresh()
        XCTAssertEqual(store.rows.count, 2)
        input.advance(3)
        await retained.refreshAccountUsage(historyHours: UsageStore.historyHours)
        await store.refresh()
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertTrue(settings.agents.isEmpty)
        XCTAssertEqual(store.report?.activeQuotaPoolIDs?["Kimi"], [])
        XCTAssertTrue(store.report?.snapshots.isEmpty == true)
        XCTAssertTrue(store.report?.subscriptions.isEmpty == true)
        XCTAssertTrue(store.report?.services?.isEmpty == true)
        let requests = await server.requests
        XCTAssertEqual(requests.filter { $0 == "usages" }.count, 2, "each account refresh reads the pool while its credential lasts")
    }

    /// Kimi's CLI renews its 15-minute token only while it runs. Between runs the sign-in is dormant: the account keeps
    /// its rows and last reading, and the expired token is never sent.
    func testDormantSignInKeepsTheLastReadingAndSendsNothing() async throws {
        var fresh = credential("cli-token", expiresAt: now.addingTimeInterval(900))
        let input = Inputs(now: now, credentials: [fresh])
        let server = Server()
        let retained = RetainedUsageProvider(provider: provider(input, server))
        let good = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(good.snapshots.count, 2)
        let before = await server.requests.count
        fresh.dormant = true
        input.replace([fresh])
        input.advance(3600)
        let later = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(later.snapshots, good.snapshots)
        XCTAssertEqual(later.discoveredAgents.map(\.id), good.discoveredAgents.map(\.id))
        XCTAssertEqual(later.activeQuotaPoolIDs?["Kimi"]?.count, 1)
        let after = await server.requests.count
        XCTAssertEqual(after, before, "an expired token is never sent")
    }

    /// A renewal that did not reach the sign-in's file is used from memory: the quota is read fresh with the renewed token,
    /// once per the token's lifetime, then with the rotated refresh token. The account, its rows and its saved identity
    /// stay the file's.
    func testDormantSignInIsRenewedInMemoryAndReadFresh() async throws {
        let cache = try directory().appendingPathComponent("identities.json")
        let input = Inputs(now: now, credentials: [credential("cli-token", expiresAt: now.addingTimeInterval(900))])
        let server = Server(), renewer = Renewer()
        let retained = RetainedUsageProvider(provider: provider(input, server, identityCache: cache, renewer: renewer))
        let good = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        let saved = try Data(contentsOf: cache)
        input.replace([dormant("cli-token", refresh: "file-refresh")])
        input.advance(3600)
        let renewed = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(renewed.snapshots.count, 2)
        XCTAssertTrue(renewed.snapshots.allSatisfy { $0.updatedAt == input.now }, "a fresh reading, not the last one")
        XCTAssertEqual(renewed.discoveredAgents.map(\.id), good.discoveredAgents.map(\.id))
        XCTAssertEqual(renewed.discoveredAgents.map(\.billingPool), good.discoveredAgents.map(\.billingPool))
        XCTAssertEqual(renewed.activeQuotaPoolIDs, good.activeQuotaPoolIDs)
        XCTAssertNil(renewed.sourceNotices["Kimi"])
        XCTAssertEqual(try Data(contentsOf: cache), saved, "the saved identity stays the file's")
        var bearers = await server.usageBearers, used = await renewer.used
        XCTAssertEqual(bearers.last, "renewed-1")
        XCTAssertEqual(used, ["file-refresh"])
        // Within the token's lifetime it is used again, without renewing.
        input.advance(600)
        _ = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        bearers = await server.usageBearers; used = await renewer.used
        XCTAssertEqual(bearers.suffix(2), ["renewed-1", "renewed-1"])
        XCTAssertEqual(used, ["file-refresh"])
        // Once it expires, the rotated refresh token renews it.
        input.advance(300)
        let next = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        bearers = await server.usageBearers; used = await renewer.used
        XCTAssertEqual(bearers.last, "renewed-2")
        XCTAssertEqual(used, ["file-refresh", "rotated-1"])
        XCTAssertEqual(next.discoveredAgents.map(\.id), good.discoveredAgents.map(\.id))
        let stored = try String(contentsOf: cache, encoding: .utf8)
        for secret in ["cli-token", "file-refresh", "renewed-", "rotated-"] { XCTAssertFalse(stored.contains(secret)) }
    }

    func testNeverIdentifiedDormantSignInIsIdentifiedAfterRenewal() async throws {
        let input = Inputs(now: now, credentials: [dormant("cli-token", refresh: "file-refresh")])
        let server = Server()
        await server.rejectProfile("cli-token") // The expired token is never sent.
        let report = try await provider(input, server, renewer: Renewer()).fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(report.snapshots.count, 2)
        XCTAssertTrue(report.discoveredAgents.allSatisfy { $0.billingPool?.evidence == .account })
        XCTAssertNil(report.sourceNotices["Kimi"])
        let bearers = await server.usageBearers
        XCTAssertEqual(bearers, ["renewed-1"])
    }

    func testFailedRenewalKeepsTheLastReadingAndWaitsBeforeTryingAgain() async throws {
        L10n.setLanguage(.en)
        defer { L10n.setLanguage(.system) }
        let input = Inputs(now: now, credentials: [credential("cli-token", expiresAt: now.addingTimeInterval(900))])
        let server = Server(), renewer = Renewer()
        let retained = RetainedUsageProvider(provider: provider(input, server, renewer: renewer))
        let good = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        for failure: Error in [URLError(.timedOut), ProviderHTTPError(status: 429), ProviderHTTPError(status: 503)] {
            await renewer.fail(failure)
            input.replace([dormant("cli-token", refresh: "file-refresh")])
            input.advance(OpenAgentUsageProvider.renewalRetryInterval + 1)
            let count = await renewer.used.count
            let failed = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
            XCTAssertEqual(failed.snapshots, good.snapshots, "the last reading stays")
            XCTAssertEqual(failed.activeQuotaPoolIDs?["Kimi"]?.count, 1)
            XCTAssertTrue(failed.sourceNotices["Kimi"]?.contains("Could not renew the Kimi sign-in") == true, "\(failed.sourceNotices)")
            XCTAssertEqual(failed.accounts?["Kimi"]?.compactMap(\.readingIssue?.kind), [.readFailed])
            // Not again within five minutes.
            input.advance(240)
            let waiting = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
            XCTAssertEqual(waiting.snapshots, good.snapshots)
            let after = await renewer.used.count
            XCTAssertEqual(after, count + 1)
        }
        await renewer.fail(nil)
        input.advance(61)
        let recovered = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertTrue(recovered.snapshots.allSatisfy { $0.updatedAt == input.now })
        XCTAssertNil(recovered.sourceNotices["Kimi"])
        let used = await renewer.used
        XCTAssertEqual(used, Array(repeating: "file-refresh", count: 4), "a failed renewal keeps the refresh token")
    }

    func testRefusedRenewalSignsOutUntilTheFileChanges() async throws {
        let input = Inputs(now: now, credentials: [credential("cli-token", expiresAt: now.addingTimeInterval(900))])
        let server = Server(), renewer = Renewer()
        let retained = RetainedUsageProvider(provider: provider(input, server, renewer: renewer))
        let good = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        await renewer.fail(ProviderHTTPError(status: 400, code: "invalid_grant"))
        input.replace([dormant("cli-token", refresh: "file-refresh")])
        input.advance(3600)
        for _ in 0..<2 {
            let out = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
            XCTAssertTrue(out.snapshots.isEmpty)
            XCTAssertTrue(out.discoveredAgents.isEmpty)
            XCTAssertEqual(out.activeQuotaPoolIDs?["Kimi"], [])
            input.advance(900)
        }
        var used = await renewer.used
        XCTAssertEqual(used, ["file-refresh"], "a refused sign-in is not tried again")
        // The CLI signs in again and rewrites the file, which is followed again.
        await renewer.fail(nil)
        input.replace([dormant("cli-token-2", refresh: "file-refresh-2")])
        let back = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        used = await renewer.used
        XCTAssertEqual(used, ["file-refresh", "file-refresh-2"])
        XCTAssertEqual(back.discoveredAgents.map(\.id), good.discoveredAgents.map(\.id))
    }

    func testRewrittenFileDropsTheRenewedTokens() async throws {
        let input = Inputs(now: now, credentials: [dormant("cli-token", refresh: "file-refresh")])
        let server = Server(), renewer = Renewer()
        let retained = RetainedUsageProvider(provider: provider(input, server, renewer: renewer))
        _ = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        // The CLI ran and rewrote the file: its token is used as it is.
        input.advance(60)
        input.replace([credential("cli-token-2", expiresAt: input.now.addingTimeInterval(900))])
        _ = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        var bearers = await server.usageBearers, used = await renewer.used
        XCTAssertEqual(bearers, ["renewed-1", "cli-token-2"])
        XCTAssertEqual(used, ["file-refresh"])
        // Expired again, it is renewed from the file's new refresh token, not the one held before; and a file whose
        // refresh token alone changed is followed too.
        input.advance(60)
        input.replace([dormant("cli-token-2", refresh: "file-refresh-2")])
        _ = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        input.advance(60)
        input.replace([dormant("cli-token-2", refresh: "file-refresh-3")])
        _ = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        bearers = await server.usageBearers; used = await renewer.used
        XCTAssertEqual(used, ["file-refresh", "file-refresh-2", "file-refresh-3"])
        XCTAssertEqual(bearers.suffix(2), ["renewed-2", "renewed-3"])
    }

    func testRenewalPostsTheCLIsRefreshRequestAndReadsTheRotatedToken() async throws {
        let device = ["X-Msh-Device-Id": "fixture-device"]
        let client = OpenAgentQuotaClient(http: ProviderHTTP(send: { request in
            XCTAssertEqual(request.url?.absoluteString, "https://auth.kimi.com/api/oauth/token")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Msh-Device-Id"), "fixture-device")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(String(decoding: request.httpBody ?? Data(), as: UTF8.self),
                "client_id=17e5f671-d194-4dfb-9706-5516cb48c098&grant_type=refresh_token&refresh_token=fixture%2Brefresh")
            return Data(#"{"access_token":"fixture-access","refresh_token":"fixture-rotated","expires_in":900,"token_type":"Bearer"}"#.utf8)
        }))
        let renewal = try await client.renew(OpenAgentCredentials.credential(.kimi, token: "expired", client: "Kimi", headers: device),
                                             refreshToken: "fixture+refresh", now: now)
        XCTAssertEqual(renewal.token, "fixture-access")
        XCTAssertEqual(renewal.refreshToken, "fixture-rotated")
        XCTAssertEqual(renewal.expiresAt, now.addingTimeInterval(900))
        // A global sign-in renews at its own realm's host only.
        let global = OpenAgentQuotaClient(http: ProviderHTTP(send: { request in
            XCTAssertEqual(request.url?.host, "auth.kimi.ai")
            return Data(#"{"access_token":"fixture-access","expires_in":900}"#.utf8)
        }))
        let kept = try await global.renew(OpenAgentCredentials.credential(.kimiGlobal, token: "expired", client: "Kimi"), refreshToken: "r", now: now)
        XCTAssertNil(kept.refreshToken)
        let empty = OpenAgentQuotaClient(http: ProviderHTTP(send: { _ in Data(#"{"expires_in":900}"#.utf8) }))
        do { _ = try await empty.renew(credential("expired"), refreshToken: "r", now: now); XCTFail("no token, no renewal") }
        catch { XCTAssertFalse(OpenAgentQuotaClient.isSignedOut(error)) }
        for error: Error in [ProviderHTTPError(status: 401), ProviderHTTPError(status: 403), ProviderHTTPError(status: 400, code: "invalid_grant")] {
            XCTAssertTrue(OpenAgentQuotaClient.isSignedOut(error))
        }
        for error: Error in [ProviderHTTPError(status: 429), ProviderHTTPError(status: 503), ProviderHTTPError(status: 400, code: "invalid_request"),
                             URLError(.timedOut), ProviderFailure.format] {
            XCTAssertFalse(OpenAgentQuotaClient.isSignedOut(error))
        }
    }

    func testExpiredKimiSignInWithoutRefreshTokenIsDropped() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".kimi-code/credentials/kimi-code.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"access_token":"expired","expires_at":1}"#.utf8).write(to: file)
        XCTAssertTrue(OpenAgentCredentials.discover(home: home, environment: [:], now: now).isEmpty)
    }

    func testTemporaryFailureRetainsActiveQuotaButUnauthorizedDoesNot() async throws {
        let input = Inputs(now: now, credentials: [credential("first-key")])
        let server = Server()
        let retained = RetainedUsageProvider(provider: provider(input, server))
        let good = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        await server.setUsageStatus(503)
        input.advance(121)
        let offline = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(offline.snapshots, good.snapshots)
        XCTAssertTrue(offline.discoveredAgents.allSatisfy { offline.quotaNotice(for: $0) != nil }, "a kept reading raises no alert")
        await server.setUsageStatus(401)
        input.advance(121)
        let invalid = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertTrue(invalid.snapshots.isEmpty)
        XCTAssertTrue(invalid.discoveredAgents.isEmpty)
        XCTAssertEqual(invalid.activeQuotaPoolIDs?["Kimi"], [])
    }

    func testANoticeAboutKimiLogsLeavesThePoolsQuotaInCharge() async throws {
        let input = Inputs(now: now, credentials: [credential("first-key")])
        let report = try await provider(input, Server(), notices: ["Kimi": "Some local sessions could not be read"])
            .fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(report.sourceNotices["Kimi"], "Some local sessions could not be read")
        XCTAssertEqual(report.discoveredAgents.count, 2)
        XCTAssertTrue(report.discoveredAgents.allSatisfy { report.quotaNotice(for: $0) == nil })
    }

    func testExpiredAliasDoesNotHideValidAccountOrRetainExpiredClient() async throws {
        let input = Inputs(now: now, credentials: [credential("expiring", expiresAt: now.addingTimeInterval(62)),
                                                  credential("still-valid", client: "Pi")])
        let server = Server()
        let retained = RetainedUsageProvider(provider: provider(input, server))
        _ = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        input.advance(3)
        let report = try await retained.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(report.snapshots.count, 2)
        XCTAssertEqual(report.activeQuotaPoolIDs?["Kimi"]?.count, 1)
        XCTAssertTrue(report.discoveredAgents.allSatisfy { $0.source == "Pi" })
        XCTAssertEqual(report.services?.map(\.client), ["Pi"])
    }

    func testRemovedCredentialsAndRestartDoNotResurrectOldRows() async throws {
        let input = Inputs(now: now, credentials: [credential("first-key"), credential("second-key", client: "Pi")])
        let server = Server()
        await server.rejectProfile("second-key")
        let cache = try directory().appendingPathComponent("report.json")
        let first = RetainedUsageProvider(provider: provider(input, server), cacheURL: cache)
        let old = try await first.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(old.snapshots.count, 4)
        input.removeCredentials()
        let restarted = RetainedUsageProvider(provider: provider(input, server), cacheURL: cache)
        XCTAssertFalse(restarted.initialReport?.snapshots.isEmpty ?? true)
        let fresh = try await restarted.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertTrue(fresh.snapshots.isEmpty)
        XCTAssertTrue(fresh.discoveredAgents.isEmpty)
        let saved = try JSONDecoder().decode(UsageReport.self, from: Data(contentsOf: cache))
        XCTAssertTrue(saved.snapshots.isEmpty)
    }

    func testOfflineRestartShowsCachedQuotaDuringCredentialRefresh() async throws {
        let cache = try directory().appendingPathComponent("report.json")
        let identityCache = cache.deletingLastPathComponent().appendingPathComponent("identities.json")
        let input = Inputs(now: now, credentials: [credential("first-key")])
        let server = Server()
        let first = RetainedUsageProvider(provider: provider(input, server, identityCache: identityCache), cacheURL: cache)
        let good = try await first.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        await server.setUsageStatus(503)
        let restarted = RetainedUsageProvider(provider: provider(input, server, identityCache: identityCache), cacheURL: cache)
        XCTAssertFalse(restarted.initialReport?.snapshots.isEmpty ?? true)
        let offline = try await restarted.fetchAccountAndLocalUsage(agents: [], historyHours: 24)
        XCTAssertEqual(offline.snapshots, good.snapshots)
    }

    func testExpiredJWTIsExcludedEvenWhenConfiguredAsAnAPIKey() throws {
        let payload = Data("{\"exp\":\(Int(now.timeIntervalSince1970 - 1)),\"user_id\":\"unverified\"}".utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let token = "eyJhbGciOiJub25lIn0.\(payload).fixture" // notsecret: unsigned test JWT
        let discovered = OpenAgentCredentials.discover(home: try directory(), environment: ["KIMI_CODE_API_KEY": token], now: now)
        XCTAssertTrue(discovered.isEmpty)
        let unexpired = credential("eyJhbGciOiJub25lIn0.eyJleHAiOjE5OTk5OTk5OTksInVzZXJfaWQiOiJ1bnZlcmlmaWVkIn0.fixture")
        XCTAssertEqual(unexpired.pool.evidence, .credential)
    }

    private final class Inputs: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        private var values: [OpenAgentCredential]
        init(now: Date, credentials: [OpenAgentCredential]) { date = now; values = credentials }
        var now: Date { lock.withLock { date } }
        var credentials: [OpenAgentCredential] { lock.withLock { values } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
        func removeCredentials() { lock.withLock { values = [] } }
        func replace(_ credentials: [OpenAgentCredential]) { lock.withLock { values = credentials } }
    }
    private actor Server {
        private var rejectedProfiles: Set<String> = []
        private var usageStatus = 200
        var requests: [String] = []
        /// The bearer of each usage request.
        var usageBearers: [String] = []
        func rejectProfile(_ key: String) { rejectedProfiles.insert(key) }
        func allowProfiles() { rejectedProfiles = [] }
        func setUsageStatus(_ status: Int) { usageStatus = status }
        func send(_ request: URLRequest) throws -> Data {
            let path = request.url!.lastPathComponent
            requests.append(path)
            let key = request.value(forHTTPHeaderField: "Authorization")!.replacingOccurrences(of: "Bearer ", with: "")
            if path == "usages" { usageBearers.append(key) }
            if path == "me" {
                if rejectedProfiles.contains(key) { throw ProviderHTTPError(status: 503) }
                return Data(KimiQuotaIdentityTests.profile.utf8)
            }
            guard path == "usages" else { throw ProviderFailure.format }
            if usageStatus != 200 { throw ProviderHTTPError(status: usageStatus) }
            return Data(KimiQuotaIdentityTests.usage.utf8)
        }
    }
    /// Kimi's token endpoint: each renewal issues the next access token and rotates the refresh token.
    private actor Renewer {
        private var failure: Error?
        /// The refresh token each renewal was asked with.
        var used: [String] = []
        func fail(_ error: Error?) { failure = error }
        func renew(_ credential: OpenAgentCredential, refreshToken: String, now: Date) throws -> OpenAgentQuotaClient.Renewal {
            used.append(refreshToken)
            if let failure { throw failure }
            return .init(token: "renewed-\(used.count)", refreshToken: "rotated-\(used.count)", expiresAt: now.addingTimeInterval(900)) // notsecret: test placeholders
        }
    }
}
