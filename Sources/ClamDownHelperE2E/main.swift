// End-to-end checks of the helper on the Mac's own fans, run by hand. Never bundled with the app.
//
//   sudo .build/debug/ClamDownHelperE2E takeStopped
//
// Each check runs the helper's own `HelperCore` with the real SMC, ticking every 3 seconds behind a `TickGate` as
// `ClamDownHelper` does, and plays the app: it sends the fan policy and polls the cooling status meanwhile. What it
// does not cover is the process around the core: launchd, XPC and the code-signing check.
// Prints what it saw to stderr and ends with "PASS" (exit 0), "FAIL: ..." (exit 1) or "NOT RUN: ..." (exit 2,
// a precondition was not met). It hands the fans back to macOS on every way out but SIGKILL; after that, run
// `sudo .build/debug/ClamDownFanProbe release`.
import Foundation
import ClamDownHelperKit
import ClamDownSensors
import ClamDownShared

private let usage = """
    usage: ClamDownHelperE2E <check>
      takeStopped   the helper takes fans that stand at 0 rpm: it keeps answering the app while macOS makes it wait,
                    writes no fault, sets every fan in manual mode, then hands them back. Root. Run it at idle,
                    lid open, with ClamDown's Fan Control off and ClamDown turned off.
    """

/// How long the app waits for any answer from the helper (`ClamDownController.helperAnswerLimit`).
private let appAnswerLimit: Duration = .seconds(5)
/// The SMC's longest refusal of stopped fans (14.6 s, `SMCFanHardware.takeOver`) is inside the hardware's 20 s
/// wait; this adds a tick on each side.
private let takeOverLimit: Duration = .seconds(26)

/// How long the SMC may take to show the fans back in automatic mode after the hand-back returned.
private let handBackLimit: Duration = .seconds(15)

private func note(_ line: String) {
    var text = "ClamDownHelperE2E: \(line)\n"
    text.withUTF8 { _ = write(STDERR_FILENO, $0.baseAddress, $0.count) }
}

private func seconds(_ duration: Duration) -> String {
    let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    return String(format: "%.1f s", value)
}

private func fanSummary(_ reading: HardwareReading) -> String {
    reading.fans.map { String(format: "%.0f rpm", $0.rpm) }.joined(separator: ", ")
}

private func isManual(_ modes: (ftst: Double?, fanModes: [Double?])) -> Bool {
    modes.ftst == 1 || modes.fanModes.contains(1)
}

private func describe(_ modes: (ftst: Double?, fanModes: [Double?])) -> String {
    let text: (Double?) -> String = { $0.map { String(format: "%.0f", $0) } ?? "unreadable" }
    return "Ftst \(text(modes.ftst)), F<n>Md \(modes.fanModes.map(text).joined(separator: "/"))"
}

/// What the core wrote down, for the checks to read back.
private final class RecordingJournal: HelperJournal, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(failure: Bool, message: String)] = []
    private var ticks: [FanTick.Outcome] = []

    func change(_ topic: JournalTopic, _ message: String) {
        lock.withLock { entries.append((false, message)) }
        note("helper: \(message)")
    }

    func failure(_ topic: JournalTopic, _ message: String) {
        lock.withLock { entries.append((true, message)) }
        note("helper FAILURE: \(message)")
    }

    func record(_ tick: FanTick) {
        lock.withLock { ticks.append(tick.outcome) }
        let rpm = tick.fanRPM.map { String(format: "%.0f", $0) }.joined(separator: "/")
        let targets = tick.targets.map { $0.map { String(format: "%.0f", $0) }.joined(separator: "/") } ?? "-"
        note("tick: \(tick.outcome.rawValue), rpm \(rpm), targets \(targets)")
    }

    var failures: [String] { lock.withLock { entries.filter(\.failure).map(\.message) } }
    var outcomes: [FanTick.Outcome] { lock.withLock { ticks } }
}

/// A fan-only session never touches the sleep settings; a pmset call is a failure of the check.
private struct RefusingPmset: PmsetRunning {
    struct Called: Error, CustomStringConvertible {
        let command: PmsetCommand
        var description: String { "pmset was called during a fan-only session: \(command)" }
    }
    func run(_ command: PmsetCommand) throws -> String { throw Called(command: command) }
}

/// The longest time one app request waited for the helper's actor.
private actor LatencyLog {
    private(set) var longest: Duration = .zero
    private(set) var count = 0
    func add(_ duration: Duration) {
        count += 1
        longest = max(longest, duration)
    }
}

private enum Verdict: Error {
    case fail(String)
    case notRun(String)
}

private func takeStopped(_ hardware: SMCFanHardware) async throws {
    let modes = hardware.controlModes()
    guard modes.ftst != 1, !modes.fanModes.contains(1) else {
        throw Verdict.notRun("the fans are already in manual mode: turn ClamDown and its Fan Control off, then run "
            + "`sudo .build/debug/ClamDownFanProbe release` if they stay manual")
    }
    var reading = try hardware.read()
    let waitStart = ContinuousClock.now
    while reading.fans.contains(where: { $0.rpm > 0 }), ContinuousClock.now - waitStart < .seconds(60) {
        try await Task.sleep(for: .seconds(1))
        reading = try hardware.read()
    }
    guard !reading.fans.contains(where: { $0.rpm > 0 }) else {
        throw Verdict.notRun("the fans did not stop within 60 s (\(fanSummary(reading))): let the Mac idle and cool")
    }
    note("fans stopped (\(fanSummary(reading))); starting the helper's core")

    let state = FileManager.default.temporaryDirectory.appendingPathComponent("ClamDownHelperE2E-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: state) }
    let journal = RecordingJournal()
    let core = HelperCore(
        runner: RefusingPmset(),
        store: FileSavedStateStore(url: state.appendingPathComponent("state.json")),
        originals: FileOriginalSettingsStore(url: state.appendingPathComponent("original.json")),
        fans: hardware,
        lid: SystemLid(),
        idle: SystemIdle(),
        thermal: SystemThermalState(),
        journal: journal
    )
    // As `ClamDownHelper` ticks.
    let tickGate = TickGate()
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    timer.schedule(deadline: .now() + 3, repeating: 3)
    timer.setEventHandler {
        tickGate.start {
            _ = await core.checkWatchdog()
            await core.updateFans()
        }
    }
    timer.resume()
    defer { timer.cancel() }

    // As the app: the policy now and every 10 s, the cooling status every half second.
    let policy = FanPolicy(points: [FanPoint(temperature: 40, speed: 30), FanPoint(temperature: 90, speed: 100)],
                           onlyWhenLidClosed: false)
    let owner = UUID()
    let latency = LatencyLog()
    let app = Task {
        var lastPolicy: ContinuousClock.Instant?
        while !Task.isCancelled {
            if lastPolicy.map({ ContinuousClock.now - $0 >= .seconds(10) }) ?? true {
                lastPolicy = .now
                let start = ContinuousClock.now
                try await core.setFanPolicy(policy, owner: owner)
                await latency.add(ContinuousClock.now - start)
            }
            let start = ContinuousClock.now
            _ = await core.coolingStatus()
            await latency.add(ContinuousClock.now - start)
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    let start = ContinuousClock.now
    while !journal.outcomes.contains(.set), journal.failures.isEmpty, ContinuousClock.now - start < takeOverLimit {
        try await Task.sleep(for: .milliseconds(250))
    }
    let tookAfter = ContinuousClock.now - start
    let outcomes = journal.outcomes
    let modesAfterTake = hardware.controlModes()
    // Let the fans spin up to their targets: the core's lag watch faults a fan that does not follow.
    if outcomes.contains(.set) { try await Task.sleep(for: .seconds(15)) }
    let held = try hardware.read()

    app.cancel()
    _ = await app.result
    try await core.setFanPolicy(FanPolicy(points: []), owner: owner)
    // The SMC may apply the hand-back later than the write returns: watch how long it takes.
    let released = ContinuousClock.now
    var modesAfterRelease = hardware.controlModes()
    note("right after the hand-back: \(describe(modesAfterRelease)), fans \(fanSummary(try hardware.read()))")
    while isManual(modesAfterRelease), ContinuousClock.now - released < handBackLimit {
        try await Task.sleep(for: .milliseconds(500))
        modesAfterRelease = hardware.controlModes()
    }
    let handedBackAfter = ContinuousClock.now - released
    let longest = await latency.longest
    let requests = await latency.count

    note("outcomes: \(outcomes.map(\.rawValue).joined(separator: ", "))")
    note("taken after \(seconds(tookAfter)); fans while held: \(fanSummary(held))")
    note("longest of \(requests) app requests: \(seconds(longest))")
    note("after the take-over: \(describe(modesAfterTake))")
    note("\(seconds(handedBackAfter)) after the hand-back: \(describe(modesAfterRelease)), fans \(fanSummary(try hardware.read()))")

    var problems: [String] = journal.failures.map { "the helper wrote a failure: \($0)" }
    if !outcomes.contains(.set) { problems.append("the fans were not taken within \(seconds(takeOverLimit))") }
    if let other = outcomes.prefix(while: { $0 != .set }).first(where: { $0 != .takingOver }) {
        problems.append("a tick before the take-over ended \(other.rawValue), not taking-over")
    }
    if outcomes.contains(.set), modesAfterTake.fanModes.contains(where: { $0 != 1 }) {
        problems.append("a fan was not in manual mode after the take-over")
    }
    if outcomes.contains(.set), held.fans.contains(where: { $0.rpm <= 0 }) {
        problems.append("a fan still stood at 0 rpm 15 s after the take-over")
    }
    if longest >= appAnswerLimit {
        problems.append("an app request waited \(seconds(longest)), over the app's \(seconds(appAnswerLimit)) limit")
    }
    if isManual(modesAfterRelease) {
        problems.append("the fans were still in manual mode \(seconds(handBackLimit)) after the hand-back")
    }
    if !problems.isEmpty { throw Verdict.fail(problems.joined(separator: "; ")) }
}

guard CommandLine.arguments.dropFirst() == ["takeStopped"] else {
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(64)
}
guard getuid() == 0 else {
    note("NOT RUN: needs root, to take the fans")
    exit(2)
}
guard let hardware = SMCFanHardware(), hardware.supportsControl, hardware.fanCount > 0 else {
    note("NOT RUN: this Mac has no fans ClamDown can control")
    exit(2)
}

/// Whichever way this ends, macOS gets the fans back.
private func finish(_ code: Int32) -> Never {
    do {
        try hardware.releaseFans()
    } catch {
        note("could not hand the fans back: \(error); run `sudo .build/debug/ClamDownFanProbe release`")
    }
    note("on exit, after one more hand-back: \(describe(hardware.controlModes()))")
    exit(code)
}

signal(SIGPIPE, SIG_IGN)
// Top-level, so they live as long as the process: a dispatch source is cancelled once released.
private let signalSources = [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler {
        note("signal \(number): handing the fans back to macOS")
        finish(128 + number)
    }
    source.resume()
    return source
}

Task {
    do {
        try await takeStopped(hardware)
        note("PASS")
        finish(0)
    } catch Verdict.fail(let reason) {
        note("FAIL: \(reason)")
        finish(1)
    } catch Verdict.notRun(let reason) {
        note("NOT RUN: \(reason)")
        finish(2)
    } catch {
        note("FAIL: \(error)")
        finish(1)
    }
}
dispatchMain()
