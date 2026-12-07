// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  单线程 Release 级算法与数据结构基准测试（零缓存、零多线程加速）。
//  复现命令：./scripts/bench.sh [filter]
//

import Darwin
import Foundation

// MARK: - 计时工具

@inline(never)
private func blackhole<T>(_ value: T) {
    withExtendedLifetime(value) {}
}

private struct BenchResult {
    let name: String
    let scale: String
    let medianMs: Double
    let minMs: Double
    let checksum: Int
}

private func measure(
    name: String,
    scale: String,
    warmup: Int = 1,
    runs: Int = 5,
    setup: () -> Void = {},
    body: () -> Int
) -> BenchResult {
    for _ in 0..<warmup {
        setup()
        blackhole(body())
    }
    var samples: [Double] = []
    samples.reserveCapacity(runs)
    var lastCheck = 0
    for _ in 0..<runs {
        setup()
        let start = DispatchTime.now().uptimeNanoseconds
        let check = body()
        let end = DispatchTime.now().uptimeNanoseconds
        blackhole(check)
        lastCheck = check
        samples.append(Double(end - start) / 1_000_000.0)
    }
    samples.sort()
    let median = samples[samples.count / 2]
    let minVal = samples[0]
    let res = BenchResult(name: name, scale: scale, medianMs: median, minMs: minVal, checksum: lastCheck)
    print(String(format: "%-42s | %-16s | median %10.3f ms | min %10.3f ms | check=%d",
                 (name as NSString).utf8String!,
                 (scale as NSString).utf8String!,
                 median, minVal, lastCheck))
    fflush(stdout)
    return res
}

// MARK: - 合成数据构造（确定性，可复现）

private func makeHierarchicalEntries(count: Int, depth: Int = 6, branching: Int = 5) -> [ArchiveEntry] {
    var entries: [ArchiveEntry] = []
    entries.reserveCapacity(count)
    let exts = ["txt", "swift", "jpg", "png", "pdf", "json", "md", "log", "zip", "csv"]
    let date = Date(timeIntervalSince1970: 1_735_689_600)
    for i in 0..<count {
        var x = i
        var dirParts: [String] = []
        dirParts.reserveCapacity(depth)
        for d in 0..<depth {
            let bucket = x % branching
            x /= branching
            dirParts.append("dir_\(d)_\(bucket)")
        }
        let ext = exts[i % exts.count]
        let path = dirParts.joined(separator: "/") + "/file_\(i).\(ext)"
        entries.append(ArchiveEntry(
            path: path,
            size: Int64((i * 104729) % 10_000_000),
            modified: "2026-01-01 12:00",
            mode: "-rw-r--r--",
            modifiedDate: date.addingTimeInterval(Double((i * 37) % 86_400))
        ))
    }
    return entries
}

private func makeFlatEntries(count: Int) -> [ArchiveEntry] {
    var entries: [ArchiveEntry] = []
    entries.reserveCapacity(count)
    let date = Date(timeIntervalSince1970: 1_735_689_600)
    for i in 0..<count {
        // 混合顺序编号，确保排序需要真实比较
        let id = (i * 7919) % count
        entries.append(ArchiveEntry(
            path: "item_\(id).txt",
            size: Int64((i * 104729) % 50_000_000),
            modified: "2026-01-01 12:00",
            mode: "-rw-r--r--",
            modifiedDate: date.addingTimeInterval(Double((i * 97) % 1_000_000))
        ))
    }
    return entries
}

private func makeDeepEntriesWithSymlinks(entryCount: Int, depth: Int, linkCount: Int)
    -> (links: [(path: String, target: String)], entryPaths: [String]) {
    var entryPaths: [String] = []
    entryPaths.reserveCapacity(entryCount)
    let basePrefix = (0..<depth).map { "Level_\($0)_Dir" }.joined(separator: "/")
    for i in 0..<entryCount {
        let branch = i % 32
        entryPaths.append("branch_\(branch)/\(basePrefix)/item_\(i).dat")
    }
    var links: [(path: String, target: String)] = []
    links.reserveCapacity(linkCount)
    for i in 0..<linkCount {
        let p = "links/sub_\(i % 10)/\(basePrefix)/link_\(i)"
        let target = "target_\(i).dat"
        links.append((p, target))
    }
    return (links, entryPaths)
}

private func makeDeepChainedSymlinks(chainCount: Int, depth: Int, chainLength: Int)
    -> [(path: String, target: String)] {
    var links: [(path: String, target: String)] = []
    links.reserveCapacity(chainCount * chainLength)
    let prefix = (0..<depth).map { "DeepDir_\($0)" }.joined(separator: "/")
    for c in 0..<chainCount {
        for h in 0..<chainLength {
            let p = "\(prefix)/c\(c)_hop_\(h)"
            let t = h + 1 < chainLength ? "c\(c)_hop_\(h + 1)" : "leaf_\(c).txt"
            links.append((p, t))
        }
    }
    return links
}

private func makeSevenZipListing(count: Int) -> String {
    var lines: [String] = []
    lines.reserveCapacity(count * 12)
    for i in 0..<count {
        let dir = "pkg_\(i % 40)/sub_\((i / 40) % 25)"
        lines.append("Path = \(dir)/file_\(i).bin")
        lines.append("Size = \((i * 4099) % 1_000_000)")
        lines.append("Packed Size = \((i * 2039) % 500_000)")
        lines.append("Modified = 2026-03-\(String(format: "%02d", (i % 28) + 1)) 14:\(String(format: "%02d", i % 60)):\(String(format: "%02d", (i * 7) % 60))")
        lines.append("Attributes = A -rw-r--r--")
        lines.append("CRC = 1234ABCD")
        lines.append("Encrypted = -")
        lines.append("Method = LZMA2:24")
        lines.append("Block = 0")
        lines.append("")
    }
    return lines.joined(separator: "\n")
}

private func makeTarListing(count: Int) -> [String] {
    var lines: [String] = []
    lines.reserveCapacity(count)
    let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    for i in 0..<count {
        let m = months[i % 12]
        let day = (i % 28) + 1
        let size = (i * 4099) % 1_000_000
        let mode = (i % 20 == 0) ? "drwxr-xr-x" : "-rw-r--r--"
        let suffix = (i % 20 == 0) ? "/" : ".txt"
        lines.append("\(mode)  0 user   staff  \(size) \(m) \(day) 12:34 dir_\(i % 50)/file_\(i)\(suffix)")
    }
    return lines
}

// MARK: - 基准入口

let filters = Set(CommandLine.arguments.dropFirst().map { $0.lowercased() })
func shouldRun(_ tag: String) -> Bool {
    filters.isEmpty || filters.contains(where: { tag.lowercased().contains($0) })
}

let tempRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("rrzip-bench-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempRoot) }

print("rrzip Release Single-Thread Algorithm Benchmark (Zero Cache / Zero Parallelism)")
print(String(repeating: "=", count: 108))

// 1. ArchiveModel.addSelectionToStash
if shouldRun("stash") {
    for n in [500, 2_000, 5_000] {
        let entries = makeFlatEntries(count: n)
        let archiveURL = tempRoot.appendingPathComponent("stash_test.zip")
        FileManager.default.createFile(atPath: archiveURL.path, contents: Data())
        let runs = n >= 5_000 ? 1 : 3
        let warmup = n >= 5_000 ? 0 : 1
        MainActor.assumeIsolated {
            let model = ArchiveModel()
            let frame = ArchiveModel.Frame(archive: archiveURL, entries: entries, engine: .libarchive)
            model.trail = [frame]
            // 预热 displayEntries 以隔离 addSelectionToStash 自身耗时
            let ids = Set(model.displayEntries.map(\.id))
            _ = measure(name: "ArchiveModel.addSelectionToStash", scale: "N=\(n)", warmup: warmup, runs: runs, setup: {
                model.clearStash()
                model.selection = ids
            }, body: {
                model.addSelectionToStash()
                return model.stash.count
            })
            model.clearStash()
        }
    }
}

// 2. ScratchUsage hold + retire + release + isHeld
if shouldRun("scratch") {
    for n in [500, 1_000, 2_000] {
        let base = tempRoot.appendingPathComponent("scratch_\(n)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dirs: [URL] = (0..<n).map { base.appendingPathComponent("u\($0)", isDirectory: true) }
        let files: [String] = dirs.map { $0.appendingPathComponent("a/b/c/file.bin").path }
        let dirPaths: [String] = dirs.map(\.path)
        let runs = n >= 2_000 ? 1 : 3
        let warmup = n >= 2_000 ? 0 : 1
        _ = measure(name: "ScratchUsage.hold+retire+release", scale: "N=\(n)", warmup: warmup, runs: runs, setup: {
            ScratchUsage.shared.reset()
        }, body: {
            let usage = ScratchUsage.shared
            for f in files { usage.hold(f) }
            for d in dirs { usage.retire(d) }
            var heldHits = 0
            for p in dirPaths {
                if usage.isHeld(p) { heldHits += 1 }
            }
            for f in files { usage.release(f) }
            return heldHits
        })
        ScratchUsage.shared.reset()
    }
}

// 3. ArchivePathGuard.validateSymlinks
if shouldRun("symlink") {
    for (n, depth, linksCount) in [(1_000, 25, 100), (10_000, 25, 200), (50_000, 25, 200)] {
        let data = makeDeepEntriesWithSymlinks(entryCount: n, depth: depth, linkCount: linksCount)
        let runs = n >= 50_000 ? 3 : 5
        _ = measure(name: "ArchivePathGuard.validateSymlinks(deep)", scale: "N=\(n),D=\(depth)", warmup: 1, runs: runs) {
            do {
                try ArchivePathGuard.validateSymlinks(data.links, entryPaths: data.entryPaths)
                return data.entryPaths.count
            } catch {
                return -1
            }
        }
    }
    for (chains, depth, hops) in [(200, 25, 20), (1_000, 25, 20)] {
        let links = makeDeepChainedSymlinks(chainCount: chains, depth: depth, chainLength: hops)
        _ = measure(name: "ArchivePathGuard.validateSymlinks(chain)", scale: "M=\(links.count),H=\(hops)", warmup: 1, runs: 3) {
            do {
                try ArchivePathGuard.validateSymlinks(links, entryPaths: [])
                return links.count
            } catch {
                return -1
            }
        }
    }
}

// 4. InPlaceAddConflict.classify
if shouldRun("conflict") {
    for n in [1_000, 5_000, 10_000] {
        let entries = (0..<n).map { i in
            ArchiveEntry(path: "sub/conflict_\(i).txt", size: 100, modified: "2026-01-01 12:00", mode: "-rw-r--r--")
        }
        let urls = (0..<n).map { i in
            tempRoot.appendingPathComponent("missing_conflict_\(i)/conflict_\(i).txt")
        }
        let runs = n >= 5_000 ? 1 : 3
        let warmup = n >= 5_000 ? 0 : 1
        _ = measure(name: "InPlaceAddConflict.classify", scale: "K=\(n)", warmup: warmup, runs: runs) {
            switch InPlaceAddConflict.classify(items: urls, existing: entries) {
            case .overwritable(let names): return names.count
            case .none: return 0
            case .typeConflict: return -1
            }
        }
    }
}

// 5. FinderJobPlanner.planExtraction(.newFolder) with colliding stems
if shouldRun("plan") {
    for n in [200, 1_000, 2_000] {
        let archives = (0..<n).map { i in
            tempRoot.appendingPathComponent("same_stem.\(i % 2 == 0 ? "zip" : "7z")")
        }
        let runs = n >= 2_000 ? 1 : 3
        let warmup = n >= 2_000 ? 0 : 1
        _ = measure(name: "FinderJobPlanner.planExtraction(collide)", scale: "K=\(n)", warmup: warmup, runs: runs) {
            FinderJobPlanner.planExtraction(of: archives, mode: .newFolder).count
        }
    }
}

// 6. DMGSession.copyEntries selection filter (deep paths)
if shouldRun("dmgselect") {
    let dummyMount = MountedDMG(source: tempRoot.appendingPathComponent("a.dmg"),
                                deviceNode: "/dev/disk99",
                                mountPoints: [tempRoot])
    for (n, depth) in [(10_000, 20), (50_000, 20)] {
        let basePrefix = (0..<depth).map { "Folder_\($0)" }.joined(separator: "/")
        let entries = (0..<n).map { i in
            ArchiveEntry(path: "root_\(i % 10)/\(basePrefix)/file_\(i).txt",
                         size: 64, modified: "2026-01-01 12:00", mode: "-")
        }
        let selectedPaths = (0..<200).map { "other_\($0)/sub" }
        _ = measure(name: "DMGSession.copyEntries(filter)", scale: "N=\(n),D=\(depth)", warmup: 1, runs: 3) {
            do {
                try DMGSession.copyEntries(entries, selecting: selectedPaths, in: dummyMount,
                                           to: tempRoot, jobID: UUID(), progress: { _ in })
                return 0
            } catch {
                // 预期抛出 "镜像中未找到选中的项目"，精准测量完整过滤循环而不写盘
                return entries.count
            }
        }
    }
}

// 7. ArchiveIndex.buildChildIndex & buildTree
if shouldRun("index") {
    for n in [1_000, 10_000, 50_000, 100_000] {
        let entries = makeHierarchicalEntries(count: n, depth: 5, branching: 4)
        let runs = n >= 50_000 ? 3 : 5
        var builtIndex: [String: [ArchiveEntry]] = [:]
        _ = measure(name: "ArchiveIndex.buildChildIndex", scale: "N=\(n)", warmup: 1, runs: runs) {
            let idx = ArchiveIndex.buildChildIndex(entries)
            builtIndex = idx
            return idx.count
        }
        _ = measure(name: "ArchiveIndex.buildTree", scale: "N=\(n)", warmup: 1, runs: runs) {
            ArchiveIndex.buildTree(from: builtIndex).count
        }
    }
}

// 8. ArchiveIndex.children(of:in:)
if shouldRun("children") {
    for n in [10_000, 100_000] {
        let entries = makeHierarchicalEntries(count: n, depth: 5, branching: 4)
        let prefix = "dir_0_0/dir_1_0/"
        _ = measure(name: "ArchiveIndex.children(of:in:)", scale: "N=\(n)", warmup: 1, runs: 5) {
            ArchiveIndex.children(of: prefix, in: entries).count
        }
    }
}

// 9. ArchiveIndex.displayEntries (cold search filter, zero cache hit)
if shouldRun("search") {
    for n in [10_000, 100_000] {
        let entries = makeHierarchicalEntries(count: n, depth: 5, branching: 4)
        let archiveURL = tempRoot.appendingPathComponent("search.zip")
        var iter = 0
        MainActor.assumeIsolated {
            let index = ArchiveIndex()
            let frame = ArchiveModel.Frame(archive: archiveURL, entries: entries, engine: .libarchive)
            _ = measure(name: "ArchiveIndex.displayEntries(cold search)", scale: "N=\(n)", warmup: 1, runs: 5) {
                iter += 1
                // 每次换不同关键词，确保 listCache 100% 未命中（零缓存冷测）
                let kw = "file_\(iter * 1000)"
                return index.displayEntries(for: frame, searchText: kw, sortKey: .name, sortAscending: true).count
            }
        }
    }
}

// 10. ArchiveIndex.sortEntries
if shouldRun("sort") {
    for n in [1_000, 10_000, 50_000] {
        let entries = makeFlatEntries(count: n)
        let runs = n >= 50_000 ? 3 : 5
        _ = measure(name: "ArchiveIndex.sortEntries(.name)", scale: "N=\(n)", warmup: 1, runs: runs) {
            ArchiveIndex.sortEntries(entries, by: .name, ascending: true).count
        }
        _ = measure(name: "ArchiveIndex.sortEntries(.size)", scale: "N=\(n)", warmup: 1, runs: runs) {
            ArchiveIndex.sortEntries(entries, by: .size, ascending: true).count
        }
    }
}

// 11. FormatDetector.detectByExtension
if shouldRun("format") {
    let sampleNames = [
        "archive.zip", "backup.tar.gz", "movie.7z.001", "part.z01", "notes.txt",
        "photo.jpg", "release.tar.xz", "bundle.tgz", "data.rar", "plain.pdf"
    ]
    for n in [10_000, 100_000] {
        let urls = (0..<n).map { tempRoot.appendingPathComponent(sampleNames[$0 % sampleNames.count]) }
        _ = measure(name: "FormatDetector.detectByExtension", scale: "N=\(n)", warmup: 1, runs: 5) {
            var hits = 0
            for u in urls {
                if FormatDetector.detectByExtension(u) != nil { hits += 1 }
            }
            return hits
        }
    }
}

// 12. SevenZip.parseList & Tar.parse
if shouldRun("parse") {
    for n in [1_000, 10_000, 50_000] {
        let raw = makeSevenZipListing(count: n)
        let runs = n >= 50_000 ? 3 : 5
        _ = measure(name: "SevenZip.parseList", scale: "N=\(n)", warmup: 1, runs: runs) {
            SevenZip.parseList(raw).count
        }
    }
    let now = Date(timeIntervalSince1970: 1_735_689_600)
    for n in [1_000, 10_000, 50_000] {
        let lines = makeTarListing(count: n)
        let runs = n >= 50_000 ? 3 : 5
        _ = measure(name: "Tar.parse", scale: "N=\(n)", warmup: 1, runs: runs) {
            var ok = 0
            for line in lines {
                if Tar.parse(line, now: now) != nil { ok += 1 }
            }
            return ok
        }
    }
}

// 13. 外部引擎/I/O 边界对照（真实 5,000 条目 ZIP）
if shouldRun("external") {
    let srcDir = tempRoot.appendingPathComponent("real_src", isDirectory: true)
    try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    for d in 0..<20 {
        let sub = srcDir.appendingPathComponent("d\(d)", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for f in 0..<250 {
            let p = sub.appendingPathComponent("f\(f).txt")
            FileManager.default.createFile(atPath: p.path, contents: Data("x".utf8))
        }
    }
    let realZip = tempRoot.appendingPathComponent("real_5000.zip")
    try Tar.create(at: realZip, from: [srcDir], format: "zip")

    _ = measure(name: "[External] InProcessArchive.list(zip)", scale: "N=5000", warmup: 1, runs: 3) {
        (try? InProcessArchive.list(realZip).count) ?? -1
    }
    if SevenZip.isAvailable {
        _ = measure(name: "[External] SevenZip.list(zip)", scale: "N=5000", warmup: 1, runs: 3) {
            (try? SevenZip.list(realZip).count) ?? -1
        }
    }
}
