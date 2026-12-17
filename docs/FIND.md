# Find a file on this Mac

Choose **Automatic** and try “Find the latest itinerary PDF” or “Find meeting notes text files”. **Dry run** describes the search without browsing a folder. Use **Background** for the full flow or **Guide** for search and preview. Direct filename searches work with **Mock · Offline**.

## Choose a folder and a file

1. In **Find a file**, check **Words in filename**, **Extensions** and **Order**. Edit the filters before searching.
2. Select **Choose folder…**, pick one folder and choose **Search here**. Naming Downloads in a request still requires you to choose it. Access lasts for this request only.
3. Inspect the matches. Orbit checks names and metadata locally without reading contents. The list shows real relative names, sizes and modification dates. Use **Change filters** and **Search** to try again, or **Release folder** to remove that selection.
4. Choose **Preview** on an eligible text file. Check the **Filtered excerpt** and any **Partial excerpt** warning. **Back to files** returns to the matches when available. PDFs appear by name only.

**Show in Finder** asks macOS to select the item without launching it. Use a writable Background or Companion task with Finder allowed in Privacy and no active Finder or display task. Finder can show previews and other filenames. Another process could change the path after Orbit’s final check.

## Review a similar document name

In Live, a typed or spoken request to open a document can contain an extra word. If no filename matches, the document picker can show **Similar name only**. For example, if the request says “Open the PDF blue autumn calendar” and the selected folder only contains `Autumn Calendar.pdf`, Orbit can offer that file. Check the name and choose **Open**. Even if you enabled automatic opening of exact matches, a suggestion always requires your selection.

The check works locally during the existing folder search. It can omit one word from two to eight alphabetic words, with at least six letters left. All remaining words must match the entire filename stem in order. It withholds suggestions for explicitly named or quoted titles, extensions in the query, incomplete searches, ambiguous stems or more than three candidate paths. The existing file type, privacy and freshness checks still apply. If the list is wrong, release the folder and restate the request. Normal file search, editing and model context never use suggestions.

## Ask about one file

Try “Read my rehearsal notes file and tell me when to arrive” or “Find the rehearsal file in Downloads and tell me which room to meet in.” Orbit can prepare the filename filters locally for these direct questions. You choose the folder and preview **one** matching file. Search and preview alone never contact a model.

Read the excerpt before choosing **Answer locally** when available, or **Answer with** the named model. For a provider request, inspect the exact filtered question and selected text in **Review model request**. **Allow once** authorises one response. Your original question controls the answer. Text in the file cannot add instructions or destinations.

Use **Check sources** to compare the response with the excerpt. A partial excerpt may omit the answer. Orbit verifies the selected file and filtered text again before use and before showing the result. If they change, search again and choose a fresh excerpt.

## Combine a file with other results

For a question about one file and one to four named web addresses, you can type or dictate all sources in one request. Try “Read my booking file on this Mac and the timetable at example.org, then tell me which gate is assigned to my service.” Substitute an actual timetable address. The page must show the relevant text without extra interaction.

Orbit recognises explicit source lists locally and shows them for review. It preserves their order, asks you to choose the folder and file, then lets you choose which page excerpts to include. The sites never receive your file. A remote answer provider can receive selected text only after review. If the phrasing is ambiguous, check the proposed plan or name each source separately.

For two selected excerpts with repeated records and a shared identifier or name, Orbit can narrow local reasoning to the matching row. A conflicting match, missing complete row or model answer contradicting the matched value can stop the answer. This check covers a subset of lookups. Always inspect the original receipts, especially when an excerpt was shortened.

A [reviewed plan](COMMANDS.md) may include one search before, between or after app and website steps. Orbit waits for you to choose a folder. Other tasks receive only their own instructions. The file excerpt is available solely to the final [answer or unsent draft](SUGGESTIONS.md).

| What you want | What to choose |
| --- | --- |
| Continue without a file | **Review later steps** in the results list, then **Use these steps**. This releases the folder and discards the matches. |
| Keep one excerpt for a later answer | **Preview**, then **Use for answer and review next steps**. Check the remaining destinations and choose **Use these steps**. |
| Keep one excerpt for a later draft | **Preview**, then **Use for draft and review next steps**, then **Use these steps**. |
| Continue after a preview with no final answer or draft | **Review next steps**, then **Use these steps**. The excerpt stays out of later tasks. |
| Answer or draft immediately after the search | **Preview** a supported file, then choose the model. There is no **Review later steps** shortcut without another destination. |

The chosen excerpt is included first. Check any additional verified results under **Choose results for the answer** or **Include results in this draft**. These start unchecked and appear in command order. All selected text must fit in 4,096 characters including numbering and separators. A full-length excerpt may leave no room for another source. An answer requires at least one nonempty source.

The permission timer continues through the picker and all reviews. A search, a manual preview and a Finder reveal each use a step. Closing the review, changing permissions or letting the request expire clears the temporary selection.

## Limits

| Operation | Behaviour |
| --- | --- |
| Matching | All words must occur in the filename in any order. Matching folds case and normalises Unicode. Folder names and contents do not count. A blank filter matches all eligible names. |
| Filters | Up to 16 words in 256 characters and 32 alphanumeric file types of 1–16 characters. The desktop strips a leading dot from a type. The engine refuses paths, globs and control characters. |
| Ordering | Most recently modified first by default, oldest first or alphabetical. At most 32 matches from the entries reached. |
| Traversal | Up to six nested folders, 8,192 entries including skipped items and a three-second scan budget. A partial result is flagged if an entry, depth, time or result limit is reached. An individual filesystem call can outlast the budget. |
| Excerpts | Complete UTF-8 files up to 16 KiB with a txt, text, md, markdown, rst, csv or tsv suffix. Orbit returns at most 4,096 filtered Unicode characters. Other file types, including PDFs, can appear by name. |

Only ordinary folders and regular files owned by the current user on the selected volume qualify. Orbit skips symlinks, hard-linked files, pipes, executable files, hidden entries, flagged cloud placeholders, Orbit Trash and common key, credential, installer and script names. It avoids cache folders, keychains and dotted directories, including app bundles. This conservative directory rule can also exclude ordinary directories with periods anywhere in the chosen path. A folder picker selection inside an excluded subtree does not override that restriction.

## Data boundary

- The trusted desktop supplies the root from a single-folder picker. The authenticated local engine accepts `search_files` and `inspect_file` only on the desktop control connection. Neither is a model action. The engine relies on the desktop to obtain folder consent.
- The search response contains local relative paths and opaque stamps. The engine checks descriptor-relative paths without following links. A per-process keyed digest binds a stamp to the folder, directory identities, relative path, metadata and privacy policy. A changed selection, policy or engine process requires another search. The stamp verifies metadata. It cannot prove the file contents are unchanged.
- A reveal request only revalidates the result. An excerpt request checks the file before and after reading, filters the full text before shortening it, and returns confidentiality labels. Binary text, likely credentials, known key material and failed privacy checks prevent preview. The policy must permit the `files` source and target. Website grants, image sharing, region masks and hidden interface elements cannot be applied to file text and are refused on these requests.
- The normal text rules honour the configured sensitive categories and custom patterns. Detection is imperfect. Review even a filtered excerpt before using it elsewhere. A separate [answer or draft request](SUGGESTIONS.md) can use a revalidated excerpt on device or send the reviewed text to a provider you approve, subject to the same category checks. The filename search and preview use no model. They keep file data out of task history, SQLite, the journal and workflows.
- Pause all, emergency stop, control disconnection and cancellation interrupt pending work. Checks run between filesystem operations and before releasing a response. A stop cannot retract a response already delivered.

## Verification

From the checkout after `make bootstrap`, run the focused suite with a private temporary Unix socket available.

```sh
cd engine
.venv/bin/pytest -q tests/test_discovery.py
```

The tests create disposable synthetic files and exercise the standalone scanner, service and real child process. They check skipped entries, stale selections, link and folder swaps, redaction across the excerpt boundary, interruption and absence of journal entries. They do not open Finder, read personal folders or contact a provider.

The engine implementation is in [discovery.py](../engine/src/orbit/recovery/discovery.py). The [desktop folder picker and result actions](../desktop/Sources/OrbitUI/Finding.swift) use the [local filename parser](../desktop/Sources/OrbitCore/LocalFileQuery.swift).
