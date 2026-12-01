import Foundation
import UsageModels

/// Reads every configured account concurrently and folds the results into one
/// snapshot. One account failing never fails the snapshot.
public struct UsageCollector: Sendable {
    private let clients: [UsageProvider: any UsageProviderClient] = [
        .claude: ClaudeClient(),
        .codex: CodexClient(),
        .grok: GrokClient(),
        .antigravity: AntigravityClient(),
    ]
    private let poolClient: any UsageProviderClient
    private let remoteCodexClient: any UsageProviderClient

    /// The proxy clients are injectable so a test can stand in for the proxy.
    init(
        poolClient: any UsageProviderClient,
        remoteCodexClient: any UsageProviderClient = RemoteCodexClient()
    ) {
        self.poolClient = poolClient
        self.remoteCodexClient = remoteCodexClient
    }

    /// How long numbers from a failed read stay on screen. Past this the row
    /// shows the failure instead, because a bar that never expires reads as
    /// live and is then worse than no bar at all.
    public static let staleLimit: TimeInterval = 24 * 60 * 60

    public init() {
        self.init(poolClient: CLIProxyClient())
    }

    /// Reads every account that is not hidden. `previous` is the snapshot this one replaces; an
    /// account that fails now keeps its earlier numbers while they are fresh.
    public func collect(
        _ config: Config,
        previous: UsageSnapshot = .empty,
        now: Date = Date()
    ) async -> UsageSnapshot {
        let earlier = Dictionary(previous.accounts.map { ($0.id, $0) }) { first, _ in first }
        let providerGroups = Dictionary(grouping: config.visibleAccounts.enumerated()) { $0.element.provider }
        let accounts = await withTaskGroup(of: [(Int, UsageAccount)].self) { group in
            for (_, groupAccounts) in providerGroups {
                group.addTask {
                    var results: [(Int, UsageAccount)] = []
                    for (i, (index, account)) in groupAccounts.enumerated() {
                        if i > 0 && account.provider == .claude {
                            try? await Task.sleep(for: .seconds(2))
                        }
                        let acct = await read(account, earlier: earlier[account.id], now: now)
                        results.append((index, acct))
                    }
                    return results
                }
            }
            var collected: [(Int, UsageAccount)] = []
            for await groupResults in group {
                collected.append(contentsOf: groupResults)
            }
            // Restore configuration order; task completion order is arbitrary.
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return UsageSnapshot(generatedAt: now, accounts: accounts, hidden: Self.hidden(config))
    }

    /// `snapshot` with the accounts `config` now hides moved out, without a
    /// read. Hiding should not call a vendor; showing again needs a refresh,
    /// because a hidden account has no numbers to put back.
    public static func applyingVisibility(_ config: Config, to snapshot: UsageSnapshot) -> UsageSnapshot {
        UsageSnapshot(
            generatedAt: snapshot.generatedAt,
            accounts: snapshot.accounts.filter { !config.isHidden($0.id) },
            hidden: hidden(config))
    }

    static func hidden(_ config: Config) -> [HiddenAccount] {
        config.accounts.filter { config.isHidden($0.id) }.map {
            HiddenAccount(id: $0.id, provider: $0.provider, displayName: $0.displayName)
        }
    }

    private func read(
        _ account: AccountConfig, earlier: UsageAccount?, now: Date
    ) async -> UsageAccount {
        guard let client = account.isCLIProxyPool ? poolClient
            : account.isRemoteCodexLogin ? remoteCodexClient
            : clients[account.provider]
        else {
            return Self.failed(
                account, earlier: earlier, now: now,
                detail: "no client for \(account.provider.rawValue)")
        }
        do {
            let reading = try await client.fetch(account)
            if let members = reading.members {
                return Self.pool(account, members: members, earlier: earlier, now: now)
            }
            return UsageAccount(
                id: account.id, provider: account.provider,
                displayName: account.displayName, plan: reading.plan, email: reading.email,
                state: .ok, windows: reading.windows, updatedAt: now)
        } catch FetchError.noCredential {
            // Not an error worth showing red. The account just needs a login.
            return UsageAccount(
                id: account.id, provider: account.provider,
                displayName: account.displayName, state: .signedOut)
        } catch {
            return Self.failed(account, earlier: earlier, now: now, detail: error.localizedDescription)
        }
    }

    /// Keep recent history on failed members. Average only fresh readings.
    /// Without fresh readings, the pool shows an error instead of an average.
    static func pool(
        _ account: AccountConfig, members: [UsageAccount], earlier: UsageAccount?, now: Date
    ) -> UsageAccount {
        let previous = Dictionary((earlier?.members ?? []).map { ($0.id, $0) }) { first, _ in first }
        let merged = members.map { member in
            member.state == .error
                ? carriedOver(member, earlier: previous[member.id], now: now)
                : member
        }
        let windows = CLIProxyClient.pooledWindows(merged)
        guard !windows.isEmpty else {
            let detail = merged.compactMap(\.detail).first ?? "no pooled account answered"
            return failed(account, earlier: earlier, now: now, detail: detail, members: merged)
        }
        return UsageAccount(
            id: account.id, provider: account.provider, displayName: account.displayName,
            plan: CLIProxyClient.pooledPlan(merged), state: .ok, windows: windows,
            updatedAt: now, members: merged)
    }

    /// A failed member read, with the member's earlier numbers when they are
    /// recent enough to show.
    static func carriedOver(_ member: UsageAccount, earlier: UsageAccount?, now: Date) -> UsageAccount {
        guard let earlier, !earlier.windows.isEmpty, let read = earlier.updatedAt,
              now.timeIntervalSince(read) < Self.staleLimit
        else { return member }
        return UsageAccount(
            id: member.id, provider: member.provider, displayName: member.displayName,
            plan: member.plan ?? earlier.plan, email: member.email ?? earlier.email,
            state: .stale, windows: earlier.windows, detail: member.detail, updatedAt: read)
    }

    /// Builds the row for a read that failed. Recent numbers from the previous
    /// snapshot are carried over as `.stale`, so one rate-limited call does not
    /// blank the panel until the next cycle. `updatedAt` stays at the last good
    /// read, so a run of failures ages out instead of renewing itself.
    static func failed(
        _ account: AccountConfig, earlier: UsageAccount?, now: Date, detail: String,
        members: [UsageAccount]? = nil
    ) -> UsageAccount {
        if account.isCLIProxyPool {
            let failedMembers = members ?? earlier?.members?.map { member in
                let failure = UsageAccount(
                    id: member.id, provider: member.provider, displayName: member.displayName,
                    plan: member.plan, email: member.email, state: .error, detail: detail)
                return carriedOver(failure, earlier: member, now: now)
            }
            return UsageAccount(
                id: account.id, provider: account.provider, displayName: account.displayName,
                state: .error, detail: detail, members: failedMembers)
        }
        if let earlier, !earlier.windows.isEmpty, let read = earlier.updatedAt,
           now.timeIntervalSince(read) < Self.staleLimit {
            return UsageAccount(
                id: account.id, provider: account.provider,
                displayName: account.displayName, plan: earlier.plan, email: earlier.email,
                state: .stale, windows: earlier.windows, detail: detail, updatedAt: read,
                members: members ?? earlier.members)
        }
        return UsageAccount(
            id: account.id, provider: account.provider,
            displayName: account.displayName, state: .error, detail: detail, members: members)
    }
}
