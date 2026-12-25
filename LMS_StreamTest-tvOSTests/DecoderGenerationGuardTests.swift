// File: DecoderGenerationGuardTests.swift
// A stop supersedes the decode in flight: nothing from it may arrive
// afterwards (bd LMS_StreamTest-92bz.6). These drive a real decoder: BASS
// decodes WAV files written here, and a local socket plays LMS, answering
// when the test says so. No step waits on a guessed delay.
import Foundation
import Testing
@testable import LMS_StreamTest_tvOS

@MainActor
@Suite(.serialized)
final class DecoderGenerationGuardTests {

    private final class Recorder: AudioStreamDecoderDelegate {
        var completed = 0
        var errors = 0
        var lostStreams = 0
        func audioStreamDecoderDidCompleteTrack(_ decoder: AudioStreamDecoder) { completed += 1 }
        func audioStreamDecoderDidEncounterError(_ decoder: AudioStreamDecoder, error: Int) { errors += 1 }
        func audioStreamDecoderDidFailToOpenStream(_ decoder: AudioStreamDecoder, error: Int, wasGaplessStart: Bool,
                                                   lostStreamToSupersededOpen: Bool) {
            errors += 1
            if lostStreamToSupersededOpen { lostStreams += 1 }
        }
        func audioStreamDecoderNeedsMoreData(_ decoder: AudioStreamDecoder) {}
        var boundaries = 0
        var drains = 0
        var underruns = 0
        func audioStreamDecoderDidReachTrackBoundary(_ decoder: AudioStreamDecoder) { boundaries += 1 }
        func audioStreamDecoderDidDrainAfterTrackComplete(_ decoder: AudioStreamDecoder) { drains += 1 }
        func audioStreamDecoderDidUnderrunMidTrack(_ decoder: AudioStreamDecoder) { underruns += 1 }
        func audioStreamDecoderDidStartDeferredTrack(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderBufferReady(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderDidRecreatePushStream(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderDidStartPlayback(_ decoder: AudioStreamDecoder) {}
    }

    /// One HTTP exchange on 127.0.0.1: `requested` when the request has
    /// arrived, the reply when `answer()` is called, the connection closed by
    /// `close()`. Every wait on its thread ends by itself after `patience`.
    private final class HeldServer {
        static let patience: TimeInterval = 30
        let port: Int
        private let listener: Int32
        private let requested = DispatchSemaphore(value: 0)
        private let answerNow = DispatchSemaphore(value: 0)
        private let closeNow = DispatchSemaphore(value: 0)
        private let finished = DispatchSemaphore(value: 0)

        init(reply body: Data) throws {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa -> Bool in
                    bind(fd, sa, length) == 0 && listen(fd, 1) == 0 && getsockname(fd, sa, &length) == 0
                }
            }
            guard bound else {
                Darwin.close(fd)
                throw CocoaError(.fileWriteUnknown)
            }
            listener = fd
            port = Int(UInt16(bigEndian: addr.sin_port))
            let (requested, answerNow, closeNow, finished) = (self.requested, self.answerNow, self.closeNow, self.finished)
            Thread.detachNewThread {
                defer { Darwin.close(fd); finished.signal() }
                var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, Int32(Self.patience * 1000)) > 0 else { return }
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                defer { Darwin.close(client) }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                var limit = timeval(tv_sec: Int(Self.patience), tv_usec: 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
                var request = [UInt8](repeating: 0, count: 4096)
                guard read(client, &request, request.count) > 0 else { return }
                requested.signal()
                guard answerNow.wait(timeout: .now() + Self.patience) == .success else { return }
                let reply = Data("HTTP/1.0 200 OK\r\nContent-Type: audio/x-wav\r\n\r\n".utf8) + body
                reply.withUnsafeBytes { bytes in
                    var sent = 0
                    while sent < bytes.count {
                        let n = write(client, bytes.baseAddress! + sent, bytes.count - sent)
                        if n <= 0 { break }
                        sent += n
                    }
                }
                _ = closeNow.wait(timeout: .now() + Self.patience)
            }
        }

        /// The request has arrived: the decoder's open is waiting for the reply.
        func waitForRequest() async -> Bool {
            let requested = self.requested
            return await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    done.resume(returning: requested.wait(timeout: .now() + Self.patience) == .success)
                }
            }
        }

        func answer() { answerNow.signal() }

        /// Answers and closes the connection; `close()` still waits for the thread.
        func answerAndHangUp() {
            answerNow.signal()
            closeNow.signal()
        }

        /// Ends the exchange, whatever state it is in, and waits for its thread.
        func close() {
            answerNow.signal()
            closeNow.signal()
            _ = finished.wait(timeout: .now() + Self.patience + 5)
        }
    }

    private var files: [URL] = []
    private var servers: [HeldServer] = []
    private var decoders: [AudioStreamDecoder] = []

    /// Runs a test, then ends what it started: connections first (a decoder
    /// waiting on one finishes its work then), decoders, files.
    private func scenario(_ body: () async throws -> Void) async throws {
        defer {
            servers.forEach { $0.close() }
            decoders.forEach { $0.cleanup(); $0.waitForQueuedDecodeWork() }
            files.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        try await body()
    }

    /// 16-bit stereo silence. `declaredSeconds`: what the header promises.
    private static func wav(rate: Int, seconds: Double, declaredSeconds: Double? = nil) -> Data {
        let dataBytes = Int(Double(rate) * seconds) * 4
        let declared = Int(Double(rate) * (declaredSeconds ?? seconds)) * 4
        var d = Data()
        func le32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func le16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); le32(36 + declared)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); le32(16); le16(1); le16(2)
        le32(rate); le32(rate * 4); le16(4); le16(16)
        d.append(contentsOf: Array("data".utf8)); le32(declared)
        d.append(Data(count: dataBytes))
        return d
    }

    private func wavFileURL(rate: Int, seconds: Double) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("decoder-guard-\(UUID().uuidString).wav")
        try Self.wav(rate: rate, seconds: seconds).write(to: url)
        files.append(url)
        return "file://" + url.path
    }

    private func server(reply: Data) throws -> HeldServer {
        let server = try HeldServer(reply: reply)
        servers.append(server)
        return server
    }

    private func makeDecoder() -> (AudioStreamDecoder, Recorder) {
        _ = AudioManager.shared  // BASS_Init
        let decoder = AudioStreamDecoder()
        let recorder = Recorder()
        decoder.delegate = recorder
        decoders.append(decoder)
        return (decoder, recorder)
    }

    /// Everything the decode queue had queued is done, and so is what it
    /// sent to main before this returns.
    private func decodeWorkDelivered(_ decoder: AudioStreamDecoder) async {
        await withCheckedContinuation { done in
            decoder.afterQueuedDecodeWork { done.resume() }
        }
    }

    /// Everything already queued on main has run.
    private func mainDrained() async {
        await withCheckedContinuation { done in
            DispatchQueue.main.async { done.resume() }
        }
    }

    // MARK: - Decode end delivered after a stop (review §6 B)

    @Test func aDecodeThatEndsIsReported() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
            await decodeWorkDelivered(decoder)
            #expect(recorder.completed == 1)
        }
    }

    @Test func aDecodeEndStillWaitingOnMainIsDroppedByAStop() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
            // Main does not run while the decode ends, so its report is queued on
            // main; then the stop (LMS's strm q for a skip) runs before it.
            decoder.waitForQueuedDecodeWork()
            #expect(recorder.completed == 0)  // still queued
            decoder.stopDecoding()
            await mainDrained()
            #expect(recorder.completed == 0)
        }
    }

    // MARK: - Boundary and stall callbacks queued across a free of the stream (bd 92bz.3)

    /// BASS fires the boundary and stall syncs on its own thread and they
    /// are queued to main with the stream and sync they fired for: one that
    /// runs after the stream was freed is not acted on, and the boundary
    /// that was pending in the freed stream is forgotten with it.
    @Test func aBoundaryOrStallQueuedBeforeTheStreamWasFreedIsDropped() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            decoder.initializePushStream()
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 1), format: "wav")
            await decodeWorkDelivered(decoder)
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 1), format: "wav", isNewTrack: true)
            await decodeWorkDelivered(decoder)
            let freed = decoder.activePushStream
            try #require(freed != 0)
            #expect(decoder.streamState().decodingAhead, "precondition: the next song's boundary is pending")

            decoder.cleanup()
            #expect(!decoder.streamState().decodingAhead)   // no boundary is pending in a stream that is gone
            decoder.handleTrackBoundary(channel: freed, sync: 1)
            decoder.handleBufferEnd(channel: freed, sync: 1)
            await mainDrained()
            #expect(recorder.boundaries == 0)
            #expect(recorder.drains == 0)
            #expect(recorder.underruns == 0)
        }
    }

    /// The same callbacks after another stream took the freed one's place:
    /// they are not the new stream's, whose own pending boundary stays.
    @Test func aBoundaryOrStallOfAFreedStreamIsNotTheNextStreams() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            decoder.initializePushStream()
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 1), format: "wav")
            await decodeWorkDelivered(decoder)
            let freed = decoder.activePushStream
            try #require(freed != 0)
            decoder.cleanup()

            decoder.initializePushStream()
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 1), format: "wav")
            await decodeWorkDelivered(decoder)
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 1), format: "wav", isNewTrack: true)
            await decodeWorkDelivered(decoder)
            let current = decoder.activePushStream
            try #require(current != 0 && current != freed)
            #expect(decoder.streamState().decodingAhead, "precondition: the new stream has a boundary pending")
            let before = (recorder.boundaries, recorder.drains, recorder.underruns)

            decoder.handleTrackBoundary(channel: freed, sync: 1)
            decoder.handleBufferEnd(channel: freed, sync: 1)
            // The stream's handle alone is not enough either: the sync must be one of its own.
            decoder.handleTrackBoundary(channel: current, sync: HSYNC.max)
            decoder.handleBufferEnd(channel: current, sync: HSYNC.max)
            await mainDrained()
            #expect((recorder.boundaries, recorder.drains, recorder.underruns) == before)
            #expect(decoder.streamState().decodingAhead)   // the new stream's boundary was not taken for reached
        }
    }

    // MARK: - Decode error delivered after a stop (review §6 B)
    // The error is the loop's own: 10 s connected with no audio pushed. The
    // stream's second of audio is discarded by a skip-ahead, and the server
    // keeps the connection open.

    private func startStreamThatDecodesNothing() async throws -> (AudioStreamDecoder, Recorder) {
        let (decoder, recorder) = makeDecoder()
        decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
        await decodeWorkDelivered(decoder)
        #expect(recorder.completed == 1)
        decoder.skipAhead(duration: 60)
        let openServer = try server(reply: Self.wav(rate: 44100, seconds: 1, declaredSeconds: 60))
        decoder.startDecodingFromURL("http://127.0.0.1:\(openServer.port)/stream.wav", format: "wav")
        #expect(await openServer.waitForRequest())
        openServer.answer()
        return (decoder, recorder)
    }

    @Test func aDecodeErrorIsReported() async throws {
        try await scenario {
            let (decoder, recorder) = try await startStreamThatDecodesNothing()
            await decodeWorkDelivered(decoder)
            #expect(recorder.errors == 1)
            #expect(recorder.completed == 1)
        }
    }

    @Test func aDecodeErrorStillWaitingOnMainIsDroppedByAStop() async throws {
        try await scenario {
            let (decoder, recorder) = try await startStreamThatDecodesNothing()
            decoder.waitForQueuedDecodeWork()
            #expect(recorder.errors == 0)  // still queued
            decoder.stopDecoding()
            await mainDrained()
            #expect(recorder.errors == 0)
            #expect(recorder.completed == 1)
        }
    }

    // MARK: - Deferred track published after a stop (review §6 A)

    /// A push stream at 44.1 kHz with nothing left to decode.
    private func decoderPlaying441() async throws -> AudioStreamDecoder {
        let (decoder, recorder) = makeDecoder()
        decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
        await decodeWorkDelivered(decoder)
        #expect(recorder.completed == 1)
        return decoder
    }

    @Test func aGaplessTrackAtAnotherRateWaitsForTheBuffer() async throws {
        try await scenario {
            let decoder = try await decoderPlaying441()
            let slowServer = try server(reply: Self.wav(rate: 48000, seconds: 1))
            decoder.startDecodingFromURL("http://127.0.0.1:\(slowServer.port)/stream.wav", format: "wav", isNewTrack: true)
            #expect(await slowServer.waitForRequest())
            slowServer.answer()
            await decodeWorkDelivered(decoder)
            #expect(decoder.hasDeferredTrack)
        }
    }

    @Test func aStopDuringTheOpenLeavesNoDeferredTrack() async throws {
        try await scenario {
            let decoder = try await decoderPlaying441()
            let slowServer = try server(reply: Self.wav(rate: 48000, seconds: 1))
            decoder.startDecodingFromURL("http://127.0.0.1:\(slowServer.port)/stream.wav", format: "wav", isNewTrack: true)
            #expect(await slowServer.waitForRequest())  // the open is waiting for the answer
            decoder.stopDecoding()                      // the user skips
            slowServer.answer()                         // the open returns
            await decodeWorkDelivered(decoder)
            #expect(!decoder.hasDeferredTrack)
        }
    }

    // MARK: - A superseded request takes the next strm's stream (bd 92bz.30)
    // LMS answers the old request with the start of the new song; the open
    // for the new strm then finds no start (here: an empty answer).

    @Test func anOpenThatLosesItsStreamToASupersededOneSaysSo() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            let stale = try server(reply: Self.wav(rate: 44100, seconds: 1))
            let current = try server(reply: Data())
            decoder.startDecodingFromURL("http://127.0.0.1:\(stale.port)/stream.wav", format: "wav")
            #expect(await stale.waitForRequest())      // the request is on the wire
            decoder.stopDecoding()                     // the user skips: strm q,
            decoder.startDecodingFromURL("http://127.0.0.1:\(current.port)/stream.wav", format: "wav")  // strm s
            stale.answer()                             // LMS answers the old request
            #expect(await current.waitForRequest())    // the superseded open is back, the next one asks
            current.answerAndHangUp()                  // nothing left for it
            await decodeWorkDelivered(decoder)
            #expect(recorder.errors == 1)
            #expect(recorder.lostStreams == 1)
        }
    }

    /// As a skip arrives from LMS: strm q cancels the open, which is back before
    /// the strm s, and the start for the s stops once more before it opens.
    @Test func theStopBeforeAStartDoesNotForgetTheCancelledOpen() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            let stale = try server(reply: Self.wav(rate: 44100, seconds: 1))
            let current = try server(reply: Data())
            decoder.startDecodingFromURL("http://127.0.0.1:\(stale.port)/stream.wav", format: "wav")
            #expect(await stale.waitForRequest())      // the request is on the wire
            decoder.stopDecoding()                     // strm q: the open is cancelled
            decoder.waitForQueuedDecodeWork()          // and has come back
            decoder.stopDecoding()                     // strm s: stop,
            decoder.startDecodingFromURL("http://127.0.0.1:\(current.port)/stream.wav", format: "wav")  // then start
            #expect(await current.waitForRequest())
            current.answerAndHangUp()                  // LMS gave the start of the song to the old request
            await decodeWorkDelivered(decoder)
            #expect(recorder.errors == 1)
            #expect(recorder.lostStreams == 1)
        }
    }

    /// A stop cancels the open in flight (BASS_StreamCancel): the start behind
    /// it runs without the server ever answering, well inside the 15 s open
    /// timeout, and the cancelled open reports nothing.
    @Test func aStopCancelsTheOpenInFlight() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            let silent = try server(reply: Self.wav(rate: 44100, seconds: 1))
            decoder.startDecodingFromURL("http://127.0.0.1:\(silent.port)/stream.wav", format: "wav")
            #expect(await silent.waitForRequest())     // the open is waiting for an answer that never comes
            let stopped = Date()
            decoder.stopDecoding()                     // strm q
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
            await decodeWorkDelivered(decoder)
            #expect(Date().timeIntervalSince(stopped) < 5)
            #expect(recorder.completed == 1)
            #expect(recorder.errors == 0)
            #expect(recorder.lostStreams == 0)
        }
    }

    /// So does a newer start with no stop before it.
    @Test func aNewerStartCancelsTheOpenInFlight() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            let silent = try server(reply: Self.wav(rate: 44100, seconds: 1))
            decoder.startDecodingFromURL("http://127.0.0.1:\(silent.port)/stream.wav", format: "wav")
            #expect(await silent.waitForRequest())
            let superseded = Date()
            decoder.startDecodingFromURL(try wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
            await decodeWorkDelivered(decoder)
            #expect(Date().timeIntervalSince(superseded) < 5)
            #expect(recorder.completed == 1)
            #expect(recorder.errors == 0)
        }
    }

    /// Decoding goes on across a disconnect: an open superseded before it that
    /// comes back around it leaves no mark for the next connection's opens.
    @Test func aSupersededOpenFromBeforeADisconnectLeavesNoMark() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            let stale = try server(reply: Self.wav(rate: 44100, seconds: 1))
            let current = try server(reply: Data())
            decoder.startDecodingFromURL("http://127.0.0.1:\(stale.port)/stream.wav", format: "wav")
            #expect(await stale.waitForRequest())
            decoder.stopDecoding()                     // superseded and cancelled: on its way back
            decoder.forgetSupersededOpen()             // the connection drops, before or after it lands
            decoder.startDecodingFromURL("http://127.0.0.1:\(current.port)/stream.wav", format: "wav")
            #expect(await current.waitForRequest())
            current.answerAndHangUp()
            await decodeWorkDelivered(decoder)
            #expect(recorder.errors == 1)
            #expect(recorder.lostStreams == 0)
        }
    }

    /// Nor does an open that began before the disconnect read the mark after it.
    @Test func anOpenFromBeforeADisconnectIsNotCalledALostStream() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            let stale = try server(reply: Self.wav(rate: 44100, seconds: 1))
            let current = try server(reply: Data())
            decoder.startDecodingFromURL("http://127.0.0.1:\(stale.port)/stream.wav", format: "wav")
            #expect(await stale.waitForRequest())
            decoder.stopDecoding()
            decoder.startDecodingFromURL("http://127.0.0.1:\(current.port)/stream.wav", format: "wav")
            #expect(await current.waitForRequest())    // the superseded open is back: the mark is set
            decoder.forgetSupersededOpen()             // the connection drops while this open waits
            current.answerAndHangUp()
            await decodeWorkDelivered(decoder)
            #expect(recorder.errors == 1)
            #expect(recorder.lostStreams == 0)
        }
    }

    @Test func anOpenThatFailsOnItsOwnIsTheSongsFault() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            let current = try server(reply: Data())
            decoder.startDecodingFromURL("http://127.0.0.1:\(current.port)/stream.wav", format: "wav")
            #expect(await current.waitForRequest())
            current.answerAndHangUp()
            await decodeWorkDelivered(decoder)
            #expect(recorder.errors == 1)
            #expect(recorder.lostStreams == 0)
        }
    }

    @Test func anOpenThatSucceedsAnswersForTheSupersededOneBeforeIt() async throws {
        try await scenario {
            let (decoder, recorder) = makeDecoder()
            let stale = try server(reply: Self.wav(rate: 44100, seconds: 1))
            let good = try server(reply: Self.wav(rate: 44100, seconds: 0.3))
            let bad = try server(reply: Data())
            decoder.startDecodingFromURL("http://127.0.0.1:\(stale.port)/stream.wav", format: "wav")
            #expect(await stale.waitForRequest())
            decoder.stopDecoding()
            decoder.startDecodingFromURL("http://127.0.0.1:\(good.port)/stream.wav", format: "wav")
            stale.answer()
            #expect(await good.waitForRequest())
            good.answerAndHangUp()                     // answered in full: this open got its song
            await decodeWorkDelivered(decoder)
            #expect(recorder.completed == 1)
            decoder.stopDecoding()
            decoder.startDecodingFromURL("http://127.0.0.1:\(bad.port)/stream.wav", format: "wav")
            #expect(await bad.waitForRequest())
            bad.answerAndHangUp()
            await decodeWorkDelivered(decoder)
            #expect(recorder.errors == 1)
            #expect(recorder.lostStreams == 0)
        }
    }
}
