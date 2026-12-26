import XCTest
import StoreKit
import StoreKitTest
@testable import LMS_StreamTest

/// The Icon Pack against Apple's local test store (Products.storekit).
@MainActor
final class PurchaseManagerTests: XCTestCase {

    private var store: SKTestSession!
    private let manager = PurchaseManager.shared

    private let config = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Products.storekit")

    override func setUp() async throws {
        try open(config)
        store.clearTransactions()
        manager.resetPurchases()   // Debug builds own the pack from launch
    }

    private func open(_ url: URL) throws {
        store = try SKTestSession(contentsOf: url)
        store.resetToDefaultState()
        store.disableDialogs = true
    }

    override func tearDown() async throws {
        store.clearTransactions()
        manager.resetPurchases()
        manager.simulatePurchase(.iconPack)
    }

    func testBuyingLoadsTheProductAgainAndSaysWhyWhenItCannot() async throws {
        // A store without products: what a failed first load leaves behind.
        var empty = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
        empty["products"] = []
        let emptyConfig = FileManager.default.temporaryDirectory.appendingPathComponent("Empty.storekit")
        try JSONSerialization.data(withJSONObject: empty).write(to: emptyConfig)
        defer { try? FileManager.default.removeItem(at: emptyConfig) }
        try open(emptyConfig)
        await manager.loadProducts()
        XCTAssertNil(manager.iconPackProduct, "precondition: no product")

        let unavailable = await manager.purchase(.iconPack)
        XCTAssertFalse(unavailable)
        XCTAssertNotNil(manager.purchaseError, "the button did nothing")

        try open(config)
        let bought = await manager.purchase(.iconPack)
        XCTAssertTrue(bought)
        XCTAssertTrue(manager.hasIconPack)
    }

    func testRestoreSaysWhatHappened() async throws {
        guard #available(iOS 17.0, *) else { return }
        try await store.setSimulatedError(.generic(.userCancelled), forAPI: .appStoreSync)
        let cancelled = await manager.restorePurchases()
        guard case .cancelled = cancelled else { return XCTFail("\(cancelled)") }

        try await store.setSimulatedError(.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: .appStoreSync)
        let failed = await manager.restorePurchases()
        guard case .failed = failed else { return XCTFail("\(failed)") }

        try await store.setSimulatedError(nil, forAPI: .appStoreSync)
        let nothing = await manager.restorePurchases()
        guard case .nothingToRestore = nothing else { return XCTFail("\(nothing)") }

        try await store.buyProduct(identifier: PurchaseManager.ProductID.iconPack.rawValue)
        let restored = await manager.restorePurchases()
        guard case .restored = restored else { return XCTFail("\(restored)") }
    }
}
