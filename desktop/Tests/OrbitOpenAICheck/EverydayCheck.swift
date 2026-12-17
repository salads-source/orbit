#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import Foundation
    import InteractionSupport
    import OrbitCore

    /// Each stage is independent, including a reserve for the last possible
    /// unreported call. Extended total 6 + 5.12 + 5.12 + 24 + 10 = 50.24
    /// milli-USD. One pass only. The earlier $0.10 entry remains opt-in.
    @MainActor final class EverydayCheck {
        typealias Failure = OrbitOpenAICheck.Failure
        static let flag = "--approve-one-everyday-luna-suite-usd-0.10"
        static let recheck = "--approve-one-luna-workday-usd-0.051"
        private var local: LunaConsent?
        static let nativeSession = "--approve-luna-inventory-and-paper-usd-0.029"
        static let outcomes = "--approve-luna-two-outcomes-usd-0.039"

        /// Fresh inventory and list, scored by end state. Neither grader
        /// approves proposals or teaches the agent how to repair a mistake.
        /// The two independent ceilings include their in-flight reserves.
        func outcomeChecks() async throws {
            let list = ListOutcome.random().site
            let web = try LunaConsent.load(.browser([PracticeList.origin]))
            let native = try LunaConsent.load(.nativeFixture)
            guard web.settings == native.settings,
                native.settings.activeProfile.model == OrbitOpenAICheck.luna,
                list.entry.url == PracticeList.url, list.entry.permits.isEmpty, list.listOutcome != nil,
                list.fixture == nil, list.entry.followup == nil, try list.entry.routed()
            else { throw Failure.settings }
            trace("stage=credential outcomes=true before_requests=true")
            _ = try await OrbitOpenAICheck.approvedProfile(for: list.origin, consent: web)
            try web.revalidate(for: list.origin)
            trace("stage=list cap_milli_usd=21")
            var passed = 0
            do {
                try await InteractionTrial(
                    live: true, video: true, publicOnly: true, standalone: [list], consent: web
                ).run()
                passed += 1
            } catch Failure.evidence { trace("list=unverified") }
            try native.revalidate(for: FixtureChannel.target)
            trace("stage=inventory cap_milli_usd=18")
            do {
                try await AppKitFree(consent: native).run()
                passed += 1
            } catch Failure.evidence { trace("inventory=unverified") }
            trace("outcomes=\(passed)/2")
            guard passed == 2 else { throw Failure.evidence }
        }

        /// Separate opt-in only. Inventory reserves $0.018 inclusive of its
        /// last unreported call. Reader reserves two times $0.00512.
        func native() async throws {
            let native = try LunaConsent.load(.nativeFixture)
            let files = try LunaConsent.load(.syntheticFiles)
            guard native.settings == files.settings,
                native.settings.activeProfile.model == OrbitOpenAICheck.luna
            else { throw Failure.settings }
            trace("stage=credential native_only=true before_requests=true")
            _ = try await OrbitOpenAICheck.approvedProfile(for: FixtureChannel.target, consent: native)
            try native.revalidate(for: FixtureChannel.target)
            var verified = 0
            trace("stage=inventory cap_milli_usd=18")
            do {
                try await AppKitFree(consent: native).run()
                verified += 1
            } catch Failure.evidence { trace("inventory=unverified") }
            try files.revalidate(for: "files")
            trace("stage=reader cap_milli_usd=10.24")
            let result = try await PaperTrial.live(
                provider: { try await self.textProvider("files", files) },
                validate: { try files.revalidate(for: "files") })
            trace(
                "native_session=true calls=\(result.calls) tokens=\(result.tokens) cost=\(result.cost) events=\(result.events) seconds_with_holds=\(result.seconds)"
            )
            guard verified == 1, result.calls == 2, result.events == 13 else { throw Failure.evidence }
        }

        func run(extended: Bool) async throws {
            var passed = 0
            let cases = InteractionSite.everyday()
            let native = try LunaConsent.load(.nativeFixture)
            let publicWeb = try LunaConsent.load(.browser(Set(cases.map(\.origin))))
            guard native.settings == publicWeb.settings,
                native.settings.activeProfile.model == OrbitOpenAICheck.luna,
                !cases.isEmpty,
                cases.allSatisfy({ $0.fixture == nil && $0.origin.hasPrefix("https://") })
            else { throw Failure.settings }
            trace("stage=credential before_requests=true")
            // Acquire once before any temporary web server or grant has started.
            _ = try await OrbitOpenAICheck.approvedProfile(for: FixtureChannel.target, consent: native)

            try native.revalidate(for: FixtureChannel.target)
            trace("stage=appkit cap_milli_usd=\(extended ? 6 : 15)")
            do {
                if extended {
                    try await AppKitDispatch(live: true, video: true).run()
                } else {
                    try await AppKitDay(live: true).run()
                }
                passed += 1
            } catch Failure.evidence { trace("appkit=unverified") }

            try native.revalidate(for: FixtureChannel.target)
            trace("stage=office cap_milli_usd=5.12")
            do {
                let outcome = try await OfficeTrial.run(
                    live: true,
                    provider: { origin in
                        guard self.local == nil, let address = URLComponents(string: origin),
                            address.scheme == "http", address.host == "127.0.0.1",
                            address.port != nil, address.path.isEmpty
                        else { throw Failure.target }
                        let consent = try LunaConsent.load(.browser([origin]))
                        guard consent.settings == native.settings else { throw Failure.settings }
                        self.local = consent
                        return try await self.textProvider(origin, consent)
                    },
                    validate: { [weak self] origin in
                        guard let consent = self?.local else { throw Failure.settings }
                        try consent.revalidate(for: origin)
                    })
                trace(
                    "office=\(outcome.passed) stale=\(outcome.staleRejected) calls=\(outcome.calls) tokens=\(outcome.tokens) cost=\(outcome.costUSD) seconds=\(outcome.seconds)"
                )
                if outcome.passed && outcome.staleRejected && outcome.calls > 0 { passed += 1 }
            } catch let reason as Failure { throw reason } catch {
                // The office harness reports fixed stage labels only. Its full
                // reservation is retained if usage is unavailable.
                if let issue = error as? UserIssue,
                    issue.message.hasPrefix("Office trial stopped during ")
                {
                    trace("office=unverified \(issue.message)")
                } else {
                    trace("office=unverified")
                }
            }
            if extended {
                let files = try LunaConsent.load(.syntheticFiles)
                guard files.settings == native.settings else { throw Failure.settings }
                trace("stage=files cap_milli_usd=5.12")
                do {
                    let outcome = try await FileComparisonTrial.run(
                        provider: { try await self.textProvider("files", files) },
                        validate: { try files.revalidate(for: "files") })
                    trace(
                        "files=\(outcome.passed) stale=\(outcome.staleRejected) calls=\(outcome.calls) tokens=\(outcome.tokens) cost=\(outcome.costUSD) seconds=\(outcome.seconds)"
                    )
                    if outcome.passed && outcome.staleRejected && outcome.calls == 1 { passed += 1 }
                } catch let reason as Failure { throw reason } catch {
                    trace("files=unverified")
                }
            }
            try publicWeb.revalidate(for: cases[0].origin)
            trace("stage=public cap_milli_usd=24")
            do {
                try await InteractionTrial(
                    live: true, video: true, publicOnly: true, standalone: cases, consent: publicWeb
                ).run()
                passed += 1
            } catch Failure.evidence { trace("public=unverified") }
            try publicWeb.revalidate(for: cases[0].origin)
            trace("stage=directions cap_milli_usd=10")
            try await DirectionTrial().run(live: true)
            passed += 1
            let total = extended ? 5 : 4
            trace("verified_suites=\(passed)/\(total)")
            guard passed == total else { throw Failure.evidence }
        }

        private func textProvider(_ target: String, _ consent: LunaConsent) async throws -> Provider {
            var provider = try await OrbitOpenAICheck.approvedProfile(for: target, consent: consent)
            guard provider.kind == .openai, provider.model == OrbitOpenAICheck.luna,
                provider.structured, !provider.vision, provider.options == nil,
                provider.inputUsdPerMillion == 0.125, provider.outputUsdPerMillion == 0.50
            else { throw Failure.settings }
            provider.maxRequestBytes = 16_384
            var options = VendorOptionsPayload(kind: .openai)
            options.effort = "medium"
            provider.options = options
            return provider
        }

        private func trace(_ text: String) {
            FileHandle.standardError.write(Data(("ORBIT_DAY " + text + "\n").utf8))
        }
    }
#endif
