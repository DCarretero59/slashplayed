// The power meter (SP_POWER_METER) on the Mac against a made-up relay: the launcher's side (sppower.m) and the
// helper's loop (helper/Power.swift) as they ship, over their real loopback connection. Only the helper's start and
// idevice's relay client are stand-ins. One situation a run, since the meter's state lasts a process;
// PowerMeterTests (the companion's) builds this and runs each.
import Foundation

nonisolated(unsafe) var lines: [String] = []          // what would go to the log
nonisolated(unsafe) var starts = 0                    // helpers started
nonisolated(unsafe) var replies: [String] = []        // how each ended
nonisolated(unsafe) var relays = 0                    // relay connections
nonisolated(unsafe) var asked: [String] = []          // entry classes asked for
nonisolated(unsafe) var stuck = 0
let lock = NSLock()
func locked<T>(_ body: () -> T) -> T { lock.withLock(body) }

/// The made-up relay's answer to its nth question about the gauge, nil for a failure.
nonisolated(unsafe) var gauge: (Int) -> [String: Int64]? = { _ in nil }
nonisolated(unsafe) var packTemperature: Int64?
nonisolated(unsafe) var startHelper = true, rejected = false, hang = false

func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { return }
    print("FAIL line \(line): \(what)\nlog:\n\(locked { lines }.joined(separator: "\n"))\nreplies: \(locked { replies })")
    exit(1)
}

func wait(_ what: String, _ seconds: Double = 5, line: Int = #line, until ok: () -> Bool) {
    let end = Date().addingTimeInterval(seconds)
    while !locked(ok) {
        check(Date() < end, "waited for \(what)", line: line)
        usleep(5000)
    }
}

// spjit.m's: "starts" the helper on a thread of this process.
@_cdecl("sp_jit_power")
public func jitPower(_ meter: NSDictionary, _ done: @escaping @convention(block) (NSDictionary?) -> Void) -> Bool {
    locked { starts += 1 }
    guard startHelper else { return false }
    let port = UInt16(meter["meterPort"] as! Int), token = meter["meterToken"] as! String
    check((5...60).contains(meter["meterEvery"] as! Double), "the interval is \(meter["meterEvery"]!)")
    Thread.detachNewThread {
        if rejected { return done(["ok": false, "summary": "no tunnel: refused", "rejected": true]) }
        var reply: [String: Any]
        do {
            reply = ["ok": true, "summary": try powerMeter(port: port, token: token, every: 0.05, log: { _ in },
                                                          stuck: { locked { stuck += 1 } }, relay: connectRelay)]
        } catch {
            reply = ["ok": false, "summary": "\(error)"]
        }
        locked { replies.append(reply["summary"] as! String) }
        done(reply as NSDictionary)
    }
    return true
}

func connectRelay() throws -> PowerAsk {
    locked { relays += 1 }
    return { entryClass, wanted in
        let n = locked { () -> Int in
            asked.append(entryClass)
            return asked.filter { $0 == "IOPMPowerSource" }.count
        }
        while hang { usleep(1000) }
        // Whatever the relay has, only these are taken: nothing that names the phone or its battery.
        let names = Set(wanted.flatMap(\.keys))
        check(names.isSubset(of: ["InstantAmperage", "Voltage", "Temperature", "AppleRawCurrentCapacity", "AppleRawMaxCapacity",
                                  "ExternalConnected", "IsCharging", "UpdateTime", "AccumulatedSystemLoad",
                                  "SystemLoadAccumulatorCount"]), "asked for \(names)")
        if entryClass == "AppleSmartBatteryPack" { return packTemperature.map { ["Temperature": $0] } ?? [:] }
        guard let answer = locked({ gauge(n) }) else { throw PowerError(description: "the relay closed the connection") }
        return answer.filter { names.contains($0.key) }
    }
}

func window(_ secs: Double = 31) { sp_power_window(secs) { s in let line = String(cString: s); locked { lines.append(line) } } }
func readings(_ n: Int) { wait("\(n) readings") { asked.filter { $0 == "IOPMPowerSource" }.count > n } }  // one more asked: n are in
func last() -> String { locked { lines.last ?? "" } }

/// An iPhone's answer: 1,100 mA out at 4.2 V, and 4.6 W of load a second into the running total.
func phone(_ n: Int) -> [String: Int64] {
    ["InstantAmperage": -1100, "Voltage": 4200, "Temperature": 3312, "AppleRawCurrentCapacity": 2913, "AppleRawMaxCapacity": 4870,
     "ExternalConnected": 0, "IsCharging": 0, "UpdateTime": Int64(Date().timeIntervalSince1970) - 14,
     "AccumulatedSystemLoad": 1_000_000 + Int64(n) * 46_000, "SystemLoadAccumulatorCount": 500 + Int64(n) * 10, "Serial": 12345]
}

let mode = CommandLine.arguments.dropFirst().first ?? ""
if mode != "off" { setenv("SP_POWER_METER", "1", 1) }
switch mode {
case "off":
    for _ in 0..<3 { window() }
    check(starts == 0 && lines.isEmpty, "off, the meter does nothing")

case "play":
    gauge = phone
    window()
    check(lines == ["power: reading the battery's gauge every 10 s through the helper"], "the first window only starts it")
    readings(4)
    window()
    for want in ["power: 4.60 W (system, ", "| battery -1100 mA at 4.200 V, 4.62 W, 2913 of 4870 mAh, 33.1 C | unplugged |", " readings in 31 s, ",
                 " s old | helper "] {
        check(last().contains(want), "the line has \(want)")
    }
    // The next window's average starts at this one's last reading, so nothing falls between them.
    var changed: Int?  // 2 W from the reading after this one
    gauge = { n in
        let from = changed ?? n - 1
        changed = from
        var r = phone(n)
        r["AccumulatedSystemLoad"] = phone(from)["AccumulatedSystemLoad"]! + Int64(n - from) * 20_000
        return r
    }
    let before = locked { asked.count }
    wait("more readings") { asked.count > before + 3 }
    window()
    wait("more readings") { asked.count > before + 7 }
    window()
    check(last().hasPrefix("power: 2.00 W (system, "), "a window's average is its own")
    func sum(_ pattern: Regex<(Substring, Substring)>) -> Int { lines.compactMap { $0.firstMatch(of: pattern) }.reduce(0) { $0 + Int($1.1)! } }
    check(sum(#/, (\d+) samples/#) == 10 * (sum(#/(\d+) readings/#) - 1), "the windows cover all the time between the readings")
    check(starts == 1 && relays == 1 && !asked.contains("AppleSmartBatteryPack"), "one helper, one connection, no needless question")

case "charging", "plugged":
    gauge = { n in
        var r = phone(n)
        r["ExternalConnected"] = 1
        r["IsCharging"] = mode == "charging" ? 1 : 0
        r["InstantAmperage"] = mode == "charging" ? 2000 : 0
        return r
    }
    window()
    readings(3)
    window()
    check(last().contains(mode == "charging" ? "| CHARGING, the battery's watts aren't the phone's use" : "| PLUGGED IN, the"), "it says so")
    check(last().hasPrefix("power: 4.60 W (system, "), "the system's load still holds")

case "no-telemetry":
    let plain = ["InstantAmperage", "Voltage", "ExternalConnected", "UpdateTime"]
    gauge = { n in phone(n).filter { plain.contains($0.key) }.merging(n > 5 ? ["ExternalConnected": 1] : [:]) { $1 } }
    window()
    readings(3)
    window()
    check(last().hasPrefix("power: 4.62 W (battery) | battery -1100 mA at 4.200 V, 4.62 W | unplugged"), "the battery's own")
    let before = locked { asked.count }
    wait("more readings") { asked.count > before + 5 }
    window()
    wait("more readings") { asked.count > before + 8 }
    window()
    check(last().hasPrefix("power: unknown | ") && last().contains("PLUGGED IN"), "plugged in, the battery's isn't the phone's")

case "pack":  // iOS 27: the temperature is in the pack's entry
    gauge = { n in phone(n).filter { $0.key != "Temperature" } }
    packTemperature = 2639
    window()
    readings(6)
    window()
    check(last().contains("mAh, 26.4 C |"), "the pack's temperature")
    let packs = asked.filter { $0 == "AppleSmartBatteryPack" }.count
    check(packs >= 2 && packs <= 3, "asked every third time, not \(packs) times")

case "reconnect":  // the relay ends a connection now and then
    gauge = { n in n % 4 == 3 ? nil : phone(n) }
    window()
    readings(9)
    window()
    check(starts == 1 && relays >= 3 && last().contains("4.60 W"), "a new connection, the same helper")

case "gone":  // it never answers: started again after 1, 2, 4, and 8 windows, then no more
    var at: [Int] = []
    for i in 0..<40 {
        let had = starts
        window()
        if starts > had {
            at.append(i)
            wait("the helper's end") { replies.count == starts }
            usleep(20000)
        }
    }
    check(at == [0, 1, 3, 7, 15], "started in windows \(at)")
    check(lines.filter { $0.contains("not trying again") }.count == 1 && last().contains("the relay closed the connection"), "says why, once")

case "back":  // it works again after a failure
    gauge = { n in n < 6 ? nil : phone(n) }
    for _ in 0..<12 {
        window()
        usleep(120_000)
    }
    check(last().hasPrefix("power: 4.60 W"), "back by itself")

case "rejected", "no-record":
    rejected = mode == "rejected"
    startHelper = rejected
    for _ in 0..<20 {
        window()
        usleep(10000)
    }
    check(starts == 1 && lines.filter { $0.contains("not trying again") }.count == 1, "asked once")

case "silent":  // readings stop coming, the helper still there: two windows, and it's ended and started again
    gauge = phone
    window()
    readings(3)
    window()
    hang = true
    usleep(100_000)
    window()  // may have had one more
    window()
    window()
    wait("the hung question given up") { stuck == 1 }
    hang = false
    wait("the helper's end") { replies.count == 1 }
    usleep(20000)
    window()
    wait("another helper") { starts == 2 }

case "stop":  // the game quits
    gauge = phone
    window()
    readings(3)
    let t = Date()
    sp_power_stop()
    wait("the helper's end") { replies.count == 1 }
    check(-t.timeIntervalSinceNow < 0.5 && replies[0].contains("stopped after"), "it ends at once")
    let had = lines.count
    window()
    check(lines.count == had && starts == 1, "and stays ended")

case "stop-stuck":
    gauge = phone
    window()
    readings(2)
    hang = true
    usleep(100_000)
    sp_power_stop()
    wait("the hung question given up") { stuck == 1 }

case "cost":  // what the launcher's side and the loop cost, per reading
    gauge = phone
    window()
    readings(80)
    window()
    print(last())

default:
    print("usage: power <off|play|charging|plugged|no-telemetry|pack|reconnect|gone|back|rejected|no-record|silent|stop|stop-stuck|cost>")
    exit(2)
}
