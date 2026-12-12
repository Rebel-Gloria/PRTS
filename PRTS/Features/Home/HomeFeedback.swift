/// The camera reports state changes even while it is starting or stopped.
/// Captions take the voice only. Both vibration channels stay available while walking.
struct HomeFeedback {
    let enabled: Bool
    let settingsVisible: Bool
    let lowVision: Bool
    let photoBusy: Bool
    let reading: Bool
    let holdingStop: Bool
    let captioning: Bool

    private var available: Bool {
        enabled && !settingsVisible && !lowVision && !photoBusy && !reading
    }

    var announcesCameraChanges: Bool { available && !captioning }

    var guidance: GuidanceOutput {
        if settingsVisible { return .settings }
        guard available, !holdingStop else { return .paused }
        return captioning ? .hapticsOnly : .full
    }
}
