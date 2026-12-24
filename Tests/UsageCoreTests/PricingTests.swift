import Foundation
import Testing

@testable import UsageCore

/// Pricing is pure arithmetic over a static table: no filesystem, network, or Keychain
/// access, so no `Paths` override is needed here.
struct PricingTests {

    // MARK: - Fixed instants

    /// Any instant will do: no listed model's price depends on the date.
    private static let date = ISO8601.date(from: "2026-12-01T12:00:00.000Z")!

    private static let cents = 1e-9

    // MARK: - Base rates

    @Test("Opus 5 is 5.00 / 25.00 per MTok")
    func opus5BaseRate() {
        let rate = Pricing.rate(for: "claude-opus-5", on: Self.date)
        #expect(rate == ModelRate(inputPerMTok: 5.00, outputPerMTok: 25.00))
    }

    @Test("The whole Opus family shares the 5.00 / 25.00 rate")
    func opusFamilyRates() {
        for model in ["claude-opus-5", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6"] {
            let rate = Pricing.rate(for: model, on: Self.date)
            #expect(rate?.inputPerMTok == 5.00, "\(model) input")
            #expect(rate?.outputPerMTok == 25.00, "\(model) output")
        }
    }

    @Test("Haiku 4.5 and Fable 5 carry their own rates")
    func haikuAndFableRates() {
        #expect(Pricing.rate(for: "claude-haiku-4-5", on: Self.date)
            == ModelRate(inputPerMTok: 1.00, outputPerMTok: 5.00))
        #expect(Pricing.rate(for: "claude-fable-5", on: Self.date)
            == ModelRate(inputPerMTok: 10.00, outputPerMTok: 50.00))
    }

    @Test("The 5.5 and 5.6 generations and Fable / Mythos 5.1–5.2 are priced")
    func latestModelRates() throws {
        let cases: [(String, Double, Double, Double)] = [
            ("claude-opus-5-6", 4.00, 20.00, 0.20),
            ("claude-sonnet-5-6", 2.00, 10.00, 0.10),
            ("claude-opus-5-5", 4.00, 20.00, 0.20),
            ("claude-sonnet-5-5", 2.00, 10.00, 0.10),
            ("claude-haiku-5-5", 0.10, 0.50, 0.01),
            ("claude-fable-5-2", 8.00, 40.00, 0.20),
            ("claude-mythos-5-2", 8.00, 40.00, 0.20),
            ("claude-fable-5-1", 10.00, 50.00, 0.25),
            ("claude-mythos-5-1", 10.00, 50.00, 0.25),
        ]
        for (model, input, output, cacheRead) in cases {
            let rate = try #require(Pricing.rate(for: model, on: Self.date), "\(model)")
            #expect(rate.inputPerMTok == input, "\(model) input")
            #expect(rate.outputPerMTok == output, "\(model) output")
            #expect(abs(rate.cacheReadPerMTok - cacheRead) < Self.cents, "\(model) cache read")
            #expect(Pricing.cost(TokenCounts(output: 1_000_000), model: model, on: Self.date) == output)
        }
    }

    /// The rise to 3.00 / 15.00 announced for 2026-09-01 never happened.
    @Test("Sonnet 5 is 2.00 / 10.00 on both sides of 2026-09-01")
    func sonnet5KeepsItsLaunchPrice() throws {
        let launch = ModelRate(inputPerMTok: 2.00, outputPerMTok: 10.00)
        for stamp in ["2026-08-15T12:00:00Z", "2026-09-01T00:00:00Z", "2026-12-01T12:00:00Z"] {
            let date = try #require(ISO8601.date(from: stamp))
            #expect(Pricing.rate(for: "claude-sonnet-5", on: date) == launch, "\(stamp)")
        }
    }

    // MARK: - Cache multipliers

    @Test("Opus 5 cache multipliers are exact: 0.50 read, 6.25 write-5m, 10.00 write-1h")
    func opus5CacheMultipliers() throws {
        let rate = try #require(Pricing.rate(for: "claude-opus-5", on: Self.date))
        #expect(abs(rate.cacheReadPerMTok - 0.50) < Self.cents)
        #expect(abs(rate.cacheWrite5mPerMTok - 6.25) < Self.cents)
        #expect(abs(rate.cacheWrite1hPerMTok - 10.00) < Self.cents)
    }

    @Test("Sonnet 5 cache rates derive from its 2.00 input rate")
    func sonnet5CacheMultipliers() throws {
        let rate = try #require(Pricing.rate(for: "claude-sonnet-5", on: Self.date))
        #expect(abs(rate.cacheReadPerMTok - 0.20) < Self.cents)
        #expect(abs(rate.cacheWrite5mPerMTok - 2.50) < Self.cents)
        #expect(abs(rate.cacheWrite1hPerMTok - 4.00) < Self.cents)
    }

    // MARK: - Unpriced models

    @Test("<synthetic> has no rate and contributes no cost")
    func syntheticIsUnpriced() {
        let tokens = TokenCounts(input: 5_000_000, output: 5_000_000, cacheCreate: 1_000_000,
                                 cacheRead: 9_000_000, cacheCreate5m: 1_000_000)
        #expect(Pricing.rate(for: "<synthetic>", on: Self.date) == nil)
        #expect(Pricing.cost(tokens, model: "<synthetic>", on: Self.date) == 0)
        #expect(Pricing.syntheticModel == "<synthetic>")
    }

    @Test("An unrecognised model id has no rate and contributes no cost")
    func unknownModelIsUnpriced() {
        let tokens = TokenCounts(input: 1_000_000, output: 1_000_000)
        #expect(Pricing.rate(for: "claude-imaginary-9", on: Self.date) == nil)
        #expect(Pricing.cost(tokens, model: "claude-imaginary-9", on: Self.date) == 0)
        #expect(Pricing.rate(for: "", on: Self.date) == nil)
    }

    // MARK: - Cost arithmetic

    @Test("A multi-field TokenCounts sums to the hand-computed total")
    func handComputedMultiFieldTotal() {
        // Opus 5: input 5.00, output 25.00, read 0.50, write-5m 6.25, write-1h 10.00.
        let tokens = TokenCounts(
            input: 1_000_000,       // 1.0 × 5.00  =  5.00
            output: 1_000_000,      // 1.0 × 25.00 = 25.00
            cacheCreate: 300_000,   // total of the two buckets below — not priced again
            cacheRead: 2_000_000,   // 2.0 × 0.50  =  1.00
            cacheCreate5m: 200_000, // 0.2 × 6.25  =  1.25
            cacheCreate1h: 100_000  // 0.1 × 10.00 =  1.00
        )
        let cost = Pricing.cost(tokens, model: "claude-opus-5", on: Self.date)
        #expect(abs(cost - 33.25) < Self.cents)
    }

    @Test("A fully split cacheCreate is priced once, not twice")
    func splitCacheCreateIsNotDoubleCounted() {
        let split = TokenCounts(cacheCreate: 300_000, cacheCreate5m: 200_000, cacheCreate1h: 100_000)
        let cost = Pricing.cost(split, model: "claude-opus-5", on: Self.date)
        // 0.2 × 6.25 + 0.1 × 10.00 = 2.25 — the 300_000 total adds nothing.
        #expect(abs(cost - 2.25) < Self.cents)

        // Same split with the total left unreported must cost the same.
        let withoutTotal = TokenCounts(cacheCreate5m: 200_000, cacheCreate1h: 100_000)
        let sameCost = Pricing.cost(withoutTotal, model: "claude-opus-5", on: Self.date)
        #expect(abs(sameCost - cost) < Self.cents)
    }

    @Test("cacheCreate with no 5m/1h split falls back to the 5-minute rate")
    func unsplitCacheCreateUsesFiveMinuteRate() {
        let tokens = TokenCounts(cacheCreate: 400_000)
        let cost = Pricing.cost(tokens, model: "claude-opus-5", on: Self.date)
        // 0.4 × 6.25 = 2.50
        #expect(abs(cost - 2.50) < Self.cents)

        // The fallback must be the 5-minute rate, not the 1-hour rate.
        let atOneHourRate = 0.4 * 10.00
        #expect(abs(cost - atOneHourRate) > Self.cents)
    }

    @Test("A partially split cacheCreate prices the remainder at the 5-minute rate")
    func partiallySplitCacheCreateChargesRemainder() {
        // Dedup takes the element-wise MAX of each token field, so a row can end up with
        // a `cacheCreate` total that its 5m/1h split does not fully account for. The
        // unaccounted remainder is charged at the 5-minute rate rather than dropped.
        let partial = TokenCounts(cacheCreate: 1_000_000, cacheCreate5m: 400_000)
        let cost = Pricing.cost(partial, model: "claude-opus-5", on: Self.date)
        // 0.4 × 6.25 (reported 5m) + 0.6 × 6.25 (remainder) = 6.25
        #expect(abs(cost - 6.25) < Self.cents)
        // Dropping the remainder would undercharge to 2.50.
        #expect(abs(cost - 2.50) > Self.cents)

        // Same with the remainder falling outside a reported 1-hour bucket.
        let withHour = TokenCounts(cacheCreate: 1_000_000, cacheCreate5m: 200_000,
                                   cacheCreate1h: 300_000)
        let hourCost = Pricing.cost(withHour, model: "claude-opus-5", on: Self.date)
        // 0.2 × 6.25 + 0.3 × 10.00 + 0.5 × 6.25 (remainder) = 1.25 + 3.00 + 3.125
        #expect(abs(hourCost - 7.375) < Self.cents)
    }

    @Test("A split larger than the reported total never subtracts cost")
    func overReportedSplitDoesNotGoNegative() {
        // The other side of the MAX-merge: the split can exceed the total. The remainder
        // clamps at zero instead of crediting the difference back.
        let overReported = TokenCounts(cacheCreate: 100_000, cacheCreate5m: 400_000,
                                       cacheCreate1h: 200_000)
        let cost = Pricing.cost(overReported, model: "claude-opus-5", on: Self.date)
        // 0.4 × 6.25 + 0.2 × 10.00 = 2.50 + 2.00 = 4.50, with no negative remainder.
        #expect(abs(cost - 4.50) < Self.cents)
        #expect(cost > 0)
    }

    @Test("Zero tokens cost nothing on a priced model")
    func zeroTokensCostNothing() {
        #expect(Pricing.cost(.zero, model: "claude-opus-5", on: Self.date) == 0)
    }

    @Test("Cost scales linearly with token count")
    func costScalesLinearly() {
        let single = TokenCounts(input: 100_000, output: 50_000, cacheRead: 400_000)
        let doubled = single + single
        let a = Pricing.cost(single, model: "claude-haiku-4-5", on: Self.date)
        let b = Pricing.cost(doubled, model: "claude-haiku-4-5", on: Self.date)
        #expect(abs(b - 2 * a) < Self.cents)
        // Haiku 4.5: 0.1 × 1.00 + 0.05 × 5.00 + 0.4 × 0.10 = 0.39
        #expect(abs(a - 0.39) < Self.cents)
    }
}
