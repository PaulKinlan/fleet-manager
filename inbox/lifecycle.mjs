// lifecycle.mjs — ONE definition of where a bead is in the fleet's flow, used by /status, the watchdog,
// the fleet dashboard and every VM UI (Paul 2026-10-08: "ready" meant "open", not "ready to merge").
// beads' own status (open/in_progress/blocked/deferred/closed) + labels -> one stage:
//   backlog   open, nobody working on it (bd calls this "ready" when unblocked)
//   blocked   blocked/deferred, or waiting on a dependency
//   working   in progress (a lane or person has it)
//   review    done by the author, waiting for an independent review (label in_review/in-review/review)
//   to_land   finished + reviewed, waiting for the merger (label merge-queue)
//   parked    deliberately held (no-auto, parked, merge-blocked, waiting, needs-operator)
//   landed    closed with label merged
//   closed    closed otherwise (done without code, won't do, duplicate)
export const STAGES = [
  ["backlog", "Backlog", "Open and not started. Not finished work."],
  ["working", "Working", "In progress: a lane or person is on it."],
  ["review", "In review", "Author says done; waiting for an independent review."],
  ["to_land", "Ready to land", "Reviewed; waiting for the merger to put it on main."],
  ["blocked", "Blocked", "Blocked, deferred, or waiting on another bead."],
  ["parked", "Parked", "Deliberately held for a decision (no-auto, parked, needs Paul)."],
  ["landed", "Landed", "Closed and merged to main."],
  ["closed", "Closed", "Closed without landing code (done, won't do, duplicate)."],
];
const has = (i, re) => (i.labels || []).some((l) => re.test(l));
export function stage(i) {
  if (i.status === "closed" || i.status === "tombstone") return has(i, /^merged$/) ? "landed" : "closed";
  if (has(i, /^(no-auto|parked|merge-blocked|waiting|needs-[a-z0-9_-]+|[a-z0-9_-]+-decision)$/)) return "parked";
  if (has(i, /^merge-queue$/) || (has(i, /^cleared:/) && has(i, /^reviewed$/))) return "to_land";
  if (has(i, /^(in_review|in-review|review|needs-review)$/) && !has(i, /^(cleared:.*|reviewed)$/)) return "review";
  if (i.status === "blocked" || i.status === "deferred" || (i.dependency_count && i.status === "open" && i.blocked)) return "blocked";
  if (i.status === "in_progress" || i.status === "hooked") return "working";
  return "backlog";
}
// coordination beads (merge slot, fleet board, branch triage) are not work items
export const isCoordination = (i) => /merge-slot$/.test(i.id) || has(i, /^(fleet-board|branch-triage|gt:slot|review-sweep|review-weekly|architecture-pass)$/);

// One-line behavioural subtitles for the boards (Paul's design reference, 2026-10-09: "Decisions from
// any level. Oldest first." / "Proven, or dropped by you. Newest first."). They state the SORT and the
// ACCEPTANCE CRITERION, because a column whose rule is implicit gets misread.
export const STAGE_SUB = {
  backlog: "Open, not started.",
  working: "A lane is on it.",
  review: "Done; needs a second model family.",
  to_land: "Reviewed; the merger gates it.",
  blocked: "A dependency, or deferred.",
  parked: "Held; a human decides.",
  landed: "Merged to main.",
  closed: "Closed without landing code.",
};
export const EMPTY_FOR = {
  backlog: "Nothing waiting to start.",
  working: "Nothing running.",
  review: "Nothing waiting for review.",
  to_land: "Nothing waiting to land.",
  blocked: "Nothing blocked.",
  parked: "Nothing parked.",
  landed: "Nothing landed yet.",
  closed: "Nothing closed.",
};
