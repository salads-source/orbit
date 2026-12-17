# Roadmap

Implementation evidence and remaining acceptance checks are in [IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md). Items here describe future work.

## Release readiness

1. Run the opt-in accessibility, screen capture, microphone, global interruption and physical Chrome toolbar checks under fresh, granted macOS profiles. Exercise macOS 14, 15 and newer systems on Apple Silicon with multiple displays and mixed scales.
2. Add hardware-backed UI regression runs for TCC revocation, Stage Manager, Spaces, secure input, Bluetooth devices and device changes. Maintain synthetic sites, folders and accounts.
3. Run small, explicitly authorised model compatibility tests against actual deployments. Track failure modes, latency and protocol drift per model. Keep the offline transports as the deterministic CI baseline.
4. Review nested binary signatures and redistributable notices, optional browser installation and model provenance before a Developer ID signed, hardened, notarised installer. Add a transparent upgrade and rollback path. Keep all telemetry opt-in.

## More capable workspaces

- Extend explicit destination parsing beyond English and handle richer follow-ups. Test uncertain spoken destinations with a range of accents before changing the current review rules.
- Evaluate accessible interactions on local game and drawing fixtures. Add a reviewed path for custom boards only when moves can be checked independently. Keep arbitrary canvas controls and competitive online play outside the supported set.

- Add reviewed application-specific adapters with stable document IDs, deterministic postconditions and rate limits. Start with local document and spreadsheet operations. Prefer supported APIs where they expose finer-grained semantics.
- Support richer accessibility relationships and frame-aware browser references without widening a site's permissions. Verify complete flows through popups, navigations and downloads before permitting any extra scope.
- Extend guidance annotations and tune adaptive live sampling under load on older hardware. Keep the display preview restricted while testing layouts, occlusion and OCR uncertainty.
- Add a side-by-side comparison of old and repaired workflow steps. Explore resumable repairs after a verified prefix. Consider longer-lived triggers only with durable consent, expiry, revocation and a visible queue.

## Reliability and research

- Add domain-specific compensation and conditional writes to the managed dependency graph. Explore versioned range updates and checkpoint previews with exact content diffs. Avoid assumptions of atomicity across independent services.
- Track data provenance through sanctioned file or application adapters. Allow narrowly scoped declassification with an explicit review. Treat unknown external processing conservatively.
- Compare provider routing plans on a reproducible offline corpus. Include accuracy, cancelled calls, privacy disclosures and observed model usage. Evaluate additional local model adapters. Investigate read-only speculative work only if benchmarks show a benefit without duplicate disclosure.
- Port the platform boundary to Windows UI Automation and Linux AT-SPI with independent native input, capture, consent and credential managers. Keep those targets unsupported until their own end-to-end tests pass.
