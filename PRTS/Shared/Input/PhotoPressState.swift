import Foundation

nonisolated enum PhotoAction: Equatable {
    case shortCapture, startRecording, stopRecording
}

/// A press can become a question, a tap in a sequence, or an immediate stop for captions.
/// Taps are timed from consecutive downs. The third release confirms the sequence.
nonisolated struct PhotoPressState {
    enum Action: Equatable {
        case photo(PhotoAction)
        case startCaptions, stopCaptions
    }

    private enum Phase {
        case idle
        case pressed(since: TimeInterval)
        case waiting(until: TimeInterval)
        case recording
    }

    private var phase = Phase.idle
    private var taps = 0
    private static let hold: TimeInterval = 0.5
    private static let interval: TimeInterval = 0.35

    var deadline: TimeInterval? {
        switch phase {
        case .pressed(let start): start + Self.hold
        case .waiting(let end): end.nextUp
        case .idle, .recording: nil
        }
    }

    mutating func down(at time: TimeInterval, running: Bool) -> [Action] {
        if running {
            cancel()
            return [.stopCaptions]
        }
        let actions = advance(to: time)
        switch phase {
        case .idle, .waiting: phase = .pressed(since: time)
        case .pressed, .recording: break
        }
        return actions
    }

    mutating func advance(to time: TimeInterval) -> [Action] {
        switch phase {
        case .pressed(let start) where time - start >= Self.hold:
            phase = .recording
            return [.photo(.startRecording)]
        case .waiting(let end) where time > end:
            cancel()
            return [.photo(.shortCapture)]
        default: return []
        }
    }

    mutating func up(at time: TimeInterval) -> [Action] {
        switch phase {
        case .pressed(let start):
            if time - start >= Self.hold {
                // The finger can lift before a delayed timer delivers the start.
                cancel()
                return [.photo(.startRecording), .photo(.stopRecording)]
            }
            taps += 1
            if taps == 3 {
                cancel()
                return [.startCaptions]
            }
            phase = .waiting(until: start + Self.interval)
            return advance(to: time)
        case .recording:
            cancel()
            return [.photo(.stopRecording)]
        case .idle, .waiting:
            cancel()
            return []
        }
    }

    mutating func cancel() { self = Self() }
}
