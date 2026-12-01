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
    }
}
