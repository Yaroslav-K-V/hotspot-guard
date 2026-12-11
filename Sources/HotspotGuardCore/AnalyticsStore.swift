import Foundation
import Observation

/// One connectivity observation, as recorded by ``AnalyticsStore``.
///
/// Passwords are never part of a sample — the SSID alone identifies the
/// network, mirroring the ``EventLog`` rule that entries must be safe to
/// screenshot.
public struct AnalyticSample: Sendable, Codable, Equatable {
    public let timestamp: Date
    public let status: ConnectivityResult.Status
    public let latencyMilliseconds: Int?
    public let ssid: String?

    public init(
        timestamp: Date = Date(),
        status: ConnectivityResult.Status,
        latencyMilliseconds: Int? = nil,
        ssid: String? = nil
    ) {
        self.timestamp = timestamp
        self.status = status
        self.latencyMilliseconds = latencyMilliseconds
        self.ssid = ssid
    }

    /// Whether this sample counts toward uptime.
    ///
    /// `true` for a genuinely usable connection. Mirrors
    /// ``ConnectivityResult/isReachable``: a captive portal is traffic that
    /// goes nowhere, so it counts as neither uptime nor outage.
    public var isOnline: Bool {
        status == .online
    }
}

/// One reconnect attempt against a single network.
public struct NetworkAttempt: Sendable, Codable, Equatable {
    public enum Outcome: String, Sendable, Codable, Equatable {
        case success
        case captivePortal
        case notFound
        case failed
    }

    public let timestamp: Date
    public let ssid: String
    public let outcome: Outcome
    public let latencyMilliseconds: Int?

    public init(
        ssid: String,
        outcome: Outcome,
        timestamp: Date = Date(),
        latencyMilliseconds: Int? = nil
    ) {
        self.timestamp = timestamp
        self.ssid = ssid
        self.outcome = outcome
        self.latencyMilliseconds = latencyMilliseconds
    }
}

/// A maximal run of `.offline` samples: the machine had no route.
///
/// A captive portal interrupts an outage rather than extending it — the
/// radio works and the user has a clear action, which is a different
/// situation from "nothing answers". Portal samples are likewise excluded
/// from ``AnalyticsStore/uptimeFraction(since:)``.
public struct Outage: Sendable, Equatable {
    public let start: Date
    /// `nil` while the outage is still going.
    public let end: Date?
    public let sampleCount: Int

    public init(start: Date, end: Date?, sampleCount: Int) {
        self.start = start
        self.end = end
        self.sampleCount = sampleCount
    }

    /// Wall-clock downtime.
    ///
    /// Open-ended for an ongoing outage, measured to now.
    public func duration(now: Date = Date()) -> TimeInterval {
        (end ?? now).timeIntervalSince(start)
    }
}

/// Aggregate counters for one network over a window.
public struct NetworkStats: Sendable, Equatable {
    public let ssid: String
    public let checks: Int
    public let onlineChecks: Int
    public let averageLatencyMilliseconds: Int?
    public let attempts: Int
    public let successes: Int

    public init(
        ssid: String,
        checks: Int,
        onlineChecks: Int,
        averageLatencyMilliseconds: Int?,
        attempts: Int,
        successes: Int
    ) {
        self.ssid = ssid
        self.checks = checks
        self.onlineChecks = onlineChecks
        self.averageLatencyMilliseconds = averageLatencyMilliseconds
        self.attempts = attempts
        self.successes = successes
    }
}

/// Latency distribution over a window, in milliseconds.
public struct LatencySummary: Sendable, Equatable {
    public let count: Int
    public let median: Int
    public let p95: Int
    public let max: Int

    public init(count: Int, median: Int, p95: Int, max: Int) {
        self.count = count
        self.median = median
        self.p95 = p95
        self.max = max
    }
}

/// Receives analytics observations. ``AnalyticsStore`` is the real one;
/// tests substitute a spy.
@MainActor
public protocol AnalyticsRecorder {
    func record(sample: AnalyticSample)
    func record(attempt: NetworkAttempt)
    func recordGap(at timestamp: Date)
}

extension AnalyticsRecorder {
    public func recordGap(at timestamp: Date) {}
}
/// Persistent connection history: samples, attempts, and the queries that
/// turn them into uptime, outage, latency and per-network statistics.
///
/// Everything stays on this machine. A compatible JSON snapshot is supplemented
/// by a private append-only journal, periodically compacted into the snapshot.
@MainActor
@Observable
public final class AnalyticsStore: AnalyticsRecorder {
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var hasLoaded = false
    @ObservationIgnored private var preserveExistingFile = false
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var journalRecords = 0
    @ObservationIgnored private var recordsSincePrune = 0
    private static let compactEvery = 10_000
    private static let pruneEvery = 512

    /// A privacy-safe description of the most recent persistence failure.
    public private(set) var persistenceError: String?

    /// All recorded samples, oldest first.
    ///
    /// Trimmed by ``Defaults`` caps.
    public private(set) var samples: [AnalyticSample] = []
    public private(set) var attempts: [NetworkAttempt] = []
    @ObservationIgnored private var gaps: [Date] = []

    /// - Parameter directory: where `analytics.json` lives. `nil` resolves to
    ///   the app's Application Support directory; when that is unavailable
    ///   too, the store keeps everything in memory.
    public init(directory: URL? = nil) {
        let resolved = directory ?? Self.defaultDirectory()
        if let resolved {
            self.fileURL = resolved.appendingPathComponent("analytics.json")
            do {
                try FileManager.default.createDirectory(
                    at: resolved, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch {
                self.persistenceError = "Could not create the analytics directory."
            }
        } else {
            self.fileURL = nil
            self.persistenceError = "Analytics storage is unavailable."
        }
        load()
    }

    // MARK: - Recording

    public func record(sample: AnalyticSample) {
        guard sample.timestamp >= retentionCutoff else { return }
        samples.append(sample)
        recordChange(JournalEntry(sequence: 0, sample: sample))
    }

    public func record(attempt: NetworkAttempt) {
        guard attempt.timestamp >= retentionCutoff else { return }
        attempts.append(attempt)
        recordChange(JournalEntry(sequence: 0, attempt: attempt))
    }

    /// Marks the beginning of an unobserved period (sleep or monitoring stop).
    public func recordGap(at timestamp: Date) {
        guard timestamp >= retentionCutoff else { return }
        gaps.append(timestamp)
        recordChange(JournalEntry(sequence: 0, gap: timestamp))
    }

    /// Drops everything ever recorded, in memory and on disk.
    public func reset() {
        samples.removeAll()
        attempts.removeAll()
        gaps.removeAll()
        if let fileURL {
            do {
                for url in [fileURL, journalURL(for: fileURL)] {
                    if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                    }
                }
                sequence = 0
                journalRecords = 0
                recordsSincePrune = 0
                preserveExistingFile = false
                persistenceError = nil
            } catch {
                preserveExistingFile = true
                persistenceError = "Could not reset analytics history."
            }
        }
    }

    // MARK: - Queries

    /// Time-weighted fraction of observed usable time, or `nil` without decisive observed duration.
    ///
    /// Each sample applies until the next sample,
    /// a sleep/stop gap, or five minutes, whichever comes first. Unknown time
    /// and time after a gap until the next sample are excluded.
    ///
    /// Captive-portal samples are excluded from both sides: the radio works
    /// and the user has a clear action, so a portal is neither uptime (traffic
    /// goes nowhere) nor outage (reconnecting would make it worse).
    public func uptimeFraction(since: Date, now: Date = Date()) -> Double? {
        guard since < now else { return nil }
        let ordered = samples.filter { $0.timestamp <= now }.sorted { $0.timestamp < $1.timestamp }
        let orderedGaps = gaps.sorted()
        var online: TimeInterval = 0
        var observed: TimeInterval = 0
        var gapIndex = 0
        for (index, sample) in ordered.enumerated() {
            while gapIndex < orderedGaps.count && orderedGaps[gapIndex] < sample.timestamp {
                gapIndex += 1
            }
            let next = index + 1 < ordered.count ? ordered[index + 1].timestamp : now
            var end = min(next, now, sample.timestamp.addingTimeInterval(Defaults.analyticsMaximumSampleAge))
            if gapIndex < orderedGaps.count {
                end = min(end, orderedGaps[gapIndex])
            }
            let duration = max(0, end.timeIntervalSince(max(since, sample.timestamp)))
            guard sample.status != .captivePortal else { continue }
            observed += duration
            if sample.isOnline { online += duration }
        }
        return observed > 0 ? online / observed : nil
    }

    /// Observed offline runs in the window, bounded by the same unknown gaps and sample-age limit as uptime.
    ///
    /// An active run has `end == nil`.
    public func outages(since: Date, now: Date = Date()) -> [Outage] {
        guard since < now else { return [] }
        let window = samples.filter { $0.timestamp <= now }.sorted { $0.timestamp < $1.timestamp }
        let orderedGaps = gaps.sorted()
        var outages: [Outage] = []
        var runStart: Date?
        var runEnd: Date?
        var runCount = 0
        var runOngoing = false
        var gapIndex = 0

        func closeRun() {
            if let start = runStart, let end = runEnd {
                outages.append(Outage(start: start, end: runOngoing ? nil : end, sampleCount: runCount))
                runStart = nil
                runEnd = nil
                runCount = 0
                runOngoing = false
            }
        }

        for (index, sample) in window.enumerated() {
            while gapIndex < orderedGaps.count && orderedGaps[gapIndex] < sample.timestamp {
                gapIndex += 1
            }
            let next = index + 1 < window.count ? window[index + 1].timestamp : now
            let expiry = sample.timestamp.addingTimeInterval(Defaults.analyticsMaximumSampleAge)
            let gap = gapIndex < orderedGaps.count ? orderedGaps[gapIndex] : Date.distantFuture
            let end = min(next, now, expiry, gap)
            let start = max(since, sample.timestamp)
            guard end > start else { continue }
            guard sample.status == .offline else {
                closeRun()
                continue
            }
            if let previousEnd = runEnd, previousEnd < start { closeRun() }
            if runStart == nil { runStart = start }
            runEnd = end
            runCount += 1
            runOngoing = end == now && now < expiry && now < gap && index == window.count - 1
        }
        closeRun()
        return outages
    }

    /// Latency distribution over online samples in the window, or `nil` when
    /// none of them carried a latency.
    public func latencySummary(since: Date) -> LatencySummary? {
        let latencies =
            samples
            .filter { $0.timestamp >= since && $0.isOnline }
            .compactMap(\.latencyMilliseconds)
            .sorted()
        guard !latencies.isEmpty else { return nil }
        return LatencySummary(
            count: latencies.count,
            median: Self.percentile(latencies, 50),
            p95: Self.percentile(latencies, 95),
            max: latencies.last ?? 0
        )
    }

    /// One row per SSID seen in the window, ordered by check count.
    public func perNetwork(since: Date) -> [NetworkStats] {
        let windowSamples = samples.filter { $0.timestamp >= since }
        let windowAttempts = attempts.filter { $0.timestamp >= since }
        let ssids = Set(windowSamples.compactMap(\.ssid))
            .union(windowAttempts.map(\.ssid))

        return ssids.map { ssid in
            let checks = windowSamples.filter { $0.ssid == ssid }
            let latencies = checks.compactMap(\.latencyMilliseconds)
            let tries = windowAttempts.filter { $0.ssid == ssid }
            return NetworkStats(
                ssid: ssid,
                checks: checks.count,
                onlineChecks: checks.count(where: \.isOnline),
                averageLatencyMilliseconds: latencies.isEmpty
                    ? nil : latencies.reduce(0, +) / latencies.count,
                attempts: tries.count,
                successes: tries.count { $0.outcome == .success }
            )
        }
        .sorted {
            if $0.checks == $1.checks {
                return $0.ssid < $1.ssid
            }
            return $0.checks > $1.checks
        }
    }

    // MARK: - Persistence

    private struct Snapshot: Codable {
        var samples: [AnalyticSample]
        var attempts: [NetworkAttempt]
        var gaps: [Date]?
        var sequence: Int?
    }

    private struct JournalEntry: Codable {
        var sequence: Int
        var sample: AnalyticSample?
        var attempt: NetworkAttempt?
        var gap: Date?
    }

    private static func defaultDirectory() -> URL? {
        guard
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first
        else { return nil }
        return base.appendingPathComponent(
            Bundle.main.bundleIdentifier ?? "com.yaroslavkv.hotspotguard",
            isDirectory: true
        )
    }

    private func load() {
        guard !hasLoaded else { return }
        hasLoaded = true
        guard let fileURL else { return }
        do {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let data = try Data(contentsOf: fileURL)
                let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
                samples = snapshot.samples
                attempts = snapshot.attempts
                gaps = snapshot.gaps ?? []
                sequence = snapshot.sequence ?? 0
                guard sequence >= 0 else { throw PersistenceFailure.invalidJournal }
            }
            let journal = journalURL(for: fileURL)
            if FileManager.default.fileExists(atPath: journal.path) {
                let data = try Data(contentsOf: journal)
                guard data.isEmpty || data.last == 10 else { throw PersistenceFailure.invalidJournal }
                var previousJournalSequence: Int?
                for line in data.split(separator: 10) {
                    let entry = try JSONDecoder().decode(JournalEntry.self, from: Data(line))
                    guard [entry.sample != nil, entry.attempt != nil, entry.gap != nil].filter({ $0 }).count == 1
                    else { throw PersistenceFailure.invalidJournal }
                    guard entry.sequence > 0 else { throw PersistenceFailure.invalidJournal }
                    if let previousJournalSequence {
                        guard previousJournalSequence < Int.max, entry.sequence == previousJournalSequence + 1
                        else { throw PersistenceFailure.invalidJournal }
                    }
                    previousJournalSequence = entry.sequence
                    journalRecords += 1
                    guard entry.sequence > sequence else { continue }
                    guard sequence < Int.max, entry.sequence == sequence + 1 else {
                        throw PersistenceFailure.invalidJournal
                    }
                    if let sample = entry.sample { samples.append(sample) }
                    if let attempt = entry.attempt { attempts.append(attempt) }
                    if let gap = entry.gap { gaps.append(gap) }
                    sequence = entry.sequence
                    if samples.count > Defaults.analyticsSampleCap || attempts.count > Defaults.analyticsAttemptCap
                        || gaps.count > Defaults.analyticsSampleCap
                    {
                        prune()
                    }
                }
            }
            prune()
        } catch {
            preserveExistingFile = true
            persistenceError = "Could not load analytics history; the existing file was preserved."
        }
    }

    private enum PersistenceFailure: Error {
        case invalidJournal
        case cannotCreateJournal
    }

    private func journalURL(for fileURL: URL) -> URL {
        fileURL.deletingPathExtension().appendingPathExtension("journal")
    }

    private var retentionCutoff: Date {
        Date().addingTimeInterval(-Double(Defaults.analyticsRetentionDays * 86_400))
    }

    private func recordChange(_ entry: JournalEntry) {
        recordsSincePrune += 1
        if recordsSincePrune >= Self.pruneEvery || samples.count > Defaults.analyticsSampleCap
            || attempts.count > Defaults.analyticsAttemptCap || gaps.count > Defaults.analyticsSampleCap
        {
            prune()
            recordsSincePrune = 0
        }
        save(entry)
    }

    private func save(_ original: JournalEntry) {
        guard let fileURL, !preserveExistingFile else { return }
        do {
            guard sequence < Int.max else { throw PersistenceFailure.invalidJournal }
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                try writeSnapshot(to: fileURL, sequence: sequence + 1)
                sequence += 1
                persistenceError = nil
                return
            }
            var entry = original
            entry.sequence = sequence + 1
            var data = try JSONEncoder().encode(entry)
            data.append(10)
            let journal = journalURL(for: fileURL)
            if !FileManager.default.fileExists(atPath: journal.path) {
                guard
                    FileManager.default.createFile(
                        atPath: journal.path, contents: nil, attributes: [.posixPermissions: 0o600])
                else { throw PersistenceFailure.cannotCreateJournal }
            }
            let handle = try FileHandle(forWritingTo: journal)
            defer { try? handle.close() }
            try handle.seekToEnd()
            do {
                try handle.write(contentsOf: data)
            } catch {
                // A short write may leave an incomplete line; never append to it.
                preserveExistingFile = true
                throw error
            }
            sequence = entry.sequence
            journalRecords += 1
            persistenceError = nil
            if journalRecords >= Self.compactEvery {
                try writeSnapshot(to: fileURL, sequence: sequence)
                try Data().write(to: journal, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
                journalRecords = 0
            }
        } catch {
            // A failed operation may have written some or all of its data. Do
            // not append later records with an ambiguous or missing sequence.
            preserveExistingFile = true
            persistenceError = "Could not save analytics history."
        }
    }

    private func writeSnapshot(to fileURL: URL, sequence: Int) throws {
        let data = try JSONEncoder().encode(
            Snapshot(samples: samples, attempts: attempts, gaps: gaps, sequence: sequence))
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private func prune() {
        let cutoff = retentionCutoff
        samples.removeAll { $0.timestamp < cutoff }
        attempts.removeAll { $0.timestamp < cutoff }
        gaps.removeAll { $0 < cutoff }
        if samples.count > Defaults.analyticsSampleCap {
            samples.removeFirst(min(samples.count, samples.count - Defaults.analyticsSampleCap + Self.pruneEvery))
        }
        if attempts.count > Defaults.analyticsAttemptCap {
            attempts.removeFirst(min(attempts.count, attempts.count - Defaults.analyticsAttemptCap + Self.pruneEvery))
        }
        if gaps.count > Defaults.analyticsSampleCap {
            gaps.removeFirst(min(gaps.count, gaps.count - Defaults.analyticsSampleCap + Self.pruneEvery))
        }
    }

    /// Nearest-rank percentile over an already sorted array.
    private static func percentile(_ sorted: [Int], _ percent: Int) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let rank = max(1, Int(ceil(Double(percent) / 100 * Double(sorted.count))))
        return sorted[min(rank - 1, sorted.count - 1)]
    }
}
