import Foundation
import Testing
import ClamDownShared
@testable import ClamDownSensors

/// The order of SMC writes for each fan operation. A wrong order can leave a fan with no one driving it.
@Suite struct SMCFanHardwareTests {
    /// Two fans with macOS in control, two CPU cores, one GPU sensor, battery and airflow.
    private func smc(fanModes: [UInt8] = [0, 0]) -> FakeSMC {
        var values: [(String, SMCValue)] = [("FNum", .byte(UInt8(fanModes.count))), ("Ftst", .byte(0))]
        for (index, mode) in fanModes.enumerated() {
            values += [("F\(index)Ac", .float(1200)), ("F\(index)Mn", .float(1000)), ("F\(index)Mx", .float(5000)),
                       ("F\(index)Md", .byte(mode)), ("F\(index)Tg", .float(1000))]
        }
        values += [("Tp01", .float(50)), ("Te02", .float(60)), ("Tg05", .float(55)), ("TB0T", .float(37)),
                   ("TaLP", .float(40)), ("TaRF", .float(41.5)), ("TZ99", .float(200))]
        return FakeSMC(values)
    }

    private func hardware(_ smc: FakeSMC, lid: Bool? = true) -> SMCFanHardware {
        SMCFanHardware(smc: smc, takeoverTimeout: .zero, pause: { _ in }, lidClosed: { lid })
    }

    private func target(_ rpm: Float) -> [UInt8] { SMCValue.float(rpm).bytes }

    @Test func findsFansAndControl() {
        let fans = hardware(smc())
        #expect(fans.fanCount == 2)
        #expect(fans.supportsControl)
    }

    @Test func noFtstMeansNoControl() {
        let plain = smc()
        plain.values["Ftst"] = nil
        #expect(!hardware(plain).supportsControl)
    }

    @Test func readGivesGroupsAndIgnoresUnknownKeys() throws {
        let reading = try hardware(smc()).read()
        #expect(reading.cpuTemperature == 55)
        #expect(reading.hottestCPUTemperature == 60)
        #expect(reading.groupTemperatures == [.cpu: 60, .gpu: 55, .battery: 37, .airflow: 41.5])
        #expect(reading.fans.map(\.index) == [0, 1])
        #expect(reading.lidClosed == true)
    }

    /// The zones steer the fans only when `TCDX`, the hotter zone, confirms what the keys mean on this Mac.
    @Test func zonesCountOnlyWhenTheCheckConfirmsThem() throws {
        let confirmed = smc()
        confirmed.values["Tf14"] = .float(45)
        confirmed.values["Tf24"] = .float(41)
        confirmed.values["TCDX"] = .float(45.5)
        #expect(try hardware(confirmed).read().zoneTemperatures == [.cpu: 45, .gpu: 41])

        let otherMeaning = smc()
        otherMeaning.values["Tf14"] = .float(36)
        otherMeaning.values["Tf24"] = .float(30)
        otherMeaning.values["TCDX"] = .float(52)
        #expect(try hardware(otherMeaning).read().zoneTemperatures.isEmpty)

        let unchecked = smc()
        unchecked.values["Tf14"] = .float(45)
        unchecked.values["Tf24"] = .float(41)
        #expect(try hardware(unchecked).read().zoneTemperatures.isEmpty)

        let gain = smc()
        gain.values["Tf14"] = .float(1)
        gain.values["Tf24"] = .float(41)
        gain.values["TCDX"] = .float(41)
        #expect(try hardware(gain).read().zoneTemperatures.isEmpty)
    }

    @Test func aFanWithAMissingKeyIsLeftOutButKeepsItsIndex() throws {
        let partial = smc()
        partial.values["F0Ac"] = nil
        #expect(try hardware(partial).read().fans.map(\.index) == [1])
    }

    /// Each fan gets its minimum before its mode, as measured on a MacBook Pro, then the target asked for.
    @Test func takingOverSetsTestFlagThenMinimumThenModeThenTarget() throws {
        let fake = smc()
        try hardware(fake).setTargets([2500, 3000])
        #expect(fake.writtenKeys == ["Ftst", "F0Tg", "F0Md", "F1Tg", "F1Md", "F0Tg", "F1Tg"])
        #expect(fake.writes[0].bytes == [1] && fake.writes[2].bytes == [1] && fake.writes[4].bytes == [1])
        #expect(fake.writes[1].bytes == target(1000) && fake.writes[3].bytes == target(1000))
        #expect(fake.writes[5].bytes == target(2500) && fake.writes[6].bytes == target(3000))
    }

    /// On a MacBook Pro with its fans at 0 rpm the SMC refused the mode for 3.9 s and 14.6 s after `Ftst` = 1
    /// (2026-11-29). The helper's actor, which the app waits on for up to 5 s, must not sleep through that: each call
    /// asks for at most a second, and a later tick's call takes the fans.
    @Test func stoppedFansAreTakenOverSeveralCalls() throws {
        let fake = smc()
        fake.refusedModeWrites = ["F0Md": 15]
        let clock = TestClock()
        let waited = Waited()
        let fans = SMCFanHardware(smc: fake, pause: { waited.add($0) }, clock: { clock.now }, lidClosed: { true })
        for _ in 0..<2 {
            #expect(throws: FanHardwareError.handOverPending(fan: 0)) { try fans.setTargets([2500, 3000]) }
            #expect(waited.take() <= .seconds(1))
            clock.advance(by: .seconds(3))
        }
        try fans.setTargets([2500, 3000])
        #expect(waited.take() <= .seconds(1))
        #expect(fans.controlModes().fanModes == [1, 1])
        // Whether writing `Ftst` again starts the SMC's refusal over is not measured, so it is written once.
        #expect(fake.writtenKeys.filter { $0 == "Ftst" }.count == 1)
        #expect(fake.writes.suffix(2) == [.init(key: "F0Tg", bytes: target(2500)), .init(key: "F1Tg", bytes: target(3000))])
    }

    /// Once the SMC takes the first fan it takes the second at once, so the 20-second wait is one for every fan:
    /// it runs from the first refusal and does not start again when the first fan comes over.
    @Test func theWaitIsSharedByEveryFan() throws {
        let fake = smc()
        fake.refusedModeWrites = ["F0Md": 30]
        fake.ignoredWrites = ["F1Md"]
        let clock = TestClock()
        let fans = SMCFanHardware(smc: fake, pause: { _ in }, clock: { clock.now }, lidClosed: { true })
        var errors: [FanHardwareError] = []
        for _ in 0...7 {
            do { try fans.setTargets([2500, 3000]) } catch let error as FanHardwareError { errors.append(error) }
            clock.advance(by: .seconds(3))
        }
        let pending0 = FanHardwareError.handOverPending(fan: 0)
        let pending1 = FanHardwareError.handOverPending(fan: 1)
        #expect(errors == [pending0, pending0, pending0, pending0, pending0, pending1, pending1,
                           .notReleasedBySystem(fan: 1)])
    }

    @Test func heldFansOnlyGetTargets() throws {
        let fake = smc(fanModes: [1, 1])
        try hardware(fake).setTargets([2500, 3000])
        #expect(fake.writtenKeys == ["F0Tg", "F1Tg"])
    }

    @Test func wrongTargetCountTouchesNothing() {
        let fake = smc()
        #expect(throws: FanHardwareError.wrongFanCount(expected: 2, got: 1)) { try hardware(fake).setTargets([2500]) }
        #expect(fake.writes.isEmpty)
    }

    @Test func unsupportedMacTouchesNothing() {
        let fake = smc()
        fake.values["Ftst"] = nil
        #expect(throws: FanHardwareError.unsupported) { try hardware(fake).setTargets([2500, 3000]) }
        #expect(throws: FanHardwareError.unsupported) { try hardware(fake).setTargetsIfHeld([2500, 3000]) }
        #expect(fake.writes.isEmpty)
    }

    @Test func fanThatMacOSKeepsStopsTheTakeOver() {
        let fake = smc()
        fake.ignoredWrites = ["F0Md"]
        #expect(throws: FanHardwareError.notReleasedBySystem(fan: 0)) { try hardware(fake).setTargets([2500, 3000]) }
        #expect(!fake.writtenKeys.contains { $0.hasPrefix("F1") })
    }

    /// The helper holds the fans at full speed only when this count covers every fan.
    @Test func ifHeldSkipsFansMacOSHasAndCountsTheRest() throws {
        let fake = smc(fanModes: [0, 1])
        #expect(try hardware(fake).setTargetsIfHeld([2500, 3000]) == 1)
        #expect(fake.writtenKeys == ["F1Tg"])
        #expect(try hardware(smc(fanModes: [1, 1])).setTargetsIfHeld([2500, 3000]) == 2)
    }

    @Test func releaseHandsEveryFanBackThenClearsTheTestFlag() throws {
        let fake = smc(fanModes: [1, 1])
        try hardware(fake).releaseFans()
        #expect(fake.writtenKeys == ["F0Md", "F1Md", "Ftst"])
        #expect(fake.writes.allSatisfy { $0.bytes == [0] })
    }

    @Test func releaseGoesOnAfterAFailureAndReportsIt() {
        let fake = smc(fanModes: [1, 1])
        fake.failingWrites = ["F0Md"]
        #expect(throws: SMCError.self) { try hardware(fake).releaseFans() }
        #expect(fake.writtenKeys == ["F1Md", "Ftst"])
    }

    /// A fan macOS already has needs no hand-back. On a MacBook Pro whose fans stood at 0 rpm, the SMC refused
    /// `F0Md` = 0 (result 0x82) for a fan it never let go of, and the failed hand-back left the helper holding
    /// nothing for 24 minutes (agent, 2026-11-29).
    @Test func releaseLeavesAFanMacOSAlreadyHasAlone() throws {
        let fake = smc(fanModes: [0, 1])
        fake.failingWrites = ["F0Md"]
        try hardware(fake).releaseFans()
        #expect(fake.writtenKeys == ["F1Md", "Ftst"])
    }

    /// Control can read as unsupported at one helper start (a target key that does not read as a float) after an
    /// earlier start took the fans; the release must still reach them.
    @Test func releaseReachesTheFansWhenControlReadsAsUnsupported() throws {
        let fake = smc(fanModes: [1, 1])
        fake.values["F0Tg"] = nil
        let fans = hardware(fake)
        #expect(!fans.supportsControl)
        try fans.releaseFans()
        #expect(fake.writtenKeys == ["F0Md", "F1Md", "Ftst"])
    }

    /// The device-check write reaches only the fan-control keys, so a typo in a probe cannot write any other SMC key.
    @Test func deviceCheckWritesOnlyFanControlKeys() throws {
        let fake = smc()
        let fans = hardware(fake)
        #expect(throws: FanHardwareError.notAFanControlKey("TB0T")) { try fans.writeFanKey("TB0T", value: 1) }
        #expect(throws: FanHardwareError.notAFanControlKey("F0Mx")) { try fans.writeFanKey("F0Mx", value: 1) }
        #expect(throws: FanHardwareError.notAFanControlKey("FxMd")) { try fans.writeFanKey("FxMd", value: 1) }
        #expect(throws: FanHardwareError.notAByte(key: "F0Md", value: -1)) { try fans.writeFanKey("F0Md", value: -1) }
        #expect(fake.writes.isEmpty)
        try fans.writeFanKey("F0Tg", value: 1500)
        try fans.writeFanKey("F1Md", value: 1)
        #expect(fake.writes == [FakeSMC.Write(key: "F0Tg", bytes: target(1500)), FakeSMC.Write(key: "F1Md", bytes: [1])])
    }

    @Test func releaseOnAMacWithoutTheKeysWritesNothing() throws {
        let intel = FakeSMC([("FNum", .byte(1)), ("F0Ac", .float(1800)), ("F0Mn", .float(1200)), ("F0Mx", .float(6000))])
        try hardware(intel).releaseFans()
        #expect(intel.writes.isEmpty)
    }

    @Test func intelKeysAreTheFallback() throws {
        let intel = FakeSMC([("FNum", .byte(1)), ("F0Ac", .float(1800)), ("F0Mn", .float(1200)), ("F0Mx", .float(6000)),
                             ("TC0P", SMCValue(type: "sp78", bytes: [0x30, 0x00]))])
        let fans = hardware(intel)
        #expect(!fans.supportsControl)
        #expect(try fans.read().cpuTemperature == 48)
    }
}

extension SMCFanHardwareTests {
    /// A take-over that waited and then ended without one, by a hand-back or by finding every fan manual, leaves the
    /// next take-over its whole 20 seconds.
    @Test func aNewTakeOverGetsTheWholeWait() throws {
        for endsBy in ["release", "fans found manual"] {
            let fake = smc()
            fake.refusedModeWrites = ["F0Md": 1000]
            let clock = TestClock()
            let fans = SMCFanHardware(smc: fake, pause: { _ in }, clock: { clock.now }, lidClosed: { true })
            #expect(throws: FanHardwareError.handOverPending(fan: 0)) { try fans.setTargets([2500, 3000]) }
            if endsBy == "release" {
                try fans.releaseFans()
            } else {
                fake.values["F0Md"] = .byte(1)
                fake.values["F1Md"] = .byte(1)
                try fans.setTargets([2500, 3000])
                fake.values["F0Md"] = .byte(0)
            }
            clock.advance(by: .seconds(60))
            #expect(throws: FanHardwareError.handOverPending(fan: 0), "\(endsBy)") { try fans.setTargets([2500, 3000]) }
        }
    }
}

/// The pauses a take-over asked for, added up.
private final class Waited: @unchecked Sendable {
    private let lock = NSLock()
    private var sum: Duration = .zero
    func add(_ duration: Duration) { lock.withLock { sum += duration } }
    /// The sum since the last call, which starts it again.
    func take() -> Duration { lock.withLock { defer { sum = .zero }; return sum } }
}

/// A clock the test moves by hand.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = SuspendingClock.now
    var now: SuspendingClock.Instant { lock.withLock { instant } }
    func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}
