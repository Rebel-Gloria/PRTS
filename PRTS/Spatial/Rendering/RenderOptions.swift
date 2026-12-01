enum SensorLayer: Int, Codable, Sendable {
    case rgb, depth, confidence
}
nonisolated struct RenderOptions: Codable, Sendable, Equatable {
    // Optional backing keys preserve decoding of older diagnostic records.
    var cameraImageVisible: Bool? = nil
    var showCameraImage: Bool {
        get { cameraImageVisible ?? true }
        set { cameraImageVisible = newValue }
    }
    var layer: SensorLayer = .rgb
    var needsDepthImage: Bool { layer != .rgb || overlayDepth }
    var overlayDepth = false
    var overlayAlpha: Float = 0.45
    var smoothedDisplay = false
    var showMesh = false
    var heatMax: Float = 5
    /// Both builds display the camera and optional scan mesh with the same product settings.
    static func product(scanMesh: Bool) -> RenderOptions {
        RenderOptions(showMesh: scanMesh)
    }
}
