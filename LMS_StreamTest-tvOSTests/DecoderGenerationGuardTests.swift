// File: DecoderGenerationGuardTests.swift
// A stop supersedes the decode in flight: nothing from it may arrive
// afterwards (bd LMS_StreamTest-92bz.6). These drive a real decoder: BASS
// decodes WAV files written here, and a local socket plays a slow LMS.
import Foundation
import Testing
@testable import LMS_StreamTest_tvOS

@MainActor
@Suite(.serialized)
struct DecoderGenerationGuardTests {

    private final class Recorder: AudioStreamDecoderDelegate {
        var completed = 0
        var errors = 0
        func audioStreamDecoderDidCompleteTrack(_ decoder: AudioStreamDecoder) { completed += 1 }
        func audioStreamDecoderDidEncounterError(_ decoder: AudioStreamDecoder, error: Int) { errors += 1 }
        func audioStreamDecoderDidFailToOpenStream(_ decoder: AudioStreamDecoder, error: Int, wasGaplessStart: Bool) { errors += 1 }
        func audioStreamDecoderNeedsMoreData(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderDidReachTrackBoundary(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderDidDrainAfterTrackComplete(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderDidUnderrunMidTrack(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderDidStartDeferredTrack(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderBufferReady(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderDidRecreatePushStream(_ decoder: AudioStreamDecoder) {}
        func audioStreamDecoderDidStartPlayback(_ decoder: AudioStreamDecoder) {}
    }

    /// 16-bit stereo silence.
    private static func wav(rate: Int, seconds: Double) -> Data {
        let dataBytes = Int(Double(rate) * seconds) * 4
        var d = Data()
        func le32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func le16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); le32(36 + dataBytes)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); le32(16); le16(1); le16(2)
        le32(rate); le32(rate * 4); le16(4); le16(16)
        d.append(contentsOf: Array("data".utf8)); le32(dataBytes)
        d.append(Data(count: dataBytes))
        return d
    }

    private static func wavFileURL(rate: Int, seconds: Double) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("decoder-guard-\(UUID().uuidString).wav")
        try wav(rate: rate, seconds: seconds).write(to: url)
        return "file://" + url.path
    }

    /// Answers one HTTP request with `body`, `delay` seconds after it arrives.
    private static func serveOnce(_ body: Data, after delay: TimeInterval) throws -> Int {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa -> Bool in
                bind(listener, sa, length) == 0 && listen(listener, 1) == 0
                    && getsockname(listener, sa, &length) == 0
            }
        }
        guard listener >= 0, bound else { throw CocoaError(.fileWriteUnknown) }
        Thread.detachNewThread {
            let client = accept(listener, nil, nil)
            close(listener)
            guard client >= 0 else { return }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var request = [UInt8](repeating: 0, count: 4096)
            _ = read(client, &request, request.count)
            Thread.sleep(forTimeInterval: delay)
            let reply = Data("HTTP/1.0 200 OK\r\nContent-Type: audio/x-wav\r\n\r\n".utf8) + body
            reply.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let n = write(client, bytes.baseAddress! + sent, bytes.count - sent)
                    if n <= 0 { break }
                    sent += n
                }
            }
            close(client)
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private func makeDecoder() -> (AudioStreamDecoder, Recorder) {
        _ = AudioManager.shared  // BASS_Init
        let decoder = AudioStreamDecoder()
        let recorder = Recorder()
        decoder.delegate = recorder
        return (decoder, recorder)
    }

    private nonisolated func blockMain(_ seconds: Double) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func settle(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: - Completion delivered after a stop (review §6 B)

    @Test func aDecodeThatEndsIsReported() async throws {
        let (decoder, recorder) = makeDecoder()
        defer { decoder.cleanup() }
        decoder.startDecodingFromURL(try Self.wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
        try await settle(1.0)
        #expect(recorder.completed == 1)
    }

    @Test func aDecodeEndStillWaitingOnMainIsDroppedByAStop() async throws {
        let (decoder, recorder) = makeDecoder()
        defer { decoder.cleanup() }
        decoder.startDecodingFromURL(try Self.wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
        // Main is busy while the decode ends, so its report waits in main's
        // queue; then the stop (LMS's strm q for a skip) runs first.
        blockMain(1.0)
        decoder.stopDecoding()
        try await settle(0.5)
        #expect(recorder.completed == 0)
    }

    // MARK: - Deferred track published after a stop (review §6 A)

    /// A push stream at 44.1 kHz with nothing left to decode.
    private func decoderPlaying441() async throws -> (AudioStreamDecoder, Recorder) {
        let (decoder, recorder) = makeDecoder()
        decoder.startDecodingFromURL(try Self.wavFileURL(rate: 44100, seconds: 0.3), format: "wav")
        try await settle(1.0)
        #expect(recorder.completed == 1)
        return (decoder, recorder)
    }

    @Test func aGaplessTrackAtAnotherRateWaitsForTheBuffer() async throws {
        let (decoder, _) = try await decoderPlaying441()
        defer { decoder.cleanup() }
        let port = try Self.serveOnce(Self.wav(rate: 48000, seconds: 1), after: 0.1)
        decoder.startDecodingFromURL("http://127.0.0.1:\(port)/stream.wav", format: "wav", isNewTrack: true)
        try await settle(2.0)
        #expect(decoder.hasDeferredTrack)
    }

    @Test func aStopDuringTheOpenLeavesNoDeferredTrack() async throws {
        let (decoder, _) = try await decoderPlaying441()
        defer { decoder.cleanup() }
        let port = try Self.serveOnce(Self.wav(rate: 48000, seconds: 1), after: 1.0)
        decoder.startDecodingFromURL("http://127.0.0.1:\(port)/stream.wav", format: "wav", isNewTrack: true)
        try await settle(0.3)   // the open is waiting for the server's answer
        decoder.stopDecoding()  // the user skips
        try await settle(2.5)   // the answer arrives; the open returns
        #expect(!decoder.hasDeferredTrack)
    }
}
