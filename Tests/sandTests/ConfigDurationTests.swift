import Testing
@testable import sand

@Test(.removesTemporaryFolders, arguments: [
    ("30s", 30), ("1sec", 1), ("1second", 1), ("2seconds", 2),
    ("15m", 900), ("1min", 60), ("1minute", 60), ("5minutes", 300),
    ("2h", 7_200), ("1hr", 3_600), ("1hour", 3_600), ("3hours", 10_800),
    ("1d", 86_400), ("1day", 86_400), ("2days", 172_800),
    ("1w", 604_800), ("1week", 604_800), ("2weeks", 1_209_600),
    ("1month", 2_592_000), ("2months", 5_184_000),
])
func parsesEveryUnit(text: String, seconds: Int) {
    #expect(ConfigDuration(text)?.seconds == seconds)
}

@Test(.removesTemporaryFolders, arguments: ["1d", "1 d", "1  d", "1\td", " 1d ", "1 day", "1day", "\n1 day\n"])
func acceptsOptionalSpaceBetweenNumberAndUnit(text: String) {
    #expect(ConfigDuration(text)?.seconds == 86_400)
}

@Test(.removesTemporaryFolders) func mAlwaysMeansMinutes() {
    #expect(ConfigDuration("1m")?.seconds == 60)
    #expect(ConfigDuration("1month")?.seconds == 30 * 86_400)
    #expect(ConfigDuration("1M") == nil)
    #expect(ConfigDuration("1mo") == nil)
    #expect(ConfigDuration("1mon") == nil)
}

@Test(.removesTemporaryFolders, arguments: [
    "", " ", "d", "1", "30", "never", "always", "one day", "1x", "1y", "1year", "1ms",
    "1secs", "1mins", "1hrs", "1 d 2 h", "1d2h", "1 0s", "1d ago",
    "0s", "0 d", "00m", "-1d", "+1d", "1.5h", "1,5h", ".5h",
    "1S", "1D", "1Day", "1 MONTH", "1H",
    "\u{0661}d",
])
func rejectsOtherForms(text: String) {
    #expect(ConfigDuration(text) == nil)
}

@Test(.removesTemporaryFolders) func rejectsOverflow() {
    #expect(ConfigDuration("\(Int.max)s")?.seconds == Int.max)
    #expect(ConfigDuration("9223372036854775808s") == nil)
    #expect(ConfigDuration("\(Int.max)m") == nil)
    #expect(ConfigDuration("\(Int.max / 604_800 + 1)w") == nil)
}

@Test(.removesTemporaryFolders) func comparesBySeconds() throws {
    let quarter = try #require(ConfigDuration("15m"))
    let hour = try #require(ConfigDuration("1h"))
    #expect(quarter < hour)
    #expect(hour == ConfigDuration(seconds: 3_600))
    #expect(min(hour, quarter) == quarter)
}

@Test(.removesTemporaryFolders) func acceptedFormsNameEveryUnit() {
    for unit in ["s,", "sec,", "second(s)", "m,", "min,", "minute(s)", "h,", "hr,", "hour(s)", "d,", "day(s)", "w,", "week(s)", "month(s)", "30 days"] {
        #expect(ConfigDuration.acceptedForms.contains(unit))
    }
}
