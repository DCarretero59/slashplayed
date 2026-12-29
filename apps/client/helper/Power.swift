// The battery's gauge, read during play (op "power", SP_POWER_METER; the app's side is sppower.m). An app's own
// sandbox hides the battery's current, voltage, and charge from it, and from this extension, but the device's
// diagnostics relay reads the IORegistry for a paired computer, which through the tunnel is what this is.
//
// One request lasts the whole game: an open tunnel that nothing goes through wakes nobody, where a new helper
// and tunnel for each reading would. A request has one reply, so the readings go to the app over a loopback
// connection ("meterPort"), as Pair.swift's code comes, with the request's "meterToken" first. Each is a line of
// name=number. The app closing its end, or dying, ends the request.
//
// The relay answers with a whole registry entry, serial numbers and all. Only the numbers named here are taken
// out of it; nothing else is looked at, logged, or passed on.
import Foundation

/// The numbers under `keys` in the first registry entry of a class, or in its dictionary `inside`.
struct PowerWanted {
    let inside: String?
    let keys: [String]

    /// The gauge. PowerTelemetryData's Accumulated… is a running total of SystemLoad (mW), so the difference between
    /// two readings is the average over all the time between them, however seldom we ask.
    static let gauge = [
        PowerWanted(inside: nil, keys: ["InstantAmperage", "Voltage", "Temperature", "AppleRawCurrentCapacity",
                                        "AppleRawMaxCapacity", "ExternalConnected", "IsCharging", "UpdateTime"]),
        PowerWanted(inside: "PowerTelemetryData", keys: ["AccumulatedSystemLoad", "SystemLoadAccumulatorCount"]),
    ]
    /// iOS 27 moved the temperature here. The relay gives only the first of a phone's packs.
    static let pack = [PowerWanted(inside: "BatteryData", keys: ["Temperature"])]
}

/// Asks the relay for an entry's numbers; what the entry lacks is left out.
typealias PowerAsk = (_ entryClass: String, _ wanted: [PowerWanted]) throws -> [String: Int64]

struct PowerError: Error, CustomStringConvertible {
    let description: String
}

/// Sends the app a reading every `every` seconds until it closes the connection. `relay` connects to the relay; a
/// failed question is asked once more on a new connection, in case the relay ended the old one. `stuck` is called
/// when the app has closed its end and a question still hasn't come back: idevice's reads have no time limit.
func powerMeter(port: UInt16, token: String, every: Double, log: (String) -> Void,
                stuck: @escaping () -> Void = { exit(0) }, relay: () throws -> PowerAsk) throws -> String {
    let fd = try meterConnection(port: port, token: token)
    let done = DispatchSemaphore(value: 0)
    let ended = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while poll(&p, 1, -1) < 0 && errno == EINTR {}  // the app never writes: this is its end closing
        if done.wait(timeout: .now() + 2) == .timedOut { stuck() }
        ended.signal()
    }
    defer {
        // The thread's poll ends with the connection; the descriptor is closed only once nobody's on it.
        done.signal()
        shutdown(fd, SHUT_RDWR)
        ended.wait()
        close(fd)
    }
    var ask = try relay()
    var readings = 0
    var temperature: Int64?
    while true {
        let started = DispatchTime.now().uptimeNanoseconds
        var reading: [String: Int64]
        do {
            reading = try ask("IOPMPowerSource", PowerWanted.gauge)
        } catch {
            log("power: \(error); connecting to the relay again")
            ask = try relay()
            reading = try ask("IOPMPowerSource", PowerWanted.gauge)
        }
        guard reading["Voltage"] != nil else { throw PowerError(description: "the relay's battery entry has no voltage") }
        if reading["Temperature"] == nil {
            // It moves slowly: every third time is enough, and a phone without it isn't a failure.
            if readings % 3 == 0 { temperature = (try? ask("AppleSmartBatteryPack", PowerWanted.pack))?["Temperature"] }
            reading["Temperature"] = temperature
        }
        reading.merge(meterCost()) { a, _ in a }
        let line = reading.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") + "\n"
        guard line.utf8CString.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count - 1) }) == line.utf8.count else {
            return "power: the app closed the meter after \(readings) readings"
        }
        readings += 1
        let took = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&p, 1, Int32(max(0, every - took) * 1000)) > 0 {
            return "power: stopped after \(readings) readings"
        }
    }
}

/// What this process has cost so far: its CPU time (us), footprint, and what's left of its memory limit (KB).
private func meterCost() -> [String: Int64] {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func us(_ t: timeval) -> Int64 { Int64(t.tv_sec) * 1_000_000 + Int64(t.tv_usec) }
    var out = ["meterCPU": us(usage.ru_utime) + us(usage.ru_stime)]
    var vm = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    if result == KERN_SUCCESS {
        out["meterKB"] = Int64(vm.phys_footprint / 1024)
        out["meterLeftKB"] = Int64(vm.limit_bytes_remaining / 1024)
    }
    return out
}

private func meterConnection(port: UInt16, token: String) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw PowerError(description: "meter socket: errno \(errno)") }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    let hello = Array((token + "\n").utf8)
    guard connected == 0, write(fd, hello, hello.count) == hello.count else {
        let e = errno
        close(fd)
        throw PowerError(description: "connect to the app's meter: errno \(e) (\(String(cString: strerror(e))))")
    }
    return fd
}

#if SP_IDEVICE
import idevice

/// The diagnostics relay through the tunnel's RSD (com.apple.mobile.diagnostics_relay.shim.remote).
final class DiagnosticsRelay {
    private let client: OpaquePointer

    init(_ tunnel: Tunnel) throws {
        var client: OpaquePointer?
        try check("diagnostics relay", diagnostics_relay_client_connect_rsd(tunnel.adapter, tunnel.handshake, &client))
        self.client = client!
    }

    deinit { diagnostics_relay_client_free(client) }

    func ask(_ entryClass: String, _ wanted: [PowerWanted]) throws -> [String: Int64] {
        var entry: plist_t?
        try check("diagnostics relay \(entryClass)", diagnostics_relay_client_ioregistry(client, nil, nil, entryClass, &entry))
        guard let entry else { return [:] }
        defer { plist_free(entry) }
        var out: [String: Int64] = [:]
        for w in wanted {
            var dictionary: plist_t? = entry
            if let inside = w.inside { dictionary = plist_dict_get_item(entry, inside) }
            guard let dictionary else { continue }
            for key in w.keys {
                if let node = plist_dict_get_item(dictionary, key), let n = number(node) { out[key] = n }  // entry owns node
            }
        }
        return out
    }

    /// A discharge current is negative, and some systems write it as the unsigned number with the same bits.
    private func number(_ node: plist_t) -> Int64? {
        switch plist_get_node_type(node) {
        case PLIST_BOOLEAN:
            var b: UInt8 = 0
            plist_get_bool_val(node, &b)
            return Int64(b)
        case PLIST_INT:
            var u: UInt64 = 0, i: Int64 = 0
            plist_get_uint_val(node, &u)
            plist_get_int_val(node, &i)
            return i != 0 ? i : Int64(bitPattern: u)
        default:
            return nil
        }
    }
}
#endif
