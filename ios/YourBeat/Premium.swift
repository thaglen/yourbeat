import SwiftUI
import StoreKit

/// YourBeat Premium: one subscription, paid monthly or yearly, with a free trial set up in App Store Connect.
///
/// The demo songs are always free. Your own songs can be imported, listened to, renamed and deleted without it;
/// splitting them and practicing with them needs the trial or a subscription. Nothing is removed when a
/// subscription ends: songs, stems and scores stay on the device and open again with the next one.
@MainActor
final class Premium: ObservableObject {
    static let shared = Premium()

    nonisolated static let groupID = "22801029"
    nonisolated static let productIDs: Set<String> = ["app.yourbeat.premium.monthly", "app.yourbeat.premium.yearly"]
    static let termsURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    static let privacyURL = URL(string: "https://stubborngoat.dev/yourbeat/privacy")!

    enum Status { case checking, active, inactive }
    @Published private(set) var status = Status.checking
    private var updates: Task<Void, Never>?

    /// Sideloaded test builds can't buy anything, so the workflow that makes them sets SIDELOAD and they stay open.
    /// Every other build asks for a subscription, so a release that forgets a setting is locked, not given away.
    nonisolated static var enforced: Bool {
        #if SIDELOAD
        return false
        #else
        return !DemoSeed.enabled   // the screenshots build draws its own sample songs
        #endif
    }

    nonisolated static func locks(isDemo: Bool, status: Status, enforced: Bool) -> Bool {
        enforced && !isDemo && status == .inactive
    }

    func locks(_ song: Song) -> Bool {
        Premium.locks(isDemo: song.isBundledDemo, status: status, enforced: Premium.enforced)
    }

    /// Follows renewals, refunds and purchases made on another device for as long as the app runs.
    func start() {
        guard updates == nil else { return }
        updates = Task { [weak self] in
            for await result in StoreKit.Transaction.updates {
                if case .verified(let t) = result { await t.finish() }
                await self?.refresh()
            }
        }
        Task { await refresh() }
    }

    /// Asks StoreKit what is paid for now. It answers from the device, so this works offline too.
    func refresh() async {
        var active = false
        for await result in StoreKit.Transaction.currentEntitlements {
            if case .verified(let t) = result, Premium.productIDs.contains(t.productID), t.revocationDate == nil { active = true }
        }
        let new: Status = active ? .active : .inactive
        if new != status { status = new }
    }

    /// For someone who already paid and doesn't see it, such as after changing phones.
    func restore() async throws {
        try await AppStore.sync()
        await refresh()
    }
}

/// The plans. Apple's own store view fills in the prices, the trial wording and the buttons, so they always match
/// what App Store Connect has and what this person can still get.
struct PremiumSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SubscriptionStoreView(groupID: Premium.groupID) {
                VStack(spacing: 16) {
                    Wordmark(size: 34)
                    Text("Practice with any song you own").font(.title2.bold()).multilineTextAlignment(.center)
                    VStack(alignment: .leading, spacing: 10) {
                        point("wand.and.stars", 0xff7a45, "Split as many songs as you like into 6 parts")
                        point("slider.vertical.3", 0xff6b9a, "Mute your part, slow it down and loop it")
                        point("music.quarternote.3", 0x54a0ff, "Tab and sheet music for guitar, bass and drums")
                        point("trophy.fill", 0x1dd1a1, "Game mode scores and karaoke lyrics")
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            .storeButton(.visible, for: .restorePurchases, .policies)
            .subscriptionStorePolicyDestination(url: Premium.termsURL, for: .termsOfService)
            .subscriptionStorePolicyDestination(url: Premium.privacyURL, for: .privacyPolicy)
            .onInAppPurchaseCompletion { _, result in
                guard case .success(.success(let verification)) = result else { return }   // cancelled, waiting for approval, or failed
                if case .verified(let t) = verification { await t.finish() }
                await Premium.shared.refresh()
                if Premium.shared.status == .active { dismiss() }
            }
            .background(StageBackground())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
    }

    private func point(_ icon: String, _ color: UInt32, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon).foregroundStyle(Color(hex: color)).frame(width: 24)
            Text(text).font(.subheadline)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Shown on a song of your own in place of the split button and practice tools.
struct PremiumCard: View {
    let song: Song
    @State private var showPlans = false

    var body: some View {
        Card(title: "YourBeat Premium") {
            Text(song.separated
                 ? "This song and everything you saved with it are still here. Subscribe to practice with it again."
                 : "Split this song into 6 parts and practice with it. The demo songs are free to try first.")
                .font(.footnote).foregroundStyle(.secondary)
            Button { showPlans = true } label: {
                Label("See plans", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .sheet(isPresented: $showPlans) { PremiumSheet() }
    }
}

struct PremiumSection: View {
    @ObservedObject private var premium = Premium.shared
    @State private var showPlans = false
    @State private var manage = false
    @State private var restoring = false
    @State private var message: String?

    var body: some View {
        if Premium.enforced {
            Section {
                if premium.status == .active {
                    LabeledContent("Status", value: "Active")
                    Button("Manage subscription") { manage = true }
                } else {
                    Button("See plans") { showPlans = true }
                    Button(restoring ? "Checking…" : "Restore purchases") { restore() }.disabled(restoring)
                }
            } header: { Text("YourBeat Premium") } footer: {
                Text("The demo songs are free. Splitting and practicing with your own songs needs YourBeat Premium. Your songs stay on this device if you stop.")
            }
            .sheet(isPresented: $showPlans) { PremiumSheet() }
            .manageSubscriptionsSheet(isPresented: $manage, subscriptionGroupID: Premium.groupID)
            .alert("YourBeat Premium", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(message ?? "") }
        }
    }

    private func restore() {
        restoring = true
        Task {
            do {
                try await premium.restore()
                message = premium.status == .active ? "Your subscription is active." : "No active subscription was found for this Apple Account."
            } catch StoreKitError.userCancelled {
            } catch { message = "The App Store couldn't be reached. Try again later." }
            restoring = false
        }
    }
}
