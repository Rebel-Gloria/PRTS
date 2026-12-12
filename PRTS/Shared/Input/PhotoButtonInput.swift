import Foundation

/// Only the button owns the timer. Photo and caption sessions receive confirmed actions.
@MainActor
final class PhotoButtonInput {
    typealias Handler = (PhotoPressState.Action) -> Bool

    private var press = PhotoPressState()
    private var timer: Task<Void, Never>?
    private let now: () -> TimeInterval
    private let sleep: (TimeInterval) async throws -> Void

    init(
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0), clock: .suspending)
        }
    ) {
        self.now = now
        self.sleep = sleep
    }

    func down(captionsRunning: Bool, perform: @escaping Handler) {
        deliver(press.down(at: now(), running: captionsRunning), perform)
    }

    func up(perform: @escaping Handler) {
        deliver(press.up(at: now()), perform)
    }

    @discardableResult
    func cancel() -> Task<Void, Never>? {
        let pending = timer
        timer?.cancel()
        timer = nil
        press.cancel()
        return pending
    }

    private func deliver(_ actions: [PhotoPressState.Action], _ perform: @escaping Handler) {
        // A delayed release may contain both start and stop. A rejected start owns no recording.
        for action in actions {
            guard perform(action) else {
                cancel()
                return
            }
        }
        timer?.cancel()
        guard let deadline = press.deadline else {
            timer = nil
            return
        }
        timer = Task {
            do {
                let delay = deadline - now()
                if delay > 0 { try await sleep(delay) }
                try Task.checkCancellation()
            } catch { return }
            deliver(press.advance(to: now()), perform)
        }
    }
}
