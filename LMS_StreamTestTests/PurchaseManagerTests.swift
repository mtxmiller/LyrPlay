import XCTest
import StoreKit
import StoreKitTest
@testable import LMS_StreamTest

/// The Icon Pack against Apple's local test store (Products.storekit).
@MainActor
final class PurchaseManagerTests: XCTestCase {

    private var store: SKTestSession!
    private let manager = PurchaseManager.shared

    override func setUp() async throws {
        let config = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Products.storekit")
        store = try SKTestSession(contentsOf: config)
        store.resetToDefaultState()
        store.clearTransactions()
        store.disableDialogs = true
        manager.resetPurchases()   // Debug builds own the pack from launch
    }

    override func tearDown() async throws {
        store.clearTransactions()
        manager.resetPurchases()
        manager.simulatePurchase(.iconPack)
    }

    func testBuyingLoadsTheProductAgainAndSaysWhyWhenItCannot() async throws {
        guard #available(iOS 17.0, *) else { return }
        try XCTSkipIf(manager.iconPackProduct != nil, "the product is already loaded in this process")
        try await store.setSimulatedError(.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: .loadProducts)
        let offline = await manager.purchase(.iconPack)
        XCTAssertFalse(offline)
        XCTAssertNotNil(manager.purchaseError, "the button did nothing")

        try await store.setSimulatedError(nil, forAPI: .loadProducts)
        let online = await manager.purchase(.iconPack)
        XCTAssertTrue(online)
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
