// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import Foundation
import SwiftUI

extension ArchiveModel {
    // MARK: 任务队列
    //
    // 主窗口的队列按顺序运行，批量面板的子进程另按各自的任务 ID 跟踪。
    // 这里只负责「排队 + 状态 + 取消 + 延迟显示」，
    // 压缩、解压的具体逻辑仍留在各自方法里，不搬动。

    /// 正在跑 + 排队中的任务数
    var pendingJobCount: Int { (job != nil || passwordRequest != nil ? 1 : 0) + jobQueue.count }
    var hasPendingWindowWork: Bool { pendingJobCount > 0 || activeInstallation != nil }

    /// 有没有还没收尾的活：队列任务，或预览解压 / 缩略图这类临时写入。
    /// ⌘Q 要不要拦下来问一句，看的就是它。
    var hasUnfinishedWork: Bool {
        hasPendingWindowWork || ScratchUsage.shared.isWorking
    }

    /// 提交一个任务。前一个没跑完就排队。
    /// 退出等待期间直接拒绝：此时再塞进来的任务没人等它，退出也不会为它延后。
    func submitJob(title: String, detail: String,
                   work: @escaping @MainActor (UUID) async -> JobResult) {
        guard !isTerminating else {
            status = "正在退出，未提交新任务"
            return
        }
        jobQueue.append(PendingJob(id: UUID(), title: title, detail: detail, work: work))
        queuedCount = jobQueue.count
        // 当前任务已经在跑时，卡片上的「还有 N 个」要跟着涨
        job?.queued = jobQueue.count
        pumpJobs()
    }

    /// 只取消当前任务。串行执行保证 TaskRegistry 里的进程就是它，
    /// 不会出现「两个任务同时跑、取消关错进程」。
    func cancelJob() {
        guard let job else { return }
        status = "正在取消…"
        // 带 ID：只终止这个任务的进程。批量/预览那些临时进程不归队列管，
        // 不会被这里误杀。
        TaskRegistry.cancel(job.id)
    }

    /// 执行体在后台线程回调，切回主线程写进对应任务。
    /// 带 ID 是为了丢弃上一个任务迟到的进度。
    nonisolated func reportProgress(_ value: Double, for id: UUID) {
        Task { @MainActor in
            guard job?.id == id else { return }
            job?.fraction = value
        }
    }

    private func pumpJobs() {
        guard !jobBusy, !jobQueue.isEmpty else { return }
        jobBusy = true
        let next = jobQueue.removeFirst()
        queuedCount = jobQueue.count

        do {
            // 提交后、进程启动前就被取消的情况，在这里拦下来，连进程都不启动
            try TaskRegistry.claim(next.id)
        } catch {
            // 还没开始执行就被取消：work 根本没跑，状态得在这里收
            jobBusy = false
            status = "已取消"
            finishJob(.cancelled)
            return
        }

        job = TaskJob(id: next.id, title: next.title, detail: next.detail, queued: jobQueue.count)
        isLoading = true

        jobVisible = false
        jobReveal?.cancel()
        jobReveal = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled, self.job?.id == next.id else { return }
            withAnimation(.easeOut(duration: 0.18)) { self.jobVisible = true }
        }

        Task {
            let result = await next.work(next.id)
            self.finishJob(result)
        }
    }

    private func finishJob(_ result: JobResult) {
        jobReveal?.cancel()
        jobReveal = nil
        jobVisible = false
        let finishedID = job?.id
        job = nil
        jobBusy = false

        // 任务到此结束，才释放进程归属。子进程退出时只注销那一个进程
        // （见 TaskRegistry.endProcess），否则加密解压的第二次重试就取消不了了。
        if let finishedID { TaskRegistry.release(finishedID) }

        if case .failed(let message) = result {
            errorMessage = message
            // 状态文案由执行体自己写（「压缩失败」「打包失败」「解压失败」），
            // 这里再盖一个「失败」只会把话说得更含糊
        }
        // 队列里还有就接着跑
        pumpJobs()
        // 忙碌状态由队列决定：还有下一个就继续转，全部跑完才停。
        // 让每个任务自己复位会在排队时提前把 spinner 关掉。
        isLoading = job != nil

        notifyWorkDrainedIfNeeded()
        if windowClosed, !hasPendingWindowWork { onClosedJobDrained?() }
    }

    /// 退出流程的「排空」判定：队列空了、且没有正在写的正式文件，才通知一次。
    /// 原地编辑与访达服务不走队列，所以不能只看 job。
    func notifyWorkDrainedIfNeeded() {
        guard isTerminating, pendingJobCount == 0 else { return }
        guard FormalWriteLedger.shared.isEmpty else { return }
        let drained = onWorkDrained
        onWorkDrained = nil
        drained?()
    }
}

// MARK: - 退出协调

/// 退出流程真正动手的地方。判定与顺序都在 `TerminationCoordinator` 里，
/// 这里只负责「按模型当前的队列做」：
/// - 等待：只禁新任务，队列照旧往下跑
/// - 取消：清空队列 + 终止当前子进程，但**等执行体自己收尾**
///   （压缩要跑 `writeArchive` 的临时文件清理，暂存打包要跑 staging 的 defer）
extension ArchiveModel: TerminationHost {
    var isWritingScratch: Bool { ScratchUsage.shared.isWorking }
    var formalWrites: FormalWriteSummary { FormalWriteLedger.shared.summary() }

    func beginTerminationWait() {
        isTerminating = true
    }

    func cancelWorkForTermination() {
        cancelWindowWork(cancelInstallation: true)
        cancelFinderTask?()
    }

    func cancelWindowWork(cancelInstallation: Bool = false) {
        isTerminating = true
        if cancelInstallation { activeInstallation?.cancelInstall() }
        activeInstallation?.stopExitConfirmation()

        // 1. 排队的一条都不许再启动。清完 pumpJobs 就没有下家
        jobQueue.removeAll()
        queuedCount = 0
        job?.queued = 0

        // 2. 卡在密码输入上的任务要先放走：continuation 一直挂着，
        //    这个任务永远不会结束，退出就会卡死在「等待收尾」。
        if passwordRequest != nil || activePasswordPrompt != nil || !passwordPromptQueue.isEmpty {
            cancelAllPasswordPrompts()
        }

        // 3. 正在跑的交给 TaskRegistry 终止子进程。这里不能直接退进程：
        //    压缩正在写临时文件、暂存打包正在写 staging 目录，
        //    要等执行体捕获取消、自己把 defer 清理跑完。
        guard let job else {
            notifyWorkDrainedIfNeeded()
            return
        }
        status = "正在取消…"
        TaskRegistry.cancel(job.id)
    }

    func resumeAfterAbortedTermination() {
        isTerminating = false
    }

    func closeWindow() {
        guard !windowClosed else { return }
        windowClosed = true
        routeOpen = nil
        passwordFromOtherWindows = nil
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        openingArchive = nil
        openingPhase = nil
        trail = []
        cancelWindowWork()
        payloads.close()
    }
}
