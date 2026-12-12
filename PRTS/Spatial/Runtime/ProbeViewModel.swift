/// Main-actor presentation state for the home screen and spatial settings.
/// This is the app's runtime implementation; the same-named type in Experiments/SpatialProbe/
/// is a frozen reference excluded from the app build.

import AVFoundation
import Combine
import SpatialCore
import SwiftUI

@MainActor
final class ProbeViewModel: ObservableObject {
    let engine: ProbeEngine
    // CameraManager reads this synchronously after poll. Settings observes only presentation changes.
    private(set) var snapshot = SharedSnapshot()
    @Published private(set) var options = RenderOptions() {
        didSet { engine.updateOptions(options) }
    }
    /// Settings → Display → Scan mesh, the one picture option release builds offer.
    static let scanMeshKey = "display.scanMesh"
    var scanMesh: Bool {
        get { options.showMesh }
        set {
            var updated = options
            updated.showMesh = newValue
            options = updated
            UserDefaults.standard.set(newValue, forKey: Self.scanMeshKey)
        }
    }
    var supportsScanMesh: Bool { engine.capabilities.meshClassification }
    let parameters = ProbeParameters()
    #if PRTS_DEV
    @Published private(set) var recordingStatus = ""
    @Published var clearingRecordings = false
    @Published private(set) var exporting = false
    @Published var exportURL: URL?
    #endif
    private(set) var feedbackSuspended = true
    private var ongoingHapticGoal: UInt64?
    private var lastMutedHapticObservation: UInt64 = 0
    private let feedback: any SpatialFeedback
    var permissionMessage: String?
    var requestingPermission = false
    @Published var errorMessage: String?
    private var lastThermal = -1
    private var lastHeartbeat: Double = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    init(engine: ProbeEngine, feedback: any SpatialFeedback) {
        self.engine = engine
        self.feedback = feedback
        options = .product(scanMesh: UserDefaults.standard.bool(forKey: Self.scanMeshKey))
        engine.updateOptions(options)
        UIDevice.current.isBatteryMonitoringEnabled = true
        engine.diagnostics.event(
            "launch_environment",
            details: deviceMetadata.description,
            epoch: 0
        )
        engine.diagnostics.event(
            "camera_permission_initial",
            details: String(AVCaptureDevice.authorizationStatus(for: .video).rawValue),
            epoch: 0
        )
    }
    func lifecycle(_ phase: ScenePhase) {
        if phase != .background {
            engine.diagnostics.event(
                "scene_phase",
                details: String(describing: phase),
                epoch: engine.store.read().epoch
            )
        }
        if phase != .active {
            let snapshot = engine.store.read()
            lastMutedHapticObservation = max(
                lastMutedHapticObservation,
                snapshot.latestFeedbackFrameID
            )
            ongoingHapticGoal = nil
            feedback.reset()
        }
        if phase == .background {
            endBackgroundFlush()
            backgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "Flush diagnostic measurements"
            ) { [weak self] in self?.endBackgroundFlush() }
            let requestedTask = backgroundTask
            engine.flushDiagnostics(lifecycle: "background") { [weak self] in
                Task { @MainActor [weak self] in
                    if self?.backgroundTask == requestedTask { self?.endBackgroundFlush() }
                }
            }
        } else if phase == .active {
            poll(suspendFeedback: feedbackSuspended)
        }
    }
    private func endBackgroundFlush() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }
    #if PRTS_DEV
    func exportRecordings() {
        guard !exporting, exportURL == nil, !clearingRecordings else { return }
        errorMessage = nil
        exporting = true
        DevInteractionRecording.flush { [weak self] in
            RecordingStore.shared.export { [weak self] result in
                Task { @MainActor [weak self] in
                    self?.exporting = false
                    switch result {
                    case .success(let url):
                        if let self {
                            self.exportURL = url
                        } else {
                            try? FileManager.default.removeItem(at: url)
                        }
                    case .failure(let error): self?.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    func finishSharing(_ url: URL) {
        guard url == exportURL else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            errorMessage = error.localizedDescription
        }
        exportURL = nil
    }
    #endif

    var capabilities: DeviceCapabilities { engine.capabilities }
    func poll(suspendFeedback: Bool = false) {
        #if PRTS_DEV
        let recording = RecordingStore.shared.status()
        let status =
            recording.error
            ?? (recording.droppedTotal > 0
                ? AppLocalization.interfaceString("recording.status.gaps")
                : AppLocalization.interfaceString("recording.status.active"))
        if status != recordingStatus { recordingStatus = status }
        #endif
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal.rawValue != lastThermal {
            lastThermal = thermal.rawValue
            let name: String
            switch thermal {
            case .nominal: name = "nominal"
            case .fair: name = "fair"
            case .serious: name = "serious（分析降至≤5 Hz）"
            case .critical: name = "critical（暂停分析）"
            @unknown default: name = "unknown"
            }
            engine.setThermal(raw: thermal.rawValue, name: name)
        }
        let uiOrientation =
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?
            .interfaceOrientation ?? .portrait
        let orientation: ImageOrientation
        switch uiOrientation {
        case .landscapeLeft: orientation = .landscapeLeft
        case .landscapeRight: orientation = .landscapeRight
        case .portraitUpsideDown: orientation = .portraitUpsideDown
        default: orientation = .portrait
        }
        engine.store.update { $0.orientation = orientation }
        var next = engine.store.read()
        if next.epoch != snapshot.epoch || next.parameterVersion != snapshot.parameterVersion {
            lastMutedHapticObservation = 0
            ongoingHapticGoal = nil
        } else {
            next.feedbackPausedThrough = snapshot.feedbackPausedThrough
        }
        feedbackSuspended = suspendFeedback || !next.running
        if feedbackSuspended {
            next.feedbackPausedThrough = max(next.feedbackPausedThrough, next.latestFeedbackFrameID)
        }
        snapshot = next
        let now = ProcessInfo.processInfo.systemUptime
        let update = snapshot.pathUpdate
        let goal = update.goal?.id
        let evidence = snapshot.feedbackEvidence(now: now)
        let groundMissing = evidence == .unmapped || evidence == .fullFieldObstacle
        if !snapshot.pathOptions.haptics || groundMissing {
            lastMutedHapticObservation = max(
                lastMutedHapticObservation,
                snapshot.latestFeedbackFrameID
            )
        }
        // A new camera pose can still carry the last pre-pause measurement, even within 250 ms.
        let mutedThrough = max(snapshot.feedbackPausedThrough, lastMutedHapticObservation)
        let measuredSinceMute = (update.continuity?.frameID ?? 0) > mutedThrough
        // Only a continuously eligible segment may use historical evidence for vibration.
        let wouldRestart = goal != nil && goal != ongoingHapticGoal
        let suspended =
            feedbackSuspended || groundMissing
            || (wouldRestart
                && (evidence != .mapped || !measuredSinceMute
                    || !update.canStartWaypointFeedback(
                        now: now,
                        maxAge: snapshot.parameters.maxResultAge
                    )))
        feedback.tick(snapshot, diagnostics: engine.diagnostics, suspended: suspended)
        ongoingHapticGoal =
            !suspended && snapshot.pathOptions.haptics && goal != nil
                && snapshot.pathHeading(now: now) != nil ? goal : nil
        if now - lastHeartbeat >= 1 {
            lastHeartbeat = now
            engine.diagnostics.heartbeat(
                snapshot,
                permission: String(AVCaptureDevice.authorizationStatus(for: .video).rawValue),
                batteryLevel: UIDevice.current.batteryLevel,
                batteryState: UIDevice.current.batteryState.rawValue,
                lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                appState: String(UIApplication.shared.applicationState.rawValue)
            )
        }
    }
    func start(allowed: Bool, isActive: Bool, shouldStart: @escaping @Sendable () -> Bool) async {
        engine.diagnostics.event(
            "camera_permission_result",
            details: allowed ? "authorized" : "denied_or_restricted",
            epoch: snapshot.epoch
        )
        if allowed && isActive {
            permissionMessage = nil
            engine.updateParameters(parameters)
            engine.updateOptions(options)
            await withCheckedContinuation { done in
                engine.start(device: deviceMetadata, shouldStart: shouldStart) { done.resume() }
            }
        } else if allowed {
            permissionMessage = "camera.permission.grantedInactive"
        } else {
            permissionMessage = "camera.permission.denied"
        }
    }
    var deviceMetadata: [String: String] {
        var info = utsname()
        uname(&info)
        let hardware = withUnsafePointer(to: &info.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
        }
        return [
            "hardwareIdentifier": hardware, "deviceModel": UIDevice.current.model,
            "system": UIDevice.current.systemVersion,
            "applicationVersion": Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String ?? "",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "bundleID": Bundle.main.bundleIdentifier ?? "",
            "capabilities": capabilities.description,
        ]
    }
}
