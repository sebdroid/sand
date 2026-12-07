import Darwin
import Foundation

// host.disk resolved for the volume of Tart's home, in bytes: the space that stays free and what sand may take.
struct DiskLimit: Sendable, Equatable {
    static let defaultReserveBytes = 5_000_000_000
    // What a boot is counted at until its runner starts: about what a clone cost at once in testing.
    static let bootAllowanceBytes = 1 << 30

    let useBytes: Int?
    let reserveBytes: Int

    init(useBytes: Int? = nil, reserveBytes: Int = DiskLimit.defaultReserveBytes) {
        self.useBytes = useBytes
        self.reserveBytes = reserveBytes
    }

    // A value the validator refuses counts as not written.
    init(_ disk: HostConfig.Disk?, totalBytes: Int) {
        let amount = { (text: String?) in text.flatMap { try? HostAmount.parse($0, as: .storage).get() } }
        self.init(
            useBytes: amount(disk?.use).map { $0.resolved(of: totalBytes) },
            reserveBytes: amount(disk?.reserve).map { $0.resolved(of: totalBytes) } ?? Self.defaultReserveBytes
        )
    }

    var reserveText: String {
        "host.disk.reserve \(DiskText.describe(reserveBytes))"
    }
}

extension Config {
    // nil while host.disk is unlimited.
    func diskLimit(totalBytes: Int) -> DiskLimit? {
        if case .unlimited = host?.disk {
            return nil
        }
        return DiskLimit(host?.disk?.limits, totalBytes: totalBytes)
    }
}

// Storage in GB of 1000 MB, as vm.diskSizeGb, Tart and Finder count it: to a tenth under 100 GB.
enum DiskText {
    static func describe(_ bytes: Int) -> String {
        let tenths = (abs(bytes) + 50_000_000) / 100_000_000
        let sign = bytes < 0 && tenths > 0 ? "-" : ""
        if tenths >= 1000 || tenths % 10 == 0 {
            return "\(sign)\((tenths + 5) / 10) GB"
        }
        return "\(sign)\(tenths / 10).\(tenths % 10) GB"
    }
}

// What sand takes on disk, measured: Tart's cached images, the VMs it booted at what deleting them would free, and the
// runner and tool caches.
struct DiskHoldings: Sendable, Equatable {
    var imagesBytes = 0
    var vmsBytes = 0
    var cachesBytes = 0

    var totalBytes: Int {
        imagesBytes + vmsBytes + cachesBytes
    }

    var parts: String {
        "cached images \(DiskText.describe(imagesBytes)), VMs \(DiskText.describe(vmsBytes)), caches \(DiskText.describe(cachesBytes))"
    }
}

protocol DiskReading: Sendable {
    // volumeAvailableCapacityKey, as df shows it, of the volume that holds `url`.
    func freeBytes(at url: URL) -> Int?
    func totalBytes(at url: URL) -> Int?
    func volumePath(of url: URL) -> String?
    func device(of url: URL) -> Int?
    // Every regular file under `url` at its allocated size, hard links once and symlinks not followed.
    func allocatedBytes(under url: URL) -> Int
    // What deleting the files under `url` would free at once, leaving out blocks a clone or snapshot shares.
    func privateBytes(under url: URL) -> Int
}

enum DiskVerdict: Sendable, Equatable {
    case fits
    case floor(volume: String, freeBytes: Int, runnerCache: Bool)
    case budget(takenBytes: Int, holdings: DiskHoldings)
}

// The disk as one pass sees it, in bytes.
struct DiskView: Sendable, Equatable {
    let volume: String
    // Free on Tart's volume less the allowances of boots that have not started their runner yet.
    let freeBytes: Int
    let reserveBytes: Int
    // Runner cache folders on another volume that has less free than the reserve, with that volume and its free space.
    let shortCacheVolumes: [String: CacheVolume]
    let useBytes: Int?
    // Measured holdings plus pending allowances, while a budget is set.
    let takenBytes: Int
    let holdings: DiskHoldings

    struct CacheVolume: Sendable, Equatable {
        let volume: String
        let freeBytes: Int
    }
}

// The disk sand boots and pulls on. A boot is counted at an allowance until its runner starts, so two boots, warm or
// on demand, never spend the same space, and a pull needs room for the image beside the free-space floor.
actor HostDisk {
    static let holdingsLifetime: Duration = .seconds(60)
    static let recheckInterval: Duration = .seconds(15)

    nonisolated let limit: DiskLimit
    nonisolated let tartHome: URL
    private let reading: DiskReading
    private let caches: @Sendable () -> [URL]
    private let recheck: Duration
    private let lifetime: Duration
    private var pending: [String: (bytes: Int, warm: Bool)] = [:]
    private var buildHolds: [String: BuildHold] = [:]
    // Pulls under way, each at what it was admitted for, so two pulls or a pull and a boot never spend the same space.
    private var pulling: [String: Int] = [:]
    private var vms: [String: Bool] = [:]
    private var measured: (at: ContinuousClock.Instant, imagesBytes: Int, cachesBytes: Int)?

    init(limit: DiskLimit, reading: DiskReading, tartHome: URL, caches: @escaping @Sendable () -> [URL] = { [] }, recheck: Duration = HostDisk.recheckInterval, lifetime: Duration = HostDisk.holdingsLifetime) {
        self.limit = limit
        self.reading = reading
        self.tartHome = tartHome
        self.caches = caches
        self.recheck = recheck
        self.lifetime = lifetime
    }

    static let unlimitedLine = "host.disk is unlimited, so sand does not check free space before it boots or pulls"

    // nil while host.disk is unlimited. The caches are each served VM's runner cache folder and tool cache image, and
    // for an image sand builds, its downloads and its empty template. They are found again with each measure, since a
    // Linux VM's image is known only once a boot of its image recorded its Ubuntu version.
    static func make(config: Config, only: [String], detector: GuestOSDetector, facts: ImageFactsStore?, reading: DiskReading) -> HostDisk? {
        let total = reading.totalBytes(at: existing(detector.tartHome)) ?? 0
        guard let limit = config.diskLimit(totalBytes: total) else {
            return nil
        }
        return HostDisk(limit: limit, reading: reading, tartHome: detector.tartHome, caches: { caches(config: config, only: only, detector: detector, facts: facts) })
    }

    static func caches(config: Config, only: [String], detector: GuestOSDetector, facts: ImageFactsStore?) -> [URL] {
        let guest = { (vm: Config.VM) in detector.guest(for: vm) }
        let warm = RunPlan(config: config, only: only, guest: guest).warm.map(\.config.vm)
        let onDemand = config.routes(guest: guest).filter { Config.serves($0.name, only: only) }.compactMap { MemoryPlan.vm(of: $0, config: config) }
        let paths = (warm + onDemand).flatMap { vm -> [String] in
            let platform = ToolCacheBuilds.platform(of: vm, guest: guest(vm), facts: facts, detector: detector)
            let caches = vm.resolvedToolCaches.flatMap { cache -> [String] in
                if guest(vm) == .linux {
                    return linuxPaths(of: cache, platform: platform)
                }
                guard let platform, let image = cache.image(for: platform) else {
                    return []
                }
                let built = cache.builds ? ToolCacheFiles(image: image) : nil
                return [image, built?.downloads.path, platform == .macOS ? built?.template : nil].compactMap { $0 }
            }
            return [vm.runnerCache == .off ? nil : vm.runnerCacheFolder].compactMap { $0 } + caches
        }
        return Set(paths).sorted().map { URL(fileURLWithPath: $0) }
    }

    // A Linux VM's facts name only the Ubuntu version of its image's current key, and are missing until a boot records
    // them, such as after a refresh, so every Ubuntu image already in a built cache's folder counts as well.
    private static func linuxPaths(of cache: Config.ToolCache, platform: ToolCachePlatform?) -> [String] {
        guard cache.builds else {
            return []
        }
        let files = ToolCacheFiles(image: cache.image)
        let prefix = ToolCachePlatform.ubuntu("").stem
        let names = (try? FileManager.default.contentsOfDirectory(atPath: files.folder.path)) ?? []
        let onDisk = names.filter { name in
            name.hasPrefix(prefix) && name.hasSuffix(".img") && ToolCachePlatform.isUbuntuVersion(String(name.dropFirst(prefix.count).dropLast(4)))
        }.map { files.folder.appendingPathComponent($0).path }
        let images = onDisk + [platform.flatMap { cache.image(for: $0) }].compactMap { $0 }
        return images.isEmpty ? [] : images + [files.downloads.path]
    }

    // What sand takes before it boots anything: the cached images and the caches.
    static func heldBeforeBoots(caches: [URL], reading: DiskReading, tartHome: URL) -> DiskHoldings {
        DiskHoldings(
            imagesBytes: reading.allocatedBytes(under: tartHome.appendingPathComponent("cache", isDirectory: true)),
            cachesBytes: caches.map { reading.allocatedBytes(under: $0) }.reduce(0, +)
        )
    }

    func startLine(measured: Bool = false) -> String {
        let view = view()
        var line = "disk: \(limit.reserveText) stays free on \(view.volume) (\(DiskText.describe(view.freeBytes)) free now)"
        if let use = limit.useBytes {
            line += "; host.disk.use \(DiskText.describe(use)), sand takes \(DiskText.describe(view.takenBytes)) now (\(view.holdings.parts))"
        } else if measured {
            let held = Self.heldBeforeBoots(caches: caches(), reading: reading, tartHome: tartHome)
            line += "; no budget; cached images take \(DiskText.describe(held.imagesBytes)) and caches \(DiskText.describe(held.cachesBytes))"
        }
        return line
    }

    private var vmsFolder: URL {
        tartHome.appendingPathComponent("vms", isDirectory: true)
    }

    // The folder whose volume Tart clones onto, or the nearest one that exists.
    private var anchor: URL {
        var url = vmsFolder
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
            url.deleteLastPathComponent()
        }
        return url
    }

    func view(runnerCaches: [String] = []) -> DiskView {
        let anchor = anchor
        let free = (reading.freeBytes(at: anchor) ?? Int.max / 2) - pendingBytes
        var short: [String: DiskView.CacheVolume] = [:]
        let device = reading.device(of: anchor)
        for path in Set(runnerCaches) {
            let url = Self.existing(URL(fileURLWithPath: path))
            guard let other = reading.device(of: url), other != device, let cacheFree = reading.freeBytes(at: url), cacheFree < limit.reserveBytes else {
                continue
            }
            short[path] = .init(volume: reading.volumePath(of: url) ?? url.path, freeBytes: cacheFree)
        }
        let holdings = limit.useBytes == nil ? DiskHoldings() : holdings()
        return DiskView(
            volume: reading.volumePath(of: anchor) ?? anchor.path,
            freeBytes: free,
            reserveBytes: limit.reserveBytes,
            shortCacheVolumes: short,
            useBytes: limit.useBytes,
            takenBytes: holdings.totalBytes + pendingBytes + elsewhereBytes,
            holdings: holdings
        )
    }

    // Counts the boot at its allowance when it fits, until settle or forget.
    func admitBoot(_ name: String, warm: Bool, runnerCache: String? = nil) -> DiskVerdict {
        pending[name] = nil
        let view = view(runnerCaches: runnerCache.map { [$0] } ?? [])
        let allowance = DiskLimit.bootAllowanceBytes
        if view.freeBytes - allowance < limit.reserveBytes {
            return .floor(volume: view.volume, freeBytes: view.freeBytes, runnerCache: false)
        }
        if let runnerCache, let short = view.shortCacheVolumes[runnerCache] {
            return .floor(volume: short.volume, freeBytes: short.freeBytes, runnerCache: true)
        }
        if let use = limit.useBytes, view.takenBytes + allowance > use {
            return .budget(takenBytes: view.takenBytes, holdings: view.holdings)
        }
        pending[name] = (allowance, warm)
        vms[name] = warm
        return .fits
    }

    // A tool cache build under way: the builder's memory, which a suspend writes beside the VM on Tart's volume, and
    // the image it writes into `folder`, counted at what it has not written yet, since what it wrote already shows in
    // the free space and in the holdings.
    private struct BuildHold {
        let memoryBytes: Int
        let imageBytes: Int
        let folder: URL
        let newImagePrefix: String
        let onTartVolume: Bool
    }

    // A tool cache build counts against host.disk.reserve and host.disk.use as a boot does, beside what pending boots
    // and pulls were admitted for: it needs what it writes and the builder's memory plus `spare` above them, on Tart's
    // volume and on its image's own when that is another, and holds what it has not written yet until forget, so a
    // build and a boot are never let in on the same free space.
    func admitBuild(_ name: String, memoryBytes: Int, imageBytes: Int, folder: URL, newImagePrefix: String, spareBytes: Int) -> DiskVerdict {
        pending[name] = nil
        buildHolds[name] = nil
        let anchor = anchor
        let imageFolder = Self.existing(folder)
        let hold = BuildHold(
            memoryBytes: memoryBytes, imageBytes: imageBytes, folder: folder, newImagePrefix: newImagePrefix,
            onTartVolume: reading.device(of: imageFolder) == reading.device(of: anchor)
        )
        let unwritten = unwritten(hold)
        let floor = max(spareBytes, limit.reserveBytes)
        let view = view()
        if view.freeBytes - memoryBytes - (hold.onTartVolume ? unwritten : 0) < floor {
            return .floor(volume: view.volume, freeBytes: view.freeBytes, runnerCache: false)
        }
        if !hold.onTartVolume, let free = reading.freeBytes(at: imageFolder), free - unwritten < floor {
            return .floor(volume: reading.volumePath(of: imageFolder) ?? imageFolder.path, freeBytes: free, runnerCache: false)
        }
        if let use = limit.useBytes, view.takenBytes + memoryBytes + unwritten > use {
            return .budget(takenBytes: view.takenBytes, holdings: view.holdings)
        }
        buildHolds[name] = hold
        vms[name] = true
        return .fits
    }

    private func written(_ hold: BuildHold) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: hold.folder.path)) ?? []
        return names.filter { $0.hasPrefix(hold.newImagePrefix) }.map { reading.allocatedBytes(under: hold.folder.appendingPathComponent($0)) }.reduce(0, +)
    }

    private func unwritten(_ hold: BuildHold) -> Int {
        max(0, hold.imageBytes - written(hold))
    }

    // The runner started, so the VM's own size now shows in the free space and in its measured size.
    func settle(_ name: String) {
        pending[name] = nil
    }

    // The VM is gone.
    func forget(_ name: String) {
        pending[name] = nil
        buildHolds[name] = nil
        vms[name] = nil
    }

    // On-demand boots still on their way keep their allowance; VMs no longer tracked are gone.
    func syncOnDemand(booting: Set<String>, alive: Set<String>) {
        for (name, entry) in pending where !entry.warm && !booting.contains(name) {
            pending[name] = nil
        }
        for (name, warm) in vms where !warm && !alive.contains(name) {
            vms[name] = nil
        }
    }

    // A warm entry waits before its clone while the disk is short, and reads again every 15 seconds.
    func waitForBoot(_ name: String, runnerCache: String?, logger: Logger) async throws {
        var waitedSince: ContinuousClock.Instant?
        while true {
            let verdict = admitBoot(name, warm: true, runnerCache: runnerCache)
            if verdict == .fits {
                if let waitedSince {
                    logger.info("disk is free again after \(DoctorJobs.describe(waitedSince.duration(to: .now)))")
                }
                return
            }
            if waitedSince == nil {
                waitedSince = .now
                logger.info("waiting for disk: \(describe(verdict))")
            }
            try await Task.sleep(for: recheck)
        }
    }

    // Why a boot does not fit, for a waiting line.
    nonisolated func describe(_ verdict: DiskVerdict) -> String {
        switch verdict {
        case .fits:
            return "it fits"
        case let .floor(volume, free, runnerCache):
            let what = runnerCache ? " for the runner cache" : ""
            return "\(volume) has \(DiskText.describe(free)) free\(what) and \(limit.reserveText) stays free"
        case let .budget(taken, holdings):
            return "sand takes \(DiskText.describe(taken)) of its \(DiskText.describe(limit.useBytes ?? 0)) (\(holdings.parts))"
        }
    }

    // nil when the pull may start, or why not. A first pull needs only the allowance beside the floor, since an image's
    // size is known only once it is pulled; a refresh needs room for a second copy, which sits beside the cached one
    // until Tart removes the old one.
    func admitPull(_ source: String) -> String? {
        let free = (reading.freeBytes(at: anchor) ?? Int.max / 2) - pendingBytes
        let cached = cachedBytes(of: source)
        let need = cached ?? DiskLimit.bootAllowanceBytes
        guard free - limit.reserveBytes < need else {
            return nil
        }
        let volume = reading.volumePath(of: anchor) ?? anchor.path
        let room = DiskText.describe(max(0, free - limit.reserveBytes))
        if let cached {
            return "not pulling \(source) yet: a refresh needs \(DiskText.describe(cached)) beside the cached copy, and \(volume) has \(room) free above \(limit.reserveText)"
        }
        return "not pulling \(source) yet: \(volume) has \(room) free above \(limit.reserveText)"
    }

    // Admits the pull and holds what it was admitted for until endPull.
    func beginPull(_ source: String) -> String? {
        if let refusal = admitPull(source) {
            return refusal
        }
        pulling[source] = cachedBytes(of: source) ?? DiskLimit.bootAllowanceBytes
        return nil
    }

    func endPull(_ source: String) {
        pulling[source] = nil
    }

    // What boots, pulls and builds were admitted for on Tart's volume and have not written yet.
    private var pendingBytes: Int {
        pending.values.map(\.bytes).reduce(0, +) + pulling.values.reduce(0, +)
            + buildHolds.values.map { $0.memoryBytes + ($0.onTartVolume ? unwritten($0) : 0) }.reduce(0, +)
    }

    // What a build on another volume has not written yet, which counts toward host.disk.use only.
    private var elsewhereBytes: Int {
        buildHolds.values.filter { !$0.onTartVolume }.map(unwritten).reduce(0, +)
    }

    func waitForPull(_ source: String, logger: Logger) async throws {
        var logged = false
        while let refusal = admitPull(source) {
            if !logged {
                logged = true
                logger.info(refusal)
            }
            try await Task.sleep(for: recheck)
        }
    }

    private func cachedBytes(of source: String) -> Int? {
        guard let path = GuestOSDetector.ociCachePath(source) else {
            return nil
        }
        let url = path.reduce(tartHome.appendingPathComponent("cache/OCIs", isDirectory: true)) { $0.appendingPathComponent($1) }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return reading.allocatedBytes(under: url.resolvingSymlinksInPath())
    }

    // The cache walk and the caches are read at most once a minute; the VMs every time, since a guest can write fast.
    private func holdings() -> DiskHoldings {
        let now = ContinuousClock.now
        if measured.map({ $0.at.duration(to: now) >= lifetime }) ?? true {
            let held = Self.heldBeforeBoots(caches: caches(), reading: reading, tartHome: tartHome)
            measured = (now, held.imagesBytes, held.cachesBytes)
        }
        // A build's sealing builder runs in the place of its first builder, under a name of its own.
        let names = vms.keys.flatMap { buildHolds[$0] == nil ? [$0] : [$0, ToolCacheBuildSpec.sealerVM(builder: $0)] }
        let vmsBytes = names.map { reading.privateBytes(under: vmsFolder.appendingPathComponent($0, isDirectory: true)) }.reduce(0, +)
        let building = buildHolds.values.map(written).reduce(0, +)
        return DiskHoldings(imagesBytes: measured?.imagesBytes ?? 0, vmsBytes: vmsBytes, cachesBytes: (measured?.cachesBytes ?? 0) + building)
    }

    private static func existing(_ url: URL) -> URL {
        var url = url
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
            url.deleteLastPathComponent()
        }
        return url
    }
}

// The figures behind HostDisk, read with URL resource values and getattrlist, without a subprocess.
struct SystemDiskReading: DiskReading {
    func freeBytes(at url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
    }

    func totalBytes(at url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity
    }

    func volumePath(of url: URL) -> String? {
        (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume?.path
    }

    func device(of url: URL) -> Int? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? Int(info.st_dev) : nil
    }

    func allocatedBytes(under url: URL) -> Int {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileResourceIdentifierKey]
        if let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true {
            return values.totalFileAllocatedSize ?? 0
        }
        guard let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: []) else {
            return 0
        }
        var seen = Set<AnyHashable>()
        var total = 0
        for case let file as URL in walk {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true, values.isSymbolicLink != true else {
                continue
            }
            if let id = values.fileResourceIdentifier as? AnyHashable, !seen.insert(id).inserted {
                continue
            }
            total += values.totalFileAllocatedSize ?? 0
        }
        return total
    }

    func privateBytes(under url: URL) -> Int {
        guard let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: []) else {
            return 0
        }
        var total = 0
        for case let file as URL in walk where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            total += Self.privateSize(file.path) ?? 0
        }
        return total
    }

    // ATTR_CMNEXT_PRIVATESIZE: "the number of bytes that are not trapped inside a clone or snapshot, and which would be
    // freed immediately if the file were deleted" (man getattrlist).
    static func privateSize(_ path: String) -> Int? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buffer = [UInt8](repeating: 0, count: 64)
        let result = buffer.withUnsafeMutableBytes { bytes in
            getattrlist(path, &request, bytes.baseAddress, bytes.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW))
        }
        guard result == 0 else {
            return nil
        }
        return buffer.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 4, as: Int64.self)) }
    }
}
