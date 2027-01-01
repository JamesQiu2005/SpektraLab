//  ExportHardware.swift — a Mac's stable limits, and the headroom it has right now.
//
//  Only the former go to disk. This is a scheduling hint for CPU work and
//  reclaimable buffers. The scheduler still prices a whole render, and the
//  engine still asks each Metal pipeline for its own threadgroup limits.

import Darwin
import Foundation
import Metal

enum ExportHardware {
    struct Identity: Codable, Equatable {
        let schema: Int
        let model: String
        let registryID: UInt64
        let gpu: String
        let os: String
        let build: String
        let processors: Int
        let memory: UInt64
    }

    struct Profile: Codable, Equatable {
        let identity: Identity
        let performanceCores: Int
        let unified: Bool
        let maxBufferLength: Int

        func matches(_ host: Identity) -> Bool {
            identity == host && host.schema == 1 && !host.model.isEmpty && !host.gpu.isEmpty &&
            host.registryID != 0 && !host.os.isEmpty && !host.build.isEmpty &&
            (1...1024).contains(host.processors) && (1...host.processors).contains(performanceCores) &&
            host.memory >= 4 << 30 && maxBufferLength >= 256 << 20 &&
            UInt64(maxBufferLength) <= host.memory
        }

        /// Leave CPU time for the app and keep concurrent encoding buffers
        /// a small fraction of the currently reclaimable pages.
        func workers(active: Int, headroom: UInt64, healthy: Bool) -> Int {
            guard active > 1, healthy, unified, identity.memory >= 16 << 30, headroom >= 2 << 30 else { return 1 }
            return max(1, min(8, active - 1, performanceCores, Int(headroom >> 29)))
        }

        func hasRoom(active: Int, headroom: UInt64, healthy: Bool) -> Bool {
            healthy && unified && identity.memory >= 24 << 30 && headroom >= 6 << 30 &&
            performanceCores >= 4 && active >= 5
        }

        // An extra draft can coincide with a full render. Require a larger
        // reserve than for the probes of a single frame on an idle Mac.
        func canReadAhead(active: Int, headroom: UInt64, healthy: Bool) -> Bool {
            healthy && unified && identity.memory >= 32 << 30 && headroom >= 8 << 30 &&
            performanceCores >= 6 && active >= 7
        }
    }

    /// Bound the read even if an interrupted write or another program left junk.
    /// An invalid cache entry never supplies a limit, even if the fresh probe fails.
    static func resolve(_ identity: Identity, at url: URL?, probe: () -> Profile?) -> Profile? {
        if let url, let profile = cached(url), profile.matches(identity) { return profile }
        guard let fresh = probe(), fresh.matches(identity) else { return nil }
        if let url, let data = try? JSONEncoder().encode(fresh) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        return fresh
    }

    private static func cached(_ url: URL) -> Profile? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, (1...4096).contains(s.st_size) else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? file.read(upToCount: 4097), data.count == s.st_size else { return nil }
        return try? JSONDecoder().decode(Profile.self, from: data)
    }

    private static func integer(_ name: String) -> Int? {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size else { return nil }
        return Int(value)
    }

    // Swift initialises a static once even on concurrent first use. Reopen the
    // cache only when the process next starts, under its own bundle identifier.
    private static let profile: Profile? = {
        let info = ProcessInfo.processInfo, bundle = Bundle.main
        var model = [CChar](repeating: 0, count: 256), size = model.count
        guard sysctlbyname("hw.model", &model, &size, nil, 0) == 0, size > 1, size <= model.count,
              model[size - 1] == 0, let device = MTLCreateSystemDefaultDevice(),
              let id = bundle.bundleIdentifier,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !id.isEmpty, !version.isEmpty, !build.isEmpty else { return nil }
        let identity = Identity(schema: 1, model: String(cString: model), registryID: device.registryID,
                                gpu: device.name, os: info.operatingSystemVersionString,
                                build: "\(id)/\(version)/\(build)", processors: info.processorCount,
                                memory: info.physicalMemory)
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: id, directoryHint: .isDirectory).appending(path: "export-hardware.json")
        return resolve(identity, at: url) {
            guard let cores = integer("hw.perflevel0.physicalcpu") else { return nil }
            return Profile(identity: identity, performanceCores: cores, unified: device.hasUnifiedMemory,
                           maxBufferLength: device.maxBufferLength)
        }
    }()

    private static var healthy: Bool {
        let info = ProcessInfo.processInfo
        return !info.isLowPowerModeEnabled && (info.thermalState == .nominal || info.thermalState == .fair)
            && integer("kern.memorystatus_vm_pressure_level") == 1
    }

    private static var workers: Int {
        guard let profile else { return 1 }
        return profile.workers(active: ProcessInfo.processInfo.activeProcessorCount,
                               headroom: MemoryProbe.read().phoneHeadroom, healthy: healthy)
    }

    nonisolated static var tiffWorkers: Int { workers }
    nonisolated static var tileReaders: Int { min(workers, 4) }

    static var canReadAhead: Bool {
        guard let profile else { return false }
        return profile.canReadAhead(active: ProcessInfo.processInfo.activeProcessorCount,
                                    headroom: MemoryProbe.read().phoneHeadroom, healthy: healthy)
    }

    static var canOverlapProbes: Bool {
        guard let profile else { return false }
        return profile.hasRoom(active: ProcessInfo.processInfo.activeProcessorCount,
                               headroom: MemoryProbe.read().phoneHeadroom, healthy: healthy)
    }

    static func canKeep(_ buffer: MTLBuffer) -> Bool {
        let device = buffer.device
        guard let profile, profile.identity.registryID == device.registryID,
              buffer.storageMode == .shared, buffer.length <= min(1 << 30, profile.maxBufferLength),
              UInt64(device.currentAllocatedSize) < device.recommendedMaxWorkingSetSize / 2 else { return false }
        let headroom = MemoryProbe.read().phoneHeadroom
        return UInt64(buffer.length) <= headroom / 8 &&
            profile.hasRoom(active: ProcessInfo.processInfo.activeProcessorCount, headroom: headroom, healthy: healthy)
    }
}
