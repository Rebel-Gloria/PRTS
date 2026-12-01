import CoreVideo
import Foundation
import SpatialCore
import Testing

@testable import PRTS

struct PRTSTests {
    @Test func turnSpeechAnnouncesOnceAndRearmsAfterAlignment() throws {
        func heading(_ angle: Float) throws -> PathHeading {
            let data = try JSONSerialization.data(withJSONObject: [
                "angleDegrees": angle,
                "crossTrack": 0, "startDistance": 0, "target": [0, 0, 1], "remainingLength": 1,
            ])
            return try JSONDecoder().decode(PathHeading.self, from: data)
        }
        var policy = TurnAnnouncementPolicy()
        let left = try heading(-20)
        let right = try heading(20)
        let center = try heading(0)
        #expect(policy.update(heading: left, now: 0, threshold: 12, alignment: 5) == -1)
        #expect(policy.update(heading: left, now: 0.1, threshold: 12, alignment: 5) == nil)
        #expect(policy.update(heading: nil, now: 0.2, threshold: 12, alignment: 5) == nil)
        #expect(policy.update(heading: left, now: 0.3, threshold: 12, alignment: 5) == nil)
        #expect(policy.update(heading: right, now: 0.4, threshold: 12, alignment: 5) == 1)
        for t in [0.5, 0.6, 0.7, 0.8] {
            #expect(policy.update(heading: center, now: t, threshold: 12, alignment: 5) == nil)
        }
        #expect(policy.update(heading: right, now: 0.9, threshold: 12, alignment: 5) == nil)
        #expect(policy.update(heading: right, now: 1.0, threshold: 12, alignment: 5) == nil)
        #expect(policy.update(heading: right, now: 1.1, threshold: 12, alignment: 5) == nil)
        #expect(policy.update(heading: right, now: 1.2, threshold: 12, alignment: 5) == 1)
        #expect(policy.update(heading: right, now: 1.3, threshold: 12, alignment: 5) == nil)
        policy.reset()
        #expect(policy.update(heading: left, now: 2, threshold: 12, alignment: 5) == -1)
    }

    @Test func routeSpeechStaysOncePerStageAndDoesNotSpeakWithoutPath() {
        var policy = RouteAnnouncementPolicy()
        var state = ForwardStrategyDiagnostics()
        state.mode = .detour
        state.maneuverID = 10
        state.side = -1
        #expect(policy.cue(strategy: state, side: -1, hasHeading: false) == nil)
        #expect(policy.cue(strategy: state, side: -1, hasHeading: true) == .detour(-1))
        // Re-arming the angular policy must not repeat a manoeuvre-stage instruction.
        #expect(policy.cue(strategy: state, side: -1, hasHeading: true) == nil)
        #expect(policy.cue(strategy: state, side: 1, hasHeading: true) == nil)
        state.mode = .returning
        #expect(policy.cue(strategy: state, side: nil, hasHeading: true) == nil)
        #expect(policy.cue(strategy: state, side: 1, hasHeading: true) == .rejoin(1))
        #expect(policy.cue(strategy: state, side: 1, hasHeading: true) == nil)
        state.mode = .straight
        state.maneuverID = nil
        #expect(policy.cue(strategy: state, side: nil, hasHeading: true) == .straight)
        #expect(policy.cue(strategy: state, side: nil, hasHeading: true) == nil)
        state.mode = .sideRoute
        state.maneuverID = 20
        #expect(policy.cue(strategy: state, side: 1, hasHeading: true) == .turn(1))
        #expect(policy.cue(strategy: state, side: 1, hasHeading: true) == nil)
        policy.reset()
        #expect(policy.cue(strategy: state, side: 1, hasHeading: true) == .turn(1))
    }

    @Test @MainActor func feedbackCoordinatorStartsWithoutOldResultIdentity() {
        let coordinator = FeedbackCoordinator()
        #expect(coordinator.lastConsumedResultID == nil)
        #expect(coordinator.lastSpokenResultID == nil)
    }
    @Test @MainActor func emptyStoppedSnapshotNeverPublishesMeasuredGuidance() {
        #expect(SceneSnapshotAdapter.measuredResult(SharedSnapshot(), now: 1) == nil)
    }

    @Test @MainActor func integratedCameraOwnsProbeEngineWithoutStartingCapture() {
        let camera = CameraManager()
        #expect(!camera.model.snapshot.running)
        #expect(camera.latestSceneResult == nil)
    }

    @Test func rendererAndMonocularModelAreBundled() {
        #expect(Bundle.main.url(forResource: "ProbeShaders.metal", withExtension: "txt") != nil)
        #expect(
            Bundle.main.url(forResource: "DepthAnythingV2SmallF16", withExtension: "mlmodelc")
                != nil
        )
    }
    @Test func depthImagesAreOnlyNeededForDepthPresentation() {
        var options = RenderOptions.product(scanMesh: true)
        #expect(!options.needsDepthImage)
        options.overlayDepth = true
        #expect(options.needsDepthImage)
        options.overlayDepth = false
        for layer in [SensorLayer.depth, .confidence] {
            options.layer = layer
            #expect(options.needsDepthImage)
        }
    }
    @Test func vertexLayoutMatchesTheMetalShader() {
        let vertex = WorldVertex(V3(2, 3, 4), SIMD4(1, 0, 0, 0.5))
        #expect(MemoryLayout<WorldVertex>.stride == 32)
        #expect(MemoryLayout<WorldVertex>.alignment == 16)
        #expect(MemoryLayout<WorldVertex>.offset(of: \.color) == 16)
        #expect(vertex.position == SIMD4(2, 3, 4, 1))
    }

    @Test func displayOptionsRemainBackwardCompatible() throws {
        let old = RenderOptions()
        var json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any]
        )
        json.removeValue(forKey: "cameraImageVisible")
        // Historical records may contain developer-only geometry switches.
        json["geometryOverlaysVisible"] = false
        json["pathVisible"] = true
        json["showSurfaceModel"] = true
        let decoded = try JSONDecoder().decode(
            RenderOptions.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(decoded.showCameraImage)
        var hidden = decoded
        hidden.showCameraImage = false
        #expect(
            try JSONDecoder().decode(RenderOptions.self, from: JSONEncoder().encode(hidden))
                == hidden
        )
        #expect(hidden.showMesh == old.showMesh)
    }
    @Test @MainActor func settingsSpeechBuildsLocalizedAnnouncement() {
        let speech = SpeechManager()
        speech.speakSettingsScreen()
        #expect(speech.lastSettingsAnnouncement?.isEmpty == false)
        #expect(speech.lastSettingsAnnouncement != "speech.settings.summary")
        speech.cancelPerceptionSpeech()
        #expect(speech.lastSettingsAnnouncement?.isEmpty == false)
        speech.stopCurrentSpeech()
    }
}
