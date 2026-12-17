# Roadmap

Implementation evidence and remaining acceptance checks are in [IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md). Items here describe future work.

## Release readiness

1. Run the opt-in accessibility, screen capture, microphone, global interruption and physical Chrome toolbar checks under fresh, granted macOS profiles. Exercise macOS 14, 15 and newer systems on Apple Silicon with multiple displays and mixed scales.
2. Add hardware-backed UI regression runs for TCC revocation, Stage Manager, Spaces, secure input, Bluetooth devices and device changes. Maintain synthetic sites, folders and accounts.
3. Run small, explicitly authorised model compatibility tests against actual deployments. Track failure modes, latency and protocol drift per model. Keep the offline transports as the deterministic CI baseline.
4. Review nested binary signatures and redistributable notices, optional browser installation and model provenance before a Developer ID signed, hardened, notarised installer. Add a transparent upgrade and rollback path. Keep all telemetry opt-in.

## More capable workspaces

- Measure new, outcome-graded native tasks where the planner can choose both order and values. Keep recordings that use a scripted approval order in a separate category. Include failed and interrupted attempts.
- Extend the local, change-aware window preview to explicitly authorised, masked target frames for visual tasks. Measure missed changes, false positives, battery use and model cost before offering remote continuous vision.
- Test extended listening with real, consented audio in different rooms. Report missed commands, unintended starts, cancellation latency and recovery separately from generated speech recognition.
- Evaluate longer tasks across independent applications. Measure the number of human approvals, unsupported requests and duplicate actions alongside verified results. Keep fresh task families separate from reruns with shuffled values.
- Investigate the intermittent on-device pause during table lookups with the new failure categories. Keep the original failed trial in the benchmark. Require independent evidence before trusting a computed answer.
- Extend explicit destination parsing beyond English and handle richer follow-ups. Test uncertain spoken destinations with a range of accents before changing the current review rules.
- Extend the [semantic controls](docs/VISUAL-WEB.md) and local board fixture to spatial reasoning on unseen interfaces. Test arbitrary canvases separately. Keep competitive online play outside the benchmark.

- Add reviewed application-specific adapters with stable document IDs, deterministic postconditions and rate limits. Start with local document and spreadsheet operations. Prefer supported APIs where they expose finer-grained semantics.
- Support richer accessibility relationships and frame-aware browser references without widening a site's permissions. Verify complete flows through popups, navigations and downloads before permitting any extra scope.
- Extend guidance annotations and tune adaptive live sampling under load on older hardware. Keep the display preview restricted while testing layouts, occlusion and OCR uncertainty.
- Add a side-by-side comparison of old and repaired workflow steps. Explore resumable repairs after a verified prefix. Consider longer-lived triggers only with durable consent, expiry, revocation and a visible queue.

## Reliability and research

- Add domain-specific compensation and conditional writes to the managed dependency graph. Explore versioned range updates and checkpoint previews with exact content diffs. Avoid assumptions of atomicity across independent services.
- Track data provenance through sanctioned file or application adapters. Allow narrowly scoped declassification with an explicit review. Treat unknown external processing conservatively.
- Keep held-out tasks separate from development data. Compare local and remote planners on the same frozen inputs, budgets and independently checked postconditions. Add genuinely new multi-app families and more speakers, languages and noise levels to [the voice comparison](docs/VOICE_COMPARISON.md). Test whether extra planning calls improve outcomes enough to justify cost and disclosure.
- Port the platform boundary to Windows UI Automation and Linux AT-SPI with independent native input, capture, consent and credential managers. Keep those targets unsupported until their own end-to-end tests pass.
