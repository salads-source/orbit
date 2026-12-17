# Visual controls on web pages

Orbit’s isolated Chromium workspace and its Chrome extension use the same
[page function](../engine/src/orbit/browser/page.js). The extension build copies the
function into the unpacked extension. Rebuild and reload the extension after a change.
Each observation is scoped to the assigned main document.

## What Orbit can use

| Interface | How Orbit identifies the target | How Orbit checks the result |
| --- | --- | --- |
| Toolbar button | The button’s own accessible attributes, short visible formatting spans or the title of its contained inline SVG | A change to the control or its permitted result area |
| SVG diagram | Visible text and accessible graphics with a declared role such as button, switch or tab | A change in visible content or a control state, such as checked or unchecked |
| Open web component | The enclosing hosts and the visible control within their open shadow roots | The field value or a change in the same tree, including a uniquely referenced result |
| Table or ARIA grid | Visible column headers, row headers and cells with separate identities and bounds | The same cell and current text remain available for a read |
| Vertical scroll | The document or the single primary viewport described below | The selected viewport’s vertical position must actually change in the requested direction |

For example, a diagram can label a station with an SVG title and declare a button
role on the station group. Orbit can then propose clicking **Inspect station**.
An ordinary map caption stays readable and cannot be clicked as a diagram button.
Giving a graphic a role does not prove the page has a working handler.

When a step is approved, Orbit checks the document generation, page fingerprint,
node identity, action restrictions and center hit before sending the click. In a
component, the same point must reach the expected host in **every** enclosing
tree. SVG clicks are synthetic events. They provide no trusted user gesture,
never move the physical pointer and cannot satisfy a site’s trusted-input check.
An uncertain result stops the write sequence for inspection.

## Reading tables

An HTML header scoped to a row or row group gets the role `rowheader`.
Column, column group and unscoped headers get `columnheader`. Explicit ARIA
roles, including `gridcell`, take precedence. Orbit keeps the visible cells
of simple tables together so the on-device planner can check column alignment
from their bounds. The original text fragments and row boxes retain their IDs.
Masking a source fragment also withholds its enclosing cell.

Merged cells, nested controls, incomplete rows and complex headers can prevent
grouping. Offscreen rows are unavailable. Orbit cannot reconstruct missing or
virtualised rows, infer sort order across pages or guarantee that the page uses
the correct header roles. Read the current page before relying on a value.

## Which viewport scrolls

The browser scroll command takes a direction and stays on the assigned page.
The document has priority even at its upper and lower edges. If the document
has no vertical range, a fixed-layout page may have a single scrollable
`main` element or `role="main"` region. To qualify, the region must be
fully inside the window, cover at least half its width and height, and own the
center hit. A second visible vertical scroller, competing main region, open
modal, editor at the proposed target or an incomplete scan rules it out.
Orbit never chooses a panel by the pointer’s position.

The `scrollable` flag indicates that the selected viewport has vertical range.
At the bottom, upward movement can still be available. Each step requests
about 65% of the viewport’s height. A range, position or owner change makes
the previous plan stale. After a scroll starts, Orbit keeps that scroll owner
for the same document and browser session. Reaching the edge, losing the
owner or failing to move yields an inconclusive result without moving a
different panel. An explicit element target is refused.

## Privacy and limits

- A control may have several visible labels within its own box. An explicit
  label reference must resolve unambiguously in the same tree. Orbit avoids
  borrowing text from a sibling, hidden label, password field or another
  component. A separate visible label can still be observed and masked as
  its own element. A credential-like HTML label can suppress an otherwise
  ordinary field. Short labels assembled from formatting elements are limited
  to four levels, 20 nodes and 450 characters.
- The scan intersects ordinary CSS overflow boxes with the viewport. Fully
  clipped controls are omitted. Partly clipped controls inside a panel lose
  their names and cannot receive writes. A click aimed at a container whose
  center belongs to another widget is refused. Complex transforms, arbitrary
  painted occlusion and custom scroll implementations can defeat geometric
  estimates. Routine navigation offers are withheld on surfaces with nested
  vertical scrollers or detected clipping.
- A graphics title is accepted only as plain metadata of its visible owner.
  Orbit does not follow external graphic references, expand SVG use elements,
  concatenate a whole editor’s descendants or inspect a closed shadow root.
- Browser element masks use the same opaque references as actions. A persistent
  reference inside an open component requires unique IDs for the control and
  its hosts. A temporary reference belongs to its document and node. A missing
  masked reference blocks the observation until the user can revalidate it.
- Orbit skips projected slot content and components inside ambiguous link,
  form or editing contexts. It withholds screenshots for these uncertain scopes,
  embedded frames, foreign SVG content, custom leaf elements without an accessible
  tree and incomplete scans. Ordinary DOM APIs cannot reliably identify every
  closed root. Use explicit masks and site restrictions for sensitive interfaces.
- One scan covers at most six open-root levels, 64 components, 12,000 visited
  elements and 280 visible rows. An obscured or hollow shape can fail center
  hit testing. Canvas pixels alone do not create clickable element references.
  The existing image consent, local OCR and redaction gates still apply.

## Reproduce the checks

From the repository root after bootstrap, run

    npm --prefix extension run build
    cd engine
    .venv/bin/pytest -q tests/test_visual_web.py

The [synthetic tests](../engine/tests/test_visual_web.py) use disposable Chromium
profiles, intercepted pages and a temporary native messaging registration.
They exercise diagrams, nested search controls, tables and primary viewport
scrolling in isolated mode and an inactive assigned tab. They also cover
scroll boundaries, replacement panels, masked source fragments and Routine
navigation scope. The pixel test supplies a synthetic OCR-complete flag
for its known fixture and checks the returned black pixels. It does not test
Vision recognition. No credentials or inference are required.
