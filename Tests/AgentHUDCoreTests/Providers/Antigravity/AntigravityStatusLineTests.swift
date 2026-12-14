import Foundation
import XCTest
@testable import AgentHUDCore

final class AntigravityStatusLineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let payload = #"""
    {"email":" Me@Example.com ","plan_tier":"Pro","cwd":"/private/project","transcript_path":"/private/conversation",
     "conversation_id":"private-session",
     "quota":{"gemini-weekly":{"remaining_fraction":0.9378,"reset_time":"2027-01-21T07:50:32Z","reset_in_seconds":560580},
              "gemini-5h":{"remaining_fraction":0.25,"reset_time":"2027-01-15T13:00:00Z"},
              "broken":{"remaining_fraction":1.5}}}
    """#

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testStoredReportKeepsOnlyAccountFacts() throws {
        let dir = try directory()
        let url = try XCTUnwrap(AntigravityStatusLine.record(Data(payload.utf8), now: now, directory: dir))
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(Set(stored.keys), ["email", "observedAt", "plan_tier", "quota"])
        XCTAssertEqual(stored["email"] as? String, "me@example.com")
        XCTAssertEqual(Set((stored["quota"] as? [String: Any])?.keys ?? [:].keys), ["gemini-weekly", "gemini-5h"])
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("private"))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testReportBecomesQuotaWindows() throws {
        L10n.setLanguage(.en)
        defer { L10n.setLanguage(.system) }
        let dir = try directory()
        AntigravityStatusLine.record(Data(payload.utf8), now: now, directory: dir)
        let quota = AntigravityStatusLine.quota(directory: dir, now: now.addingTimeInterval(10))
        XCTAssertEqual(quota.windows.map(\.id), ["antigravity:gemini-5h", "antigravity:gemini-weekly"])
        XCTAssertEqual(quota.windows.map(\.remaining), [25, 93.78])
        XCTAssertEqual(quota.windows.map(\.duration), [18000, 604800])
        XCTAssertEqual(quota.windows.map(\.shortLabel), ["5h", "Weekly"])
        XCTAssertTrue(quota.windows.allSatisfy(\.allModels))
        XCTAssertEqual(quota.plan, "Pro")
        XCTAssertEqual(quota.label, "me@example.com")
        XCTAssertNotNil(quota.account)
        XCTAssertNil(quota.notice)
        XCTAssertNil(quota.displayNotice)
        // agy reports only while it runs: an old report is still shown, with a note.
        XCTAssertNotNil(AntigravityStatusLine.quota(directory: dir, now: now.addingTimeInterval(600)).displayNotice)
    }

    /// What agy 1.5.30 prints for `agy usage --json`, shortened.
    private let usage = #"""
    {"conversation_id":"","status":"SUCCESS","response":"","num_turns":0,"command":{"name":"usage","data":{"groups":[
     {"name":"Gemini Models","buckets":[
      {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.75,"reset_time":"2027-01-21T07:50:32Z"},
      {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.5,"reset_time":"2027-01-15T14:00:00Z"}]},
     {"name":"Claude and GPT models","buckets":[
      {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """#

    func testUsageOfAHeadlessRunUpdatesTheKnownAccount() throws {
        let dir = try directory()
        AntigravityStatusLine.record(Data(payload.utf8), now: now, directory: dir)
        let later = now.addingTimeInterval(600)
        XCTAssertNotNil(AntigravityStatusLine.recordUsage(Data(usage.utf8), now: later, directory: dir))
        let quota = AntigravityStatusLine.quota(directory: dir, now: later.addingTimeInterval(5))
        XCTAssertEqual(quota.windows.map(\.id), ["antigravity:3p-weekly", "antigravity:gemini-5h", "antigravity:gemini-weekly"])
        XCTAssertEqual(quota.windows.map(\.remaining), [100, 50, 75])
        XCTAssertEqual(quota.label, "me@example.com")
        XCTAssertEqual(quota.plan, "Pro")
        XCTAssertEqual(quota.observedAt, later)
        XCTAssertNil(quota.displayNotice)
        // A window not in use has its reset in 1970, which is none, and was read now rather than then.
        XCTAssertNil(quota.windows[0].reset)
        XCTAssertEqual(quota.windows[0].observedAt, later)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 1)
    }

    func testUsageIsNotSavedWithoutOneKnownAccount() throws {
        let dir = try directory()
        XCTAssertNil(AntigravityStatusLine.recordUsage(Data(usage.utf8), now: now, directory: dir))
        AntigravityStatusLine.record(Data(payload.utf8), now: now, directory: dir)
        let refused = #"{"status":"ERROR","error":"not eligible","command":{"name":"usage"}}"#
        XCTAssertNil(AntigravityStatusLine.recordUsage(Data(refused.utf8), now: now, directory: dir))
        XCTAssertNil(AntigravityStatusLine.recordUsage(Data("Gemini Models\t100%".utf8), now: now, directory: dir))
        let other = payload.replacingOccurrences(of: "Me@Example.com", with: "other@example.com")
        AntigravityStatusLine.record(Data(other.utf8), now: now, directory: dir)
        XCTAssertNil(AntigravityStatusLine.recordUsage(Data(usage.utf8), now: now, directory: dir))
    }

    func testAWindowThatResetAfterTheReportIsFull() throws {
        let dir = try directory()
        AntigravityStatusLine.record(Data(payload.utf8), now: now, directory: dir)
        let reset = try XCTUnwrap(DateParsing.internet("2027-01-15T13:00:00Z"))
        let before = AntigravityStatusLine.quota(directory: dir, now: reset.addingTimeInterval(-1))
        XCTAssertEqual(before.windows.map(\.remaining), [25, 93.78])
        XCTAssertEqual(before.windows[0].reset, reset)
        let after = AntigravityStatusLine.quota(directory: dir, now: reset.addingTimeInterval(60))
        XCTAssertEqual(after.windows.map(\.remaining), [100, 93.78])
        XCTAssertNil(after.windows[0].reset)
        XCTAssertNotNil(after.windows[1].reset)
        // Full since the reset, not since the report; the report's own time stays the account's.
        XCTAssertEqual(after.windows.map(\.observedAt), [reset, now])
        XCTAssertEqual(after.observedAt, now)
        XCTAssertNotEqual(after.displayNotice, before.displayNotice)
    }

    func testTheSameReportIsNotWrittenAgainWithinAMinute() throws {
        let dir = try directory()
        func observed() throws -> Double? {
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
            return (try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["observedAt"] as? Double
        }
        AntigravityStatusLine.record(Data(payload.utf8), now: now, directory: dir)
        XCTAssertNotNil(AntigravityStatusLine.record(Data(payload.utf8), now: now.addingTimeInterval(30), directory: dir))
        XCTAssertEqual(try observed(), now.timeIntervalSince1970)
        let used = payload.replacingOccurrences(of: "0.25", with: "0.2")
        AntigravityStatusLine.record(Data(used.utf8), now: now.addingTimeInterval(31), directory: dir)
        XCTAssertEqual(try observed(), now.timeIntervalSince1970 + 31)
        AntigravityStatusLine.record(Data(used.utf8), now: now.addingTimeInterval(91), directory: dir)
        XCTAssertEqual(try observed(), now.timeIntervalSince1970 + 91)
    }

    func testANewReportIsReadAtOnce() async throws {
        let dir = try directory(), at = now
        AntigravityStatusLine.record(Data(payload.utf8), now: at, directory: dir)
        let provider = AdditionalUsageProvider(source: .antigravity, readQuota: { AntigravityStatusLine.quota(directory: dir, now: at) },
                                               readSessions: { _ in .init() }, history: QuotaHistoryStore(), clock: { at }, reportDirectory: dir)
        func remaining() async throws -> [Double?] {
            try await provider.fetchUsage(agents: [], historyHours: 24).snapshots.map(\.remainingPct)
        }
        await provider.refreshAccountUsage(historyHours: 24)
        let first = try await remaining()
        XCTAssertEqual(first, [25, 93.78])
        let file = try XCTUnwrap(AntigravityStatusLine.recordUsage(Data(usage.utf8), now: at, directory: dir))
        await provider.fileChanges([dir.deletingLastPathComponent().appendingPathComponent("other.json").path])
        let unrelated = try await remaining()
        XCTAssertEqual(unrelated, [25, 93.78])
        let real = try XCTUnwrap(realpath(file.path, nil))
        defer { free(real) }
        await provider.fileChanges([String(cString: real)])
        let updated = try await remaining()
        XCTAssertEqual(updated, [100, 50, 75])
    }

    func testNoReportAsksToConnectAndBadInputIsIgnored() throws {
        let dir = try directory()
        XCTAssertNil(AntigravityStatusLine.record(Data("not json".utf8), now: now, directory: dir))
        XCTAssertNil(AntigravityStatusLine.record(Data(#"{"quota":{}}"#.utf8), now: now, directory: dir))
        let quota = AntigravityStatusLine.quota(directory: dir, now: now)
        XCTAssertTrue(quota.windows.isEmpty)
        XCTAssertNotNil(quota.notice)
    }

    func testHookFlagIsHandledWithoutStartingTheApp() {
        XCTAssertEqual(AntigravityStatusLine.flag, "--antigravity-statusline-hook")
        XCTAssertEqual(AntigravityStatusLine.usageFlag, "--antigravity-usage")
    }
}
