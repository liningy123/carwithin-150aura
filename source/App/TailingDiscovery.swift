import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum TailingDiscovery {
    static let savedAddressKey = "zeehoLastDiscoveredAddress"

    static func candidates(localIP: String, netmask: String, previousIP: String?) -> [String] {
        guard let ip = number(localIP), let mask = number(netmask), mask > 0,
              mask != UInt32.max else { return [] }
        let hostMask = ~mask
        guard hostMask & (hostMask + 1) == 0 else { return [] }
        let network = ip & mask, broadcast = network | hostMask
        let scanMask = max(mask, 0xffff_ff00)
        let scanNetwork = ip & scanMask, scanBroadcast = scanNetwork | ~scanMask
        let first = hostMask == 1 ? network : network + 1
        let last = hostMask == 1 ? broadcast : broadcast - 1
        var addresses: [UInt32] = []
        var seen = Set<UInt32>()
        func add(_ candidate: UInt32) {
            guard candidate >= first, candidate <= last, candidate != ip,
                  seen.insert(candidate).inserted else { return }
            addresses.append(candidate)
        }
        if let previousIP, let previous = number(previousIP) { add(previous) }
        add(first)
        add(scanNetwork + 1)
        if scanBroadcast > scanNetwork { add(scanBroadcast - 1) }
        add(last)
        let scanFirst = hostMask == 1 ? scanNetwork : scanNetwork + 1
        let scanLast = hostMask == 1 ? scanBroadcast : scanBroadcast - 1
        if scanFirst <= scanLast {
            for candidate in scanFirst...scanLast { add(candidate) }
        }
        return addresses.map(text)
    }

    private static func number(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let byte = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private static func text(_ value: UInt32) -> String {
        "\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
    }

    #if canImport(Darwin)
    private static func netmask(localIP: String) -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  let mask = entry.pointee.ifa_netmask,
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            guard text(ip) == localIP else { continue }
            return mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                text(UInt32(bigEndian: $0.pointee.sin_addr.s_addr))
            }
        }
        return nil
    }

    static func connect(localIP: String, port: UInt16,
                        track: @escaping (TailingSocket) throws -> TailingSocket,
                        check: @escaping () throws -> Void,
                        log: ((String) -> Void)? = nil,
                        waitForInstrument: Bool = false) throws -> (address: String, socket: TailingSocket) {
        guard let mask = netmask(localIP: localIP) else {
            throw TailingError.protocolFailure("无法读取当前 Wi-Fi 子网，请连接仪表 Wi-Fi，或关闭自动查找并填写仪表 IP")
        }
        let addresses = candidates(localIP: localIP, netmask: mask,
                                   previousIP: UserDefaults.standard.string(forKey: savedAddressKey))
        var round = 0
        // 持续重扫，等待官方 App 在前台开启投屏后仪表 10930 端口才响应。
        // check() 由调用方的 checkHealth 提供，用户停止时抛错退出。
        while true {
            round += 1
            try check()
            // 仪表 IP 几乎不会变：每轮先单独试一次上次成功的地址，1 秒就有结论，
            // 避免熄屏重连后每轮都要扫完整个 /24 才轮到它。
            if let previous = UserDefaults.standard.string(forKey: savedAddressKey), previous != localIP,
               let socket = tryProbe(previous, localIP: localIP, port: port, timeout: 1.0,
                                     track: track, check: check) {
                return (previous, socket)
            }
            // 全量子网扫描比较费电，等待期间每 4 轮做一次即可。
            if round == 1 || round % 4 == 0 {
                // Unicast TCP avoids relying on a multicast entitlement for discovery.
                for start in stride(from: 0, to: addresses.count, by: 16) {
                    try check()
                    let results = Connections()
                    let group = DispatchGroup()
                    for address in addresses[start..<min(start + 16, addresses.count)] {
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            defer { group.leave() }
                            var socket: TailingSocket?
                            do {
                                try check()
                                let next = try track(TailingSocket.create())
                                socket = next
                                try next.connect(localIP: localIP, remoteIP: address, port: port, timeout: 0.4)
                                try check()
                                results.add(address: address, socket: next)
                            } catch { socket?.close() }
                        }
                    }
                    group.wait()
                    let connected = results.take()
                    do { try check() }
                    catch { connected.forEach { $0.socket.close() }; throw error }
                    for address in addresses[start..<min(start + 16, addresses.count)] {
                        if let selected = connected.first(where: { $0.address == address }) {
                            connected.filter { $0.address != address }.forEach { $0.socket.close() }
                            return selected
                        }
                    }
                }
            }
            if round <= 3 || round % 10 == 0 {
                log?("自动查找未发现仪表（第 \(round) 轮），等待仪表开启 MotoPlay 投屏…")
            }
            if !waitForInstrument {
                throw TailingError.timeout("自动查找未发现仪表，请确认已连接仪表 Wi-Fi 并开启 MotoPlay 投屏，或关闭自动查找后填写仪表 IP")
            }
            Thread.sleep(forTimeInterval: 1.5)
        }
    }

    /// One-shot connection test used before paying for a full subnet scan.
    private static func tryProbe(_ address: String, localIP: String, port: UInt16, timeout: TimeInterval,
                                 track: @escaping (TailingSocket) throws -> TailingSocket,
                                 check: @escaping () throws -> Void) -> TailingSocket? {
        var socket: TailingSocket?
        do {
            try check()
            let next = try track(TailingSocket.create())
            socket = next
            try next.connect(localIP: localIP, remoteIP: address, port: port, timeout: timeout)
            try check()
            return next
        } catch {
            socket?.close()
            return nil
        }
    }

    private final class Connections: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(address: String, socket: TailingSocket)] = []

        func add(address: String, socket: TailingSocket) {
            lock.lock(); defer { lock.unlock() }
            values.append((address, socket))
        }

        func take() -> [(address: String, socket: TailingSocket)] {
            lock.lock(); defer { lock.unlock() }
            let result = values
            values.removeAll()
            return result
        }
    }
    #endif
}

/// Recognises "the Wi-Fi of the motorcycle" without asking for a location permission:
/// iOS only exposes the SSID through CoreLocation, so the app remembers the subnet where a
/// projection session last came up and treats the same subnet as the instrument network.
enum InstrumentNetwork {
    private static let prefixKey = "instrumentNetworkPrefix"
    static let announcementPort: UInt16 = 10930

    /// Called once a projection session is actually starting so the subnet is learned.
    static func remember(phoneAddress: String) {
        let learned = prefix(of: phoneAddress)
        guard !learned.isEmpty, UserDefaults.standard.string(forKey: prefixKey) != learned else { return }
        UserDefaults.standard.set(learned, forKey: prefixKey)
    }

    static var learnedPrefix: String? { UserDefaults.standard.string(forKey: prefixKey) }

    static func matches(_ phoneAddress: String) -> Bool {
        guard let learned = UserDefaults.standard.string(forKey: prefixKey), !learned.isEmpty else { return false }
        return prefix(of: phoneAddress) == learned
    }

    /// True when the instrument answers on the announcement port, i.e. its projection page is open.
    static func probeAnnouncement(localIP: String, timeout: TimeInterval = 1.2) -> Bool {
        #if canImport(Darwin)
        guard let saved = UserDefaults.standard.string(forKey: TailingDiscovery.savedAddressKey),
              !saved.isEmpty, saved != localIP else { return false }
        guard let socket = try? TailingSocket.create() else { return false }
        do {
            try socket.connect(localIP: localIP, remoteIP: saved, port: announcementPort, timeout: timeout)
            socket.close()
            return true
        } catch {
            socket.close()
            return false
        }
        #else
        return false
        #endif
    }

    private static func prefix(of address: String) -> String {
        let parts = address.split(separator: ".")
        guard parts.count == 4 else { return "" }
        return parts.prefix(3).joined(separator: ".") + "."
    }
}
