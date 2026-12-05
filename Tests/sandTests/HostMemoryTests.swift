import Foundation
import Testing
@testable import sand

struct HostMemoryTests {
    @Test func theBudgetIsTheMacsMemoryLessTheReserveAndNeverBelowZero() {
        let mac = HostMemory(physicalMb: 24576)

        #expect(mac.budgetMb(reserveGb: nil) == 24576)
        #expect(mac.budgetMb(reserveGb: 4) == 20480)
        #expect(mac.budgetMb(reserveGb: 32) == 0)
        #expect(mac.budgetMb(reserveGb: Int.max) == 0)
        #expect(HostMemory.thisMac.physicalMb == Int(ProcessInfo.processInfo.physicalMemory / 1_048_576))
    }

    @Test func memoryReadsInGBWhenItIsAWholeNumberOfThem() {
        #expect(MemoryText.describe(8192) == "8 GB")
        #expect(MemoryText.describe(0) == "0 GB")
        #expect(MemoryText.describe(6113) == "6113 MiB")
        #expect(MemoryText.part(16384, of: 24576) == "16 of the 24 GB")
        #expect(MemoryText.part(6113, of: 24576) == "6113 MiB of the 24 GB")
        #expect(MemoryText.free(4096, of: 24576) == "4 GB of the 24 GB")
        #expect(MemoryText.free(-2048, of: 24576) == "0 GB of the 24 GB")
    }
}
