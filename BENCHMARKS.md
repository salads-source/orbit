# Measured local performance

The [raw run](benchmarks/results/macos-arm64.json) started 16 December 2026 at 17:24 UTC on an Apple M5 Pro with 48 GiB memory, macOS 26.6.2 arm64, CPython 3.12.14 and Playwright 1.66.0. The machine ran its normal desktop environment. Measurements use a monotonic clock and milliseconds. Sample sizes are small. These are observations of this setup, with no latency guarantee.

## Results

| Operation | Samples | Median ms | Range ms |
| --- | ---: | ---: | ---: |
| Search with one new headless Chromium workspace | 7 | 341.577 | 337.917–347.552 |
| Same search including cleanup | 7 | 359.283 | 356.308–365.006 |
| Batch of three concurrent searches, until all verified | 4 | 600.618 | 575.720–606.493 |
| Same batch including cleanup | 4 | 629.639 | 592.683–637.489 |
| Filter 80 semantic controls | 50 | 4.196 | 4.113–4.451 |
| Filter and resize a 1,600 × 2,400 synthetic PNG with the same controls and supplied OCR text | 10 | 41.580 | 41.245–42.872 |
| Set engine stop latch and cancel three waiting agents | 5 | 0.040 | 0.037–0.050 |
| Stop through browser teardown and journal drain | 5 | 35.187 | 32.093–39.891 |

All 19 timed searches produced the expected result. The separate warm-up took 341.353 ms through completion. No retries, conflicts, model calls or image transmissions occurred in the search runs. The local fixture used the offline Mock provider. There are no synthetic delays to represent model speed. Time to first token, real provider throughput, billing, microphone latency and live desktop capture are unmeasured.

## Per-task timings

The numbers below are medians of individual tasks within each group. They come from the same local counters shown in Orbit. Work overlaps across agents. Verification also measures its re-observation, which appears in the capture and privacy columns. Do not add the rows together.

| Stage | Single, 7 tasks (ms) | Parallel, 12 tasks (ms) |
| --- | ---: | ---: |
| Observe, including initial browser startup | 231.030 | 387.827 |
| Filter, validate and buffer observations | 18.581 | 100.091 |
| Generate actions with the offline mock | 0.087 | 0.077 |
| Validate permissions and action content | 0.045 | 0.043 |
| Dispatch preparation and journal intent | 0.755 | 1.373 |
| Browser response to writes | 88.532 | 93.519 |
| Verify state and record results | 10.071 | 42.987 |
| Elapsed per task | 341.470 | 594.375 |

## Reproduce

Run `make bootstrap` and then `make benchmark` in the checkout. The [harness](benchmarks/run.py) writes a fresh `build/benchmarks.json` without modifying the committed reference sample.

- A fresh, temporary SQLite database and an in-process engine run the normal scheduler with a concurrency limit of three. Each search launches a separate headless Chromium process with a clean context. The browser opens an intercepted synthetic page, types a distinct query, clicks its search button and reads the rendered result. Timing includes task creation and final verification. A second timer includes cleanup. The Swift UI, IPC and internet are outside these measurements.
- The privacy fixture uses eight synthetic email rows and one manually protected row. Each pass checks that exactly 71 controls remain. The image case supplies known OCR lines, decodes PNG data, paints opaque masks, downsamples and re-encodes the image. The harness checks a protected pixel after each timed sample. Each filter receives one untimed pass. This exercise excludes Apple Vision processing time.
- The cancellation fixture opens three workspaces whose local mock asks for clarification. It waits for the engines to become idle before invoking the actual stop RPC handler in process. All three must be cancelled with no action dispatched. The latch measurement excludes keyboard event delivery, interprocess transport and shutdown of Chromium. The second stop measurement includes cleanup. Separate integration tests exercise cancellation during work and disconnection.
