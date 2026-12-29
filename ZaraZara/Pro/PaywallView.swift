import StoreKit
import SwiftUI

/// Offers the subscription. StoreKit shows the localized prices, the free
/// trial, and the policy links entered in App Store Connect.
struct PaywallView: View {
  var body: some View {
    SubscriptionStoreView(productIDs: ProStore.productIDs) {
      VStack(spacing: 16) {
        Text(verbatim: "ZaraZara Pro")
          .font(.largeTitle.bold())
        VStack(alignment: .leading, spacing: 12) {
          Label("AI noise reduction for RAW files", systemImage: "camera.aperture")
          Label("DRUNet for JPEG, PNG and TIFF", systemImage: "wand.and.stars")
          Label("Denoise all photos at once", systemImage: "square.stack")
          Label("Unlimited exports", systemImage: "square.and.arrow.up")
        }
      }
      .padding()
    }
    .storeButton(.visible, for: .restorePurchases, .policies)
    #if os(macOS)
      .frame(width: 480, height: 620)
    #endif
  }
}
