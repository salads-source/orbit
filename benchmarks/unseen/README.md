# Held-out desktop benchmark

This suite exercises ordinary browser tasks on isolated local pages. It covers lookup, comparison, a preference change, a form, unordered effects and an interaction whose next decision depends on newly revealed state. A seed chooses the task wording, values, layout, control positions and case order. The evaluator never receives a solution path from the site.

Use Python 3.12. The generator, site, scoring code and tests have only standard-library dependencies. The pages request no external assets. Test them from the repository root with these commands.

```sh
(cd benchmarks/unseen && shasum -a 256 -c SHA256SUMS)
engine/.venv/bin/python -I -B benchmarks/unseen/test_suite.py
```

## Independent evaluation

Freeze the application and record both its revision and the digest of `SHA256SUMS` before opening the cases. Pick a fresh seed, declare it before running, run each case once and keep failures in the denominator. Never use the private scoring files, source, labels or prior runs to prompt the model. The same seed reproduces the content. Local paths, control handles and case IDs use fresh randomness on each launch. This is a test of a small family of synthetic interfaces. It does not establish general performance on unrelated applications.

Run `engine/.venv/bin/python -I -B benchmarks/unseen/server.py ROOT SEED` with a new private directory named `/private/tmp/orbit-unseen-UUID` and permissions 0700. The server atomically publishes `ROOT/ready`, a JSON list of entries with `id`, `url`, `goal` and `readOnly`. Only the assigned URL, unmodified goal and ordinary permission settings belong in the agent request. Keep the randomized loopback URL private. Create `ROOT/finish` to end the session. The server also exits after twenty minutes.

## Evidence

Each case has a private `ROOT/<id>.json` containing `passed`, `writes` and `answer`. Evaluate this only after the run. A pass requires all of the following.

1. The task completed without an outstanding approval, error or inconclusive action.
2. The server recorded the requested final state and the exact number of committed changes. Submitted changes count even if corrected later. Uncommitted typing, views, invalid HTTP requests and rejected stale handles do not change stored application state. An extra attempted input should also be checked in the agent journal.
3. When `answer` is present, the final user-facing answer contains the requested token as a whole word, case-insensitively, with no conflicting candidate codes. Use `cases.accepts_answer` or equivalent. A read-only visit alone earns no credit.

Application renderers receive only their own state. The page source and response bodies contain neither evaluation criteria nor advance instructions for later decisions. After each accepted update, all previous control handles become stale. Test coverage includes exhaustive branching within each case's effect budget, randomization, semantic labels, ambiguous responses, missing and extra writes, duplicate submissions, cross-case requests and origin checks.
