import CodexBarCore
import Foundation
import Observation

enum ResetCreditWakeChoice: String {
    case keepAwake
    case scheduleWake
}

/// One Codex reset credit that auto-apply will redeem, with the moments that matter for a sleeping Mac.
struct ResetCreditWakePlan: Equatable {
    static let offerLeadTime: TimeInterval = 24 * 60 * 60
    /// Wake slightly before the redemption so the network is back when the request goes out.
    static let wakeLeadTime: TimeInterval = 2 * 60
    static let identifierPrefix = "codexbar-codex-reset-wake-"

    let expiry: Date

    var offerDate: Date {
        self.expiry.addingTimeInterval(-Self.offerLeadTime)
    }

    var wakeDate: Date {
        self.expiry.addingTimeInterval(-ResetCreditAutoApplyPlanner.leadTime - Self.wakeLeadTime)
    }

    /// Doubles as the notification identifier, so a click can be matched even after a relaunch.
    var identifier: String {
        "\(Self.identifierPrefix)\(Int(self.expiry.timeIntervalSince1970))"
    }

    static func expiry(identifier: String) -> Date? {
        guard identifier.hasPrefix(self.identifierPrefix),
              let seconds = TimeInterval(identifier.dropFirst(self.identifierPrefix.count))
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

/// Auto-apply only works while the Mac is awake. A day before a Codex reset credit expires, this offers to keep the
/// Mac awake until the redemption or to schedule a wake-up for it, and carries out the choice.
@MainActor
final class ResetCreditWakeCoordinator {
    struct Dependencies {
        var userDefaults: UserDefaults
        var powerAssertion: AgentSessionPowerAssertion
        var scheduleWake: @Sendable (Date) async throws -> Void
        /// Posts the offer; `wakeFailed` selects the follow-up shown when scheduling a wake-up did not work.
        var postOffer: @MainActor (_ plan: ResetCreditWakePlan, _ wakeFailed: Bool) -> Void
        var isEnabled: @MainActor () -> Bool
        var now: @MainActor () -> Date = { Date() }
    }

    private enum Progress: String {
        case offered
        case keepAwake
        case wakeRequested
        case wakeScheduled
    }

    static let progressKey = "codexResetCreditWakeProgress"

    private let dependencies: Dependencies
    private(set) var plan: ResetCreditWakePlan?
    private var offerTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var assertionID: UInt32?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var isHoldingAwake: Bool {
        self.assertionID != nil
    }

    /// Follows the credit auto-apply is armed for. `nil` (redeemed, expired, or turned off) lets the Mac sleep again.
    func update(expiry: Date?) {
        let plan = expiry.map(ResetCreditWakePlan.init(expiry:))
        guard plan != self.plan else { return }
        self.stop()
        self.plan = plan
        guard let plan else { return }
        self.observeEnabled()
        self.resume(plan)
    }

    func handle(_ choice: ResetCreditWakeChoice, identifier: String) {
        guard let expiry = ResetCreditWakePlan.expiry(identifier: identifier),
              expiry > self.dependencies.now()
        else { return }
        self.setProgress(choice == .keepAwake ? .keepAwake : .wakeRequested, identifier: identifier)
        // After a relaunch the plan is not known yet; the stored choice is picked up by the first refresh.
        guard let plan = self.plan, plan.identifier == identifier else { return }
        self.resume(plan)
    }

    private func resume(_ plan: ResetCreditWakePlan) {
        switch self.progress(identifier: plan.identifier) {
        case nil:
            self.offerTask = Task { [weak self] in
                guard await self?.sleep(until: plan.offerDate) == true else { return }
                self?.offer(plan)
            }
        case .offered:
            break
        case .keepAwake:
            self.hold(plan, from: self.dependencies.now())
        case .wakeRequested:
            self.requestWake(plan)
        case .wakeScheduled:
            self.hold(plan, from: plan.wakeDate)
        }
    }

    private func offer(_ plan: ResetCreditWakePlan, wakeFailed: Bool = false) {
        guard self.plan == plan, self.dependencies.isEnabled(), self.dependencies.now() < plan.wakeDate else { return }
        self.setProgress(.offered, identifier: plan.identifier)
        self.dependencies.postOffer(plan, wakeFailed)
    }

    private func requestWake(_ plan: ResetCreditWakePlan) {
        guard self.wakeTask == nil else { return }
        // Too late for a wake-up to be scheduled reliably, so stay awake for the few minutes that are left.
        guard plan.wakeDate.timeIntervalSince(self.dependencies.now()) > 60 else {
            self.hold(plan, from: self.dependencies.now())
            return
        }
        self.wakeTask = Task { [weak self, scheduleWake = self.dependencies.scheduleWake] in
            let succeeded: Bool
            do {
                try await scheduleWake(plan.wakeDate)
                succeeded = true
            } catch {
                succeeded = false
            }
            guard !Task.isCancelled, let self else { return }
            self.wakeTask = nil
            if succeeded {
                self.setProgress(.wakeScheduled, identifier: plan.identifier)
                self.resume(plan)
            } else {
                self.offer(plan, wakeFailed: true)
            }
        }
    }

    /// Blocks idle sleep from `start` until the credit expires. Closing the lid still sleeps the Mac.
    private func hold(_ plan: ResetCreditWakePlan, from start: Date) {
        self.holdTask?.cancel()
        if start <= self.dependencies.now() { self.acquire() }
        self.holdTask = Task { [weak self] in
            guard await self?.sleep(until: start) == true else { return }
            self?.acquire()
            guard await self?.sleep(until: plan.expiry) == true else { return }
            self?.release()
        }
    }

    /// False when cancelled. The continuous clock keeps counting through system sleep, so this is due on wake.
    private func sleep(until date: Date) async -> Bool {
        let delay = date.timeIntervalSince(self.dependencies.now())
        if delay > 0 { try? await Task.sleep(for: .seconds(delay), clock: .continuous) }
        return !Task.isCancelled
    }

    private func observeEnabled() {
        withObservationTracking {
            _ = self.dependencies.isEnabled()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.plan != nil else { return }
                if self.dependencies.isEnabled() {
                    self.observeEnabled()
                } else {
                    self.update(expiry: nil)
                }
            }
        }
    }

    private func stop() {
        self.offerTask?.cancel()
        self.offerTask = nil
        self.holdTask?.cancel()
        self.holdTask = nil
        self.wakeTask?.cancel()
        self.wakeTask = nil
        self.release()
    }

    private func acquire() {
        guard self.assertionID == nil else { return }
        self.assertionID = self.dependencies.powerAssertion.acquire()
    }

    private func release() {
        guard let assertionID = self.assertionID else { return }
        self.assertionID = nil
        self.dependencies.powerAssertion.release(assertionID)
    }

    private func progress(identifier: String) -> Progress? {
        self.storedProgress[identifier].flatMap(Progress.init(rawValue:))
    }

    private func setProgress(_ progress: Progress, identifier: String) {
        let now = self.dependencies.now()
        var stored = self.storedProgress.filter { key, _ in
            ResetCreditWakePlan.expiry(identifier: key).map { $0 > now } ?? false
        }
        stored[identifier] = progress.rawValue
        self.dependencies.userDefaults.set(stored, forKey: Self.progressKey)
    }

    private var storedProgress: [String: String] {
        self.dependencies.userDefaults.object(forKey: Self.progressKey) as? [String: String] ?? [:]
    }
}

/// Schedules a one-time wake-up. macOS only accepts this from root, so it shows the system administrator prompt.
enum SystemWakeScheduler {
    private static let script = """
    on run argv
        do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges
    end run
    """

    /// The date is the only variable part of a command that runs as root.
    static func command(wakeDate: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "MM/dd/yy HH:mm:ss"
        return "/usr/bin/pmset schedule wake '\(formatter.string(from: wakeDate))' CodexBar"
    }

    static func schedule(wakeDate: Date, prompt: String) async throws {
        _ = try await SubprocessRunner.run(
            binary: "/usr/bin/osascript",
            arguments: ["-e", self.script, self.command(wakeDate: wakeDate), prompt],
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
            timeout: 5 * 60,
            label: "schedule-reset-wake")
    }
}
