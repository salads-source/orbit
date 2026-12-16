# Design research · 16 December 2026 UTC

Reviewed upstream documentation and public architecture descriptions before implementation. No reference project source, artwork, proprietary prompts or benchmark figures are reused.

| Reference | Capability and constraint | Orbit decision |
|---|---|---|
| [OpenAI Skydive](https://openai.com/index/meet-skydive/) | Live desktop and speech streams with an interruption path and overlays. Continuous screen transmission raises a disclosure concern for local-first use. | Keep sampling local and send only a policy-filtered observation on demand. Use a native stop path. |
| [Freefall](https://github.com/walidboulanouar/freefall) | macOS client, separate planner and faster decision options, private window capture, model-free demo. GUI observation needs OS permission. | Separate platform APIs from model code and default to dry-run. Fail closed on lost scope. |
| [Microsoft UFO](https://github.com/microsoft/UFO) | Desktop AgentOS combines application APIs and Windows GUI controls. Galaxy adds multi-device orchestration. OS adapters are platform-specific. | Local task isolation with backend-specific action capabilities. Keep coordination in process. |
| [Tencent BrowserSkill](https://github.com/Tencent/BrowserSkill) | Extension and daemon track profile and session identities. Popups can still move focus, and moving controlled tabs can end a session. | Explicitly pin tab, window and generation. Revoke on detachment. No promise of suppressing every browser-initiated focus change. |
| [Stagehand](https://github.com/browserbase/stagehand) | Semantic discovery, extraction and replay caching can reduce inference. A changed page can invalidate a selector. | Revalidate references and preconditions before acting, require postconditions to reuse steps. |
| [Playwright](https://github.com/microsoft/playwright) | Fresh contexts isolate browser storage and locators wait for actionable elements. This provides no grant to operate a person's existing profile. | Use independent ephemeral contexts for autonomous work. An extension handles existing tabs. |
