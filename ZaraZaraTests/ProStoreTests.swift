import StoreKitTest
import XCTest

@testable import ZaraZara

@MainActor
final class ProStoreTests: XCTestCase {
  private func makeDefaults() throws -> UserDefaults {
    let name = "ProStoreTests-\(UUID().uuidString)"
    addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
    return try XCTUnwrap(UserDefaults(suiteName: name))
  }

  func testOnlyTheProAlgorithmsShowThePaywall() throws {
    let locked = DenoiseAlgorithm.allCases.filter { algorithm in
      let store = ProStore()
      XCTAssertEqual(store.unlock(algorithm), !store.isPaywallShown)
      return store.isPaywallShown
    }
    XCTAssertEqual(locked, [.drunet, .yond, .nonlocal])
  }

  func testFreeExportsRunOutAndReturnTheNextDay() throws {
    let defaults = try makeDefaults()
    let store = ProStore(defaults: defaults)
    let today = Date(timeIntervalSince1970: 1_800_000_000)
    for _ in 0..<ProStore.freeExportsPerDay {
      XCTAssertTrue(store.unlockExport(on: today))
      store.recordExport(on: today)
    }
    XCTAssertFalse(store.isPaywallShown)
    XCTAssertFalse(store.unlockExport(on: today))
    XCTAssertTrue(store.isPaywallShown)

    let relaunched = ProStore(defaults: defaults)
    XCTAssertEqual(relaunched.freeExportsLeft(on: today), 0)
    let tomorrow = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: today))
    XCTAssertTrue(relaunched.unlockExport(on: tomorrow))
    relaunched.recordExport(on: tomorrow)
    XCTAssertEqual(
      relaunched.freeExportsLeft(on: tomorrow), ProStore.freeExportsPerDay - 1)
  }

  // StoreKit gives macOS test hosts without a team's signature no products.
  #if os(iOS)
    private func makeSession() throws -> SKTestSession {
      let url = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../ZaraZara.storekit").standardizedFileURL
      let session = try SKTestSession(contentsOf: url)
      session.resetToDefaultState()
      session.disableDialogs = true
      session.clearTransactions()
      addTeardownBlock { session.clearTransactions() }
      return session
    }

    /// `make test` runs this alone first: see the makefile.
    func testStoreKitConfigurationCanBeRegistered() throws {
      _ = try makeSession()
    }

    private func wait(
      for store: ProStore, toBePro isPro: Bool, refreshing: Bool
    ) async throws {
      for _ in 0..<150 where store.isPro != isPro {
        try await Task.sleep(for: .milliseconds(100))
        if refreshing { await store.refresh() }
      }
      XCTAssertEqual(store.isPro, isPro)
    }

    func testSubscribingUnlocksProUntilARefund() async throws {
      let session = try makeSession()
      let products = try await Product.products(for: ProStore.productIDs)
      XCTAssertEqual(Set(products.map(\.id)), Set(ProStore.productIDs))
      XCTAssertTrue(products.allSatisfy { $0.subscription?.introductoryOffer != nil })

      let store = ProStore(defaults: try makeDefaults())
      await store.refresh()
      XCTAssertFalse(store.unlockBatch())
      XCTAssertTrue(store.isPaywallShown)

      let observation = Task { await store.observeTransactions() }
      defer { observation.cancel() }
      let transaction = try await session.buyProduct(identifier: ProStore.productIDs[0])
      try await wait(for: store, toBePro: true, refreshing: false)
      XCTAssertFalse(store.isPaywallShown)
      XCTAssertTrue(store.unlock(.yond))
      store.recordExport()
      XCTAssertEqual(store.freeExportsLeft(), ProStore.freeExportsPerDay)

      try session.refundTransaction(identifier: UInt(transaction.id))
      try await wait(for: store, toBePro: false, refreshing: true)
      XCTAssertFalse(store.unlock(.yond))
    }

    func testProEndsWhenTheSubscriptionRunsOut() async throws {
      let session = try makeSession()
      let store = ProStore(defaults: try makeDefaults())
      try await session.buyProduct(identifier: ProStore.productIDs[1])
      // As when the app becomes active; running out is not announced.
      try await wait(for: store, toBePro: true, refreshing: true)
      // Instead of a short period, which a slow machine may miss entirely.
      try session.expireSubscription(productIdentifier: ProStore.productIDs[1])
      try await wait(for: store, toBePro: false, refreshing: true)
    }
  #endif
}
