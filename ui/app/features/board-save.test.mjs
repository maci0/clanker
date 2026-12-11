// Card detail saves must not look saved before the server keeps them.
//
// Two moments in the board's card panel closed the editing surface and showed
// the new text as though it were stored, while the write was still in flight
// -- or had already failed. A third case in the Runs view is the same shape
// at one remove: two Diff clicks raced, and the slower (older) answer
// repainted over the newer diff:
//
//   * Description Save swapped the textarea back to the display div with the
//     typed text in it immediately, without awaiting `postBoard`. When the
//     write failed, the board rebuilt from the server copy and the text the
//     user had just seen as saved vanished; the failure toast named the board,
//     not the description they thought they had saved.
//   * Quick-add closed its box (clearing `qaTextarea` through
//     `closeQuickAdd`) before `postGoal` resolved. A refused goal left the
//     box closed and empty, so the next action -- fixing and resubmitting --
//     had no path back to the typed words short of retyping them.
//
// The panel's own "Save changes" button already uses the correct shape: it
// disables itself, awaits `postBoard`, and only then clears the draft, and
// `d === false` is how a failed `postBoard` reports itself. These cases pin
// the other two saves to that shape, against the shipped source.

import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const js = readFileSync(join(here, "board.js"), "utf8");

function handler(marker) {
  const at = js.indexOf(marker);
  assert.ok(at >= 0, `board.js still has ${marker}`);
  return js.slice(at, at + 2400);
}

test("description Save closes the editor only after the board keeps it", () => {
  const block = handler('descSave.addEventListener("click"');
  // The optimistic swap is the defect: display text assigned and the editor
  // hidden before the write settles. The assignment itself is fine once it
  // sits behind the await, so what is pinned is the ordering.
  const awaited = block.indexOf(".then(function (d)");
  assert.ok(awaited > block.indexOf("postBoard("), "the display swap waits for postBoard");
  assert.ok(block.indexOf("descDisplay.textContent = filled") > awaited, "no optimistic display swap");
  assert.match(block, /d === false/, "a refused write is the failure case");
  assert.match(block, /descSave\.disabled/, "the button is disabled while the write is in flight");
});

test("a superseded run diff cannot repaint over the newer one", () => {
  const runs = readFileSync(join(here, "runs.js"), "utf8");
  const at = runs.indexOf("function diffRuns(");
  assert.ok(at >= 0, "runs.js still diffs runs");
  const block = runs.slice(at, at + 4200);
  // Two Diff clicks race their fetches; only the newest sequence may report,
  // on success and on failure alike -- the knowledge search pins the same
  // guard for its own pair of requests.
  assert.match(block, /var sequence = \+\+compareSequence/, "each diff takes a sequence");
  assert.match(block, /if \(sequence !== compareSequence\) return;/, "a stale answer is dropped");
  assert.match(block, /Could not compare runs: "/, "the failure path is still named");
});

test("quick-add keeps the typed goal when the server refuses it", () => {
  const block = handler("function doCreate()");
  // Closing clears qaTextarea.value, so it may only happen on the kept path.
  assert.doesNotMatch(block, /closeQuickAdd\(\)\.then|closeQuickAdd\(\);\s*el\.boardStatus/, "the box is not closed before the write");
  assert.match(block, /if \(!d\)/, "the refused write has its own path");
  assert.match(block, /openQuickAdd\(\)/, "the failure reopens the box with the text still in it");
  // The reopened box must hold what was typed, not a fresh empty field.
  const failure = block.slice(block.indexOf("if (!d)"));
  assert.match(failure, /qaTextarea\.value = raw/, "the typed text is restored on failure");
});
