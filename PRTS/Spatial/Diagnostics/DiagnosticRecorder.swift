/// Adapts spatial inputs and outputs to the application recording store.

import ARKit
import Foundation
import SpatialCore

#if PRTS_DEV
import Darwin
#endif

nonisolated struct CaptureDiagnostic: Codable, Sendable {
    let epoch: UInt64, frameID: UInt64, parameterVersion: UInt64
    let timestamp: Double, receivedAt: Double, captureMS: Double
    let pose: RigidPose, intrinsics: CameraIntrinsics
    let tracking: String, trackingNormal: Bool, directionStable: Bool
    let direction: DirectionDiagnostics?
    let worldMappingStatus: Int, featurePointCount: Int?
    let exposureSeconds: Double, exposureOffsetEV: Float
    let ambientIntensity: CGFloat?, ambientColorTemperature: CGFloat?
    let sceneDepthAvailable: Bool, confidenceAvailable: Bool, smoothedDepthAvailable: Bool
    let depthBackend: String, modelImageOrientation: Int
    let depthWidth: Int?, depthHeight: Int?, depthPixelFormat: UInt32?,
        confidencePixelFormat: UInt32?
    init(_ s: FrameSnapshot) {
        depthBackend = s.usesMonocular ? "apple_coreml_no_lidar" : "arkit_scene_depth"
        modelImageOrientation = s.orientation.rawValue
        epoch = s.epoch
        frameID = s.id
        parameterVersion = s.parameterVersion
        timestamp = s.frame.timestamp
        receivedAt = s.receivedAt
        captureMS = s.captureMilliseconds
        pose = s.pose
        intrinsics = s.intrinsics
        tracking = s.tracking
        trackingNormal = s.trackingNormal
        directionStable = s.directionStable
        direction = s.directionDiagnostics
        worldMappingStatus = s.frame.worldMappingStatus.rawValue
        featurePointCount = s.frame.rawFeaturePoints?.points.count
        exposureSeconds = s.frame.camera.exposureDuration
        exposureOffsetEV = s.frame.camera.exposureOffset
        ambientIntensity = s.frame.lightEstimate?.ambientIntensity
        ambientColorTemperature = s.frame.lightEstimate?.ambientColorTemperature
        sceneDepthAvailable = s.frame.sceneDepth != nil
        confidenceAvailable = s.frame.sceneDepth?.confidenceMap != nil
        smoothedDepthAvailable = s.frame.smoothedSceneDepth != nil
        depthWidth = s.frame.sceneDepth.map { CVPixelBufferGetWidth($0.depthMap) }
        depthHeight = s.frame.sceneDepth.map { CVPixelBufferGetHeight($0.depthMap) }
        depthPixelFormat = s.frame.sceneDepth.map { CVPixelBufferGetPixelFormatType($0.depthMap) }
        confidencePixelFormat = s.frame.sceneDepth?.confidenceMap.map {
            CVPixelBufferGetPixelFormatType($0)
        }
    }
}

// Transport values are encoded on the journal queue, not on the UI actor.
nonisolated struct RenderDiagnostic: Codable, Sendable {
    let phase: String
    var routeContext: RouteContext? = nil
    var routePublicationReason: String? = nil
    var routePublishTime: Double? = nil
    var routePresentationReason: String? = nil
    var routeDisplayedVerifiedLength: Float? = nil
    var routeDisplayedPlannedLength: Float? = nil
    let renderID: UInt64, epoch: UInt64, frameID: UInt64?
    let uptime: Double, sourceTimestamp: Double?, analysisFrameID: UInt64?,
        analysisTimestamp: Double?
    let geometryBlockReason: String?, guidanceBlockReason: String?, modelBlockReasons: [String]
    let running: Bool, frozen: Bool
    let options: RenderOptions
    let surfaceVertices: Int, blockingVertices: Int, channelVertices: Int
    let cpuMS: Double, drawableWidth: Double, drawableHeight: Double
    let orientation: Int?
    let rgbSubmitted: Bool, imageDisplayTransform: [Double]?, contentRect: [Double]?
    var surfaceSourceFrameID: UInt64? = nil
    var surfacePresentationMode: String? = nil
    var surfaceAgeMS: Double? = nil
    var depthBackend: String? = nil
    var nativePlaneVertices: Int? = nil
    var predictionSourceFrameID: UInt64? = nil
    var predictionScaleConfirmed: Bool? = nil
    var pathID: UInt64? = nil
    var pathHistorical: Bool? = nil
    var pathAge: Double? = nil
    var pathVertices: Int? = nil
    var pathApproachVertices: Int? = nil
    var pathTargetVertices: Int? = nil
}

final class DiagnosticRecorder: @unchecked Sendable {
    let journal: RecordingStore
    private let lock = NSLock()
    private var retired = false
    var isEnabled: Bool { journal.isEnabled && lock.withLock { !retired } }

    func retire() { lock.withLock { retired = true } }

    init(journal: RecordingStore = .shared) {
        self.journal = journal
        event(
            "spatial_configuration",
            details: PRTSRuntimeProfile.routePlanningPolicy.rawValue,
            epoch: 0
        )
    }

    func event(_ name: String, details: String, epoch: UInt64) {
        #if PRTS_DEV
        guard isEnabled else { return }
        if name == "scene_phase" { journal.noteLifecycle(details) }
        if name == "will_terminate" { journal.noteLifecycle("will_terminate") }
        nonisolated struct Event: Encodable, Sendable {
            let name: String, details: String, epoch: UInt64, uptime: Double, wallTime: String
        }
        let event = Event(
            name: name,
            details: details,
            epoch: epoch,
            uptime: ProcessInfo.processInfo.systemUptime,
            wallTime: RecordingTimestamp.shared.string(from: Date())
        )
        journal.submit(.events) { .init(json: try DiagnosticJSON.encode(event)) }
        #endif
    }

    func capture(_ frame: FrameSnapshot) {
        #if PRTS_DEV
        guard isEnabled else { return }
        let record = CaptureDiagnostic(frame)
        journal.submit(.capture, estimatedBytes: 12 * 1024 * 1024) {
            .init(
                json: try DiagnosticJSON.encode(record),
                binary: try RecordingFrameCodec.encode(frame)
            )
        }
        journal.videoFrame(
            pixelBuffer: frame.frame.capturedImage,
            timestamp: frame.frame.timestamp,
            metadata: [
                "source": "arkit", "epoch": String(frame.epoch),
                "frameID": String(frame.id), "orientation": String(frame.orientation.rawValue),
            ]
        )
        #endif
    }

    func routePublication(
        candidate: PathUpdate,
        state: SharedSnapshot,
        now: Double,
        captureEnabled: Bool,
        analysisStart: Double,
        analysisEnd: Double,
        previousCaptureTimestamp: Double?
    ) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct Record: Encodable, Sendable {
            let schemaVersion = 4
            let phase = "publication"
            let captureEnabled: Bool
            let context: RouteContext?
            let publishedContext: RouteContext?
            let candidateGuidance: ObstacleWaypointGuidance?
            let publishedGuidance: ObstacleWaypointGuidance?
            let publicationReason: String
            let publishTime: Double
            let hazardWatermark: UInt64
            let analysisStart: Double, analysisEnd: Double
            let actualAnalysisInterval: Double?
            let thermalState: String
        }
        let record = Record(
            captureEnabled: captureEnabled,
            context: candidate.continuity,
            publishedContext: state.pathUpdate.continuity,
            candidateGuidance: candidate.waypointGuidance,
            publishedGuidance: state.pathUpdate.waypointGuidance,
            publicationReason: state.routePublicationReason,
            publishTime: now,
            hazardWatermark: state.routeHazardWatermark,
            analysisStart: analysisStart,
            analysisEnd: analysisEnd,
            actualAnalysisInterval: previousCaptureTimestamp.flatMap { previous in
                candidate.continuity.map { $0.timestamp - previous }
            },
            thermalState: state.thermal
        )
        journal.submit(.path) { .init(json: try DiagnosticJSON.encode(record)) }
        #endif
    }

    func path(_ update: PathUpdate, frame: FrameSnapshot, options: PathOptions) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct Record: Encodable, Sendable {
            let phase = "prediction"
            let schemaVersion = 4
            let epoch: UInt64, frameID: UInt64, parameterVersion: UInt64
            let timestamp: Double
            let update: PathUpdate, options: PathOptions
            let cameraView: RouteCameraView
        }
        let record = Record(
            epoch: frame.epoch,
            frameID: frame.id,
            parameterVersion: frame.parameterVersion,
            timestamp: frame.frame.timestamp,
            update: update,
            options: options,
            cameraView: RouteCameraView(intrinsics: frame.intrinsics)
        )
        journal.submit(.path, estimatedBytes: 16 * 1024) {
            .init(json: try DiagnosticJSON.encode(record))
        }
        #endif
    }

    func pathFeedback(
        epoch: UInt64,
        frameID: UInt64,
        pathID: UInt64?,
        heading: PathHeading?,
        pulse: PathHapticPulse?,
        status: String
    ) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct Record: Encodable, Sendable {
            let phase = "feedback"
            let epoch: UInt64, frameID: UInt64, pathID: UInt64?
            let uptime: Double, heading: PathHeading?, pulse: PathHapticPulse?, status: String
        }
        let record = Record(
            epoch: epoch,
            frameID: frameID,
            pathID: pathID,
            uptime: ProcessInfo.processInfo.systemUptime,
            heading: heading,
            pulse: pulse,
            status: status
        )
        journal.submit(.path) { .init(json: try DiagnosticJSON.encode(record)) }
        #endif
    }

    func analysis(
        _ result: AnalysisResult,
        frame: FrameSnapshot,
        observation: DepthObservation?,
        metrics: MetricContext
    ) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct Record: Encodable, Sendable {
            let frame: FrameLog, capture: CaptureDiagnostic, diagnostics: AnalysisDiagnostics?
            let result: AnalysisResult
            let depthAttachmentExpected: Bool
            let depthAttachmentKind = "depth_frame"
        }
        let record = Record(
            frame: FrameLog(result, frame: frame, metrics: metrics),
            capture: CaptureDiagnostic(frame),
            diagnostics: result.diagnostics,
            result: result,
            depthAttachmentExpected: observation != nil
        )
        let cost =
            64 * 1024 + (observation.map { $0.depth.count * 5 } ?? 0) + result.floorPriors.count
            * 128
        let priors = result.floorPriors
        let parameters = result.parameters
        let version = result.parameterVersion
        let stable = frame.directionStable
        let source = result.source
        journal.submit(.analysis, estimatedBytes: cost) {
            let binary = try observation.map {
                try DepthFrameCodec.encode(
                    $0,
                    parameters: parameters,
                    parameterVersion: version,
                    priors: priors,
                    directionStable: stable,
                    source: source
                )
            }
            return .init(json: try DiagnosticJSON.encode(record), binary: binary)
        }
        #endif
    }

    func monocular(_ prediction: MonocularFrame, manual: Bool = false) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct Header: Encodable, Sendable {
            let schemaVersion = 1, kind = "relative_depth_frame"
            let model = "apple/coreml-depth-anything-v2-small/DepthAnythingV2SmallF16"
            let modelRevision = "cfef6f6f2a70783dedc0bfae40cecbc2052285d3"
            let units = "relative_inverse_depth_not_meters"
            let planeTimeSemantics = "ARFrame_anchor_snapshot_not_surface_observation_time"
            let width: Int, height: Int, depthBytes: Int, epoch: UInt64, frameID: UInt64,
                parameterVersion: UInt64, timestamp: Double
            let pose: RigidPose, intrinsics: CameraIntrinsics, orientation: Int
            let nativePlanes: [NativePlaneObservation], scaleSamples: [ScaleSample],
                calibration: InverseDepthCalibration?
            let status: String, milliseconds: Double, manual: Bool, timings: [String: Double]
            let scaleDecision: MetricScaleDecision, provisionalFit: InverseDepthCalibration?,
                groundReference: NativeGroundSelection
            let relativeCoverage: Float
            let temporalScalePolicy =
                "native_world_reference_reprojection_v1_no_equal_raw_q_comparison"
        }
        let f = prediction.frame
        let h = Header(
            width: prediction.width,
            height: prediction.height,
            depthBytes: prediction.relative.count * 4,
            epoch: f.epoch,
            frameID: f.id,
            parameterVersion: f.parameterVersion,
            timestamp: f.frame.timestamp,
            pose: f.pose,
            intrinsics: f.intrinsics.scaled(width: prediction.width, height: prediction.height),
            orientation: f.orientation.rawValue,
            nativePlanes: prediction.planes,
            scaleSamples: prediction.samples,
            calibration: prediction.calibration,
            status: prediction.status,
            milliseconds: prediction.milliseconds,
            manual: manual,
            timings: prediction.timings,
            scaleDecision: prediction.scaleDecision,
            provisionalFit: prediction.provisionalFit,
            groundReference: prediction.groundReference,
            relativeCoverage: Float(prediction.relative.reduce(0) { $0 + ($1.isFinite ? 1 : 0) })
                / Float(max(1, prediction.relative.count))
        )
        // Capture only scalar metadata and value arrays, never MonocularFrame/ARFrame/RGB buffers.
        let relative = prediction.relative
        let cost =
            relative.count * 8 + h.nativePlanes.reduce(0) { $0 + $1.boundary.count * 64 + 1024 } + h
            .scaleSamples.count * 256 + 65536
        journal.submit(.prediction, estimatedBytes: cost) {
            let json = try DiagnosticJSON.encode(h)
            var length = UInt32(json.count).littleEndian
            var binary = withUnsafeBytes(of: &length) { Data($0) }
            binary.append(json)
            relative.withUnsafeBytes { binary.append(contentsOf: $0) }
            return .init(json: json, binary: binary)
        }
        #endif
    }

    func mesh(
        _ mesh: MeshSnapshot?,
        id: String,
        epoch: UInt64,
        revision: UInt64,
        callbackTime: Double,
        action: String
    ) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct Record: Encodable, Sendable {
            let id: String, epoch: UInt64, revision: UInt64, callbackTime: Double,
                processedUptime: Double, action: String
            let vertices: Int, faces: Int, classificationCounts: [String: Int]
            let attachmentKind = "mesh_frame_binary_v1"
        }
        let counts =
            mesh.map {
                Dictionary(grouping: $0.classifications, by: { String($0) }).mapValues(\.count)
            } ?? [:]
        let record = Record(
            id: id,
            epoch: epoch,
            revision: revision,
            callbackTime: callbackTime,
            processedUptime: ProcessInfo.processInfo.systemUptime,
            action: action,
            vertices: mesh?.vertices.count ?? 0,
            faces: (mesh?.indices.count ?? 0) / 3,
            classificationCounts: counts
        )
        journal.submit(
            .mesh,
            estimatedBytes: max(
                4096,
                (mesh?.byteCount ?? 0) * 2 + (mesh?.floorPriors.count ?? 0) * 256 + 4096
            )
        ) {
            .init(
                json: try DiagnosticJSON.encode(record),
                binary: try mesh.map {
                    try MeshFrameCodec.encode(
                        id: $0.id,
                        epoch: $0.epoch,
                        revision: $0.revision,
                        callbackTime: $0.callbackTime,
                        transform: $0.transform,
                        vertices: $0.vertices,
                        indices: $0.indices,
                        classifications: $0.classifications,
                        floorPriors: $0.floorPriors,
                        source: "device"
                    )
                }
            )
        }
        #endif
    }

    func renderSkipped(renderID: UInt64, state: SharedSnapshot, reason: String) {
        #if PRTS_DEV
        guard isEnabled, state.running else { return }
        nonisolated struct Skip: Encodable, Sendable {
            let phase = "skipped"
            let renderID: UInt64, epoch: UInt64, frameID: UInt64?, uptime: Double, reason: String
        }
        let value = Skip(
            renderID: renderID,
            epoch: state.epoch,
            frameID: state.frame?.id,
            uptime: ProcessInfo.processInfo.systemUptime,
            reason: reason
        )
        journal.submit(.render) { .init(json: try DiagnosticJSON.encode(value)) }
        #endif
    }

    func render(_ record: RenderDiagnostic) {
        #if PRTS_DEV
        guard isEnabled else { return }
        journal.submit(.render) { .init(json: try DiagnosticJSON.encode(record)) }
        #endif
    }

    func gpu(
        renderID: UInt64,
        epoch: UInt64,
        frameID: UInt64?,
        status: String,
        error: String?,
        gpuMS: Double
    ) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct GPU: Encodable, Sendable {
            let phase = "gpu_completed"
            let renderID: UInt64, epoch: UInt64, frameID: UInt64?, uptime: Double, status: String,
                error: String?, gpuMS: Double
        }
        let record = GPU(
            renderID: renderID,
            epoch: epoch,
            frameID: frameID,
            uptime: ProcessInfo.processInfo.systemUptime,
            status: status,
            error: error,
            gpuMS: gpuMS
        )
        journal.submit(.render) { .init(json: try DiagnosticJSON.encode(record)) }
        #endif
    }

    func presented(
        renderID: UInt64,
        epoch: UInt64,
        frameID: UInt64?,
        time: Double,
        sourceTime: Double?
    ) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct Presented: Encodable, Sendable {
            let phase = "drawable_presented"
            let renderID: UInt64, epoch: UInt64, frameID: UInt64?, presentedTime: Double,
                sourceTimestamp: Double?
        }
        let record = Presented(
            renderID: renderID,
            epoch: epoch,
            frameID: frameID,
            presentedTime: time,
            sourceTimestamp: sourceTime
        )
        journal.submit(.render) { .init(json: try DiagnosticJSON.encode(record)) }
        #endif
    }

    func heartbeat(
        _ state: SharedSnapshot,
        permission: String,
        batteryLevel: Float,
        batteryState: Int,
        lowPower: Bool,
        appState: String
    ) {
        #if PRTS_DEV
        guard isEnabled else { return }
        nonisolated struct Heartbeat: Encodable, Sendable {
            let uptime: Double, epoch: UInt64, running: Bool, permission: String, appState: String
            let frameID: UInt64?, frameAge: Double?, analysisFrameID: UInt64?, analysisAge: Double?
            let tracking: String?, thermal: String, thermalRaw: Int, lowPower: Bool,
                batteryLevel: Float, batteryState: Int
            let residentBytes: UInt64?, meshCount: Int, meshBytes: Int, captureFPS: Double,
                analysisFPS: Double, renderFPS: Double
            let analysisDrops: Int, meshDrops: Int, parameters: ProbeParameters,
                parameterVersion: UInt64, options: RenderOptions
            let diagnosticStatus: DiagnosticStatus
            let depthBackend: String, modelStatus: String, nativePlaneCount: Int
        }
        let now = ProcessInfo.processInfo.systemUptime
        let record = Heartbeat(
            uptime: now,
            epoch: state.epoch,
            running: state.running,
            permission: permission,
            appState: appState,
            frameID: state.frame?.id,
            frameAge: state.frame.map { now - $0.frame.timestamp },
            analysisFrameID: state.diagnosticResult?.frameID,
            analysisAge: state.diagnosticResult.map { now - $0.timestamp },
            tracking: state.frame?.tracking,
            thermal: state.thermal,
            thermalRaw: state.thermalRaw,
            lowPower: lowPower,
            batteryLevel: batteryLevel,
            batteryState: batteryState,
            residentBytes: Self.residentBytes(),
            meshCount: state.meshes.count,
            meshBytes: state.meshes.values.reduce(0) { $0 + $1.byteCount },
            captureFPS: state.captureFPS,
            analysisFPS: state.analysisFPS,
            renderFPS: state.renderMetrics.fps,
            analysisDrops: state.droppedFrames,
            meshDrops: state.meshDrops,
            parameters: state.parameters,
            parameterVersion: state.parameterVersion,
            options: state.options,
            diagnosticStatus: journal.status(),
            depthBackend: state.usesMonocular ? "apple_coreml_no_lidar" : "arkit_scene_depth",
            modelStatus: state.monocularStatus,
            nativePlaneCount: state.nativePlanes.count
        )
        journal.submit(.heartbeat) { .init(json: try DiagnosticJSON.encode(record)) }
        journal.requestCheckpoint()
        #endif
    }

    #if PRTS_DEV
    private static func residentBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let code = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return code == KERN_SUCCESS ? UInt64(info.resident_size) : nil
    }
    #endif
}
