// Goal workflow — ES module, no bundler.
// Goals are the board's durable cards. This module owns goal creation,
// per-goal streamed runs, and the goal<->board reconciliation. The board
// side of that glue lives in ./board.js, and reaches this module one way:
// through bindGoals(deps), not through a mutual import (see the seam below
// `el`). The pure helpers (sorting, field listing, the status->column
// mapping) stay in ../core/goals.js. bindGoals() wires the DOM and the
// app-level callbacks (view switching, the active session id).
//
// The goal->card link is durable: a mirror card carries its goal's id in its
// own `goal` field (folded into the board like any other edit), so the link
// survives reloads, other browsers and server restarts. This module only
// derives from it — cardOfGoal below is the one place the link is read, and
// the title fallback there is what adopts cards created before the field
// existed.
import { readJson, capBytes, cssEscape } from "../core/utils.js";

/* The goal cards and their run panels, as Tailwind utilities over the cabinet
   tokens (ui/app/tailwind.src.css). The status colours were four descendant
   selectors keyed on the card's `data-status`; a utility cannot reach a child
   from its parent's attribute, so the card carries `group` and the status word
   and run status ask about it. */
var OBJECTIVE_CLASS = "min-w-0 max-w-measure font-sans text-base font-semibold leading-normal text-fg wrap-anywhere";

var BADGE_CLASS = "mt-px inline-flex h-[1.7rem] w-[1.7rem] flex-none items-center justify-center rounded-plate-sm border border-accent bg-surface-raised text-accent-text";

var META_CLASS = "mt-1.5 flex flex-wrap gap-x-3 gap-y-1.5 font-mono text-xs text-fg-muted tracking-wide";

var STATUS_CLASS = "group-data-[status=active]:font-bold group-data-[status=active]:text-ok group-data-[status=blocked]:text-danger group-data-[status=review]:font-bold group-data-[status=review]:text-warn-text group-data-[status=running]:font-bold group-data-[status=running]:text-accent-text";

var TASK_LIST_CLASS = "mt-2 flex flex-col gap-1";

var TASK_CLASS = "group flex items-baseline gap-2 text-fg-muted wrap-anywhere";

var TASK_TEXT_CLASS = "group-data-[done=1]:text-fg-muted group-data-[done=1]:line-through";

var RUN_CONTROLS_CLASS = "flex items-center gap-3";

var BUDGET_CLASS = "min-w-0 flex-none basis-36 tabular-nums";

var RUN_CLASS = "group mt-4 overflow-hidden rounded-plate border border-rule bg-surface";

var RUN_STATUS_CLASS = "font-mono text-sm text-fg-muted group-data-[status=failed]:font-bold group-data-[status=failed]:text-danger group-data-[status=finished]:font-bold group-data-[status=finished]:text-ok group-data-[status=running]:font-bold group-data-[status=running]:text-accent-text";

var RUN_OUTPUT_CLASS = "m-0 max-h-72 overflow-auto px-4 py-3 font-mono text-sm leading-normal text-fg whitespace-pre-wrap wrap-anywhere empty:before:content-['…'] empty:before:text-fg-muted";

var ACTIONS_CLASS = "mt-3 flex flex-wrap gap-3 empty:hidden";

import { T, bind, UI, state, uiConfirm, uiPrompt, showLoadError, requireText } from "../core/ui.js";
import { goalSortKey, goalFields, goalStatusLabel, goalPinnedColumn, goalWorktreeTitle } from "../core/goals.js";
import { icon } from "../core/icons.js";
import { makeLineSplitter, pumpInto } from "../core/stream.js";

var el = null;

/* The board seam — the card list, its writer and its loader — arrives as
   `deps.board` in bindGoals(deps), the board module's own namespace, rather
   than as a static `import ... from "./board.js"`: board.js needs this module's
   goal glue in return, and two ESM modules importing each other resolve in an
   order neither side can read, so which module's top-level state was
   initialised first stopped being a property of the code. One direction plus a
   bind-time hand-off is checkable; the cycle was not.

   It is resolved on demand, not read at first use, because `loadGoals` is
   reachable before the Kanban view was ever opened (the status bar's goal chip
   calls it), and a static import answered even then. `needBoard()` is the same
   edge with the previous availability: a dynamic import of the same module
   still yields one module instance, so a later bind hands over that same one. */
var _board = null;
var _boardPromise = null;

function needBoard() {
  if (_board) { return Promise.resolve(_board); }
  if (!_boardPromise) {
    _boardPromise = import("./board.js").then(function (m) {
      _board = m;

      return m;
    }, function (err) {
      _boardPromise = null; // a failed chunk import must be retryable
      throw err;
    });
  }

  return _boardPromise;
}

/* The live card list. `_board` is the board module's namespace and the list
   is its `board` export, so this is `_board.board.cards` — the same object the
   board module renders from, not a copy. */
function boardCards() {
  return (_board && _board.board && _board.board.cards) || [];
}

function postBoard(payload, status) {
  if (!_board) {
    throw new Error("board module not loaded; the goal->board mirror awaits needBoard()");
  }

  return _board.postBoard(payload, status);
}

var _showView = null;

var _getSessionId = null;

var _switchSession = null;

// ---- goals: what runs are being steered toward -------------------------

export var goalState = state([]);

/* Goal ids the server reports as having a run in flight right now — any tab,
   any client, not just this browser — mapped to that run's session id (""
   when it has none to point at). Refreshed by every loadGoals; merged with
   this browser's own goalRuns when deciding what "running" means. */
var runningIds = {};

/* Goals whose mirror card creation has been requested this session, so a
   slow POST does not create a second card while the first is still in
   flight. The durable link is the card's `goal` field; this only debounces
   creation. */
var goalMirrorRequested = {};

/* Newest first: the goal most recently set is the one steering runs now. */
function renderGoals(goals) {
  goalState.val = (goals || []).slice().sort(goalSortKey);
}

/* Whether anything is working this goal right now: a run streaming into this
   page, or one the server registry attributes to another client. */
export function isGoalRunning(gid) {
  if (Object.prototype.hasOwnProperty.call(runningIds, gid)) { return true; }

  var run = goalRuns[gid];

  return !!(run && run.status === "running");
}

/* The board card mirroring a goal, or null. The card's own `goal` field is
   the link; the title fallback adopts cards from before the field existed
   (and only unlinked ones, so a same-titled card of another goal is safe). */
function cardOfGoal(g) {
  var cardsArr = boardCards();

  for (var i = 0; i < cardsArr.length; i++) {
    if (cardsArr[i].goal === g.id) { return cardsArr[i]; }
  }

  for (var j = 0; j < cardsArr.length; j++) {
    if (!cardsArr[j].goal && cardsArr[j].title === g.objective) { return cardsArr[j]; }
  }

  return null;
}

function findGoal(goals, gid) {
  for (var i = 0; i < (goals || []).length; i++) {
    if (goals[i].id === gid) { return goals[i]; }
  }

  return null;
}

/* A goal's public tasks: visible_to is absent or empty. Private tasks (a
   non-empty visible_to list) never project onto the board (RFC 0001). */
function publicTasksOf(g) {
  var tasks = g.tasks || [];
  var out = [];

  for (var i = 0; i < tasks.length; i++) {
    var t = tasks[i];

    if (!t || !t.id || !t.text) { continue; }

    if ((t.visible_to || []).length === 0) { out.push(t); }
  }

  return out;
}

/* Projects a goal's public tasks onto its mirror card's checklist. The card is
   not the store: goals.json owns the tasks, and this only keeps the visible
   checklist in step. Stable ids (the goal task id) make the projection
   idempotent — re-adding the same task folds to one checklist item. */
function syncGoalPublicTasks(g, card) {
  var tasks = publicTasksOf(g);
  var subs = card.subtasks || [];

  for (var i = 0; i < tasks.length; i++) {
    var t = tasks[i];
    var sub = null;

    for (var j = 0; j < subs.length; j++) {
      if (subs[j].id === t.id) { sub = subs[j]; break; }
    }

    if (!sub) {
      postBoard({ op: "subtask_add", id: card.id, subtask_id: t.id, text: t.text, goal_sync: false }, null);
    } else if (!!sub.done !== !!t.done) {
      postBoard({ op: "subtask_toggle", id: card.id, subtask_id: t.id, done: !!t.done, goal_sync: false }, null);
    }
  }
}

/* The goal's public tasks, read-only in the Goals view. The board card is the
   interactive checklist; this only makes the first-class task store visible
   here too. Private tasks never render in this shared card. */
function goalPublicTasksBlock(g) {
  var tasks = publicTasksOf(g);

  if (!tasks.length) { return null; }

  return T.details(null,
    T.summary("Tasks (" + tasks.length + ")"),
    T.div({ class: TASK_LIST_CLASS }, tasks.map(function (t) {
      return T.div({ class: TASK_CLASS, "data-done": t.done ? "1" : "" },
        T.span({ class: "flex-none font-mono text-fg-muted" }, t.done ? "\u2713" : "\u25cb"),
        T.span({ class: TASK_TEXT_CLASS }, t.text));
    })));
}

/* Mirrors goals onto the board so live work is visible there. Idempotent by
   construction: a goal whose card exists is only reconciled (link persisted
   if missing, column corrected when the status pins one), and a goal without
   a card gets exactly one, in the column its status asks for. Done and
   legacy abandoned goals get no posthumous card; archived goals do, because
   archive is retained history rather than deletion. Waits for the board to have loaded
   first: mirroring against an unfetched (empty) card list is what used to
   create a duplicate card on every visit. */
function mirrorGoalsToBoard(goals) {
  var work = function () {
    (goals || []).forEach(function (g) {
      if (!g || !g.id || !g.objective) { return; }

      var status = g.status || "active";
      var card = cardOfGoal(g);

      if (card) {
        // Adopt a pre-goal-field card: persist the link on the card itself
        // so it survives reloads and reaches other browsers.
        if (!card.goal) { postBoard({ op: "update", id: card.id, goal: g.id, goal_sync: false }, null); }

        var pinned = goalPinnedColumn(g, isGoalRunning(g.id));

        if (pinned && card.column !== pinned) {
          postBoard({ op: "move", id: card.id, column: pinned, goal_sync: false }, null);
        }

        syncGoalPublicTasks(g, card);

        return;
      }

      if (status === "abandoned") { return; }

      if (goalMirrorRequested[g.id]) { return; }

      goalMirrorRequested[g.id] = true;
      // A board card title is capped at 512 *bytes* (`cards.max_title_len`)
      // but a goal objective is not, so an over-long objective made the mirror
      // fail with "title must be 1-512 characters" and pinned this goal as
      // "requested" forever. Truncate the *display* title; the full objective
      // stays on the goal, and the durable card<->goal link is the card's
      // `goal` field, so a shorter title does not orphan it. `capBytes` cuts in
      // bytes, which is the unit the host checks; `slice` did not, and so let
      // through every non-ASCII objective the guest then refused.
      var title = capBytes(g.objective, 512);

      postBoard({
        op: "create",
        title,
        body: g.completion_criterion || "",
        column: goalPinnedColumn(g, isGoalRunning(g.id)) || "ready",
        goal: g.id,
        completion_criterion: g.completion_criterion || "",
        proof: g.proof || "",
        stop_rule: g.stop_rule || "",
        boundaries: g.boundaries || "",
        max_iterations: g.max_iterations || null,
        worktree: g.worktree || ""
      }, null).then(function (ok) {
        // Only a confirmed create keeps the debounce flag. On failure the flag
        // is dropped so the next loadGoals retries; otherwise a transient
        // error (or a too-long objective that was later shortened) would keep
        // the goal off the board forever.
        if (!ok) { delete goalMirrorRequested[g.id]; }
      });
    });
  };

  return needBoard().then(function (b) {
    if (b.boardIsLoaded()) {
      work();

      return null;
    }

    return b.loadBoard().then(work);
  });
}

function goalCard(g) {
  var fields = goalFields(g);
  var running = isGoalRunning(g.id);

  var actions = [];

  if (g.id) {
    /* Active goals are meant to be worked: without this, adding a goal only
       wrote state/goals.json and never started a run. The per-run budget box
       sets this run's max iterations; left blank it falls back to the goal's
       stored default, then to the global agent.max_iterations. */
    if ((g.status || "active") === "active" && !running) {
      actions.push(T.div({ class: RUN_CONTROLS_CLASS },
        T.input({
          class: BUDGET_CLASS,
          type: "number", min: "1", max: "1000", step: "1",
          "data-goal-budget": g.id,
          placeholder: g.max_iterations ? ("≤ " + g.max_iterations + " steps") : "steps (default)",
          title: "Optional per-run step limit. Leave blank to use this goal's saved default, then the configured default (usually 50)."
        }),
        UI.button("Work on this", function () { workOnGoal(g); },
          { label: "Work on goal: " + (g.objective || g.id) })));
    }

    if ((g.status || "active") !== "done") {
      var mirror = cardOfGoal(g);
      var pendingChecklist = mirror && (mirror.subtasks || []).some(function (s) { return !s.done; });

      var doneAction = UI.button("Mark done", function () {
        // The board tool owns the checklist invariant. Move the mirror first
        // so an incomplete tree is refused before goal state can say "done";
        // postBoard then synchronizes the accepted move back to this goal.
        var card = cardOfGoal(g);

        if (card) { postBoard({ op: "move", id: card.id, column: "done" }, "Goal marked done."); }
        else { postGoal({ id: g.id, status: "done" }, "Goal marked done."); }
      });

      if (pendingChecklist) {
        doneAction.disabled = true;
        doneAction.title = "Finish every checklist item before marking this goal done.";
      }

      actions.push(doneAction);
    }

    /* Iterate: ask what to refine, then reactivate the goal (if it is not
       already active) and start a run steered by that instruction. Works for
       finished, reviewing, archived or idle-active goals alike. */
    if (g.id && !running) {
      actions.push(UI.button("Iterate", function () { iterateGoal(g); },
        { label: "Iterate on this goal's implementation" }));
    }

    [["Archive", "archived", "Goal archived and retained for future learning."],
     ["Reactivate", "active", "Goal reactivated."]].forEach(function (pair) {
      if ((g.status || "active") === pair[1]) { return; }

      actions.push(UI.button(pair[0], function () { postGoal({ id: g.id, status: pair[1] }, pair[2]); }));
    });
    actions.push(UI.button("Delete", function () {
      uiConfirm("Delete this goal? Runs that carried it are kept.", { danger: true, confirmLabel: "Delete" }).then(function (yes) {
        if (yes) { postGoal({ id: g.id, remove: true }, "Goal deleted."); }
      });
    }, { kind: "danger", label: "Delete goal: " + (g.objective || g.id) }));
  }

  // The pill says what is actually happening, not just what is stored:
  // "running" while a run is in flight, "waiting for review" after one
  // finished. data-status carries the same word so the colours follow.
  var shown = goalStatusLabel(g, running);
  var shownKey = (g.status || "active") === "active" && running ? "running" : (g.status || "");
  var worktreeTitle = goalWorktreeTitle(g);

  return T.div({ class: "group", "data-status": shownKey },
    T.div({ class: "flex items-start gap-2" },
      T.div({ class: OBJECTIVE_CLASS }, g.objective || "(no objective recorded)"),
      worktreeTitle
        ? T.span({ class: BADGE_CLASS, title: worktreeTitle, "aria-label": "This goal runs in a git worktree" }, icon("worktree", 16))
        : null),
    T.div({ class: META_CLASS },
      T.span({ class: STATUS_CLASS }, shown),
      g.max_iterations ? T.span("≤ " + g.max_iterations + " steps") : null,
      g.id ? T.span("id " + String(g.id).slice(0, 10)) : null),
    /* A well-specified goal runs to several paragraphs and there are usually
       several of them; expanded by default they push the rest of the page off
       screen, so the objective and status stay visible and the specification
       is one click away. */
    fields.length ? T.details(null,
      T.summary("Specification"),
      T.dl(fields.map(function (pair) {
        return [T.dt(pair[0]), T.dd(pair[1])];
      }))) : null,
    goalPublicTasksBlock(g),
    g.id ? renderGoalRunPanel(g) : null,
    actions.length ? T.div({ class: ACTIONS_CLASS }, actions) : null);
}

export function loadGoals() {
  return fetch("/api/goals")
    .then(readJson)
    .then(function (data) {
      runningIds = {};
      (data.running || []).forEach(function (r) { runningIds[r.id] = r.session || ""; });
      renderGoals(data.goals || []);

      return mirrorGoalsToBoard(data.goals || []);
    })
    .catch(function (err) {
      // showLoadError, not a muted paragraph: #goals sits inside a collapsed
      // <details>, so an inline note is hidden by default and the reason with it.
      showLoadError(el.goals, "Could not load goals: " + err.message, loadGoals);
    });
}

/* A goal run streams into its own panel on the goal card, independently of
   the chat composer and of every other goal run. The server serves each
   /api/run connection on its own thread, so concurrency is purely a
   front-end shape: each run keeps its own AbortController, its own streamed
   text and its own status. Starting a second goal while the first streams is
   therefore accepted; only a second run of the *same* goal is refused. */
var goalRuns = {};  // goal id -> { controller, status, text }

function goalRunStatusLabel(status) {
  if (status === "running") { return "running…"; }

  if (status === "stopped") { return "stopped"; }

  if (status === "failed") { return "failed"; }

  return "finished";
}

/* Appends a streamed line to a run's stored text and, if its panel is on
   screen, to that panel's output node directly — streaming must not rebuild
   the whole goals list on every chunk. */
function appendGoalText(gid, text) {
  var run = goalRuns[gid];

  if (!run) { return; }

  run.text += text;
  var node = el.goals.querySelector('.goal-run-output[data-goal-output="' + cssEscape(gid) + '"]');

  if (node) { node.textContent = run.text; }
}

/* A run's status changed (finished / stopped / failed): update the stored
   status and rebuild so the panel swaps its Stop button for the verdict. The
   stored text survives, so the rebuild shows everything streamed so far. */
function setGoalStatus(gid, status) {
  var run = goalRuns[gid];

  if (!run) { return; }

  run.status = status;
  renderGoals(goalState.val);
}

function abortGoalRun(gid) {
  var run = goalRuns[gid];

  if (run && run.controller) { run.controller.abort(); }
}

/* Sends a mid-run message to the agent working this goal (POST /api/steer).
   The run picks it up between iterations, accepting a correction without
   restarting the task. The echo into
   the panel is local; the run's own stream shows a "steering message
   applied" status line when the loop actually consumes it. */
function sendSteer(gid) {
  var box = el.goals.querySelector('textarea[data-goal-steer="' + cssEscape(gid) + '"]');

  if (!box) { return; }

  var msg = box.value.trim();

  if (!msg) { return; }

  box.disabled = true;
  fetch("/api/steer", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ goal: gid, message: msg })
  })
    .then(readJson)
    .then(function () {
      box.value = "";
      appendGoalText(gid, "[steering sent: " + msg + "]\n");
      el.goalsStatus.textContent = "Steering message sent. The run picks it up between iterations.";
    })
    .catch(function (err) {
      el.goalsStatus.textContent = "Steering failed: " + err.message;
    })
    .finally(function () {
      box.disabled = false;
      box.focus();
    });
}

/* The run panel drawn inside a goal card. Rebuilt from stored state whenever
   the goal list re-renders, so a live run survives a status refresh. Also
   drawn — without output — for a run some other client is streaming (the
   server said so), so that run can still be steered from here. */
function renderGoalRunPanel(g) {
  var gid = g.id;
  var run = goalRuns[gid];
  // runningIds[gid] is a session id string, possibly "" (a run with no
  // session to point at) — hasOwnProperty is what means "running", not
  // truthiness, or a sessionless remote run would read as not running.
  var remote = !run && Object.prototype.hasOwnProperty.call(runningIds, gid);
  var remoteSession = remote ? runningIds[gid] : "";

  if (!run && !remote) { return null; }

  var status = run ? run.status : "running";
  var steerable = status === "running";

  return T.div({ class: RUN_CLASS, "data-status": status, "data-goal-run": gid },
    T.div({ class: "flex items-center justify-between gap-3 border-b border-rule px-3 py-2" },
      T.span({ class: RUN_STATUS_CLASS }, remote ? "running (in another session)…" : goalRunStatusLabel(status)),
      // Only offered when that run actually has a session to open — a
      // goal-only `--goal` CLI run has none, and there is nowhere to jump to.
      remote && remoteSession
        ? UI.button("View session", function () { _switchSession(remoteSession); _showView("chat"); },
            { label: "Open the conversation this run is streaming into" })
        : null,
      run && status === "running"
        ? UI.button("Stop", function () { abortGoalRun(gid); },
            { kind: "danger", icon: "strike", label: "Stop this goal run" })
        : null),
    run ? T.pre({ class: RUN_OUTPUT_CLASS, "data-goal-output": gid }, run.text || "") : null,
    steerable ? T.div({ class: "flex items-center gap-3 border-t border-rule px-3 py-2" },
      T.textarea({
        class: "min-h-14 max-h-32 min-w-0 flex-1 resize-y leading-snug",
        "data-goal-steer": gid,
        rows: "2",
        wrap: "soft",
        placeholder: "Steer this run: tell the agent something mid-flight…",
        maxlength: "8000",
        onkeydown (e) {
          if (e.key === "Enter" && (e.ctrlKey || e.metaKey)) { e.preventDefault(); sendSteer(gid); }
        }
      }),
      UI.button("Send", function () { sendSteer(gid); },
        { label: "Send steering message to this goal run" })) : null);
}

/* Moves the goal's mirror card (if any) into `column`; a no-op when there is
   no card or it is already there. goal_sync: false because these moves come
   *from* goal state — bouncing them back through the board->goal sync would
   only re-post what is already true. */
function moveGoalCard(g, column) {
  var card = cardOfGoal(g);

  if (!card || card.column === column) { return; }

  postBoard({ op: "move", id: card.id, column, goal_sync: false }, null);
}

/* Records a run lifecycle note on the goal's mirror card, so a board reader
   can tell a finished run from a stopped or failed one without opening the
   goal panel. */
function logGoalRun(g, what) {
  var card = cardOfGoal(g);

  if (!card) { return; }

  postBoard({ op: "log", id: card.id, what: "goal run " + what, goal_sync: false }, null);
}

/* Starts a run that executes an active goal: switches to Goals and streams
   the run into that goal's own panel. Runs are independent — the chat
   composer's single busy guard does not apply, so several goals can be
   worked at once. The mirror card follows the run's lifecycle: doing while
   it works, review when it finishes (the server flips the goal itself to
   review at the same moment), back to ready when it is stopped or fails. */
function runGoal(g, opts) {
  if (!g || !g.id) { return; }

  opts = opts || {};
  var existing = goalRuns[g.id];

  if (existing && existing.status === "running") {
    el.goalsStatus.textContent = "A run for this goal is already in progress; wait for it to finish.";

    return;
  }

  var task = opts.task || ("Work on this goal until the completion criterion is met. When the work is done, land it in the repository so the goal is genuinely complete: create a branch, commit your changes to it, push the branch, open a pull request, and merge it. Do not leave the finished work uncommitted.\n\nObjective: " +
    (g.objective || "") + "\nDone when: " + (g.completion_criterion || ""));

  var controller = new AbortController();
  goalRuns[g.id] = { controller, status: "running", text: "" };
  _showView("kanban", true);
  renderGoals(goalState.val);
  el.goalsStatus.textContent = opts.task ? "Re-evaluating goal…" : "Starting work on goal…";
  moveGoalCard(g, "doing");
  logGoalRun(g, "started");

  if (opts.onStart) { opts.onStart(); }

  var splitter = makeLineSplitter(function (line) {
    if (line.charCodeAt(0) === 1) {
      var evt;

      try { evt = JSON.parse(line.slice(1)); } catch (e) { return; }

      if (evt.type === "error") { appendGoalText(g.id, "\n[" + evt.message + "]\n"); }
      else if (evt.type === "goal" && evt.status) {
        appendGoalText(g.id, "[ goal loop turn " + (evt.turn || "?") + ": " + evt.status +
          (evt.reason ? ", " + evt.reason : "") + " ]\n");
      }
      // A status event is a run lifecycle note (contacting the provider,
      // processing, a steering message being applied) rather than answer
      // text: show it as a bracketed log line so a run that has just started
      // is not an empty panel labelled "running…".
      else if (evt.type === "status") { appendGoalText(g.id, "[ " + evt.message + " ]\n"); }

      return;
    }

    appendGoalText(g.id, line + "\n");
  });

  fetch("/api/run", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      task,
      goal: g.id,
      stream: true,
      session: _getSessionId(),
      // A goal explicitly marked by the creation checkbox must isolate. For
      // an older unmarked goal leave this unset, allowing [agent]
      // git_worktree_on = ["goal"] to supply the server-side default.
      worktree: g.worktree ? true : null,
      max_iterations: opts.maxIterations || null
    }),
    signal: controller.signal
  }).then(function (resp) {
    if (!resp.ok || !resp.body) { throw new Error("server responded HTTP " + resp.status); }

    return pumpInto(resp.body, splitter);
  }).then(function () {
    splitter.flush();

    if (goalRuns[g.id] && goalRuns[g.id].status === "running") {
      setGoalStatus(g.id, "finished");
      el.goalsStatus.textContent = "Goal run finished, waiting for review.";
      moveGoalCard(g, "review");
      logGoalRun(g, "finished");
      // The server records the loop's achieved/review or blocked result; re-fetch
      // so the card and its status pill show that durable verdict.
      loadGoals();

      if (opts.onDone) { opts.onDone("finished"); }
    }
  }).catch(function (err) {
    splitter.flush();

    if (!goalRuns[g.id]) { return; }

    if (err && err.name === "AbortError") {
      setGoalStatus(g.id, "stopped");
      el.goalsStatus.textContent = "Goal run stopped.";
      moveGoalCard(g, "ready");
      logGoalRun(g, "stopped");
      // A manual stop is a pause, not a crash: clear the durable `running`
      // flag so `clanker serve` does not auto-resume it on restart.
      postGoal({ id: g.id, running: false }, "Goal run stopped.");
      loadGoals();

      if (opts.onDone) { opts.onDone("stopped"); }
    } else {
      appendGoalText(g.id, "\n[goal run failed: " + err.message + "]\n");
      setGoalStatus(g.id, "failed");
      el.goalsStatus.textContent = "Goal run failed: " + err.message;
      moveGoalCard(g, "ready");
      logGoalRun(g, "failed");
      loadGoals();

      if (opts.onDone) { opts.onDone("failed"); }
    }
  });
}

function workOnGoal(g) {
  // Read the per-run budget box on this goal card (if any). A positive number
  // is a per-run override; anything else sends null so the server falls back
  // to the goal's stored default, then to the global agent.max_iterations.
  var box = el.goals.querySelector('input[data-goal-budget="' + cssEscape(g.id) + '"]');
  var n = box ? parseInt(box.value, 10) : NaN;
  runGoal(g, { maxIterations: Number.isFinite(n) && n > 0 ? n : null });
}

/* Iterate: ask what specifics of the goal's implementation to refine, then
   reactivate the goal (if it is not already active) and start a run steered
   by that instruction. The current implementation stays in the repo; the new
   run is told to build on it and focus only on the named specifics, so an
   iteration is a narrower, directed pass rather than a fresh attempt from the
   goal's completion criterion alone. */
function iterateGoal(g) {
  uiPrompt(
    "What should the agent iterate on?",
    "",
    { placeholder: "e.g. the retry path, the board sync edge case, tighten the criterion…", maxlength: 8000, multiline: true, rows: 5, confirmLabel: "Iterate" }
  ).then(function (raw) {
    var msg = (raw || "").trim();

    if (!msg) { return; }

    // Re-read the goal from live state: the user may have taken another
    // action while the prompt was open, and its status decides reactivation.
    var cur = findGoal(goalState.val, g.id) || g;

    var act = function () {
      if ((cur.status || "active") === "active") { return Promise.resolve(cur); }

      return postGoal({ id: cur.id, status: "active" }, "Goal reactivated for iteration.")
        .then(function (d) {
          return findGoal(d.goals, cur.id) || cur;
        });
    };

    act().then(function (goal) {
      runGoal(goal, {
        task: "Iterate on the previous work already done toward this goal. The user wants the implementation refined in this specific way. Focus on this and this alone:\n\n" +
          msg + "\n\nKeep what already works; change only what this instruction targets, then land the improvement in the repository (branch, commit, push, open a pull request, and merge it).\n\nObjective: " +
          (goal.objective || "") + "\nDone when: " + (goal.completion_criterion || "")
      });
    });
  });
}

/* Runs a board card as a goal. If the card already mirrors a goal (its
   `goal` field, or an unlinked card whose title matches one), that goal is
   reused — clicking "Work as goal" twice must not mint a twin goal. Only a
   card with no goal at all creates one, and the mirror created by postGoal
   adopts this card by title, so the link is persisted without a second
   write. */
export function workCardAsGoal(c, opts) {
  if (!c || !c.id) { return; }

  opts = opts || {};
  var objective = (c.title || "").trim();

  if (!objective) {
    el.boardStatus.textContent = "That card has no title to turn into a goal.";

    return;
  }

  // A per-run iteration budget chosen on the card detail modal, same rule as
  // the Goals view's budget box: a positive number is a per-run override,
  // anything else sends null so the server falls back to the goal's stored
  // default, then to the global agent.max_iterations.
  var maxIterations = opts.maxIterations || null;
  var existingId = c.goal || bestGoalIdFor(objective);
  var existing = findGoal(goalState.val, existingId);

  if (existing) {
    if ((existing.status || "active") !== "active") {
      postGoal({ id: existing.id, status: "active" }, "Goal reactivated from the board.")
        .then(function (d) {
          if (!d) { return; }

          runGoal(findGoal(d.goals, existing.id) || existing, { maxIterations });
        });
    } else {
      runGoal(existing, { maxIterations });
    }

    return;
  }

  var criterion = (c.body || "").trim() ||
    "Complete the work described on the board card \"" + objective + "\".";

  postGoal({ objective, completion_criterion: criterion }, "Goal saved from the board; starting it now.")
    .then(function (d) {
      if (!d) { return; }

      // The card's objective is the newest goal carrying that text: matching
      // by it and taking the largest `updated` picks the one just created even
      // when an older goal already used the same wording.
      var created = null, createdUp = -1;
      var goals = d.goals || [];

      for (var i = 0; i < goals.length; i++) {
        if (goals[i].objective === objective && (goals[i].updated || 0) > createdUp) {
          created = goals[i];
          createdUp = goals[i].updated || 0;
        }
      }

      if (!created) { return; }

      runGoal(created, { maxIterations });
    });
}

export function postGoal(payload, status) {
  return fetch("/api/goals", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload)
  })
    .then(readJson)
    .then(function (d) {
      renderGoals(d.goals || []);
      el.goalsStatus.textContent = status;

      // A status change carries the mirror card along: done -> the done
      // column, review -> the review column, and a reactivation pulls the
      // card back out of done/review so the board stops claiming finished
      // work. Abandoning leaves the card where it lies.
      if (payload && payload.id && payload.status) {
        var changed = findGoal(d.goals, payload.id);

        if (changed) {
          if (payload.status === "done") {
            moveGoalCard(changed, "done");
          } else if (payload.status === "review") {
            moveGoalCard(changed, "review");
          } else if (payload.status === "archived" || payload.status === "abandoned") {
            moveGoalCard(changed, "archive");
          } else if (payload.status === "active") {
            var card = cardOfGoal(changed);

            if (card && (card.column === "done" || card.column === "review" || card.column === "archive")) {
              postBoard({ op: "move", id: card.id, column: "ready", goal_sync: false }, null);
            }
          }
        }
      }

      // A deleted goal's card stays (it is still work someone wrote down),
      // but stops claiming to mirror the goal.
      if (payload && payload.remove && payload.id) {
        var cards = boardCards();

        for (var ci = 0; ci < cards.length; ci++) {
          if (cards[ci].goal === payload.id) {
            postBoard({ op: "update", id: cards[ci].id, goal: "", goal_sync: false }, null);
            break;
          }
        }
      }

      // A goal created here (objective present, no id) is mirrored onto the
      // board: either an existing unlinked card with this title is adopted,
      // or a card is created in the column the goal's state asks for.
      if (payload && payload.objective && payload.id === undefined) {
        var created = null, createdUp = -1;
        var goals = d.goals || [];

        for (var i = 0; i < goals.length; i++) {
          if (goals[i].objective === payload.objective && (goals[i].updated || 0) > createdUp) {
            created = goals[i];
            createdUp = goals[i].updated || 0;
          }
        }

        if (created) { mirrorGoalsToBoard([created]); }
      }

      return d;
    })
    .catch(function (err) {
      el.goalsStatus.textContent = "Goal failed: " + err.message;

      return null;
    });
}

/* The id of the newest goal carrying `objective`, or null. */
function bestGoalIdFor(objective) {
  var goalId = null, best = -1;
  var goals = goalState.val || [];

  for (var i = 0; i < goals.length; i++) {
    if (goals[i].objective === objective && (goals[i].created || 0) > best) {
      goalId = goals[i].id;
      best = goals[i].created || 0;
    }
  }

  return goalId;
}

/* The board card mirroring the newest goal carrying `objective`, or null.
   The board's per-lane "+ Add a card" needs it: the card is created by the
   goal mirror, which files it wherever the goal's state says (usually Ready),
   and the lane the user clicked is applied afterwards. */
export function mirrorCardForObjective(objective) {
  var gid = bestGoalIdFor(objective);

  if (!gid) { return null; }

  var goals = goalState.val || [];

  for (var i = 0; i < goals.length; i++) {
    if (goals[i].id === gid) { return cardOfGoal(goals[i]); }
  }

  return null;
}

/* The goal a board card mirrors, or null: the card's own `goal` field, with a
   title match for cards that predate it. Used by board.js's board->goal sync
   when a card is moved, which already holds the card it just moved. Takes the
   card rather than a card id so the lookup does not read the board's card list
   through the goals->board seam above: the caller that owns the card is also
   the one that owns `board.cards`, and resolving an id to the card here would
   make board.js's synchronous move handler depend on that seam being bound. */
export function goalIdForCard(card) {
  if (!card) { return null; }

  if (card.goal) { return card.goal; }

  return bestGoalIdFor(card.title);
}

/* The board's "Re-sync from goals" action: enforce every goal's pinned
   column, and additionally park the mirror of an idle active goal back in
   ready when its card still claims doing/review/done. Idempotent: a card
   already where its goal wants it is left alone, and the moves are posted
   with goal_sync off so nothing bounces back. Returns how many cards moved. */
export function syncCardsFromGoals() {
  var moved = 0;
  (goalState.val || []).forEach(function (g) {
    if (!g || !g.id) { return; }

    var card = cardOfGoal(g);

    if (!card) { return; }

    var target = goalPinnedColumn(g, isGoalRunning(g.id));

    if (!target && (g.status || "active") === "active" &&
        (card.column === "doing" || card.column === "review" || card.column === "done" || card.column === "archive")) {
      target = "ready";
    }

    if (target && card.column !== target) {
      postBoard({ op: "move", id: card.id, column: target, goal_sync: false }, null);
      moved += 1;
    }
  });

  return moved;
}

/* Wires the view to the DOM and the app: `deps.el` is app.js's element map,
   `deps.showView` switches views, `deps.getSessionId` reads the conversation
   the chat composer is on (a goal run joins that session), `deps.switchSession`
   opens a conversation by id (used to jump into a remote run's transcript).
   `deps.board` is the board module (see the seam above). app.js binds the
   board first, so the board module is loaded by the time this runs. */
export function bindGoals(deps) {
  el = deps.el;
  _showView = deps.showView;
  _getSessionId = deps.getSessionId;
  _switchSession = deps.switchSession;
  _board = deps.board;

  bind(el.goals, goalState, function (goals) {
    if (!goals.length) {
      return UI.empty("No goals set. Add one above, or run `clanker goal \"<intent>\"`.");
    }

    return goals.map(goalCard);
  });

  el.goalForm.addEventListener("submit", function (e) {
    e.preventDefault();
    var objective = el.goalObjective.value.trim();
    // The criterion field is gone in the one-input form; it is optional and
    // drafted by the goal loop's first turn (PRD 0035 Goal 5).
    var criterion = el.goalCriterion ? el.goalCriterion.value.trim() : "";

    // A box of spaces satisfies `required`, so a bare return here left the
    // button looking broken: the press did nothing and said nothing.
    if (!requireText(el.goalObjective, "Write the goal you want worked on.")) { return; }

    var budgetRaw = el.goalMaxIterations.value.trim();
    var budget = budgetRaw ? parseInt(budgetRaw, 10) : 0;
    var payload = { objective, completion_criterion: criterion };

    if (Number.isFinite(budget) && budget > 0) { payload.max_iterations = budget; }

    /* Sent only when ticked. Leaving the key out records nothing, which is what
       an untouched checkbox means and what keeps goals made here identical to
       every goal made before this control existed. The server turns the boolean
       into the stored string. */
    if (el.goalWorktree && el.goalWorktree.checked) { payload.worktree = true; }

    el.goalAdd.disabled = true;
    postGoal(payload, "Goal saved. It has not started.").then(function (d) {
      el.goalAdd.disabled = false;

      // A refused goal keeps what was typed: the criterion is the field most
      // likely to be refused, and retyping the objective to fix it is a tax.
      if (!d) { return; }

      el.goalObjective.value = "";

      if (el.goalCriterion) { el.goalCriterion.value = ""; }

      el.goalMaxIterations.value = "";

      if (el.goalWorktree) { el.goalWorktree.checked = !!window.clankerWorktreeDefault; }

      el.goalsStatus.textContent = "Goal saved in Backlog. Start it when ready.";
    });
  });
}
