import OrbitCore
import XCTest

final class VendorTests: XCTestCase {
    private func request(_ options: VendorOptionsPayload) throws -> JSONValue {
        let kind = options.kind
        var profile = Profile()
        profile.model = "test-model"
        if kind == .compatible { profile.endpoint = "http://127.0.0.1:8080/v1" }
        try profile.applyVendorOptions(for: kind, options: options, inputPrice: 0.5, outputPrice: 2.5)
        profile.approvedEndpoint = profile.destination(kind)
        var preferences = Preferences()
        preferences.provider = kind
        preferences.activeProfile = profile
        preferences.maxCostUsd = 0.2
        let persisted = try PreferencesArchive.encode(preferences)
        let loaded = try PreferencesArchive.decode(persisted)
        XCTAssertEqual(loaded, preferences)
        let key = "synthetic-key-DO-NOT-USE"
        let configured = try loaded.activeProfile.configuration(kind, key: key, localOnly: false)
        var task = Start(goal: "Read", provider: configured)
        try task.applyCostLimit(loaded.maxCostUsd)
        XCTAssertFalse(String(decoding: persisted, as: UTF8.self).contains(key))
        let wire = try JSONDecoder().decode(JSONValue.self, from: Wire.encode(task))
        XCTAssertEqual(wire["max_cost_usd"], .number(0.2))
        XCTAssertEqual(wire["provider"]?["input_usd_per_million"], .number(0.5))
        XCTAssertEqual(wire["provider"]?["output_usd_per_million"], .number(2.5))
        XCTAssertEqual(wire["provider"]?["options"]?["kind"], .string(kind.rawValue))
        return try XCTUnwrap(wire["provider"]?["options"])
    }

    func testVendorWireFieldsAndPersistence() throws {
        for kind in [ProviderKind.openai, .anthropic, .gemini] {
            var options = VendorOptionsPayload(kind: kind)
            if kind == .gemini { options.thinkingLevel = "low" } else { options.effort = "low" }
            let json = try request(options)
            let name = kind == .gemini ? "thinking_level" : "effort"
            XCTAssertEqual(json, .object(["kind": .string(kind.rawValue), name: .string("low")]))
        }
        var ollama = VendorOptionsPayload(kind: .ollama)
        ollama.seed = 0
        ollama.numCtx = 8192
        ollama.think = .enabled(false)
        XCTAssertEqual(
            try request(ollama),
            .object([
                "kind": .string("ollama"), "think": .bool(false),
                "seed": .int(0), "num_ctx": .int(8192),
            ]))
        ollama.think = .level("light")
        XCTAssertEqual(try request(ollama)["think"], .string("light"))
        var route = VendorOptionsPayload(kind: .openrouter)
        route.only = ["example/fixture"]
        route.sort = .latency
        XCTAssertEqual(
            try request(route),
            .object([
                "kind": .string("openrouter"),
                "only": .array([.string("example/fixture")]), "sort": .string("latency"),
            ]))
        var custom = VendorOptionsPayload(kind: .compatible)
        custom.includeUsage = true
        custom.maxCompletionTokens = 128
        XCTAssertEqual(
            try request(custom),
            .object([
                "kind": .string("compatible"),
                "include_usage": .bool(true), "max_completion_tokens": .int(128),
            ]))
    }

    func testChangingOpenRouterHostsForcesNewApproval() throws {
        var profile = Profile()
        profile.model = "synthetic"
        profile.approvedEndpoint = profile.destination(.openrouter)
        let keyAccount = profile.account(.openrouter)
        var routing = VendorOptionsPayload(kind: .openrouter)
        routing.only = ["synthetic"]
        try profile.applyVendorOptions(
            for: .openrouter, options: routing, inputPrice: nil, outputPrice: nil)
        XCTAssertNil(profile.approvedEndpoint)
        XCTAssertEqual(profile.account(.openrouter), keyAccount)
        XCTAssertThrowsError(try profile.configuration(.openrouter, key: "synthetic", localOnly: false))
        profile.approvedEndpoint = profile.destination(.openrouter)
        try profile.applyVendorOptions(for: .openrouter, options: routing, inputPrice: 1, outputPrice: 2)
        XCTAssertEqual(profile.approvedEndpoint, profile.destination(.openrouter))
        XCTAssertThrowsError(try profile.configuration(.openrouter, key: "synthetic", localOnly: true))
        try profile.applyVendorOptions(for: .openrouter, options: nil, inputPrice: nil, outputPrice: nil)
        XCTAssertNil(profile.approvedEndpoint)
    }

    func testInvalidOptionsCannotReplacePreviouslyApprovedProfile() throws {
        var profile = Profile()
        profile.model = "synthetic"
        profile.approvedEndpoint = profile.destination(.openrouter)
        let saved = profile
        for ids in [
            ["https://fake.invalid"], ["sk-invalid"], ["one", "one"], [""],
            Array(repeating: "a", count: 9),
        ] {
            var options = VendorOptionsPayload(kind: .openrouter)
            options.only = ids
            XCTAssertThrowsError(
                try profile.applyVendorOptions(
                    for: .openrouter, options: options,
                    inputPrice: 0, outputPrice: 0))
            XCTAssertEqual(profile, saved)
        }
        var bad = VendorOptionsPayload(kind: .ollama)
        bad.seed = -1
        XCTAssertNotNil(bad.problem(for: .ollama))
        bad.seed = 1
        bad.effort = "high"
        XCTAssertNotNil(bad.problem(for: .ollama))
        XCTAssertNotNil(bad.problem(for: .openai))
        bad.effort = nil
        bad.think = .level("invalid level")
        XCTAssertNotNil(bad.problem(for: .ollama))
        var incomplete = Profile()
        incomplete.model = "local"
        incomplete.inputUsdPerMillion = 1
        XCTAssertThrowsError(try incomplete.configuration(.ollama, key: nil, localOnly: true))
        for price in [Double.nan, .infinity, -1, 1_000_001] {
            XCTAssertNotNil(VendorOptionsPayload.priceProblem(input: 1, output: price))
        }
    }

    func testCostLimitNeedsRatesForEveryActiveInferenceProvider() throws {
        var demo = Start(goal: "Search for Orbit")
        try demo.applyCostLimit(1)
        XCTAssertNil(demo.maxCostUsd)
        var provider = Provider(kind: .ollama, model: "synthetic")
        var task = Start(goal: "Read", provider: provider)
        XCTAssertThrowsError(try task.applyCostLimit(1))
        provider.inputUsdPerMillion = 0
        provider.outputUsdPerMillion = 0
        task.provider = provider
        task.decision = Provider(kind: .compatible)
        XCTAssertThrowsError(try task.applyCostLimit(1))
        task.decision = Provider()
        try task.applyCostLimit(0.01)
        XCTAssertEqual(task.maxCostUsd, 0.01)
        task.decision = provider
        try task.applyCostLimit(1.25)
        XCTAssertEqual(task.maxCostUsd, 1.25)
        for amount in [Double.nan, .infinity, 0, -1, 100_001] {
            XCTAssertThrowsError(try task.applyCostLimit(amount))
        }
        try task.applyCostLimit(nil)
        XCTAssertNil(task.maxCostUsd)
        let wire = try JSONDecoder().decode(JSONValue.self, from: Wire.encode(task))
        XCTAssertNil(wire["max_cost_usd"])
        XCTAssertNil(wire["provider"]?["options"])
    }
}
