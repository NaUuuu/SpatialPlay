import Foundation
import Network

@MainActor
final class ServerDiscovery: ObservableObject {
    @Published var servers: [DiscoveredServer] = []
    @Published var isSearching: Bool = false

    private var browser: NWBrowser?
    private var connections: [NWConnection] = []

    func startSearching() {
        stopSearching()
        isSearching = true
        servers = []

        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_tiktoklan._tcp", domain: nil)
        let browser = NWBrowser(for: descriptor, using: params)
        self.browser = browser

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.handleResults(results)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                if case .failed = state {
                    self?.isSearching = false
                }
            }
        }
        browser.start(queue: .main)
    }

    func stopSearching() {
        browser?.cancel()
        browser = nil
        connections.forEach { $0.cancel() }
        connections.removeAll()
        isSearching = false
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            resolveEndpoint(result.endpoint, displayName: name)
        }
    }

    private func resolveEndpoint(_ endpoint: NWEndpoint, displayName: String) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        connections.append(conn)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            if case .ready = state {
                if let remote = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    let rawHost = self.extractIPv4(from: host)
                    let portNum = Int(port.rawValue)
                    if !rawHost.isEmpty {
                        let found = DiscoveredServer(name: displayName, host: rawHost, port: portNum)
                        Task { @MainActor in
                            if !self.servers.contains(where: { $0.baseURL == found.baseURL }) {
                                self.servers.append(found)
                            }
                        }
                    }
                }
                conn.cancel()
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: .global(qos: .userInitiated))
    }

    nonisolated private func extractIPv4(from host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            let str = "\(addr)"
            if let pct = str.firstIndex(of: "%") {
                return String(str[..<pct])
            }
            return str
        case .name(let hostname, _):
            return hostname
        default:
            return ""
        }
    }
}
