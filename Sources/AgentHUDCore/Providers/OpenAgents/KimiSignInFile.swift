import Foundation

/// Renews the sign-in Kimi Code keeps in `credentials/<slot>.json` as its CLI does: under the CLI's own lock, from the
/// refresh token the file holds by then, and written back. Every renewal rotates the refresh token, and Kimi refuses the
/// one before it some hours later, so a successor held only in memory is lost with the process and leaves the HUD, and
/// the CLI, signed out.
struct KimiSignInFile: Sendable {
    typealias Renewal = OpenAgentQuotaClient.Renewal
    let url: URL
    var lock: KimiSignInLock {
        let slot = url.deletingPathExtension().lastPathComponent
        return .init(directory: url.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("oauth/\(slot).lock"))
    }

    /// - Parameters:
    ///   - known: the refresh token the file held when the sign-in was discovered.
    ///   - held: the one to renew with while the file still holds `known`: the same, or its successor where an earlier
    ///     renewal could not be saved.
    ///   - request: asks Kimi for new tokens.
    func renew(known: String, held: String, now: Date,
               request: @escaping @Sendable (String) async throws -> Renewal) async throws -> Renewal {
        // Not cut short with its caller: the old token is spent once the request is sent, so its answer has to be saved.
        try await Task { try await lock.withLock { try await renewLocked(known: known, held: held, now: now, request: request) } }.value
    }

    private func renewLocked(known: String, held: String, now: Date,
                             request: @Sendable (String) async throws -> Renewal) async throws -> Renewal {
        var stored = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
        // The CLI empties both tokens when it signs out or is refused.
        guard let access = stored["access_token"] as? String, !access.isEmpty,
              let current = stored["refresh_token"] as? String, !current.isEmpty else { throw ProviderHTTPError(status: 401) }
        let expiry = Date(timeIntervalSince1970: (stored["expires_at"] as? NSNumber)?.doubleValue ?? 0)
        // The CLI or another HUD renewed it, or signed in anew, while this one waited.
        if expiry > now.addingTimeInterval(60) {
            return .init(token: access, refreshToken: current, expiresAt: expiry, origin: .replaced)
        }
        // Nothing is renewed that could not be kept.
        let draft = try Draft(beside: url)
        defer { draft.discard() }
        let used = current == known ? held : current
        var fresh = try await request(used)
        stored["access_token"] = fresh.token
        stored["refresh_token"] = fresh.refreshToken ?? used
        stored["expires_at"] = Int(fresh.expiresAt.timeIntervalSince1970)
        stored["expires_in"] = Int(fresh.expiresAt.timeIntervalSince(now).rounded())
        if let scope = fresh.scope { stored["scope"] = scope }
        if let type = fresh.tokenType { stored["token_type"] = type }
        do {
            try draft.commit(JSONSerialization.data(withJSONObject: stored, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
            fresh.origin = current == known ? .saved : .replaced
        } catch { NSLog("[AgentHUD] Kimi sign-in could not be saved: %@", error.localizedDescription) }
        return fresh
    }

    /// The file's successor, opened before the renewal and moved into place whole, readable by the user only.
    private final class Draft {
        private let target: URL, path: String
        private var handle: FileHandle?
        init(beside target: URL) throws {
            self.target = target
            path = target.path + ".tmp.\(getpid()).\(UUID().uuidString.prefix(8).lowercased())"
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        func commit(_ data: Data) throws {
            guard let handle else { return }
            try handle.write(contentsOf: data + Data("\n".utf8))
            try handle.synchronize()
            try handle.close()
            self.handle = nil
            guard rename(path, target.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        /// Nothing is left to remove once committed.
        func discard() {
            try? handle?.close()
            handle = nil
            unlink(path)
        }
    }
}

/// The lock Kimi's CLI renews under, npm's proper-lockfile: a directory whose holder touches it while it works. One left
/// untouched for `staleAfter` belongs to a process that is gone.
struct KimiSignInLock: Sendable {
    struct Busy: LocalizedError {
        var errorDescription: String? { L10n.text("Kimi CLI 正在续期", "the Kimi CLI is renewing it") }
    }
    let directory: URL
    static let staleAfter: TimeInterval = 5
    var patience: TimeInterval = 15

    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        let holding = try await acquire()
        let path = directory.path
        let touching = Task.detached {
            while (try? await Task.sleep(for: .seconds(Self.staleAfter / 2))) != nil, Self.inode(path) == holding { utimes(path, nil) }
        }
        defer {
            touching.cancel()
            // Taken over as stale, such as after the Mac slept, it is another's to release.
            if Self.inode(path) == holding { rmdir(path) }
        }
        return try await body()
    }

    private func acquire() async throws -> ino_t {
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        let deadline = Date().addingTimeInterval(patience), path = directory.path
        while true {
            if mkdir(path, 0o777) == 0 {
                if let inode = Self.inode(path) { return inode }
            } else if errno != EEXIST {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            } else if let touched = Self.status(path)?.st_mtimespec,
                      Date().timeIntervalSince1970 - Double(touched.tv_sec) - Double(touched.tv_nsec) / 1e9 > Self.staleAfter {
                rmdir(path)
                continue
            }
            guard Date() < deadline else { throw Busy() }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private static func inode(_ path: String) -> ino_t? { status(path)?.st_ino }
    private static func status(_ path: String) -> stat? {
        var status = stat()
        return lstat(path, &status) == 0 ? status : nil
    }
}
