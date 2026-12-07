import Foundation
import Testing

@testable import JarvisCore

/// Session behavior with a scripted audio source and a scripted transcriber. The voice activity
/// model is the real one, so these run only where it is already downloaded and verified (a
/// developer's Mac); they never download anything.
@Suite("Dictation session", .enabled(if: ModelStore.isReady([.sileroVAD])))
struct DictationSessionTests {
    /// Stands in for the microphone: the test decides what audio arrives and when.
    final class ScriptedSource: AudioSource, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<CaptureEvent>.Continuation?
        private(set) var starts = 0

        var isRunning: Bool { lock.withLock { continuation != nil } }

        func start(device: AudioInputDevice?) throws -> AsyncStream<CaptureEvent> {
            let (stream, continuation) = AsyncStream<CaptureEvent>.makeStream(bufferingPolicy: .unbounded)
            lock.withLock {
                self.continuation = continuation
                starts += 1
            }
            return stream
        }

        func stop() {
            let continuation = lock.withLock {
                let c = self.continuation
                self.continuation = nil
                return c
            }
            continuation?.yield(.ended)
            continuation?.finish()
        }

        func feed(_ samples: [Float]) {
            let continuation = lock.withLock { self.continuation }
            var offset = 0
            while offset < samples.count {
                let end = min(offset + 1600, samples.count)
                continuation?.yield(.audio(Array(samples[offset..<end])))
                offset = end
            }
        }
    }

    /// Returns one distinct word per chunk, so order and count are visible in the text.
    actor ScriptedTranscriber: Transcriber {
        static let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india"]
        nonisolated let identifier = "scripted"
        private(set) var calls = 0

        func warmUp() async throws {}
        func detectLanguage(_ samples: [Float]) async throws -> [LanguageProbability] { [] }
        func transcribe(_ samples: [Float], hint: LanguageHint, prompt: String?) async throws -> ChunkResult {
            defer { calls += 1 }
            return ChunkResult(text: Self.words[calls % Self.words.count])
        }
        func unload() async {}
    }

    static func speech() throws -> [Float] {
        let url = try #require(
            Bundle.module.url(forResource: "cs_synthetic_zuzana", withExtension: "wav", subdirectory: "Fixtures"))
        return try AudioFile.loadMono16k(url.path)
    }

    static func makeSession() async throws -> (DictationSession, ScriptedSource, ScriptedTranscriber) {
        let source = ScriptedSource()
        let transcriber = ScriptedTranscriber()
        let session = DictationSession(
            transcriber: transcriber, chunker: try await VADChunker.make(), hint: .auto, capture: source)
        return (session, source, transcriber)
    }

    @Test func pauseKeepsTheTextAndResumeContinuesIt() async throws {
        let speech = try Self.speech()
        let (session, source, transcriber) = try await Self.makeSession()
        try await session.start()

        source.feed(speech)
        await session.pause()
        #expect(!source.isRunning, "the microphone is off while paused")
        #expect(await session.isPaused)
        let chunksBeforePause = await session.stats.chunks
        #expect(chunksBeforePause >= 1, "speech before the pause is queued for transcription")

        try await session.resume()
        #expect(source.isRunning)
        #expect(source.starts == 2)
        source.feed(speech)
        let text = await session.stop()

        let chunks = await session.stats.chunks
        #expect(chunks > chunksBeforePause, "speech after the pause is added")
        #expect(await transcriber.calls == chunks)
        // Every chunk is in the text once, in speaking order: numbering continues over the pause.
        #expect(text == ScriptedTranscriber.words.prefix(chunks).joined(separator: " "))
    }

    @Test func stopWhilePausedReturnsWhatWasSaid() async throws {
        let (session, source, _) = try await Self.makeSession()
        try await session.start()
        source.feed(try Self.speech())
        await session.pause()
        let text = await session.stop()
        #expect(text.hasPrefix("alpha"))
        #expect(!source.isRunning)
    }

    @Test func stopCaptureReleasesTheMicrophoneBeforeTheTextIsReady() async throws {
        let (session, source, _) = try await Self.makeSession()
        try await session.start()
        source.feed(try Self.speech())
        await session.stopCapture()
        #expect(!source.isRunning)
        #expect(await session.finish().hasPrefix("alpha"))
    }

    @Test func resumeWithoutPauseDoesNothing() async throws {
        let (session, source, _) = try await Self.makeSession()
        try await session.start()
        try await session.resume()
        #expect(source.starts == 1)
        await session.cancel()
        #expect(await session.stop() == "")
    }
}
