// File: JSONRPCReplyAcceptedTests.swift
// A JSON-RPC command counts as accepted only on HTTP 2xx with LMS's own reply
// (a `result`, no `error`), not on any transport completion (bd LMS_StreamTest-92bz.8).
import Foundation
import Testing
@testable import LMS_StreamTest

struct JSONRPCReplyAcceptedTests {
    private func accepted(_ status: Int?, _ body: String?) -> Bool {
        SlimProtoCoordinator.jsonRPCReplyAccepted(statusCode: status, data: body.map { Data($0.utf8) })
    }

    @Test func validResult() {
        #expect(accepted(200, #"{"id":1,"method":"slim.request","params":["aa:bb",["status"]],"result":{"mode":"play","time":12.5}}"#))
    }

    @Test func validEmptyResult() {
        // What LMS answers to pause, play, playlist index and playlistcontrol.
        #expect(accepted(200, #"{"id":1,"method":"slim.request","params":["aa:bb",["pause","1"]],"result":{}}"#))
    }

    @Test func unauthorized() {
        #expect(!accepted(401, "<html><body>401 Authorization Required</body></html>"))
        #expect(!accepted(401, #"{"result":{}}"#))
    }

    @Test func badGatewayFromAProxy() {
        #expect(!accepted(502, "<html><body><h1>502 Bad Gateway</h1></body></html>"))
        #expect(!accepted(502, #"{"error":"bad gateway"}"#))
    }

    @Test func malformedJSON() {
        #expect(!accepted(200, #"{"id":1,"result":{"#))
        #expect(!accepted(200, "<html>captive portal</html>"))
        #expect(!accepted(200, "[1,2,3]"))
        #expect(!accepted(200, ""))
        #expect(!accepted(200, nil))
    }

    @Test func objectThatIsNotAJSONRPCReply() {
        #expect(!accepted(200, #"{"status":"ok"}"#))
    }

    @Test func errorMember() {
        #expect(!accepted(200, #"{"id":1,"result":null,"error":{"code":-32601,"message":"not found"}}"#))
        #expect(accepted(200, #"{"id":1,"result":{},"error":null}"#))
    }

    @Test func noHTTPResponse() {
        #expect(!accepted(nil, #"{"result":{}}"#))
    }
}
