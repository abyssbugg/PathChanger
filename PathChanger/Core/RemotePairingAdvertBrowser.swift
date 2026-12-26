//
//  RemotePairingAdvertBrowser.swift
//  PathChanger
//
//  A "the phone may be back" hint for the automatic reconnects (live 2026-11-03). After
//  the phone returned to Wi-Fi its `_remotepairing._tcp` advert reappeared, but usbmuxd
//  listed nothing and the mobdev2 advert did not change, so the reconnects only tried on
//  their timers. The helper's remote pairing lane finds the phone through this advert,
//  matched by the altIRK in its pairing record; the app cannot match it (it never reads
//  pairing secrets), so an advert appearing is only a hint, never visibility.
//
//  Unprivileged multicast DNS browsing through Network.framework. AppState runs it only
//  while a tunnel or location reconnect is armed, and never under test hosts.
//

import Foundation
import Network

/// Browses for RemotePairing adverts. `NetworkRemotePairingAdvertBrowser` is the only
/// production conformer; tests substitute a fake.
@MainActor
protocol RemotePairingAdvertBrowsing: AnyObject {
    /// Starts browsing (a no-op while already browsing, apart from replacing the handlers).
    /// `onAdvert` runs on the main actor when an advert appears or changes after the
    /// browse began; the adverts already known when it starts are not news. `onFailure`
    /// runs once if the browse fails and ends on its own; a later `start` browses again.
    func start(onAdvert: @escaping @MainActor (RemotePairingAdvertNews) -> Void, onFailure: @escaping @MainActor () -> Void)
    /// Stops browsing. Neither handler runs afterwards.
    func stop()
}

/// What a browse update said about the adverts. Advert names stay opaque (never logged).
struct RemotePairingAdvertNews: Equatable, Sendable {
    /// A new advert appeared within `RemotePairingAdvertTracker.replacementWindow` of
    /// another one's withdrawal: what the phone does when it comes back (live 2026-11-03:
    /// a new instance 3-318 ms after the old one was withdrawn).
    var isReplacement: Bool

    static let appeared = RemotePairingAdvertNews(isReplacement: false)
    static let replacement = RemotePairingAdvertNews(isReplacement: true)
}

/// Starting a browse again after it failed while a reconnect is armed (review 2026-11-03
/// issue 10). A few tries per reconnect, spaced out: the reconnect timers run regardless.
enum RemotePairingBrowseRestart {
    static let delay: TimeInterval = 30
    static let maximumRestarts = 3
}

/// Decides which browse results are news. Pure, so the rule is testable without a network.
struct RemotePairingAdvertTracker {
    /// How soon after a withdrawal a new advert counts as its replacement.
    static let replacementWindow: TimeInterval = 5
    /// Upper bound on tracked LAN advert identities so an mDNS flood cannot exhaust memory.
    static let maxTrackedAdverts = 256

    private var known: Set<String>?
    /// When an advert last left, until a replacement uses it.
    private var lastWithdrawal: Date?

    /// `present` is every advert listed now; `changed` the adverts whose interfaces or
    /// TXT record changed in this update. Returns true when an advert appeared that the
    /// previous update did not list, or a listed one changed. The first update is the
    /// baseline; an advert leaving is not news.
    mutating func update(present: Set<String>, changed: Set<String>) -> Bool {
        news(present: present, changed: changed, at: Date()) != nil
    }

    /// The same rule, saying whether the news is a replacement: an advert that appeared
    /// within `replacementWindow` after another left (also in the same update). Each
    /// withdrawal makes at most one replacement.
    mutating func news(present: Set<String>, changed: Set<String>, at now: Date) -> RemotePairingAdvertNews? {
        let boundedPresent: Set<String> = present.count <= Self.maxTrackedAdverts
            ? present
            : Set(present.sorted().prefix(Self.maxTrackedAdverts))
        defer { known = boundedPresent }
        guard let known else { return nil }
        if !known.subtracting(boundedPresent).isEmpty { lastWithdrawal = now }
        let appeared = !boundedPresent.subtracting(known).isEmpty
        guard appeared || !changed.isDisjoint(with: boundedPresent) else { return nil }
        if appeared, let lastWithdrawal {
            let elapsed = now.timeIntervalSince(lastWithdrawal)
            if elapsed >= 0, elapsed <= Self.replacementWindow {
                self.lastWithdrawal = nil
                return .replacement
            }
        }
        return .appeared
    }
}

/// How often an advert alone may wake a reconnect (review 2026-11-03 issue 9). The browser
/// cannot be filtered to the remembered phone (no altIRK in the app), so any Apple device
/// joining or leaving the LAN is news. The first advert after a reconnect arms wakes it at
/// once; further adverts within `window` of that wake are ignored, and the reconnect keeps
/// its own timers, except one replacement per window (live 2026-11-03: the phone's fresh
/// advert came right after its stale one had opened the window, and was ignored). So churn
/// wakes a reconnect at most twice per window. Real visibility (usbmux, mobdev2) never
/// passes through this.
struct RemotePairingAdvertHintLimiter {
    static let window: TimeInterval = 30

    private var lastAdmitted: Date?
    private var replacementAdmittedInWindow = false

    /// True when an advert at `now` may wake the reconnect. A plain advert outside the
    /// window starts a new one; a replacement inside it is admitted once without moving
    /// it. A clock that went back keeps the window closed.
    mutating func admit(at now: Date, news: RemotePairingAdvertNews = .appeared) -> Bool {
        if let lastAdmitted {
            let elapsed = now.timeIntervalSince(lastAdmitted)
            if elapsed < Self.window {
                guard news.isReplacement, elapsed >= 0, !replacementAdmittedInWindow else { return false }
                replacementAdmittedInWindow = true
                return true
            }
        }
        lastAdmitted = now
        replacementAdmittedInWindow = false
        return true
    }

    /// A reconnect armed again: its first advert wakes it at once.
    mutating func reset() {
        lastAdmitted = nil
        replacementAdmittedInWindow = false
    }
}

/// Adaptive polling cadence for `DeviceManager.startAutoRefresh()`: polls quickly while
/// waiting for a phone to come online (catching brief Wi-Fi Bonjour/usbmux bursts and
/// fresh USB attachments), then relaxes once a live reachable device is already listed.
enum DeviceDiscoveryRefreshPolicy {
    static let fastInterval: TimeInterval = 10
    static let steadyInterval: TimeInterval = 120

    static func interval(hasLiveReachableDevice: Bool) -> TimeInterval {
        hasLiveReachableDevice ? steadyInterval : fastInterval
    }
}

/// Rate limits Bonjour-advert-triggered device refreshes while offline in Wi-Fi mode.
/// Admits the first advert immediately, suppresses LAN churn for `window` seconds, and
/// admits one withdrawal-replacement advert inside the window (matching iPhone wakeups).
struct DiscoveryAdvertWakeLimiter {
    static let window: TimeInterval = 10

    private var lastAdmitted: Date?
    private var replacementAdmittedInWindow = false

    mutating func admit(at now: Date, news: RemotePairingAdvertNews = .appeared) -> Bool {
        if let lastAdmitted {
            let elapsed = now.timeIntervalSince(lastAdmitted)
            if elapsed < Self.window {
                guard news.isReplacement, elapsed >= 0, !replacementAdmittedInWindow else { return false }
                replacementAdmittedInWindow = true
                return true
            }
        }
        lastAdmitted = now
        replacementAdmittedInWindow = false
        return true
    }

    mutating func reset() {
        lastAdmitted = nil
        replacementAdmittedInWindow = false
    }
}

/// Drives offline Wi-Fi RemotePairing Bonjour browsing for `DeviceManager`: starts the
/// browser only while offline in Wi-Fi mode, rate-limits advert wakes through
/// `DiscoveryAdvertWakeLimiter`, and bounds browse restarts after failure.
@MainActor
final class DeviceDiscoveryAdvertCoordinator {
    private let browser: (any RemotePairingAdvertBrowsing)?
    private let restartSleeper: any RecoverySleeping
    private let now: () -> Date
    private var hints = DiscoveryAdvertWakeLimiter()
    private var isBrowsing = false
    private var browseFailures = 0
    private var restartTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshGeneration: UInt64 = 0
    private var isArmed = false
    private var canWake: (@MainActor () -> Bool)?
    private var onWake: (@MainActor () async -> Void)?

    init(
        browser: (any RemotePairingAdvertBrowsing)?,
        restartSleeper: any RecoverySleeping = TaskRecoverySleeper(),
        now: @escaping () -> Date = Date.init
    ) {
        self.browser = browser
        self.restartSleeper = restartSleeper
        self.now = now
    }

    deinit {
        restartTask?.cancel()
        refreshTask?.cancel()
    }

    func update(
        armed: Bool,
        canWake: @escaping @MainActor () -> Bool = { true },
        onWake: @escaping @MainActor () async -> Void
    ) {
        let wasArmed = isArmed
        self.isArmed = armed
        self.canWake = armed ? canWake : nil
        self.onWake = armed ? onWake : nil
        guard browser != nil else { return }
        if !armed {
            restartTask?.cancel()
            restartTask = nil
            refreshGeneration &+= 1
            refreshTask?.cancel()
            refreshTask = nil
            browseFailures = 0
            hints.reset()
            stopBrowsing()
            return
        }
        guard !wasArmed else { return }
        startBrowsing()
    }

    var isWakeInFlight: Bool { refreshTask != nil }

    func stopAll() {
        update(armed: false, onWake: {})
    }

    private func startBrowsing() {
        guard let browser, isArmed, !isBrowsing else { return }
        isBrowsing = true
        browser.start(
            onAdvert: { [weak self] news in self?.handleAdvert(news) },
            onFailure: { [weak self] in self?.handleFailure() }
        )
    }

    private func stopBrowsing() {
        guard let browser, isBrowsing else { return }
        isBrowsing = false
        browser.stop()
    }

    private func handleAdvert(_ news: RemotePairingAdvertNews) {
        guard isBrowsing, isArmed, refreshTask == nil, canWake?() == true,
              hints.admit(at: now(), news: news) else { return }
        Logger.info(
            news.isReplacement
                ? "[DeviceDiscovery] RemotePairing advert replaced while offline; refreshing devices"
                : "[DeviceDiscovery] RemotePairing advert appeared while offline; refreshing devices",
            category: .device
        )
        let wake = onWake
        refreshGeneration &+= 1
        let generation = refreshGeneration
        refreshTask = Task { [weak self] in
            defer {
                if let self, self.refreshGeneration == generation {
                    self.refreshTask = nil
                }
            }
            guard let self, !Task.isCancelled, self.isArmed, self.refreshGeneration == generation else { return }
            await wake?()
        }
    }

    private func handleFailure() {
        guard isBrowsing else { return }
        isBrowsing = false
        browseFailures += 1
        guard browseFailures <= RemotePairingBrowseRestart.maximumRestarts else { return }
        let sleeper = restartSleeper
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            do {
                try await sleeper.sleep(seconds: RemotePairingBrowseRestart.delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isArmed else { return }
            self.restartTask = nil
            self.startBrowsing()
        }
    }
}

@MainActor
final class NetworkRemotePairingAdvertBrowser: RemotePairingAdvertBrowsing {
    static let serviceType = "_remotepairing._tcp"

    private var browser: NWBrowser?
    private var onAdvert: (@MainActor (RemotePairingAdvertNews) -> Void)?
    private var onFailure: (@MainActor () -> Void)?
    private var tracker = RemotePairingAdvertTracker()
    /// Bumped by every start and stop, so a callback queued by an ended browse is ignored.
    private var generation: UInt64 = 0

    deinit {
        browser?.browseResultsChangedHandler = nil
        browser?.stateUpdateHandler = nil
        browser?.cancel()
    }

    func start(onAdvert: @escaping @MainActor (RemotePairingAdvertNews) -> Void, onFailure: @escaping @MainActor () -> Void) {
        self.onAdvert = onAdvert
        self.onFailure = onFailure
        guard browser == nil else { return }
        generation &+= 1
        let id = generation
        tracker = RemotePairingAdvertTracker()
        let browser = NWBrowser(
            for: .bonjour(type: Self.serviceType, domain: "local."),
            using: NWParameters()
        )
        // Delivered on the main queue, so the updates arrive in order.
        browser.browseResultsChangedHandler = { [weak self] results, changes in
            let present = Set(results.compactMap { Self.key(for: $0.endpoint) })
            let changed = Set(changes.compactMap(Self.changedKey(for:)))
            MainActor.assumeIsolated {
                self?.received(present: present, changed: changed, generation: id)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                self?.stateChanged(to: state, generation: id)
            }
        }
        self.browser = browser
        browser.start(queue: .main)
        Logger.info("[RemotePairingBrowse] Browsing for RemotePairing adverts", category: .device)
    }

    func stop() {
        onAdvert = nil
        onFailure = nil
        guard let browser else { return }
        generation &+= 1
        self.browser = nil
        browser.browseResultsChangedHandler = nil
        browser.stateUpdateHandler = nil
        browser.cancel()
        Logger.info("[RemotePairingBrowse] Stopped browsing", category: .device)
    }

    private func received(present: Set<String>, changed: Set<String>, generation id: UInt64) {
        guard id == generation, browser != nil else { return }
        guard let news = tracker.news(present: present, changed: changed, at: Date()) else { return }
        onAdvert?(news)
    }

    private func stateChanged(to state: NWBrowser.State, generation id: UInt64) {
        guard id == generation else { return }
        switch state {
        case .failed(let error):
            // The browse ended itself; the owner decides whether to start again.
            Logger.error("[RemotePairingBrowse] Browse failed: \(error)", category: .device)
            let failure = onFailure
            onAdvert = nil
            onFailure = nil
            browser?.cancel()
            browser = nil
            generation &+= 1
            failure?()
        case .waiting(let error):
            // For example Local Network access denied: no adverts, the timers still run.
            Logger.info("[RemotePairingBrowse] Browse waiting: \(error)", category: .device)
        case .setup, .ready, .cancelled:
            break
        @unknown default:
            break
        }
    }

    /// The advert's identity. Its name is opaque (not a UDID) and is never logged.
    private nonisolated static func key(for endpoint: NWEndpoint) -> String? {
        guard case .service(let name, let type, let domain, _) = endpoint else { return nil }
        return "\(name)\u{1F}\(type)\u{1F}\(domain)"
    }

    /// An advert that gained an interface (back on a network) or changed its TXT record.
    private nonisolated static func changedKey(for change: NWBrowser.Result.Change) -> String? {
        guard case .changed(_, let new, let flags) = change,
              flags.contains(.interfaceAdded) || flags.contains(.metadataChanged) else { return nil }
        return key(for: new.endpoint)
    }
}
