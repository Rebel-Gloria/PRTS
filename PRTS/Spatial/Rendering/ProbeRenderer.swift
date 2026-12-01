/// Metal renderer for RGB/depth and the optional scan mesh. It never performs sensor analysis.
/// This is the app's runtime implementation; the same-named type in Experiments/SpatialProbe/
/// is a frozen reference excluded from the app build.

import ARKit
import MetalKit
import SpatialCore
import SwiftUI

private struct ShaderUniforms {
    var display0: SIMD4<Float>
    var display1: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var imageAndModes: SIMD4<Float>
    var rangeAndFlags: SIMD4<Float>
    var colorEncoding: SIMD4<Float>
    var worldToCamera: simd_float4x4
}
private struct CompiledLibrary: @unchecked Sendable { let value: MTLLibrary }
private struct TextureLifetime: @unchecked Sendable {
    let textures: [CVMetalTexture]
    let frame: FrameSnapshot?
}
/// Scan mesh vertex layout shared with ProbeShaders.
nonisolated struct WorldVertex: Sendable {
    var position: SIMD4<Float>
    var color: SIMD4<Float>
    init(_ p: V3, _ c: SIMD4<Float>) {
        position = SIMD4(p, 1)
        color = c
    }
}
private struct MeshBuffers {
    let revision: UInt64
    let lines: MTLBuffer?
    let lineCount: Int
}

@MainActor
struct CameraMetalView: UIViewRepresentable {
    let store: SharedStore
    let diagnostics: DiagnosticRecorder
    func makeCoordinator() -> ProbeRenderer {
        ProbeRenderer(store: store, diagnostics: diagnostics)
    }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.backgroundColor = .black
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.preferredFramesPerSecond = 30
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        context.coordinator.prepare(view)
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {}
}

@MainActor
final class ProbeRenderer: NSObject, MTKViewDelegate {
    private let store: SharedStore
    private let diagnostics: DiagnosticRecorder
    private var renderSerial: UInt64 = 0
    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var imagePipeline: MTLRenderPipelineState?
    private var worldPipeline: MTLRenderPipelineState?
    private var noDepth: MTLDepthStencilState?
    private var worldDepth: MTLDepthStencilState?
    private var textureCache: CVMetalTextureCache?
    private var dummyDepth: MTLTexture?
    private var dummyConfidence: MTLTexture?
    private var meshes: [String: MeshBuffers] = [:]
    private var meshEpoch: UInt64 = 0
    private var lastDraw: Double = 0
    private var fps: Double = 0
    private let inFlight = DispatchSemaphore(value: 2)
    init(store: SharedStore, diagnostics: DiagnosticRecorder) {
        self.store = store
        self.diagnostics = diagnostics
        super.init()
    }
    func prepare(_ view: MTKView) {
        guard let device = view.device else {
            store.update { $0.status = "Metal 设备不可用" }
            return
        }
        self.device = device
        commandQueue = device.makeCommandQueue()
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        let format = view.colorPixelFormat
        Task { [weak self] in
            do {
                let compiled = try await Task.detached(priority: .userInitiated) {
                    guard
                        let sourceURL = Bundle.main.url(
                            forResource: "ProbeShaders.metal",
                            withExtension: "txt"
                        )
                    else {
                        throw NSError(
                            domain: "Metal",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "缺少 Metal shader 源资源"]
                        )
                    }
                    let source = try String(contentsOf: sourceURL, encoding: .utf8)
                    let options = MTLCompileOptions()
                    options.fastMathEnabled = false
                    return CompiledLibrary(
                        value: try device.makeLibrary(source: source, options: options)
                    )
                }.value
                self?.finishPrepare(device: device, library: compiled.value, format: format)
            } catch {
                ErrorLog.application.record(error, source: .rendering)
                self?.store.update { $0.renderStatus = "Metal 初始化失败：\(error.localizedDescription)" }
            }
        }
    }
    private func finishPrepare(device: MTLDevice, library: MTLLibrary, format: MTLPixelFormat) {
        do {
            func pipeline(vertex: String, fragment: String, blend: Bool) throws
                -> MTLRenderPipelineState
            {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = library.makeFunction(name: vertex)
                desc.fragmentFunction = library.makeFunction(name: fragment)
                desc.colorAttachments[0].pixelFormat = format
                desc.depthAttachmentPixelFormat = .depth32Float
                if blend {
                    desc.colorAttachments[0].isBlendingEnabled = true
                    desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                    desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                    desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                    desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                }
                return try device.makeRenderPipelineState(descriptor: desc)
            }
            imagePipeline = try pipeline(
                vertex: "imageVertex",
                fragment: "imageFragment",
                blend: false
            )
            worldPipeline = try pipeline(
                vertex: "worldVertex",
                fragment: "worldFragment",
                blend: true
            )
            let no = MTLDepthStencilDescriptor()
            no.depthCompareFunction = .always
            no.isDepthWriteEnabled = false
            noDepth = device.makeDepthStencilState(descriptor: no)
            let world = MTLDepthStencilDescriptor()
            world.depthCompareFunction = .lessEqual
            world.isDepthWriteEnabled = true
            worldDepth = device.makeDepthStencilState(descriptor: world)
            dummyDepth = device.makeTexture(
                descriptor: MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .r32Float,
                    width: 1,
                    height: 1,
                    mipmapped: false
                )
            )
            dummyConfidence = device.makeTexture(
                descriptor: MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .r8Unorm,
                    width: 1,
                    height: 1,
                    mipmapped: false
                )
            )
            var zero: Float = 0
            dummyDepth?.replace(
                region: MTLRegionMake2D(0, 0, 1, 1),
                mipmapLevel: 0,
                withBytes: &zero,
                bytesPerRow: 4
            )
            var byte: UInt8 = 0
            dummyConfidence?.replace(
                region: MTLRegionMake2D(0, 0, 1, 1),
                mipmapLevel: 0,
                withBytes: &byte,
                bytesPerRow: 1
            )
            store.update { $0.renderStatus = "Metal 就绪" }
        } catch {
            ErrorLog.application.record(error, source: .rendering)
            store.update { $0.renderStatus = "Metal 初始化失败：\(error.localizedDescription)" }
        }
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    private func texture(_ buffer: CVPixelBuffer, format: MTLPixelFormat, plane: Int = 0) -> (
        MTLTexture, CVMetalTexture
    )? {
        guard let textureCache else { return nil }
        let planar = CVPixelBufferIsPlanar(buffer)
        let w = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
        let h =
            planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
        var ref: CVMetalTexture?
        guard
            CVMetalTextureCacheCreateTextureFromImage(
                nil,
                textureCache,
                buffer,
                nil,
                format,
                w,
                h,
                plane,
                &ref
            ) == kCVReturnSuccess,
            let ref, let texture = CVMetalTextureGetTexture(ref)
        else { return nil }
        return (texture, ref)
    }
    func draw(in view: MTKView) {
        let start = ProcessInfo.processInfo.systemUptime
        let s = store.read()
        renderSerial &+= 1
        let renderID = renderSerial
        guard inFlight.wait(timeout: .now()) == .success else {
            diagnostics.renderSkipped(renderID: renderID, state: s, reason: "gpu_inflight_full")
            return
        }
        var committed = false
        defer { if !committed { inFlight.signal() } }
        guard let command = commandQueue?.makeCommandBuffer(),
            let pass = view.currentRenderPassDescriptor,
            let drawable = view.currentDrawable,
            let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else {
            diagnostics.renderSkipped(
                renderID: renderID,
                state: s,
                reason: "drawable_command_or_encoder_unavailable"
            )
            return
        }
        var retainedTextures: [CVMetalTexture] = []
        var rgbSubmitted = false
        var imageTransform: [Double]?
        var contentRect: [Double]?
        let snapshot = s.displayedFrame
        let prediction = s.activeMonocular
        let logRender = (s.running || s.frame != nil) && diagnostics.isEnabled
        if let frame = snapshot, s.running, let imagePipeline, let worldPipeline,
            let y = texture(frame.frame.capturedImage, format: .r8Unorm),
            let cbcr = texture(frame.frame.capturedImage, format: .rg8Unorm, plane: 1)
        {
            retainedTextures += [y.1, cbcr.1]
            let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
            let swap = orientation.isPortrait
            let iw = CGFloat(frame.intrinsics.width)
            let ih = CGFloat(frame.intrinsics.height)
            let orientedSize = CGSize(width: swap ? ih : iw, height: swap ? iw : ih)
            let fit = FitRect(
                imageWidth: Float(orientedSize.width),
                imageHeight: Float(orientedSize.height),
                viewportWidth: Float(view.drawableSize.width),
                viewportHeight: Float(view.drawableSize.height)
            )
            // Equal-aspect virtual viewport removes displayTransform's aspect-fill crop. Black bars live outside it.
            let transform = frame.frame.displayTransform(
                for: orientation,
                viewportSize: orientedSize
            )
            if logRender {
                imageTransform = [
                    transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty,
                ].map(Double.init)
                contentRect = [fit.x, fit.y, fit.width, fit.height].map(Double.init)
            }
            encoder.setViewport(
                MTLViewport(
                    originX: Double(fit.x),
                    originY: Double(fit.y),
                    width: Double(fit.width),
                    height: Double(fit.height),
                    znear: 0,
                    zfar: 1
                )
            )
            let sx = max(0, Int(ceil(fit.x)))
            let sy = max(0, Int(ceil(fit.y)))
            let sw = max(1, Int(floor(fit.x + fit.width)) - sx)
            let sh = max(1, Int(floor(fit.y + fit.height)) - sy)
            encoder.setScissorRect(MTLScissorRect(x: sx, y: sy, width: sw, height: sh))
            // Confidence always belongs to the depth variant on screen. Geometry remains raw sceneDepth.
            var depth: (MTLTexture, CVMetalTexture)?
            var confidence: (MTLTexture, CVMetalTexture)?
            if s.options.needsDepthImage {
                if s.usesMonocular {
                    if let prediction, prediction.frame.id == frame.id,
                        let map = prediction.displayBuffer
                    {
                        depth = texture(map, format: .r32Float)
                    }
                } else if let data = s.options.smoothedDisplay
                    ? frame.frame.smoothedSceneDepth : frame.frame.sceneDepth
                {
                    depth = texture(data.depthMap, format: .r32Float)
                    if s.options.layer == .confidence, let map = data.confidenceMap {
                        confidence = texture(map, format: .r8Unorm)
                    }
                }
            }
            if let depth { retainedTextures.append(depth.1) }
            if let confidence { retainedTextures.append(confidence.1) }
            let pixelFormat = CVPixelBufferGetPixelFormatType(frame.frame.capturedImage)
            let matrix =
                CVBufferCopyAttachment(frame.frame.capturedImage, kCVImageBufferYCbCrMatrixKey, nil)
                as? String
            var uniforms = ShaderUniforms(
                display0: SIMD4(Float(transform.a), Float(transform.c), Float(transform.tx), 0),
                display1: SIMD4(Float(transform.b), Float(transform.d), Float(transform.ty), 0),
                intrinsics: SIMD4(
                    frame.intrinsics.fx,
                    frame.intrinsics.fy,
                    frame.intrinsics.cx,
                    frame.intrinsics.cy
                ),
                imageAndModes: SIMD4(
                    Float(iw),
                    Float(ih),
                    Float(s.options.layer.rawValue),
                    s.options.overlayDepth ? 1 : 0
                ),
                rangeAndFlags: SIMD4(
                    s.usesMonocular && prediction?.observation == nil ? 1 : s.options.heatMax,
                    s.options.overlayAlpha,
                    depth == nil ? 0 : 1,
                    confidence == nil ? 0 : 1
                ),
                colorEncoding: SIMD4(
                    pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 1 : 0,
                    matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) ? 1 : 0,
                    s.options.showCameraImage ? 0 : 1,
                    0
                ),
                worldToCamera: simd_inverse(frame.frame.camera.transform)
            )
            encoder.setRenderPipelineState(imagePipeline)
            encoder.setDepthStencilState(noDepth)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
            encoder.setFragmentBytes(
                &uniforms,
                length: MemoryLayout<ShaderUniforms>.stride,
                index: 0
            )
            encoder.setFragmentTexture(y.0, index: 0)
            encoder.setFragmentTexture(cbcr.0, index: 1)
            encoder.setFragmentTexture(depth?.0 ?? dummyDepth, index: 2)
            encoder.setFragmentTexture(confidence?.0 ?? dummyConfidence, index: 3)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            rgbSubmitted = s.options.showCameraImage && s.options.layer == .rgb
            if s.options.showMesh, frame.trackingNormal,
                start - frame.frame.timestamp <= s.parameters.maxResultAge
            {
                encoder.setRenderPipelineState(worldPipeline)
                encoder.setDepthStencilState(worldDepth)
                encoder.setCullMode(.none)
                encoder.setVertexBytes(
                    &uniforms,
                    length: MemoryLayout<ShaderUniforms>.stride,
                    index: 1
                )
                updateMeshBuffers(s)
                for mesh in meshes.values {
                    guard let lines = mesh.lines, mesh.lineCount > 0 else { continue }
                    encoder.setVertexBuffer(lines, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: mesh.lineCount)
                }
            }
        } else if !s.running {
            meshes.removeAll()
        }
        encoder.endEncoding()
        let end = ProcessInfo.processInfo.systemUptime
        if lastDraw > 0 {
            let instantaneous = 1 / max(0.001, start - lastDraw)
            fps = fps == 0 ? instantaneous : fps * 0.9 + instantaneous * 0.1
        }
        lastDraw = start
        let result = s.activeGeometryResult(now: start)
        let delta = result.flatMap { r in snapshot.map { ($0.frame.timestamp - r.timestamp) * 1000 }
        }
        if logRender {
            let predictedPath = s.activePath(now: start)
            let geometryReason =
                s.result.map { s.presentationGate.geometryBlockReason($0, now: start) }
                ?? "no_analysis_result"
            let guidanceReason =
                s.result.map { s.presentationGate.guidanceBlockReason($0, now: start) }
                ?? "no_analysis_result"
            diagnostics.render(
                .init(
                    phase: "submitted",
                    routeContext: s.pathUpdate.continuity,
                    routePublicationReason: s.routePublicationReason,
                    routePublishTime: s.routePublishTime,
                    routePresentationReason: s.pathUpdate.waypointGuidance?.scenario == .clear
                        ? "front_clear_no_route" : "not_submitted_display_gate_or_no_geometry",
                    routeDisplayedVerifiedLength: 0,
                    routeDisplayedPlannedLength: 0,
                    renderID: renderID,
                    epoch: s.epoch,
                    frameID: snapshot?.id,
                    uptime: start,
                    sourceTimestamp: snapshot?.frame.timestamp,
                    analysisFrameID: s.result?.frameID,
                    analysisTimestamp: s.result?.timestamp,
                    geometryBlockReason: geometryReason,
                    guidanceBlockReason: guidanceReason,
                    modelBlockReasons: s.result?.diagnostics?.modelBlockReasons ?? [],
                    running: s.running,
                    options: s.options,
                    surfaceVertices: 0,
                    blockingVertices: 0,
                    channelVertices: 0,
                    cpuMS: (end - start) * 1000,
                    drawableWidth: Double(view.drawableSize.width),
                    drawableHeight: Double(view.drawableSize.height),
                    orientation: view.window?.windowScene?.interfaceOrientation.rawValue,
                    rgbSubmitted: rgbSubmitted,
                    imageDisplayTransform: imageTransform,
                    contentRect: contentRect,
                    surfacePresentationMode: "none",
                    depthBackend: s.usesMonocular ? "apple_coreml_no_lidar" : "arkit_scene_depth",
                    nativePlaneVertices: 0,
                    predictionSourceFrameID: prediction?.frame.id,
                    predictionScaleConfirmed: prediction?.calibration != nil,
                    pathID: predictedPath?.path.id,
                    pathHistorical: predictedPath?.historical,
                    pathAge: predictedPath?.age,
                    pathVertices: 0,
                    pathApproachVertices: 0,
                    pathTargetVertices: 0
                )
            )
        }
        store.update {
            $0.renderMetrics.fps = fps
            $0.renderMetrics.cpuMS = (end - start) * 1000
            $0.renderMetrics.analysisDisplayDeltaMS = delta
            $0.renderMetrics.renderedFrameID = snapshot?.id ?? 0
        }
        let lifetime = TextureLifetime(textures: retainedTextures, frame: snapshot)
        let shared = store
        let semaphore = inFlight
        let diagnostic = diagnostics
        let diagnosticEpoch = s.epoch
        let diagnosticFrameID = snapshot?.id
        command.addCompletedHandler { buffer in
            // Keep CVMetalTexture and source CVPixelBuffer alive until GPU completion.
            _ = lifetime
            shared.update {
                if buffer.gpuEndTime >= buffer.gpuStartTime {
                    $0.renderMetrics.gpuMS = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
                }
            }
            if let error = buffer.error { ErrorLog.application.record(error, source: .rendering) }
            if logRender {
                diagnostic.gpu(
                    renderID: renderID,
                    epoch: diagnosticEpoch,
                    frameID: diagnosticFrameID,
                    status: String(buffer.status.rawValue),
                    error: buffer.error?.localizedDescription,
                    gpuMS: max(0, buffer.gpuEndTime - buffer.gpuStartTime) * 1000
                )
            }
            semaphore.signal()
        }
        #if !targetEnvironment(simulator)
        let sourceTime = snapshot?.frame.timestamp
        drawable.addPresentedHandler { presented in
            guard let sourceTime, presented.presentedTime > 0 else { return }
            if logRender {
                diagnostic.presented(
                    renderID: renderID,
                    epoch: diagnosticEpoch,
                    frameID: diagnosticFrameID,
                    time: presented.presentedTime,
                    sourceTime: sourceTime
                )
            }
            shared.update {
                $0.renderMetrics.presentAgeMS = (presented.presentedTime - sourceTime) * 1000
            }
        }
        #endif
        command.present(drawable)
        committed = true
        command.commit()
    }
    private func buffer(_ vertices: [WorldVertex]) -> MTLBuffer? {
        guard !vertices.isEmpty else { return nil }
        return vertices.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return nil }
            return device?.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared)
        }
    }
    private func updateMeshBuffers(_ state: SharedSnapshot) {
        if meshEpoch != state.epoch {
            meshes.removeAll()
            meshEpoch = state.epoch
        }
        for id in Array(meshes.keys) where state.meshes[id] == nil {
            meshes.removeValue(forKey: id)
        }
        // Limit main-thread upload work to one changed anchor per render. Old revisions are removed immediately.
        for id in Array(meshes.keys) where meshes[id]?.revision != state.meshes[id]?.revision {
            meshes.removeValue(forKey: id)
        }
        guard
            let mesh = state.meshes.values.sorted(by: { $0.callbackTime > $1.callbackTime }).first(
                where: { meshes[$0.id] == nil })
        else { return }
        var lines: [WorldVertex] = []
        // Bound display detail only. CPU analysis and exported mesh preserve original geometry.
        let step = max(1, mesh.classifications.count / 6000)
        for face in stride(from: 0, to: mesh.classifications.count, by: step) {
            let points = (0..<3).map {
                mesh.transform.world(mesh.vertices[Int(mesh.indices[face * 3 + $0])])
            }
            let c = classColor(mesh.classifications[face])
            for (a, b) in [(0, 1), (1, 2), (2, 0)] {
                lines.append(WorldVertex(points[a], c))
                lines.append(WorldVertex(points[b], c))
            }
        }
        meshes[mesh.id] = .init(
            revision: mesh.revision,
            lines: buffer(lines),
            lineCount: lines.count
        )
    }
    private func classColor(_ c: UInt8) -> SIMD4<Float> {
        // Both builds use the product accent, with a fainter floor.
        return c == 2 ? SIMD4(0.25, 0.95, 0.77, 0.28) : SIMD4(0.25, 0.95, 0.77, 0.6)
    }
}
