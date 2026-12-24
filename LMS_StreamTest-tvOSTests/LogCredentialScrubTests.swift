// File: LogCredentialScrubTests.swift
// The exported diagnostic log is scrubbed of logins a second time, whatever the
// log lines did (bd 92bz.2): URL user-info and Authorization: Basic values,
// raw and percent-encoded. Synthetic login only.
import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

struct LogCredentialScrubTests {
    static let user = "eric"
    static let password = "p@ss:w/rd%"
    /// As injectCredentialsIntoURL builds a stream URL: URLComponents percent-encodes the password.
    static var streamURL: String {
        var components = URLComponents(string: "http://192.168.1.8:9000/stream.mp3?player=aa:bb:cc:dd:ee:ff")!
        components.user = user
        components.password = password
        return components.url!.absoluteString
    }
    static let basic = Data("\(user):\(password)".utf8).base64EncodedString()
    /// Every form the login can take in text: raw, encoded once, encoded twice, base64.
    static var sentinels: [String] {
        let once = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let twice = once.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        return [password, once, twice, "p@ss", "rd%", basic,
                basic.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!]
    }

    private func expectClean(_ scrubbed: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for sentinel in Self.sentinels {
            #expect(!scrubbed.contains(sentinel), "leaked \(sentinel) in: \(scrubbed)", sourceLocation: sourceLocation)
        }
    }

    // The log line of the review finding: a deferred track's URL, as the decoder holds it.
    @Test func deferredTrackURLIsMaskedByTheLogHelper() {
        let masked = Self.streamURL.maskingURLCredentials
        #expect(masked == "http://***:***@192.168.1.8:9000/stream.mp3?player=aa:bb:cc:dd:ee:ff")
        expectClean(masked)
    }

    @Test func scrubsEncodedUserInfo() {
        let line = "12:00:01.123 [AudioStreamDecoder] 📊 Deferred track: \(Self.streamURL) (format: flc)"
        let scrubbed = line.scrubbingCredentials
        #expect(scrubbed == "12:00:01.123 [AudioStreamDecoder] 📊 Deferred track: "
                + "http://***:***@192.168.1.8:9000/stream.mp3?player=aa:bb:cc:dd:ee:ff (format: flc)")
        expectClean(scrubbed)
    }

    @Test func scrubsUserInfoWrittenWithoutEncoding() {
        let line = "stream: http://\(Self.user):\(Self.password)@192.168.1.8:9000/stream.mp3?player=aa:bb done"
        let scrubbed = line.scrubbingCredentials
        #expect(scrubbed == "stream: http://***:***@192.168.1.8:9000/stream.mp3?player=aa:bb done")
        expectClean(scrubbed)
    }

    @Test func scrubsUserInfoInAPercentEncodedURL() {
        let raw = "https://\(Self.user):\(Self.password)@lms.example.com/music/1/cover.jpg"
        for url in [Self.streamURL, raw] {
            let encoded = url.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
            let scrubbed = "redirect?to=\(encoded)&x=1".scrubbingCredentials
            expectClean(scrubbed)
            #expect(!scrubbed.contains(Self.user))
            #expect(scrubbed.hasSuffix("&x=1"))
        }
    }

    @Test func scrubsBasicAuthorization() {
        let header = "Authorization: Basic \(Self.basic)"
        let texts = [
            "HTTP request for flc: GET /stream.mp3?player=aa:bb HTTP/1.0\r\n\(header)\r\nIcy-MetaData: 0\r\n",
            "headers: [\"Authorization\": \"Basic \(Self.basic)\", \"User-Agent\": \"LyrPlay\"]",
            "authorization=Basic \(Self.basic)",
            "sent \(header.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!) ok"
        ]
        for text in texts {
            expectClean(text.scrubbingCredentials)
        }
        #expect(texts[0].scrubbingCredentials
                == "HTTP request for flc: GET /stream.mp3?player=aa:bb HTTP/1.0\r\nAuthorization: Basic ***\r\nIcy-MetaData: 0\r\n")
        #expect(texts[1].scrubbingCredentials.contains("\"User-Agent\": \"LyrPlay\""))
    }

    // A complete export: several lines, the login in some, nothing else touched.
    @Test func scrubsEveryLineAndLeavesTheRestAlone() {
        let clean = [
            "LyrPlay diagnostic log — v1.8.3 (3) — exported 2026-12-24 12:00:00 +0000",
            "12:00:00.001 [SlimProto] ✅ Accepting flc stream: http://192.168.1.8:9000/stream.mp3?player=aa:bb:cc:dd:ee:ff",
            "12:00:00.002 [Artwork] https://www.radioparadise.com/graphics/logo.png",
            "12:00:00.003 [CarPlay] http://host:9000/path/with@sign and \"http://host:9000\",\"me@example.com\"",
            "12:00:00.004 [Settings] 🔐 Added auth to JSON-RPC request (user: eric) lyrplay://settings",
            "--- This launch: state changes ---",
            "12:00:00 settings=0 background=1 webview=1 connected=1 live=1 savedMusic=0"
        ]
        #expect(clean.joined(separator: "\n").scrubbingCredentials == clean.joined(separator: "\n"))

        var lines = clean
        lines.insert("12:00:00.500 [AudioStreamDecoder] 📊 Deferred track: \(Self.streamURL) (format: flc)", at: 2)
        lines.insert("12:00:00.600 [SlimProto] Authorization: Basic \(Self.basic)", at: 4)
        lines.append("http://\(Self.user):\(Self.password)@192.168.1.8:9000/material/")
        let scrubbed = lines.joined(separator: "\n").scrubbingCredentials
        expectClean(scrubbed)
        for line in clean {
            #expect(scrubbed.contains(line))
        }
        #expect(scrubbed.components(separatedBy: "\n").count == lines.count)
    }
}
