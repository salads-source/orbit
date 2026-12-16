# File changes and recovery

Orbit's file tools are explicit desktop controls. A planner cannot call them. The app asks for a folder, presents the exact operation and requires a separate decision before any change. Select the folder again after restarting.

## Type or dictate a file change

In **Library → Files**, choose a folder, then enter one instruction or click the microphone beside the instruction field. This microphone always uses on-device Apple Speech or your selected local Whisper model, even if you have allowed cloud speech for other commands. Enter these examples in the Files pane. The floating command bar controls separate agent tasks and may use a different provider.

| Example | Drafted operation |
| --- | --- |
| `Move notes.txt to Archive/notes.txt` | Move within the selected folder |
| `Rename "First draft.txt" to "Final draft.txt"` | Rename an existing file |
| `Create notes.txt with text Meeting at noon` | Prepare a new UTF-8 text file |
| `Replace notes.txt with text Meeting at one` | Replace all text and retain the previous file privately |
| `Trash old.txt` | Move one file into Orbit Trash |

Use English action words. Double-quote filenames that contain the word “to”. **Fill fields** or Return replaces the draft below the instruction. Check spelling, punctuation, paths and text. The local parser does not guess extensions or translate spoken punctuation. Use the manual fields for unusual names or longer text. Review the change, confirm the folder and select **Apply**. A spoken phrase alone cannot write a file. Switching away from Files or closing the workspace releases this folder selection.

## Try a reversible task

Use a new, disposable test folder containing a UTF-8 file named `report.txt` and an empty directory named `Archive`.

1. Open **Library** and choose the test folder in **File changes**.
2. Create `notes.txt`. Review and approve the operation.
3. Move `report.txt` to `Archive/report.txt`. A rename uses the same operation.
4. Set a checkpoint. Replace the text of `Archive/report.txt`, then move it to **Orbit Trash**.
5. Select **Undo** and review the changes since the checkpoint. Approve to restore the old text under `Archive`. Review and undo the rest of the task to return to the initial state.
6. Try a separate edit. Change that file manually before undoing it. Orbit should refuse the rollback and leave your new content intact.

**Orbit Trash** is a visible folder under your chosen directory. Each item gets a unique filename prefix to prevent collisions. It is separate from Finder's Trash. Orbit never empties it on retention, history deletion or reset. Restore through task undo or move the item back manually after checking the destination. An empty folder created by Orbit for this operation may be removed on successful undo. An already existing directory is retained.

## What can be changed

| Operation | Conditions and effect | Recovery |
| --- | --- | --- |
| Create | Unused relative destination, existing parent, up to 1 MiB of UTF-8 text. The new file is private. | Removes the verified created file from the selected folder, retaining the version in private recovery storage until cleanup. |
| Move or rename | Regular user-owned file up to 16 MiB. The destination must be unused, on the same volume and inside the selected folder. | Reverses the move if the original location is free and the target is unchanged. |
| Replace text | Existing UTF-8 text up to 1 MiB. New text is limited to 1 MiB. Atomically exchanges the file with a new private file. The replacement starts with fresh metadata. | The original file itself, with its metadata, becomes the private snapshot. The reverse exchange restores it. |
| Move to Orbit Trash | Same size and ownership limits as a move. Existing Orbit Trash directories must be private and owned by the user. | Checks the exact trashed object and restores it only if the previous location remains free. |

Use ordinary local directories on the volume containing Orbit's application data. Symlinks, multiply linked files, directories as file targets, device files, path traversal, control characters, alternate volume boundaries, Orbit's private snapshots and its live SQLite files are refused. The file tools do not recursively create parents or follow Finder aliases to their destinations. A task accepts up to 32 operations. Folder history lists up to 100 recent active groups. Existing files that stay open in editors, network filesystems and synchronisation services can introduce changes beyond Orbit's control.

## Confirmation and coordination

The authenticated client sends `file_prepare` with the user-selected folder, task UUID, operation and relevant relative names or UTF-8 text. Orbit retains at most eight uncommitted reviews in memory. A random one-use nonce expires after 90 seconds. `file_commit` either declines the proposal or commits the exact retained request. An operation cannot substitute another path, task, action or body at commit. Disconnect, emergency stop and reset retire outstanding reviews.

The file manager serialises disk mutations with the shared resource coordinator and checks versions for the affected paths and task. Correcting one operation invalidates overlapping pending reviews. Independent reviews remain valid. The SQLite dependency graph connects earlier and later changes to the same managed paths. An active downstream task can block its predecessor's undo. Review the dependent task first. A checkpoint stores a position in one file task's history.

`undo_prepare` verifies the complete requested sequence in reverse, including any required private snapshots. A virtual mapping of expected prior files allows several edits and moves to the same file to be checked before the first rollback write. `undo_commit` repeats the preflight after approval. Each step reopens the selected directory, checks its identity, verifies parent directories, compares file identity, size, mode, modification time and SHA-256, and verifies the state again after the filesystem operation.

macOS uses the [Darwin rename flags](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/stdio.h) to exclude existing destinations or atomically exchange files. Linux test environments can use the corresponding [renameat2 flags](https://man7.org/linux/man-pages/man2/rename.2.html). Unsupported filesystems fail closed. A single rename may already be in progress when cancellation arrives. Orbit waits for verification and journal handling, and checks interruption again before the next change. Separate applications can change a directory or file in the interval around a system call. Multi-step recovery has no universal atomicity guarantee.

## Storage, retention and interruption

The local SQLite journal contains opaque identifiers, dependency edges, operation categories, versions, times, verification and recovery status. Relative filenames and the private versions needed for rollback live under `file-recovery` beside the SQLite database. With the standard app configuration this is `~/Library/Application Support/Orbit/file-recovery/`. This user-private directory contains readable manifests and original file bytes. It does not provide independent encryption. Treat backups of the directory as sensitive.

Before a filesystem mutation, Orbit stages the necessary private data and commits a journal intent. Afterward it verifies the state and appends the outcome. On a crash it never resends a file mutation. Select the same folder and refresh its history. The manager compares pending operations to the expected before and after states. Unambiguous outcomes update the journal without touching the working files. Otherwise Orbit keeps the snapshots and blocks further changes in that folder until the mismatch is understood. Preserve both versions and inspect the file names and hashes in the private manifest before attempting manual recovery. Avoid deleting or changing snapshot files.

Retention expires completed groups together based on their most recent update. Clearing history or resetting the app also removes eligible private versions and ends their undo capability. Unknown, changed or still-pending evidence can prevent cleanup. Neither operation traverses the selected work folder to erase user content.

## Automated verification

`make test-voice-files` uses a system-generated utterance, Whisper.cpp and an authenticated engine to exercise a rename in a temporary folder. The test downloads pinned tiny.en weights and removes them on completion. It explicitly checks the expected words, reviews the relative names and approves only a fixed synthetic rename. It checks that the original file is untouched before approval and restored byte-for-byte after undo. This path does not access the microphone.

Run `cd engine && .venv/bin/python -m pytest -q tests/test_recovery_files.py tests/test_recovery_crash.py`. These tests use synthetic files under temporary directories. They exercise version chains, checkpoints, dependent and independent reviews, changed destinations, directory swaps, private storage exclusion, size limits, link rejection, cancellation, retention, and actual child-process exits at journal and rename boundaries.
