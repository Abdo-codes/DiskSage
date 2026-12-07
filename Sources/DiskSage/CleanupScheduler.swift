import Foundation

/// Owns scheduling and log order. Workers only delete targets already authorized by a durable log event.
struct CleanupScheduler {
    let service: CleanupService
    let candidates: [CleanupCandidate]
    let trigger: CleanupTrigger
    let updates: AsyncStream<CleanupProgress>.Continuation

    private struct Completed: Sendable {
        let index: Int
        let result: CleanupItemResult
    }

    func run() async -> CleanupReport {
        let runID = UUID()
        let before = CleanupDiskSpace.read()
        let entries = ParallelCleanupEntries(updates: updates)
        let batchContext = CleanupBatchContext()
        var results: [Int: CleanupItemResult] = [:]
        var loggingError: String?
        do {
            try service.writeEvent(CleanupLogEvent(runID: runID, trigger: trigger, event: .started,
                freeSpaceBefore: before, candidateCount: candidates.count))
        } catch { loggingError = logFailure(error) }

        await withTaskGroup(of: Completed.self) { group in
            var pending = Self.executionOrder(for: candidates)
            var active = Set<Int>()
            while !pending.isEmpty || !active.isEmpty {
                while loggingError == nil, active.count < service.maximumWorkers,
                      let offset = readyOffset(pending: pending, active: active) {
                    let index = pending.remove(at: offset)
                    let candidate = candidates[index]
                    do {
                        try service.writeEvent(CleanupLogEvent(runID: runID, trigger: trigger, event: .itemStarted,
                            path: candidate.url.path, name: candidate.name))
                    } catch {
                        loggingError = logFailure(error)
                        break
                    }
                    active.insert(index)
                    updates.yield(.started(candidate, completed: results.count, total: candidates.count))
                    group.addTask {
                        await withCheckedContinuation { continuation in
                            DispatchQueue.global(qos: trigger == .automatic || trigger == .scheduled ? .utility : .userInitiated).async {
                                let counter = CleanupEntryCounter { entries.record(index: index, count: $0) }
                                let result: CleanupItemResult
                                do {
                                    let removal = try service.remove(candidate, context: batchContext) { counter.recordRemoved() }
                                    result = CleanupItemResult(candidate: candidate, removedBytes: removal?.removedBytes ?? candidate.size,
                                                               errorDescription: nil, note: removal?.note)
                                } catch let error as PartialCleanupFailure {
                                    result = CleanupItemResult(candidate: candidate, removedBytes: error.removedBytes, errorDescription: error.localizedDescription)
                                } catch {
                                    result = CleanupItemResult(candidate: candidate, removedBytes: 0, errorDescription: error.localizedDescription)
                                }
                                if (result.succeeded || result.removedBytes > 0),
                                   let session = ClaudeSessionActivity.session(containing: candidate.url) {
                                    let parentURL = CleanupPath.fileURL(candidate.url).deletingLastPathComponent()
                                    if let snapshot = FolderSurvey.DirectoryTimestampSnapshot(url: parentURL) {
                                        batchContext.recordCleanedSessionParent(parentURL.path, snapshot: snapshot, forSession: session.path)
                                    }
                                }
                                counter.flush()
                                continuation.resume(returning: Completed(index: index, result: result))
                            }
                        }
                    }
                }
                guard !active.isEmpty, let completed = await group.next() else { break }
                if completed.result.succeeded,
                   completed.result.candidate.deletionMode == .item || completed.result.candidate.deletionMode == .projectCache {
                    batchContext.recordDeletedItem(completed.result.candidate.url)
                }
                active.remove(completed.index)
                results[completed.index] = completed.result
                entries.publish()
                updates.yield(.finished(completed.result, completed: results.count, total: candidates.count))
                do {
                    try service.writeEvent(CleanupLogEvent(runID: runID, trigger: trigger, event: .itemFinished,
                        path: completed.result.candidate.url.path, name: completed.result.candidate.name,
                        succeeded: completed.result.succeeded, message: completed.result.errorDescription ?? completed.result.note,
                        estimatedRemovedBytes: completed.result.removedBytes))
                } catch { if loggingError == nil { loggingError = logFailure(error) } }
            }
        }
        var report = CleanupReport(items: results.keys.sorted().compactMap { results[$0] }, freeSpaceBefore: before,
            freeSpaceAfter: CleanupDiskSpace.read(), loggingError: loggingError, removedEntryCount: entries.total)
        do {
            try service.writeEvent(CleanupLogEvent(runID: runID, trigger: trigger, event: .finished,
                succeeded: report.failures.isEmpty && loggingError == nil, message: loggingError,
                estimatedRemovedBytes: report.estimatedRemovedBytes, actualRecoveredBytes: report.actualRecoveredBytes,
                freeSpaceBefore: before, freeSpaceAfter: report.freeSpaceAfter, candidateCount: results.count,
                failedCount: report.failures.count, removedEntryCount: entries.total))
        } catch { report.loggingError = "Cleanup summary could not be logged: \(error.localizedDescription)" }
        return report
    }

    private func readyOffset(pending: [Int], active: Set<Int>) -> Int? {
        for (offset, index) in pending.enumerated() {
            // Preserve executionOrder for overlapping paths and global simulator operations.
            let predecessors = Array(active) + Array(pending.prefix(offset))
            if !predecessors.contains(where: { Self.conflicts(candidates[index], candidates[$0]) }) { return offset }
        }
        return nil
    }

    static func executionOrder(for candidates: [CleanupCandidate]) -> [Int] {
        var order = Array(candidates.indices)
        let deferred = order.filter { second in
            order.contains { first in mustRunBefore(candidates[first], candidates[second]) }
        }
        for target in deferred {
            guard let currentOffset = order.firstIndex(of: target),
                  let lastDependencyOffset = order.lastIndex(where: { mustRunBefore(candidates[$0], candidates[target]) }),
                  lastDependencyOffset > currentOffset else { continue }
            order.remove(at: currentOffset)
            order.insert(target, at: lastDependencyOffset)
        }
        return order
    }

    static func mustRunBefore(_ first: CleanupCandidate, _ second: CleanupCandidate) -> Bool {
        guard second.deletionMode == .generatedFiles,
              first.deletionMode == .item || first.deletionMode == .projectCache else {
            return false
        }
        let child = CleanupPath.fileURL(first.url).path.precomposedStringWithCanonicalMapping.lowercased()
        let parent = CleanupPath.fileURL(second.url).path.precomposedStringWithCanonicalMapping.lowercased()
        return child.hasPrefix(parent + "/")
    }

    static func conflicts(_ lhs: CleanupCandidate, _ rhs: CleanupCandidate) -> Bool {
        if lhs.deletionMode == .simulatorDevices || rhs.deletionMode == .simulatorDevices { return true }
        // CoreSimulator handles one device or runtime delete at a time more reliably.
        let simulatorModes: Set<DeletionMode> = [.simulatorDevice, .simulatorRuntime]
        if simulatorModes.contains(lhs.deletionMode) && simulatorModes.contains(rhs.deletionMode) { return true }
        if lhs.identity.device != 0, lhs.identity == rhs.identity { return true }
        if let lhsSession = ClaudeSessionActivity.session(containing: lhs.url),
           let rhsSession = ClaudeSessionActivity.session(containing: rhs.url),
           CleanupPath.fileURL(lhsSession).path == CleanupPath.fileURL(rhsSession).path {
            return true
        }
        // Conservative on both case-sensitive and case-insensitive volumes; never resolve symlinks to schedule work.
        let a = lhs.url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
        let b = rhs.url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    private func logFailure(_ error: Error) -> String {
        "Cleanup stopped scheduling new targets because its log could not be written. Already-started targets finish: \(error.localizedDescription)"
    }
}

private enum CleanupDiskSpace {
    static func read() -> Int64 {
        let values = try? URL(fileURLWithPath: "/System/Volumes/Data")
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }
}
