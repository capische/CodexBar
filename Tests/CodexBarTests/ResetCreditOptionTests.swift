import AppKit
import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

@MainActor
@Suite(.serialized)
struct ResetCreditOptionTests {
    private func makeStore(_ settings: SettingsStore) -> UsageStore {
        UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            startupBehavior: .testing,
            environmentBase: [:])
    }

    private func claudeSnapshot(expiry: Date?) -> UsageSnapshot {
        UsageSnapshot(
            primary: RateWindow(usedPercent: 10, windowMinutes: 300, resetsAt: nil, resetDescription: nil),
            secondary: nil,
            claudeResetCredits: expiry.map {
                ClaudeRateLimitResetCreditsSnapshot(expirations: [$0], updatedAt: Date())
            },
            updatedAt: Date())
    }

    @Test(arguments: ResetCreditOption.allCases)
    func `one provider can be enabled without the other and survives a restart`(option: ResetCreditOption) {
        let defaults = InMemoryUserDefaults()
        let settings = testSettingsStore(suiteName: #function, userDefaults: defaults)
        #expect(!settings.isResetCreditOptionEnabled(option, for: .codex))
        #expect(!settings.isResetCreditOptionEnabled(option, for: .claude))

        settings.setResetCreditOption(option, enabled: true, for: .codex)
        let reloaded = testSettingsStore(suiteName: #function, userDefaults: defaults)
        #expect(reloaded.isResetCreditOptionEnabled(option, for: .codex))
        #expect(!reloaded.isResetCreditOptionEnabled(option, for: .claude))
        #expect(!self.sharedSwitch(option, reloaded))

        reloaded.setResetCreditOption(option, enabled: true, for: .claude)
        #expect(self.sharedSwitch(option, reloaded))

        reloaded.setResetCreditOption(option, enabled: false, for: .codex)
        #expect(!self.sharedSwitch(option, reloaded))
        #expect(reloaded.isResetCreditOptionEnabled(option, for: .claude))
    }

    @Test
    func `the shared switches set both providers and options stay independent`() {
        let settings = testSettingsStore(suiteName: #function, userDefaults: InMemoryUserDefaults())
        settings.setResetCreditOption(.autoApply, enabled: true, for: .claude)
        #expect(!settings.isResetCreditOptionEnabled(.reminder, for: .claude))
        settings.autoApplyResetCreditsBeforeExpiryEnabled = false
        #expect(!settings.isResetCreditOptionEnabled(.autoApply, for: .claude))
        settings.autoApplyResetCreditsBeforeExpiryEnabled = true
        #expect(settings.isResetCreditOptionEnabled(.autoApply, for: .codex))
        #expect(settings.isResetCreditOptionEnabled(.autoApply, for: .claude))
        #expect(!settings.isResetCreditOptionEnabled(.autoApply, for: .grok))
    }

    @Test
    func `turning auto apply off disarms a scheduled reset at once`() throws {
        let settings = testSettingsStore(suiteName: #function, userDefaults: InMemoryUserDefaults())
        let metadata = try #require(ProviderDefaults.metadata[.claude])
        settings.setProviderEnabled(provider: .claude, metadata: metadata, enabled: true)
        let store = self.makeStore(settings)
        store.setResetCreditOption(.autoApply, enabled: true, for: .claude)
        let expiry = Date().addingTimeInterval(48 * 3600)
        store.scheduleResetCreditAutoApply(
            provider: .claude,
            snapshot: self.claudeSnapshot(expiry: expiry),
            sourceLabel: "oauth")
        #expect(store.resetCreditAutoApplyStates[.claude]?.targetExpiry == expiry)

        store.setResetCreditOption(.autoApply, enabled: false, for: .claude)
        #expect(store.resetCreditAutoApplyStates[.claude]?.targetExpiry == nil)
        #expect(store.resetCreditAutoApplyStates[.claude]?.task == nil)
    }

    @Test
    func `limits submenu appears only with saved resets and toggles one provider`() throws {
        let settings = testSettingsStore(suiteName: #function, userDefaults: InMemoryUserDefaults())
        let store = self.makeStore(settings)
        let controller = StatusItemController(
            store: store,
            settings: settings,
            account: UsageFetcher(environment: [:]).loadAccountInfo(),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: .system)
        defer { controller.releaseStatusItemsForTesting() }

        store._setSnapshotForTesting(self.claudeSnapshot(expiry: nil), provider: .claude)
        let menu = NSMenu()
        #expect(!controller.addLimitsMenuItemIfNeeded(to: menu, provider: .claude))
        #expect(menu.items.isEmpty)

        store._setSnapshotForTesting(
            self.claudeSnapshot(expiry: Date().addingTimeInterval(48 * 3600)),
            provider: .claude)
        #expect(controller.addLimitsMenuItemIfNeeded(to: menu, provider: .claude))
        let items = try #require(menu.items.first?.submenu?.items)
        #expect(items.map(\.state) == [.off, .off])

        controller.toggleResetCreditOption(items[0])
        #expect(items.map(\.state) == [.on, .off])
        #expect(settings.isResetCreditOptionEnabled(.autoApply, for: .claude))
        #expect(!settings.isResetCreditOptionEnabled(.autoApply, for: .codex))
        #expect(!settings.isResetCreditOptionEnabled(.reminder, for: .claude))
    }

    private func sharedSwitch(_ option: ResetCreditOption, _ settings: SettingsStore) -> Bool {
        switch option {
        case .autoApply: settings.autoApplyResetCreditsBeforeExpiryEnabled
        case .reminder: settings.codexResetCreditExpiryNotificationsEnabled
        }
    }
}
