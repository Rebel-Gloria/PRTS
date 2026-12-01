/// Keep a deferred restart until the foreground camera runs again or the user stops it.
nonisolated struct RGBCameraRecovery {
    private enum Cause { case interruption, mediaReset }
    private(set) var requested = false
    private(set) var sceneActive = false
    private(set) var interrupted = false
    private var pending: Cause?

    mutating func requestStart() { requested = true }

    mutating func requestStop() {
        requested = false
        interrupted = false
        pending = nil
    }

    mutating func setSceneActive(_ active: Bool) { sceneActive = active }

    mutating func setInterrupted(_ value: Bool) {
        guard requested else { return }
        interrupted = value
        if pending == nil { pending = .interruption }
    }

    mutating func mediaServicesReset() {
        if requested { pending = .mediaReset }
    }

    mutating func didStart() { pending = nil }

    mutating func recover(start: () -> Bool, reconfigure: () -> Bool) -> Bool? {
        guard requested, sceneActive, !interrupted, let pending else { return nil }
        let running = start() || (pending == .mediaReset && reconfigure() && start())
        if running { didStart() }
        return running
    }
}
