import Foundation
import UsageModels

/// Reads a Codex login that a CLIProxyAPI instance on another host owns.
///
/// The proxy is the only process that may refresh this login. Refresh tokens
/// are single use, so a refresh from here would log the proxy out. The
/// management API is the usual way to meter a proxy login, but a proxy can run
/// with it switched off.
///
/// This client therefore runs a short read-only script on the proxy host over
/// ssh. The script reads the current access token from the proxy's auth
/// directory and calls the Codex usage endpoint. It never refreshes and never
/// writes. No token crosses the ssh connection: only the usage reply returns.
struct RemoteCodexClient: UsageProviderClient {
    typealias Run = @Sendable (_ argv: [String], _ input: Data, _ timeout: TimeInterval) async
        -> CommandResult

    /// The script reads one file and makes one HTTPS call. ssh adds a connect.
    static let timeout: TimeInterval = 45
    /// ssh exits with 255 when it cannot reach or log in to the host.
    static let sshFailure: Int32 = 255

    var run: Run = { await CommandOutput.result($0, input: $1, timeout: $2) }

    func fetch(_ account: AccountConfig) async throws -> ProviderReading {
        guard let host = account.codexProxyHost, let authDir = account.codexProxyAuthDir else {
            throw FetchError.noCredential
        }
        let via = "via \(Self.hostName(host))"
        let result = await run(
            Self.command(host: host, authDir: authDir), Data(Self.script.utf8), Self.timeout)

        if result.timedOut { throw FetchError.unavailable("\(via), timed out") }
        switch result.status {
        case 0:
            break
        case Self.sshFailure:
            throw FetchError.unavailable("\(via), unreachable")
        default:
            let reason = result.stderr.split(separator: "\n").last.map(String.init)
                ?? "exit \(result.status)"
            throw FetchError.unavailable("\(via): \(reason)")
        }
        guard let payload = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any]
        else { throw FetchError.badPayload("not a JSON object") }
        return try CodexClient.reading(from: payload)
    }

    /// `jcjustin@devbox` reads as `devbox` in a narrow sidebar.
    static func hostName(_ host: String) -> String {
        host.split(separator: "@").last.map(String.init) ?? host
    }

    /// Runs the script from standard input with the system Python, so the
    /// host needs nothing installed and the script cannot drift from this
    /// build. `-I` keeps the remote working directory out of the import path.
    static func command(host: String, authDir: String) -> [String] {
        [
            "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
            host, "/usr/bin/python3 -I - \(remoteShellWord(authDir))",
        ]
    }

    /// Quotes a path for the remote shell. A leading `~/` stays unquoted so
    /// the remote shell expands it to the remote home.
    static func remoteShellWord(_ path: String) -> String {
        func quoted(_ text: String) -> String {
            "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        if path == "~" { return "~" }
        if path.hasPrefix("~/") { return "~/" + quoted(String(path.dropFirst(2))) }
        return quoted(path)
    }

    /// Prints the Codex usage reply for the one enabled Codex login in the
    /// auth directory named by `argv[1]`. On failure it prints one line to
    /// standard error and exits non-zero. It never prints a token.
    static let script = #"""
import glob, json, os, sys, urllib.error, urllib.request

def fail(reason):
    sys.stderr.write(reason + "\n")
    sys.exit(2)

auth_dir = os.path.expanduser(sys.argv[1])
logins = []
for path in sorted(glob.glob(os.path.join(auth_dir, "codex-*.json"))):
    try:
        with open(path) as handle:
            login = json.load(handle)
    except (OSError, ValueError):
        continue
    if isinstance(login, dict) and login.get("access_token") and not login.get("disabled"):
        logins.append(login)
if not logins:
    fail("no Codex login in " + sys.argv[1])
if len(logins) > 1:
    fail("more than one Codex login in " + sys.argv[1])

login = logins[0]
request = urllib.request.Request(
    "https://chatgpt.com/backend-api/wham/usage",
    headers={
        "Authorization": "Bearer " + login["access_token"],
        "chatgpt-account-id": login.get("account_id") or "",
        "Accept": "application/json",
    })
try:
    with urllib.request.urlopen(request, timeout=20) as response:
        body = response.read()
except urllib.error.HTTPError as error:
    if error.code == 401:
        fail("HTTP 401, the proxy has not refreshed the token yet")
    fail("HTTP %d" % error.code)
except Exception as error:
    fail("usage request failed: " + type(error).__name__)
sys.stdout.buffer.write(body)
"""#
}
