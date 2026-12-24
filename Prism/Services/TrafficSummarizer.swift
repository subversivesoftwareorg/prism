import Foundation

final class TrafficSummarizer {

    private let analyzer: PrivacyAnalyzer
    private let persistenceDir: URL

    /// `directory` defaults to ~/Library/Application Support/Prism/summaries.
    init(analyzer: PrivacyAnalyzer, directory: URL? = nil) {
        self.analyzer = analyzer

        if let directory {
            persistenceDir = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            persistenceDir = appSupport.appendingPathComponent("Prism/summaries", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: persistenceDir, withIntermediateDirectories: true)
    }

    /// Summarizes `requests` as the traffic for `period`. The period comes from
    /// the caller (see `SummaryCursor`) rather than from the requests' own
    /// timestamps, so consecutive summaries share their boundaries exactly.
    func summarize(_ requests: [ProxyRequest], period: Range<Date>) -> TrafficSummary {
        let grouped = Dictionary(grouping: requests, by: \.host)

        let domainBreakdowns: [DomainBreakdown] = grouped.map { host, reqs in
            let category = analyzer.categorize(domain: host)
            let reqTimestamps = reqs.map(\.timestamp)
            return DomainBreakdown(
                domain: host,
                requestCount: reqs.count,
                bytesIn: reqs.reduce(0) { $0 + $1.bytesIn },
                bytesOut: reqs.reduce(0) { $0 + $1.bytesOut },
                category: category,
                firstSeen: reqTimestamps.min() ?? Date(),
                lastSeen: reqTimestamps.max() ?? Date()
            )
        }.sorted { $0.requestCount > $1.requestCount }

        let methodCounts = Dictionary(grouping: requests, by: \.method)
            .map { MethodCount(method: $0.key, count: $0.value.count) }
            .sorted { $0.count > $1.count }

        let concerns = analyzer.analyze(requests)

        let summary = TrafficSummary(
            periodStart: period.lowerBound,
            periodEnd: period.upperBound,
            totalRequests: requests.count,
            uniqueDomains: grouped.count,
            totalBytesIn: requests.reduce(0) { $0 + $1.bytesIn },
            totalBytesOut: requests.reduce(0) { $0 + $1.bytesOut },
            httpRequests: requests.filter { !$0.isEncrypted }.count,
            httpsRequests: requests.filter { $0.isEncrypted }.count,
            domainBreakdowns: domainBreakdowns,
            concerns: concerns,
            topMethods: methodCounts
        )

        return summary
    }

    // MARK: - Persistence

    func save(_ summary: TrafficSummary) {
        // Back-to-back summaries can start within the same second; with
        // whole-second names the later file would overwrite the earlier one.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let filename = "summary-\(formatter.string(from: summary.periodStart)).json"
        let url = persistenceDir.appendingPathComponent(filename)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        if let data = try? encoder.encode(summary) {
            try? data.write(to: url)
        }
    }

    func loadSummaries() -> [TrafficSummary] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: persistenceDir, includingPropertiesForKeys: nil
        ) else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(TrafficSummary.self, from: data)
            }
            .sorted { $0.periodStart > $1.periodStart }
    }

    func pruneOldSummaries(keepDays: Int = 30) {
        let cutoff = Calendar.current.date(byAdding: .day, value: -keepDays, to: Date()) ?? Date()

        guard let files = try? FileManager.default.contentsOfDirectory(
            at: persistenceDir, includingPropertiesForKeys: [.creationDateKey]
        ) else { return }

        for file in files {
            if let attrs = try? file.resourceValues(forKeys: [.creationDateKey]),
               let created = attrs.creationDate, created < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}
