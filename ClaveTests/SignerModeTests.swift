import XCTest
@testable import Clave

@MainActor
final class SignerModeTests: XCTestCase {
    final class FakeDevice: SignerModeDevice {
        var brightness: CGFloat = 0.7
        var idleTimerDisabled = false
    }

    private func make(_ delay: Duration = .seconds(60)) -> (SignerMode, FakeDevice) {
        let d = FakeDevice()
        return (SignerMode(device: d, saverDelay: delay), d)
    }

    func testTurningOnKeepsTheScreenOnAndDimsItUnderTheSaver() {
        let (mode, d) = make()
        mode.turnOn()
        XCTAssertTrue(mode.isOn)
        XCTAssertTrue(mode.saverShown)
        XCTAssertTrue(d.idleTimerDisabled)
        XCTAssertEqual(d.brightness, SignerMode.minimumBrightness)
    }

    func testATapShowsTheAppAtItsBrightness() {
        let (mode, d) = make()
        mode.turnOn()
        mode.wake()
        XCTAssertFalse(mode.saverShown)
        XCTAssertTrue(mode.isOn)
        XCTAssertEqual(d.brightness, 0.7)
        XCTAssertTrue(d.idleTimerDisabled, "the screen stays on while the app shows")
    }

    func testTurningOffRestoresBrightnessAndIdleTimer() {
        let (mode, d) = make()
        mode.turnOn()
        mode.turnOff()
        XCTAssertFalse(mode.isOn)
        XCTAssertFalse(mode.saverShown)
        XCTAssertEqual(d.brightness, 0.7)
        XCTAssertFalse(d.idleTimerDisabled)
    }

    func testTurningOffKeepsAnIdleTimerSomethingElseTurnedOff() {
        let (mode, d) = make()
        d.idleTimerDisabled = true
        mode.turnOn()
        mode.turnOff()
        XCTAssertTrue(d.idleTimerDisabled)
    }

    func testTheSaverComesBackAfterTheDelay() async throws {
        let (mode, d) = make(.milliseconds(50))
        mode.turnOn()
        d.brightness = 0  // as the saver left it
        mode.wake()
        XCTAssertFalse(mode.saverShown)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(mode.saverShown)
        XCTAssertEqual(d.brightness, SignerMode.minimumBrightness)
        mode.wake()
        XCTAssertEqual(d.brightness, 0.7, "the first saved brightness comes back, not the minimum")
    }

    func testAWaitingRequestHoldsTheSaverOff() async throws {
        let (mode, _) = make(.milliseconds(50))
        var waiting = true
        mode.holdsSaver = { waiting }
        mode.turnOn()
        XCTAssertFalse(mode.saverShown, "a request waiting for a tap keeps the app on screen")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(mode.saverShown)
        waiting = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(mode.saverShown)
    }

    func testLeavingTheAppGivesTheBrightnessBack() {
        let (mode, d) = make()
        mode.turnOn()
        mode.sceneLeftForeground()
        XCTAssertFalse(mode.saverShown)
        XCTAssertEqual(d.brightness, 0.7)
        XCTAssertTrue(mode.isOn)
    }

    func testTurnOffCancelsAPendingSaver() async throws {
        let (mode, d) = make(.milliseconds(50))
        mode.turnOn()
        mode.wake()
        mode.turnOff()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(mode.saverShown)
        XCTAssertEqual(d.brightness, 0.7)
    }

    func testOffDoesNothing() {
        let (mode, d) = make()
        mode.wake(); mode.touched(); mode.showSaver(); mode.sceneBecameActive(); mode.turnOff()
        XCTAssertFalse(mode.saverShown)
        XCTAssertEqual(d.brightness, 0.7)
        XCTAssertFalse(d.idleTimerDisabled)
    }

    func testTheMarkStaysOnScreenAndMoves() {
        let size = CGSize(width: 390, height: 844)
        var seen = Set<String>()
        for t in stride(from: 0.0, to: 2000, by: 37) {
            let p = SignerSaverView.position(at: t, in: size)
            XCTAssert(p.x >= 60 && p.x <= 330 && p.y >= 60 && p.y <= 784)
            seen.insert("\(Int(p.x / 40)),\(Int(p.y / 40))")
        }
        XCTAssertGreaterThan(seen.count, 10, "the mark wanders, so no pixel stays lit")
    }
}
