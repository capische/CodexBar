import CodexBarCore
import Foundation

extension UsageStore {
    func applyClaudeResetCredit(
        expiry: Date,
        retryDelays: [Duration] = ResetCreditAutoApplyPlanner.retryDelays) async
    {
        let minutes = Int(self.resetCreditAutoApplyLeadTime(for: .claude) / 60)
        let outcome = await self.claimClaudeReset(expiry: expiry, retryDelays: retryDelays)
        guard outcome == .reset else {
            // Nothing was confirmed as used, so the user gets the remaining minutes to do it by hand.
            AppNotifications.shared.post(
                idPrefix: "claude-reset-credit-last-call",
                title: L("claude_reset_credit_last_call_title"),
                body: String(
                    format: L(outcome == .needsLimit
                        ? "claude_reset_credit_needs_limit_body"
                        : "claude_reset_credit_last_call_body"),
                    minutes),
                provider: .claude,
                isCurrent: { [weak self] in self?.isResetCreditAutoApplyEnabled(.claude) ?? false })
            return
        }
        AppNotifications.shared.post(
            idPrefix: "claude-reset-credit-auto-applied",
            title: L("claude_reset_credit_applied_title"),
            body: L("auto_apply_reset_credit_applied_body"),
            provider: .claude)
        await ProviderInteractionContext.$current.withValue(.background) {
            await self.refreshProvider(.claude, coalesceIfRefreshing: true)
        }
    }

    /// Retries only while the answer is unknown. One claim object spans the retries, so a reset that a lost answer
    /// already spent is recognized from the inventory instead of being claimed twice.
    func claimClaudeReset(expiry: Date, retryDelays: [Duration]) async -> ClaudeLimitResetClaimOutcome? {
        guard let source = self.resetCreditAutoApplyStates[.claude]?.claudeClaimSource,
              let context = self.claudeResetCreditAutoApplyContext
        else { return nil }
        let pass = self._test_claudeResetClaimPassOverride ?? { claim in
            await claim.pass {
                // Nobody may be present: never prompt.
                await ProviderInteractionContext.$current.withValue(.background) {
                    _ = await ProviderDescriptorRegistry.descriptor(for: .claude).fetchOutcome(context: context)
                }
            }
        }
        let claim = ClaudeLimitResetClaim(expiry: expiry, source: source)
        var outcome: ClaudeLimitResetClaimOutcome?
        for delay in [.zero] + retryDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            // Turning the setting or Claude off stops the retries.
            guard self.isResetCreditAutoApplyEnabled(.claude), expiry > Date() else { return outcome }
            outcome = await pass(claim)
            guard outcome == nil || outcome == .unconfirmed else { return outcome }
        }
        return outcome
    }
}
