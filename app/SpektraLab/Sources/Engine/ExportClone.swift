//  ExportClone.swift — identity of the readable original, and private copies
//  of completed files. No path or bytes here survive the app.

import Darwin
import Foundation

struct ExportRevision: Equatable {
    let url: URL
    let stamp: String
    private let generation: UInt32

    static func isResident(_ s: stat) -> Bool {
        s.st_mode & S_IFMT == S_IFREG && s.st_size > 0 && s.st_flags & UInt32(SF_DATALESS) == 0
    }

    /// Speculative reads must not bring down a placeholder. Check the mount
    /// before opening the file. The initializer checks the open file again.
    static func availableForDraft(_ source: URL) -> Bool {
        var s = stat(), fs = statfs()
        guard source.isFileURL, lstat(source.path, &s) == 0, isResident(s),
              statfs(source.path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        return withUnsafeBytes(of: &fs.f_fstypename) { $0.starts(with: "apfs\0".utf8) }
    }

    /// A zoom plan is also made while browsing. Stat only, without opening
    /// an original, downloading it or following a link. An export still
    /// needs a *readable* local file when the engine dequeues it.
    static func fileStamp(_ source: URL) -> String? {
        var s = stat()
        guard lstat(source.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_size > 0 else { return nil }
        return word(s)
    }

    private static func word(_ s: stat) -> String {
        let m = s.st_mtimespec, c = s.st_ctimespec
        return "\(s.st_dev).\(s.st_ino).\(s.st_size).\(m.tv_sec).\(m.tv_nsec).\(c.tv_sec).\(c.tv_nsec)"
    }

    /// Reopen at every use. A missing original, revoked access or a symlink
    /// cannot be rescued by an old descriptor. Do not trust modification dates
    /// alone (software can restore them), or network filesystem attributes.
    init?(_ source: URL) {
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var s = stat(), fs = statfs()
        guard fstat(fd, &s) == 0, Self.isResident(s),
              fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0,
              withUnsafeBytes(of: &fs.f_fstypename, { $0.starts(with: "apfs\0".utf8) }) else { return nil }

        // getattrlist returns a byte count, the five returned bitmaps, then
        // the generation. A filesystem unable to supply it cannot opt in.
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_GEN_COUNT)
        var values = [UInt32](repeating: 0, count: 7)
        guard fgetattrlist(fd, &attributes, &values, 28, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0,
              values[0] == 28, values[1] & UInt32(ATTR_CMN_GEN_COUNT) != 0 else { return nil }
        url = source
        stamp = Self.word(s)
        generation = values[6]
    }

    var current: Bool { ExportRevision(url) == self }
}

/// The only handle retained is read-only and has no name. An edit or deletion
/// of either a batch file or a delivered file cannot alter this copy. If the
/// volume cannot clone, the ordinary full render and encode remain available.
final class ExportClone {
    // Ask once per process. A descriptor limit belongs to this launch, so
    // it must not be restored from another launch's hardware profile.
    private static let descriptorLimit: UInt64 = {
        var limit = rlimit()
        return getrlimit(RLIMIT_NOFILE, &limit) == 0 ? limit.rlim_cur : 0
    }()

    /// APFS clones share their blocks until a write. Charge their full size
    /// in case the delivered files are edited or removed. Leave room for
    /// the rest of the app, even on a nearly full scratch volume.
    struct Budget {
        let entries: Int
        let bytes: Int64

        init(descriptorLimit: UInt64, availableBytes: UInt64) {
            entries = Int(min(32, descriptorLimit / 8))
            bytes = Int64(min(2 << 30, availableBytes / 64))
        }

        func allows(count: Int, size: Int64) -> Bool {
            count <= entries && size <= bytes
        }
    }

    private let descriptor: Int32
    let bytes: Int64
    let budget: Budget

    init?(_ written: URL, bytes: Int64) {
        let copy = written.deletingLastPathComponent().appending(path: "." + UUID().uuidString)
        guard bytes > 0, clonefile(written.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else { return nil }
        let fd = open(copy.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let removed = unlink(copy.path) == 0
        guard fd >= 0 else { return nil }
        var s = stat(), fs = statfs()
        guard removed, fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_size == bytes, s.st_nlink == 0,
              UInt64(fd) + 32 < Self.descriptorLimit, fstatfs(fd, &fs) == 0,
              fs.f_flags & UInt32(MNT_LOCAL) != 0 else { close(fd); return nil }
        let (free, overflow) = fs.f_bavail.multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        let limit = Budget(descriptorLimit: Self.descriptorLimit, availableBytes: free)
        guard !overflow, limit.allows(count: 1, size: bytes) else { close(fd); return nil }
        budget = limit
        descriptor = fd
        self.bytes = bytes
    }

    deinit { close(descriptor) }

    /// This is a new batch's private file. The usual Mac placement, exclusive
    /// rename, conflict naming and (when requested) receipt readback still run.
    func copy(to url: URL, from original: ExportRevision) -> Bool {
        guard original.current else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch { return false }
        guard fclonefileat(descriptor, AT_FDCWD, url.path, 0) == 0 else { return false }
        guard original.current else { unlink(url.path); return false }
        return true
    }
}
