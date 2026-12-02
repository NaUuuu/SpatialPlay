import Foundation
import Network
import Darwin

@MainActor
final class ServerDiscovery: ObservableObject {
    @Published var servers: [DiscoveredServer] = []
    @Published var isSearching: Bool = false

    private var browser: NWBrowser?
    private var connections: [NWConnection] = []
    private var udpTask: Task<Void, Never>?

    func startSearching() {
        stopSearching()
        isSearching = true
        servers = []

        startBonjourBrowser()
        startUDPBroadcastDiscovery()
    }

    func stopSearching() {
        browser?.cancel()
        browser = nil
        connections.forEach { $0.cancel() }
        connections.removeAll()
        udpTask?.cancel()
        udpTask = nil
        isSearching = false
    }

    /// One-shot fast LAN UDP probe used by the adaptive router when PC's LAN IP changed via DHCP.
    /// Returns the first responding LAN TikTokLAN server within `timeout` seconds, or nil.
    nonisolated static func discoverFirstLANServer(timeout: TimeInterval = 1.6) async -> DiscoveredServer? {
        await Task.detached(priority: .userInitiated) {
            let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else { return nil }
            defer { Darwin.close(sock) }

            var yes: Int32 = 1
            Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            Darwin.setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 0, tv_usec: 250_000)
            Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var bindAddr = sockaddr_in()
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = 0
            bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            _ = withUnsafePointer(to: &bindAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }

            let probeTargets = Self.computeBroadcastTargets()
            let probeData = Array("SPATIALPLAY_DISCOVER".utf8)
            func sendOnce() {
                for ipStr in probeTargets {
                    var dst = sockaddr_in()
                    dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    dst.sin_family = sa_family_t(AF_INET)
                    dst.sin_port = UInt16(25252).bigEndian
                    Darwin.inet_pton(AF_INET, ipStr, &dst.sin_addr)
                    _ = probeData.withUnsafeBytes { rawBuf in
                        withUnsafePointer(to: &dst) { dstPtr in
                            dstPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                Darwin.sendto(sock, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }

            struct BeaconPayload: Decodable {
                let app: String?
                let name: String?
                let ip: String?
                let port: Int?
            }

            let deadline = Date().addingTimeInterval(timeout)
            sendOnce()
            var lastSent = Date()
            var recvBuf = [UInt8](repeating: 0, count: 1024)

            while Date() < deadline && !Task.isCancelled {
                if Date().timeIntervalSince(lastSent) > 0.55 {
                    sendOnce()
                    lastSent = Date()
                }
                var senderAddr = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.recvfrom(sock, &recvBuf, recvBuf.count, 0, sa, &senderLen)
                    }
                }
                if n > 0 {
                    let data = Data(recvBuf[0..<n])
                    if let payload = try? JSONDecoder().decode(BeaconPayload.self, from: data),
                       payload.app == "TikTokLAN" {
                        var ip = payload.ip ?? ""
                        if ip.isEmpty {
                            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                            var addrCopy = senderAddr.sin_addr
                            if Darwin.inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                                ip = String(cString: ipBuf)
                            }
                        }
                        if !ip.isEmpty {
                            return DiscoveredServer(
                                name: (payload.name?.isEmpty == false) ? payload.name! : "SpatialPlay PC",
                                host: ip,
                                port: payload.port ?? 25251
                            )
                        }
                    }
                }
            }
            return nil
        }.value
    }

    private func addOrUpdateServer(_ found: DiscoveredServer) {
        if !servers.contains(where: { $0.baseURL == found.baseURL }) {
            servers.append(found)
        }
    }

    // MARK: - 1. Active UDP Broadcast + Passive Beacon Listener (Port 25252)

    private func startUDPBroadcastDiscovery() {
        udpTask = Task.detached(priority: .userInitiated) { [weak self] in
            let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else { return }
            defer { Darwin.close(sock) }

            var yes: Int32 = 1
            Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            Darwin.setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

            var tv = timeval(tv_sec: 0, tv_usec: 350_000)
            Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var bindAddr = sockaddr_in()
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = UInt16(25252).bigEndian
            bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

            let bound = withUnsafePointer(to: &bindAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound < 0 {
                // Fallback to ephemeral port if 25252 is busy
                bindAddr.sin_port = 0
                _ = withUnsafePointer(to: &bindAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            let probeTargets = Self.computeBroadcastTargets()
            let probeData = Array("SPATIALPLAY_DISCOVER".utf8)

            func sendProbes() {
                for ipStr in probeTargets {
                    var dst = sockaddr_in()
                    dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    dst.sin_family = sa_family_t(AF_INET)
                    dst.sin_port = UInt16(25252).bigEndian
                    Darwin.inet_pton(AF_INET, ipStr, &dst.sin_addr)
                    _ = probeData.withUnsafeBytes { rawBuf in
                        withUnsafePointer(to: &dst) { dstPtr in
                            dstPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                Darwin.sendto(sock, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }

            struct BeaconPayload: Decodable {
                let app: String?
                let name: String?
                let ip: String?
                let port: Int?
            }

            sendProbes()
            var lastProbe = Date()
            var recvBuf = [UInt8](repeating: 0, count: 1024)

            while !Task.isCancelled {
                if Date().timeIntervalSince(lastProbe) > 1.5 {
                    sendProbes()
                    lastProbe = Date()
                }

                var senderAddr = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.recvfrom(sock, &recvBuf, recvBuf.count, 0, sa, &senderLen)
                    }
                }
                if n > 0 {
                    let data = Data(recvBuf[0..<n])
                    if let payload = try? JSONDecoder().decode(BeaconPayload.self, from: data),
                       payload.app == "TikTokLAN" {
                        var ip = payload.ip ?? ""
                        if ip.isEmpty {
                            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                            var addrCopy = senderAddr.sin_addr
                            if Darwin.inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                                ip = String(cString: ipBuf)
                            }
                        }
                        let port = payload.port ?? 25251
                        let name = (payload.name?.isEmpty == false) ? payload.name! : "SpatialPlay PC"
                        if !ip.isEmpty {
                            let found = DiscoveredServer(name: name, host: ip, port: port)
                            await MainActor.run {
                                self?.addOrUpdateServer(found)
                            }
                        }
                    }
                }
            }
        }
    }

    nonisolated private static func computeBroadcastTargets() -> [String] {
        var targets: Set<String> = ["255.255.255.255"]
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return Array(targets)
        }
        defer { freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0,
               let addr = cur.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                if let bcast = cur.pointee.ifa_dstaddr, bcast.pointee.sa_family == UInt8(AF_INET) {
                    var sin = bcast.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let s = String(cString: buf)
                        if !s.isEmpty && s != "0.0.0.0" {
                            targets.insert(s)
                        }
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return Array(targets)
    }

    // MARK: - 2. Bonjour / mDNS Browser (_tiktoklan._tcp)

    private func startBonjourBrowser() {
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
        browser.start(queue: .main)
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
                            self.addOrUpdateServer(found)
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
