// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  FinderService.swift
//  rrzip
//
//  访达右键「服务」的执行体。
//
//  这条路径以前直接起 Task（甚至同步跑在主线程上），既不在任务队列里，
//  也没有任何归属，⌘Q 时完全看不见它。现在统一收进 FormalWriteLedger：
//  调用即登记（同步），结束后注销；退出协调对这类工作只等不杀。
//
//  压缩一律走 ArchiveWriter.writeArchive：先写隐藏的临时文件，成功后再原子发布到可用的名称，
//  所以中途失败 / 退出不会在用户目录里留下半截 ZIP。
//  解压保持原语义：同名文件跳过，取消时已写出的部分文件留在目标目录，如实上报。
//

import Foundation

/// 访达「分别压缩」的结果：成功的产物和失败的源文件
struct FinderCompressOutcome: Sendable {
    var made: [URL] = []
    var failed: [String] = []
    /// 退出流程已接管，这次请求没有执行（不弹窗，不算失败）
    var rejected = false
}

/// 访达「解压」的单项失败：逐项给出可展示的原因（密码 / 许可 / 损坏 / 取消）。
struct FinderExtractFailure: Sendable, Equatable {
    let name: String
    let reason: String
}

/// 访达「解压」的结果：失败的包名与原因
struct FinderExtractOutcome: Sendable {
    var failures: [FinderExtractFailure] = []
    /// 退出流程已接管，这次请求没有执行
    var rejected = false

    var failed: [String] { failures.map(\.name) }
}

/// 访达「合并压缩」的结果：成功给产物，失败给可展示的原因
struct FinderCompressResult: Sendable {
    var output: URL?
    var failure: String?
    /// 退出流程已接管，这次请求没有执行
    var rejected = false
}

enum FinderService {
    /// 分别压缩：每个源各生成一个 ZIP，已存在同名则自动加序号。
    /// 返回的 Task 已经在账本上登记，调用方不必再管退出协调。
    @discardableResult
    static func compressEach(_ urls: [URL]) -> Task<FinderCompressOutcome, Never> {
        guard let token = FormalWriteLedger.shared.begin(
            .finderService, label: "访达服务 · 分别压缩 \(urls.count) 项"
        ) else {
            return Task { FinderCompressOutcome(rejected: true) }
        }
        return Task {
            defer { FormalWriteLedger.shared.end(token) }
            var outcome = FinderCompressOutcome()
            for url in urls {
                let folder = url.deletingLastPathComponent()
                let name = url.deletingPathExtension().lastPathComponent
                let target = folder.appendingPathComponent(name.isEmpty ? "归档" : name)
                    .appendingPathExtension("zip")
                do {
                    let output = try ArchiveWriter.writeArchive(at: target, from: [url], format: .zip,
                                                               password: "", volume: nil, publication: .unique)
                    outcome.made.append(output)
                } catch {
                    // 单个失败不影响其他文件，但必须如实报出来
                    outcome.failed.append(url.lastPathComponent)
                }
            }
            return outcome
        }
    }

    /// 合并压缩：多个源压成一个 ZIP。失败时带可展示的原因。
    @discardableResult
    static func compressMerged(_ urls: [URL]) -> Task<FinderCompressResult, Never> {
        guard !urls.isEmpty else {
            return Task { FinderCompressResult(failure: "没有要压缩的文件") }
        }
        guard let token = FormalWriteLedger.shared.begin(
            .finderService, label: "访达服务 · 压缩 \(urls.count) 项"
        ) else {
            return Task { FinderCompressResult(rejected: true) }
        }
        let base = urls.count == 1
            ? urls[0].deletingPathExtension().lastPathComponent
            : "归档"
        let folder = urls[0].deletingLastPathComponent()
        let target = folder.appendingPathComponent(base.isEmpty ? "归档" : base).appendingPathExtension("zip")
        return Task {
            defer { FormalWriteLedger.shared.end(token) }
            do {
                let output = try ArchiveWriter.writeArchive(at: target, from: urls, format: .zip,
                                                           password: "", volume: nil, publication: .unique)
                return FinderCompressResult(output: output)
            } catch {
                return FinderCompressResult(failure: error.localizedDescription)
            }
        }
    }

    /// 解压到各自所在的目录（同名文件跳过）。返回失败项与原因。
    @discardableResult
    static func extract(_ urls: [URL]) -> Task<FinderExtractOutcome, Never> {
        let jobID = UUID()
        guard let token = FormalWriteLedger.shared.begin(
            .finderService, label: "访达服务 · 解压 \(urls.count) 项",
            onCancel: { TaskRegistry.cancel(jobID) }
        ) else {
            return Task { FinderExtractOutcome(rejected: true) }
        }
        return Task {
            defer { FormalWriteLedger.shared.end(token) }
            try? TaskRegistry.claim(jobID)
            defer { TaskRegistry.release(jobID) }
            var outcome = FinderExtractOutcome()
            for url in urls {
                do {
                    try TaskRegistry.checkCancellation(jobID)
                    try await Task.detached(priority: .userInitiated) {
                        try ServiceExtraction.extract(url)
                    }.value
                } catch {
                    outcome.failures.append(FinderExtractFailure(name: url.lastPathComponent,
                                                                 reason: classify(error)))
                }
            }
            return outcome
        }
    }

    /// 逐项分类：密码缺失、许可协议、取消、损坏各给一句人话。
    static func classify(_ error: Error) -> String {
        if case ArchiveError.needsPassword = error { return "需要密码，请用 rrzip 打开后解压" }
        if case ArchiveError.cancelled = error { return "已取消" }
        if let dmg = error as? DMGError {
            switch dmg {
            case .hasLicenseAgreement: return "包含软件许可协议，请用系统磁盘映像挂载器打开"
            case .mountFailed, .invalidImage: return dmg.localizedDescription
            }
        }
        return error.localizedDescription
    }
}
