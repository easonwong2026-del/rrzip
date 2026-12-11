// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Darwin
import Foundation

/// 在与目标同卷的私有目录写完后，用目录描述符发布。
enum ExtractionStage {
    static func extract(into destination: URL, jobID: UUID?, onConflict: ArchiveConflictPolicy,
                        write: (URL) throws -> Void) throws -> Int {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let directory = try openDestination(destination)
        defer { close(directory) }
        let name = ".rrzip-\(UUID().uuidString)"
        guard mkdirat(directory, name, 0o700) == 0 else { throw fileError(errno) }
        let staged = destination.appendingPathComponent(name, isDirectory: true)
        defer { remove(staged) }
        try write(staged)
        return try publishContents(of: staged, into: directory, jobID: jobID, onConflict: onConflict)
    }

    static func openDestination(_ url: URL) throws -> Int32 {
        let directory = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw fileError(errno) }
        return directory
    }

    private static func fileError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// 只改即将丢弃的真实暂存目录。整个搬出的目录仍保留归档中的权限。
    private static func makeStageWritable(_ url: URL) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw fileError(errno) }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        if (info.st_mode & 0o700) != 0o700,
           fchmodat(AT_FDCWD, url.path, (info.st_mode & 0o7777) | 0o700, AT_SYMLINK_NOFOLLOW) != 0 {
            throw fileError(errno)
        }
        return true
    }

    static func remove(_ url: URL) {
        let fm = FileManager.default
        do {
            try fm.removeItem(at: url)
        } catch {
            guard (try? makeStageWritable(url)) == true else { return }
            if let descendants = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
                for case let child as URL in descendants { _ = try? makeStageWritable(child) }
            }
            try? fm.removeItem(at: url)
        }
    }

    private static func publishChild(_ child: URL, into destination: Int32) throws -> Bool {
        let name = child.lastPathComponent
        let flags = UInt32(RENAME_EXCL)
        if renameatx_np(AT_FDCWD, child.path, destination, name, flags) == 0 { return true }
        let code = errno
        if code == EEXIST { return false }
        guard code == EACCES else { throw fileError(code) }

        // 跨父目录移动只读子目录时，macOS 也需要能更新该目录的「..」。
        var info = stat()
        guard lstat(child.path, &info) == 0 else { throw fileError(errno) }
        guard (info.st_mode & S_IFMT) == S_IFDIR, (info.st_mode & 0o700) != 0o700 else {
            throw fileError(code)
        }
        guard try makeStageWritable(child) else { throw ArchiveError.unsafePath(child.path) }
        let fd = open(child.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw fileError(errno) }
        defer { close(fd) }
        if renameatx_np(AT_FDCWD, child.path, destination, name, flags) == 0 {
            guard fchmod(fd, info.st_mode & 0o7777) == 0 else { throw fileError(errno) }
            return true
        }
        let retryCode = errno
        if retryCode == EEXIST { return false }
        throw fileError(retryCode)
    }

    /// 只合并真实目录。用已打开的目录描述符发布，避免既有软链或重名改变写入位置。
    static func publishContents(of staged: URL, into destination: Int32, jobID: UUID?,
                                onConflict: ArchiveConflictPolicy) throws -> Int {
        if onConflict == .overwrite { try checkConflicts(in: staged, at: destination, path: "", jobID: jobID) }
        return try publish(staged, into: destination, path: "", jobID: jobID, onConflict: onConflict)
    }

    private static func checkConflicts(in staged: URL, at destination: Int32,
                                       path: String, jobID: UUID?) throws {
        try TaskRegistry.checkCancellation(jobID)
        guard try makeStageWritable(staged) else { throw ArchiveError.unsafePath(staged.path) }
        for child in try children(of: staged) {
            try TaskRegistry.checkCancellation(jobID)
            let name = child.lastPathComponent
            var existing = stat()
            if fstatat(destination, name, &existing, AT_SYMLINK_NOFOLLOW) != 0 {
                let code = errno
                guard code == ENOENT else { throw fileError(code) }
                continue
            }
            let originalIsDirectory = existing.st_mode & S_IFMT == S_IFDIR
            let incomingIsDirectory = try isDirectory(child)
            let relative = path + name
            guard incomingIsDirectory == originalIsDirectory else {
                throw ArchiveError.extractionTypeConflict(relative)
            }
            if incomingIsDirectory {
                let next = try openMergeDirectory(destination, name: name, path: relative, onConflict: .overwrite)
                defer { close(next) }
                try checkConflicts(in: child, at: next, path: relative + "/", jobID: jobID)
            }
        }
    }

    private static func publish(_ staged: URL, into destination: Int32?, path: String,
                                jobID: UUID?, onConflict: ArchiveConflictPolicy) throws -> Int {
        try TaskRegistry.checkCancellation(jobID)
        guard try makeStageWritable(staged) else { throw ArchiveError.unsafePath(staged.path) }
        let children = try children(of: staged)
        if destination == nil, children.isEmpty { return 1 }
        var skipped = 0
        for child in children {
            // 已发布的是完整文件或目录。取消只停止下一次发布，避免改动用户已经能看到的产物。
            try TaskRegistry.checkCancellation(jobID)
            let name = child.lastPathComponent
            if let destination, try publishChild(child, into: destination) { continue }
            if try isDirectory(child) {
                let relative = path + name
                let next = try destination.map { try openMergeDirectory($0, name: name,
                                                                      path: relative, onConflict: onConflict) } ?? -1
                defer { if next >= 0 { close(next) } }
                skipped += try publish(child, into: next >= 0 ? next : nil, path: relative + "/",
                                       jobID: jobID, onConflict: onConflict)
            } else if let destination, onConflict == .overwrite {
                // renameat 替换同名文件或软链本身，绝不进入软链或删目录。
                if renameat(AT_FDCWD, child.path, destination, name) != 0 {
                    let code = errno
                    if code == EISDIR || code == ENOTDIR { throw ArchiveError.extractionTypeConflict(path + name) }
                    throw fileError(code)
                }
            } else {
                skipped += 1
            }
        }
        return skipped
    }

    private static func openMergeDirectory(_ destination: Int32, name: String, path: String,
                                           onConflict: ArchiveConflictPolicy) throws -> Int32 {
        let fd = openat(destination, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 { return fd }
        let code = errno
        if code == ENOTDIR || code == ELOOP {
            if onConflict == .skip { return -1 }
            throw ArchiveError.extractionTypeConflict(path)
        }
        throw fileError(code)
    }

    private static func children(of url: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
    }

    private static func isDirectory(_ child: URL) throws -> Bool {
        var info = stat()
        guard lstat(child.path, &info) == 0 else { throw fileError(errno) }
        return info.st_mode & S_IFMT == S_IFDIR
    }
}
