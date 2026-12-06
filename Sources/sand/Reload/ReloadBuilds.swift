import Foundation

// The tool cache build that holds a place when a reload comes, which the reload suspends, waits for, stops part way or
// cancels before its drain.
protocol ReloadBuilds: Sendable {
    func inSlot() async -> ToolCacheBuilds.InSlot?
    // Why the new config does not want the build as it is, or nil when it does.
    func unwanted(_ build: ToolCacheBuilds.InSlot, by config: Config) -> String?
    // The new config's warm VMs that count as macOS, which together may need both slots.
    func warmMacOSVMs(_ config: Config) -> Int
    func suspend() async -> ToolCacheSuspendControl.Answer
    func stop(discard: Bool) async
    // Builders an earlier sand left suspended, stopped part way as a suspended build in a place is: the names stopped.
    func stopSuspended() async -> [String]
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

    func inSlot() async -> ToolCacheBuilds.InSlot? {
        await builds.inSlot()
    }

    // The redesign's three conditions: the image is still a target, with the same fingerprint, and the image the
    // builder boots from is still served for it.
    func unwanted(_ build: ToolCacheBuilds.InSlot, by config: Config) -> String? {
        guard let target = ToolCacheBuilds.targets(config: config, only: only, guest: guest, token: { _ in nil }).first(where: { $0.image == build.image }) else {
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

    func warmMacOSVMs(_ config: Config) -> Int {
        ToolCacheBuilds.warmMacOSVMs(config: config, only: only, guest: guest)
    }

    func suspend() async -> ToolCacheSuspendControl.Answer {
        await builds.suspendInSlot()
    }

    func stop(discard: Bool) async {
        await builds.stopInSlot(discard: discard)
    }

    func stopSuspended() async -> [String] {
        await builds.stopSuspended()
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
