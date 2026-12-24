import Foundation
import Network

@Observable
@MainActor
final class ProxyStore {
    var isRunning = false
    var proxyState: ProxyServer.ProxyState = .stopped
    var requests: [ProxyRequest] = []
    var summaries: [TrafficSummary] = []
    var concerns: [PrivacyConcern] = []
    var domainProfiles: [DomainProfile] = []
    var errorMessage: String?
    var port: UInt16 = 9080
    var isSystemProxyEnabled = false
    var activeConnections = 0

    private var proxyServer: ProxyServer?
    private let recorder = TrafficRecorder()
    private let analyzer = PrivacyAnalyzer()
    private let summarizer: TrafficSummarizer
    private let systemProxy = SystemProxyManager()
    private var refreshTimer: Timer?
    private var summaryTimer: Timer?
    private var summaryCursor = SummaryCursor(previousEnd: nil)
    private var lastAnalyzedGeneration: UInt64 = 0
    private var analysisInFlight = false
    private var healthTimer: Timer?
    private var consecutiveHealthFailures = 0
    private var database: TrafficDatabase?
    private var drainTimer: Timer?
    private var pruneTimer: Timer?

    // MARK: - Session Stats

    var totalRequests: Int { requests.count }

    var uniqueDomains: Int {
        Set(requests.map(\.host)).count
    }

    var totalBytesIn: Int {
        requests.reduce(0) { $0 + $1.bytesIn }
    }

    var totalBytesOut: Int {
        requests.reduce(0) { $0 + $1.bytesOut }
    }

    // Derived from the already-analyzed profiles rather than re-categorizing
    // every request — this is read on the main thread during every render.
    var trackingDomainCount: Int {
        domainProfiles.filter { $0.category.isTracking }.count
    }

    var encryptionRatio: Double {
        guard !requests.isEmpty else { return 1.0 }
        let encrypted = requests.filter(\.isEncrypted).count
        return Double(encrypted) / Double(requests.count)
    }

    // MARK: - Lifecycle

    init() {
        self.summarizer = TrafficSummarizer(analyzer: analyzer)

        let storedPort = UserDefaults.standard.integer(forKey: "proxyPort")
        if (1...65535).contains(storedPort) {
            port = UInt16(storedPort)
        }

        repairStaleSystemProxy()
        summarizer.pruneOldSummaries(keepDays: summaryRetentionDays)
        summaries = summarizer.loadSummaries()
        // The next summary picks up where the last saved one ended, across restarts.
        summaryCursor = SummaryCursor(resumingAfter: summaries)
        isSystemProxyEnabled = systemProxy.isSystemProxyEnabled

        do {
            database = try TrafficDatabase()
        } catch {
            ProxyLog.proxy.error("failed to open traffic database: \(error.localizedDescription, privacy: .public)")
        }
        startPruneTimer()
    }

    private var summaryRetentionDays: Int {
        let stored = UserDefaults.standard.integer(forKey: "summaryRetentionDays")
        return stored > 0 ? stored : 30
    }

    /// If a previous run enabled the system proxy and didn't shut down cleanly
    /// (crash, force quit), the Mac is still routing to a dead port. Undo that.
    private func repairStaleSystemProxy() {
        guard UserDefaults.standard.bool(forKey: "prismManagesSystemProxy") else { return }
        _ = systemProxy.disableSystemProxy()
        UserDefaults.standard.set(false, forKey: "prismManagesSystemProxy")
    }

    func startProxy() {
        guard proxyServer == nil else { return }

        let server = ProxyServer(port: port, recorder: recorder)
        server.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.proxyState = state
                switch state {
                case .running:
                    self?.isRunning = true
                    self?.errorMessage = nil
                case .stopped:
                    self?.isRunning = false
                case .failed(let msg):
                    self?.isRunning = false
                    self?.errorMessage = msg
                case .starting:
                    break
                }
            }
        }

        do {
            try server.start()
            proxyServer = server
            startRefreshTimer()
            startSummaryTimer()
            startHealthTimer()
            startDrainTimer()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stopProxy() {
        // Never leave the Mac routing traffic to a proxy that no longer exists.
        if isSystemProxyEnabled && UserDefaults.standard.bool(forKey: "prismManagesSystemProxy") {
            ProxyLog.system.info("proxy stopping — disabling system proxy first")
            _ = systemProxy.disableSystemProxy()
            UserDefaults.standard.set(false, forKey: "prismManagesSystemProxy")
            isSystemProxyEnabled = systemProxy.isSystemProxyEnabled
        }

        proxyServer?.stop()
        proxyServer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        summaryTimer?.invalidate()
        summaryTimer = nil
        healthTimer?.invalidate()
        healthTimer = nil
        drainTimer?.invalidate()
        drainTimer = nil
        finalDrain()
        consecutiveHealthFailures = 0
        isRunning = false
        proxyState = .stopped
    }

    func toggleProxy() {
        if isRunning {
            stopProxy()
        } else {
            startProxy()
        }
    }

    // MARK: - System Proxy

    func toggleSystemProxy() {
        if isSystemProxyEnabled {
            _ = systemProxy.disableSystemProxy()
            UserDefaults.standard.set(false, forKey: "prismManagesSystemProxy")
        } else {
            if systemProxy.enableSystemProxy(port: port) {
                UserDefaults.standard.set(true, forKey: "prismManagesSystemProxy")
            } else {
                errorMessage = "Could not enable the system proxy. macOS may have blocked the change — you can set it manually in System Settings → Network, or check the port in Prism's settings."
            }
        }
        isSystemProxyEnabled = systemProxy.isSystemProxyEnabled
    }

    // MARK: - Manual Summary

    /// Summarizes the traffic captured since the previous summary. The recorder
    /// holds a rolling hour, so summarizing the whole snapshot would recount
    /// whatever the previous run already covered; the cursor hands out only
    /// requests no summary has counted yet.
    func generateSummaryNow() {
        let snapshot = recorder.snapshot()
        guard let next = summaryCursor.next(from: snapshot, now: Date()) else { return }

        let summary = summarizer.summarize(next.requests, period: next.period)
        summarizer.save(summary)
        summaries.insert(summary, at: 0)

        if let database = database {
            // Keyed by the summary's own start: periods never overlap, so two
            // runs inside the same clock hour no longer replace each other's row.
            let periodStart = next.period.lowerBound
            let reqs = next.requests
            Task.detached(priority: .utility) {
                try? database.recordHourlyStat(hourStart: periodStart, requests: reqs)
            }
        }
    }

    // MARK: - Timers

    private func startRefreshTimer() {
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshData()
            }
        }
    }

    private func startSummaryTimer() {
        summaryTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.generateSummaryNow()
            }
        }
    }

    // MARK: - Health Watchdog

    // The one guarantee Prism must keep: a sick proxy never takes the Mac's
    // connectivity down with it. Every 10 seconds, probe our own listener;
    // if it stops accepting, drop the system proxy immediately.
    private func startHealthTimer() {
        consecutiveHealthFailures = 0
        healthTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.probeProxyHealth()
            }
        }
    }

    private func probeProxyHealth() {
        guard isRunning, let nwPort = NWEndpoint.Port(rawValue: port) else { return }

        let probe = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        let probeQueue = DispatchQueue(label: "com.subversivesoftware.prism.healthprobe")
        var settled = false

        let finish: (Bool) -> Void = { [weak self] healthy in
            guard !settled else { return }
            settled = true
            probe.cancel()
            Task { @MainActor [weak self] in
                self?.recordHealthResult(healthy: healthy)
            }
        }

        probe.stateUpdateHandler = { state in
            switch state {
            case .ready:
                finish(true)
            case .failed, .waiting:
                finish(false)
            default:
                break
            }
        }
        probe.start(queue: probeQueue)
        probeQueue.asyncAfter(deadline: .now() + 3) {
            finish(false)
        }
    }

    private func recordHealthResult(healthy: Bool) {
        if healthy {
            if consecutiveHealthFailures > 0 {
                ProxyLog.health.info("proxy listener recovered after \(self.consecutiveHealthFailures, privacy: .public) failed probe(s)")
            }
            consecutiveHealthFailures = 0
            return
        }

        consecutiveHealthFailures += 1
        ProxyLog.health.error("proxy health probe failed (\(self.consecutiveHealthFailures, privacy: .public) consecutive), active connections: \(self.activeConnections, privacy: .public)")

        guard consecutiveHealthFailures >= 2 else { return }

        if isSystemProxyEnabled && UserDefaults.standard.bool(forKey: "prismManagesSystemProxy") {
            ProxyLog.health.fault("proxy unresponsive — disabling system proxy to restore connectivity")
            _ = systemProxy.disableSystemProxy()
            UserDefaults.standard.set(false, forKey: "prismManagesSystemProxy")
            isSystemProxyEnabled = systemProxy.isSystemProxyEnabled
            errorMessage = "Prism's proxy stopped responding, so the system proxy was turned off to protect your connectivity. Traffic is no longer being observed."
        } else {
            errorMessage = "Prism's proxy stopped responding to health checks."
        }
    }

    private func refreshData() {
        activeConnections = proxyServer?.activeConnectionCount ?? 0

        // Idle ticks (no new traffic) and ticks arriving while an analysis is
        // already running cost nothing. The heavy work runs off the main actor;
        // only the publish hops back.
        guard !analysisInFlight,
              let (snapshot, generation) = recorder.snapshotIfChanged(since: lastAnalyzedGeneration) else {
            return
        }

        analysisInFlight = true
        let analyzer = self.analyzer
        Task.detached(priority: .utility) { [weak self] in
            let concerns = analyzer.analyze(snapshot)
            let profiles = ProxyStore.buildDomainProfiles(
                requests: snapshot, concerns: concerns, analyzer: analyzer
            )
            await self?.applyAnalysis(
                requests: snapshot, concerns: concerns, profiles: profiles, generation: generation
            )
        }
    }

    private func applyAnalysis(
        requests: [ProxyRequest],
        concerns: [PrivacyConcern],
        profiles: [DomainProfile],
        generation: UInt64
    ) {
        self.requests = requests
        self.concerns = concerns
        self.domainProfiles = profiles
        lastAnalyzedGeneration = generation
        analysisInFlight = false
    }

    nonisolated private static func buildDomainProfiles(
        requests: [ProxyRequest],
        concerns: [PrivacyConcern],
        analyzer: PrivacyAnalyzer
    ) -> [DomainProfile] {
        let grouped = Dictionary(grouping: requests, by: \.host)
        return grouped.map { host, reqs in
            let category = analyzer.categorize(domain: host)
            var profile = DomainProfile.from(requests: reqs, category: category)
            profile.concerns = concerns.filter { $0.domain == host }
            return profile
        }.sorted { $0.requestCount > $1.requestCount }
    }

    // MARK: - Database

    private func startDrainTimer() {
        drainTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.drainToDatabase()
            }
        }
    }

    private func startPruneTimer() {
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 86400, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneAll()
            }
        }
    }

    private func drainToDatabase() {
        guard let database = database else { return }
        let completed = recorder.snapshot().filter { $0.completedAt != nil }
        guard !completed.isEmpty else { return }

        Task.detached(priority: .utility) {
            do {
                try database.insertRequests(completed)
                try database.updateDomainCatalog(from: completed)
            } catch {
                ProxyLog.proxy.error("database drain failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func finalDrain() {
        guard let database = database else { return }
        let completed = recorder.snapshot().filter { $0.completedAt != nil }
        guard !completed.isEmpty else { return }
        do {
            try database.insertRequests(completed)
            try database.updateDomainCatalog(from: completed)
        } catch {
            ProxyLog.proxy.error("final drain failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func pruneAll() {
        summarizer.pruneOldSummaries(keepDays: summaryRetentionDays)
        summaries = summarizer.loadSummaries()

        guard let database = database else { return }
        let days = summaryRetentionDays
        Task.detached(priority: .utility) {
            do {
                try database.pruneRequests(olderThanDays: days)
                try database.pruneHourlyStats(olderThanMonths: 6)
                ProxyLog.proxy.info("database pruned: requests > \(days, privacy: .public) days, hourly stats > 6 months")
            } catch {
                ProxyLog.proxy.error("database prune failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Cleanup

    func clearCurrentSession() {
        _ = recorder.snapshotAndClear()
        requests.removeAll()
        concerns.removeAll()
        domainProfiles.removeAll()
    }

    func pruneSummaries() {
        summarizer.pruneOldSummaries(keepDays: summaryRetentionDays)
        summaries = summarizer.loadSummaries()
    }
}
