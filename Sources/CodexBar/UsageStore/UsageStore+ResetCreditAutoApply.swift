import CodexBarCore
import Foundation

/// Credentials scope captured from the ambient Codex refresh, so an auto-apply redeems for the same account
/// whose inventory scheduled it.
struct CodexResetCreditAutoApplyContext: Sendable, Equatable {
    let env: [String: String]
    let workspaceAccountID: String?
}

struct ResetCreditAutoApplyState {
    var fireDate: Date?
    var targetExpiry: Date?
    var task: Task<Void, Never>?
    /// Expiries already handled (applied, reminded, or failed), so a refresh never repeats an attempt.
    var handledExpiries: Set<Date> = []
}

enum ResetCreditAutoApplyPlanner {
    /// How long before a reset credit expires CodexBar applies it (Codex) or sends a last call (Claude).
    static let leadTime: TimeInterval = 10 * 60
    /// Extra window accepted by the redeem call to absorb timer and clock jitter.
    static let redeemSlack: TimeInterval = 2 * 60
    static let maximumHandledExpiries = 64

    /// The soonest still-valid expiry that has not been handled yet, and when to act on it.
    static func plan(
        expirations: [Date],
        handledExpiries: Set<Date>,
        now: Date) -> (expiry: Date, fireDate: Date)?
    {
        guard let expiry = expirations
            .filter({ $0 > now && !handledExpiries.contains($0) })
            .min()
        else { return nil }
        return (expiry, max(now, expiry.addingTimeInterval(-self.leadTime)))
    }
}

extension UsageStore {
    typealias CodexResetCreditRedeemer = @Sendable (CodexResetCreditAutoApplyContext) async throws -> Date?

    /// Arms (or re-arms) a timer that fires `leadTime` before the soonest reset credit expires.
    /// Codex credits are redeemed; Claude has no redeem API, so it gets a last-call notification instead.
    func scheduleResetCreditAutoApply(provider: UsageProvider, snapshot: UsageSnapshot, now: Date = Date()) {
        guard provider == .codex || provider == .claude else { return }
        var state = self.resetCreditAutoApplyStates[provider] ?? ResetCreditAutoApplyState()
        let expirations: [Date] = switch provider {
        case .codex: snapshot.codexResetCredits?.availableCredits(at: now).compactMap(\.expiresAt) ?? []
        case .claude: snapshot.claudeResetCredits?.availableExpirations(at: now).compactMap(\.self) ?? []
        default: []
        }
        let enabled = self.settings.autoApplyResetCreditsBeforeExpiryEnabled && self.isEnabled(provider)
        guard enabled,
              provider != .codex || self.codexResetCreditAutoApplyContext != nil,
              let plan = ResetCreditAutoApplyPlanner.plan(
                  expirations: expirations,
                  handledExpiries: state.handledExpiries,
                  now: now)
        else {
            state.task?.cancel()
            state.task = nil
            state.fireDate = nil
            state.targetExpiry = nil
            self.resetCreditAutoApplyStates[provider] = state
            return
        }
        if state.task != nil, state.fireDate == plan.fireDate, state.targetExpiry == plan.expiry { return }

        state.task?.cancel()
        state.fireDate = plan.fireDate
        state.targetExpiry = plan.expiry
        let delay = plan.fireDate.timeIntervalSince(now)
        state.task = Task { @MainActor [weak self] in
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            await self.performResetCreditAutoApply(provider: provider, expiry: plan.expiry)
        }
        self.resetCreditAutoApplyStates[provider] = state
    }

    private func performResetCreditAutoApply(provider: UsageProvider, expiry: Date) async {
        var state = self.resetCreditAutoApplyStates[provider] ?? ResetCreditAutoApplyState()
        state.task = nil
        state.fireDate = nil
        state.targetExpiry = nil
        state.handledExpiries.insert(expiry)
        if state.handledExpiries.count > ResetCreditAutoApplyPlanner.maximumHandledExpiries,
           let oldest = state.handledExpiries.min()
        {
            state.handledExpiries.remove(oldest)
        }
        self.resetCreditAutoApplyStates[provider] = state
        guard self.settings.autoApplyResetCreditsBeforeExpiryEnabled, self.isEnabled(provider), expiry > Date()
        else { return }

        switch provider {
        case .codex:
            await self.applyCodexResetCredit()
        case .claude:
            AppNotifications.shared.post(
                idPrefix: "claude-reset-credit-last-call",
                title: L("claude_reset_credit_last_call_title"),
                body: L("claude_reset_credit_last_call_body"),
                provider: .claude,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.settings.autoApplyResetCreditsBeforeExpiryEnabled && self.isEnabled(.claude)
                })
        default:
            break
        }
    }

    private func applyCodexResetCredit() async {
        guard let context = self.codexResetCreditAutoApplyContext else { return }
        let redeemer = self._test_codexResetCreditRedeemerOverride ?? { context in
            try await Self.redeemExpiringCodexResetCredit(context: context)
        }
        do {
            guard try await redeemer(context) != nil else { return }
            AppNotifications.shared.post(
                idPrefix: "codex-reset-credit-auto-applied",
                title: L("auto_apply_reset_credit_applied_title"),
                body: L("auto_apply_reset_credit_applied_body"),
                provider: .codex)
            await self.refreshProvider(.codex, coalesceIfRefreshing: true)
        } catch is CancellationError {
            return
        } catch {
            AppNotifications.shared.post(
                idPrefix: "codex-reset-credit-auto-apply-failed",
                title: L("auto_apply_reset_credit_failed_title"),
                body: L("auto_apply_reset_credit_failed_body"),
                provider: .codex)
        }
    }

    nonisolated static func redeemExpiringCodexResetCredit(context: CodexResetCreditAutoApplyContext) async throws
        -> Date?
    {
        try Task.checkCancellation()
        let credentials = try CodexOAuthCredentialsStore.loadOAuthTokens(env: context.env)
        // The usage strategy owns token refreshes; a stale token is reported instead of renewed here.
        guard !credentials.needsRefresh else { throw CodexOAuthFetchError.unauthorized }
        return try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
            accessToken: credentials.accessToken,
            accountId: context.workspaceAccountID ?? credentials.accountId,
            leadTime: ResetCreditAutoApplyPlanner.leadTime + ResetCreditAutoApplyPlanner.redeemSlack,
            env: context.env)
    }
}
