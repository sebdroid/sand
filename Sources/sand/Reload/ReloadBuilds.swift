import Foundation

// The tool cache build that holds a place when a reload comes, which the reload suspends, waits for, stops part way or
// cancels before its drain.
protocol ReloadBuilds: Sendable {
    func inSlot() async -> ToolCacheBuilds.InSlot?
    // Why the new config does not want the build as it is, or nil when it does.
    func unwanted(_ build: ToolCacheBuilds.InSlot, by config: Config) -> String?
    // Whether the new config's warm VMs leave the place a build of this image holds to none: both macOS slots for a
    // macOS build, or for a Linux one the memory or cores of the host budget its builder needs. Without a build in a
    // place, the macOS slots of a suspended builder.
    func warmLeavesNoPlace(_ build: ToolCacheBuilds.InSlot?, by config: Config) -> Bool
    func suspend() async -> ToolCacheSuspendControl.Answer
    func stop(discard: Bool) async
    // Builders an earlier sand left suspended whose place the new config's warm VMs leave to none, stopped part way as a
    // suspended build in a place is: the builds stopped.
    func stopSuspended(leavingNoPlace config: Config) async -> [ToolCacheBuilds.Stopped]
    func hold() async
    func releaseHold() async
    // The reload that asked the build to suspend no longer waits for it.
    func noRequestWaits() async
    // Why a build of the cache of this name stopped part way now starts again from an empty image, or nil when it is
    // picked up.
    func startsAgain(_ name: String) async -> String?
    func ended(_ image: String) async -> String
}

struct ToolCacheReloadBuilds: ReloadBuilds {
    let builds: ToolCacheBuilds
    let only: [String]
    let guest: @Sendable (Config.VM) -> GuestOS?
    // What the new config's Linux targets and the host budget's sizes are read with.
    var detector: GuestOSDetector? = nil
    var facts: ImageFactsStore? = nil
    var host = HostFacts.thisMac

    func inSlot() async -> ToolCacheBuilds.InSlot? {
        await builds.inSlot()
    }

    // The redesign's three conditions: the image is still a target, with the same fingerprint, and the image the
    // builder boots from is still served for it.
    func unwanted(_ build: ToolCacheBuilds.InSlot, by config: Config) -> String? {
        guard let target = ToolCacheBuilds.targets(config: config, only: only, guest: guest, facts: facts, detector: detector, token: { _ in nil }).first(where: { $0.image == build.image }) else {
            return "the new config no longer uses it"
        }
        guard target.spec.fingerprint == build.fingerprint else {
            return "the new config changes what it holds"
        }
        guard target.sources.contains(where: { $0.resolvedSource == build.base }) else {
            return "the new config no longer serves the image it is built from"
        }
        return nil
    }

    func warmLeavesNoPlace(_ build: ToolCacheBuilds.InSlot?, by config: Config) -> Bool {
        guard let build, build.platform != .macOS else {
            return ToolCacheBuilds.warmMacOSVMs(config: config, only: only, guest: guest) >= MacOSSlots.capacity
        }
        return warmLeavesNoRoom(base: build.base, by: config)
    }

    // Whether the new config's warm VMs leave a Linux builder of this base image no memory or cores in the host budget.
    private func warmLeavesNoRoom(base: String, by config: Config) -> Bool {
        let (vms, warm) = ToolCacheBuilds.served(config: config, only: only, guest: guest)
        guard let detector, let builder = (vms + warm).map(\.vm).first(where: { $0.source.resolvedSource == base && guest($0) == .linux }) else {
            return false
        }
        return ToolCacheBuilds.builderShortfall(config: config, only: only, detector: detector, host: host, builder: builder) != nil
    }

    func suspend() async -> ToolCacheSuspendControl.Answer {
        await builds.suspendInSlot()
    }

    func stop(discard: Bool) async {
        await builds.stopInSlot(discard: discard)
    }

    func stopSuspended(leavingNoPlace config: Config) async -> [ToolCacheBuilds.Stopped] {
        let macOS = warmLeavesNoPlace(nil, by: config)
        return await builds.stopSuspended { platform, base in
            platform == .macOS ? macOS : warmLeavesNoRoom(base: base, by: config)
        }
    }

    func hold() async {
        await builds.hold()
    }

    func releaseHold() async {
        await builds.releaseHold()
    }

    func noRequestWaits() async {
        await builds.noRequestWaits()
    }

    func startsAgain(_ name: String) async -> String? {
        await builds.startsAgain(name)
    }

    func ended(_ image: String) async -> String {
        await builds.ended(image)
    }
}
