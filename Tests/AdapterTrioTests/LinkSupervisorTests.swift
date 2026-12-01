import Foundation
@testable import AdapterTrio
import XCTest

/// The deciding half of link supervision, on virtual time.
///
/// This exists because the first version of it lived inside the transport,
/// where only a real pump could reach it — and on a real pump it dropped
/// links it should have left alone, which nobody could see until the
/// connection count went up twelvefold. Everything a supervisor decides is
/// here; the transport only carries it out.
final class LinkSupervisorTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func supervisor(
        probe: TimeInterval? = 30,
        age: TimeInterval? = nil
    ) -> LinkSupervisor {
        LinkSupervisor(settings: .init(probeInterval: probe, maximumAge: age))
    }

    // MARK: - Watching nothing

    func testTheDefaultWatchesNothingAndNeverDropsALink() {
        var supervisor = LinkSupervisor()
        XCTAssertFalse(supervisor.isWatching)
        supervisor.linkCameUp(at: start)
        for minute in 1 ... 600 {
            XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(TimeInterval(minute * 60))), .wait)
        }
    }

    // MARK: - Probing

    func testALinkIsProbedOncePerIntervalAndNotBefore() {
        var supervisor = supervisor(probe: 30)
        supervisor.linkCameUp(at: start)

        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(29)), .wait)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(30)), .probe)
        // Answered, so the next interval is a fresh question.
        XCTAssertEqual(supervisor.probeAnswered(failed: false), .wait)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(45)), .wait)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(60)), .probe)
    }

    func testAnAnsweredProbeKeepsTheLinkForeverIfTheAnswersKeepComing() {
        var supervisor = supervisor(probe: 30)
        supervisor.linkCameUp(at: start)
        for step in 1 ... 500 {
            let now = start.addingTimeInterval(TimeInterval(step * 30))
            XCTAssertEqual(supervisor.tick(at: now), .probe, "probe \(step)")
            XCTAssertEqual(supervisor.probeAnswered(failed: false), .wait)
        }
    }

    func testAProbeThatNeverComesBackGivesUpTheLink() {
        var supervisor = supervisor(probe: 30)
        supervisor.linkCameUp(at: start)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(30)), .probe)
        // Nothing answered, and a whole interval has gone by.
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(60)), .drop(.probeUnanswered))
    }

    func testAProbeThatFailsGivesUpTheLinkAtOnce() {
        var supervisor = supervisor(probe: 30)
        supervisor.linkCameUp(at: start)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(30)), .probe)
        XCTAssertEqual(supervisor.probeAnswered(failed: true), .drop(.probeFailed))
    }

    func testAProbeAnsweringAfterTheLinkIsGoneChangesNothing() {
        var supervisor = supervisor(probe: 30)
        supervisor.linkCameUp(at: start)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(30)), .probe)
        _ = supervisor.linkWentDown()
        XCTAssertEqual(supervisor.probeAnswered(failed: true), .wait, "a verdict on a link nobody holds")
    }

    // MARK: - Never under an operation

    func testNothingIsProbedWhileAnOperationIsRunning() {
        var supervisor = supervisor(probe: 30)
        supervisor.linkCameUp(at: start)
        supervisor.operationStarted()
        // The operation is a better liveness test than the probe, and it owns
        // the error, so minutes of it must not provoke anything.
        for step in 1 ... 20 {
            XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(TimeInterval(step * 30))), .wait)
        }
        supervisor.operationFinished()
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(630)), .probe)
    }

    func testALinkIsNotGivenUpForAgeWhileAnOperationIsRunning() {
        var supervisor = supervisor(probe: nil, age: 60)
        supervisor.linkCameUp(at: start)
        supervisor.operationStarted()
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(600)), .wait)
        supervisor.operationFinished()
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(601)), .drop(.tooOld))
    }

    // MARK: - Age

    func testALinkIsReplacedOnceItIsOldEnough() {
        var supervisor = supervisor(probe: nil, age: 3600)
        supervisor.linkCameUp(at: start)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(3599)), .wait)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(3600)), .drop(.tooOld))
    }

    func testAFreshLinkStartsItsAgeAgain() {
        var supervisor = supervisor(probe: nil, age: 3600)
        supervisor.linkCameUp(at: start)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(3600)), .drop(.tooOld))
        _ = supervisor.linkWentDown()
        let again = start.addingTimeInterval(3700)
        supervisor.linkCameUp(at: again)
        XCTAssertEqual(supervisor.tick(at: again.addingTimeInterval(3599)), .wait)
    }

    // MARK: - The bug this type was extracted to make visible

    func testOnlyTheDisconnectADropAskedForIsSwallowed() {
        var supervisor = supervisor(probe: 30)
        supervisor.linkCameUp(at: start)
        XCTAssertEqual(supervisor.tick(at: start.addingTimeInterval(30)), .probe)
        XCTAssertEqual(supervisor.probeAnswered(failed: true), .drop(.probeFailed))

        // The disconnect this drop provoked: swallowed, because the operation
        // that was in flight has already been answered by the drop.
        XCTAssertTrue(supervisor.linkWentDown())

        // The next one is the pump or the radio, and it belongs to whatever
        // is in flight. Swallowing it too would leave that command waiting
        // for a timeout it should never reach — which is exactly what the
        // first version of this did.
        supervisor.linkCameUp(at: start.addingTimeInterval(60))
        XCTAssertFalse(supervisor.linkWentDown())
    }

    func testADisconnectNobodyAskedForIsNeverSwallowed() {
        var supervisor = supervisor(probe: 30)
        supervisor.linkCameUp(at: start)
        XCTAssertFalse(supervisor.linkWentDown())
    }

    func testTwoDropsOweTwoSwallowsAndNoMore() {
        var supervisor = supervisor(probe: 30)
        for round in 0 ... 1 {
            let base = start.addingTimeInterval(TimeInterval(round * 1000))
            supervisor.linkCameUp(at: base)
            XCTAssertEqual(supervisor.tick(at: base.addingTimeInterval(30)), .probe)
            XCTAssertEqual(supervisor.probeAnswered(failed: true), .drop(.probeFailed))
        }
        XCTAssertTrue(supervisor.linkWentDown())
        XCTAssertTrue(supervisor.linkWentDown())
        XCTAssertFalse(supervisor.linkWentDown())
    }
}
