# Commands across apps and websites

Choose **Automatic** in the command bar. Type a request and press Return, or dictate a complete phrase. **Dry run** previews the route without opening an app, loading a page, reading a folder or calling a planner. **Run in Background** starts the real request with its permission checks.

| What you want | Example |
| --- | --- |
| One answer from several pages | “Compare the headings on example.org and example.net.” |
| Compare two running apps | “Compare the dates in Calendar and in Mail.” |
| One answer from a local file | “Find my rehearsal file in Downloads and tell me which room to meet in.” |
| Independent actions in a particular order | “In Calculator, read the display, then open example.org and summarise the page.” |
| A proposal you can review | “Read the heading on example.org, find my rehearsal file on this Mac and draft a short email.” |

## Compare pages

In **Background**, ask a simple question naming **two to five different web addresses**. Include each address once, in the order you want Orbit to visit it. You can name two different paths on one site. Submit the question directly to use the local route.

1. In **Review steps**, check each full address and its **Read the visible text** instruction. Choose **Use these steps**. Close the review to change the question.
2. Orbit loads each page separately and reads the visible, filtered text. These steps are read-only. Orbit contacts the sites, but uses no model to plan this route or collect the text. It won’t scroll, search or click to reveal more.
3. Under **Choose results for the answer**, select the excerpts you want. Each page contributes at most 1,500 characters. The combined selection must fit in 4,096 characters including numbering and separators. If it is too long, Orbit asks you to select fewer results.
4. Choose a model to answer your original question. The [answer review](SUGGESTIONS.md) lets you check the selected sources against the response.

One file and up to four named websites can also be read in a [reviewed source list](FIND.md#combine-a-file-with-other-results). Conditions, clicks, mixed app and website tasks or requests to draft a message may need a proposed plan and separate model calls. A question about one open page follows the usual single-target route. For one local file, [choose a folder and preview the file](FIND.md).

## Compare apps

For a direct comparison in **Automatic**, use **Background** or **Guide**. Name two to five distinct, already running Mac applications. Orbit checks names against the application catalogue without reading a window. **Dry run** shows only the proposed order. For the real comparison, review the steps first. Each step rechecks the application identity before requesting authorised text from its focused window. A changed process or incomplete match stops the comparison. Name exact sites for browser pages.

If none of the subjects match local applications, a question such as “Compare totals in March and in April” can still refer to the current view. Use the word “app” before each name to require application matches. Orbit applies the same source selection and excerpt limits as for web pages. Intermediate excerpts stay out of automatic speech. The final comparison is displayed for review.

## Give an exact sequence

Name each destination and use **then** to introduce the next one. Try “Open my inbox, then open Calendar” or “Visit example.org and read the title, then open example.com and read the first heading.”

Orbit recognises two to eight named destinations without a model deciding the order. Quote text to enter so that “then open Mail” inside the value stays in that field. A phrase like “then click Search” stays in the current step. Name an app again to return to it.

Each destination receives its own instruction and permissions. Orbit never supplies the previous task’s answer, file excerpt, screenshot or clipboard to the next task. Apps can share their own storage. For a combined result, ask for an answer or draft in the original command and review the sources at the end.

## Ask for a plan

In **Background**, choose **Plan → Plan on this Mac** when Apple’s on-device model is available, or **Plan with OpenAI…** if OpenAI is selected. The menu names your provider.

1. Orbit prepares the filtered request without reading the front window. It replaces recognised website addresses with references and keeps the exact addresses on your Mac for resolution. In **Review model request**, **Allow once** covers only that generation.
2. In **Review steps**, check the destinations and instructions. Choose **Use these steps**, or close the review to edit the command. If the proposal uses the current view, keep the original app in front until Orbit pins it. Switching apps can invalidate the review.
3. A proposal can have up to six steps, including one [folder search](FIND.md) and an optional final [answer or unsent draft](SUGGESTIONS.md). If the search comes first, **Find a file** opens first. You choose the folder and review any later destinations before they run.

To request a plan for unfamiliar instructions such as “Are there any conflicts around midday tomorrow?”, enable **Settings → Agents → Plan open-ended requests before using the front window**. This is off by default. With a planner selected, it applies to fresh Automatic requests that would otherwise use the front window. “Open Calculator” and “Scroll down” keep their usual behaviour.

## Permissions and verification

- **Background** can combine Mac apps and websites without taking keyboard focus. **Guide** cannot launch a closed app. **Autonomous** accepts websites. **Companion** targets native apps.
- Each destination has a separate task. **Allow this task** covers remote processing only for the destination shown. App, website, Accessibility and action permissions still apply. Voice cannot approve a prompt. Switching windows won’t redirect a task once it is bound.
- Orbit advances only after verified completion. A running process can verify that an app is open. To check its contents, ask Orbit to read them. **Show app** brings the original running app forward at your request.
- **Check for text** accepts up to 256 characters and applies to the final app or website even when a folder search comes between destinations.
- Each named website normally gets a fresh isolated browser. An open-only step releases that workspace before the next destination. To use your Chrome sign-ins in new inactive tabs, enable **Settings → Browser → Open named websites in new Chrome tabs** and **Open sites in new tabs** in the extension. Opening a tab requires a writable Background task. Tabs in the same Chrome profile share sessions. **Use current tab** is a separate permission.
- “Open email”, “open my inbox” and “open my mail” target Apple Mail in the macOS system applications folder. Orbit verifies its bundle identifier. Name another installed client explicitly to use it.

## Progress and stopping

The bar and workspace show the current group of destinations. Choose **Steps → Inspect** for task history. A checkmark confirms that destination. **Folder search pending**, **Draft review pending** or **Review sources for an answer** means Orbit still needs you. Choose **Review** to return to the bar. Progress after a folder search counts the remaining destinations.

- **Pause command** holds the current agent. **Resume command** requests a fresh check. **Stop** cancels the current step and clears queued destinations. A rejected prompt, uncertain action, changed permission, disconnect or request for clarification blocks later steps. Check the last result before starting over.
- Inspecting a task preserves the pending review. Closing the bar or opening Settings clears it. **Later review closed** can appear while an authorised task continues. Use **Stop** to cancel work. Closing the bar during a remote consent prompt clears the remaining steps.
- Only one ordered command uses the bar at a time. Independent agents retain their own controls. The sequence lives in memory and never replays automatically after failure.
- **Settings → Permissions → Permission expiry** sets one deadline, initially 10 minutes. Routing, calls, reviews, pauses and folder selection all count. Each step inherits the remaining steps, retries, tokens and estimated cost budget. Opening or confirming an already-open app uses at least one step. Missing usage stops progression. A provider’s actual charge can exceed the estimate.

## Developer verification

Run from the repository root after bootstrap.

```sh
desktop/scripts/swift.sh test -Xswiftc -DORBIT_ENGINE_TEST --filter 'OrderedCommandTests|OrderedExecutionTests|OrderedEngineTests|AnswerOutlineTests'
```

The suite uses a temporary engine, loopback sites, a synthetic app catalogue and final transcripts. It covers review and cancellation, shared budgets, separate workspaces, app permissions and progress in light and dark mode. Set `ORBIT_SEQUENCE_RENDERS=1` to save synthetic renders under `desktop/.build/sequence-*.png`.

To check native behaviour on a Mac, select **Mock · Offline**, open Calculator with a synthetic value and try “In Calculator, read the display, then open Calendar.” Grant Accessibility only for intentional native observation. A closed Calendar should require approval. A running Calendar should stay in the background. Deny access to Calculator in Privacy and repeat. Check that the second app receives no new action.
