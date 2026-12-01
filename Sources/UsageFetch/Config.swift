import Foundation
import UsageModels

/// One configured account. Only the fields for its own provider are used.
public struct AccountConfig: Codable, Sendable {
    public let id: String
    public let provider: UsageProvider
    public let displayName: String
    /// Claude: keychain service name that holds the OAuth blob.
    public let keychainService: String?
    /// Codex: directory that holds `auth.json` (the `CODEX_HOME` value).
    public let codexHome: String?
    /// Grok: directory that holds `auth.json` (the `GROK_HOME` value).
    public let grokHome: String?
    /// Antigravity: the `HOME` the account runs under.
    public let home: String?
    /// CLIProxyAPI pool: base URL of the proxy, for example
    /// `http://127.0.0.1:8317`. When set, the account is the pool of every
    /// `provider` login the proxy holds, and the fields above are ignored.
    public let cliProxyURL: String?
    /// CLIProxyAPI pool: file that holds the management key. Defaults to
    /// `~/.cli-proxy-api/management-key`.
    public let cliProxyKeyFile: String?
    /// Codex login owned by a CLIProxyAPI on another host: the ssh
    /// destination of that host, for example `jcjustin@devbox`. Only that
    /// proxy may refresh the login, so the daemon reads usage there with the
    /// proxy's current token and never holds the token itself.
    public let codexProxyHost: String?
    /// Codex login owned by a remote CLIProxyAPI: its auth directory on that
    /// host, for example `~/.cli-proxy-api-c1`.
    public let codexProxyAuthDir: String?

    public init(
        id: String,
        provider: UsageProvider,
        displayName: String,
        keychainService: String? = nil,
        codexHome: String? = nil,
        grokHome: String? = nil,
        home: String? = nil,
        cliProxyURL: String? = nil,
        cliProxyKeyFile: String? = nil,
        codexProxyHost: String? = nil,
        codexProxyAuthDir: String? = nil
    ) {
        self.id = id
        self.provider = provider
        self.displayName = displayName
        self.keychainService = keychainService
        self.codexHome = codexHome
        self.grokHome = grokHome
        self.home = home
        self.cliProxyURL = cliProxyURL
        self.cliProxyKeyFile = cliProxyKeyFile
        self.codexProxyHost = codexProxyHost
        self.codexProxyAuthDir = codexProxyAuthDir
    }

    /// Whether this account reads a CLIProxyAPI pool rather than one login.
    public var isCLIProxyPool: Bool { cliProxyURL != nil }

    /// Whether this account is one Codex login on a remote proxy host.
    public var isRemoteCodexLogin: Bool { provider == .codex && codexProxyHost != nil }
}

public struct Config: Codable, Sendable {
    public static let currentVersion = 2

    public var configVersion: Int?
    public var port: UInt16
    public var refreshSeconds: Int
    public var accounts: [AccountConfig]
    /// Ids of accounts the sidebar leaves out. A hidden account is not read
    /// either, so one that only answers 429 stops costing a request per cycle.
    /// The account stays in `accounts`, so showing it again needs no rewrite.
    public var hiddenAccounts: [String]?
    /// Per pool id, a command whose output is a proxy-steer log from a machine
    /// that is always on, for example
    /// `["/usr/bin/ssh", "jcjustin@devbox", "tail -n 4000 ~/Library/Logs/ai-usage/proxy-steer.log"]`.
    /// The daemon runs it only when today's pool ledger does not start at
    /// midnight, so a late start still counts the burn from 00:00.
    public var poolDaySeeds: [String: [String]]?

    public init(
        configVersion: Int? = currentVersion,
        port: UInt16 = 47823,
        refreshSeconds: Int = 300,
        accounts: [AccountConfig],
        hiddenAccounts: [String]? = nil,
        poolDaySeeds: [String: [String]]? = nil
    ) {
        self.configVersion = configVersion
        self.port = port
        self.refreshSeconds = refreshSeconds
        self.accounts = accounts
        self.hiddenAccounts = hiddenAccounts
        self.poolDaySeeds = poolDaySeeds
    }

    public func isHidden(_ id: String) -> Bool { hiddenAccounts?.contains(id) ?? false }

    /// The accounts the daemon reads and the sidebar lists, in config order.
    public var visibleAccounts: [AccountConfig] { accounts.filter { !isHidden($0.id) } }

    /// Hides or shows one account. Returns false when no account has that id,
    /// so a typo never lands in the file.
    @discardableResult
    public mutating func setHidden(_ id: String, _ hidden: Bool) -> Bool {
        guard accounts.contains(where: { $0.id == id }) else { return false }
        var ids = (hiddenAccounts ?? []).filter { $0 != id }
        if hidden { ids.append(id) }
        hiddenAccounts = ids.isEmpty ? nil : ids
        return true
    }

    /// Writes the config file, for a change made from the sidebar.
    public func save(to path: String = Config.path) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded().write(to: url, options: .atomic)
    }

    public static let path = NSString(string: "~/.config/ai-usage/config.json").expandingTildeInPath
    public static let cachePath = NSString(string: "~/.config/ai-usage/cache.json").expandingTildeInPath

    /// The accounts that exist on this machine.
    ///
    /// A shipped account list only ever fits the machine it was written on,
    /// because every agent CLI names its second account store by hand. Read the
    /// machine instead. `Discovery` explains what it looks at.
    public static func discovered() -> Config { Config(accounts: Discovery.accounts()) }

    /// Reads the config file. Writes a discovered one first if none exists.
    ///
    /// The file wins once it exists, so a name or an account the user edited in
    /// is never overwritten by a later scan. Versioned migrations may append a
    /// newly supported provider once, without changing existing entries.
    public static func load() throws -> Config {
        let url = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: path) {
            let config = discovered()
            try config.save()
            return config
        }
        var config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
        if (config.configVersion ?? 0) < Self.currentVersion {
            if config.migrateIfNeeded(discovered: Discovery.accounts()) {
                try config.encoded().write(to: url, options: .atomic)
            }
        }
        return config
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Existing configs intentionally win over discovery. Each version adds
    /// only the account kind it introduced, once, preserving every existing
    /// account name and store choice: version 1 added Grok, version 2 added
    /// CLIProxyAPI pools.
    @discardableResult
    mutating func migrateIfNeeded(discovered: [AccountConfig]) -> Bool {
        let from = configVersion ?? 0
        guard from < Self.currentVersion else { return false }

        var ids = Set(accounts.map(\.id))
        func uniqueID(_ base: String) -> String {
            var id = base
            var suffix = 2
            while ids.contains(id) {
                id = "\(base)-\(suffix)"
                suffix += 1
            }
            ids.insert(id)
            return id
        }

        if from < 2 {
            for candidate in discovered where candidate.isCLIProxyPool {
                let alreadyConfigured = accounts.contains {
                    $0.isCLIProxyPool && $0.provider == candidate.provider
                }
                guard !alreadyConfigured else { continue }
                let id = uniqueID(candidate.id)
                accounts.append(AccountConfig(
                    id: id, provider: candidate.provider, displayName: id,
                    cliProxyURL: candidate.cliProxyURL,
                    cliProxyKeyFile: candidate.cliProxyKeyFile))
            }
        }

        for candidate in discovered where from < 1 && candidate.provider == .grok {
            let alreadyConfigured = accounts.contains {
                $0.provider == .grok && $0.grokHome == candidate.grokHome
            }
            guard !alreadyConfigured else { continue }

            let id = uniqueID(candidate.id)
            accounts.append(AccountConfig(
                id: id,
                provider: .grok,
                displayName: id,
                grokHome: candidate.grokHome))
        }
        configVersion = Self.currentVersion
        return true
    }
}

extension String {
    var expandedPath: String { NSString(string: self).expandingTildeInPath }
}
