import Testing
import Foundation
@testable import Prism

@Suite("SummaryCursor")
struct SummaryCursorTests {

    // A fixed, whole-second reference time. Saved summaries keep whole-second
    // dates, so the restart test can compare boundaries exactly.
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func at(_ offset: TimeInterval) -> Date {
        t0.addingTimeInterval(offset)
    }

    private func request(at offset: TimeInterval, host: String = "example.com") -> ProxyRequest {
        ProxyRequest(timestamp: at(offset), method: "GET", host: host, port: 80, isEncrypted: false)
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// Advances the cursor and requires that it produced a summary.
    private func take(
        _ cursor: inout SummaryCursor,
        from snapshot: [ProxyRequest],
        now: Date,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> (period: Range<Date>, requests: [ProxyRequest]) {
        let next = cursor.next(from: snapshot, now: now)
        return try #require(next, sourceLocation: sourceLocation)
    }

    @Test("The first summary starts at the oldest captured request")
    func firstRun() throws {
        var cursor = SummaryCursor(previousEnd: nil)
        let snapshot = [request(at: 10), request(at: 20), request(at: 30)]

        let next = try take(&cursor, from: snapshot, now: at(60))

        #expect(next.period == at(10)..<at(60))
        #expect(next.requests.count == 3)
        #expect(cursor.boundary == at(60))
    }

    @Test("Back-to-back summaries share a boundary and count each request once")
    func backToBack() throws {
        var cursor = SummaryCursor(previousEnd: nil)
        var snapshot = [request(at: 0), request(at: 100), request(at: 200)]

        // A manual run, then the hourly timer while the recorder still holds
        // everything the manual run saw.
        let manual = try take(&cursor, from: snapshot, now: at(300))
        snapshot += [request(at: 400), request(at: 500)]
        let scheduled = try take(&cursor, from: snapshot, now: at(3600))

        #expect(manual.period.upperBound == scheduled.period.lowerBound)
        #expect(manual.requests.count == 3)
        #expect(scheduled.requests.count == 2)
        #expect(Set(manual.requests.map(\.id)).isDisjoint(with: scheduled.requests.map(\.id)))
    }

    @Test("A request stamped exactly at the boundary belongs to the later summary")
    func boundaryIsHalfOpen() throws {
        var cursor = SummaryCursor(previousEnd: nil)
        let early = request(at: 50)
        let onBoundary = request(at: 100)
        let snapshot = [early, onBoundary]

        let first = try take(&cursor, from: snapshot, now: at(100))
        #expect(first.requests.map(\.id) == [early.id])
        #expect(!first.period.contains(onBoundary.timestamp))

        let second = try take(&cursor, from: snapshot, now: at(200))
        #expect(second.requests.map(\.id) == [onBoundary.id])
        #expect(second.period.contains(onBoundary.timestamp))
    }

    @Test("With nothing new there is no summary, and the next one leaves no gap")
    func nothingNew() throws {
        var cursor = SummaryCursor(previousEnd: nil)
        let snapshot = [request(at: 10)]
        let first = try take(&cursor, from: snapshot, now: at(60))

        let empty = cursor.next(from: snapshot, now: at(120))
        #expect(empty == nil)
        #expect(cursor.boundary == first.period.upperBound)

        let later = try take(&cursor, from: snapshot + [request(at: 150)], now: at(180))
        #expect(later.period == first.period.upperBound..<at(180))
        #expect(later.requests.count == 1)
    }

    @Test("After a restart the next period starts where the last saved summary ended")
    func restart() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // First launch: summarize and save.
        do {
            let summarizer = TrafficSummarizer(analyzer: PrivacyAnalyzer(), directory: directory)
            var cursor = SummaryCursor(previousEnd: nil)
            let next = try take(&cursor, from: [request(at: 10), request(at: 20)], now: at(3600))
            summarizer.save(summarizer.summarize(next.requests, period: next.period))
        }

        // Second launch: the recorder starts empty and the cursor is seeded from
        // what was saved, as ProxyStore.init does.
        let summarizer = TrafficSummarizer(analyzer: PrivacyAnalyzer(), directory: directory)
        let saved = summarizer.loadSummaries()
        #expect(saved.count == 1)
        var cursor = SummaryCursor(resumingAfter: saved)
        #expect(cursor.boundary == at(3600))

        let next = try take(&cursor, from: [request(at: 7200)], now: at(7300))
        #expect(next.period == at(3600)..<at(7300))
        #expect(next.requests.count == 1)
    }

    @Test("Setting the clock back neither recounts nor drops traffic")
    func clockSetBack() throws {
        var cursor = SummaryCursor(previousEnd: nil)
        let counted = [request(at: 0), request(at: 1000)]
        let first = try take(&cursor, from: counted, now: at(1800))
        #expect(first.requests.count == 2)

        // Recorded after the first summary, before the clock change.
        let beforeChange = request(at: 1900)
        // The clock is then set back past the boundary, so new traffic carries
        // times the first summary already covered.
        let afterChange = [request(at: 600), request(at: 700)]
        let snapshot = counted + [beforeChange] + afterChange

        let second = try take(&cursor, from: snapshot, now: at(800))
        #expect(Set(second.requests.map(\.id)) == Set(afterChange.map(\.id)))
        #expect(second.period == at(600)..<at(800))

        // Once the clock passes the old times again, the request stamped 1900
        // is counted, and nothing from the first summary comes back.
        let third = try take(&cursor, from: snapshot, now: at(2400))
        #expect(third.requests.map(\.id) == [beforeChange.id])
        #expect(third.period == at(800)..<at(2400))
    }

    @Test("Setting the clock forward only lengthens the period")
    func clockSetForward() throws {
        var cursor = SummaryCursor(previousEnd: nil)
        let counted = request(at: 0)
        let first = try take(&cursor, from: [counted], now: at(100))

        let day: TimeInterval = 86_400
        let afterChange = request(at: day + 50)
        let second = try take(&cursor, from: [counted, afterChange], now: at(day + 100))

        #expect(second.period == first.period.upperBound..<at(day + 100))
        #expect(second.requests.map(\.id) == [afterChange.id])
    }

    @Test("A request stamped just before a summary but recorded after it is not lost")
    func lateArrival() throws {
        var cursor = SummaryCursor(previousEnd: nil)
        let counted = request(at: 0)
        let first = try take(&cursor, from: [counted], now: at(100))

        let straggler = request(at: 99.999)
        let second = try take(&cursor, from: [counted, straggler], now: at(200))

        #expect(second.requests.map(\.id) == [straggler.id])
        #expect(second.period.lowerBound == first.period.upperBound)
    }

    @Test("Manual then scheduled runs over a live recorder count each request once")
    func endToEndWithRecorder() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = TrafficRecorder()
        let summarizer = TrafficSummarizer(analyzer: PrivacyAnalyzer(), directory: directory)
        var cursor = SummaryCursor(previousEnd: nil)
        // Recent enough that the recorder's one-hour pruning keeps everything.
        let base = Date().addingTimeInterval(-600)

        for i in 0..<3 {
            recorder.record(ProxyRequest(timestamp: base.addingTimeInterval(Double(i)),
                                         method: "GET", host: "a.example", port: 80, isEncrypted: false))
        }
        let manualBatch = try take(&cursor, from: recorder.snapshot(), now: base.addingTimeInterval(50))
        let manual = summarizer.summarize(manualBatch.requests, period: manualBatch.period)

        for i in 0..<2 {
            recorder.record(ProxyRequest(timestamp: base.addingTimeInterval(100 + Double(i)),
                                         method: "GET", host: "b.example", port: 80, isEncrypted: false))
        }
        let scheduledBatch = try take(&cursor, from: recorder.snapshot(), now: base.addingTimeInterval(300))
        let scheduled = summarizer.summarize(scheduledBatch.requests, period: scheduledBatch.period)

        #expect(manual.totalRequests + scheduled.totalRequests == 5)
        #expect(manual.periodEnd == scheduled.periodStart)
    }
}

@Suite("TrafficSummarizer periods and persistence")
struct TrafficSummarizerPeriodTests {

    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-tests-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("The summary period is the window it was given, not its requests' span")
    func periodComesFromWindow() {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let summarizer = TrafficSummarizer(analyzer: PrivacyAnalyzer(), directory: directory)
        let requests = [
            ProxyRequest(timestamp: t0.addingTimeInterval(100), method: "GET", host: "a.example", port: 80, isEncrypted: false),
            ProxyRequest(timestamp: t0.addingTimeInterval(200), method: "GET", host: "a.example", port: 80, isEncrypted: false),
        ]
        let period = t0..<t0.addingTimeInterval(3600)

        let summary = summarizer.summarize(requests, period: period)

        #expect(summary.periodStart == period.lowerBound)
        #expect(summary.periodEnd == period.upperBound)
    }

    @Test("Summaries that start within the same second are saved as separate files")
    func sameSecondStartsDoNotCollide() {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let summarizer = TrafficSummarizer(analyzer: PrivacyAnalyzer(), directory: directory)
        let start = t0.addingTimeInterval(0.1)
        let request = ProxyRequest(timestamp: start, method: "GET", host: "a.example", port: 80, isEncrypted: false)

        summarizer.save(summarizer.summarize([request], period: start..<start.addingTimeInterval(0.2)))
        summarizer.save(summarizer.summarize([request], period: start.addingTimeInterval(0.2)..<start.addingTimeInterval(0.5)))

        #expect(summarizer.loadSummaries().count == 2)
    }
}
