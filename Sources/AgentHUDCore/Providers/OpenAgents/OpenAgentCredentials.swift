import AgentHUDSupport
import Foundation
import CryptoKit

struct OpenAgentCredential: Sendable {
    enum Service: String, Sendable { case kimi, kimiGlobal, glmChina, glmGlobal, go }
    let service: Service
    let token: String
    let pool: BillingPool
    var headers: [String: String] = [:]
    var clients: Set<String> = []
    var expiresAt: Date? = nil
    /// Where a credential that is not the plan's API key reads its usage, such as an OpenCode console sign-in.
    var usageURL: URL? = nil
    /// How the account names itself, such as a console account's email; nil for an API key.
    var accountLabel: String? = nil
    /// A client sign-in whose access token has expired but which the client can still renew (Kimi Code keeps a
    /// refresh token): the account stays signed in and keeps its last reading, but nothing is sent with this token.
    var dormant = false
    /// A dormant Kimi Code sign-in's refresh token, which the usage provider renews it with, and the file both are kept in.
    var refreshToken: String? = nil
    var signInFile: URL? = nil
    func isUsable(at now: Date) -> Bool { expiresAt.map { $0 > now.addingTimeInterval(60) } ?? true }
    /// The same sign-in with an access token the HUD could not save: its pool, and so its account and rows, stay the file's.
    func bearing(_ token: String, until expiry: Date) -> OpenAgentCredential {
        .init(service: service, token: token, pool: pool, headers: headers, clients: clients, expiresAt: expiry,
              usageURL: usageURL, accountLabel: accountLabel)
    }
    /// The sign-in as its file holds it once renewed, as discovery reads it from then on.
    func rewritten(_ token: String, until expiry: Date) -> OpenAgentCredential {
        var value = OpenAgentCredentials.credential(service, token: token, client: "Kimi", headers: headers, expiresAt: expiry)
        value.clients = clients
        return value
    }
    var endpoint: URL {
        if let usageURL { return usageURL }
        return switch service {
        case .kimi: URL(string: "https://api.kimi.com/coding/v1/usages")!
        case .kimiGlobal: URL(string: "https://api.kimi.ai/coding/v1/usages")!
        case .go: URL(string: "https://opencode.ai/zen/go/v1/usage")!
        case .glmChina: URL(string: "https://open.bigmodel.cn/api/monitor/usage/quota/limit" + (pool.organization == nil ? "" : "?type=2"))!
        case .glmGlobal: URL(string: "https://api.z.ai/api/monitor/usage/quota/limit" + (pool.organization == nil ? "" : "?type=2"))!
        }
    }
}

/// Read-only discovery. No shell commands, browser cookies, or credential writes, and no token refresh here: an expired
/// Kimi Code sign-in is handed on dormant with its refresh token, which `OpenAgentUsageProvider` renews as the CLI does.
/// Different keys remain separate unless provider-owned account identity proves they share a pool.
enum OpenAgentCredentials {
    static func read(_ url: URL, json5: Bool = false) -> ProviderJSON {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1024 * 1024,
              let data = try? Data(contentsOf: url) else { return .null }
        let decoder = JSONDecoder(); decoder.allowsJSON5 = json5
        return (try? decoder.decode(ProviderJSON.self, from: data)) ?? .null
    }
    static func service(provider: String, baseURL: String? = nil, client: OpenAgentSource? = nil) -> OpenAgentCredential.Service? {
        if let baseURL {
            guard let url = URL(string: baseURL), url.scheme == "https", url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, url.port == nil || url.port == 443 else { return nil }
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            switch url.host?.lowercased() {
            case "api.kimi.ai" where ["coding", "coding/v1"].contains(path): return .kimiGlobal
            case "api.kimi.com" where ["coding", "coding/v1"].contains(path): return .kimi
            case "api.z.ai" where ["api/coding/paas/v4", "api/anthropic"].contains(path): return .glmGlobal
            case "open.bigmodel.cn" where ["api/coding/paas/v4", "api/anthropic"].contains(path): return .glmChina
            case "opencode.ai" where path == "zen/go/v1": return .go
            default: return nil // API endpoints and proxies are separate billing products.
            }
        }
        switch provider {
        case "kimi-for-coding", "kimi-coding", "kimi-code": return .kimi
        case "zai" where client == .pi: return .glmGlobal
        case "zai-coding-cn" where client == .pi: return .glmChina
        case "zai-coding-plan": return .glmGlobal
        case "zhipuai-coding-plan": return .glmChina
        case "opencode-go": return .go
        default: return nil
        }
    }
    static func credential(_ service: OpenAgentCredential.Service, token: String, client: String,
                           accountID: String? = nil, organization: String? = nil, project: String? = nil,
                           headers: [String: String] = [:], expiresAt: Date? = nil, usageURL: URL? = nil) -> OpenAgentCredential {
        let isKimi = service == .kimi || service == .kimiGlobal
        let provider = isKimi ? "Kimi" : service == .go ? "OpenCode Go" : "GLM"
        let realm = service == .glmChina || service == .kimi ? "CN" : "International"
        let product = isKimi ? "kimi-code" : service == .go ? "opencode-go" : "glm-coding-plan"
        let pool = BillingPool(provider: provider, realm: realm, product: .plan,
            scope: RecordCoding.hash([accountID ?? token]), evidence: accountID == nil ? .credential : .account,
            organization: organization.map { RecordCoding.hash([$0]) }, project: project.map { RecordCoding.hash([$0]) }, entitlement: product)
        let expiry = [expiresAt, isKimi ? tokenExpiry(token) : nil].compactMap { $0 }.min()
        return .init(service: service, token: token, pool: pool, headers: headers, clients: [client], expiresAt: expiry, usageURL: usageURL)
    }

    /// JWT expiry can reject an expired token, but unverified claims never establish account identity.
    private static func tokenExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload), let json = try? ProviderJSON.read(data),
              let expiry = json["exp"].numberValue else { return nil }
        return Date(timeIntervalSince1970: expiry)
    }
    static func discover(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         environment env: [String: String] = ProcessInfo.processInfo.environment,
                         now: Date = Date()) -> [OpenAgentCredential] {
        let paths = OpenAgentPaths(home: home, environment: env)
        var found: [OpenAgentCredential] = []
        func add(_ service: OpenAgentCredential.Service?, _ key: String?, _ client: String, expiresAt: Date? = nil) {
            guard let service, let key, !key.isEmpty else { return }
            let value = credential(service, token: key, client: client, expiresAt: expiresAt)
            if value.isUsable(at: now) { found.append(value) }
        }
        add(env["KIMI_CODE_BASE_URL"].map { service(provider: "", baseURL: $0) } ?? .kimi, env["KIMI_CODE_API_KEY"], "Kimi")
        add(.go, env["OPENCODE_GO_API_KEY"], "OpenCode")
        add(.glmGlobal, env["ZAI_API_KEY"], "Pi")
        add(.glmChina, env["ZAI_CODING_CN_API_KEY"], "Pi")
        add(.kimi, env["KIMI_API_KEY"], "Pi")
        let region = env["Z_AI_REGION"] ?? "global"
        let scope = env["Z_AI_USAGE_SCOPE"] ?? "personal"
        if ["global", "bigmodel-cn"].contains(region), ["personal", "team"].contains(scope), let key = env["Z_AI_API_KEY"], !key.isEmpty {
            if scope == "personal" { add(region == "global" ? .glmGlobal : .glmChina, key, "GLM") }
            else if let org = env["Z_AI_ORGANIZATION"], !org.isEmpty, let project = env["Z_AI_PROJECT"], !project.isEmpty {
                found.append(credential(region == "global" ? .glmGlobal : .glmChina, token: key, client: "GLM",
                    organization: org, project: project, headers: ["Bigmodel-Organization": org, "Bigmodel-Project": project]))
            }
        }
        for name in ["BIGMODEL_API_KEY", "ZHIPU_API_KEY", "ZHIPUAI_API_KEY", "GLM_API_KEY"] { add(.glmChina, env[name], "GLM") }
        add(service(provider: "", baseURL: env["ANTHROPIC_BASE_URL"]), env["ANTHROPIC_AUTH_TOKEN"] ?? env["ANTHROPIC_API_KEY"], "Claude")
        let claude = read(home.appendingPathComponent(".claude/settings.json"))["env"]
        add(service(provider: "", baseURL: claude["ANTHROPIC_BASE_URL"].stringValue),
            claude["ANTHROPIC_AUTH_TOKEN"].stringValue ?? claude["ANTHROPIC_API_KEY"].stringValue, "Claude")

        // Explicit endpoint overrides take precedence over built-in provider names.
        let configRoot = URL(fileURLWithPath: ClientHome.variable("XDG_CONFIG_HOME", in: env) ?? home.appendingPathComponent(".config").path)
        let openJSON = configRoot.appendingPathComponent("opencode/opencode.json")
        let openJSONC = configRoot.appendingPathComponent("opencode/opencode.jsonc")
        let configs = [openJSON, openJSONC].filter { FileManager.default.fileExists(atPath: $0.path) }.map { read($0, json5: true) }
        let validConfig = configs.allSatisfy { $0.objectValue != nil }
        func openBase(_ provider: String) -> String? {
            configs.reversed().compactMap { $0["provider"][provider]["options"]["baseURL"].stringValue }.first
        }
        for (provider, auth) in read(paths.openCode.appendingPathComponent("auth.json")).objectValue ?? [:] where validConfig && auth["type"].stringValue == "api" {
            add(service(provider: provider, baseURL: openBase(provider), client: .opencode), auth["key"].stringValue, "OpenCode")
        }
        // Current OpenCode reaches Go through the signed-in opencode.ai console account instead of an API key.
        if validConfig, openBase("opencode-go") == nil, !found.contains(where: { $0.service == .go }),
           let console = openCodeConsole(paths.openCode.appendingPathComponent("opencode.db"), now: now) {
            found.append(console)
        }
        let piConfig = read(paths.pi.appendingPathComponent("models.json"))["providers"]
        for (provider, auth) in read(paths.pi.appendingPathComponent("auth.json")).objectValue ?? [:] {
            let resolvedService = service(provider: provider, baseURL: piConfig[provider]["baseUrl"].stringValue, client: .pi)
            if auth["type"].stringValue == "api_key" {
                // Pi supports executable key resolvers; never execute them from the HUD.
                guard let key = auth["key"].stringValue, !key.hasPrefix("!") else { continue }
                add(resolvedService, env[key] ?? key, "Pi")
            } else if provider == "kimi-coding", resolvedService == .kimi, auth["type"].stringValue == "oauth",
                      env["KIMI_CODE_OAUTH_HOST"] == nil, env["KIMI_OAUTH_HOST"] == nil,
                      let token = auth["access"].stringValue, !token.isEmpty,
                      let expires = auth["expires"].numberValue, expires > (now.timeIntervalSince1970 + 60) * 1000 {
                add(.kimi, token, "Pi", expiresAt: Date(timeIntervalSince1970: expires / 1000))
            }
        }
        // Native slots are derived by the official OAuth toolkit. Region-specific credentials
        // are never sent to another realm or a custom endpoint; no marker/config guessing.
        let allowedBase = env["KIMI_CODE_BASE_URL"].flatMap { service(provider: "", baseURL: $0) }
        let customBase = env["KIMI_CODE_BASE_URL"] != nil && allowedBase != .kimi && allowedBase != .kimiGlobal
        let oauthHost = env["KIMI_CODE_OAUTH_HOST"] ?? env["KIMI_OAUTH_HOST"]
        let customOAuth = oauthHost != nil && oauthHost != "https://auth.kimi.com" && oauthHost != "https://auth.kimi.ai"
        if !customBase && !customOAuth {
            for service in [OpenAgentCredential.Service.kimi, .kimiGlobal] {
                if let allowedBase, allowedBase != service { continue }
                if let oauthHost, (oauthHost == "https://auth.kimi.ai") != (service == .kimiGlobal) { continue }
                let file = paths.kimi.appendingPathComponent("credentials/" + kimiStorageName(service) + ".json")
                let auth = read(file)
                guard let token = auth["access_token"].stringValue, !token.isEmpty,
                      let expiry = auth["expires_at"].numberValue else { continue }
                // Kimi's access token lives 15 minutes and the Kimi CLI renews it in this file only when it runs here.
                // Between runs the account is still signed in: it stays, dormant, with its refresh token, and the usage
                // provider renews it in the CLI's place instead of the account disappearing.
                let expired = expiry <= now.timeIntervalSince1970 + 60
                let refresh = auth["refresh_token"].stringValue ?? ""
                if expired && refresh.isEmpty { continue }
                var headers: [String: String] = [:]
                if let device = try? String(contentsOf: paths.kimi.appendingPathComponent("device_id"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !device.isEmpty {
                    headers["X-Msh-Device-Id"] = device
                }
                var value = credential(service, token: token, client: "Kimi", headers: headers,
                    expiresAt: Date(timeIntervalSince1970: expiry))
                value.dormant = expired
                if expired { value.refreshToken = refresh; value.signInFile = file }
                if expired || value.isUsable(at: now) { found.append(value) }
            }
        }
        return merge(found)
    }
    /// The Go plan of the opencode.ai console account OpenCode is signed in to, read from its database: the active
    /// account's access token and organization. OpenCode refreshes the token itself; an expired one is not used.
    static func openCodeConsole(_ url: URL, now: Date) -> OpenAgentCredential? {
        guard FileManager.default.fileExists(atPath: url.path), let db = try? ReadOnlySQLite(url) else { return nil }
        var row: (id: String, token: String, url: String, expiry: String?, org: String, email: String?)?
        // OpenCode 2 keeps the sign-in as JSON in `credential` and rotates its token there; a row left in `account`
        // by an earlier version still looks unexpired but is refused, so it is only read when there is no credential.
        try? db.rows("SELECT value FROM credential WHERE integration_id = 'opencode' AND active = 1 LIMIT 1") { r in
            guard let value = ReadOnlySQLite.text(r, 0), let data = value.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], json["type"] as? String == "oauth",
                  let token = json["access"] as? String, let metadata = json["metadata"] as? [String: Any],
                  let url = metadata["server"] as? String, let id = metadata["accountID"] as? String,
                  let org = metadata["orgID"] as? String else { return }
            row = (id, token, url, (json["expires"] as? NSNumber)?.stringValue, org, metadata["email"] as? String)
        }
        if row == nil {
            try? db.rows("""
                SELECT a.id, a.access_token, a.url, a.token_expiry, s.active_org_id, a.email FROM account_state s
                JOIN account a ON a.id = s.active_account_id WHERE s.active_org_id IS NOT NULL LIMIT 1
                """) { r in
                guard let id = ReadOnlySQLite.text(r, 0), let token = ReadOnlySQLite.text(r, 1), let url = ReadOnlySQLite.text(r, 2),
                      let org = ReadOnlySQLite.text(r, 4) else { return }
                row = (id, token, url, ReadOnlySQLite.text(r, 3), org, ReadOnlySQLite.text(r, 5))
            }
        }
        // The token is only ever sent to opencode.ai, the host of the console it was issued by.
        guard let row, !row.token.isEmpty, !row.org.isEmpty, URL(string: row.url)?.scheme == "https",
              URL(string: row.url)?.host?.lowercased() == "opencode.ai" else { return nil }
        let expiry = row.expiry.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) }
        var value = credential(.go, token: row.token, client: "OpenCode", accountID: row.id, organization: row.org,
                               headers: ["x-opencode-org-id": row.org], expiresAt: expiry,
                               usageURL: URL(string: "https://opencode.ai/inference/go/v1/usage")!)
        value.accountLabel = row.email
        return value.isUsable(at: now) ? value : nil
    }

    static func kimiStorageName(_ service: OpenAgentCredential.Service) -> String {
        guard service == .kimiGlobal else { return "kimi-code" }
        let serialized = #"{"oauthHost":"https://auth.kimi.ai","baseUrl":"https://api.kimi.ai/coding/v1"}"#
        let hash = SHA256.hash(data: Data(serialized.utf8)).map { String(format: "%02x", $0) }.joined()
        return "kimi-code-env-" + hash.prefix(16)
    }

    static func merge(_ candidates: [OpenAgentCredential]) -> [OpenAgentCredential] {
        var values: [String: OpenAgentCredential] = [:]
        for candidate in candidates {
            if var existing = values[candidate.pool.id] {
                existing.clients.formUnion(candidate.clients)
                existing.expiresAt = [existing.expiresAt, candidate.expiresAt].compactMap { $0 }.min()
                values[candidate.pool.id] = existing
            }
            else { values[candidate.pool.id] = candidate }
        }
        return values.values.sorted { $0.pool.id < $1.pool.id }
    }
}
