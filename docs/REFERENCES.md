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

## OpenAI response handling · 17 December 2026 UTC

Reviewed Freefall's [Responses adapter](https://github.com/walidboulanouar/freefall/blob/main/src/freefall/providers/openai_responses.py) and [safety gate](https://github.com/walidboulanouar/freefall/blob/main/src/freefall/safety/gate.py) during the Aurora search investigation. Freefall handles provider events and ordered user confirmation in separate components. Orbit keeps the same separation. Its [gateway](../engine/src/orbit/providers/gateway.py) validates one finished proposal before the [runtime](../engine/src/orbit/agent/loop.py) checks the current target, grant and review.

The [OpenAI Responses reference](https://developers.openai.com/api/reference/resources/responses/methods/create) distinguishes intermediate assistant commentary from a final answer. Orbit accepts only an unambiguous final result. For structured requests that can propose edits, receiving the entire result at once avoids comparing streamed copies of a pending mutation. The [assigned-tab regression](../engine/tests/test_chrome_openai_search.py) counts actual input, click and submit events on a synthetic page to detect duplicate dispatch. No Freefall code or assets were incorporated.
