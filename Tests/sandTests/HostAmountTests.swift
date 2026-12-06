import Testing
@testable import sand

struct HostAmountTests {
    private func parse(_ text: String, _ kind: HostAmount.Kind) -> HostAmount? {
        try? HostAmount.parse(text, as: kind).get()
    }

    @Test func aMemoryGBIs1024MiBAndAStorageGBIsAThousandMB() {
        #expect(parse("2GB", .memory) == .bytes(2 << 30))
        #expect(parse("2GB", .storage) == .bytes(2_000_000_000))
        #expect(parse("512MB", .memory) == .bytes(512 << 20))
        #expect(parse("512MB", .storage) == .bytes(512_000_000))
        #expect(parse("64KB", .memory) == .bytes(65536))
        #expect(parse("1TB", .storage) == .bytes(1_000_000_000_000))
        #expect(parse("100B", .storage) == .bytes(100))
    }

    @Test func binaryUnitsAreBinaryForBoth() {
        #expect(parse("2GiB", .storage) == .bytes(2 << 30))
        #expect(parse("2GiB", .memory) == .bytes(2 << 30))
        #expect(parse("1TiB", .storage) == .bytes(1 << 40))
        #expect(parse("3MiB", .memory) == .bytes(3 << 20))
    }

    @Test func unitsReadWithoutRegardToCaseAndWithOrWithoutASpace() {
        for text in ["15GB", "15gb", "15Gb", "15 GB", "15  gb", " 15GB "] {
            #expect(parse(text, .memory) == .bytes(15 << 30), "\(text)")
        }
        #expect(parse("1.5gib", .storage) == .bytes(3 << 29))
    }

    @Test func aSingleLetterUnitReadsAsItsBUnitAndABareZeroNeedsNone() {
        #expect(parse("15G", .memory) == .bytes(15 << 30))
        #expect(parse("15 g", .storage) == .bytes(15_000_000_000))
        #expect(parse("512M", .memory) == .bytes(512 << 20))
        #expect(parse("2T", .storage) == .bytes(2_000_000_000_000))
        #expect(parse("0", .memory) == .bytes(0))
        #expect(parse("0.0", .storage) == .bytes(0))
    }

    @Test func aDecimalSizeRoundsUpToAWholeByte() {
        #expect(parse("1.5GB", .memory) == .bytes(1536 << 20))
        #expect(parse("0.5KB", .storage) == .bytes(500))
        #expect(parse("0.0001KB", .storage) == .bytes(1))
    }

    @Test func aShareIsAWholeNumberFrom0To100() {
        #expect(parse("85%", .memory) == .percent(85))
        #expect(parse("85 %", .storage) == .percent(85))
        #expect(parse("0%", .cores) == .percent(0))
        #expect(parse("100%", .cores) == .percent(100))
        #expect(HostAmount.parse("101%", as: .memory) == .failure(.percent("101%")))
        #expect(HostAmount.parse("-5%", as: .memory) == .failure(.percent("-5%")))
        #expect(HostAmount.parse("2.5%", as: .memory) == .failure(.percent("2.5%")))
    }

    @Test func coresArePlainWholeNumbersOrAShare() {
        #expect(parse("6", .cores) == .count(6))
        #expect(parse("0", .cores) == .count(0))
        #expect(parse("75%", .cores) == .percent(75))
        #expect(HostAmount.parse("2.5", as: .cores) == .failure(.notAnAmount("2.5", .cores)))
        #expect(HostAmount.parse("6GB", as: .cores) == .failure(.notAnAmount("6GB", .cores)))
        #expect(HostAmount.parse("-1", as: .cores) == .failure(.notAnAmount("-1", .cores)))
    }

    @Test func aSizeWithoutAUnitOrWithAnUnknownOneIsRefusedWithAnExample() {
        #expect(HostAmount.parse("15", as: .memory) == .failure(.noUnit("15", .memory)))
        #expect(HostAmount.parse("15", as: .memory).failureText == "'15' has no unit; write it as a size such as 16GB or 512MB, or a share such as 85%")
        #expect(HostAmount.parse("15GiGs", as: .storage).failureText == "'15GiGs' has a unit sand does not know; write it as a size such as 40GB or 1TB, or a share such as 50%")
        #expect(HostAmount.parse("lots", as: .memory) == .failure(.notAnAmount("lots", .memory)))
        #expect(HostAmount.parse("-2GB", as: .memory) == .failure(.notAnAmount("-2GB", .memory)))
        #expect(HostAmount.parse("1.2.3GB", as: .memory) == .failure(.notAnAmount("1.2.3GB", .memory)))
        #expect(HostAmount.parse(".5GB", as: .memory) == .failure(.notAnAmount(".5GB", .memory)))
        #expect(HostAmount.parse("", as: .memory) == .failure(.empty))
    }

    @Test func aHugeSizeIsCappedSoSumsCannotOverflow() {
        #expect(parse("99999999999999999999TB", .storage) == .bytes(HostAmount.largest))
        #expect(parse("99999999999999999999", .cores) == nil)
    }

    @Test func anAmountResolvesInWholeUnitsAndAShareOfTheWhole() {
        #expect(HostAmount.bytes(2 << 30).resolved(unit: 1 << 20, of: 0) == 2048)
        #expect(HostAmount.bytes((2 << 20) + 1).resolved(unit: 1 << 20, of: 0) == 3)
        #expect(HostAmount.percent(85).resolved(unit: 1 << 20, of: 24576) == 20889)
        #expect(HostAmount.count(6).resolved(of: 10) == 6)
        #expect(HostAmount.percent(75).resolved(of: 10) == 7)
    }
}

extension Result where Failure == HostAmountError {
    var failureText: String? {
        if case let .failure(error) = self {
            return error.description
        }
        return nil
    }
}
