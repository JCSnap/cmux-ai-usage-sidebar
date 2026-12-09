import Foundation
import Darwin
import UsageModels

@_silgen_name("flock")
private func systemFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// What one provider read yields. A struct rather than a tuple so each client
/// can omit the fields its API does not return.
struct ProviderReading {
    var plan: String?
    var email: String?
    var windows: [UsageWindow]
    /// Pooled accounts, for a reading that covers a CLIProxyAPI pool. The
    /// collector derives `windows` from these, so a pool client leaves it empty.
    var members: [UsageAccount]? = nil
}

/// Reads one account. One implementation per agent CLI.
protocol UsageProviderClient: Sendable {
    func fetch(_ account: AccountConfig) async throws -> ProviderReading
}

// MARK: - Claude Code

/// Credential: login keychain, service `Claude Code-credentials[-<suffix>]`.
/// The suffix is derived by Claude Code from a non-default `CLAUDE_CONFIG_DIR`.
struct ClaudeClient: UsageProviderClient {
    func fetch(_ account: AccountConfig) async throws -> ProviderReading {
        guard let service = account.keychainService,
              let blob = Shell.keychainPassword(service: service),
              let object = try? JSONSerialization.jsonObject(with: Data(blob.utf8)),
              let root = object as? [String: Any]
        else { throw FetchError.noCredential }

        // A logged-out profile still has a keychain entry holding only `mcpOAuth`,
        // so the presence of the item is not proof of a login.
        guard let oauth = root.dict("claudeAiOauth"),
              let token = oauth.string("accessToken"), !token.isEmpty
        else { throw FetchError.noCredential }

        let (blocked, remaining) = await CooldownTracker.shared.isBlocked(account.id)
        if blocked {
            let minutes = Int(ceil(remaining / 60))
            throw FetchError.badStatus(429, "rate limited (cooling down for ~\(minutes)m to avoid resetting Anthropic window)")
        }

        let request = Http.get(Self.usageURL, headers: Self.usageHeaders(token: token))

        let (data, response) = try await Http.response(request)
        if response.statusCode == 429 {
            let headerRetryAfter = response.value(forHTTPHeaderField: "Retry-After")
                .map({ $0.trimmingCharacters(in: CharacterSet.whitespaces) })
                .flatMap(TimeInterval.init)
            let cooldown = (headerRetryAfter != nil && headerRetryAfter! > 0) ? headerRetryAfter! : 300
            await CooldownTracker.shared.block(account.id, for: cooldown)
            throw FetchError.badStatus(429, String(decoding: data, as: UTF8.self))
        }

        guard (200..<300).contains(response.statusCode) else {
            throw FetchError.badStatus(response.statusCode, String(decoding: data, as: UTF8.self))
        }

        await CooldownTracker.shared.clear(account.id)

        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FetchError.badPayload("not a JSON object")
        }
        return try Self.reading(from: payload)
    }

    static let usageURL = "https://api.anthropic.com/api/oauth/usage"

    /// The usage endpoint puts bare HTTP clients in a much stricter rate-limit
    /// bucket than Claude Code (anthropics/claude-code#30930), so the request
    /// names itself as Claude Code.
    static func usageHeaders(token: String) -> [String: String] {
        [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": "claude-code/\(claudeCodeVersion)",
        ]
    }

    /// The installed Claude Code version. The native installer links
    /// `~/.local/bin/claude` to `versions/<version>`, so the link target names
    /// it without starting a process. The fallback only has to look plausible.
    static let claudeCodeVersion: String = {
        let link = NSString(string: "~/.local/bin/claude").expandingTildeInPath
        let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) ?? ""
        let version = URL(fileURLWithPath: target).lastPathComponent
        return version.first?.isNumber == true ? version : "2.1.292"
    }()

    /// Converts a usage payload into windows. Team seats report no `seven_day`
    /// window, so a payload with only `five_hour` is still a full reading.
    static func reading(from payload: [String: Any]) throws -> ProviderReading {
        func window(_ key: String, _ label: String) -> UsageWindow? {
            guard let block = payload.dict(key) else { return nil }
            return UsageWindow(
                label: label,
                usedFraction: (block.double("utilization") ?? 0) / 100,
                resetsAt: block.string("resets_at").flatMap(Date.fromISO8601))
        }

        let windows = [window("five_hour", "5h"), window("seven_day", "7d")].compactMap { $0 }
        guard !windows.isEmpty else { throw FetchError.badPayload("no usage windows") }
        return ProviderReading(windows: windows)
    }
}

// MARK: - Codex

struct CodexCredential: Sendable {
    let accessToken: String
    let refreshToken: String?
    let accountID: String?
    let lastRefresh: Date?

    init(
        accessToken: String,
        refreshToken: String? = nil,
        accountID: String? = nil,
        lastRefresh: Date? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.accountID = accountID
        self.lastRefresh = lastRefresh
    }
}

struct CodexRefresh: Sendable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?

    init(accessToken: String, refreshToken: String? = nil, idToken: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.idToken = idToken
    }
}

/// Credential: plain file `$CODEX_HOME/auth.json`. No keychain involved, which
/// is why `CODEX_HOME` alone is enough to separate the two accounts.
///
/// ChatGPT access tokens last about ten days. Codex CLI refreshes them through
/// `auth.openai.com` and rotates the refresh token, so this client does the
/// same and writes the new session back before the next CLI process reads it.
struct CodexClient: UsageProviderClient {
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    private static let refreshSkew: TimeInterval = 5 * 60
    private static let lastRefreshLimit: TimeInterval = 8 * 24 * 60 * 60

    func fetch(_ account: AccountConfig) async throws -> ProviderReading {
        let home = (account.codexHome ?? "~/.codex").expandedPath
        let url = URL(fileURLWithPath: home).appendingPathComponent("auth.json")
        return try await Self.fetch(
            at: url, now: Date(), send: { try await Http.response($0) })
    }

    static func fetch(
        at url: URL,
        now: Date,
        send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> ProviderReading {
        let credential = try credential(at: url)
        return try await fetch(
            credential: credential, now: now, send: send,
            persist: { refresh in
                try persist(refresh: refresh, credential: credential, at: url, now: now)
            })
    }

    static func fetch(
        credential: CodexCredential,
        now: Date,
        send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse),
        persist: @Sendable (CodexRefresh) throws -> Void = { _ in }
    ) async throws -> ProviderReading {
        var accessToken = credential.accessToken
        var didRefresh = false
        if needsRefresh(credential, now: now), hasRefreshToken(credential) {
            let refreshed = try await refresh(credential, send: send)
            try persist(refreshed)
            accessToken = refreshed.accessToken
            didRefresh = true
        }

        var (data, response) = try await send(
            usageRequest(accessToken: accessToken, accountID: credential.accountID ?? ""))
        if response.statusCode == 401, !didRefresh, hasRefreshToken(credential) {
            let refreshed = try await refresh(credential, send: send)
            try persist(refreshed)
            accessToken = refreshed.accessToken
            (data, response) = try await send(
                usageRequest(accessToken: accessToken, accountID: credential.accountID ?? ""))
        }
        guard (200..<300).contains(response.statusCode) else {
            throw FetchError.badStatus(response.statusCode, statusDetail(data))
        }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FetchError.badPayload("not a JSON object")
        }
        return try reading(from: payload)
    }

    static func usageRequest(accessToken: String, accountID: String) -> URLRequest {
        Http.get(
            "https://chatgpt.com/backend-api/wham/usage",
            headers: [
                "Authorization": "Bearer \(accessToken)",
                "chatgpt-account-id": accountID,
                "Accept": "application/json",
            ])
    }

    static func refreshRequest(refreshToken: String) -> URLRequest {
        Http.jsonPost(
            "https://auth.openai.com/oauth/token",
            object: [
                "client_id": oauthClientID(),
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
            ])
    }

    static func oauthClientID() -> String {
        let override = ProcessInfo.processInfo.environment["CODEX_APP_SERVER_LOGIN_CLIENT_ID"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let override, !override.isEmpty { return override }
        return clientID
    }

    static func jwtExpiration(_ token: String) -> Date? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let pad = (4 - payload.count % 4) % 4
        payload += String(repeating: "=", count: pad)
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = object.double("exp")
        else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    static func needsRefresh(_ credential: CodexCredential, now: Date) -> Bool {
        if let expiresAt = jwtExpiration(credential.accessToken) {
            return expiresAt <= now.addingTimeInterval(refreshSkew)
        }
        guard let lastRefresh = credential.lastRefresh else { return false }
        return lastRefresh < now.addingTimeInterval(-lastRefreshLimit)
    }

    static func credential(in root: [String: Any]) -> CodexCredential? {
        guard let tokens = root.dict("tokens"),
              let accessToken = tokens.string("access_token"), !accessToken.isEmpty
        else { return nil }
        return CodexCredential(
            accessToken: accessToken,
            refreshToken: tokens.string("refresh_token"),
            accountID: tokens.string("account_id"),
            lastRefresh: root.string("last_refresh").flatMap(Date.fromISO8601))
    }

    static func credential(at url: URL) throws -> CodexCredential {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FetchError.noCredential
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw FetchError.badPayload("cannot read Codex auth.json")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw FetchError.badPayload("Codex auth.json is invalid JSON")
        }
        guard let root = object as? [String: Any] else {
            throw FetchError.badPayload("Codex auth.json is not a JSON object")
        }
        guard let credential = credential(in: root) else { throw FetchError.noCredential }
        return credential
    }

    /// Codex rotates refresh tokens. Re-read before writing so a CLI refresh
    /// that landed first is not overwritten with this process's older session.
    static func persist(
        refresh: CodexRefresh,
        credential: CodexCredential,
        at url: URL,
        now: Date
    ) throws {
        let data = try Data(contentsOf: url)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var tokens = root["tokens"] as? [String: Any]
        else { throw FetchError.badPayload("Codex auth.json changed shape during refresh") }

        if let storedRefresh = tokens.string("refresh_token"),
           storedRefresh != credential.refreshToken {
            return
        }

        tokens["access_token"] = refresh.accessToken
        if let refreshToken = refresh.refreshToken, !refreshToken.isEmpty {
            tokens["refresh_token"] = refreshToken
        }
        if let idToken = refresh.idToken, !idToken.isEmpty {
            tokens["id_token"] = idToken
        }
        root["tokens"] = tokens

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        root["last_refresh"] = formatter.string(from: now)

        let updated = try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try updated.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func reading(from payload: [String: Any]) throws -> ProviderReading {
        guard let limit = payload.dict("rate_limit") else {
            throw FetchError.badPayload("no rate_limit")
        }

        // The window length is reported in seconds and varies per plan, so the
        // label is derived rather than assumed: Plus gets one weekly window,
        // Education gets a 5-hour plus a weekly one.
        func window(_ key: String) -> UsageWindow? {
            guard let block = limit.dict(key) else { return nil }
            let seconds = block.int("limit_window_seconds") ?? 0
            let resetsAt = block.int("reset_at").map {
                Date(timeIntervalSince1970: TimeInterval($0))
            }
            return UsageWindow(
                label: label(forWindowSeconds: seconds),
                usedFraction: (block.double("used_percent") ?? 0) / 100,
                resetsAt: resetsAt)
        }

        let windows = [window("primary_window"), window("secondary_window")].compactMap { $0 }
        guard !windows.isEmpty else { throw FetchError.badPayload("no usage windows") }
        return ProviderReading(
            plan: payload.string("plan_type"), email: payload.string("email"), windows: windows)
    }

    static func label(forWindowSeconds seconds: Int) -> String {
        switch seconds {
        case 0: "—"
        case ..<3600: "\(max(1, seconds / 60))m"
        case ..<86_400: "\(seconds / 3600)h"
        default: "\(seconds / 86_400)d"
        }
    }

    private static func hasRefreshToken(_ credential: CodexCredential) -> Bool {
        guard let refreshToken = credential.refreshToken else { return false }
        return !refreshToken.isEmpty
    }

    private static func refresh(
        _ credential: CodexCredential,
        send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> CodexRefresh {
        guard let refreshToken = credential.refreshToken, !refreshToken.isEmpty else {
            throw FetchError.noCredential
        }
        let (data, response) = try await send(refreshRequest(refreshToken: refreshToken))
        guard (200..<300).contains(response.statusCode) else {
            throw FetchError.badStatus(response.statusCode, statusDetail(data))
        }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FetchError.badPayload("token refresh returned invalid JSON")
        }
        guard let accessToken = payload.string("access_token"), !accessToken.isEmpty else {
            throw FetchError.badPayload("token refresh returned no access_token")
        }
        return CodexRefresh(
            accessToken: accessToken,
            refreshToken: payload.string("refresh_token"),
            idToken: payload.string("id_token"))
    }

    private static func statusDetail(_ data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = object.dict("error")?.string("message"), !message.isEmpty {
            return message
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Grok

struct GrokCredential: Sendable {
    let storageKey: String
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date?
    let email: String?
    let issuer: String?
    let clientID: String?
}

struct GrokRefresh: Sendable {
    let accessToken: String
    let refreshToken: String?
    let expiresIn: TimeInterval?
}

/// Coordinates with Grok CLI's own advisory lock so a rotating refresh token
/// is consumed and replaced by only one process at a time.
final class GrokAuthFileLock: @unchecked Sendable {
    private let lockURL: URL
    private let stateLock = NSLock()
    private var descriptor: Int32
    private var heartbeat: Task<Void, Never>?

    private init(descriptor: Int32, lockURL: URL) {
        self.descriptor = descriptor
        self.lockURL = lockURL
    }

    static func acquire(
        for authURL: URL,
        onOpened: (@Sendable (URL) -> Void)? = nil
    ) async throws -> GrokAuthFileLock {
        let lockURL = URL(fileURLWithPath: authURL.path + ".lock")
        for _ in 0..<100 {
            let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else {
                throw FetchError.badPayload("cannot open Grok auth lock")
            }
            onOpened?(lockURL)

            if systemFlock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                let lock = GrokAuthFileLock(descriptor: descriptor, lockURL: lockURL)
                if lock.refreshHolderAndValidate() {
                    lock.startHeartbeat()
                    return lock
                }
                lock.release()
            } else {
                let lockError = errno
                Darwin.close(descriptor)
                guard lockError == EWOULDBLOCK || lockError == EAGAIN else {
                    throw FetchError.badPayload("cannot acquire Grok auth lock")
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw FetchError.badPayload("timed out waiting for Grok auth lock")
    }

    /// Updates the same PID:EPOCH holder record Grok uses, then verifies the
    /// locked descriptor is still the inode named by the lock path. Grok may
    /// unlink a stale lock while another process is opening it; that process
    /// must retry rather than continue holding an orphaned inode.
    func refreshHolderAndValidate() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard descriptor >= 0, descriptorMatchesPathLocked() else { return false }

        let holder = Data("\(getpid()):\(Int(Date().timeIntervalSince1970))".utf8)
        let wroteAll = holder.withUnsafeBytes { bytes in
            Darwin.pwrite(descriptor, bytes.baseAddress, bytes.count, 0) == bytes.count
        }
        guard wroteAll, Darwin.ftruncate(descriptor, off_t(holder.count)) == 0 else {
            return false
        }
        _ = Darwin.fsync(descriptor)
        return descriptorMatchesPathLocked()
    }

    func descriptorMatchesPath() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return descriptorMatchesPathLocked()
    }

    private func descriptorMatchesPathLocked() -> Bool {
        guard descriptor >= 0 else { return false }
        var descriptorInfo = Darwin.stat()
        var pathInfo = Darwin.stat()
        guard Darwin.fstat(descriptor, &descriptorInfo) == 0,
              Darwin.lstat(lockURL.path, &pathInfo) == 0
        else { return false }
        return descriptorInfo.st_dev == pathInfo.st_dev
            && descriptorInfo.st_ino == pathInfo.st_ino
    }

    private func startHeartbeat() {
        heartbeat = Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                _ = self.refreshHolderAndValidate()
            }
        }
    }

    func release() {
        heartbeat?.cancel()
        heartbeat = nil
        stateLock.lock()
        defer { stateLock.unlock() }
        guard descriptor >= 0 else { return }
        _ = systemFlock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

/// Credential: plain file `$GROK_HOME/auth.json`. The root is keyed by issuer
/// and client ID, with one OAuth session object beneath each key.
struct GrokClient: UsageProviderClient {
    private static let issuer = "https://auth.x.ai"

    func fetch(_ account: AccountConfig) async throws -> ProviderReading {
        let home = (account.grokHome ?? "~/.grok").expandedPath
        let url = URL(fileURLWithPath: home).appendingPathComponent("auth.json")
        return try await Self.fetch(
            at: url, now: Date(), send: { try await Http.response($0) })
    }

    static func fetch(
        at url: URL,
        now: Date,
        send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> ProviderReading {
        let lock = try await GrokAuthFileLock.acquire(for: url)
        defer { lock.release() }
        let credential = try Self.credential(at: url)
        return try await Self.fetch(
            credential: credential, now: now, send: send,
            persist: { refresh in
                guard lock.refreshHolderAndValidate() else {
                    throw FetchError.badPayload("Grok auth lock changed during refresh")
                }
                try Self.persist(refresh: refresh, credential: credential, at: url, now: now)
            })
    }

    static func fetch(
        credential: GrokCredential,
        now: Date,
        send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse),
        persist: @Sendable (GrokRefresh) throws -> Void = { _ in }
    ) async throws -> ProviderReading {
        var accessToken = credential.accessToken
        var didRefresh = false
        if credential.expiresAt.map({ $0 <= now.addingTimeInterval(300) }) == true {
            let refreshed = try await Self.refresh(credential, send: send)
            try persist(refreshed)
            accessToken = refreshed.accessToken
            didRefresh = true
        }

        var (billingData, response) = try await send(
            Self.billingRequest(accessToken: accessToken))
        if response.statusCode == 401, !didRefresh {
            let refreshed = try await Self.refresh(credential, send: send)
            try persist(refreshed)
            accessToken = refreshed.accessToken
            (billingData, response) = try await send(
                Self.billingRequest(accessToken: accessToken))
        }
        guard (200..<300).contains(response.statusCode) else {
            throw FetchError.badStatus(response.statusCode, "Grok billing request failed")
        }
        guard let payload = try JSONSerialization.jsonObject(with: billingData) as? [String: Any]
        else { throw FetchError.badPayload("not a JSON object") }
        if payload.dict("config")?.double("creditUsagePercent") != nil {
            return try Self.reading(from: payload, email: credential.email)
        }

        // Unified-billing accounts omit creditUsagePercent. Token-metered
        // plans still report used / monthlyLimit on the plain endpoint.
        // SuperGrok weekly credits report monthlyLimit 0; treat a missing
        // percent as 0 on the weekly window instead of failing the row.
        let (tokenData, tokenResponse) = try await send(
            Self.tokenBillingRequest(accessToken: accessToken))
        guard (200..<300).contains(tokenResponse.statusCode) else {
            throw FetchError.badStatus(
                tokenResponse.statusCode, "Grok token billing request failed")
        }
        guard let tokenPayload = try JSONSerialization.jsonObject(with: tokenData) as? [String: Any]
        else { throw FetchError.badPayload("not a JSON object") }
        if let limit = tokenPayload.dict("config")?.dict("monthlyLimit")?.double("val"),
           limit > 0 {
            return try Self.tokenReading(from: tokenPayload, email: credential.email)
        }
        if payload.dict("config")?.dict("currentPeriod") != nil {
            return try Self.reading(from: payload, email: credential.email)
        }
        throw FetchError.badPayload("no creditUsagePercent")
    }

    static func billingRequest(accessToken: String) -> URLRequest {
        Http.get(
            "https://cli-chat-proxy.grok.com/v1/billing?format=credits",
            headers: [
                "Authorization": "Bearer \(accessToken)",
                "Accept": "application/json",
            ])
    }

    static func tokenBillingRequest(accessToken: String) -> URLRequest {
        Http.get(
            "https://cli-chat-proxy.grok.com/v1/billing",
            headers: [
                "Authorization": "Bearer \(accessToken)",
                "Accept": "application/json",
            ])
    }

    static func refreshRequest(refreshToken: String, clientID: String) -> URLRequest {
        Http.form(
            "https://auth.x.ai/oauth2/token",
            fields: [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": clientID,
            ])
    }

    private static func refresh(
        _ credential: GrokCredential,
        send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> GrokRefresh {
        guard let refreshToken = credential.refreshToken, !refreshToken.isEmpty,
              let clientID = credential.clientID, !clientID.isEmpty
        else { throw FetchError.noCredential }
        let (data, response) = try await send(
            refreshRequest(refreshToken: refreshToken, clientID: clientID))
        guard (200..<300).contains(response.statusCode) else {
            throw FetchError.badStatus(response.statusCode, "Grok token refresh failed")
        }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FetchError.badPayload("token refresh returned invalid JSON")
        }
        guard let accessToken = payload.string("access_token"), !accessToken.isEmpty else {
            throw FetchError.badPayload("token refresh returned no access_token")
        }
        return GrokRefresh(
            accessToken: accessToken,
            refreshToken: payload.string("refresh_token"),
            expiresIn: payload.double("expires_in"))
    }

    static func credential(in root: [String: Any]) -> GrokCredential? {
        for key in root.keys.sorted() {
            guard let entry = root.dict(key),
                  entry.string("oidc_issuer") == issuer,
                  let accessToken = entry.string("key"), !accessToken.isEmpty
            else { continue }
            return GrokCredential(
                storageKey: key,
                accessToken: accessToken,
                refreshToken: entry.string("refresh_token"),
                expiresAt: entry.string("expires_at").flatMap(Date.fromISO8601),
                email: entry.string("email"),
                issuer: entry.string("oidc_issuer"),
                clientID: entry.string("oidc_client_id"))
        }
        return nil
    }

    static func credential(at url: URL) throws -> GrokCredential {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FetchError.noCredential
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw FetchError.badPayload("cannot read Grok auth.json")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw FetchError.badPayload("Grok auth.json is invalid JSON")
        }
        guard let root = object as? [String: Any] else {
            throw FetchError.badPayload("Grok auth.json is not a JSON object")
        }
        guard let credential = credential(in: root) else { throw FetchError.noCredential }
        return credential
    }

    /// Grok's OIDC server rotates refresh tokens. Preserve the fresh session in
    /// Grok's own entry so both the CLI and future daemon processes can use it.
    /// Re-read before writing to avoid replacing unrelated fields or a newer
    /// credential written concurrently by Grok itself.
    static func persist(
        refresh: GrokRefresh,
        credential: GrokCredential,
        at url: URL,
        now: Date
    ) throws {
        let data = try Data(contentsOf: url)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var entry = root[credential.storageKey] as? [String: Any]
        else { throw FetchError.badPayload("Grok auth.json changed shape during refresh") }

        if let storedRefresh = entry.string("refresh_token"),
           storedRefresh != credential.refreshToken {
            // Grok refreshed the same entry after we read it. Its value is
            // newer, so do not overwrite it with this response.
            return
        }

        entry["key"] = refresh.accessToken
        if let refreshToken = refresh.refreshToken, !refreshToken.isEmpty {
            entry["refresh_token"] = refreshToken
        }
        if let expiresIn = refresh.expiresIn {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            entry["expires_at"] = formatter.string(from: now.addingTimeInterval(expiresIn))
        }
        root[credential.storageKey] = entry

        let updated = try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try updated.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func reading(from payload: [String: Any], email: String?) throws -> ProviderReading {
        guard let config = payload.dict("config") else {
            throw FetchError.badPayload("no creditUsagePercent")
        }
        let usedPercent = config.double("creditUsagePercent")
        // Proto3 omits 0, so SuperGrok at the start of a week has a period
        // and no percent. Empty config is still an error.
        guard usedPercent != nil || config.dict("currentPeriod") != nil else {
            throw FetchError.badPayload("no creditUsagePercent")
        }
        let usedPercentValue = usedPercent ?? 0

        let period = config.dict("currentPeriod")
        let startsAt = period?.string("start").flatMap(Date.fromISO8601)
        let resetsAt = period?.string("end").flatMap(Date.fromISO8601)
        let label: String
        if let startsAt, let resetsAt, resetsAt > startsAt {
            label = CodexClient.label(
                forWindowSeconds: Int(resetsAt.timeIntervalSince(startsAt).rounded()))
        } else {
            label = "—"
        }

        return ProviderReading(
            email: email,
            windows: [UsageWindow(
                label: label,
                usedFraction: max(0, min(100, usedPercentValue)) / 100,
                resetsAt: resetsAt)])
    }

    /// Fallback shape from the plain billing endpoint. Unified-billing
    /// accounts report token counts and a monthly billing period here.
    static func tokenReading(from payload: [String: Any], email: String?) throws -> ProviderReading {
        guard let config = payload.dict("config"),
              let used = config.dict("used")?.double("val"),
              let limit = config.dict("monthlyLimit")?.double("val"), limit > 0
        else { throw FetchError.badPayload("no creditUsagePercent") }

        let startsAt = config.string("billingPeriodStart").flatMap(Date.fromISO8601)
        let resetsAt = config.string("billingPeriodEnd").flatMap(Date.fromISO8601)
        let label: String
        if let startsAt, let resetsAt, resetsAt > startsAt {
            label = CodexClient.label(
                forWindowSeconds: Int(resetsAt.timeIntervalSince(startsAt).rounded()))
        } else {
            label = "—"
        }

        return ProviderReading(
            email: email,
            windows: [UsageWindow(
                label: label,
                usedFraction: max(0, min(1, used / limit)),
                resetsAt: resetsAt)])
    }
}

// MARK: - Antigravity

/// Credential: macOS login keychain (`service: "gemini"`, `account: "antigravity"`,
/// stored by `agy` via `go-keyring`) for the default home, falling back to
/// `<home>/.gemini/antigravity-cli/antigravity-oauth-token` (which is also used
/// directly for custom `HOME` profiles). Note this is not `~/.gemini/oauth_creds.json`,
/// which belongs to gemini-cli and goes stale independently.
struct AntigravityClient: UsageProviderClient {
    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"
    static let tokenRelativePath = ".gemini/antigravity-cli/antigravity-oauth-token"
    private static let goKeyringPrefix = "go-keyring-base64:"

    func fetch(_ account: AccountConfig) async throws -> ProviderReading {
        let home = (account.home ?? "~").expandedPath
        guard let root = Self.readTokenJSON(home: home),
              let refreshToken = root.dict("token")?.string("refresh_token"),
              !refreshToken.isEmpty
        else { throw FetchError.noCredential }

        // The stored access token is short-lived and is usually already expired,
        // so refresh unconditionally rather than checking the expiry field.
        let accessToken = try await Self.refresh(refreshToken)

        // Antigravity CLI bills against daily-cloudcode-pa. `retrieveUserQuotaSummary`
        // returns grouped 5h/7d buckets, but omits `resetTime` on untouched buckets
        // and may omit the "Gemini Models" group. `retrieveUserQuota` returns
        // per-model buckets with `resetTime` but no window name, so merge it in
        // best-effort to backfill reset times and missing groups.
        let headers = [
            "Authorization": "Bearer \(accessToken)",
            "Content-Type": "application/json",
            "User-Agent": "antigravity/2.5.13 darwin/arm64",
        ]
        var request = Http.get(
            "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
            headers: headers)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)

        let payload = try await Http.json(request)
        var windows = try Self.parseWindows(from: payload)

        var quotaRequest = Http.get(
            "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota",
            headers: headers)
        quotaRequest.httpMethod = "POST"
        quotaRequest.httpBody = Data("{}".utf8)
        if let quotaPayload = try? await Http.json(quotaRequest) {
            windows = Self.mergeModelQuota(quotaPayload, into: windows)
        }

        return ProviderReading(
            email: root.string("id_token_email"),
            windows: windows)
    }

    /// Parses quota groups from `retrieveUserQuotaSummary` and orders windows
    /// within each group from shortest to longest (`5h` before `7d`).
    static func parseWindows(from payload: [String: Any]) throws -> [UsageWindow] {
        guard let groups = payload["groups"] as? [[String: Any]] else {
            throw FetchError.badPayload("no quota groups")
        }
        let windows: [UsageWindow] = groups.flatMap { group -> [UsageWindow] in
            let name = group.string("displayName") ?? "Models"
            let buckets = group["buckets"] as? [[String: Any]] ?? []
            return buckets.map { bucket in
                UsageWindow(
                    group: name,
                    label: Self.label(forWindow: bucket.string("window")),
                    usedFraction: 1 - (bucket.double("remainingFraction") ?? 1),
                    resetsAt: bucket.string("resetTime").flatMap(Date.fromISO8601))
            }
            .enumerated()
            .sorted { lhs, rhs in
                let lRank = windowOrder(lhs.element.label)
                let rRank = windowOrder(rhs.element.label)
                return lRank != rRank ? lRank < rRank : lhs.offset < rhs.offset
            }
            .map(\.element)
        }
        guard !windows.isEmpty else { throw FetchError.badPayload("no quota buckets") }
        return Self.sortByGroup(windows)
    }

    /// Merges per-model buckets from `retrieveUserQuota` into the summary
    /// windows: backfills missing `resetsAt` values on matching group windows and
    /// appends any missing model family (such as "Gemini Models").
    ///
    /// A per-model bucket does not name its window, so the window comes from
    /// the reset distance (see `label(forResetAt:now:)`).
    static func mergeModelQuota(
        _ quotaPayload: [String: Any],
        into summaryWindows: [UsageWindow],
        now: Date = Date()
    ) -> [UsageWindow] {
        guard let buckets = quotaPayload["buckets"] as? [[String: Any]], !buckets.isEmpty else {
            return Self.sortByGroup(summaryWindows)
        }

        struct FamilyQuota {
            var usedFraction: Double
            var resetsAt: Date?
        }

        var byFamily: [String: FamilyQuota] = [:]
        for bucket in buckets {
            guard let modelId = bucket.string("modelId"),
                  let family = Self.modelFamily(for: modelId)
            else { continue }
            let used = max(0, min(1, 1 - (bucket.double("remainingFraction") ?? 1)))
            let reset = bucket.string("resetTime").flatMap(Date.fromISO8601)
            if var existing = byFamily[family] {
                existing.usedFraction = max(existing.usedFraction, used)
                if let reset {
                    existing.resetsAt = existing.resetsAt.map { min($0, reset) } ?? reset
                }
                byFamily[family] = existing
            } else {
                byFamily[family] = FamilyQuota(usedFraction: used, resetsAt: reset)
            }
        }
        guard !byFamily.isEmpty else { return Self.sortByGroup(summaryWindows) }

        let familyByLower = Dictionary(
            uniqueKeysWithValues: byFamily.map { ($0.key.lowercased(), $0.value) })

        var merged = summaryWindows.map { window -> UsageWindow in
            guard window.resetsAt == nil,
                  let group = window.group?.lowercased(),
                  let family = familyByLower[group],
                  let resetsAt = family.resetsAt,
                  Self.label(forResetAt: resetsAt, now: now) == window.label
            else { return window }
            return UsageWindow(
                group: window.group,
                label: window.label,
                usedFraction: window.usedFraction,
                resetsAt: resetsAt)
        }

        let existingGroups = Set(merged.compactMap { $0.group?.lowercased() })
        for family in ["Gemini Models", "Claude and GPT models"] {
            guard !existingGroups.contains(family.lowercased()),
                  let quota = byFamily[family]
            else { continue }
            merged.append(UsageWindow(
                group: family,
                label: quota.resetsAt.map { Self.label(forResetAt: $0, now: now) }
                    ?? Self.label(forWindow: nil),
                usedFraction: quota.usedFraction,
                resetsAt: quota.resetsAt))
        }
        return Self.sortByGroup(merged)
    }

    /// Names the window of a per-model bucket from its reset distance.
    /// Each group has a 5-hour and a weekly window, and a 5-hour window cannot
    /// reset more than 5 hours away. An untouched bucket resets at now plus the
    /// full window, a few seconds past 5 hours, so allow one hour of slack.
    static func label(forResetAt resetsAt: Date, now: Date) -> String {
        resetsAt.timeIntervalSince(now) > 6 * 3600 ? "7d" : "5h"
    }

    private static func sortByGroup(_ windows: [UsageWindow]) -> [UsageWindow] {
        windows
            .enumerated()
            .sorted { lhs, rhs in
                let lRank = groupOrder(lhs.element.group)
                let rRank = groupOrder(rhs.element.group)
                return lRank != rRank ? lRank < rRank : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func groupOrder(_ group: String?) -> Int {
        switch group?.lowercased() {
        case let g? where g.contains("gemini"): 0
        case let g? where g.contains("claude") || g.contains("gpt"): 1
        default: 2
        }
    }

    private static func modelFamily(for modelId: String) -> String? {
        let lower = modelId.lowercased()
        if lower.hasPrefix("tab_") { return nil }
        if lower.hasPrefix("gemini") { return "Gemini Models" }
        if lower.hasPrefix("claude") || lower.hasPrefix("gpt") { return "Claude and GPT models" }
        return nil
    }

    private static func windowOrder(_ label: String) -> Int {
        switch label {
        case "5h": 0
        case "24h": 1
        case "7d": 2
        case "30d": 3
        default: 4
        }
    }

    /// Reads the Antigravity OAuth token JSON.
    ///
    /// Newer versions of `agy` store the default profile's token in the macOS
    /// login keychain and no longer keep the plaintext file on disk. Try the
    /// keychain first for the default home, then fall back to the file. Custom
    /// `HOME` profiles only read their own file so they do not alias the primary
    /// keychain entry.
    static func readTokenJSON(
        home: String,
        currentHome: String = NSHomeDirectory(),
        readKeychain: () -> String? = {
            Shell.keychainPassword(service: keychainService, account: keychainAccount)
        }
    ) -> [String: Any]? {
        let normalizedHome = URL(fileURLWithPath: home).standardizedFileURL.path
        let normalizedCurrent = URL(fileURLWithPath: currentHome).standardizedFileURL.path
        if normalizedHome == normalizedCurrent,
           let raw = readKeychain(),
           let data = decodeKeychainPayload(raw),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let refresh = root.dict("token")?.string("refresh_token"),
           !refresh.isEmpty {
            return root
        }
        let url = URL(fileURLWithPath: home).appendingPathComponent(tokenRelativePath)
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return root
    }

    /// Decodes a `go-keyring` keychain payload (`go-keyring-base64:<b64>`) or
    /// plain UTF-8 JSON into raw JSON bytes.
    static func decodeKeychainPayload(_ raw: String) -> Data? {
        if raw.hasPrefix(goKeyringPrefix) {
            let encoded = String(raw.dropFirst(goKeyringPrefix.count))
            return Data(base64Encoded: encoded)
        }
        return Data(raw.utf8)
    }

    /// Exchanges the stored refresh token for an access token.
    ///
    /// The OAuth client comes from the installed CLI rather than from source,
    /// and the binary holds more than one. Try each candidate: only the client
    /// that issued the token can refresh it, so the endpoint is the authority on
    /// which pair is right. Remember the winner so this happens once.
    static func refresh(_ refreshToken: String) async throws -> String {
        var lastError: Error = FetchError.noClientCredentials
        var tried: Set<AntigravityCredentials> = []
        for source in AntigravityCredentialStore.sources {
            for credentials in source() where tried.insert(credentials).inserted {
                do {
                    let refreshed = try await Http.json(Http.form(
                        "https://oauth2.googleapis.com/token",
                        fields: [
                            "client_id": credentials.clientID,
                            "client_secret": credentials.clientSecret,
                            "refresh_token": refreshToken,
                            "grant_type": "refresh_token",
                        ]))
                    guard let accessToken = refreshed.string("access_token") else {
                        throw FetchError.badPayload("token refresh returned no access_token")
                    }
                    AntigravityCredentialStore.remember(credentials)
                    return accessToken
                } catch let FetchError.badStatus(code, body) where isWrongClient(code, body) {
                    // Only a mismatched client is worth retrying. Any other
                    // failure repeats for every pair, so surface it rather than
                    // hide it behind three more identical requests.
                    lastError = FetchError.badStatus(code, body)
                    continue
                }
            }
        }
        throw lastError
    }

    static func isWrongClient(_ code: Int, _ body: String) -> Bool {
        code == 401 || (code == 400 && body.contains("invalid_client"))
    }

    /// Antigravity names its windows in words. Claude and Codex report window
    /// lengths, which become labels like "5h" and "7d". This maps the words to
    /// the same short form so one column width fits every provider.
    static func label(forWindow raw: String?) -> String {
        switch raw?.lowercased() {
        case "weekly", "week": "7d"
        case "daily", "day": "24h"
        case "monthly", "month": "30d"
        case let known?: known
        case nil: "—"
        }
    }
}

extension Date {
    /// Google and Anthropic both return ISO 8601, but only one includes
    /// fractional seconds, so try both shapes.
    static func fromISO8601(_ text: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }
}
