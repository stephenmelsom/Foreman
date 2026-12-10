import Foundation

/// API list prices, for estimating a run's cost. From https://platform.claude.com/docs/en/about-claude/pricing
/// (read December 2026). A model that isn't listed has no price; add new ones here.
struct ModelPricing: Equatable {
    /// US dollars per million tokens.
    var input: Double
    var output: Double
    var cacheRead: Double
    /// Whether the model has fast mode, which doubles every token price.
    var hasFast = false

    var cacheWrite5m: Double { input * 1.25 }
    var cacheWrite1h: Double { input * 2 }

    /// US dollars per web search.
    static let webSearch = 0.01

    /// The price of one request to `model` (a full id, with or without a date or `[1m]` suffix) with `promptTokens`
    /// of input, cached or not.
    static func of(model: String, promptTokens: Int) -> ModelPricing? {
        let id = model.replacing(#/\[[^\]]*\]$/#, with: "").replacing(#/-\d{8}$/#, with: "")
        if id == "claude-haiku-5-5", promptTokens > 100_000 { return .init(input: 0.5, output: 2.5, cacheRead: 0.05) }
        return table[id]
    }

    private static let table: [String: ModelPricing] = [
        "claude-fable-5-2": .init(input: 8, output: 40, cacheRead: 0.2, hasFast: true),
        "claude-mythos-5-2": .init(input: 8, output: 40, cacheRead: 0.2, hasFast: true),
        "claude-fable-5-1": .init(input: 10, output: 50, cacheRead: 0.25),
        "claude-mythos-5-1": .init(input: 10, output: 50, cacheRead: 0.25),
        "claude-fable-5": .init(input: 10, output: 50, cacheRead: 1),
        "claude-mythos-5": .init(input: 10, output: 50, cacheRead: 1),
        "claude-opus-5-5": .init(input: 4, output: 20, cacheRead: 0.2, hasFast: true),
        "claude-opus-5": .init(input: 5, output: 25, cacheRead: 0.5, hasFast: true),
        "claude-opus-4-8": .init(input: 5, output: 25, cacheRead: 0.5),
        "claude-opus-4-7": .init(input: 5, output: 25, cacheRead: 0.5),
        "claude-opus-4-6": .init(input: 5, output: 25, cacheRead: 0.5),
        "claude-opus-4-5": .init(input: 5, output: 25, cacheRead: 0.5),
        "claude-opus-4-1": .init(input: 15, output: 75, cacheRead: 1.5),
        "claude-opus-4": .init(input: 15, output: 75, cacheRead: 1.5),
        "claude-sonnet-5-5": .init(input: 2, output: 10, cacheRead: 0.1),
        "claude-sonnet-5": .init(input: 2, output: 10, cacheRead: 0.2),
        "claude-sonnet-4-6": .init(input: 3, output: 15, cacheRead: 0.3),
        "claude-sonnet-4-5": .init(input: 3, output: 15, cacheRead: 0.3),
        "claude-sonnet-4": .init(input: 3, output: 15, cacheRead: 0.3),
        "claude-haiku-5-5": .init(input: 0.1, output: 0.5, cacheRead: 0.01),
        "claude-haiku-4-5": .init(input: 1, output: 5, cacheRead: 0.1),
    ]
}
