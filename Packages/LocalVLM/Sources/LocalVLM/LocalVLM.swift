import CPRTSLocalVLM
import Foundation

/// MiniCPM-V 4.7 running on the phone. The model loads on first use (about 3 s) and stays loaded,
/// so later photos take about 2 s. Calls run one at a time on a private queue.
public final class LocalVLM: @unchecked Sendable {
    public enum Failure: Error { case loadFailed, badImage, evalFailed, outputLimit }

    private let model: URL
    private let mmproj: URL
    private let queue = DispatchQueue(label: "LocalVLM", qos: .userInitiated)
    private var handle: OpaquePointer?  // touched only on `queue`

    public init(model: URL, mmproj: URL) {
        self.model = model
        self.mmproj = mmproj
    }

    /// Release the cached model after queued requests finish. A later description loads it again;
    /// callers must finish any follow-up conversation before unloading its context.
    public func unload() async {
        await withCheckedContinuation { done in
            queue.async {
                if let handle = self.handle {
                    prts_vlm_close(handle)
                    self.handle = nil
                }
                done.resume()
            }
        }
    }

    deinit {
        // Every queued operation retains self, so no operation can still be using this handle.
        if let handle { prts_vlm_close(handle) }
    }

    /// Greedy decoding, so the same photo and prompt give the same answer. `onText` gets the
    /// answer piece by piece while it is generated, on the model's queue.
    public func describe(
        jpeg: Data,
        prompt: String,
        system: String,
        maxTokens: Int = 160,
        onText: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        try await run(onText: onText) { handle, cancel, textFn, user, answer in
            jpeg.withUnsafeBytes { bytes in
                prts_vlm_describe(
                    handle,
                    bytes.bindMemory(to: UInt8.self).baseAddress,
                    jpeg.count,
                    system,
                    prompt,
                    Int32(maxTokens),
                    cancel,
                    textFn,
                    user,
                    answer
                )
            }
        }
    }

    /// A follow-up question about the photo of the last `describe`; the photo is not looked at again.
    public func ask(
        _ prompt: String,
        maxTokens: Int = 160,
        onText: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        try await run(onText: onText) { handle, cancel, textFn, user, answer in
            prts_vlm_continue(handle, prompt, Int32(maxTokens), cancel, textFn, user, answer)
        }
    }

    private typealias Call = (
        OpaquePointer?, OpaquePointer?, prts_vlm_text_fn?, UnsafeMutableRawPointer?,
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    ) -> prts_vlm_status

    private func run(onText: (@Sendable (String) -> Void)?, _ call: @escaping Call) async throws
        -> String
    {
        try await LocalVLMCancellation.run(on: queue) { cancel in
            try self.call(call, cancel: cancel, onText: onText)
        }
    }

    private func call(
        _ call: Call,
        cancel: LocalVLMCancellation,
        onText: (@Sendable (String) -> Void)?
    ) throws -> String {
        try cancel.checkCancellation()
        if handle == nil {
            handle = prts_vlm_open(model.path, mmproj.path, 4096)
            try cancel.checkCancellation()
            guard handle != nil else { throw Failure.loadFailed }
        }
        var answer: UnsafeMutablePointer<CChar>?
        let sink = onText.map { Unmanaged.passRetained(TextSink($0)) }
        defer { sink?.release() }
        let textFn: prts_vlm_text_fn? =
            sink == nil
            ? nil
            : { user, text, count in
                let sink = Unmanaged<TextSink>.fromOpaque(user!).takeUnretainedValue()
                sink.send(
                    String(
                        decoding: UnsafeRawBufferPointer(start: text, count: count),
                        as: UTF8.self
                    )
                )
            }
        switch call(handle, cancel.handle, textFn, sink?.toOpaque(), &answer) {
        case PRTS_VLM_OK:
            defer { free(answer) }
            return String(cString: answer!).trimmingCharacters(in: .whitespacesAndNewlines)
        case PRTS_VLM_CANCELLED: throw CancellationError()
        case PRTS_VLM_BAD_IMAGE: throw Failure.badImage
        case PRTS_VLM_OUTPUT_LIMIT: throw Failure.outputLimit
        default: throw Failure.evalFailed
        }
    }
}

private final class TextSink {
    let send: @Sendable (String) -> Void
    init(_ send: @escaping @Sendable (String) -> Void) { self.send = send }
}

/// Both the queued call and the cancellation handler retain the C++ storage.
final class LocalVLMCancellation: @unchecked Sendable {
    let handle = prts_vlm_cancel_create()

    func cancel() { prts_vlm_cancel_set(handle) }

    func checkCancellation() throws {
        if prts_vlm_cancel_is_requested(handle) != 0 { throw CancellationError() }
    }

    static func run(
        on queue: DispatchQueue,
        operation: @escaping (LocalVLMCancellation) throws -> String
    ) async throws -> String {
        let cancel = LocalVLMCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result { try operation(cancel) })
                }
            }
        } onCancel: {
            cancel.cancel()
        }
    }

    deinit { prts_vlm_cancel_free(handle) }
}
