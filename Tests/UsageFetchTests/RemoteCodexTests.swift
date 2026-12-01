import Foundation
import Testing
import UsageModels
@testable import UsageFetch

private let now = Date(timeIntervalSince1970: 2_000_000_000)

private let c1 = AccountConfig(
    id: "c1", provider: .codex, displayName: "c1",
    codexProxyHost: "jcjustin@devbox", codexProxyAuthDir: "~/.cli-proxy-api-c1")

private let usage = #"""
{"plan_type":"pro","email":"c1@example.com","rate_limit":{
 "primary_window":{"used_percent":52,"limit_window_seconds":604800,"reset_at":2000003600},
 "secondary_window":null}}
"""#

private func client(_ result: CommandResult) -> RemoteCodexClient {
    RemoteCodexClient(run: { _, _, _ in result })
}

private func collector(_ result: CommandResult) -> UsageCollector {
    UsageCollector(poolClient: CLIProxyClient(), remoteCodexClient: client(result))
}

@Test func remoteCodexConfigDecodesAndRoutesToTheRemoteClient() throws {
    let json = #"""
    {"id":"c1","provider":"codex","displayName":"c1",
     "codexProxyHost":"jcjustin@devbox","codexProxyAuthDir":"~/.cli-proxy-api-c1"}
    """#
    let account = try JSONDecoder().decode(AccountConfig.self, from: Data(json.utf8))
    #expect(account.isRemoteCodexLogin)
    #expect(!account.isCLIProxyPool)
    #expect(!AccountConfig(id: "c2", provider: .codex, displayName: "c2", codexHome: "~/.codex-2")
        .isRemoteCodexLogin)
}

@Test func remoteCommandRunsTheScriptOverBatchModeSsh() {
    let argv = RemoteCodexClient.command(host: "jcjustin@devbox", authDir: "~/.cli-proxy-api-c1")
    #expect(argv.first == "/usr/bin/ssh")
    #expect(argv.contains("BatchMode=yes"))
    #expect(argv.dropLast().last == "jcjustin@devbox")
    #expect(argv.last == "/usr/bin/python3 -I - ~/'.cli-proxy-api-c1'")
    #expect(RemoteCodexClient.remoteShellWord("/a b/it's") == #"'/a b/it'\''s'"#)
}

@Test func remoteReadingParsesTheUsageReply() async throws {
    let reading = try await client(CommandResult(status: 0, stdout: Data(usage.utf8), stderr: ""))
        .fetch(c1)
    #expect(reading.plan == "pro")
    #expect(reading.windows.map(\.label) == ["7d"])
    #expect(abs(reading.windows[0].usedFraction - 0.52) < 1e-9)
}

@Test func unreachableHostSaysSoInsteadOfNotSignedIn() async {
    let snapshot = await collector(CommandResult(status: 255, stdout: Data(), stderr: "timeout"))
        .collect(Config(accounts: [c1]), now: now)
    let row = snapshot.accounts[0]
    #expect(row.state == .error)
    #expect(row.detail == "via devbox, unreachable")
}

@Test func unreachableHostKeepsRecentNumbersAsStale() async {
    let earlier = UsageAccount(
        id: "c1", provider: .codex, displayName: "c1", plan: "pro", state: .ok,
        windows: [UsageWindow(label: "7d", usedFraction: 0.5)],
        updatedAt: now.addingTimeInterval(-600))
    let snapshot = await collector(CommandResult(status: 255, stdout: Data(), stderr: ""))
        .collect(
            Config(accounts: [c1]),
            previous: UsageSnapshot(generatedAt: earlier.updatedAt!, accounts: [earlier]),
            now: now)
    let row = snapshot.accounts[0]
    #expect(row.state == .stale)
    #expect(row.detail == "via devbox, unreachable")
    #expect(row.windows.first?.usedFraction == 0.5)
}

@Test func scriptFailureShowsItsReasonAndTimeoutIsNamed() async {
    let failed = await collector(CommandResult(
        status: 2, stdout: Data(), stderr: "HTTP 401, the proxy has not refreshed the token yet"))
        .collect(Config(accounts: [c1]), now: now)
    #expect(failed.accounts[0].detail == "via devbox: HTTP 401, the proxy has not refreshed the token yet")

    let slow = await collector(CommandResult(status: 15, stdout: Data(), stderr: "", timedOut: true))
        .collect(Config(accounts: [c1]), now: now)
    #expect(slow.accounts[0].detail == "via devbox, timed out")
}

/// Runs the shipped script with the local system Python against auth
/// directories that need no network.
@Test func scriptReportsAMissingOrAmbiguousLoginWithoutNetwork() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-codex-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let argv = ["/usr/bin/python3", "-I", "-", dir.path]
    let input = Data(RemoteCodexClient.script.utf8)

    try Data(#"{"type":"codex","access_token":"x","disabled":true}"#.utf8)
        .write(to: dir.appendingPathComponent("codex-off.json"))
    let none = await CommandOutput.result(argv, input: input, timeout: 30)
    #expect(none.status == 2)
    #expect(none.stderr == "no Codex login in \(dir.path)")

    for name in ["codex-a.json", "codex-b.json"] {
        try Data(#"{"type":"codex","access_token":"x"}"#.utf8)
            .write(to: dir.appendingPathComponent(name))
    }
    let two = await CommandOutput.result(argv, input: input, timeout: 30)
    #expect(two.status == 2)
    #expect(two.stderr == "more than one Codex login in \(dir.path)")
    #expect(two.stdout.isEmpty)
}
