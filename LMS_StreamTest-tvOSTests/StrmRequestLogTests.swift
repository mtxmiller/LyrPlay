// File: StrmRequestLogTests.swift
// A strm command's HTTP request is logged as method, path with query values
// removed and header names only (bd 92bz.2): LMS adds Authorization and Cookie
// lines, and a remote station's request can carry tokens.
import Testing
import Foundation
@testable import LMS_StreamTest_tvOS

struct StrmRequestLogTests {
    @Test func summaryKeepsMethodPathAndHeaderNamesOnly() {
        let request = "GET /stream.mp3?player=aa:bb:cc:dd:ee:ff&token=s3cret HTTP/1.0\r\n"
            + "Authorization: Basic c3F1ZWV6ZWJveFhYWDpzM2NyZXQ=\r\n"
            + "Cookie: sid=s3cret\r\n"
            + "Icy-MetaData: 0\r\n"
            + "\r\n"
            + "body: s3cret\r\n"
        let summary = SlimProtoCommandHandler.strmRequestSummary(request)
        #expect(summary == "GET /stream.mp3?player=…&token=… [headers: Authorization, Cookie, Icy-MetaData]")
        #expect(!summary.contains("s3cret"))
        #expect(!summary.contains("c3F1"))
        #expect(!summary.contains("aa:bb"))
    }

    @Test func summaryOfARequestLineAlone() {
        #expect(SlimProtoCommandHandler.strmRequestSummary("GET /stream.mp3?player=aa HTTP/1.0\r\n\r\n")
                == "GET /stream.mp3?player=… [headers: ]")
        #expect(SlimProtoCommandHandler.strmRequestSummary("") == "  [headers: ]")
    }

    @Test func pathKeepsParameterNamesAndDropsValues() {
        #expect(SlimProtoCommandHandler.pathWithoutQueryValues("/stream.mp3") == "/stream.mp3")
        #expect(SlimProtoCommandHandler.pathWithoutQueryValues("/live?sid=1&key=abc#frag") == "/live?sid=…&key=…")
        #expect(SlimProtoCommandHandler.pathWithoutQueryValues("/live?flag") == "/live?flag=…")
        #expect(SlimProtoCommandHandler.pathWithoutQueryValues("http://u:p@radio.example.com/live?k=v")
                == "http://***:***@radio.example.com/live?k=…")
    }
}
