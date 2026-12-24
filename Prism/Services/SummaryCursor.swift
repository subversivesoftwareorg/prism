import Foundation

/// Decides what the next traffic summary covers, so that back-to-back
/// summaries (scheduled, manual, or any mix) never count a request twice and
/// never skip one.
///
/// Summaries cover consecutive half-open periods `[start, end)`. `end` is the
/// moment the summary is taken and `start` is where the previous summary
/// ended, so the periods tile time with no gap and no overlap. A request
/// stamped exactly at a boundary belongs to the later summary. The first
/// summary ever starts at the oldest captured request. After a restart the
/// cursor is seeded from the saved summaries, so the next period still starts
/// where the last saved one ended.
///
/// Which requests are new is decided by identity, not by timestamp alone: the
/// cursor remembers which captured requests it has already handed out. That
/// keeps counts exact when the wall clock is set back (timestamps repeat), and
/// a request stamped just before a summary but recorded just after it goes to
/// the next summary instead of being lost. This relies on the recorder being
/// in-memory and empty at launch, so nothing it holds after a restart has been
/// summarized yet.
///
/// The cursor can only hand out what the recorder still holds. A request that
/// ages out of the recorder's one-hour window before any summary runs is not
/// counted.
struct SummaryCursor {

    /// Where the next summary's period starts: the end of the latest summary.
    private(set) var boundary: Date?

    /// Requests already counted by a summary, limited to those the recorder
    /// still holds. The recorder only ever drops requests, never re-adds them,
    /// so forgetting an ID it no longer has is safe.
    private var summarizedIDs: Set<UUID> = []

    init(previousEnd: Date?) {
        boundary = previousEnd
    }

    /// Resumes after the latest of `summaries`, such as the ones saved before
    /// a restart.
    init(resumingAfter summaries: [TrafficSummary]) {
        self.init(previousEnd: summaries.map(\.periodEnd).max())
    }

    /// Picks the requests for the next summary out of a recorder snapshot and
    /// moves the cursor past them. Returns nil, and leaves the cursor where it
    /// was, when nothing new has been captured; the next summary then covers
    /// the longer period with no gap.
    mutating func next(
        from snapshot: [ProxyRequest],
        now: Date
    ) -> (period: Range<Date>, requests: [ProxyRequest])? {
        let alreadyCounted = summarizedIDs
        // Half-open at the end: a request stamped at or after `now` waits for
        // the next summary.
        let fresh = snapshot.filter { !alreadyCounted.contains($0.id) && $0.timestamp < now }
        guard let earliest = fresh.lazy.map(\.timestamp).min() else { return nil }

        let start: Date
        if let boundary, boundary <= now {
            start = boundary
        } else {
            // No earlier summary, or the clock was set back past the last
            // boundary and `boundary..<now` would run backwards. Start at the
            // oldest request not yet counted.
            start = earliest
        }

        boundary = now
        summarizedIDs = Set(
            snapshot.lazy
                .filter { alreadyCounted.contains($0.id) || $0.timestamp < now }
                .map(\.id)
        )
        return (start..<now, fresh)
    }
}
