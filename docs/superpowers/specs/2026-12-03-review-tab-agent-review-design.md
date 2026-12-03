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
reviewed, the meta line reads "reviewed a1b2c3d · now e4f5a6b" (or "base
moved" when only the comparison base did) and Review again becomes the
banner's primary button. Working tree targets compare a hash of their diff
text (it works over SSH, where `workingTreeSnapshot` doesn't). Ranges,
branches and requests compare both resolved endpoints as "<head>@<base>", so
a base that moves under an unchanged head also counts. The tab checks when
it loads and, for working tree targets, when the worktree's
`RightPaneState.changesGeneration` moves: a review tab does not reload its
own diff on edits.

### Review again

Review again starts a new round in the same session. The prompt carries:

- the reviewer's findings still active in this session, with every reply
  (`CodeReviewEarlierFinding.replies`), so the reviewer resolves the ones now
  fixed through `resolved`, as Ship's rounds do. Unlike Ship, which files
  each round in a new session and asks for still-open findings again, a tab
  asks the reviewer to leave them out: they are still open in this session,
  and reporting them again would file duplicates;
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
- `reviewerSessionID`, the running round's reviewer. A tab review has no
  next push to wait for, so the reviewer session and its scratch checkout end
  with each round; Review again starts a fresh one;
- `createdAt` and `updatedAt`.

Records persist in `Paths.tabReviewsFile` (`tab-reviews.json`), decoded per
record like `ShipReviewsFile`, so one record a newer build wrote does not
discard the rest. A record whose review session no longer exists is dropped
on load.

Operations are `review(_:worktreeID:fallbackAgentID:)`, `cancel(_:)`,
`setReviewer(_:for:worktreeID:)` and `currentRevision(of:)`. Each run and
cancel bumps a generation; a round's result counts only while its record
keeps the generation it started with, as in `ShipReviewer`.

Only the app calls the lifecycle `start()`, which marks interrupted runs
stopped and drops records whose review session is gone. A headless host
shares the profile but never starts it, so it never rewrites the file.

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

Each row reproduces what the tab's loader shows, from the same git
primitives, so a run survives the tab closing.

| Target | Diff | Revision | Comment file namespace | Code the reviewer reads |
|---|---|---|---|---|
| commit, tracked commit | `resolvedRangeTrees(base: "<sha>^", head: sha)`, then `diff -M -C` (a root commit diffs against the empty tree) | sha | `commit` | scratch checkout at sha |
| commit range | `resolvedRangeTrees(base, head)`, two-dot | head | `range` | scratch checkout at head |
| branch | `resolvedRangeTrees(base, head, threeDot: true)` | head and merge base | `range` | scratch checkout at head, even when head is the worktree's HEAD: uncommitted edits aren't in the diff |
| branch with local changes, since snapshot | left tree vs `workingTreeSnapshot`, as the loader does | snapshot tree | `range` | working tree (below) |
| draft pull request | `reviewRequestDraftContext(baseRef:).diff`, the text the tab splits, after checking HEAD is still the tab's branch and SHA | its `headSHA` and merge base | `draft-review-request` | scratch checkout at its `headSHA` |
| pull or merge request | the provider's `reviewDiff`, the text the tab shows | `ReviewRequest.headSHA` | `github-pr` / `gitlab-mr` | scratch checkout at the head, fetched as below |
| local changes: unstaged | `git diff -M -C`, plus `diff --no-index /dev/null <f>` per untracked file (first 200) | hash of the diff text | `unstaged` | working tree |
| local changes: staged, draft commit | `git diff -M -C --cached <HEAD or empty tree>` | hash of the diff text | `staged` | the index (below) |
| local changes: all | two sections: the staged diff, and the unstaged diff plus untracked files | hash of both diff texts | the section the finding is in | working tree |

Draft comments land inline only when their `fileID` namespace and path match
a loaded file exactly; otherwise the rail lists them without an anchor. Local
changes "all" keeps staged and unstaged apart, as the tab does: a path can
change in both, and a staged change the working tree undid still needs
review. The prompt shows each section under its name, the reviewer names a
finding's section, and the finding files under that section's namespace.

"The index" means a scratch checkout of `git commit-tree $(git write-tree)`
for every agent on a local worktree, so a reviewer reads staged content even
when the working tree has moved past it; on SSH an enforced agent reads the
worktree with the prompt's note that files may differ, and any other agent
is refused.

"Working tree" means: an agent whose read-only mode Alas enforces runs in the
worktree; on a local worktree any other agent runs in a scratch checkout of
`git commit-tree $(workingTreeSnapshot) -p HEAD`, so it sees uncommitted and
untracked files without touching the worktree; on SSH any other agent is
refused, as in Ship.

A request head is fetched without a ref:
`git fetch --no-tags --no-write-fetch-head --no-recurse-submodules --refmap= -- origin refs/pull/<n>/head`
(`refs/merge-requests/<n>/head` on GitLab). The object stays until the
scratch checkout uses it. A failed fetch stops the run with "couldn't fetch
<request>: <detail>"; a request whose head SHA the provider doesn't report
stops with "the provider didn't report the head commit".

On SSH, a scratch checkout isn't possible. A target whose code is a commit
the worktree isn't at runs enforced agents in the worktree, and the prompt
says the files there may differ from the reviewed revision.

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

### Reviewer session parent

A tab review passes `review-tab:<reviewSessionID>` as
`ACPReviewTurnRequest.parentSessionID`. No ACP session has that id. The
reviewer is still an ephemeral session, so everything that already holds for
Ship's reviewers holds for it: read-only restriction, hidden from history and
mentions, a manual title, deletion by `discardReviewSession`, and the
startup purge of leftover ephemeral rows. No schema change is needed. Open
reviewer session opens it like any other session.

### Filing

The per-session half of `fileShipReviewRound` becomes a shared helper:

- save each finding as an active draft comment authored by the reviewer,
  with the file namespace of the target;
- resolve the earlier agent findings named in `resolved`. Ship also resolves
  every earlier agent finding on a clean result; a tab does not, because it
  asks the reviewer to leave still-open findings out, so a clean result says
  nothing about them. The user's own comments are never resolved by a
  reviewer. Ship's round sessions hold only the reviewer's comments and
  replies, so its behavior is unchanged;
- store the verdict.

Ship marks its round session reviewed, as today. A tab review only sets the
verdict and leaves the session's status alone: `findActive` skips reviewed
sessions, so marking it would make reopening "Review local changes" start a
new session instead of returning to this one.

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
- `.sameAsSession` in a tab resolves to a fallback agent the app passes when
  a run starts: the agent of the worktree's newest non-archived ACP session,
  else `defaultAgentID(projectId:worktreeRoot:)`. The record keeps it, and
  Retry after a stop (`ReviewTabReviewer.retry`) reuses it; Review again
  resolves it afresh.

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

- `CodeReviewSubject` resolution against a real repository, for the git
  kinds: the diff's files equal what the loader's git primitive lists
  (`rangeChangedFiles`, or the status for local changes, untracked files
  included), and the namespace per path.
- `CodeReviewPromptBuilder`: the subject line, the review-purpose verdict
  wording, the dismissed findings section and the SSH note. Ship's existing
  prompt tests keep their expected text.
- `ReviewTabReviewer`: a result from a superseded generation is ignored;
  cancel discards the reviewer; a run interrupted by quitting starts as
  stopped; a second round carries active and dismissed agent findings; a
  record whose session is gone is dropped at start.
- Filing into an existing session resolves the named agent findings, leaves
  the user's comments alone, and keeps the session's status.
- Scratch checkouts: a ship key and a tab key get different directories, and
  pruning with both kept keeps both.
- The banner meta line, the status line and the publish decision default as
  plain functions.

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
