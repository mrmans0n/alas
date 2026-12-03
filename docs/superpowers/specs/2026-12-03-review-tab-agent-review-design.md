# Agent review from a review tab

## Why

A review tab shows a diff, collects draft comments, and hands them off with
Copy prompt, Send to agent or Publish review. Nothing in the tab asks an agent
to review the change. The only agent review Alas runs on its own is Ship's
review before push, and that one only runs on a branch an Alas session is
about to push.

Review before push already does most of the work a tab needs. It resolves a
reviewer from settings, builds a prompt from the global prompt and the
repository's review instructions, runs a read-only reviewer session, parses
its JSON result and files the findings as agent comments with a verdict. This
design lets a review tab start the same kind of review on whatever it shows,
using the same reviewer settings, and keeps Ship's behavior unchanged.

## Goals

- A review tab runs an agent review of its target with one click, on every
  target kind a local worktree's review tab can show.
- The reviewer, model and instructions come from the same settings Ship uses:
  a per-tab override, then the project, then Settings. The prompt layers are
  the global prompt, `.alas/code-review.md`, the project's instructions and
  the local instructions file.
- Findings land in the tab's own draft as agent comments, next to the user's,
  and go out through the existing Copy prompt, Send to agent and Publish
  review.
- Review again runs a new round that knows what the earlier round found,
  what the user replied, and which findings the user dismissed.
- A review keeps running when its tab closes. Reopening the tab shows the
  result.
- Ship's prompts, rounds, filing and UI keep working as they do today.

## Out of scope

- Review until clean, the loop that sends findings to a session and reviews
  again after its turn. The design leaves room for it; see "Later: review
  until clean".
- A per-run focus note in the prompt.
- Review tabs of a paired Mac's worktree (`ReviewSessionLoader.peer`).
- Feeding the user's own draft comments to the reviewer.
- A round cap. A tab review runs once per click.

## Chosen approach

Three directions were compared:

- **A.** A header button runs a one-shot review. Findings go into the same
  draft as the user's comments, labeled by author.
- **B.** A reviewer panel in the rail. Findings stay suggestions until the
  user keeps or dismisses each one.
- **C.** A loop like Ship's, which sends findings to a session and reviews
  again until clean.

A is built now. C comes later as an option for targets the worktree owns. B
was rejected: a click per finding costs more than the protection it gives,
and the publish confirmation already shows what goes out under the user's
name.

## UX

### Trigger

The review tab header gets a split button next to the provider label:
"Review with Codex · gpt-5.2". The main part starts a review. The chevron
opens `AgentModelPicker` with `picksReviewer: true` and `allowsSameAsSession:
true`. Its inherit label names where the default comes from: "Project
default: Codex · gpt-5.2" or "Settings default: Claude Code".

Picking a reviewer stores a per-tab override. Clearing it falls back to the
project's reviewer, then Settings'.

`.sameAsSession` is Settings' default, but a review tab has no session. In a
tab it resolves to the agent of the worktree's most recently active ACP
session, else the app's default agent. The picker's inherit label names the
agent it resolved to.

The button shows on local worktrees for every target kind: local changes
(all, unstaged, staged), draft commit, commit, tracked commit, commit range,
branch, branch with local changes, since snapshot, pull or merge request, and
draft pull request. On an SSH worktree it shows with the same limit Ship has:
only an agent whose read-only mode Alas enforces can run there, and any other
choice fails with "<Agent> can't review an SSH worktree; pick Claude Code or
Codex".

### While it runs

The button turns into Stop. A status line under the header uses
`ShipReviewLineView`'s running tone: "Codex is reviewing 12 files…", with
Open session and Stop links.

The run belongs to the core reviewer, not to the view. Closing the tab does
not stop it, and only one run per review session exists at a time.

### Result

Each finding becomes a draft comment in the tab's session, authored
`.agent(name: "Codex · gpt-5.2")`. The rail already shows a comment's author,
and inline anchors work as they do for Ship's findings.

The verdict goes into `ReviewSessionRecord.verdict`, the field `review_finish`
writes, so `ReviewVerdictBanner` shows it. The banner reads:

- the verdict chip, the reviewer label, and "reviewed a1b2c3d · round 2 ·
  2m ago", with no "of N" because a tab review has no cap;
- the summary;
- Review again, and Open reviewer session while that session is live.

### Stale results

When the tab's current revision differs from the one the latest round
reviewed, the meta line reads "reviewed a1b2c3d · now e4f5a6b" and Review
again becomes the banner's primary button. Local changes compare working tree
snapshot hashes; every other target compares head SHAs.

### Review again

Review again starts a new round in the same session. The prompt carries:

- the reviewer's findings still active in this session, with every reply
  (`CodeReviewEarlierFinding.replies`), so the reviewer resolves the ones now
  fixed through `resolved`, as Ship's rounds do;
- the reviewer's findings the user dismissed, under "Dismissed findings",
  with an instruction not to raise them again.

### Failure

A failed run puts the status line in the stopped tone with the reason and a
Retry link: "Review didn't finish: Codex can't run read-only". The reasons
reuse `shipReviewFailureReason`'s wording without "Nothing was pushed".

A run interrupted by quitting Alas comes back stopped: "Alas quit during the
review", with Retry. It does not restart on its own.

### Hand-off

Copy prompt and Send to agent include agent findings like any other active
draft comment.

For a pull or merge request, the publish confirmation pre-selects the
decision from the agent's verdict when the provider allows it
(`approve` → Approve, `request_changes` → Request changes, `comment` →
Comment). It also counts comments by author, "3 from Codex · 1 from you",
because all of them post under the user's account.

## Engine

### `ReviewTabReviewer`

A new `@MainActor @Observable` type in `AlasIntegrations`, shaped like
`ShipReviewer`, with one `ReviewTabReviewRecord` per `ReviewSessionID`:

- `reviewer: ReviewerChoice?`, the per-tab override;
- `phase`: `idle`, `reviewing(revision:startedAt:)` or `stopped(reason)`;
- `rounds`: number, revision, verdict, reviewer label, `reviewedAt`;
- `reviewerSessionID`, reused by the next round while it is live and idle;
- `createdAt` and `updatedAt`.

Records persist in `Paths.tabReviewsFile` (`tab-reviews.json`), decoded per
record like `ShipReviewsFile`, so one record a newer build wrote does not
discard the rest. A record whose review session no longer exists is dropped
on load.

Operations are `start(sessionID)`, `stop(sessionID)`,
`setReviewer(_:for:)` and `isStale(sessionID, currentRevision:)`. Each start
and stop bumps a generation; a round's result counts only while its record
keeps the generation it started with, as in `ShipReviewer`.

`effects` are installed by `AlasCoreContext`, as for `ShipReviewer`. The
reviewer override lives in this record so `ReviewSessionRecord` does not
change.

The phase enum and round history are shaped to take review until clean
later without a migration: a later `awaitingFix` case and an optional fix
session are additions.

### `CodeReviewSubject`

What the reviewer reads for a target: the unified diff, the revision used
for staleness, the description line in the prompt, and where the code lives.
Resolution is pure logic over the target payload plus git reads.

| Target | Diff | Revision | Where the reviewer runs |
|---|---|---|---|
| commit, tracked commit | `sha^..sha` (root commit: against the empty tree) | sha | scratch checkout at sha |
| commit range | `base..head` | head | scratch checkout at head |
| branch, draft pull request | `merge-base(base, head)..head` | head | the worktree when head is its HEAD, else a scratch checkout at head |
| pull or merge request | fetch the request's head ref, then `merge-base(base, head)..head` | request head SHA | always a scratch checkout at head |
| local changes: unstaged | `git diff` | working tree snapshot hash | see below |
| local changes: staged, draft commit | `git diff --cached` | index tree hash | see below |
| local changes: all | `HEAD` vs `workingTreeSnapshot` tree | snapshot hash | see below |
| branch with local changes | branch base tree vs snapshot tree | snapshot hash | see below |
| since snapshot | snapshot tree vs current snapshot tree | current snapshot hash | see below |

For working tree targets, an agent whose read-only mode Alas enforces runs
in the worktree. Any other agent runs in a scratch checkout of a commit made
with `git commit-tree` from the snapshot tree, so it sees uncommitted and
untracked files without touching the worktree.

The diff comes from git, not from the tab, so a run survives the tab
closing. Each row must match what `ReviewSessionLoader.production` shows for
that target. Tests pin that for every target kind.

Fetching a request's head uses the provider's ref: `refs/pull/<n>/head` on
GitHub, `refs/merge-requests/<n>/head` on GitLab. A failed fetch stops the
run with "couldn't fetch <request>: <detail>".

### Prompt

`CodeReviewPromptBuilder` takes the subject's description line in place of
the hard-coded "Branch X → base, head, round r of N". Ship passes the line it
uses today. The verdict guidance stops saying "before pushing" for tab
reviews; Ship keeps its wording.

A new optional section lists dismissed findings:

```
## Dismissed findings

The author dismissed these. Don't report them again.
- src/Foo.swift:42 <body>
```

### Shared reviewer turn

The body of `AlasCoreContext.runShipReviewer` (choose worktree or scratch
checkout, call `runReviewTurn`, map failures to reasons) moves into one
helper both reviewers call. `ReviewScratchCheckouts` is keyed by a
`ReviewCheckoutKey` with `ship(ShipReviewID)` and `tab(ReviewSessionID)`
cases instead of `ShipReviewID`. Pruning keeps the live keys of both
reviewers.

### Parentless reviewer sessions

`ACPReviewTurnRequest.parentSessionID` becomes optional. A tab review passes
nil and its reviewer is a top-level unattended session titled "Review".

`discardReviewSession` today recognizes a reviewer after a restart only by
the persisted row's `ephemeralParentId`. A parentless reviewer would never
match and would outlive every cleanup. The session row therefore persists an
`unattendedReview` flag, and `discardReviewSession` checks it. Open reviewer
session opens the session like any other.

### Filing

The per-session half of `fileShipReviewRound` becomes a shared helper:

- save each finding as an active draft comment authored by the reviewer;
- resolve the earlier findings named in `resolved`, and on a clean result
  every earlier finding still active;
- store the verdict and mark the session reviewed.

Ship keeps opening a new review session per round on its pinned
`base...head` target. A tab review always files into its own session. Its
earlier findings are that session's active agent comments; its dismissed
findings are that session's agent comments in the dismissed state.

### App

- `AppState+TabReview`: start, stop, retry, set reviewer, open reviewer
  session.
- The header split button and the status line in `ReviewSessionTabView`.
- `ReviewVerdictBanner` takes a review context that does not need a ship
  record: Review again, stale meta, open reviewer. Ship's context keeps Ship
  anyway and its round cap.
- `ProviderReviewPublishConfirmationView` pre-selects the decision from the
  verdict and shows counts by author.
- An `ownerAgentID` for `.sameAsSession` resolution in tabs: the agent of
  the worktree's newest ACP session, else the default agent.

## Error handling

| Situation | Status line |
|---|---|
| Reviewer agent not installed or not ACP capable | "Review didn't finish: Codex isn't available" |
| Instructions file unreadable | "Couldn't read .alas/code-review.md: <detail>" |
| Agent can't enter read-only mode | "Review didn't finish: Codex can't run read-only" |
| Timeout | "Review didn't finish: the review ran past N minutes" |
| No parseable result | "Review didn't finish: the reviewer returned no result" |
| Request head fetch failed | "Review didn't finish: couldn't fetch #2921: <detail>" |
| Filing failed | "Review didn't finish: couldn't file the findings: <detail>" |
| Alas quit mid-run | "Alas quit during the review" |

Every row offers Retry. A result for a revision that is no longer current is
still filed, and the banner shows it as stale.

## Testing

Following the repository's testing policy:

- `CodeReviewSubject` resolution for each target kind, including that its
  git range matches the loader's (`@Test(arguments:)` over the kinds).
- `CodeReviewPromptBuilder`: the subject line and the dismissed findings
  section. Ship's existing prompt tests stay as they are.
- `ReviewTabReviewer`: a result from a superseded generation is ignored;
  stop cancels; a run interrupted by quitting loads as stopped; a second
  round carries active and dismissed findings; a record whose session is
  gone is dropped on load.
- A parentless reviewer session is discarded after a restart.
- Filing into an existing session resolves the named findings and leaves the
  user's comments alone.

No view tests.

## Later: review until clean

Offered only on targets that follow the worktree, where a fix changes what
the tab shows: local changes, draft commit, branch with local changes, since
snapshot and draft pull request.

- The header chevron menu gets a `ShepherdSwitchRow`, "Review until clean ·
  up to 3 rounds", with a "Fix with [session]" picker over the sessions
  `ReviewFeedbackAgentSender` offers.
- The loop part of `ShipReviewPolicy` (round cap, no progress, send findings
  or stop) moves into a `ReviewLoopPolicy` both reviewers use. Ship keeps its
  push gating on top.
- `ReviewTabReviewRecord` gains `awaitingFix` and a loop state with the fix
  session, the round cap and rounds spent. Findings go out through the
  existing `deliverFindings` path, and the next round starts when the fix
  session's turn ends, through the same `ownerTurnCompleted` hook Ship uses.
- Status lines reuse Ship's stop messages without "Nothing was pushed".
