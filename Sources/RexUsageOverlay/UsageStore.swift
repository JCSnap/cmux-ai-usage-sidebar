import Foundation
import Observation
import UsageModels

/// Polls the local `aiusaged` daemon over loopback and publishes snapshots.
@Observable
@MainActor
final class UsageStore {
    enum Health: Equatable {
        case loading
        case live
        case unreachable(String)
    }

    private(set) var snapshot = UsageSnapshot.empty
    private(set) var health = Health.loading
    private(set) var isRefreshing = false

    private let endpoint: URL
    private let interval = Duration.seconds(60)
    private var poller: Task<Void, Never>?

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    init() {
        let port = Self.configuredPort() ?? 47823
        self.endpoint = URL(string: "http://127.0.0.1:\(port)/")!
    }

    private static func configuredPort() -> Int? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ai-usage/config.json")
        guard let data = try? Data(contentsOf: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = json["port"] as? Int,
              port > 0 else {
            return nil
        }
        return port
    }

    func start() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.fetchLatest()
                try? await Task.sleep(for: self?.interval ?? .seconds(60))
            }
        }
    }

    func stop() {
        poller?.cancel()
        poller = nil
    }

    func fetchLatest() async {
        do {
            var request = URLRequest(url: endpoint)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, _) = try await session.data(for: request)
            snapshot = try UsageSnapshot.decoder().decode(UsageSnapshot.self, from: data)
            health = .live
        } catch {
            health = .unreachable(error.localizedDescription)
        }
    }

    func refresh() async {
        await post(endpoint.appendingPathComponent("refresh"))
    }

    func setHidden(_ id: String, _ hidden: Bool) async {
        await post(endpoint.appendingPathComponent(hidden ? "hide" : "show").appendingPathComponent(id))
    }

    private func post(_ url: URL) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await session.data(for: request)
            snapshot = try UsageSnapshot.decoder().decode(UsageSnapshot.self, from: data)
            health = .live
            var collecting = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Usage-Refreshing") == "true"
            while collecting {
                try await Task.sleep(for: .seconds(2))
                var poll = URLRequest(url: endpoint)
                poll.cachePolicy = .reloadIgnoringLocalCacheData
                let (latest, status) = try await session.data(for: poll)
                snapshot = try UsageSnapshot.decoder().decode(UsageSnapshot.self, from: latest)
                collecting = (status as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Usage-Refreshing") == "true"
            }
        } catch {
            health = .unreachable(error.localizedDescription)
        }
    }
}
