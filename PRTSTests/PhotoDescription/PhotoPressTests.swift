import Foundation
import Testing

@testable import PRTS

struct PhotoPressStateTests {
    @Test func singleTapWaitsForConfirmation() {
        var state = PhotoPressState()
        #expect(state.down(at: 0, running: false).isEmpty)
        #expect(state.up(at: 0.1).isEmpty)
        #expect(state.advance(to: 0.349).isEmpty)
        #expect(state.advance(to: 0.35).isEmpty)
        #expect(state.advance(to: 0.35.nextUp) == [.photo(.shortCapture)])
        #expect(state.advance(to: 1).isEmpty)
        #expect(state.deadline == nil)
    }

    @Test(arguments: [0.349, 0.35])
    func adjacentPressBoundaryStartsAfterThirdRelease(interval: Double) {
        var state = PhotoPressState()
        #expect(state.down(at: 0, running: false).isEmpty)
        #expect(state.up(at: 0.01).isEmpty)
        #expect(state.down(at: interval, running: false).isEmpty)
        #expect(state.up(at: interval + 0.01).isEmpty)
        #expect(state.down(at: interval * 2, running: false).isEmpty)
        #expect(state.up(at: interval * 2 + 0.01) == [.startCaptions])
        #expect(state.advance(to: 2).isEmpty)
    }

    @Test func twoTapsDescribeOnceAfterSecondDeadline() {
        var state = PhotoPressState()
        _ = state.down(at: 10, running: false)
        _ = state.up(at: 10.1)
        #expect(state.down(at: 10.2, running: false).isEmpty)
        #expect(state.up(at: 10.3).isEmpty)
        #expect(state.advance(to: 10.54).isEmpty)
        #expect(state.advance(to: (10.2 + 0.35).nextUp) == [.photo(.shortCapture)])
        #expect(state.advance(to: 11).isEmpty)
    }

    @Test func lateSecondPressConfirmsFirstAndStartsNewSequence() {
        var state = PhotoPressState()
        _ = state.down(at: 0, running: false)
        _ = state.up(at: 0.1)
        #expect(state.down(at: 0.351, running: false) == [.photo(.shortCapture)])
        #expect(state.up(at: 0.4).isEmpty)
        #expect(state.advance(to: 0.702) == [.photo(.shortCapture)])
    }

    @Test func lateThirdPressConfirmsPairAndStartsNewSequence() {
        var state = PhotoPressState()
        _ = state.down(at: 0, running: false)
        _ = state.up(at: 0.1)
        _ = state.down(at: 0.2, running: false)
        _ = state.up(at: 0.3)
        #expect(state.down(at: 0.551, running: false) == [.photo(.shortCapture)])
        #expect(state.up(at: 0.6).isEmpty)
        #expect(state.advance(to: 0.902) == [.photo(.shortCapture)])
    }

    @Test func releaseAfterTapDeadlineStillDescribes() {
        var state = PhotoPressState()
        _ = state.down(at: 0, running: false)
        #expect(state.advance(to: 0.4).isEmpty)
        #expect(state.up(at: 0.499) == [.photo(.shortCapture)])
    }

    @Test func runningStopsOnDownAndSuppressesTheHold() {
        var state = PhotoPressState()
        #expect(state.down(at: 10, running: true) == [.stopCaptions])
        #expect(state.deadline == nil)
        #expect(state.advance(to: 10.5).isEmpty)
        #expect(state.up(at: 11).isEmpty)
        #expect(state.down(at: 12, running: false).isEmpty)
        _ = state.up(at: 12.1)
        #expect(state.advance(to: 12.4) == [.photo(.shortCapture)])
    }

    @Test(arguments: [0, 1, 2])
    func holdAtAnyPositionRecordsAndClearsTaps(taps: Int) {
        var state = PhotoPressState()
        for tap in 0..<taps {
            _ = state.down(at: Double(tap) * 0.25, running: false)
            _ = state.up(at: Double(tap) * 0.25 + 0.1)
        }
        let start = Double(taps) * 0.25
        #expect(state.down(at: start, running: false).isEmpty)
        #expect(state.deadline == start + 0.5)
        #expect(state.advance(to: start + 0.499).isEmpty)
        #expect(state.advance(to: start + 0.5) == [.photo(.startRecording)])
        #expect(state.deadline == nil)
        #expect(state.advance(to: start + 1).isEmpty)
        #expect(state.up(at: start + 1) == [.photo(.stopRecording)])
        #expect(state.down(at: start + 1.1, running: false).isEmpty)
        #expect(state.up(at: start + 1.2).isEmpty)
        #expect(state.advance(to: start + 1.5) == [.photo(.shortCapture)])
    }

    @Test(arguments: [0.5, 0.501])
    func lateLongPressTimerStartsAndStopsOnRelease(duration: Double) {
        var state = PhotoPressState()
        _ = state.down(at: 0, running: false)
        #expect(state.up(at: duration) == [.photo(.startRecording), .photo(.stopRecording)])
        #expect(state.advance(to: 1).isEmpty)
    }

    @Test func cancellationClearsPendingPhotoAndHold() {
        var state = PhotoPressState()
        _ = state.down(at: 0, running: false)
        _ = state.up(at: 0.1)
        state.cancel()
        #expect(state.advance(to: 1).isEmpty)
        _ = state.down(at: 2, running: false)
        state.cancel()
        #expect(state.advance(to: 2.5).isEmpty)
        #expect(state.up(at: 3).isEmpty)
    }

    @Test func overlappingDownCannotMoveTheHoldOrRestartItsTimer() {
        var press = PhotoPressState()
        _ = press.down(at: 0, running: false)
        #expect(press.down(at: 0.3, running: false).isEmpty)
        #expect(press.deadline == 0.5)
        #expect(press.advance(to: 0.5) == [.photo(.startRecording)])
        #expect(press.down(at: 0.6, running: false).isEmpty)
        #expect(press.deadline == nil)
        #expect(press.advance(to: 0.7).isEmpty)
        #expect(press.up(at: 1) == [.photo(.stopRecording)])
        _ = press.down(at: 2, running: false)
        press.cancel()
        #expect(press.up(at: 3).isEmpty)
        #expect(press.advance(to: 3).isEmpty)
    }

    @MainActor @Test func cancelledWakeCannotActOnTheNextPress() async throws {
        let (sleeps, waiting) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var wakes = sleeps.makeAsyncIterator()
        var time: TimeInterval = 0
        var actions: [PhotoPressState.Action] = []
        let input = PhotoButtonInput(
            now: { time },
            sleep: { _ in await withCheckedContinuation { waiting.yield($0) } }
        )

        func handle(_ action: PhotoPressState.Action) -> Bool {
            actions.append(action)
            return true
        }
        input.down(captionsRunning: false, perform: handle)
        let first = try #require(await wakes.next())
        let retired = input.cancel()
        time = 2
        input.down(captionsRunning: false, perform: handle)
        let second = try #require(await wakes.next())
        time = 2.5
        first.resume()
        await retired?.value
        #expect(actions.isEmpty)

        let pending = input.cancel()
        second.resume()
        await pending?.value
        #expect(actions.isEmpty)
        waiting.finish()
    }
}
