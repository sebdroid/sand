import Foundation
import Testing
@testable import sand

struct HostLimitsTests {
    @Test func theBudgetIsTheSmallerOfUseAndTheMacsMemoryLessTheReserveAndNeverBelowZero() {
        #expect(MemoryLimit(physicalMb: 24576).budgetMb == 22528)
        #expect(MemoryLimit(physicalMb: 16384).budgetMb == 14336)
        #expect(MemoryLimit(physicalMb: 24576, reserveMb: 4096).budgetMb == 20480)
        #expect(MemoryLimit(physicalMb: 24576, reserveMb: 32768).budgetMb == 0)
        #expect(MemoryLimit(physicalMb: 24576, useMb: 15360).budgetMb == 15360)
        #expect(MemoryLimit(physicalMb: 24576, useMb: 23552).budgetMb == 22528)
        #expect(MemoryLimit(physicalMb: 24576, useMb: 15360).usesLimit)
        #expect(!MemoryLimit(physicalMb: 24576, useMb: 22528).usesLimit)
        #expect(HostFacts.thisMac.physicalMb == Int(ProcessInfo.processInfo.physicalMemory / 1_048_576))
    }

    @Test func theLimitIsReadFromTheHostSectionWithAShareOfTheMacsMemory() {
        let mac = HostFacts(physicalMb: 24576)

        #expect(MemoryLimit(nil, on: mac) == MemoryLimit(physicalMb: 24576, useMb: nil, reserveMb: 2048))
        #expect(MemoryLimit(.init(use: "85%", reserve: "1.5GB"), on: mac) == MemoryLimit(physicalMb: 24576, useMb: 20889, reserveMb: 1536))
        #expect(MemoryLimit(.init(use: "20480 MiB", reserve: "10%"), on: mac) == MemoryLimit(physicalMb: 24576, useMb: 20480, reserveMb: 2457))
        #expect(MemoryLimit(.init(use: "lots", reserve: "-1GB"), on: mac) == MemoryLimit(physicalMb: 24576))
    }

    @Test func everyVMCountsAtOnePointZeroFiveTimesWhatItIsGivenRoundedUp() {
        #expect(MemoryLimit.vmFactor == 1.05)
        #expect(MemoryLimit.counted(8192) == 8602)
        #expect(MemoryLimit.counted(4096) == 4301)
        #expect(MemoryLimit.counted(1000) == 1050)
        #expect(MemoryLimit.counted(0) == 0)
        #expect(MemorySize.known(8192, from: .image).countedMb == 8602)
        #expect(MemorySize.notPulled.countedMb == nil)
    }

    @Test func memoryReadsInGBOf1024MiBToATenth() {
        #expect(MemoryText.describe(8192) == "8 GB")
        #expect(MemoryText.describe(0) == "0 GB")
        #expect(MemoryText.describe(8602) == "8.4 GB")
        #expect(MemoryText.describe(6113) == "6 GB")
        #expect(MemoryText.describe(-512) == "-0.5 GB")
        #expect(MemoryText.part(16384, of: 24576) == "16 of the 24 GB")
        #expect(MemoryText.part(17204, of: 22528) == "16.8 of the 22 GB")
        #expect(MemoryText.free(4096, of: 24576) == "4 GB of the 24 GB")
        #expect(MemoryText.free(-2048, of: 24576) == "0 GB of the 24 GB")
    }
}
