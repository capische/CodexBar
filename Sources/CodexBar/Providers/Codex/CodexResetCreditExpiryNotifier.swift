import CodexBarCore
import CryptoKit
import Foundation

@MainActor
struct CodexResetCreditExpiryNotifier {
    static let expiryWindow: TimeInterval = 3 * 24 * 60 * 60
    static let notificationPrefix = "codex-reset-credit-expiry"
    static let countdownNotificationPrefix = "codex-reset-credit-countdown"
    static let claudeNotificationPrefix = "claude-reset-credit-expiry"
    static let claudeCountdownNotificationPrefix = "claude-reset-credit-countdown"
    static let summaryFingerprintsKey = "codexResetCreditExpirySummaryFingerprints"
    static let maximumRememberedSummaries = 192
    private static let reminderThresholds: [TimeInterval] = [86400, 3600]

    var userDefaults: UserDefaults = .standard
    var notificationPoster: (String, String, String) -> Void = { prefix, title, body in
        AppNotifications.shared.post(idPrefix: prefix, title: title, body: body)
    }

    func postExpiringCreditsIfNeeded(
        snapshot: CodexRateLimitResetCreditsSnapshot,
        summaryEnabled: Bool = true,
        countdownEnabled: Bool = false,
        resetStyle: ResetTimeDisplayStyle,
        now: Date = Date())
    {
        let credits = snapshot.availableInventory(at: now).credits.map { credit in
            ExpiringResetCredit(id: credit.id, expiresAt: credit.expiresAt)
        }
        self.postIfNeeded(
            credits: credits,
            summaryPrefix: Self.notificationPrefix,
            countdownPrefix: Self.countdownNotificationPrefix,
            summaryEnabled: summaryEnabled,
            countdownEnabled: countdownEnabled,
            resetStyle: resetStyle,
            now: now)
    }

    /// Claude reset grants carry no decoded identifier (grant IDs are redemption handles), so each reset is
    /// keyed by its expiry and its ordinal among resets sharing that expiry.
    func postExpiringClaudeCreditsIfNeeded(
        snapshot: ClaudeRateLimitResetCreditsSnapshot,
        summaryEnabled: Bool = true,
        countdownEnabled: Bool = false,
        resetStyle: ResetTimeDisplayStyle,
        now: Date = Date())
    {
        var ordinals: [Date: Int] = [:]
        let credits: [ExpiringResetCredit] = snapshot.availableExpirations(at: now).compactMap { expiresAt in
            guard let expiresAt else { return nil }
            let ordinal = ordinals[expiresAt, default: 0]
            ordinals[expiresAt] = ordinal + 1
            return ExpiringResetCredit(id: "claude-reset-\(ordinal)", expiresAt: expiresAt)
        }
        self.postIfNeeded(
            credits: credits,
            summaryPrefix: Self.claudeNotificationPrefix,
            countdownPrefix: Self.claudeCountdownNotificationPrefix,
            summaryEnabled: summaryEnabled,
            countdownEnabled: countdownEnabled,
            resetStyle: resetStyle,
            now: now)
    }

    private func postIfNeeded(
        credits availableCredits: [ExpiringResetCredit],
        summaryPrefix: String,
        countdownPrefix: String,
        summaryEnabled: Bool,
        countdownEnabled: Bool,
        resetStyle: ResetTimeDisplayStyle,
        now: Date)
    {
        guard summaryEnabled || countdownEnabled else { return }
        let expiringCredits = availableCredits.filter { credit in
            guard let expiresAt = credit.expiresAt else { return false }
            return expiresAt > now && expiresAt.timeIntervalSince(now) <= Self.expiryWindow
        }
        guard !expiringCredits.isEmpty else { return }

        let fingerprint = Self.summaryFingerprint(expiringCredits, namespace: summaryPrefix)
        var notifiedFingerprints = self.userDefaults.stringArray(forKey: Self.summaryFingerprintsKey) ?? []
        let sendsSummary = summaryEnabled && !notifiedFingerprints.contains(fingerprint)
        var reminders: [ExpiringResetCredit] = []
        if countdownEnabled {
            for credit in expiringCredits {
                guard let expiresAt = credit.expiresAt,
                      let threshold = Self.reminderThresholds.last(where: { expiresAt.timeIntervalSince(now) <= $0 })
                else { continue }
                let receipt = Self.summaryFingerprint([credit], threshold: threshold, namespace: summaryPrefix)
                guard !notifiedFingerprints.contains(receipt) else { continue }
                reminders.append(credit)
                // A late first refresh consumes earlier stages too, so they cannot arrive after the last call.
                for stage in Self.reminderThresholds where stage >= threshold {
                    let receipt = Self.summaryFingerprint([credit], threshold: stage, namespace: summaryPrefix)
                    if !notifiedFingerprints.contains(receipt) { notifiedFingerprints.append(receipt) }
                }
            }
        }
        let creditsToPost = sendsSummary ? expiringCredits : reminders
        guard !creditsToPost.isEmpty else { return }
        if sendsSummary { notifiedFingerprints.append(fingerprint) }
        if notifiedFingerprints.count > Self.maximumRememberedSummaries {
            notifiedFingerprints.removeFirst(notifiedFingerprints.count - Self.maximumRememberedSummaries)
        }
        self.userDefaults.set(notifiedFingerprints, forKey: Self.summaryFingerprintsKey)

        guard let presentation = LimitResetCreditsPresentation.make(
            expirations: creditsToPost.map(\.expiresAt),
            resetStyle: resetStyle,
            now: now)
        else {
            return
        }
        self.notificationPoster(
            sendsSummary ? summaryPrefix : countdownPrefix,
            L("Limit Reset Credits"),
            presentation.helpText)
    }

    private static func summaryFingerprint(
        _ credits: [ExpiringResetCredit],
        threshold: TimeInterval? = nil,
        namespace: String) -> String
    {
        let material = credits.map { credit in
            "\(credit.id)\u{1f}\(credit.expiresAt?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: "\u{1e}") + (threshold.map { "\u{1f}\($0)" } ?? "")
        // Codex receipts keep their original material so upgrades do not replay recorded notices.
        let namespaced = namespace == Self.notificationPrefix ? material : "\(namespace)\u{1d}\(material)"
        return SHA256.hash(data: Data(namespaced.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

struct ExpiringResetCredit: Equatable {
    let id: String
    let expiresAt: Date?
}
