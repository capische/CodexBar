import CodexBarCore
import Foundation

/// Credentials scope captured from the ambient Codex refresh, so an auto-apply redeems for the same account
/// whose inventory scheduled it.
struct CodexResetCreditAutoApplyContext: Sendable, Equatable {
    @ProcessEnvironment var env: [String: String]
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
    /// Waits for a usable connection and login before and during a redemption, e.g. Wi-Fi rejoining after a wake.
    static let retryDelays: [Duration] = [.seconds(20), .seconds(60)]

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
    typealias CodexResetCreditRedeemer = @Sendable (CodexResetCreditAutoApplyContext) async throws
        -> CodexRateLimitResetCreditRedemption?

    /// Remembers whose credentials the ambient Codex refresh uses. Token-account refreshes never arm auto-apply.
    func captureResetCreditAutoApplyContext(
        provider: UsageProvider,
        tokenAccount: ProviderTokenAccount?,
        fetchContext: ProviderFetchContext)
    {
        // Provider-specific by design: only Codex exposes a reset credit redemption that needs this scope.
        guard provider == .codex, tokenAccount == nil else { return }
        self.codexResetCreditAutoApplyContext = CodexResetCreditAutoApplyContext(
            env: fetchContext.env,
            workspaceAccountID: fetchContext.codexWorkspaceID)
    }

    /// Arms (or re-arms) a timer that fires `leadTime` before the soonest reset credit expires.
    /// Codex credits are redeemed; Claude has no redeem API, so it gets a last-call notification instead.
    func scheduleResetCreditAutoApply(provider: UsageProvider, snapshot: UsageSnapshot, now: Date = Date()) {
        // Provider-specific by design: only Codex and Claude report saved reset credits, each in its own snapshot.
        guard provider == .codex || provider == .claude else { return }
        var state = self.resetCreditAutoApplyStates[provider] ?? ResetCreditAutoApplyState()
        let expirations: [Date] = switch provider {
        case .codex: snapshot.codexResetCredits?.availableCredits(at: now).compactMap(\.expiresAt) ?? []
        case .claude: snapshot.claudeResetCredits?.availableExpirations(at: now).compactMap(\.self) ?? []
        default: []
        }
        let enabled = self.isResetCreditAutoApplyEnabled(provider)
        // A refresh that could not read the Codex inventory says nothing about the credit, so stay armed.
        if enabled, provider == .codex, snapshot.codexResetCredits == nil, state.task != nil { return }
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
            if provider == .codex { self.resetCreditWakeCoordinator.update(expiry: nil) }
            return
        }
        // Only Codex redeems by itself, so only Codex has a reason to keep or bring the Mac awake.
        if provider == .codex { self.resetCreditWakeCoordinator.update(expiry: plan.expiry) }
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
        // Provider-specific by design: Codex can be redeemed here, while Claude only supports a reminder.
        if provider == .codex { self.resetCreditWakeCoordinator.update(expiry: nil) }
        guard self.isResetCreditAutoApplyEnabled(provider), expiry > Date() else { return }

        switch provider {
        case .codex:
            // The coordinator let go above; hold the Mac awake for the attempt itself.
            let assertion = AgentSessionPowerAssertion.resetCredit.acquire()
            defer { assertion.map(AgentSessionPowerAssertion.resetCredit.release) }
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

    private func isResetCreditAutoApplyEnabled(_ provider: UsageProvider) -> Bool {
        self.settings.autoApplyResetCreditsBeforeExpiryEnabled && self.isEnabled(provider)
    }

    func makeResetCreditWakeCoordinator() -> ResetCreditWakeCoordinator {
        // Provider-specific by design: waking the Mac only helps Codex, the one provider redeemed automatically.
        let isEnabled: @MainActor () -> Bool = { [weak self] in self?.isResetCreditAutoApplyEnabled(.codex) ?? false }
        return ResetCreditWakeCoordinator(dependencies: .init(
            userDefaults: self.settings.userDefaults,
            powerAssertion: .resetCredit,
            scheduleWake: { wakeDate in
                try await SystemWakeScheduler.schedule(wakeDate: wakeDate, prompt: L("reset_wake_admin_prompt"))
            },
            postOffer: { plan, wakeFailed in
                AppNotifications.shared.postResetWakeOffer(plan: plan, wakeFailed: wakeFailed, isCurrent: isEnabled)
            },
            isEnabled: isEnabled))
    }

    private func applyCodexResetCredit() async {
        // Provider-specific by design: this redeems a Codex credit with the ambient Codex login.
        await self.refreshCodexLoginForRedemption()
        guard let context = self.codexResetCreditAutoApplyContext else { return }
        let redeemer = self._test_codexResetCreditRedeemerOverride ?? { context in
            try await Self.redeemExpiringCodexResetCredit(context: context)
        }
        do {
            // Every other outcome leaves nothing for the user to act on, so only a real reset is announced.
            guard try await redeemer(context) == .reset else { return }
            AppNotifications.shared.post(
                idPrefix: "codex-reset-credit-auto-applied",
                title: L("auto_apply_reset_credit_applied_title"),
                body: L("auto_apply_reset_credit_applied_body"),
                provider: .codex)
            await ProviderInteractionContext.$current.withValue(.background) {
                await self.refreshProvider(.codex, coalesceIfRefreshing: true)
            }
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

    /// The redemption never renews an access token itself. A usage refresh does, through the Codex CLI fallback, so
    /// give it a few chances when the token expired while the Mac slept. Nobody may be present: never prompt.
    private func refreshCodexLoginForRedemption() async {
        for delay in [.zero] + ResetCreditAutoApplyPlanner.retryDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            await ProviderInteractionContext.$current.withValue(.background) {
                // Provider-specific by design: only the Codex login is used for a redemption.
                await self.refreshProvider(.codex, coalesceIfRefreshing: true)
            }
            guard let context = self.codexResetCreditAutoApplyContext,
                  let credentials = try? CodexOAuthCredentialsStore.loadOAuthTokens(env: context.env),
                  credentials.needsRefresh
            else { return }
        }
    }

    nonisolated static func redeemExpiringCodexResetCredit(context: CodexResetCreditAutoApplyContext) async throws
        -> CodexRateLimitResetCreditRedemption?
    {
        try Task.checkCancellation()
        let credentials = try CodexOAuthCredentialsStore.loadOAuthTokens(env: context.env)
        // The usage strategy owns token refreshes; a stale token is reported instead of renewed here.
        guard !credentials.needsRefresh else { throw CodexOAuthFetchError.unauthorized }
        return try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
            accessToken: credentials.accessToken,
            accountId: context.workspaceAccountID ?? credentials.accountId,
            leadTime: ResetCreditAutoApplyPlanner.leadTime + ResetCreditAutoApplyPlanner.redeemSlack,
            connectionRetryDelays: ResetCreditAutoApplyPlanner.retryDelays,
            env: context.env)
    }
}
