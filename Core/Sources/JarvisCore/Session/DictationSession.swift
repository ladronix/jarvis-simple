import Foundation

/// One recording: microphone -> VAD chunks -> sequential transcription -> ordered text.
///
/// `start()` begins capture; chunks are transcribed while the user is still speaking. `stop()`
/// flushes the open chunk immediately (no waiting for the silence timeout), waits for the queue
/// to drain and returns the assembled text. `pause()` turns the microphone off and `resume()`
/// continues the same text. `cancel()` discards everything.
public actor DictationSession {
    public enum Event: Sendable {
        case partial(String)  // text so far
        case chunk(index: Int, text: String, audioSeconds: Double, decodeSeconds: Double)
        case silentInput
        case captureFailed(String)
    }

    public nonisolated let events: AsyncStream<Event>
    private let eventContinuation: AsyncStream<Event>.Continuation

    private let transcriber: any Transcriber
    private let chunker: VADChunker
    private let hint: LanguageHint
    private let prompt: String?
    private let capture: any AudioSource
    private let device: AudioInputDevice?

    private var assembler = TranscriptAssembler()
    private var captureTask: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var queue: [SpeechChunk] = []
    private var cancelled = false
    private var started = false
    private var stopped = false
    private var paused = false
    /// Chunk numbering of the session; the chunker restarts its own numbering after every flush.
    private var nextChunkIndex = 0
    private var pendingCount = 0
    private let signpost = Log.signposter

    /// Input diagnostics for the UI and the CLI: how much audio arrived and how loud it was.
    public struct Stats: Sendable {
        public var samples = 0
        public var peak: Float = 0
        public var chunks = 0
        public var seconds: Double { Double(samples) / 16_000 }
    }
    public private(set) var stats = Stats()

    public init(
        transcriber: any Transcriber,
        chunker: VADChunker,
        hint: LanguageHint,
        prompt: String? = nil,
        device: AudioInputDevice? = nil,
        capture: any AudioSource = AudioCapture()
    ) {
        self.transcriber = transcriber
        self.chunker = chunker
        self.hint = hint
        self.prompt = prompt
        self.device = device
        self.capture = capture
        (events, eventContinuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
    }

    // MARK: - Lifecycle

    public func start() async throws {
        precondition(!started, "session already started")
        started = true
        await chunker.reset()
        // stop(), cancel() or pause() may have run during the await (a very short push-to-talk tap).
        guard !cancelled, !stopped, !paused else { return }
        try beginCapture()
        Log.pipeline.info("session started")
    }

    /// Stop the microphone but keep the session: speech recorded so far is transcribed in the
    /// background and stays part of the result. `resume()` continues, `stop()` finishes.
    public func pause() async {
        guard started, !paused, !stopped, !cancelled else { return }
        paused = true
        await endCapture()
        Log.pipeline.info("session paused")
    }

    /// Start the microphone again after `pause()`. Throws when the device cannot be opened; the
    /// session then stays paused and can still be stopped.
    public func resume() throws {
        guard paused, !stopped, !cancelled else { return }
        try beginCapture()
        paused = false
        Log.pipeline.info("session resumed")
    }

    public var isPaused: Bool { paused }

    /// Stop recording and return the final text. Empty string if nothing was recognized.
    public func stop() async -> String {
        let state = signpost.beginInterval("stopToText")
        await stopCapture()
        let text = await finish()
        signpost.endInterval("stopToText", state)
        return text
    }

    /// First half of `stop()`: release the microphone and the VAD chunker, queue the last chunk.
    /// Once this returns another session may start, while `finish()` still transcribes.
    public func stopCapture() async {
        stopped = true
        await endCapture()
    }

    /// Second half of `stop()`: wait for the queued chunks and return the text.
    public func finish() async -> String {
        if cancelled { return "" }
        await drainWorker()
        eventContinuation.finish()
        let text = assembler.text
        Log.pipeline.info(
            "session finished: \(self.assembler.acceptedChunkCount, privacy: .public) accepted of \(self.stats.chunks, privacy: .public) chunks, \(text.count, privacy: .public) chars; audio \(self.stats.seconds, format: .fixed(precision: 1), privacy: .public) s, peak \(self.stats.peak, format: .fixed(precision: 3), privacy: .public)"
        )
        return text
    }

    /// Throw everything away, including speech that was already transcribed.
    public func cancel() async {
        cancelled = true
        capture.stop()
        captureTask?.cancel()
        worker?.cancel()
        queue.removeAll()
        await chunker.reset()
        eventContinuation.finish()
        Log.pipeline.info("session cancelled")
    }

    // MARK: - Capture

    private func beginCapture() throws {
        let stream = try capture.start(device: device)
        captureTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                switch event {
                case .audio(let samples):
                    do {
                        await self.record(samples)
                        let closed = try await self.chunker.push(samples)
                        for chunk in closed { await self.enqueue(chunk) }
                    } catch {
                        Log.pipeline.error("VAD failed: \(String(describing: error), privacy: .public)")
                    }
                case .silentInput:
                    await self.emit(.silentInput)
                case .noInput(let deviceName):
                    await self.emit(
                        .captureFailed(
                            "No audio from \(deviceName). If it is a Bluetooth headset, pick the built-in microphone in Settings → Audio."
                        ))
                case .ended:
                    return
                }
            }
        }
    }

    /// Stop the microphone, wait for audio already delivered, and queue the open chunk.
    private func endCapture() async {
        capture.stop()
        let task = captureTask
        captureTask = nil
        await task?.value
        if !cancelled, let last = await chunker.flush() { enqueue(last) }
    }

    public var isCancelled: Bool { cancelled }

    // MARK: - Transcription queue (sequential; one ANE)

    private func record(_ samples: [Float]) {
        stats.samples += samples.count
        var peak = stats.peak
        for s in samples where abs(s) > peak { peak = abs(s) }
        stats.peak = peak
    }

    private func enqueue(_ chunk: SpeechChunk) {
        guard !cancelled else { return }
        var chunk = chunk
        chunk.index = nextChunkIndex
        nextChunkIndex += 1
        stats.chunks += 1
        queue.append(chunk)
        pendingCount += 1
        if worker == nil {
            worker = Task { [weak self] in await self?.drain() }
        }
    }

    private func drain() async {
        while !queue.isEmpty, !cancelled, !Task.isCancelled {
            let chunk = queue.removeFirst()
            let state = signpost.beginInterval("chunk")
            do {
                let result = try await transcriber.transcribe(chunk.samples, hint: hint, prompt: prompt)
                if !cancelled {
                    if let accepted = assembler.add(index: chunk.index, text: result.text) {
                        emit(
                            .chunk(
                                index: chunk.index, text: accepted, audioSeconds: chunk.duration,
                                decodeSeconds: result.timings.decodeSeconds))
                        emit(.partial(assembler.text))
                    } else {
                        Log.pipeline.info(
                            "chunk \(chunk.index, privacy: .public) dropped by filter (\(result.text.count, privacy: .public) chars, noSpeech \(result.noSpeechProb ?? -1, format: .fixed(precision: 2), privacy: .public))"
                        )
                    }
                }
            } catch {
                Log.pipeline.error(
                    "transcription failed for chunk \(chunk.index, privacy: .public): \(String(describing: error), privacy: .public)"
                )
            }
            signpost.endInterval("chunk", state)
            pendingCount -= 1
        }
        worker = nil
    }

    /// Wait until every queued chunk has been transcribed. The actor is reentrant, so chunks may be
    /// enqueued while we await; `drain()` only exits with an empty queue and clears `worker`.
    private func drainWorker() async {
        while true {
            if let w = worker {
                await w.value
                continue
            }
            if queue.isEmpty { return }
            worker = Task { [weak self] in await self?.drain() }
        }
    }

    private func emit(_ event: Event) {
        eventContinuation.yield(event)
    }
}
