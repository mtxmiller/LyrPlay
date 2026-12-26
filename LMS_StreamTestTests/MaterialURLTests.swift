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
        // WebKit reports a committed page with a lowercase host and no default port.
        #expect(try server("http://NAS.local:80/material/") == server("http://nas.local/material/"))
        #expect(try server("https://nas.local:443/material/") == server("https://nas.local/material/"))
        #expect(try server("http://nas.local/material/") != server("https://nas.local/material/"))
    }

    @Test func theLoginIsTakenOutOfAnAddress() throws {
        func open(_ text: String) throws -> String { MaterialURL.withoutLogin(try #require(URL(string: text))).absoluteString }
        #expect(try open("http://me:p%40w@192.168.1.8:9010/Default/settings/index.html?player=aa%3Abb#x")
                == "http://192.168.1.8:9010/Default/settings/index.html?player=aa%3Abb#x")
        #expect(try open("https://me@nas.local/a%20b") == "https://nas.local/a%20b")
        #expect(try open("https://lyrion.org/a%20b?c=d%26e") == "https://lyrion.org/a%20b?c=d%26e")
    }

    private func target(_ text: String) throws -> MaterialURL.Target { MaterialURL.target(of: try #require(URL(string: text))) }

    @Test func anotherServerLoadsWithTheCache() throws {
        let loaded = try target("http://192.168.1.8:9010/material/")
        #expect(MaterialURL.reload(loaded: loaded, wanted: try target("http://192.168.1.8:9020/material/")) == .cached)
        // Also when the login differs too.
        #expect(MaterialURL.reload(loaded: loaded, wanted: try target("http://me:pw@10.0.0.2:9010/material/")) == .cached)
    }

    @Test func theSameServerAndLoginLoadsNothing() throws {
        let loaded = try target("http://me:pw@192.168.1.8:9010/material/?single")
        #expect(MaterialURL.reload(loaded: loaded, wanted: try target("http://me:pw@192.168.1.8:9010/material/?topPad=59")) == .none)
        #expect(MaterialURL.reload(loaded: try target("http://nas.local/material/"), wanted: try target("http://nas.local/material/?single")) == .none)
    }

    @Test func anotherLoginOnTheSameServerLoadsWithoutTheCache() throws {
        // Primary and backup at one address with two logins, or the login edited:
        // Material must not stay signed in as the other one.
        let loaded = try target("http://me:pw@192.168.1.8:9010/material/")
        for other in ["http://you:pw@192.168.1.8:9010/material/", "http://me:other@192.168.1.8:9010/material/",
                      "http://192.168.1.8:9010/material/"] {
            #expect(MaterialURL.reload(loaded: loaded, wanted: try target(other)) == .ignoringCache)
        }
    }

    @Test func theTargetDoesNotHoldTheLoginAsText() throws {
        let text = String(describing: try target("http://someuser:s3cretpw@192.168.1.8:9010/material/"))
        #expect(!text.contains("someuser") && !text.contains("s3cretpw"))
    }
}
