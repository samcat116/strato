import Foundation
import StratoShared

#if canImport(Glibc)
import Glibc
#endif

/// How the host uses its network, as far as it decides what a port is for.
public struct HostNetworkUse: Sendable, Equatable {
    public var routing: HostRouting
    /// The Open vSwitch bridge of each device that is on one.
    public var bridges: [String: String]
    /// The devices between VMs and the site's outside network: the bridge at a
    /// LAN site, the links that the kernel routes to at any other.
    public var uplinkDevices: Set<String>
    /// The address that other hosts send tunnel packets to.
    public var tunnelAddress: String?

    public init(
        routing: HostRouting, bridges: [String: String] = [:], uplinkDevices: Set<String> = [],
        tunnelAddress: String? = nil
    ) {
        self.routing = routing
        self.bridges = bridges
        self.uplinkDevices = uplinkDevices
        self.tunnelAddress = tunnelAddress
    }
}

/// Reads the network ports of the host's cards from sysfs. Everything is best
/// effort: what can't be read is left out of the port.
///
/// Keeps the previous counters, because traffic is a difference between two
/// samples, and the names of cards, because the database of names is large.
public struct HostNetworkPortProbe: Sendable {
    private struct Counters {
        var received: UInt64
        var sent: UInt64
        var time: ContinuousClock.Instant
    }

    private let devices: String
    private let cardDatabases: [String]
    private let connector: @Sendable (String) -> String?
    private var counters: [String: Counters] = [:]
    private var cardModels: [String: String?] = [:]

    public init(
        devices: String = "/sys/class/net",
        cardDatabases: [String] = ["/usr/share/misc/pci.ids", "/usr/share/hwdata/pci.ids"],
        connector: @escaping @Sendable (String) -> String? = Self.connector
    ) {
        self.devices = devices
        self.cardDatabases = cardDatabases
        self.connector = connector
    }

    /// Nil when the host has no sysfs, such as a Mac.
    public mutating func sample(use: HostNetworkUse?, at time: ContinuousClock.Instant = .now) -> [HostNetworkPort]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: devices) else { return nil }
        let physical = Set(names.filter(isPort))
        let uplink = ports(under: use?.uplinkDevices ?? [], physical: physical, use: use)
        let defaults = ports(
            under: Set(use?.routing.defaultRoutes.compactMap(\.device) ?? []), physical: physical, use: use)
        let tunnels = ports(carryingTunnelsOf: use, defaults: defaults, physical: physical)

        var samples: [String: Counters] = [:]
        let result = physical.map { name in
            var port = HostNetworkPort(name: name, linkUp: read(name, "carrier") == "1")
            // The kernel says -1 or fails without a link.
            if port.linkUp, let speed = read(name, "speed").flatMap(Int64.init), speed > 0, speed < Int64(UInt32.max) {
                port.speedMbps = speed
            }
            port.optionalConnector = exists(name, "wireless") || exists(name, "phy80211") ? "wireless" : connector(name)
            port.optionalMacAddress = read(name, "address")
            port.optionalMtu = read(name, "mtu").flatMap(Int64.init)
            port.optionalDriver = target(name, "device/driver")
            if let card = cardAddress(name) {
                port.cardAddress = card
                port.optionalCardModel = cardModel(name)
            }
            port.optionalAttachedTo =
                use?.bridges[name] ?? target(name, "master").flatMap { $0 == "ovs-system" ? nil : $0 }
            if let use {
                port.addresses.values = use.routing.addresses.filter { $0.device == name }.map(\.cidr).sorted()
            }
            port.carriesVmUplink = uplink.contains(name)
            port.carriesTunnels = tunnels.contains(name)
            port.carriesDefaultRoute = defaults.contains(name)
            if let errors = sum(name, ["rx_errors", "tx_errors"]) { port.errorCount = Int64(clamping: errors) }
            if let received = sum(name, ["rx_bytes"]), let sent = sum(name, ["tx_bytes"]) {
                let current = Counters(received: received, sent: sent, time: time)
                samples[name] = current
                if let previous = counters[name], previous.time < time {
                    port.optionalReceivedBitsPerSecond = Self.rate(from: previous, to: current, \.received)
                    port.optionalSentBitsPerSecond = Self.rate(from: previous, to: current, \.sent)
                }
            }
            return port
        }
        counters = samples
        return result.sorted {
            $0.cardAddress == $1.cardAddress
                ? $0.name.compare($1.name, options: .numeric) == .orderedAscending : $0.cardAddress < $1.cardAddress
        }
    }

    // MARK: - What a port is for

    /// The ports that packets of `names` leave through, looking below bonds,
    /// VLANs and bridges.
    private func ports(under names: Set<String>, physical: Set<String>, use: HostNetworkUse?) -> Set<String> {
        var found: Set<String> = []
        var seen: Set<String> = []
        var waiting = Array(names)
        while let name = waiting.popLast() {
            guard seen.insert(name).inserted else { continue }
            if physical.contains(name) {
                found.insert(name)
                continue
            }
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: "\(devices)/\(name)")) ?? []
            waiting += entries.filter { $0.hasPrefix("lower_") }.map { String($0.dropFirst("lower_".count)) }
            waiting += use?.bridges.filter { $0.value == name }.keys.map { $0 } ?? []
        }
        return found
    }

    private func ports(
        carryingTunnelsOf use: HostNetworkUse?, defaults: Set<String>, physical: Set<String>
    ) -> Set<String> {
        guard let use, let address = use.tunnelAddress else { return [] }
        let device = use.routing.addresses.first { $0.ip == address }?.device
        // An address on the loopback is reached through every upstream link.
        guard let device, device != "lo" else { return defaults }
        return ports(under: [device], physical: physical, use: use)
    }

    // MARK: - sysfs

    /// Whether the device is an Ethernet or Wi-Fi port of a card, and not one
    /// that software made or a virtual function of a port.
    private func isPort(_ name: String) -> Bool {
        exists(name, "device") && !exists(name, "device/physfn") && read(name, "type") == "1"
    }

    private func exists(_ name: String, _ entry: String) -> Bool {
        FileManager.default.fileExists(atPath: "\(devices)/\(name)/\(entry)")
    }

    private func read(_ name: String, _ entry: String) -> String? {
        guard let text = try? String(contentsOfFile: "\(devices)/\(name)/\(entry)", encoding: .utf8) else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// The name of what a link points to.
    private func target(_ name: String, _ entry: String) -> String? {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "\(devices)/\(name)/\(entry)"))
            .map { ($0 as NSString).lastPathComponent }
    }

    private func sum(_ name: String, _ counters: [String]) -> UInt64? {
        let values = counters.compactMap { read(name, "statistics/\($0)").flatMap(UInt64.init) }
        return values.count == counters.count ? values.reduce(0) { $0.addingReportingOverflow($1).partialValue } : nil
    }

    /// `0000:05:00` for the function `0000:05:00.1`. A virtio device is one level
    /// below its card. Nil for a port on USB.
    private func cardAddress(_ name: String) -> String? {
        let path = URL(fileURLWithPath: "\(devices)/\(name)/device").resolvingSymlinksInPath().pathComponents
        guard var card = path.last else { return nil }
        if card.hasPrefix("virtio"), let parent = path.dropLast().last { card = parent }
        guard card.wholeMatch(of: /[0-9a-f]{4,}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]/) != nil else { return nil }
        return String(card.dropLast(2))
    }

    private mutating func cardModel(_ name: String) -> String? {
        guard let vendor = read(name, "device/vendor")?.dropFirst(2),
            let device = read(name, "device/device")?.dropFirst(2)
        else { return nil }
        let key = "\(vendor):\(device)"
        if let known = cardModels[key] { return known }
        let model = cardDatabases.lazy.compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }.first
            .flatMap { Self.model(vendor: String(vendor), device: String(device), in: $0) }
        cardModels[key] = .some(model)
        return model
    }

    /// Looks up a card in the format of pci.ids: a line for each vendor, and
    /// below it a line with a tab for each of its devices.
    static func model(vendor: String, device: String, in database: String) -> String? {
        var vendorName: Substring?
        for line in database.split(separator: "\n") where !line.hasPrefix("#") {
            if !line.hasPrefix("\t") {
                if vendorName != nil { return nil }
                if line.hasPrefix(vendor + "  ") { vendorName = line.dropFirst(vendor.count + 2) }
            } else if let vendorName, line.hasPrefix("\t\(device)  ") {
                return "\(vendorName) \(line.dropFirst(device.count + 3))"
            }
        }
        return nil
    }

    private static func rate(
        from previous: Counters, to current: Counters, _ value: KeyPath<Counters, UInt64>
    ) -> Int64? {
        // A driver that restarts sets its counters to zero.
        guard current[keyPath: value] >= previous[keyPath: value] else { return nil }
        let bits = Double(current[keyPath: value] - previous[keyPath: value]) * 8
        return Int64(exactly: (bits / ((current.time - previous.time) / .seconds(1))).rounded())
    }

    /// What plugs into a port, which only the driver knows.
    public static func connector(_ name: String) -> String? {
        #if canImport(Glibc)
        let nameSize = 16
        guard name.utf8.count < nameSize else { return nil }
        let descriptor = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        // struct ethtool_cmd with the command ETHTOOL_GSET. Its byte 15 is the port.
        var settings = [UInt8](repeating: 0, count: 44)
        withUnsafeBytes(of: UInt32(1)) { settings.replaceSubrange(0..<4, with: $0) }
        // struct ifreq: the device's name and a pointer to the command.
        var request = [UInt8](repeating: 0, count: 40)
        request.replaceSubrange(0..<name.utf8.count, with: name.utf8)
        let result = settings.withUnsafeMutableBytes { settings in
            withUnsafeBytes(of: UInt(bitPattern: settings.baseAddress)) {
                request.replaceSubrange(nameSize..<nameSize + $0.count, with: $0)
            }
            // SIOCETHTOOL
            return request.withUnsafeMutableBytes { ioctl(descriptor, 0x8946, $0.baseAddress!) }
        }
        guard result == 0 else { return nil }
        return switch settings[15] {
        case 0: "twisted_pair"
        case 3: "fibre"
        case 5: "direct_attach"
        default: "other"
        }
        #else
        return nil
        #endif
    }
}
