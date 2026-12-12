import ARKit
import Foundation
import SpatialCore
import simd

/// Cross-queue state snapshot whose fields may come from different processing stages.
/// Use the presentation gates to check result freshness before rendering or issuing feedback.
struct SharedSnapshot: Sendable {
    var usesMonocular = false
    var orientation: ImageOrientation = .portrait
    var monocular: MonocularFrame?
    var monocularStatus = "等待模型推理"
    var nativePlanes: [NativePlaneObservation] = []
    var frame: FrameSnapshot?
    var result: AnalysisResult?
    var pathOptions = PathOptions()
    var pathUpdate = PathUpdate()
    var waypointSurvey = WaypointSurvey()
    var routeHazardWatermark: UInt64 = 0
    var routePublicationReason = "not_running"
    var routePublishTime: Double?
    var diagnosticResult: AnalysisResult?
    var analyzedFrame: FrameSnapshot?
    var meshes: [String: MeshSnapshot] = [:]
    var options = RenderOptions()
    var renderMetrics = RenderMetrics()
    var captureFPS: Double = 0
    var analysisFPS: Double = 0
    var meshMS: Double = 0
    var running = false
    /// The home screen may refresh the camera between speech ticks. This boundary belongs
    /// to the polled copy only, so pausing feedback leaves the underlying survey intact.
    var feedbackPausedThrough: UInt64 = 0
    var interrupted = false
    var geometryEnabled = false
    var minimumGeometryFrameID: UInt64 = 0
    var minimumGuidanceFrameID: UInt64 = 0
    var epoch: UInt64 = 0
    var parameterVersion: UInt64 = 0
    var parameters = ProbeParameters()
    var status = "未开始"
    var renderStatus = "正在后台编译 Metal shader"
    var droppedFrames = 0
    var thermal = "nominal"
    var thermalRaw = 0
    var meshDrops = 0
    var activeMonocular: MonocularFrame? {
        guard usesMonocular, running, !interrupted, let prediction = monocular,
            prediction.frame.epoch == epoch, prediction.frame.parameterVersion == parameterVersion
        else { return nil }
        if ProcessInfo.processInfo.systemUptime - prediction.frame.frame.timestamp
            > parameters.maxResultAge
        {
            return nil
        }
        return prediction
    }
    var displayedFrame: FrameSnapshot? {
        if usesMonocular && options.needsDepthImage {
            return activeMonocular?.frame ?? frame
        }
        return frame
    }
    var presentationGate: ResultPresentationGate {
        var gate = ResultPresentationGate()
        guard let frame else { return gate }
        gate.enabled =
            running && !interrupted && geometryEnabled && thermalRaw < 3
            && frame.epoch == epoch
            && frame.parameterVersion == parameterVersion
        gate.trackingNormal = frame.trackingNormal
        gate.directionStable = frame.directionStable
        gate.epoch = epoch
        gate.parameterVersion = parameterVersion
        gate.frameID = frame.id
        gate.frameTimestamp = frame.frame.timestamp
        gate.maxAge = parameters.maxResultAge
        gate.minimumGeometryFrameID = minimumGeometryFrameID
        gate.minimumGuidanceFrameID = minimumGuidanceFrameID
        return gate
    }
    func activeGeometryResult(now: Double) -> AnalysisResult? {
        guard let result, presentationGate.allowsGeometry(result, now: now) else { return nil }
        return result
    }
    func feedbackEvidence(now: Double) -> GroundFeedbackEvidence? {
        if usesMonocular { return .unmapped }
        guard let result, presentationGate.allowsMeasurement(result, now: now) else { return nil }
        return result.groundFeedbackEvidence
    }
    var latestFeedbackFrameID: UInt64 {
        max(result?.frameID ?? 0, pathUpdate.continuity?.frameID ?? 0)
    }
    func activePath(now: Double) -> PathPresentation? {
        guard pathOptions.enabled, feedbackEvidence(now: now) != .fullFieldObstacle,
            let path = pathUpdate.path, let frame
        else { return nil }
        if path.planningPolicy == .obstacleVeto && activeWaypointUpdate(now: now) == nil {
            return nil
        }
        return PathPresentation.make(
            path: path,
            gate: presentationGate,
            pose: frame.pose,
            options: pathOptions,
            now: now
        )
    }
    /// Open-space guidance has no path by design; it must not depend on the ground-render result.
    func activeWaypointUpdate(now: Double) -> PathUpdate? {
        guard let pose = surveyPose(now: now), let cue = pathUpdate.waypointGuidance,
            let context = pathUpdate.continuity, context.epoch == epoch,
            context.parameterVersion == parameterVersion, context.frameID >= minimumGeometryFrameID,
            context.frameID <= presentationGate.frameID,
            context.hazardWatermark >= routeHazardWatermark,
            now >= context.timestamp, now - context.timestamp <= pathOptions.retentionSeconds
        else { return nil }
        if cue.scenario != .clear && now - context.timestamp <= parameters.maxResultAge {
            return pathUpdate  // Presentation lifetime is separate from permission to issue a cue.
        }
        let target = surveyTarget(pose)
        guard pathUpdate.path == nil || target != nil,
            let observedAt = waypointSurvey.measuredAt(
                from: pose,
                target: target,
                options: pathOptions,
                now: now,
                noLaterThan: context.timestamp
            )
        else { return nil }
        var eligible = pathUpdate
        // A new observation elsewhere must not make this historical clear speak as new.
        eligible.continuity?.timestamp = min(observedAt, context.timestamp)
        return eligible
    }
    private func surveyPose(now: Double) -> RigidPose? {
        let gate = presentationGate
        guard pathOptions.enabled, gate.enabled, gate.trackingNormal,
            now >= gate.frameTimestamp, now - gate.frameTimestamp <= gate.maxAge
        else { return nil }
        return frame?.pose
    }
    private func surveyTarget(_ pose: RigidPose) -> V3? {
        pathUpdate.path.flatMap {
            PathTracking.heading(path: $0, pose: pose, lookAhead: pathOptions.lookAhead)?.target
        }
    }
    func hasLeftMappedArea(now: Double) -> Bool {
        guard let pose = surveyPose(now: now) else { return false }
        return waypointSurvey.leftMappedArea(pose: pose, options: pathOptions)
    }
    func pathHeading(now: Double) -> PathHeading? {
        // Angle feedback follows the LIVE tracked pose during a normal turn. The fixed goal
        // is not reselected here; fresh tracking/epoch/TTL and near-vertical checks still apply.
        if let evidence = feedbackEvidence(now: now), evidence != .mapped { return nil }
        guard let path = activePath(now: now), let pose = frame?.pose else { return nil }
        guard presentationGate.directionStable else { return nil }
        let heading = PathTracking.heading(
            path: path.path,
            pose: pose,
            lookAhead: pathOptions.lookAhead
        )
        if path.path.verifiedEvidence == true,
            (heading?.startDistance ?? .infinity) > 0.25 || (heading?.remainingLength ?? 0) < 0.25
        {
            return nil
        }
        return heading
    }
    func activeGuidanceResult(now: Double) -> AnalysisResult? {
        guard let result, presentationGate.allowsGuidance(result, now: now) else { return nil }
        return result
    }
}

extension PathUpdate {
    func canStartWaypointFeedback(now: Double, maxAge: Double) -> Bool {
        guard let waypointGuidance, waypointGuidance.retainedObstacleAt == nil,
            let measuredAt = continuity?.timestamp
        else { return false }
        return now >= measuredAt && now - measuredAt <= maxAge
    }
}
