import Foundation
import Testing
@testable import LMS_StreamTest

struct MaterialURLTests {
    @Test func plainNameIsUnchanged() {
        #expect(MaterialURL.queryValue("Kitchen-2_a.b~c") == "Kitchen-2_a.b~c")
    }

    @Test func spaceAndQueryCharactersAreEncoded() {
        #expect(MaterialURL.queryValue("Living Room") == "Living%20Room")
        #expect(MaterialURL.queryValue("Tom & Jerry #1 100%") == "Tom%20%26%20Jerry%20%231%20100%25")
        #expect(MaterialURL.queryValue("a=b?c/d+e") == "a%3Db%3Fc%2Fd%2Be")
    }

    @Test func nonASCIINameIsEncodedAndGivesAURL() {
        let value = MaterialURL.queryValue("Küche 多")
        #expect(value == "K%C3%BCche%20%E5%A4%9A")
        #expect(value.removingPercentEncoding == "Küche 多")
        #expect(URL(string: "http://192.168.1.8:9000/material/?player=\(value)&single") != nil)
    }

    @Test func serverIsSchemeHostAndPort() throws {
        func server(_ text: String) throws -> String { MaterialURL.server(of: try #require(URL(string: text))) }
        let primary = try server("http://192.168.1.8:9010/material/?hide=mediaControls")
        #expect(primary == "http://192.168.1.8:9010")
        // Another query (rotation, player focus) or a login is the same server.
        #expect(try server("http://me:pw@192.168.1.8:9010/material/?single&topPad=59") == primary)
        // Another port, host or scheme is another server (bd 92bz.22).
        #expect(try server("http://192.168.1.8:9020/material/") != primary)
        #expect(try server("http://10.0.0.2:9010/material/") != primary)
        #expect(try server("https://192.168.1.8:9010/material/") != primary)
    }
}
