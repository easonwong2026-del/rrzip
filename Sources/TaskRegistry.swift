// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Darwin
import Foundation
import os

/// 每个任务独立占位，子进程退出后仍保留占位，供引擎回退或密码重试使用。
enum TaskRegistry {
    private struct State: Sendable {
        var claimed: Set<UUID> = []
        var processes: [UUID: Process] = [:]
        var cancelledIDs: Set<UUID> = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    private static func withState<T: Sendable>(_ body: @Sendable (inout State) -> T) -> T {
        state.withLock(body)
    }

    static func claim(_ id: UUID) throws {
        let rejected = withState { state in
            if state.cancelledIDs.remove(id) != nil { return true }
            state.claimed.insert(id)
            return false
        }
        if rejected { throw ArchiveError.cancelled }
    }

    static func begin(_ process: Process, for id: UUID) {
        let terminate = withState { state in
            guard state.claimed.contains(id) else { return false }
            state.processes[id] = process
            return state.cancelledIDs.contains(id)
        }
        if terminate { terminateWithFallback(process) }
    }

    static func endProcess(_ process: Process, for id: UUID) {
        withState { state in
            if state.processes[id] === process { state.processes[id] = nil }
        }
    }

    static func release(_ id: UUID) {
        let leftover = withState { state in
            state.cancelledIDs.remove(id)
            state.claimed.remove(id)
            return state.processes.removeValue(forKey: id)
        }
        if let leftover { terminateWithFallback(leftover) }
    }

    static func cancel(_ id: UUID) {
        let target = withState { state -> Process? in
            guard state.cancelledIDs.insert(id).inserted else { return nil }
            return state.processes[id]
        }
        if let target { terminateWithFallback(target) }
    }

    /// Process 保持到宽限期结束，只升级仍在运行的同一个子进程。
    private static func terminateWithFallback(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0) {
            if process.isRunning { _ = kill(pid, SIGKILL) }
        }
    }

    static func wasCancelled(_ id: UUID) -> Bool {
        withState { $0.claimed.contains(id) && $0.cancelledIDs.contains(id) }
    }

    static func checkCancellation(_ id: UUID?) throws {
        if let id, wasCancelled(id) { throw ArchiveError.cancelled }
    }

    // 测试用
    static var currentOwner: UUID? { withState { $0.claimed.count == 1 ? $0.claimed.first : nil } }
    static var pendingCancel: UUID? { withState { $0.cancelledIDs.first } }
    static var hasProcess: Bool { withState { !$0.processes.isEmpty } }
    static func hasProcess(for id: UUID) -> Bool { withState { $0.processes[id] != nil } }
}
