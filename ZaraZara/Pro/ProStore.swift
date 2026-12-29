import Foundation
import Observation
import StoreKit

extension DenoiseAlgorithm {
  /// Whether denoising with it takes a subscription.
  var isPro: Bool { self == .drunet || needsRAW }
}

/// Knows whether the user has subscribed and what works without it.
@MainActor
@Observable
final class ProStore {
  nonisolated static let productIDs = [
    "com.tomokiota.zarazara.pro.yearly",
    "com.tomokiota.zarazara.pro.monthly",
  ]
  nonisolated static let freeExportsPerDay = 3
  private static let exportDayKey = "FreeExportDay"
  private static let exportCountKey = "FreeExportCount"

  private(set) var isPro = false
  var isPaywallShown = false
  private var exportDay: Date
  private var exportCount: Int
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    exportDay = defaults.object(forKey: Self.exportDayKey) as? Date ?? .distantPast
    exportCount = defaults.integer(forKey: Self.exportCountKey)
  }

  // MARK: Subscription

  /// Follows purchases, renewals and refunds until the task is cancelled.
  /// Purchases made in ``PaywallView`` arrive here too.
  func observeTransactions() async {
    await refresh()
    for await update in Transaction.updates {
      guard case .verified(let transaction) = update else { continue }
      await refresh()
      await transaction.finish()
    }
  }

  /// StoreKit does not announce that a subscription ran out, so this also has
  /// to be called when the app becomes active.
  func refresh() async {
    var isEntitled = false
    for await entitlement in Transaction.currentEntitlements {
      if case .verified(let transaction) = entitlement,
        Self.productIDs.contains(transaction.productID)
      {
        isEntitled = true
      }
    }
    isPro = isEntitled
    if isEntitled { isPaywallShown = false }
  }

  // MARK: Limits

  /// Shows the paywall and returns `false` if this takes a subscription.
  func unlock(_ algorithm: DenoiseAlgorithm) -> Bool {
    unlock(isFree: !algorithm.isPro)
  }

  func unlockBatch() -> Bool { unlock(isFree: false) }

  func unlockExport(on date: Date = .now) -> Bool {
    unlock(isFree: freeExportsLeft(on: date) > 0)
  }

  func freeExportsLeft(on date: Date = .now) -> Int {
    guard Calendar.current.isDate(exportDay, inSameDayAs: date) else {
      return Self.freeExportsPerDay
    }
    return max(0, Self.freeExportsPerDay - exportCount)
  }

  /// Counts a file that was made for export.
  func recordExport(on date: Date = .now) {
    guard !isPro else { return }
    exportCount = Self.freeExportsPerDay - freeExportsLeft(on: date) + 1
    exportDay = date
    defaults.set(exportDay, forKey: Self.exportDayKey)
    defaults.set(exportCount, forKey: Self.exportCountKey)
  }

  private func unlock(isFree: Bool) -> Bool {
    if isPro || isFree { return true }
    isPaywallShown = true
    return false
  }
}
