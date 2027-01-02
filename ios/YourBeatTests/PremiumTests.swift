import XCTest
import StoreKit
import StoreKitTest
import SwiftUI
@testable import YourBeat

/// What is locked without a subscription, and a real purchase, expiry and refund against Apple's local test store.
@MainActor
final class PremiumTests: XCTestCase {
    func testOnlyYourOwnSongsAreLocked() {
        XCTAssertTrue(Premium.locks(isDemo: false, status: .inactive, enforced: true))
        XCTAssertFalse(Premium.locks(isDemo: true, status: .inactive, enforced: true), "demo songs are free")
        XCTAssertFalse(Premium.locks(isDemo: false, status: .active, enforced: true))
        XCTAssertFalse(Premium.locks(isDemo: false, status: .checking, enforced: true), "no lock while StoreKit is still answering")
        XCTAssertFalse(Premium.locks(isDemo: false, status: .inactive, enforced: false), "sideloaded builds can't buy")
    }

    func testThisBuildAsksForASubscription() {
        XCTAssertTrue(Premium.enforced)
    }

    private func session() throws -> SKTestSession {
        let s = try SKTestSession(configurationFileNamed: "Premium")
        s.resetToDefaultState()
        s.clearTransactions()
        s.disableDialogs = true
        return s
    }

    private func status(becomes wanted: Premium.Status) async throws -> Bool {
        for _ in 0..<20 {
            await Premium.shared.refresh()
            if Premium.shared.status == wanted { return true }
            try await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    func testBothPlansHaveTheirPriceAndAWeekFree() async throws {
        let s = try session()
        defer { s.clearTransactions() }
        let products = try await Product.products(for: Premium.productIDs)
        XCTAssertEqual(Set(products.map(\.id)), Premium.productIDs)
        for p in products {
            XCTAssertEqual(p.subscription?.subscriptionGroupID, Premium.groupID)
            XCTAssertEqual(p.subscription?.introductoryOffer?.paymentMode, .freeTrial)
            XCTAssertEqual(p.price, p.id.hasSuffix("yearly") ? Decimal(string: "24.99")! : Decimal(string: "2.99")!)
        }
    }

    func testBuyingUnlocksAndExpiringLocksAgain() async throws {
        let s = try session()
        defer { s.clearTransactions() }
        let before = try await status(becomes: .inactive)
        XCTAssertTrue(before)
        try await s.buyProduct(identifier: "app.yourbeat.premium.yearly")
        let bought = try await status(becomes: .active)
        XCTAssertTrue(bought, "a purchase opens your songs")
        try s.expireSubscription(productIdentifier: "app.yourbeat.premium.yearly")
        let ended = try await status(becomes: .inactive)
        XCTAssertTrue(ended, "an ended subscription locks them again")
    }

    func testARefundLocksAgain() async throws {
        let s = try session()
        defer { s.clearTransactions() }
        let t = try await s.buyProduct(identifier: "app.yourbeat.premium.monthly")
        let bought = try await status(becomes: .active)
        XCTAssertTrue(bought)
        try s.refundTransaction(identifier: UInt(t.id))
        let refunded = try await status(becomes: .inactive)
        XCTAssertTrue(refunded)
    }

    /// Draws the plans the way a customer sees them. The workflow keeps the picture.
    func testPlansScreenPicture() async throws {
        let s = try session()
        defer { s.clearTransactions() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let w = UIWindow(windowScene: scene)
        w.overrideUserInterfaceStyle = .dark
        w.rootViewController = UIHostingController(rootView: PremiumSheet().tint(.accentOrange))
        w.makeKeyAndVisible()
        defer { w.isHidden = true }
        try await Task.sleep(for: .seconds(8))
        let image = UIGraphicsImageRenderer(bounds: w.bounds).image { _ in w.drawHierarchy(in: w.bounds, afterScreenUpdates: true) }
        try image.pngData()?.write(to: URL(fileURLWithPath: "/tmp/yourbeat-plans.png"))
    }
}
