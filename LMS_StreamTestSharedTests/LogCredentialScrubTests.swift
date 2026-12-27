// File: LogCredentialScrubTests.swift
// The exported diagnostic log is scrubbed of logins a second time, whatever the
// log lines did (bd 92bz.2): URL user-info, Authorization and Cookie values,
// raw and percent-encoded. Synthetic login only.
import Testing
import Foundation
#if os(tvOS)
@testable import LMS_StreamTest_tvOS
#else
@testable import LMS_StreamTest
#endif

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

    // Not as the app writes it, but as a server or a hand-typed URL can: the
    // password unencoded, with a space, a colon and an @ in it.
    @Test func scrubsUserInfoWrittenWithoutEncoding() {
        let line = "stream: http://\(Self.user):p@ss:w rd%@192.168.1.8:9000/stream.mp3?player=aa:bb done"
        let scrubbed = line.scrubbingCredentials
        #expect(scrubbed == "stream: http://***:***@192.168.1.8:9000/stream.mp3?player=aa:bb done")
        expectClean(scrubbed)
        #expect("http://u:p q@host".scrubbingCredentials == "http://***:***@host")
        #expect(#"{"url":"http:\/\/u:pw@host\/a"}"#.scrubbingCredentials == #"{"url":"http:\/\/***:***@host\/a"}"#)
    }

    // User-info is only looked for in the authority. Text after the first / ? or #
    // is never a login, so these stay whole.
    @Test func leavesAtSignsOutsideTheAuthorityAlone() {
        let intact = ["http://[::1]:9000/a@b",
                      "http://host:9000?x=me@example.com",
                      "http://host:9000/path/with@sign",
                      "http://host:9000#me@example.com",
                      "\"http://host:9000\",\"me@example.com\"",
                      "http://host:9000 (user: a@b)",
                      "http://host and mail me@example.com",
                      "lyrplay://settings 12:00:00 a@b"]
        for text in intact {
            #expect(text.scrubbingCredentials == text)
        }
    }

    // The known gap, by design: an unencoded / ends the authority, so a password
    // holding one is not seen as a login. It is not a valid URL, and
    // injectCredentialsIntoURL always percent-encodes the password.
    @Test func unencodedSlashInAPasswordIsNotALogin() {
        #expect("http://u:123/foo@host".scrubbingCredentials == "http://u:123/foo@host")
    }

    @Test func scrubsUserInfoInAPercentEncodedURL() {
        let raw = "https://\(Self.user):p@ss:w rd%@lms.example.com/music/1/cover.jpg"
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
            "GET /stream.mp3?player=aa:bb HTTP/1.0\r\n\(header)\r\nIcy-MetaData: 0\r\n",
            "headers: [\"Authorization\": \"Basic \(Self.basic)\", \"User-Agent\": \"LyrPlay\"]",
            "authorization=Basic \(Self.basic)",
            "Authorization = (\"Basic \(Self.basic)\")",
            "\([AnyHashable("Authorization"): "Basic \(Self.basic)"])",
            "sent \(header.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!) ok"
        ]
        for text in texts {
            expectClean(text.scrubbingCredentials)
        }
        #expect(texts[0].scrubbingCredentials
                == "GET /stream.mp3?player=aa:bb HTTP/1.0\r\nAuthorization: ***\r\nIcy-MetaData: 0\r\n")
        #expect(texts[1].scrubbingCredentials == "headers: [\"Authorization\": ***, \"User-Agent\": \"LyrPlay\"]")
        #expect(texts[3].scrubbingCredentials == "Authorization = (***)")
    }

    @Test func scrubsAuthorizationOfAnyScheme() {
        #expect("Authorization: Bearer xyz.abc-123".scrubbingCredentials == "Authorization: ***")
        #expect("Proxy-Authorization: Bearer xyz".scrubbingCredentials == "Proxy-Authorization: ***")
        let digest = #"Digest username="eric", realm="lms", response="6629fae49393a05397450978507c4ef1""#
        for text in ["Authorization: \(digest)\r\nHost: x", "\(["Authorization": digest])"] {
            let scrubbed = text.scrubbingCredentials
            #expect(!scrubbed.contains("6629fae4"))
            #expect(!scrubbed.contains("eric"))
        }
        #expect("Authorization: \(digest)\r\nHost: x".scrubbingCredentials == "Authorization: ***\r\nHost: x")
        #expect("sent Authorization%3A%20Bearer%20abc%2Bd ok".scrubbingCredentials == "sent Authorization%3A%20*** ok")
        // Not a header: the word inside a longer name, or with no value separator.
        for text in ["requestSiriAuthorization: granted", "Siri authorization status 3"] {
            #expect(text.scrubbingCredentials == text)
        }
    }

    @Test func scrubsCookies() {
        #expect("Cookie: sid=secret; other=1\r\nHost: x".scrubbingCredentials == "Cookie: ***\r\nHost: x")
        #expect("Set-Cookie: sid=secret; Path=/; HttpOnly".scrubbingCredentials == "Set-Cookie: ***")
        #expect("[\"Cookie\": \"sid=secret\", \"Accept\": \"*/*\"]".scrubbingCredentials
                == "[\"Cookie\": ***, \"Accept\": \"*/*\"]")
        #expect(!"x Cookie%3A%20sid%3Dsecret y".scrubbingCredentials.contains("secret"))
    }

    // The JSON-RPC debug dumps print whole dictionaries (String(describing:)); a
    // station URL in one can carry its own login.
    @Test func scrubsAURLInsideADictionaryDump() {
        let reply: [String: Any] = ["result": ["playlist_loop": [["url": "http://\(Self.user):p%40ss%3Aw%2Frd%25@radio.example.com/live",
                                                                  "title": "Radio"]]]]
        let scrubbed = "✅ JSON-RPC response: \(String(describing: reply))".scrubbingCredentials
        expectClean(scrubbed)
        #expect(!scrubbed.contains(Self.user))
        #expect(scrubbed.contains("http://***:***@radio.example.com/live"))
        #expect(scrubbed.contains("Radio"))
    }

    // Linear time: every pattern stops at the next / or line end, so repeated
    // prefixes that never complete a match cannot make it rescan (200 KB each).
    @Test func scrubTimeStaysLinearOnRepeatedPrefixes() {
        let units = ["http://u:p ", "://", "http://u:p q ", "http://u:x@", "http://u:@@@",
                     "authorization ", "authorization:", "cookie=\"", "%3A%2F%2Fa"]
        for unit in units {
            let text = String(repeating: unit, count: 200_000 / unit.count)
            let start = Date()
            _ = text.scrubbingCredentials
            let seconds = Date().timeIntervalSince(start)
            #expect(seconds < 0.5, "\(unit.debugDescription): \(seconds) s")
        }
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
        lines.append("http://\(Self.user):p@ss:w rd%@192.168.1.8:9000/material/")
        let scrubbed = lines.joined(separator: "\n").scrubbingCredentials
        expectClean(scrubbed)
        for line in clean {
            #expect(scrubbed.contains(line))
        }
        #expect(scrubbed.components(separatedBy: "\n").count == lines.count)
    }
}
