import CryptoKit
import Foundation

/// Antigravity's quota, from the official agy status-line callback.
///
/// agy runs the `statusLine` command in `~/.gemini/antigravity-cli/settings.json` and writes a JSON report to its
/// stdin: the signed-in email, the plan and each quota bucket's remaining fraction and reset. The hook keeps only those
/// account facts, one file per email; the reader turns the newest file into quota. Agent HUD no longer calls
/// Antigravity's local language server, which Google's terms do not allow other tools to use
/// (jazzenchen/agent-hud-open#214).
///
/// agy draws its status line only in an interactive session, so what a headless run (`agy -p`) used never reaches the
/// hook. Whatever started that run can hand over what `agy usage --json` prints afterwards (`usageFlag`). Agent HUD does
/// not run it itself: each run has Google refresh the quota, which it asks other tools not to do on a timer
/// (google-antigravity/antigravity-cli#2053).
public enum AntigravityStatusLine {
    public static let flag = "--antigravity-statusline-hook"
    /// Saves what `agy usage --json` prints, read from stdin.
    public static let usageFlag = "--antigravity-usage"
    /// A report older than this is shown as an earlier reading: agy reports only while it runs.
    static let staleAfter: TimeInterval = 300
    static let payloadLimit = 256 * 1024
    /// agy reports at every redraw; the same quota again within this long is not written again.
    static let repeatAfter: TimeInterval = 60

    /// Shared by the desktop app and hud-bridge, whose own data directories differ.
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Agent HUD Open/antigravity-statusline", isDirectory: true)
    }

    /// The hook: reads agy's report from stdin and saves its account facts. It never writes to stdout, so agy's own
    /// status line stays as it was, and it always succeeds so agy never disables the line over it.
    public static func runHook() -> Int32 {
        let data = FileHandle.standardInput.readData(ofLength: payloadLimit + 1)
        record(data)
        return 0
    }

    /// Reads the output of `agy usage --json` from stdin and saves it; 1 when there was nothing to save.
    public static func runUsage() -> Int32 {
        let data = FileHandle.standardInput.readData(ofLength: payloadLimit + 1)
        return recordUsage(data) == nil ? 1 : 0
    }

    /// `agy usage` names no account. Its quota goes to the one account agy's status line reported on this Mac; with none
    /// or several there is no telling whose it is, and nothing is saved.
    @discardableResult
    static func recordUsage(_ data: Data, now: Date = Date(), directory: URL = directory) -> URL? {
        guard data.count <= payloadLimit, let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              answer["status"] as? String == "SUCCESS", let command = answer["command"] as? [String: Any],
              command["name"] as? String == "usage",
              let groups = (command["data"] as? [String: Any])?["groups"] as? [[String: Any]] else { return nil }
        let known = reports(in: directory)
        guard known.count == 1, let email = known[0]["email"] as? String else { return nil }
        var quota: [String: Any] = [:]
        for bucket in groups.flatMap({ $0["buckets"] as? [[String: Any]] ?? [] }) {
            if let id = bucket["id"] as? String { quota[id] = bucket }
        }
        guard !quota.isEmpty else { return nil }
        var payload: [String: Any] = ["email": email, "quota": quota]
        payload["plan_tier"] = known[0]["plan_tier"]
        guard let bytes = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return record(bytes, now: now, directory: directory)
    }

    /// Whether `paths`, as file events name them, touch the reports in `directory`.
    static func isReportChange(_ paths: Set<String>, in directory: URL) -> Bool {
        var folders = [directory.standardizedFileURL.path]
        if let real = realpath(directory.path, nil) {
            folders.append(String(cString: real))
            free(real)
        }
        return paths.contains { path in folders.contains { path == $0 || path.hasPrefix($0 + "/") } }
    }

    private static func reports(in directory: URL) -> [[String: Any]] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap(stored)
    }

    private static func stored(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url), data.count <= payloadLimit else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Whether `report` says what `before` said a moment earlier.
    private static func repeats(_ report: [String: Any], _ before: [String: Any]?) -> Bool {
        guard let before, let at = report["observedAt"] as? Double, let last = before["observedAt"] as? Double,
              (0..<repeatAfter).contains(at - last) else { return false }
        func facts(_ value: [String: Any]) -> NSDictionary {
            var value = value
            value["observedAt"] = nil
            return value as NSDictionary
        }
        return facts(report) == facts(before)
    }

    @discardableResult
    static func record(_ data: Data, now: Date = Date(), directory: URL = directory) -> URL? {
        guard data.count <= payloadLimit, let report = sanitize(data, now: now),
              let email = report["email"] as? String,
              let bytes = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return nil }
        let name = SHA256.hash(data: Data(email.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        let url = directory.appendingPathComponent("\(name).json")
        if repeats(report, stored(url)) { return url }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch { return nil }
    }

    /// Only the email, plan and quota buckets cross into storage: never the workspace, conversation or transcript.
    /// A bucket without a valid fraction is left out rather than read as empty.
    static func sanitize(_ data: Data, now: Date) -> [String: Any]? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawEmail = payload["email"] as? String else { return nil }
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !email.isEmpty, !email.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let buckets = payload["quota"] as? [String: Any] else { return nil }
        var quota: [String: Any] = [:]
        for (id, value) in buckets {
            guard !id.trimmingCharacters(in: .whitespaces).isEmpty,
                  !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  let bucket = value as? [String: Any],
                  let fraction = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue,
                  fraction.isFinite, (0...1).contains(fraction) else { continue }
            var kept: [String: Any] = ["remaining_fraction": fraction]
            if let reset = bucket["reset_time"] as? String, DateParsing.internet(reset) != nil { kept["reset_time"] = reset }
            quota[id] = kept
        }
        var report: [String: Any] = ["email": email, "observedAt": now.timeIntervalSince1970, "quota": quota]
        if let plan = (payload["plan_tier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !plan.isEmpty {
            report["plan_tier"] = plan
        }
        return report
    }

    /// The newest report's quota. Without any report, a notice says how to connect agy.
    static func quota(directory: URL = directory, now: Date = Date()) -> ProviderQuota {
        guard let report = reports(in: directory).max(by: { ($0["observedAt"] as? Double ?? 0) < ($1["observedAt"] as? Double ?? 0) }),
              let email = report["email"] as? String, let at = report["observedAt"] as? Double else {
            return ProviderQuota(notice: L10n.text("在 agy 的 statusLine 里接上 Agent HUD 后读取额度",
                                                   "Connect agy's status line to Agent HUD to load quota"))
        }
        return quota(report: report, email: email, observedAt: Date(timeIntervalSince1970: at), now: now)
    }

    /// A window that reset after the report is full since then, as far as this Mac knows: what agy used here since would
    /// have been reported. Its next reset is unknown, as it starts with the next use.
    static func quota(report: [String: Any], email: String, observedAt: Date, now: Date) -> ProviderQuota {
        let buckets = report["quota"] as? [String: Any] ?? [:]
        var found: [(group: String, window: ProviderQuota.Window)] = [], refilled = false
        for (key, value) in buckets.sorted(by: { $0.key < $1.key }) {
            guard let bucket = value as? [String: Any], let fraction = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
            let (group, duration): (String, TimeInterval?) = switch key {
            case "gemini-weekly": ("Gemini", 604800)
            case "gemini-5h": ("Gemini", 18000)
            case "3p-weekly": (L10n.text("第三方", "3rd-party"), 604800)
            case "3p-5h": (L10n.text("第三方", "3rd-party"), 18000)
            default: (key, nil)
            }
            let period = WindowNames.Period(seconds: duration)
            let label = period.map { "\(group) · \($0.shortName)" } ?? group
            // agy gives a window not in use a reset time in 1970: no reset, rather than one that passed.
            let reset = (bucket["reset_time"] as? String).flatMap(DateParsing.internet).flatMap { $0 > observedAt ? $0 : nil }
            let full = reset.flatMap { $0 <= now ? $0 : nil }
            if full != nil { refilled = true }
            found.append((group, .init(id: "antigravity:\(key)", label: label, remaining: full == nil ? fraction * 100 : 100,
                reset: full == nil ? reset : nil, duration: duration, observedAt: full ?? observedAt)))
        }
        let groups = Set(found.map(\.group))
        var result = ProviderQuota(plan: report["plan_tier"] as? String)
        result.windows = found.map { entry in
            var window = entry.window
            window.allModels = groups.count == 1
            window.shortLabel = AntigravityClient.compactName(word: entry.group, duration: window.duration, allModels: window.allModels)
            return window
        }
        result.quotaWindowIDs = Set(found.map(\.window.id))
        result.account = ProviderAccount.identified(provider: "Antigravity", user: email, workspace: nil)
        result.label = email
        result.observedAt = observedAt
        result.client = "Antigravity CLI"
        if now.timeIntervalSince(observedAt) > staleAfter {
            result.displayNotice = refilled
                ? L10n.text("agy 未运行，显示的是上次读数；之后已重置的窗口按满额显示",
                            "agy is not running; showing its last report, with the windows that have reset since as full")
                : L10n.text("agy 未运行，显示的是上次读数", "agy is not running; showing its last report")
        }
        return result
    }
}
