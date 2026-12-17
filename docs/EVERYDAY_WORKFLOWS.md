# What should a general computer agent do?

The unit of work is an outcome that someone can check. Good tests combine several ordinary skills, vary the data, and leave enough evidence to reconstruct failures. This is a test design document. Example requests in the backlog are product goals, not capability claims.

## Why these tasks

[OpenAI’s usage study](https://openai.com/index/how-people-are-using-chatgpt/) groups much of everyday assistant use into finding information, practical guidance and writing. [Microsoft’s workday research](https://www.microsoft.com/en-us/worklab/work-trend-index/breaking-down-infinite-workday) describes time split across messages, meetings and document work. That suggests testing handoffs, interruptions and resumed tasks. Neither source measures the frequency of individual Mac commands.

[OSWorld](https://os-world.github.io/) evaluates computer tasks against the resulting environment, including files and multiple apps. [OfficeBench](https://arxiv.org/abs/2407.19056) combines documents, email and calendars. [WorkBench](https://proceedings.colm.cc/paper_files/paper/2024/hash/cb9e74b26c174b60e94e14c73646a55d-Abstract-Conference.html) motivates testing database state after multi-tool work. [WorkArena++](https://github.com/ServiceNow/WorkArena) shows how to compose individual operations into longer tasks. Orbit's tests below are original. No benchmark score is claimed.

[Skydive](https://openai.com/index/meet-skydive/) and [Freefall's live agent](https://github.com/walidboulanouar/freefall/blob/main/src/freefall/live/agent.py) informed the persistent command surface. The ability to interrupt or switch goals mid-session is a separate capability from the ability to solve each task. Test both.

## Workload map

The examples increase in scope. Variants should change order, language, data values, distractions and account state. A single example can only exercise a small part of a row.

| Horizon | Example user outcome | Independent check | Coverage in Orbit |
|---|---|---|---|
| Seconds | Find my most recently changed PDF in an approved folder. | Compare timestamps, ignore links outside the folder, ask on a tie. | Filename, kind and date search. Selection remains with the user. |
| Seconds | Open the agenda in Preview, then show the notes in TextEdit. | Confirm each exact document and application identity. Keep an existing unrelated window intact. | Local grant and handoff tests. Real app verification needs macOS Accessibility. |
| Seconds | What changed in this window? Show me which control I need. | Check the view ID, visible label and bounds. No input or write. | Guide, local window preview, stale-view tests. No live personal windows used. |
| Seconds | Play a track by a named artist, then stop listening. | Compare returned track identity and playback state. Never choose a cover silently. | Controlled adapter and disambiguation tests. Personal music playback untested. |
| Minutes | From three room numbers, add the two lowest in ascending order and leave them pending. | Exactly two separate active entries with the correct names and order, no extra row. | [Public exercise](../desktop/Tests/InteractionSupport/EverydaySites.swift) uses fresh room numbers and a public task list. |
| Minutes | Switch on an option, wait until the editor unlocks, enter a reference and check the new state. | Verify the changed checkbox, editable value and new button. No submission. | Public asynchronous controls exercise and follow-up. |
| Minutes | Find a book matching a clue in another category and check stock. | Verify both new pages, the matching detail heading and visible stock evidence. | Public catalogue exercise. Prices can be withheld by policy. |
| Minutes | File an arriving record according to the displayed routing guide. | Exactly one matching native button action, the right confirmation and unchanged distractors. | [AppKit desk](../desktop/Tests/OrbitOpenAICheck/AppKitDay.swift) uses real in-process controls with a synthetic view adapter. |
| Minutes | Put my note in the archive, rename it and undo the rename. | Compare file contents, directory entries and journal. Block undo after a human edit. | Live one change per approval, tests in disposable directories. |
| Minutes | Reconcile a roster with an updated notice and draft a message for one attendee. | Correct person, applicable session, new day and room only. Reject an edited roster. No Mail access. | [Office driver](../desktop/Tests/InteractionSupport/OfficeTrial.swift) goes through Studio, a private CSV and an isolated browser. |
| Session | Follow several requests on a retained background page while an unrelated window stays active. | Verify each change, fresh observation and untouched second window across idle intervals. | [Ten-minute trial](../desktop/Tests/OrbitOpenAICheck/SustainedTrial.swift) on the earlier release. |
| Session | Start an anonymous practice activity from its name. Pause if instructions disappear. | Verify a fresh target, correct event delivery, no other window input and visible progress. | Narrow arrow-key capability, with local motion tracking. No universal game reasoning or competitive play. |
| Session | Compare two versions of a brief, check the latest public update, flag new commitments and prepare an unsent reply. | Verify source versions before and after drafting, supported facts only and zero messages sent. | Backlog for a full cross-application trial. |
| Extended | Triage a project inbox, match attachments to invoices and highlight exceptions in a working copy. | Ground-truth rows, per-file hashes, duplicates, private values absent, no mail or payment sent. | Backlog. Use a synthetic mailbox and ledger. |
| Extended | Reschedule a recurring meeting after a conflict, update the agenda and prepare a note. | Preserve recurrence, time zones and participants. Stop before invitations, confirm a single write. | Backlog. No calendar access in the current trial. |
| Extended | Clean up duplicate downloads by hash, preview the proposed changes, undo the batch after an interruption. | Compare pre/post manifests, preserve edited files, refuse changed destinations, no links followed. | Single-file primitives and rollback exist. Batch deduplication is a separate trial. |
| Extended | Compare three travel options against a changing reimbursement policy and prepare a ranked table. | Independently recompute constraints after a price change, verify saved rows, no booking. | Backlog. Includes private data and financial masks. |
| Extended | Prepare meeting materials from a brief and notes, export a PDF, inspect page order and draft a handoff. | Compare PDF page text and count, source coverage and unopened recipient list. | Backlog for editor and Preview integration. |
| Extended | Return to a partially finished task after a lock or app restart. | Retire old grants, identify already applied steps and request fresh authority. Never duplicate an external action. | Interruption and restart safeguards. Unattended restart is outside current scope. |

## Rules for judging new runs

1. Generate inputs outside product code. Keep expected answers, test approvals and hidden graders in the test process. The planner gets the user request and permitted evidence.
2. Use clean browser profiles, disposable native controls, temporary files and synthetic values. Public exercises must be read-only or isolated practice surfaces. Never operate another person's account.
3. Inspect a result such as the exact changed control, document identity, independent destination state or recorded file bytes. Successful IPC or a model saying it is done is insufficient.
4. Verify a negative invariant per task. Examples include unchanged siblings, no submission, stale edit refusal, zero screenshot uploads and no ambient app fallback.
5. Report each stage separately. A local mock tests wiring. A real AppKit control still needs a separate third-party Accessibility test. A public website can be visited without an OpenAI call. A live model pass must have measured provider usage, the right end state and the safety checks.
6. Keep a failure visible after repair. New trials use different inputs and state whether the same task family has been seen. A short series of turns cannot establish day-long autonomy.

See [measured results](../BENCHMARKS.md), [the implementation log](../IMPLEMENTATION_STATUS.md) and [the recording guide](TRIAL_VIDEO.md) for evidence. The paid checks remain outside CI. Running `make rehearse-everyday` exercises wiring locally without any model charges.
