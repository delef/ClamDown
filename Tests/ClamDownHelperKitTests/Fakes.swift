import Foundation
@testable import ClamDownHelperKit
import ClamDownSensors
import ClamDownShared

struct FakeFailure: Error, Equatable {}

/// Records every command and answers reads from canned text. Thread-safe so it can be `Sendable`.
final class FakeRunner: PmsetRunning, @unchecked Sendable {
    private struct Failure { let command: PmsetCommand; var remaining: Int }

    private let lock = NSLock()
    private var recorded: [PmsetCommand] = []
    private var failures: [Failure] = []
    private let batteryLowPower: Bool?
    private let sleepDisabled: Bool?
    private let sleepLine: String?

    /// `batteryLowPower` nil means the `lowpowermode` key is missing from the Battery Power section.
    /// `sleepDisabled` nil means the `SleepDisabled` line is missing from `pmset -g`.
    /// `sleepLine` replaces the whole `SleepDisabled` line, for output the helper cannot read.
    init(batteryLowPower: Bool? = false, sleepDisabled: Bool? = false, sleepLine: String? = nil) {
        self.batteryLowPower = batteryLowPower
        self.sleepDisabled = sleepDisabled
        self.sleepLine = sleepLine
    }

    var commands: [PmsetCommand] { lock.withLock { recorded } }

    /// Makes the next `times` runs of `command` throw `FakeFailure`.
    func fail(_ command: PmsetCommand, times: Int = .max) {
        lock.withLock { failures.append(Failure(command: command, remaining: times)) }
    }

    func run(_ command: PmsetCommand) throws -> String {
        try lock.withLock {
            recorded.append(command)
            if let index = failures.firstIndex(where: { $0.command == command && $0.remaining > 0 }) {
                failures[index].remaining -= 1
                throw FakeFailure()
            }
            switch command {
            case .readCustom: return customOutput()
            case .readGlobal: return globalOutput()
            default: return ""
            }
        }
    }

    /// A real `pmset -g` listing; the `SleepDisabled` line is left out when `sleepDisabled` is nil.
    private func globalOutput() -> String {
        let line = sleepLine ?? sleepDisabled.map { " SleepDisabled\t\t\($0 ? 1 : 0)\n" } ?? ""
        return "System-wide power settings:\n\(line)Currently in use:\n standby              1\n"
    }

    private func customOutput() -> String {
        let batteryLine = batteryLowPower.map { " lowpowermode         \($0 ? 1 : 0)\n" } ?? ""
        return "Battery Power:\n Sleep On Power Button 1\n\(batteryLine) sleep                1\n"
            + "AC Power:\n Sleep On Power Button 1\n lowpowermode         0\n sleep                0\n"
    }
}

final class FakeLid: LidReading, @unchecked Sendable {
    private let lock = NSLock()
    private var current: LidState?

    init(state: LidState?) { current = state }

    var state: LidState? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func lid() -> LidState? { state }
}

final class FakeIdle: IdleReading, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Duration?

    /// Ten minutes by default: nobody has touched the Mac for a while.
    init(_ time: Duration? = .seconds(600)) { current = time }

    var time: Duration? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func idleTime() -> Duration? { time }
}

/// One ordered record of what fakes were asked to do, shared between them, so a test can check the order
/// of a save and a fan write.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var events: [String] { lock.withLock { recorded } }
    func append(_ event: String) { lock.withLock { recorded.append(event) } }
}

final class FakeStore: SavedStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: SavedState?
    private var loadFails = false
    private let log: EventLog?

    init(initial: SavedState? = nil, loadFails: Bool = false, log: EventLog? = nil) {
        self.state = initial
        self.loadFails = loadFails
        self.log = log
    }

    var saved: SavedState? { lock.withLock { state } }

    func load() throws -> SavedState? {
        try lock.withLock {
            if loadFails { throw FakeFailure() }
            return state
        }
    }

    func save(_ newState: SavedState) throws {
        log?.append(newState.fansManual == true ? "save fans held" : "save fans free")
        lock.withLock { state = newState }
    }

    func clear() throws {
        log?.append("clear")
        lock.withLock { state = nil }
    }
}

/// The thermal level the test sets by hand.
final class FakeThermal: ThermalStateReading, @unchecked Sendable {
    private let lock = NSLock()
    private var current: ThermalLevel

    init(_ level: ThermalLevel = .nominal) { current = level }

    var level: ThermalLevel {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func thermalLevel() -> ThermalLevel { level }
}

/// Holds the original-settings record in memory and counts writes. Each failure can be switched on by the test.
/// Given a runner, it notes the commands already run at every save, so a test can see what came before the write.
final class FakeOriginalStore: OriginalSettingsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let runner: FakeRunner?
    private var record: OriginalSettings?
    private var saves = 0
    private var noted: [[PmsetCommand]] = []
    private var saveFails = false
    private var loadFails = false
    private var deleteFails = false

    init(initial: OriginalSettings? = nil, runner: FakeRunner? = nil) {
        self.record = initial
        self.runner = runner
    }

    var saved: OriginalSettings? { lock.withLock { record } }
    var saveCount: Int { lock.withLock { saves } }
    /// One entry per save: the commands the runner had already run when the record was written.
    var commandsAtSave: [[PmsetCommand]] { lock.withLock { noted } }

    func failSave(_ fails: Bool = true) { lock.withLock { saveFails = fails } }
    func failLoad(_ fails: Bool = true) { lock.withLock { loadFails = fails } }
    func failDelete(_ fails: Bool = true) { lock.withLock { deleteFails = fails } }

    func load() throws -> OriginalSettings? {
        try lock.withLock {
            if loadFails { throw FakeFailure() }
            return record
        }
    }

    func save(_ settings: OriginalSettings) throws {
        try lock.withLock {
            if saveFails { throw FakeFailure() }
            record = settings
            saves += 1
            noted.append(runner?.commands ?? [])
        }
    }

    func delete() throws {
        try lock.withLock {
            if deleteFails { throw FakeFailure() }
            record = nil
        }
    }
}

/// Fans and sensors the test sets by hand. Records every target it was given.
final class FakeFans: FanHardware, @unchecked Sendable {
    private let lock = NSLock()
    private var reading: HardwareReading
    private var setCalls: [[Double]] = []
    private var releases = 0
    private var setFails = false
    private var releaseFails = false
    private var readFails = false
    private var refusesTakeOver = false
    private var refusedFan: Int?
    private var pendingCalls = 0
    private var heldSetFails = false
    private var held = false
    private var follows = false
    /// Each fan's manual mode, as `F<n>Md` would say.
    private var manual: [Bool]
    private var takeOvers = 0
    private var heldCalls: [[Double?]] = []
    private let log: EventLog?
    let supportsControl: Bool
    /// How many fans the hardware says it has. A reading can hold fewer, as when a fan's keys fail.
    let fanCount: Int

    /// `fanCount` defaults to the number of `fans`.
    init(temperature: Double? = 70, lidClosed: Bool? = true, supportsControl: Bool = true,
         fans: [FanReading] = [FanReading(rpm: 1300, minimum: 1000, maximum: 5000)], fanCount: Int? = nil,
         log: EventLog? = nil) {
        reading = HardwareReading(cpuTemperature: temperature, fans: fans, lidClosed: lidClosed)
        self.supportsControl = supportsControl
        self.fanCount = fanCount ?? fans.count
        manual = Array(repeating: false, count: fanCount ?? fans.count)
        self.log = log
    }

    /// When true, `read()` reports each fan's last target as its rpm, as fans that keep up would.
    var followsTargets: Bool {
        get { lock.withLock { follows } }
        set { lock.withLock { follows = newValue } }
    }

    var targets: [[Double]] { lock.withLock { setCalls } }
    /// What each `setTargetsIfHeld` call wrote, per fan; nil for a fan it left alone.
    var heldWrites: [[Double?]] { lock.withLock { heldCalls } }
    /// How many fans `setTargets` had to take from macOS.
    var takeOverCount: Int { lock.withLock { takeOvers } }
    /// Puts one fan in or out of manual mode, as macOS taking a fan back (or a partial release) would.
    func set(manual on: Bool, fan: Int) { lock.withLock { manual[fan] = on } }
    var releaseCount: Int { lock.withLock { releases } }
    /// True while the fake fans are under manual control.
    var isHeld: Bool { lock.withLock { held } }

    func set(temperature: Double?) { lock.withLock { reading.cpuTemperature = temperature } }
    func set(hottest: Double?) { lock.withLock { reading.hottestCPUTemperature = hottest } }
    /// Sets one sensor group's hottest value; nil removes the group, as a sensor that cannot be read.
    func set(group: SensorGroup, _ celsius: Double?) { lock.withLock { reading.groupTemperatures[group] = celsius } }
    /// Sets one chip's die zone, as the SMC's own fan controller reads it; nil removes it.
    func set(zone group: SensorGroup, _ celsius: Double?) { lock.withLock { reading.zoneTemperatures[group] = celsius } }
    func set(lidClosed: Bool?) { lock.withLock { reading.lidClosed = lidClosed } }
    func set(fans: [FanReading]) { lock.withLock { reading.fans = fans } }
    func failSet(_ fails: Bool = true) { lock.withLock { setFails = fails } }
    func failRelease(_ fails: Bool = true) { lock.withLock { releaseFails = fails } }
    func failRead(_ fails: Bool = true) { lock.withLock { readFails = fails } }
    /// macOS keeps every fan it has: `setTargets` takes none and throws as the SMC fan hardware does. `fan` names
    /// the fan the error blames; by default the first one macOS has.
    func refuseTakeOver(_ refuses: Bool = true, fan: Int? = nil) {
        lock.withLock {
            refusesTakeOver = refuses
            refusedFan = fan
        }
    }
    /// The next `calls` take-overs throw `handOverPending`, as the SMC does for fans at 0 rpm.
    func delayTakeOver(calls: Int) { lock.withLock { pendingCalls = calls } }
    func failHeldSet(_ fails: Bool = true) { lock.withLock { heldSetFails = fails } }

    func read() throws -> HardwareReading {
        try lock.withLock {
            if readFails { throw FakeFailure() }
            guard follows, let last = setCalls.last else { return reading }
            var followed = reading
            for (index, rpm) in last.prefix(followed.fans.count).enumerated() { followed.fans[index].rpm = rpm }
            return followed
        }
    }

    func setTargets(_ rpms: [Double]) throws {
        log?.append("set targets")
        try lock.withLock {
            if setFails { throw FakeFailure() }
            if refusesTakeOver, let fan = manual.firstIndex(of: false) {
                throw FanHardwareError.notReleasedBySystem(fan: refusedFan ?? fan)
            }
            if pendingCalls > 0, let fan = manual.firstIndex(of: false) {
                pendingCalls -= 1
                throw FanHardwareError.handOverPending(fan: fan)
            }
            takeOvers += manual.filter { !$0 }.count
            manual = Array(repeating: true, count: manual.count)
            held = true
            setCalls.append(rpms)
        }
    }

    func setTargetsIfHeld(_ rpms: [Double]) throws -> Int {
        log?.append("set targets if held")
        return try lock.withLock {
            if heldSetFails { throw FakeFailure() }
            let written = rpms.enumerated().map { index, rpm in index < manual.count && manual[index] ? rpm : nil }
            heldCalls.append(written)
            return written.compactMap { $0 }.count
        }
    }

    func releaseFans() throws {
        log?.append("release")
        try lock.withLock {
            releases += 1
            if releaseFails { throw FakeFailure() }
            manual = Array(repeating: false, count: manual.count)
            held = false
        }
    }
}

/// Keeps every journal entry, as "<topic> <change|failure>: <message>".
final class RecordingJournal: HelperJournal, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var recordedTicks: [FanTick] = []

    var entries: [String] { lock.withLock { recorded } }
    var ticks: [FanTick] { lock.withLock { recordedTicks } }

    func change(_ topic: JournalTopic, _ message: String) {
        lock.withLock { recorded.append("\(topic.rawValue) change: \(message)") }
    }

    func failure(_ topic: JournalTopic, _ message: String) {
        lock.withLock { recorded.append("\(topic.rawValue) failure: \(message)") }
    }

    func record(_ tick: FanTick) { lock.withLock { recordedTicks.append(tick) } }
}
