import Testing
@testable import LMS_StreamTest

/// bd 92bz.35: a plain gray screen between the loading screen and Material.
struct MaterialFirstRenderTests {

    @Test func theLoadingScreenStaysWhileMaterialIsStillCloaked() {
        #expect(MaterialFirstRender.decide(state: .cloaked, elapsed: 0) == .keepLoadingScreen)
        #expect(MaterialFirstRender.decide(state: .cloaked, elapsed: 5) == .keepLoadingScreen)
    }

    @Test func thePageShowsOnceMaterialHasRendered() {
        #expect(MaterialFirstRender.decide(state: .rendered, elapsed: 0.1) == .showPage)
    }

    @Test func aPageThatIsNotMaterialShowsAtOnce() {
        #expect(MaterialFirstRender.decide(state: .other, elapsed: 0) == .showPage)
    }

    @Test func aPageStillBeingParsedIsNotJudgedYet() {
        #expect(MaterialFirstRender.decide(state: .parsing, elapsed: 0.2) == .keepLoadingScreen)
    }

    @Test func aProbeThatCannotBeReadKeepsWaiting() {
        #expect(MaterialFirstRender.decide(state: nil, elapsed: 1) == .keepLoadingScreen)
    }

    @Test func theWaitIsBounded() {
        let cap = MaterialFirstRender.maxWait
        #expect(MaterialFirstRender.decide(state: .cloaked, elapsed: cap) == .showPage)
        #expect(MaterialFirstRender.decide(state: .parsing, elapsed: cap) == .showPage)
        #expect(MaterialFirstRender.decide(state: nil, elapsed: cap + 1) == .showPage)
        #expect(MaterialFirstRender.decide(state: .cloaked, elapsed: cap - 0.1) == .keepLoadingScreen)
    }

    @Test func theProbeAnswersParseAsStates() {
        for answer in ["cloaked", "rendered", "parsing", "other"] {
            #expect(MaterialFirstRender.PageState(rawValue: answer) != nil)
            #expect(MaterialFirstRender.probeScript.contains("'\(answer)'"))
        }
        #expect(MaterialFirstRender.PageState(rawValue: "") == nil)
    }
}
