// Run the real monitor without privileges. Only the checker reads test fixtures.
import Foundation

let files = FileManager.default
let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try files.createDirectory(at: folder, withIntermediateDirectories: false)
defer { try? files.removeItem(at: folder) }
let lease = folder.appendingPathComponent("lease")
try files.createDirectory(at: lease, withIntermediateDirectories: false)
let snapshot = folder.appendingPathComponent("session/status")
let fixture = folder.appendingPathComponent("check.sh")
enum Commands {
    static var check: String { "exec /bin/sh " + Admin.quote(fixture.path) + " \"$@\"" }
}

func setChecker(_ vpn: String, _ tunnel: String, client: String = "Shadowrocket", exit: Int = 0,
                before: String = "") throws {
    // The call sites pass the old display form such as "Connected (utun4)".
    let parts = vpn.split(separator: " ", maxSplits: 1).map(String.init)
    let vpnState = parts[0]
    let interface = parts.count == 2 ? String(parts[1].dropFirst().dropLast()) : ""
    let script = """
    \(before)
    [ "${1:-}" = --porcelain ] || { echo 'The app must request the porcelain form.' >&2; exit 3; }
    echo 'protection=on'
    echo 'tunnel=\(tunnel)'
    echo 'client-name=\(client)'
    echo 'vpn=\(vpnState)'
    \(interface.isEmpty ? "" : "echo 'vpn-interface=\(interface)'")
    exit \(exit)
    """
    try script.write(to: fixture, atomically: true, encoding: .utf8)
}

@discardableResult
func expect(_ state: GuardState, event: String, seconds: TimeInterval = 2) -> String {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
        if let data = try? String(contentsOf: snapshot, encoding: .utf8),
           data.components(separatedBy: .newlines).contains("vpn-event=" + event),
           GuardStatus(snapshot: data).state == state { return data }
        Thread.sleep(forTimeInterval: 0.02)
    } while ProcessInfo.processInfo.systemUptime < deadline
    fatalError("Missing \(state) for event \(event)")
}

// The launcher must return right away: osascript burns CPU for as long as it waits.
// Reading to EOF also proves that the monitor does not keep the launcher's pipe open.
func launchMonitor(snapshot: URL, lease: URL) throws -> Admin.Result {
    let launcher = Process()
    let pipe = Pipe()
    // Block SIGALRM in the child itself so Process() cannot reset the mask before
    // the monitor starts. Both event wake-ups and timeout retries must still work.
    launcher.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    launcher.arguments = ["-c", """
        import os, signal, sys
        signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGALRM})
        os.setpgid(0, 0)
        os.execl("/bin/sh", "sh", "-c", sys.argv[1])
        """, Admin.monitor(snapshot: snapshot, pid: getpid(), lease: lease)]
    launcher.standardOutput = pipe
    launcher.standardError = pipe
    try launcher.run()
    let finished = DispatchSemaphore(value: 0)
    var data = Data()
    DispatchQueue.global().async {
        data = pipe.fileHandleForReading.readDataToEndOfFile()
        launcher.waitUntilExit()
        finished.signal()
    }
    guard finished.wait(timeout: .now() + 5) == .success else {
        launcher.terminate()
        fatalError("The launcher must not wait for the monitor")
    }
    let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    // macOS ends the idle authorization helper after a few minutes, and launchd then
    // signals its whole process group. A monitor left in that group dies with it.
    if let pid = pid_t(message) {
        precondition(getpgid(pid) != launcher.processIdentifier, "The monitor must leave the launcher's process group")
    }
    return Admin.Result(ok: launcher.terminationStatus == 0, cancelled: false, message: message)
}

func waitForEnd(_ result: @autoclosure () -> Admin.Result?, seconds: TimeInterval = 5) -> Admin.Result {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if let result = result() { return result }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    fatalError("The end of the monitor was not reported")
}

try setChecker("Disconnected", "none")
let launched = try launchMonitor(snapshot: snapshot, lease: lease)
precondition(launched.ok, launched.message)
let monitorPID = pid_t(launched.message)!
precondition(getpriority(PRIO_PROCESS, id_t(monitorPID)) == getpriority(PRIO_PROCESS, 0),
             "The monitor must keep the normal priority")
var ended: Admin.Result?
Admin.watchMonitor(launched, lease: lease) { ended = $0 }
expect(.blocked, event: "")

// The event arrives before the checker sees the new profile. Retry after the guard tick.
precondition(Admin.wakeMonitor(snapshot: snapshot, event: "A:Shadowrocket:Connected"))
expect(.attention, event: "A:Shadowrocket:Connected")
try setChecker("Connected (utun4)", "utun4")
expect(.active, event: "A:Shadowrocket:Connected", seconds: 5)

// The profile is now disconnected but the old tunnel rule is still installed.
try setChecker("Disconnected", "utun4", exit: 2)
precondition(Admin.wakeMonitor(snapshot: snapshot, event: "B:Shadowrocket:Disconnected"))
expect(.attention, event: "B:Shadowrocket:Disconnected")
try setChecker("Disconnected", "none")
expect(.blocked, event: "B:Shadowrocket:Disconnected", seconds: 5)

// A rapid reconnect supersedes the previous check even within the same wall-clock second.
try setChecker("Connected (utun8)", "utun8")
precondition(Admin.wakeMonitor(snapshot: snapshot, event: "C:Shadowrocket:Disconnected"))
precondition(Admin.wakeMonitor(snapshot: snapshot, event: "D:Shadowrocket:Connected"))
expect(.active, event: "D:Shadowrocket:Connected")

// A Shadowrocket check must not acknowledge a Happ Plus connect event.
precondition(Admin.wakeMonitor(snapshot: snapshot, event: "E:Happ Plus:Connected"))
expect(.attention, event: "E:Happ Plus:Connected")
try setChecker("Connected (utun10)", "utun10", client: "Happ Plus")
expect(.active, event: "E:Happ Plus:Connected", seconds: 5)

try setChecker("Disconnected", "utun10", client: "Happ Plus", exit: 2)
precondition(Admin.wakeMonitor(snapshot: snapshot, event: "F:Happ Plus:Disconnected"))
expect(.attention, event: "F:Happ Plus:Disconnected")
try setChecker("Disconnected", "none", client: "Happ Plus")
expect(.blocked, event: "F:Happ Plus:Disconnected", seconds: 5)

// Hold the old check open while the new selection is applied. Then let it
// finish before the new, already-connected profile reports its current state.
let ready = folder.appendingPathComponent("ready")
let release = folder.appendingPathComponent("release")
let newRelease = folder.appendingPathComponent("new-release")
func waitForRelease(_ file: URL) -> String {
    """
    attempts=0
    while [ ! -e \(Admin.quote(file.path)) ] && [ "$attempts" -lt 250 ]; do
        sleep 0.02
        attempts=$((attempts + 1))
    done
    [ -e \(Admin.quote(file.path)) ] || exit 2
    """
}
try setChecker("Disconnected", "none", client: "Happ Plus", before: """
    touch \(Admin.quote(ready.path))
    \(waitForRelease(release))
    """)
let previous = VPNCheckEvent(clientName: "Happ Plus", state: .disconnected)
precondition(Admin.wakeMonitor(snapshot: snapshot, event: previous.token))
let deadline = ProcessInfo.processInfo.systemUptime + 2
while !files.fileExists(atPath: ready.path) && ProcessInfo.processInfo.systemUptime < deadline {
    Thread.sleep(forTimeInterval: 0.02)
}
precondition(files.fileExists(atPath: ready.path), "The old checker should be in flight")

try setChecker("Connected (utun11)", "utun11", before: waitForRelease(newRelease))
let selected = VPNCheckEvent(clientName: "Shadowrocket", state: .refresh)
precondition(Admin.wakeMonitor(snapshot: snapshot, event: selected.token))
try Data().write(to: release)
let late = expect(.blocked, event: previous.token)
precondition(!selected.matches(late) && !GuardStatus(snapshot: late).belongs(to: selected.clientName))
try Data().write(to: newRelease)
let latest = expect(.active, event: selected.token)
precondition(selected.matches(latest) && GuardStatus(snapshot: latest).belongs(to: selected.clientName))
precondition(GuardStatus(snapshot: latest).tunnel == "utun11")

RunLoop.main.run(until: Date().addingTimeInterval(0.1))
precondition(ended == nil, "A running monitor must not be reported as stopped")
try files.removeItem(at: lease)
precondition(Admin.wakeMonitor(snapshot: snapshot, event: "stop"))
precondition(waitForEnd(ended).ok, "Ending the lease stops the monitor without an error")
precondition(!files.fileExists(atPath: snapshot.deletingLastPathComponent().path))

// A monitor that dies while the app still needs it is a failure, even if it died before the watch began.
try setChecker("Disconnected", "none")
for early in [false, true] {
    let name = early ? "early" : "late"
    let lease = folder.appendingPathComponent("lease-" + name)
    try files.createDirectory(at: lease, withIntermediateDirectories: false)
    let launched = try launchMonitor(snapshot: folder.appendingPathComponent("session-\(name)/status"), lease: lease)
    let pid = pid_t(launched.message)!
    var ended: Admin.Result?
    if early {
        kill(pid, SIGKILL)
        while kill(pid, 0) == 0 { Thread.sleep(forTimeInterval: 0.02) }
    }
    Admin.watchMonitor(launched, lease: lease) { ended = $0 }
    if !early { kill(pid, SIGKILL) }
    let result = waitForEnd(ended)
    precondition(!result.ok && !result.cancelled && !result.message.isEmpty)
}

// A setup error still reaches the app, and a cancelled authorization passes through unchanged.
let occupied = folder.appendingPathComponent("occupied")
try files.createDirectory(at: occupied, withIntermediateDirectories: false)
let refused = try launchMonitor(snapshot: occupied.appendingPathComponent("status"), lease: folder)
precondition(!refused.ok && refused.message.contains("File exists") && files.fileExists(atPath: occupied.path))
var passed: Admin.Result?
Admin.watchMonitor(Admin.Result(ok: false, cancelled: true, message: "(-128)"), lease: folder) { passed = $0 }
precondition(waitForEnd(passed).cancelled)
var unreadable: Admin.Result?
Admin.watchMonitor(Admin.Result(ok: true, cancelled: false, message: ""), lease: folder) { unreadable = $0 }
precondition(!waitForEnd(unreadable).ok)
print("Detached launch, both clients, convergence retries, rapid reconnect, in-flight switch and monitor cleanup passed.")
