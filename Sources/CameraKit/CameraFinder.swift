import CoreWLAN
import Foundation

/// Finds a supported camera on the Wi-Fi network the Mac has joined.
public enum CameraFinder {
    /// `address` overrides automatic detection; "host" or "host:port".
    public static func find(address: String? = nil) async throws -> Camera {
        let hosts = address.map { [$0] } ?? candidates()
        guard !hosts.isEmpty else { throw CameraError.notFound }
        return try await withThrowingTaskGroup(of: Result<Camera, Error>.self) { group in
            for h in hosts {
                group.addTask { await attempt { try await NovatekCamera.connect(host: h) } }
                group.addTask {
                    let port = h.split(separator: ":").dropFirst().first.flatMap { UInt16($0) } ?? 15740
                    return await attempt { try await PTPCamera.connect(host: h, port: port) }
                }
            }
            var winner: Camera?, blocked: Error?
            for try await r in group {
                switch r {
                case .success(let c): if winner == nil { winner = c; group.cancelAll() } else { c.close() }
                case .failure(let e): if (e as? URLError)?.code == .notConnectedToInternet { blocked = e }
                }
            }
            if let winner { return winner }
            throw blocked ?? CameraError.notFound
        }
    }

    private static func attempt(_ body: () async throws -> Camera) async -> Result<Camera, Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    /// Camera hotspots put the camera at the first or last address of their network.
    static func candidates() -> [String] {
        guard let name = CWWiFiClient.shared().interface()?.interfaceName else { return [] }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        for i in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let a = i?.pointee, String(cString: a.ifa_name) == name, let addr = a.ifa_addr, let mask = a.ifa_netmask,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            func ipv4(_ p: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            return candidates(address: ipv4(addr), mask: ipv4(mask))
        }
        return []
    }

    static func candidates(address: UInt32, mask: UInt32) -> [String] {
        let network = address & mask, broadcast = network | ~mask
        guard broadcast - network >= 3 else { return [] }
        return [network + 1, broadcast - 1].filter { $0 != address }
            .map { v in [24, 16, 8, 0].map { String((v >> $0) & 0xff) }.joined(separator: ".") }
    }
}
