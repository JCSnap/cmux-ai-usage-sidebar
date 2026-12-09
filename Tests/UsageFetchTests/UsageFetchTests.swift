import Foundation
import Testing
import UsageModels
@testable import UsageFetch

@Test func windowLabelsDeriveFromSeconds() {
    #expect(CodexClient.label(forWindowSeconds: 18_000) == "5h")
    #expect(CodexClient.label(forWindowSeconds: 604_800) == "7d")
    #expect(CodexClient.label(forWindowSeconds: 3_600) == "1h")
    #expect(CodexClient.label(forWindowSeconds: 0) == "—")
}

private func unsignedJWT(exp: TimeInterval) -> String {
    func encode(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
    return "\(encode(["alg": "none"])).\(encode(["exp": Int(exp)])).sig"
}

private let codexUsageFixture = """
{"plan_type":"plus","email":"person@example.com","rate_limit":{
"primary_window":{"limit_window_seconds":604800,"used_percent":12,"reset_at":1787129987}}}
"""

private func codexCredential(accessToken: String, lastRefresh: Date? = nil) -> CodexCredential {
    CodexCredential(
        accessToken: accessToken, refreshToken: "codex-refresh",
        accountID: "acct-1", lastRefresh: lastRefresh)
}

@Test func codexRefreshRequestPostsJsonToOpenAI() throws {
    let request = CodexClient.refreshRequest(refreshToken: "codex-refresh")
    #expect(request.url?.absoluteString == "https://auth.openai.com/oauth/token")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

    let body = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? [String: Any]
    #expect(body?["grant_type"] as? String == "refresh_token")
    #expect(body?["refresh_token"] as? String == "codex-refresh")
    #expect(body?["client_id"] as? String == "app_EMoamEEZ73f0CkXaXp7hrann")
}

@Test func codexJwtExpirationReadsTheExpClaim() {
    let exp = Date(timeIntervalSince1970: 1_786_879_792)
    #expect(CodexClient.jwtExpiration(unsignedJWT(exp: exp.timeIntervalSince1970)) == exp)
    #expect(CodexClient.jwtExpiration("not-a-jwt") == nil)
}

@Test func expiredCodexJwtNeedsRefreshFiveMinutesBeforeExpiry() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let expiring = unsignedJWT(exp: now.addingTimeInterval(4 * 60).timeIntervalSince1970)
    let fresh = unsignedJWT(exp: now.addingTimeInterval(10 * 60).timeIntervalSince1970)
    #expect(CodexClient.needsRefresh(codexCredential(accessToken: expiring), now: now))
    #expect(!CodexClient.needsRefresh(codexCredential(accessToken: fresh), now: now))
}

@Test func staleCodexLastRefreshNeedsRefreshWhenJwtHasNoExp() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let stale = now.addingTimeInterval(-9 * 24 * 60 * 60)
    let recent = now.addingTimeInterval(-2 * 24 * 60 * 60)
    #expect(CodexClient.needsRefresh(
        CodexCredential(accessToken: "opaque", refreshToken: "r", lastRefresh: stale), now: now))
    #expect(!CodexClient.needsRefresh(
        CodexCredential(accessToken: "opaque", refreshToken: "r", lastRefresh: recent), now: now))
}

@Test func codexRefreshPersistsRotatedTokensAndLastRefresh() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let auth = root.appendingPathComponent("auth.json")
    let original: [String: Any] = [
        "auth_mode": "chatgpt",
        "OPENAI_API_KEY": NSNull(),
        "tokens": [
            "id_token": "old-id",
            "access_token": "old-access",
            "refresh_token": "old-refresh",
            "account_id": "acct-1",
        ],
        "last_refresh": "2026-08-06T11:29:53.571401Z",
    ]
    try JSONSerialization.data(withJSONObject: original).write(to: auth)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: auth.path)
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    try CodexClient.persist(
        refresh: CodexRefresh(
            accessToken: "new-access", refreshToken: "new-refresh", idToken: "new-id"),
        credential: CodexCredential(
            accessToken: "old-access", refreshToken: "old-refresh", accountID: "acct-1"),
        at: auth, now: now)

    let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as! [String: Any]
    let tokens = try #require(updated["tokens"] as? [String: Any])
    #expect(tokens["access_token"] as? String == "new-access")
    #expect(tokens["refresh_token"] as? String == "new-refresh")
    #expect(tokens["id_token"] as? String == "new-id")
    #expect(tokens["account_id"] as? String == "acct-1")
    #expect(updated["auth_mode"] as? String == "chatgpt")
    #expect((updated["last_refresh"] as? String).flatMap(Date.fromISO8601) == now)
    let attributes = try FileManager.default.attributesOfItem(atPath: auth.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func codexRefreshSkipsWriteWhenTheCliAlreadyRotatedTheToken() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let auth = root.appendingPathComponent("auth.json")
    let original: [String: Any] = ["tokens": [
        "access_token": "cli-access",
        "refresh_token": "cli-refresh",
        "account_id": "acct-1",
    ]]
    try JSONSerialization.data(withJSONObject: original).write(to: auth)

    try CodexClient.persist(
        refresh: CodexRefresh(accessToken: "daemon-access", refreshToken: "daemon-refresh"),
        credential: CodexCredential(accessToken: "old-access", refreshToken: "old-refresh"),
        at: auth, now: Date())

    let tokens = try #require(
        (JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as? [String: Any])?["tokens"]
            as? [String: Any])
    #expect(tokens["access_token"] as? String == "cli-access")
    #expect(tokens["refresh_token"] as? String == "cli-refresh")
}

@Test func expiredCodexTokenRefreshesBeforeUsage() async throws {
    let stub = GrokHTTPStub([
        .init(status: 200, body: #"{"access_token":"fresh-access","refresh_token":"fresh-refresh"}"#),
        .init(status: 200, body: codexUsageFixture),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let expired = unsignedJWT(exp: now.addingTimeInterval(-1).timeIntervalSince1970)

    let reading = try await CodexClient.fetch(
        credential: codexCredential(accessToken: expired), now: now,
        send: { try await stub.send($0) })

    #expect(reading.windows[0].usedFraction == 0.12)
    #expect(reading.plan == "plus")
    let requests = await stub.recordedRequests()
    #expect(requests.map { $0.url?.path } == ["/oauth/token", "/backend-api/wham/usage"])
    #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer fresh-access")
}

@Test func codexUsage401RefreshesAndRetriesExactlyOnce() async throws {
    let stub = GrokHTTPStub([
        .init(status: 401, body: #"{"error":{"code":"token_expired","message":"expired"}}"#),
        .init(status: 200, body: #"{"access_token":"fresh-access"}"#),
        .init(status: 200, body: codexUsageFixture),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let fresh = unsignedJWT(exp: now.addingTimeInterval(3_600).timeIntervalSince1970)

    _ = try await CodexClient.fetch(
        credential: codexCredential(accessToken: fresh), now: now,
        send: { try await stub.send($0) })

    let requests = await stub.recordedRequests()
    #expect(requests.map { $0.url?.path } == [
        "/backend-api/wham/usage", "/oauth/token", "/backend-api/wham/usage",
    ])
    #expect(requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer fresh-access")
}

@Test func codexUsageNon401DoesNotRefresh() async {
    let stub = GrokHTTPStub([.init(status: 503, body: "unavailable")])
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let fresh = unsignedJWT(exp: now.addingTimeInterval(3_600).timeIntervalSince1970)

    await #expect(throws: FetchError.self) {
        try await CodexClient.fetch(
            credential: codexCredential(accessToken: fresh), now: now,
            send: { try await stub.send($0) })
    }
    #expect(await stub.recordedRequests().count == 1)
}

@Test func codexUsageSecond401SurfacesWithoutAnotherRefresh() async {
    let stub = GrokHTTPStub([
        .init(status: 401, body: #"{"error":{"code":"token_expired"}}"#),
        .init(status: 200, body: #"{"access_token":"fresh-access"}"#),
        .init(status: 401, body: #"{"error":{"code":"token_expired","message":"still expired"}}"#),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let fresh = unsignedJWT(exp: now.addingTimeInterval(3_600).timeIntervalSince1970)

    await #expect(throws: FetchError.self) {
        try await CodexClient.fetch(
            credential: codexCredential(accessToken: fresh), now: now,
            send: { try await stub.send($0) })
    }
    #expect(await stub.recordedRequests().count == 3)
}

@Test func antigravityWindowWordsBecomeShortLabels() {
    // Antigravity says "weekly" where the others report a length. One column
    // width has to fit every provider, so the words normalise to the same form.
    #expect(AntigravityClient.label(forWindow: "weekly") == "7d")
    #expect(AntigravityClient.label(forWindow: "5h") == "5h")
    #expect(AntigravityClient.label(forWindow: nil) == "—")
    // An unknown word passes through rather than becoming "—": showing the raw
    // value is more useful than hiding that a new window kind appeared.
    #expect(AntigravityClient.label(forWindow: "hourly") == "hourly")
}

@Test func grokCredentialReadsTheStoredOidcSession() throws {
    let auth: [String: Any] = [
        "https://auth.x.ai::client": [
            "key": "access",
            "refresh_token": "refresh",
            "expires_at": "2026-08-07T21:26:17Z",
            "email": "person@example.com",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client",
        ]
    ]

    let credential = try #require(GrokClient.credential(in: auth))
    #expect(credential.accessToken == "access")
    #expect(credential.refreshToken == "refresh")
    #expect(credential.email == "person@example.com")
    #expect(credential.issuer == "https://auth.x.ai")
    #expect(credential.clientID == "client")
    #expect(credential.expiresAt != nil)
}

@Test func grokCredentialRejectsAnUnusableEntry() {
    #expect(GrokClient.credential(in: [:]) == nil)
    #expect(GrokClient.credential(in: ["entry": ["email": "person@example.com"]]) == nil)
}

@Test func grokCredentialRejectsTokensFromAnotherIssuer() {
    let auth: [String: Any] = [
        "a-https://other.example::client": [
            "key": "must-not-be-sent-to-xai",
            "refresh_token": "must-not-be-sent-to-xai",
            "oidc_issuer": "https://other.example",
            "oidc_client_id": "client",
        ],
        "z-https://auth.x.ai::client": [
            "key": "xai-access",
            "oidc_issuer": "https://auth.x.ai",
            "oidc_client_id": "client",
        ],
    ]
    #expect(GrokClient.credential(in: auth)?.accessToken == "xai-access")
    #expect(GrokClient.credential(in: ["entry": auth["a-https://other.example::client"]!]) == nil)
}

@Test func malformedGrokAuthIsAnErrorRatherThanSignedOut() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let auth = root.appendingPathComponent("auth.json")
    try Data("not json".utf8).write(to: auth)

    do {
        _ = try GrokClient.credential(at: auth)
        Issue.record("malformed auth.json unexpectedly parsed")
    } catch FetchError.badPayload {
        // Expected: the collector renders this as an error, not signedOut.
    } catch {
        Issue.record("malformed auth.json threw \(error) instead of badPayload")
    }
}

@Test func grokRefreshPersistsRotatedTokensAtomically() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let auth = root.appendingPathComponent("auth.json")
    let storageKey = "https://auth.x.ai::client"
    let original: [String: Any] = [storageKey: [
        "key": "old-access",
        "refresh_token": "old-refresh",
        "expires_at": "2026-08-01T00:00:00Z",
        "email": "person@example.com",
        "oidc_issuer": "https://auth.x.ai",
        "oidc_client_id": "client",
    ]]
    try JSONSerialization.data(withJSONObject: original).write(to: auth)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: auth.path)
    let credential = try GrokClient.credential(at: auth)
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    try GrokClient.persist(
        refresh: GrokRefresh(
            accessToken: "new-access", refreshToken: "new-refresh", expiresIn: 3_600),
        credential: credential, at: auth, now: now)

    let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as! [String: Any]
    let entry = try #require(updated[storageKey] as? [String: Any])
    #expect(entry["key"] as? String == "new-access")
    #expect(entry["refresh_token"] as? String == "new-refresh")
    #expect(entry["email"] as? String == "person@example.com")
    #expect((entry["expires_at"] as? String).flatMap(Date.fromISO8601) == now.addingTimeInterval(3_600))
    let attributes = try FileManager.default.attributesOfItem(atPath: auth.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func grokBillingConvertsTheWeeklyCreditWindow() throws {
    let payload: [String: Any] = ["config": [
        "creditUsagePercent": 42.0,
        "currentPeriod": [
            "type": "USAGE_PERIOD_TYPE_WEEKLY",
            "start": "2026-08-01T19:17:43.386846+00:00",
            "end": "2026-08-08T19:17:43.386846+00:00",
        ],
    ]]

    let reading = try GrokClient.reading(from: payload, email: "person@example.com")
    #expect(reading.email == "person@example.com")
    #expect(reading.windows.count == 1)
    #expect(reading.windows[0].label == "7d")
    #expect(reading.windows[0].usedFraction == 0.42)
    #expect(reading.windows[0].resetsAt != nil)
}

@Test func grokBillingClampsPercentAndToleratesAnUnknownPeriod() throws {
    let over: [String: Any] = ["config": ["creditUsagePercent": 142.0]]
    let under: [String: Any] = ["config": ["creditUsagePercent": -5.0]]

    #expect(try GrokClient.reading(from: over, email: nil).windows[0].usedFraction == 1)
    #expect(try GrokClient.reading(from: under, email: nil).windows[0].usedFraction == 0)
    #expect(try GrokClient.reading(from: over, email: nil).windows[0].label == "—")
    #expect(try GrokClient.reading(from: over, email: nil).windows[0].resetsAt == nil)
}

@Test func grokBillingRequiresAnAggregatePercentage() {
    #expect(throws: FetchError.self) {
        try GrokClient.reading(from: ["config": [:]], email: nil)
    }
}

@Test func grokBillingTreatsOmittedPercentAsZeroWhenPeriodExists() throws {
    // SuperGrok unified billing omits creditUsagePercent at 0 (proto default).
    let payload: [String: Any] = ["config": [
        "currentPeriod": [
            "type": "USAGE_PERIOD_TYPE_WEEKLY",
            "start": "2026-08-15T19:17:43.386846+00:00",
            "end": "2026-08-22T19:17:43.386846+00:00",
        ],
        "isUnifiedBillingUser": true,
    ]]

    let reading = try GrokClient.reading(from: payload, email: "person@example.com")
    #expect(reading.email == "person@example.com")
    #expect(reading.windows.count == 1)
    #expect(reading.windows[0].label == "7d")
    #expect(reading.windows[0].usedFraction == 0)
    #expect(reading.windows[0].resetsAt != nil)
}

@Test func grokTokenBillingConvertsCountsToAFraction() throws {
    let payload: [String: Any] = ["config": [
        "monthlyLimit": ["val": 15_000.0],
        "used": ["val": 4_829.0],
        "billingPeriodStart": "2026-08-01T00:00:00+00:00",
        "billingPeriodEnd": "2026-09-01T00:00:00+00:00",
    ]]

    let reading = try GrokClient.tokenReading(from: payload, email: "person@example.com")
    #expect(reading.email == "person@example.com")
    #expect(reading.windows.count == 1)
    #expect(reading.windows[0].label == "31d")
    #expect(abs(reading.windows[0].usedFraction - 4_829.0 / 15_000.0) < 0.0001)
    #expect(reading.windows[0].resetsAt != nil)
}

@Test func grokTokenBillingClampsOverageAndRequiresALimit() throws {
    let over: [String: Any] = ["config": [
        "monthlyLimit": ["val": 100.0], "used": ["val": 250.0],
    ]]
    let reading = try GrokClient.tokenReading(from: over, email: nil)
    #expect(reading.windows[0].usedFraction == 1)
    #expect(reading.windows[0].label == "—")

    #expect(throws: FetchError.self) {
        try GrokClient.tokenReading(from: ["config": ["used": ["val": 5.0]]], email: nil)
    }
    #expect(throws: FetchError.self) {
        try GrokClient.tokenReading(
            from: ["config": ["monthlyLimit": ["val": 0.0], "used": ["val": 5.0]]], email: nil)
    }
}

@Test func grokRequestTargetsTheCreditsEndpoint() {
    let request = GrokClient.billingRequest(accessToken: "access")
    #expect(request.url?.absoluteString
        == "https://cli-chat-proxy.grok.com/v1/billing?format=credits")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access")
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
}

@Test func grokRequestRefreshesThroughTheStoredOidcClient() throws {
    let request = GrokClient.refreshRequest(refreshToken: "refresh token", clientID: "client")
    #expect(request.url?.absoluteString == "https://auth.x.ai/oauth2/token")
    #expect(request.httpMethod == "POST")

    let body = try #require(request.httpBody)
    let fields = URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems
    let values = Dictionary(uniqueKeysWithValues: (fields ?? []).map { ($0.name, $0.value) })
    #expect(values["grant_type"] == "refresh_token")
    #expect(values["refresh_token"] == "refresh token")
    #expect(values["client_id"] == "client")
}

private actor GrokHTTPStub {
    struct Reply: Sendable {
        let status: Int
        let body: String
    }

    private var replies: [Reply]
    private var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw FetchError.badPayload("unexpected request") }
        let reply = replies.removeFirst()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status,
            httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(reply.body.utf8), response)
    }

    func recordedRequests() -> [URLRequest] { requests }
}

private let grokBillingFixture = """
{"config":{"creditUsagePercent":42,"currentPeriod":{
"start":"2026-08-01T19:17:43Z","end":"2026-08-08T19:17:43Z"}}}
"""

private func grokCredential(expiresAt: Date?) -> GrokCredential {
    GrokCredential(
        storageKey: "https://auth.x.ai::client",
        accessToken: "stored-access", refreshToken: "refresh", expiresAt: expiresAt,
        email: "person@example.com", issuer: "https://auth.x.ai", clientID: "client")
}

@Test func expiredGrokTokenRefreshesBeforeBilling() async throws {
    let stub = GrokHTTPStub([
        .init(status: 200, body: #"{"access_token":"fresh-access"}"#),
        .init(status: 200, body: grokBillingFixture),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    let reading = try await GrokClient.fetch(
        credential: grokCredential(expiresAt: now.addingTimeInterval(-1)), now: now,
        send: { try await stub.send($0) })

    #expect(reading.windows[0].usedFraction == 0.42)
    let requests = await stub.recordedRequests()
    #expect(requests.map { $0.url?.path } == ["/oauth2/token", "/v1/billing"])
    #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer fresh-access")
}

@Test func unifiedBillingFallsBackToTheTokenEndpoint() async throws {
    // A unified-billing account: the credits payload has a period but no
    // creditUsagePercent, so the client re-asks the plain endpoint.
    let stub = GrokHTTPStub([
        .init(status: 200, body: """
            {"config":{"currentPeriod":{"start":"2026-08-08T19:17:43Z",
            "end":"2026-08-15T19:17:43Z"},"isUnifiedBillingUser":true}}
            """),
        .init(status: 200, body: """
            {"config":{"monthlyLimit":{"val":15000},"used":{"val":4829},
            "billingPeriodStart":"2026-08-01T00:00:00+00:00",
            "billingPeriodEnd":"2026-09-01T00:00:00+00:00"}}
            """),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    let reading = try await GrokClient.fetch(
        credential: grokCredential(expiresAt: now.addingTimeInterval(3_600)), now: now,
        send: { try await stub.send($0) })

    #expect(abs(reading.windows[0].usedFraction - 4_829.0 / 15_000.0) < 0.0001)
    #expect(reading.windows[0].label == "31d")
    let requests = await stub.recordedRequests()
    #expect(requests.map { $0.url?.absoluteString } == [
        "https://cli-chat-proxy.grok.com/v1/billing?format=credits",
        "https://cli-chat-proxy.grok.com/v1/billing",
    ])
    #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer stored-access")
}

@Test func unifiedBillingWithZeroMonthlyLimitUsesTheWeeklyPeriod() async throws {
    // Live SuperGrok shape: credits has a weekly window and no percent,
    // tokens report monthlyLimit 0. Do not treat that as an error.
    let stub = GrokHTTPStub([
        .init(status: 200, body: """
            {"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY",
            "start":"2026-08-15T19:17:43.386846+00:00",
            "end":"2026-08-22T19:17:43.386846+00:00"},
            "isUnifiedBillingUser":true}}
            """),
        .init(status: 200, body: """
            {"config":{"monthlyLimit":{"val":0},"used":{"val":231},
            "billingPeriodStart":"2026-08-01T00:00:00+00:00",
            "billingPeriodEnd":"2026-09-01T00:00:00+00:00"}}
            """),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    let reading = try await GrokClient.fetch(
        credential: grokCredential(expiresAt: now.addingTimeInterval(3_600)), now: now,
        send: { try await stub.send($0) })

    #expect(reading.windows[0].usedFraction == 0)
    #expect(reading.windows[0].label == "7d")
    #expect(reading.windows[0].resetsAt != nil)
}

@Test func grokBilling401RefreshesAndRetriesExactlyOnce() async throws {
    let stub = GrokHTTPStub([
        .init(status: 401, body: "unauthorized"),
        .init(status: 200, body: #"{"access_token":"fresh-access"}"#),
        .init(status: 200, body: grokBillingFixture),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    _ = try await GrokClient.fetch(
        credential: grokCredential(expiresAt: now.addingTimeInterval(3_600)), now: now,
        send: { try await stub.send($0) })

    let requests = await stub.recordedRequests()
    #expect(requests.map { $0.url?.path } == ["/v1/billing", "/oauth2/token", "/v1/billing"])
    #expect(requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer fresh-access")
}

@Test func grokBillingNon401DoesNotRefresh() async {
    let stub = GrokHTTPStub([.init(status: 503, body: "unavailable")])
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    await #expect(throws: FetchError.self) {
        try await GrokClient.fetch(
            credential: grokCredential(expiresAt: now.addingTimeInterval(3_600)), now: now,
            send: { try await stub.send($0) })
    }
    #expect(await stub.recordedRequests().count == 1)
}

@Test func grokBillingSecond401SurfacesWithoutAnotherRefresh() async {
    let stub = GrokHTTPStub([
        .init(status: 401, body: "unauthorized"),
        .init(status: 200, body: #"{"access_token":"fresh-access"}"#),
        .init(status: 401, body: "still unauthorized"),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    await #expect(throws: FetchError.self) {
        try await GrokClient.fetch(
            credential: grokCredential(expiresAt: now.addingTimeInterval(3_600)), now: now,
            send: { try await stub.send($0) })
    }
    #expect(await stub.recordedRequests().count == 3)
}

@Test func duplicateGrokAccountsShareTheAuthRefreshLock() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let auth = root.appendingPathComponent("auth.json")
    let original: [String: Any] = ["https://auth.x.ai::client": [
        "key": "expired-access",
        "refresh_token": "old-refresh",
        "expires_at": "2026-08-01T00:00:00Z",
        "oidc_issuer": "https://auth.x.ai",
        "oidc_client_id": "client",
    ]]
    try JSONSerialization.data(withJSONObject: original).write(to: auth)
    let stub = GrokHTTPStub([
        .init(status: 200, body: #"{"access_token":"fresh-access","refresh_token":"fresh-refresh","expires_in":3600}"#),
        .init(status: 200, body: grokBillingFixture),
        .init(status: 200, body: grokBillingFixture),
    ])
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    async let first = GrokClient.fetch(
        at: auth, now: now, send: { try await stub.send($0) })
    async let second = GrokClient.fetch(
        at: auth, now: now, send: { try await stub.send($0) })
    let readings = try await [first, second]

    #expect(readings.allSatisfy { $0.windows[0].usedFraction == 0.42 })
    let requests = await stub.recordedRequests()
    #expect(requests.filter { $0.url?.path == "/oauth2/token" }.count == 1)
    #expect(requests.filter { $0.url?.path == "/v1/billing" }.count == 2)
}

private final class GrokLockReplacementHook: @unchecked Sendable {
    private let stateLock = NSLock()
    private var didReplace = false

    func replaceOnce(_ lockURL: URL) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !didReplace else { return }
        didReplace = true
        try? FileManager.default.removeItem(at: lockURL)
        try? Data("stale-holder".utf8).write(to: lockURL)
    }
}

@Test func grokAuthLockRetriesWhenTheCLIReplacesItsInode() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let auth = root.appendingPathComponent("auth.json")
    try Data("{}".utf8).write(to: auth)
    let hook = GrokLockReplacementHook()

    let lock = try await GrokAuthFileLock.acquire(for: auth, onOpened: hook.replaceOnce)
    defer { lock.release() }

    #expect(lock.descriptorMatchesPath())
    let holder = try String(contentsOf: auth.appendingPathExtension("lock"), encoding: .utf8)
    #expect(holder.split(separator: ":").first == Substring(String(getpid())))
}

@Test func everyClientPairIsTriedBecauseTheBinaryHoldsMoreThanOne() {
    // Nothing in the binary layout says which id belongs to which secret, so
    // every combination has to be a candidate.
    let pairs = AntigravityCredentialStore.pairs(
        ids: ["a.apps.googleusercontent.com", "b.apps.googleusercontent.com"],
        secrets: ["GOCSPX-one", "GOCSPX-two"])
    #expect(pairs.count == 4)
    #expect(pairs.first?.clientID == "a.apps.googleusercontent.com")
    #expect(Set(pairs.map(\.clientSecret)) == ["GOCSPX-one", "GOCSPX-two"])
}

@Test func scanKeepsTheFirstOfEachRepeatedMatch() {
    // grep prints one line per hit, and a binary repeats the same string.
    #expect(AntigravityCredentialStore.distinctLines("a\nb\na\nc\n") == ["a", "b", "c"])
    #expect(AntigravityCredentialStore.distinctLines("") == [])
}

@Test func onlyAClientMismatchIsWorthRetrying() {
    // A wrong pair must fall through to the next candidate. Anything else
    // repeats for every pair, so it should surface instead of being retried.
    #expect(AntigravityClient.isWrongClient(400, "{\"error\":\"invalid_client\"}"))
    #expect(AntigravityClient.isWrongClient(401, ""))
    #expect(!AntigravityClient.isWrongClient(400, "{\"error\":\"invalid_grant\"}"))
    #expect(!AntigravityClient.isWrongClient(503, "backend error"))
}

@Test func antigravityDecodesGoKeyringBase64AndPlainJson() throws {
    let json = #"{"token":{"refresh_token":"rt-1"},"id_token_email":"u@example.com"}"#
    let encoded = "go-keyring-base64:" + Data(json.utf8).base64EncodedString()

    let decoded = try #require(AntigravityClient.decodeKeychainPayload(encoded))
    #expect(String(decoding: decoded, as: UTF8.self) == json)

    let plain = try #require(AntigravityClient.decodeKeychainPayload(json))
    #expect(String(decoding: plain, as: UTF8.self) == json)

    #expect(AntigravityClient.decodeKeychainPayload("go-keyring-base64:%%%invalid%%%") == nil)
}

@Test func antigravityReadsKeychainForDefaultHomeAndFileForCustomHome() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let defaultHome = tmp.appendingPathComponent("home")
    let customHome = tmp.appendingPathComponent("home-2")

    let fileJSON = #"{"token":{"refresh_token":"from-file"},"id_token_email":"file@example.com"}"#
    let kcJSON = #"{"token":{"refresh_token":"from-keychain"},"id_token_email":"kc@example.com"}"#
    let kcPayload = "go-keyring-base64:" + Data(kcJSON.utf8).base64EncodedString()

    for dir in [defaultHome, customHome] {
        let tokenURL = dir.appendingPathComponent(AntigravityClient.tokenRelativePath)
        try FileManager.default.createDirectory(
            at: tokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(fileJSON.utf8).write(to: tokenURL)
    }

    // Default home prefers keychain over disk file.
    let fromKC = AntigravityClient.readTokenJSON(
        home: defaultHome.path, currentHome: defaultHome.path, readKeychain: { kcPayload })
    #expect(fromKC?.dict("token")?.string("refresh_token") == "from-keychain")

    // Default home falls back to disk file when keychain is absent.
    let fallback = AntigravityClient.readTokenJSON(
        home: defaultHome.path, currentHome: defaultHome.path, readKeychain: { nil })
    #expect(fallback?.dict("token")?.string("refresh_token") == "from-file")

    // Custom home never reads the global login keychain.
    let custom = AntigravityClient.readTokenJSON(
        home: customHome.path, currentHome: defaultHome.path, readKeychain: { kcPayload })
    #expect(custom?.dict("token")?.string("refresh_token") == "from-file")
}

@Test func antigravityOrdersFiveHourBeforeWeeklyPerGroup() throws {
    let payload: [String: Any] = [
        "groups": [
            [
                "displayName": "Gemini Models",
                "buckets": [
                    ["window": "weekly", "remainingFraction": 0.96],
                    ["window": "5h", "remainingFraction": 0.88],
                ],
            ],
        ],
    ]
    let windows = try AntigravityClient.parseWindows(from: payload)
    #expect(windows.map(\.label) == ["5h", "7d"])
    #expect(windows.map(\.group) == ["Gemini Models", "Gemini Models"])
}

@Test func antigravityMergesModelQuotaResetTimesAndMissingGeminiGroup() throws {
    let summary = try AntigravityClient.parseWindows(from: [
        "groups": [
            [
                "displayName": "Claude and GPT models",
                "buckets": [
                    ["window": "weekly", "remainingFraction": 1.0],
                    ["window": "5h", "remainingFraction": 1.0],
                ],
            ],
        ],
    ])
    let quota: [String: Any] = [
        "buckets": [
            ["modelId": "claude-opus-5-5-high", "remainingFraction": 1.0, "resetTime": "2026-12-03T11:41:32Z"],
            ["modelId": "gemini-4-hydrogen-sonar", "remainingFraction": 0.87, "resetTime": "2026-12-03T11:01:31Z"],
            ["modelId": "gemini-3-flash", "remainingFraction": 0.90, "resetTime": "2026-12-03T11:05:00Z"],
            ["modelId": "tab_flash_lite_preview", "remainingFraction": 1.0],
        ],
    ]
    let now = try #require(Date.fromISO8601("2026-12-03T08:00:00Z"))
    let merged = AntigravityClient.mergeModelQuota(quota, into: summary, now: now)
    #expect(merged.count == 3)
    #expect(merged[0].group == "Gemini Models")
    #expect(merged[0].label == "5h")
    #expect(merged[0].usedPercent == 13)
    #expect(merged[0].resetsAt == Date.fromISO8601("2026-12-03T11:01:31Z"))
    #expect(merged[1].group == "Claude and GPT models")
    #expect(merged[1].label == "5h")
    #expect(merged[1].resetsAt == Date.fromISO8601("2026-12-03T11:41:32Z"))
    #expect(merged[2].group == "Claude and GPT models")
    #expect(merged[2].label == "7d")
    #expect(merged[2].resetsAt == nil)
}

@Test func antigravityMergeDoesNotDuplicateExistingGeminiGroupOrOverwriteReset() throws {
    let existingReset = try #require(Date.fromISO8601("2026-12-03T10:00:00Z"))
    let summary = [
        UsageWindow(group: "Gemini Models", label: "5h", usedFraction: 0.2, resetsAt: existingReset),
        UsageWindow(group: "Gemini Models", label: "7d", usedFraction: 0.1, resetsAt: nil),
    ]
    let quota: [String: Any] = [
        "buckets": [
            ["modelId": "gemini-4-hydrogen-sonar", "remainingFraction": 0.87, "resetTime": "2026-12-03T11:01:31Z"],
        ],
    ]
    let now = try #require(Date.fromISO8601("2026-12-03T08:00:00Z"))
    let merged = AntigravityClient.mergeModelQuota(quota, into: summary, now: now)
    #expect(merged.count == 2)
    #expect(merged[0].resetsAt == existingReset)
    #expect(merged[1].resetsAt == nil)
}

@Test func antigravityLabelsGeminiFallbackByResetDistance() throws {
    // Shape captured from a live account on 2026-12-09: the summary has no
    // Gemini group, and per-model buckets carry a reset time but no window.
    let summary = try AntigravityClient.parseWindows(from: [
        "groups": [
            [
                "displayName": "Claude and GPT models",
                "buckets": [
                    ["bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 1.0],
                    ["bucketId": "3p-5h", "window": "5h", "remainingFraction": 1.0],
                ],
            ],
        ],
    ])
    let quota: [String: Any] = [
        "buckets": [
            ["modelId": "claude-opus-5-5-high", "remainingFraction": 1.0,
             "resetTime": "2026-12-09T13:25:25Z", "tokenType": "WTUS"],
            ["modelId": "gemini-3-flash", "remainingFraction": 0.16525626,
             "resetTime": "2026-12-13T10:22:52Z", "tokenType": "WTUS"],
            ["modelId": "gemini-4-hydrogen-sonar", "remainingFraction": 0.16525626,
             "resetTime": "2026-12-13T10:22:52Z", "tokenType": "WTUS"],
            ["modelId": "tab_flash_lite_preview", "remainingFraction": 1.0, "tokenType": "WTUS"],
        ],
    ]
    let now = try #require(Date.fromISO8601("2026-12-09T08:25:10Z"))
    let merged = AntigravityClient.mergeModelQuota(quota, into: summary, now: now)
    #expect(merged.map(\.group) == ["Gemini Models", "Claude and GPT models", "Claude and GPT models"])
    #expect(merged.map(\.label) == ["7d", "5h", "7d"])
    #expect(merged[0].usedPercent == 83)
    #expect(merged[0].resetsAt == Date.fromISO8601("2026-12-13T10:22:52Z"))
    // An untouched 5h bucket resets just over 5 hours away and stays 5h.
    #expect(merged[1].resetsAt == Date.fromISO8601("2026-12-09T13:25:25Z"))
    // A 5h reset time never lands on the weekly window.
    #expect(merged[2].resetsAt == nil)
}

@Test func usedPercentClampsAndRounds() {
    #expect(UsageWindow(label: "5h", usedFraction: 0.094).usedPercent == 9)
    #expect(UsageWindow(label: "5h", usedFraction: 1.4).usedPercent == 100)
    #expect(UsageWindow(label: "5h", usedFraction: -0.2).usedPercent == 0)
}

@Test func worstWindowPicksTheFullestOne() {
    let account = UsageAccount(
        id: "cc1", provider: .claude, displayName: "cc1", state: .ok,
        windows: [
            UsageWindow(label: "5h", usedFraction: 0.09),
            UsageWindow(label: "7d", usedFraction: 0.62),
        ])
    #expect(account.worstWindow?.label == "7d")
}

@Test func iso8601ParsesBothFractionalAndPlainForms() {
    // Anthropic sends fractional seconds; Google does not.
    #expect(Date.fromISO8601("2026-08-06T20:00:00.027245+00:00") != nil)
    #expect(Date.fromISO8601("2026-08-03T14:02:16Z") != nil)
    #expect(Date.fromISO8601("not a date") == nil)
}

@Test func snapshotSurvivesAWireRoundTrip() throws {
    let snapshot = UsageSnapshot(generatedAt: Date(timeIntervalSince1970: 1_785_575_910), accounts: [
        UsageAccount(
            id: "agy1", provider: .antigravity, displayName: "agy1", state: .ok,
            windows: [UsageWindow(group: "Gemini Models", label: "weekly", usedFraction: 0.0135)]),
        UsageAccount(
            id: "grok", provider: .grok, displayName: "grok", plan: "SuperGrok",
            email: "person@example.com", state: .ok,
            windows: [UsageWindow(label: "7d", usedFraction: 0.42)]),
        UsageAccount(id: "cc2", provider: .claude, displayName: "cc2", state: .signedOut),
    ])
    let data = try UsageSnapshot.encoder().encode(snapshot)
    let decoded = try UsageSnapshot.decoder().decode(UsageSnapshot.self, from: data)
    #expect(decoded == snapshot)
    #expect(decoded.accounts[0].windows[0].group == "Gemini Models")
    #expect(decoded.accounts[1].provider == .grok)
    #expect(decoded.accounts[1].windows[0].usedFraction == 0.42)
    #expect(decoded.accounts[2].state == .signedOut)
}

@Test func snapshotStoreStartsWithACompletedCollection() async throws {
    let initial = UsageSnapshot(
        generatedAt: Date(timeIntervalSince1970: 1_785_575_910),
        accounts: [UsageAccount(
            id: "grok", provider: .grok, displayName: "grok", state: .ok,
            windows: [UsageWindow(label: "7d", usedFraction: 1)])])

    let store = SnapshotStore(initial: initial)
    let decoded = try UsageSnapshot.decoder().decode(
        UsageSnapshot.self, from: await store.body())

    #expect(decoded == initial)
    #expect(await store.snapshot() == initial)

    let updated = UsageSnapshot(
        generatedAt: Date(timeIntervalSince1970: 1_785_576_000),
        accounts: [])
    await store.update(updated)
    #expect(await store.snapshot() == updated)
    let decodedUpdated = try UsageSnapshot.decoder().decode(
        UsageSnapshot.self, from: await store.body())
    #expect(decodedUpdated == updated)
}

@Test func snapshotStorePersistsAndLoadsFromDisk() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: tmp) }

    let initial = UsageSnapshot(
        generatedAt: Date(timeIntervalSince1970: 1_785_575_910),
        accounts: [UsageAccount(
            id: "cc1", provider: .claude, displayName: "cc1", state: .ok,
            windows: [UsageWindow(label: "5h", usedFraction: 0.5)])])

    #expect(SnapshotStore.loadCache(from: tmp) == nil)
    SnapshotStore.saveCache(initial, to: tmp)

    let loaded = SnapshotStore.loadCache(from: tmp)
    #expect(loaded == initial)

    let store = SnapshotStore(initial: initial, cachePath: tmp)
    let updated = UsageSnapshot(
        generatedAt: Date(timeIntervalSince1970: 1_785_576_000),
        accounts: [])
    await store.update(updated)

    let reloaded = SnapshotStore.loadCache(from: tmp)
    #expect(reloaded == updated)
}

@Test func keychainDumpYieldsEveryClaudeProfile() {
    // A trimmed `security dump-keychain` listing. Each item prints one
    // attribute per line, and unrelated items share the same shape.
    let dump = """
        attributes:
            "svce"<blob>="Claude Code-credentials-1a2b3c"
            "acct"<blob>="jane"
        attributes:
            "svce"<blob>="Claude Code-credentials"
        attributes:
            "svce"<blob>="Chrome Safe Storage"
        """
    // The default profile has no suffix, and it sorts first so it becomes
    // "claude" rather than "claude-2".
    #expect(Discovery.claudeServices(inKeychainDump: dump)
        == ["Claude Code-credentials", "Claude Code-credentials-1a2b3c"])
}

@Test func discoveredAccountsAreNamedInAStableOrder() {
    let accounts = Discovery.claudeAccounts(
        services: ["Claude Code-credentials", "Claude Code-credentials-1a2b3c"])
    #expect(accounts.map(\.id) == ["claude", "claude-2"])
    #expect(accounts.allSatisfy { $0.keychainService != nil })
}

@Test func discoveredPathsAreWrittenBackInTildeForm() {
    // The config file is meant to be read and edited, so an absolute home path
    // would be noise.
    let codex = Discovery.codexAccounts(
        directories: ["/Users/jane/.codex", "/Users/jane/.codex-work"], home: "/Users/jane")
    #expect(codex.map(\.codexHome) == ["~/.codex", "~/.codex-work"])

    let antigravity = Discovery.antigravityAccounts(
        homes: ["/Users/jane", "/Users/jane/.agy-home-2"], home: "/Users/jane")
    #expect(antigravity.map(\.home) == ["~", "~/.agy-home-2"])
    #expect(antigravity.map(\.id) == ["antigravity", "antigravity-2"])
}

@Test func discoveredGrokPathsAreStableAndUseTildes() {
    let accounts = Discovery.grokAccounts(
        directories: ["/Users/jane/.grok", "/Users/jane/.grok-work"],
        home: "/Users/jane")
    #expect(accounts.map(\.id) == ["grok", "grok-2"])
    #expect(accounts.map(\.grokHome) == ["~/.grok", "~/.grok-work"])
}

@Test func grokDiscoveryRequiresAnAuthFile() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent(".grok", isDirectory: true),
        withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent(".grok-empty", isDirectory: true),
        withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: root.appendingPathComponent(".grok/auth.json"))

    #expect(Discovery.grokDirectories(home: root.path) == [root.path + "/.grok"])
}

@Test func configMigrationAddsDiscoveredGrokWithoutRenamingExistingAccounts() {
    var config = Config(
        configVersion: nil,
        accounts: [AccountConfig(
            id: "work", provider: .codex, displayName: "Work Codex", codexHome: "~/.codex")])
    let discovered = [AccountConfig(
        id: "grok", provider: .grok, displayName: "grok", grokHome: "~/.grok")]

    let migrated = config.migrateIfNeeded(discovered: discovered)
    #expect(migrated)
    #expect(config.configVersion == Config.currentVersion)
    #expect(config.accounts.map(\.id) == ["work", "grok"])
    #expect(config.accounts[0].displayName == "Work Codex")
    let migratedAgain = config.migrateIfNeeded(discovered: discovered)
    #expect(!migratedAgain)
    #expect(config.accounts.map(\.id) == ["work", "grok"])
}

@Test func configMigrationDoesNotDuplicateAManuallyConfiguredGrokAccount() {
    var config = Config(
        configVersion: nil,
        accounts: [AccountConfig(
            id: "xai", provider: .grok, displayName: "Personal", grokHome: "~/.grok")])
    let discovered = [AccountConfig(
        id: "grok", provider: .grok, displayName: "grok", grokHome: "~/.grok")]

    let migrated = config.migrateIfNeeded(discovered: discovered)
    #expect(migrated)
    #expect(config.accounts.count == 1)
    #expect(config.accounts[0].id == "xai")
}

@Test func discoveryFindsNothingWhenNoAgentIsInstalled() {
    // An empty result must stay empty rather than fall back to an invented
    // account, because a phantom account reads as a broken login in the sidebar.
    #expect(Discovery.claudeServices(inKeychainDump: "") == [])
    #expect(Discovery.accounts(home: "/nonexistent-home").isEmpty
        || !Discovery.accounts(home: "/nonexistent-home").contains { $0.provider != .claude })
}

// MARK: - Transient status retry

private func httpResponse(_ status: Int, retryAfter: String? = nil) -> HTTPURLResponse {
    var headers: [String: String] = [:]
    if let retryAfter { headers["Retry-After"] = retryAfter }
    return HTTPURLResponse(
        url: URL(string: "https://api.anthropic.com/api/oauth/usage")!,
        statusCode: status, httpVersion: nil, headerFields: headers)!
}

@Test func rateLimitAndServerErrorsAreWorthAnotherTry() {
    #expect(Http.isTransient(429))
    #expect(Http.isTransient(503))
    #expect(!Http.isTransient(200))
    #expect(!Http.isTransient(401))
    #expect(!Http.isTransient(404))
}

@Test func backoffRejectsRetryAfterLargerThanCeiling() {
    #expect(Http.backoff(retryAfter: nil, attempt: 1) == 1)
    #expect(Http.backoff(retryAfter: nil, attempt: 2) == 2)
    #expect(Http.backoff(retryAfter: "3", attempt: 1) == 3)
    // When the vendor asks to wait 600s or 1400s, do not retry immediately.
    #expect(Http.backoff(retryAfter: "600", attempt: 1) == nil)
    #expect(Http.backoff(retryAfter: "1400", attempt: 1) == nil)
    // A date-form or malformed header falls back to the plain schedule.
    #expect(Http.backoff(retryAfter: "Wed, 21 Oct 2026 07:28:00 GMT", attempt: 2) == 2)
}

@Test func aLongRetryAfterBailsImmediatelyWithoutRetrying() async throws {
    let sent = Counter()
    let (_, response) = try await Http.retrying(
        URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!),
        sleep: { _ in },
        send: { _ in
            _ = await sent.next()
            return (Data("limited".utf8), httpResponse(429, retryAfter: "1400"))
        })

    #expect(await sent.count == 1)
    #expect(response.statusCode == 429)
}

@Test func cooldownTrackerBlocksUntilTimeElapses() async {
    let tracker = CooldownTracker()
    let now = Date(timeIntervalSince1970: 1_000_000)

    #expect(await !tracker.isBlocked("cc1", now: now).blocked)
    await tracker.block("cc1", for: 60, now: now)

    let (blocked1, rem1) = await tracker.isBlocked("cc1", now: now.addingTimeInterval(10))
    #expect(blocked1)
    #expect(rem1 == 50)

    let (blocked2, _) = await tracker.isBlocked("cc1", now: now.addingTimeInterval(61))
    #expect(!blocked2)
}

@Test func aRateLimitedCallIsRetriedAndThenSucceeds() async throws {
    let sent = Counter()
    let (data, response) = try await Http.retrying(
        URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!),
        sleep: { _ in },
        send: { _ in
            let attempt = await sent.next()
            return attempt == 1
                ? (Data("limited".utf8), httpResponse(429, retryAfter: "1"))
                : (Data("{\"five_hour\":{}}".utf8), httpResponse(200))
        })

    #expect(await sent.count == 2)
    #expect(response.statusCode == 200)
    #expect(String(decoding: data, as: UTF8.self) == "{\"five_hour\":{}}")
}

@Test func aPersistentRateLimitStopsAtTheAttemptLimit() async throws {
    let sent = Counter()
    let (_, response) = try await Http.retrying(
        URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!),
        sleep: { _ in },
        send: { _ in
            _ = await sent.next()
            return (Data("limited".utf8), httpResponse(429))
        })

    #expect(await sent.count == Http.attempts)
    #expect(response.statusCode == 429)
}

@Test func anUnauthorizedCallIsNotRetried() async throws {
    let sent = Counter()
    let (_, response) = try await Http.retrying(
        URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!),
        sleep: { _ in },
        send: { _ in
            _ = await sent.next()
            return (Data(), httpResponse(401))
        })

    #expect(await sent.count == 1)
    #expect(response.statusCode == 401)
}

private actor Counter {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

// MARK: - Stale carry-over

private let cc1 = AccountConfig(
    id: "cc1", provider: .claude, displayName: "cc1",
    keychainService: "Claude Code-credentials")

private func goodRead(at: Date) -> UsageAccount {
    UsageAccount(
        id: "cc1", provider: .claude, displayName: "cc1", plan: "max",
        email: "person@example.com", state: .ok,
        windows: [UsageWindow(label: "5h", usedFraction: 0.2)], updatedAt: at)
}

@Test func aFailedReadKeepsRecentNumbersInsteadOfBlankingTheRow() {
    let read = Date(timeIntervalSince1970: 1_785_575_910)
    let account = UsageCollector.failed(
        cc1, earlier: goodRead(at: read), now: read.addingTimeInterval(300),
        detail: "HTTP 429: rate_limit_error")

    #expect(account.state == .stale)
    #expect(account.windows.first?.usedFraction == 0.2)
    #expect(account.plan == "max")
    #expect(account.email == "person@example.com")
    #expect(account.detail == "HTTP 429: rate_limit_error")
    // The age is the last good read, not this failure, so repeated failures
    // walk towards the limit rather than renewing the numbers forever.
    #expect(account.updatedAt == read)
}

@Test func numbersOlderThanTheStaleLimitGiveWayToTheError() {
    let read = Date(timeIntervalSince1970: 1_785_575_910)
    let account = UsageCollector.failed(
        cc1, earlier: goodRead(at: read),
        now: read.addingTimeInterval(UsageCollector.staleLimit + 1),
        detail: "HTTP 429: rate_limit_error")

    #expect(account.state == .error)
    #expect(account.windows.isEmpty)
    #expect(account.detail == "HTTP 429: rate_limit_error")
}

@Test func aFirstReadThatFailsHasNothingToCarryOver() {
    let now = Date(timeIntervalSince1970: 1_785_575_910)
    #expect(UsageCollector.failed(cc1, earlier: nil, now: now, detail: "boom").state == .error)
    // A previous row that itself had no numbers is not worth showing either.
    let empty = UsageAccount(
        id: "cc1", provider: .claude, displayName: "cc1", state: .error, detail: "boom")
    #expect(UsageCollector.failed(cc1, earlier: empty, now: now, detail: "boom").state == .error)
}

@Test func staleAccountsStillDrawTheirBars() {
    let read = Date(timeIntervalSince1970: 1_785_575_910)
    #expect(goodRead(at: read).showsWindows)
    #expect(UsageCollector.failed(
        cc1, earlier: goodRead(at: read), now: read.addingTimeInterval(60),
        detail: "boom").showsWindows)
    #expect(!UsageAccount(
        id: "cc1", provider: .claude, displayName: "cc1", state: .error).showsWindows)
    #expect(!UsageAccount(
        id: "cc1", provider: .claude, displayName: "cc1", state: .signedOut).showsWindows)
}
