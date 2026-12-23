import Foundation
import MTPKit
import Observation

/// Runs copies one after another, because the phone can only do one thing at a time, and adds
/// them up into a single progress bar.
@MainActor @Observable
final class TransferQueue {
    typealias Work = @Sendable (@escaping TransferReport) async throws -> [TransferFailure]

    private struct Job {
        let title: String
        let toPhone: Bool
        let files: Int
        let bytes: Int64
        let work: Work
        let completion: (@MainActor ((any Error)?) -> Void)?
    }

    private(set) var isActive = false
    private(set) var isCancelling = false
    private(set) var toPhone = false
    private(set) var currentName = ""
    private(set) var doneFiles = 0
    private(set) var totalFiles = 0
    private(set) var doneBytes: Int64 = 0
    private(set) var totalBytes: Int64 = 0
    private(set) var bytesPerSecond: Double?
    var failures: [TransferFailure] = []

    @ObservationIgnored var onFinish: () -> Void = {}
    private var waiting: [Job] = []
    private var current: Task<[TransferFailure], any Error>?
    private var speedWindow = (start: ContinuousClock.now, bytes: Int64(0))

    /// `files` and `bytes` are what is known so far. The work corrects them once it has looked inside folders.
    func add(
        _ title: String, toPhone: Bool, files: Int, bytes: Int64,
        completion: (@MainActor ((any Error)?) -> Void)? = nil, work: @escaping Work
    ) {
        totalFiles += files
        totalBytes += bytes
        waiting.append(Job(title: title, toPhone: toPhone, files: files, bytes: bytes, work: work, completion: completion))
        guard !isActive else { return }
        isActive = true
        failures = []
        Task { await run() }
    }

    func cancel() {
        guard isActive else { return }
        isCancelling = true
        current?.cancel()
    }

    private func run() async {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Copying files")
        speedWindow = (.now, 0)
        while !waiting.isEmpty {
            let job = waiting.removeFirst()
            if isCancelling {
                job.completion?(CancellationError())
                continue
            }
            toPhone = job.toPhone
            currentName = job.title
            let task = Task {
                try await job.work { update in Task { @MainActor in self.apply(update, to: job) } }
            }
            current = task
            do {
                let failed = try await task.value
                failures += failed
                job.completion?(failed.first.map { NSError(domain: "Ferry", code: 1, userInfo: [NSLocalizedDescriptionKey: $0.message]) })
            } catch {
                job.completion?(error)
                if error is CancellationError { continue }
                // Disconnected, out of space and so on. What's still waiting would fail the same way.
                failures.append(TransferFailure(name: currentName, message: error.localizedDescription))
                waiting.forEach { $0.completion?(error) }
                waiting = []
            }
        }
        ProcessInfo.processInfo.endActivity(activity)
        current = nil
        isActive = false
        isCancelling = false
        (doneFiles, totalFiles, doneBytes, totalBytes, bytesPerSecond) = (0, 0, 0, 0, nil)
        onFinish()
    }

    private func apply(_ update: TransferUpdate, to job: Job) {
        guard isActive else { return }
        switch update {
        case .planned(let files, let bytes):
            totalFiles += files - job.files
            totalBytes += bytes - job.bytes
        case .started(let name): currentName = name
        case .finishedFile: doneFiles += 1
        case .moved(let bytes):
            doneBytes += bytes
            speedWindow.bytes += bytes
            let elapsed = (ContinuousClock.now - speedWindow.start) / .seconds(1)
            if elapsed >= 1 {
                let rate = Double(speedWindow.bytes) / elapsed
                bytesPerSecond = bytesPerSecond.map { $0 * 0.7 + rate * 0.3 } ?? rate
                speedWindow = (.now, 0)
            }
        }
    }

    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }

    /// "1.2 GB of 4 GB, 38 MB/s, about 2 minutes left"
    var detail: String {
        var parts = ["\(format(doneBytes)) of \(format(totalBytes))"]
        if let bytesPerSecond, bytesPerSecond > 1000 {
            parts.append("\(format(Int64(bytesPerSecond)))/s")
            let left = Double(totalBytes - doneBytes) / bytesPerSecond
            if left > 5 {
                let time = Duration.seconds(left).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 1))
                parts.append("about \(time) left")
            }
        }
        return parts.joined(separator: ", ")
    }

    private func format(_ bytes: Int64) -> String { max(0, bytes).formatted(.byteCount(style: .file)) }
}
