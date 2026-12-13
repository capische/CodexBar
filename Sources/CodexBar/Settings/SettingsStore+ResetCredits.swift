import CodexBarCore
import Foundation
import SwiftUI

/// What CodexBar may do about a saved limit reset that is about to expire. Both are opt-in, per provider.
enum ResetCreditOption: String, CaseIterable {
    case autoApply
    case reminder

    var title: String {
        switch self {
        case .autoApply: L("limits_auto_reset_title")
        case .reminder: L("limits_reminder_title")
        }
    }

    var subtitle: String {
        switch self {
        case .autoApply: L("auto_apply_reset_credits_subtitle")
        case .reminder: L("codex_reset_credit_expiry_notifications_subtitle")
        }
    }
}

extension SettingsStore {
    /// Provider-specific by design: only Codex and Claude have saved resets CodexBar can act on.
    static let resetCreditProviders: [UsageProvider] = [.codex, .claude]

    func isResetCreditOptionEnabled(_ option: ResetCreditOption, for provider: UsageProvider) -> Bool {
        guard Self.resetCreditProviders.contains(provider) else { return false }
        return switch option {
        case .autoApply:
            self.defaultsState.resetCreditAutoApplyByProvider[provider.rawValue]
                ?? self.autoApplyResetCreditsBeforeExpiryEnabled
        case .reminder:
            self.defaultsState.resetCreditRemindersByProvider[provider.rawValue]
                ?? self.codexResetCreditExpiryNotificationsEnabled
        }
    }

    /// The shared switch in Notifications stays on only while every provider is on, so per-provider choices are
    /// stored only while the providers differ.
    func setResetCreditOption(_ option: ResetCreditOption, enabled: Bool, for provider: UsageProvider) {
        guard Self.resetCreditProviders.contains(provider) else { return }
        var choices = Dictionary(uniqueKeysWithValues: Self.resetCreditProviders.map {
            ($0.rawValue, self.isResetCreditOptionEnabled(option, for: $0))
        })
        choices[provider.rawValue] = enabled
        let allEnabled = choices.values.allSatisfy(\.self)
        let differ = Set(choices.values).count > 1
        switch option {
        case .autoApply:
            self.autoApplyResetCreditsBeforeExpiryEnabled = allEnabled
            if differ { self.setResetCreditAutoApplyByProvider(choices) }
        case .reminder:
            self.codexResetCreditExpiryNotificationsEnabled = allEnabled
            if differ { self.setResetCreditRemindersByProvider(choices) }
        }
    }

    func setResetCreditAutoApplyByProvider(_ choices: [String: Bool]) {
        guard choices != self.defaultsState.resetCreditAutoApplyByProvider else { return }
        self.setDefault(\.resetCreditAutoApplyByProvider, choices, key: "resetCreditAutoApplyByProvider")
    }

    func setResetCreditRemindersByProvider(_ choices: [String: Bool]) {
        guard choices != self.defaultsState.resetCreditRemindersByProvider else { return }
        self.setDefault(\.resetCreditRemindersByProvider, choices, key: "resetCreditRemindersByProvider")
    }
}

extension ProviderSettingsContext {
    @MainActor
    func resetCreditToggles() -> [ProviderSettingsToggleDescriptor] {
        ResetCreditOption.allCases.map { option in
            ProviderSettingsToggleDescriptor(
                id: "\(self.provider.rawValue)-reset-credit-\(option.rawValue)",
                title: option.title,
                subtitle: option.subtitle,
                binding: Binding(
                    get: { self.settings.isResetCreditOptionEnabled(option, for: self.provider) },
                    set: { self.store.setResetCreditOption(option, enabled: $0, for: self.provider) }),
                statusText: nil,
                actions: [],
                isVisible: nil,
                onChange: nil,
                onAppDidBecomeActive: nil,
                onAppearWhenEnabled: nil)
        }
    }
}
