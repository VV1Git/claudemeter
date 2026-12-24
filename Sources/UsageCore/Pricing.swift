import Foundation

// MARK: - Model rate

/// Published per-million-token rates for one model.
///
/// Only the two base rates are stored: the cache rates are fixed multiples of the
/// model's input rate, so deriving them keeps a model's five numbers from ever
/// drifting out of agreement with each other.
public struct ModelRate: Sendable, Equatable {
    /// The published multiples of a model's base input rate.
    ///
    /// Named rather than inlined because `ProjectionEngine.weight` needs the same ratios to
    /// weight tokens by relative spend. Two copies of 1.25 and 2.0 in separate files is one
    /// copy too many: the burn rate would keep pricing cache writes the old way for as long
    /// as it took someone to notice.
    public static let cacheWrite5mMultiple: Double = 1.25
    public static let cacheWrite1hMultiple: Double = 2.0
    public static let cacheReadMultiple: Double = 0.10
    /// Every model in the table prices output at five times its input rate.
    public static let outputMultiple: Double = 5.0

    public let inputPerMTok: Double
    public let outputPerMTok: Double
    /// A published cache-read rate that breaks from `cacheReadMultiple`. Opus and Sonnet from
    /// 5.5 on, and Fable and Mythos from 5.1 on, cut cache reads below 0.1× input, so a
    /// derived rate would overprice the cache reads that dominate most usage.
    private let cacheReadOverride: Double?

    public init(inputPerMTok: Double, outputPerMTok: Double, cacheReadPerMTok: Double? = nil) {
        self.inputPerMTok = inputPerMTok
        self.outputPerMTok = outputPerMTok
        self.cacheReadOverride = cacheReadPerMTok
    }

    /// Cache write with the 5-minute TTL: 1.25× the base input rate.
    public var cacheWrite5mPerMTok: Double { inputPerMTok * Self.cacheWrite5mMultiple }

    /// Cache write with the 1-hour TTL: 2× the base input rate.
    public var cacheWrite1hPerMTok: Double { inputPerMTok * Self.cacheWrite1hMultiple }

    /// Cache read: the published rate where one is set, else 0.1× the base input rate.
    public var cacheReadPerMTok: Double { cacheReadOverride ?? inputPerMTok * Self.cacheReadMultiple }
}

// MARK: - Pricing

/// Cost-equivalence for locally observed token usage.
///
/// A subscription isn't billed per token, so nothing here is a bill — it is the
/// equivalent spend at published API rates, which is the only figure that makes usage
/// across models comparable.
public enum Pricing {
    /// Standard published rates, per million tokens.
    ///
    /// Claude Haiku 5.5 is listed at its rate for prompts up to 100K tokens; longer prompts
    /// bill at $0.50 / $2.50, which this per-model table can't express, so those read low.
    private static let standardRates: [String: ModelRate] = [
        "claude-fable-5-2": ModelRate(inputPerMTok: 8.00, outputPerMTok: 40.00, cacheReadPerMTok: 0.20),
        "claude-mythos-5-2": ModelRate(inputPerMTok: 8.00, outputPerMTok: 40.00, cacheReadPerMTok: 0.20),
        "claude-fable-5-1": ModelRate(inputPerMTok: 10.00, outputPerMTok: 50.00, cacheReadPerMTok: 0.25),
        "claude-mythos-5-1": ModelRate(inputPerMTok: 10.00, outputPerMTok: 50.00, cacheReadPerMTok: 0.25),
        "claude-opus-5-6": ModelRate(inputPerMTok: 4.00, outputPerMTok: 20.00, cacheReadPerMTok: 0.20),
        "claude-sonnet-5-6": ModelRate(inputPerMTok: 2.00, outputPerMTok: 10.00, cacheReadPerMTok: 0.10),
        "claude-opus-5-5": ModelRate(inputPerMTok: 4.00, outputPerMTok: 20.00, cacheReadPerMTok: 0.20),
        "claude-sonnet-5-5": ModelRate(inputPerMTok: 2.00, outputPerMTok: 10.00, cacheReadPerMTok: 0.10),
        "claude-haiku-5-5": ModelRate(inputPerMTok: 0.10, outputPerMTok: 0.50),
        "claude-opus-5": ModelRate(inputPerMTok: 5.00, outputPerMTok: 25.00),
        "claude-opus-4-8": ModelRate(inputPerMTok: 5.00, outputPerMTok: 25.00),
        "claude-opus-4-7": ModelRate(inputPerMTok: 5.00, outputPerMTok: 25.00),
        "claude-opus-4-6": ModelRate(inputPerMTok: 5.00, outputPerMTok: 25.00),
        // Launched as introductory pricing; the rise to $3 / $15 on 2026-09-01 was cancelled.
        "claude-sonnet-5": ModelRate(inputPerMTok: 2.00, outputPerMTok: 10.00),
        "claude-sonnet-4-6": ModelRate(inputPerMTok: 3.00, outputPerMTok: 15.00),
        "claude-haiku-4-5": ModelRate(inputPerMTok: 1.00, outputPerMTok: 5.00),
        "claude-fable-5": ModelRate(inputPerMTok: 10.00, outputPerMTok: 50.00),
    ]

    private static let tokensPerMTok = 1_000_000.0

    /// `nil` for `<synthetic>` and unrecognised ids.
    ///
    /// `date` is when the tokens were spent, so that a price change can be applied to the events
    /// after it without repricing history. No listed model has changed price, so it is unread.
    public static func rate(for model: String, on date: Date) -> ModelRate? {
        standardRates[canonical(model)]
    }

    /// A model id with any dated alias suffix removed: `claude-opus-4-5-20251101` keys the
    /// same rate as `claude-opus-4-5`.
    ///
    /// Transcripts carry whichever form the request was made with, and the table holds only
    /// the undated one. Without this, a pinned or dated id misses the lookup and prices at
    /// nothing — while `ModelUsage.displayName`, which already strips date suffixes, still
    /// labels the row with the correct model name. The result would be a row that looks
    /// entirely normal and reads $0.00.
    static func canonical(_ model: String) -> String {
        guard let marker = model.lastIndex(of: "-") else { return model }
        let suffix = model[model.index(after: marker)...]
        guard suffix.count == 8, suffix.allSatisfy(\.isNumber) else { return model }
        return String(model[..<marker])
    }

    /// Equivalent cost in USD at published API rates. 0 when the model has no rate.
    public static func cost(_ tokens: TokenCounts, model: String, on date: Date) -> Double {
        guard let rate = rate(for: model, on: date) else { return 0 }

        // `cacheCreate` is the *total* of the two TTL buckets, so pricing it in addition
        // to `cacheCreate5m` + `cacheCreate1h` would charge every cache write twice. The
        // split is what gets priced; whatever the split fails to account for is charged at
        // the 5-minute rate, which is both the cheaper write and the API default TTL.
        let split = tokens.cacheCreate5m + tokens.cacheCreate1h
        let unsplitCreate = max(0, tokens.cacheCreate - split)

        var dollars = 0.0
        dollars += Double(tokens.input) / tokensPerMTok * rate.inputPerMTok
        dollars += Double(tokens.output) / tokensPerMTok * rate.outputPerMTok
        dollars += Double(tokens.cacheRead) / tokensPerMTok * rate.cacheReadPerMTok
        dollars += Double(tokens.cacheCreate5m + unsplitCreate) / tokensPerMTok * rate.cacheWrite5mPerMTok
        dollars += Double(tokens.cacheCreate1h) / tokensPerMTok * rate.cacheWrite1hPerMTok
        return dollars
    }

    /// The model id the transcripts use for rows that never reached a real model.
    /// Excluded from all token and cost math.
    public static let syntheticModel = "<synthetic>"
}
