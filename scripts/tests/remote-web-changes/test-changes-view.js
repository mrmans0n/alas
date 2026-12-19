const assert = require("node:assert/strict");

require("../../../Alas/Resources/RemoteWeb/hub-registry.js");
require("../../../Alas/Resources/RemoteWeb/changes-view.js");

const view = globalThis.RemoteChangesView;

{
  const sorted = view.sortFiles([
    { path: "src/b.txt" },
    { path: "a.txt" },
    { path: "src/a.txt" }
  ]);
  assert.deepEqual(sorted.map((f) => f.path), ["a.txt", "src/a.txt", "src/b.txt"]);
}

{
  assert.deepEqual(view.splitPath("a.txt"), { dir: "", name: "a.txt" });
  assert.deepEqual(view.splitPath("src/app/main.swift"), { dir: "src/app/", name: "main.swift" });
}

{
  // Removing directory rows or leaving full paths on file rows would make
  // filenames hard to find again on a narrow Changes tab.
  const rows = view.fileRows([
    { path: "README.md" },
    { path: "Alas/Resources/RemoteWeb/app.js" },
    { path: "Alas/Resources/RemoteWeb/index.html" },
    { path: "Alas/Sources/ACP/Session/ACPSession.swift" }
  ]);
  assert.deepEqual(rows.map((row) => ({ type: row.type, path: row.path, dir: row.dir, name: row.name })), [
    { type: "file", path: "README.md", dir: "", name: "README.md" },
    { type: "directory", path: undefined, dir: "Alas/Resources/RemoteWeb", name: undefined },
    { type: "file", path: "Alas/Resources/RemoteWeb/app.js", dir: "Alas/Resources/RemoteWeb/", name: "app.js" },
    { type: "file", path: "Alas/Resources/RemoteWeb/index.html", dir: "Alas/Resources/RemoteWeb/", name: "index.html" },
    { type: "directory", path: undefined, dir: "Alas/Sources/ACP/Session", name: undefined },
    { type: "file", path: "Alas/Sources/ACP/Session/ACPSession.swift", dir: "Alas/Sources/ACP/Session/", name: "ACPSession.swift" }
  ]);
}

{
  // Sorting only by full path would split src's direct children around
  // src/sub, emitting the src heading twice.
  const rows = view.fileRows([
    { path: "src/z.swift" },
    { path: "src/sub/b.swift" },
    { path: "src/a.swift" }
  ]);
  assert.deepEqual(rows.map((row) => row.type === "directory" ? row.dir : row.path), [
    "src",
    "src/a.swift",
    "src/z.swift",
    "src/sub",
    "src/sub/b.swift"
  ]);
}

{
  const summary = view.formatSummary({
    comparisonRef: "origin/main",
    files: [
      { path: "a.txt", add: 12, del: 3 },
      { path: "b.txt", add: 2, del: 0 }
    ],
    truncated: false
  });
  assert.equal(summary, "vs origin/main · 2 files · +14 −3");
}

{
  const summary = view.formatSummary({ comparisonRef: null, files: [{ path: "a.txt", add: 1, del: 0 }], truncated: false });
  assert.equal(summary, "1 file · +1 −0");
}

{
  const summary = view.formatSummary({
    comparisonRef: null,
    files: [{ path: "mixed.txt", add: 2, del: 0 }],
    staged: [{ path: "mixed.txt", add: 1, del: 0 }],
    unstaged: [{ path: "mixed.txt", add: 1, del: 0 }]
  });
  assert.equal(summary, "1 file · +2 −0");
}

{
  // The branch against its upstream: only the counts that aren't zero, or that it's in step.
  const base = { comparisonRef: null, files: [{ path: "a.txt", add: 1, del: 0 }] };
  const upstream = (ahead, behind) => view.formatSummary({ ...base, upstream: { ref: "origin/main", ahead, behind } });
  assert.equal(upstream(2, 1), "1 file · +1 −0 · ↑2 ↓1 origin/main");
  assert.equal(upstream(0, 3), "1 file · +1 −0 · ↓3 origin/main");
  assert.equal(upstream(0, 0), "1 file · +1 −0 · up to date with origin/main");
  assert.equal(view.formatSummary({ ...base, upstream: null }), "1 file · +1 −0");
}

{
  assert.equal(view.formatFileCounts({ add: 12, del: 3 }), "+12 −3");
}

{
  const sections = view.changeSections({
    files: [{ path: "committed.swift", add: 8, del: 2 }],
    staged: [{ path: "staged.swift", add: 3, del: 1 }],
    unstaged: [{ path: "unstaged.swift", add: 2, del: 0 }],
    commits: [{ shortSha: "abc1234", subject: "Add remote changes", author: "Nacho", add: 8, del: 2 }]
  });
  assert.deepEqual(sections.map((section) => section.title), ["Branch changes", "Working tree", "Staged", "Unstaged", "Commits"]);
  assert.equal(sections[0].files[0].path, "committed.swift");
  assert.equal(sections[2].stage, "staged");
  assert.equal(sections[2].files[0].path, "staged.swift");
  assert.equal(sections[4].commits[0].shortSha, "abc1234");
}

{
  const sections = view.changeSections({
    files: [{ path: "base-relative.swift", add: 1, del: 1 }],
    staged: [],
    unstaged: [],
    commits: []
  });
  assert.deepEqual(sections.map((section) => section.title), ["Branch changes"]);
  assert.equal(sections[0].files[0].path, "base-relative.swift");
}

{
  const rows = view.diffRows([
    {
      header: "@@ -1,2 +1,3 @@",
      oldStart: 1,
      newStart: 1,
      lines: [
        { kind: "context", text: "import Foundation", oldNumber: 1, newNumber: 1 },
        { kind: "add", text: "import Testing", oldNumber: null, newNumber: 2 }
      ]
    }
  ]);
  assert.equal(rows.length, 3);
  assert.equal(rows[0].type, "hunk");
  assert.equal(rows[0].text, "@@ -1,2 +1,3 @@");
  assert.equal(rows[1].type, "line");
  assert.equal(rows[1].kind, "context");
  assert.equal(rows[2].kind, "add");
  assert.equal(rows[2].newNumber, 2);
}

{
  assert.equal(view.truncationNotice(false, "diff"), "");
  assert.equal(view.truncationNotice(true, "diff"), "Diff truncated — open this file on the desktop to see the rest.");
  assert.equal(view.truncationNotice(true, "files"), "File list truncated — too many changed files to show.");
  assert.equal(view.truncationNotice(true, "lines"), "File truncated — too many lines to show.");
  assert.equal(view.truncationNotice(false, "lines"), "");
  assert.equal(view.truncationNotice(true, "directory"), "Directory truncated — too many entries to show.");
  assert.equal(view.truncationNotice(false, "directory"), "");
}

{
  // `noTrailingNewline` must round-trip through `diffRows` so a diff that
  // only adds/removes a trailing newline doesn't render as two
  // identical-looking lines with no visual distinction.
  const rows = view.diffRows([
    {
      header: "@@ -1,1 +1,1 @@",
      oldStart: 1,
      newStart: 1,
      lines: [
        { kind: "delete", text: "old", oldNumber: 1, newNumber: null, noTrailingNewline: true },
        { kind: "add", text: "new", oldNumber: null, newNumber: 1 }
      ]
    }
  ]);
  assert.equal(rows[1].noTrailingNewline, true);
  assert.equal(rows[2].noTrailingNewline, false);
}

{
  // No hunks and no note: a genuinely empty diff (shouldn't normally
  // happen, but must not crash or show a stray empty banner).
  assert.equal(view.metadataOnlyNotice([], null), "");
  assert.equal(view.metadataOnlyNotice([], undefined), "");

  // No hunks, note present: a pure rename/copy/mode change — the note IS
  // the payload.
  assert.equal(
    view.metadataOnlyNotice([], "Renamed from old.txt to new.txt — no content changes."),
    "Renamed from old.txt to new.txt — no content changes."
  );

  // Hunks present alongside a note: real content changes take priority —
  // the note would just be noise over an actual diff.
  const hunks = [{ header: "@@ -1,1 +1,1 @@", oldStart: 1, newStart: 1, lines: [] }];
  assert.equal(view.metadataOnlyNotice(hunks, "should not surface"), "");
}

{
  // A tool call's content that is exactly its patches' hunks gets one path
  // line per file; anything else is shown as sent.
  const diffs = [
    { path: "/w/a.txt", patch: "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+b\n" },
    { path: "/w/b.txt", patch: "--- a/b.txt\n+++ b/b.txt\n@@ -1 +1 @@\r\n-x\r\n+y\r\n" },
    { path: "/w/c.txt", patch: null }
  ];
  const content = "@@ -1 +1 @@\n-a\n+b\n@@ -1 +1 @@\r\n-x\r\n+y\r\nChange unavailable: /w/c.txt";
  assert.equal(
    view.toolDiffText(content, diffs),
    "--- /w/a.txt\n@@ -1 +1 @@\n-a\n+b\n\n--- /w/b.txt\n@@ -1 +1 @@\r\n-x\r\n+y\r\n\n--- /w/c.txt\nChange unavailable: /w/c.txt"
  );
  assert.equal(view.toolDiffText(content + "\nApplied.", diffs), content + "\nApplied.");
  assert.equal(view.toolDiffText("plain output", []), "plain output");
  assert.equal(view.toolDiffText("plain output", undefined), "plain output");
  assert.equal(view.toolDiffText(undefined, diffs), undefined);
}

// --- Draft review comments ---------------------------------------------------

// Old 10–12 → new 10–12: line 11 "b" became "B", with context around it.
const reviewHunks = [{ header: "@@ -10,3 +10,3 @@", oldStart: 10, newStart: 10, lines: [
  { kind: "context", text: "a", oldNumber: 10, newNumber: 10 },
  { kind: "delete", text: "b", oldNumber: 11, newNumber: null },
  { kind: "add", text: "B", oldNumber: null, newNumber: 11 },
  { kind: "context", text: "c", oldNumber: 12, newNumber: 12 }] }];

// One side stays on that side; a range over both sides, either way round, anchors to the new side.
for (const [range, expected] of [
  [{ start: 11, side: "additions", end: 12, endSide: "additions" }, { side: "new", startLine: 11, endLine: 12, selectedText: "B\nc" }],
  [{ start: 11, side: "deletions", end: 11, endSide: "deletions" }, { side: "old", startLine: 11, endLine: 11, selectedText: "b" }],
  [{ start: 11, side: "deletions", end: 11, endSide: "additions" }, { side: "new", startLine: 11, endLine: 11, selectedText: "B" }],
  [{ start: 12, side: "additions", end: 10, endSide: "additions" }, { side: "new", startLine: 10, endLine: 12, selectedText: "a\nB\nc" }],
]) assert.deepEqual(view.commentAnchor(reviewHunks, range), expected, JSON.stringify(range));
assert.equal(view.commentAnchor(reviewHunks, { start: 99, side: "additions", end: 99 }), null, "a line the diff doesn't show");
const twoHunks = reviewHunks.concat([{ header: "@@ -40,1 +40,1 @@", oldStart: 40, newStart: 40, lines: [
  { kind: "context", text: "z", oldNumber: 40, newNumber: 40 }] }]);
assert.equal(view.commentAnchor(twoHunks, { start: 12, side: "additions", end: 40, endSide: "additions" }), null,
  "a range across hunks, whose quote would miss the lines between them");

// Open comments on this file and namespace sit under their last line, or above the diff once their
// lines are gone; resolved ones and other files or stages are left out.
const reviewComment = (id, fileID, line, state = "active") => ({ id, fileID, state, anchor: line ? { line } : { file: {} } });
const here = { namespace: "unstaged", path: "src/a.swift" };
const annotations = view.commentAnnotations(reviewHunks, [
  reviewComment("shown", here, { side: "new", startLine: 10, endLine: 11 }),
  reviewComment("removed", here, { side: "old", startLine: 11, endLine: 11 }),
  reviewComment("gone", here, { side: "new", startLine: 40, endLine: 41 }),
  reviewComment("file", here, null),
  reviewComment("resolved", here, { side: "new", startLine: 10 }, "resolved"),
  reviewComment("staged", { namespace: "staged", path: "src/a.swift" }, { side: "new", startLine: 10 }),
], "unstaged", "src/a.swift");
assert.deepEqual(annotations.map(a => [a.metadata.comment.id, a.side, a.lineNumber]), [
  ["shown", "additions", 11], ["removed", "deletions", 11], ["gone", "additions", 0], ["file", "additions", 0]]);

// A comment that quotes its lines follows them: it stays while its anchor still reads the quote, moves
// to the one other run that does, and goes above the diff when the quote reads nowhere or in two places.
const moved = [{ header: "@@ -1,3 +1,5 @@", oldStart: 1, newStart: 1, lines: [
  { kind: "add", text: "inserted", oldNumber: null, newNumber: 1 },
  { kind: "context", text: "a", oldNumber: 1, newNumber: 2 },
  { kind: "context", text: "b", oldNumber: 2, newNumber: 3 },
  { kind: "add", text: "a", oldNumber: null, newNumber: 4 },
  { kind: "context", text: "c", oldNumber: 3, newNumber: 5 }] }];
const quoting = (id, startLine, endLine, selectedText) => reviewComment(id, here, { side: "new", startLine, endLine, selectedText });
assert.deepEqual(view.commentAnnotations(moved, [
  quoting("stayed", 3, 3, "b"),
  quoting("moved", 2, 2, "c"),
  quoting("gone", 2, 2, "zzz"),
  quoting("ambiguous", 3, 3, "a"),
  quoting("numbers", 2, 3, "only one line"),
], "unstaged", "src/a.swift").map(a => [a.metadata.comment.id, a.lineNumber, view.commentLines(a.metadata.comment, a.metadata.placed)]),
  [["stayed", 3, "Line 3"], ["moved", 5, "Line 5"], ["gone", 0, "Was line 2"], ["ambiguous", 0, "Was line 3"], ["numbers", 3, "Lines 2–3"]]);

// Comments whose file and stage the changes list no longer shows are the review bar's to list.
const listed = { loaded: true, staged: [{ path: "src/a.swift" }], unstaged: [{ path: "src/b.swift" }] };
assert.deepEqual(view.unlistedComments([
  reviewComment("shown", { namespace: "staged", path: "src/a.swift" }, null),
  reviewComment("restaged", { namespace: "unstaged", path: "src/a.swift" }, null),
  reviewComment("reverted", { namespace: "unstaged", path: "src/gone.swift" }, null),
  reviewComment("resolved", { namespace: "unstaged", path: "src/gone.swift" }, null, "resolved"),
], listed).map(c => c.id), ["restaged", "reverted"]);
assert.deepEqual(view.unlistedComments([reviewComment("x", here, null)], { loaded: false }), [], "nothing before the list loads");

// Only the user's own comments, by encoded author: an agent named "You" is still an agent.
assert.equal(view.isUserComment({ author: { user: {} } }), true);
assert.equal(view.isUserComment({ author: { agent: { name: "You" } } }), false);
assert.equal(view.isUserComment({}), true, "the Mac saves the user's comments without an author");

// The id the host gives the worktree's local-changes review, field separators escaped.
assert.equal(view.localChangesReviewID("w1", "/repo/a\u001fb/"), "local-changes\u001fw1\u001f/repo/a\\u001fb\u001fall");

{
  const pr = { number: 7, state: "open", isDraft: false, reviewDecision: "changesRequested" };
  assert.equal(view.pullRequestLine(pr), "#7 · Open · Changes requested");
  assert.equal(view.pullRequestLine({ ...pr, isDraft: true, reviewDecision: "unknown" }), "#7 · Draft");
  assert.equal(view.pullRequestLine({ ...pr, state: "merged", isDraft: true }), "#7 · Merged · Changes requested");

  // A failure outranks a pending check, which outranks a pass; skipped checks only count.
  assert.deepEqual(view.checksSummary([{ bucket: "pass" }, { bucket: "pending" }, { bucket: "fail" }, { bucket: "pass" }]),
    { bucket: "fail", text: "1 failed · 1 pending · 2 passed" });
  assert.deepEqual(view.checksSummary([{ bucket: "skipping" }]), { bucket: "skipping", text: "1 check" });

  assert.deepEqual(view.shepherdActions(null), ["ship"]);
  assert.deepEqual(view.shepherdActions({ badge: "attention", resumable: true }), ["resume", "stop"]);
  assert.deepEqual(view.shepherdActions({ badge: "waiting" }), ["stop"]);
  assert.deepEqual(view.shepherdActions({ badge: "merged", resumable: true }), []);
}

{
  const review = (number, updatedAt, kind = "review-request", repositorySlug = "me/app") => ({ record: { updatedAt, target: {
    kind, draftSessionID: kind + number + updatedAt, payload: { reviewRequest: { provider: "github", host: "github.com", repositorySlug, number } } } } });
  const origin = { kind: "github", host: "GitHub.com", owner: "Me", repository: "app" };
  assert.equal(view.pullRequestReviewID([review(7, "2026-01-01"), review(7, "2026-02-01"), review(8, "2026-03-01")], origin, 7), "review-request72026-02-01");
  assert.equal(view.pullRequestReviewID([review(7, "2026-01-01", "branch")], origin, 7), null);
  // The same number on a fork's upstream is another pull request; without a remote, none is.
  assert.equal(view.pullRequestReviewID([review(7, "2026-03-01", "review-request", "upstream/app"), review(7, "2026-01-01")], origin, 7), "review-request72026-01-01");
  assert.equal(view.pullRequestReviewID([review(7, "2026-01-01")], null, 7), null);

  const line = (extra = {}) => ({ state: "active", bodyMarkdown: "x", anchor: { line: { side: "new", startLine: 3 } }, ...extra });
  assert.equal(view.publishableDrafts([line(), line({ providerPublish: {} }), line({ state: "resolved" }), line({ bodyMarkdown: " " }),
    line({ anchor: { file: {} } }), line({ anchor: { line: { side: "unknown", startLine: 3 } } })]).length, 1);

  // A comment-only review needs a draft; requesting changes needs a summary.
  assert.deepEqual(view.reviewDecisions(0, true, true), ["approve", "requestChanges"]);
  assert.deepEqual(view.reviewDecisions(2, true, false), ["comment"]);
  const decisions = view.reviewDecisions(1, true, true);
  assert.equal(view.canSubmitDecision(decisions, "requestChanges", "  "), false);
  assert.equal(view.canSubmitDecision(decisions, "requestChanges", "Fix it"), true);
  assert.equal(view.canSubmitDecision(["approve"], "comment", ""), false);

  const threads = view.sortThreads([{ id: "r", path: "a", line: 1, isResolved: true }, { id: "b", path: "b", line: 2 },
    { id: "a2", path: "a", line: 9 }, { id: "o", path: "a", line: 1, isOutdated: true }]);
  assert.deepEqual(threads.map(t => t.id), ["a2", "b", "r", "o"]);
  assert.equal(view.threadLocation({ path: "a.swift", line: null, originalLine: 4 }), "a.swift:4");
  assert.equal(view.threadLocation({ path: null }), "General");

  assert.equal(view.providerFailureMessage("gh: Bad credentials (HTTP 401)"), "Sign in to gh on the host (run gh auth login there), then refresh.");
  assert.equal(view.providerFailureMessage("glab is not installed"), "glab isn't installed on the host. Install it there, then refresh.");
  assert.equal(view.providerFailureMessage("boom"), "boom");
}

{
  // A pull request's raw diff: numbered as the host numbers it, an added "++" line kept, renames,
  // quoted paths, binary and metadata-only files as notes, and a cut-short last file.
  const raw = [
    "diff --git a/src/a.swift b/src/a.swift",
    "index 1..2 100644",
    "--- a/src/a.swift",
    "+++ b/src/a.swift",
    "@@ -3,3 +3,3 @@ func f()",
    " keep",
    "-old",
    "+++new",
    " end",
    "\\ No newline at end of file",
    "diff --git a/old.txt b/new.txt",
    "similarity index 100%",
    "rename from old.txt",
    "rename to new.txt",
    "diff --git \"a/caf\\303\\251 x.png\" \"b/caf\\303\\251 x.png\"",
    "Binary files a/x and b/x differ",
    "diff --git a/run.sh b/run.sh",
    "old mode 100644",
    "new mode 100755",
    "diff --git a/n.txt b/n.txt",
    "new file mode 100644",
    "@@ -0,0 +1 @@",
    "+hi",
    ""
  ].join("\n");
  const files = view.pullRequestFiles(raw, true);
  assert.deepEqual(files.map(f => [f.path, f.status, f.add, f.del, f.note, f.truncated]), [
    ["src/a.swift", "M", 1, 1, "", false],
    ["new.txt", "R", 0, 0, "Renamed from old.txt to new.txt — no content changes.", false],
    ["café x.png", "M", 0, 0, "Binary file", false],
    ["run.sh", "M", 0, 0, "File mode changed from 100644 to 100755 — no content changes.", false],
    ["n.txt", "A", 1, 0, "", true]
  ]);
  assert.equal(files[1].renameFrom, "old.txt");
  assert.deepEqual(files[0].hunks[0].lines.map(l => [l.kind, l.text, l.oldNumber, l.newNumber, !!l.noTrailingNewline]), [
    ["context", "keep", 3, 3, false], ["delete", "old", 4, null, false], ["add", "++new", null, 4, false], ["context", "end", 5, 5, true]
  ]);

  assert.deepEqual(view.threadAnchor({ line: 9, startLine: 7, diffSide: "RIGHT" }), { side: "new", startLine: 7, endLine: 9 });
  assert.deepEqual(view.threadAnchor({ line: null, originalLine: 4 }), { side: "old", startLine: 4, endLine: 4 });
  assert.equal(view.threadAnchor({ line: null, originalLine: null }), null);
  // On its line while the diff shows it; above the first hunk when outdated, file-level or not shown.
  const placed = view.threadAnnotations(files[0].hunks, [
    { id: "a", path: "src/a.swift", line: 4, diffSide: "RIGHT" },
    { id: "b", path: "src/a.swift", originalLine: 4, diffSide: "LEFT" },
    { id: "c", path: "src/a.swift", line: 4, isOutdated: true },
    { id: "d", path: "src/a.swift", line: 90 },
    { id: "e", path: "other.swift", line: 4 }
  ], "src/a.swift");
  assert.deepEqual(placed.map(a => [a.metadata.thread.id, a.side, a.lineNumber]),
    [["a", "additions", 4], ["b", "deletions", 4], ["c", "additions", 0], ["d", "additions", 0]]);

  // The host posts a draft at its saved lines, so one whose quote now reads elsewhere, or whose file
  // left the diff, has moved; one still reading on its lines hasn't.
  const draft = (id, path, startLine, selectedText) => ({ id, state: "active", fileID: { namespace: "github-pr", path },
    anchor: { line: { side: "new", startLine, endLine: startLine, selectedText } } });
  const moved = view.movedDrafts(files, [
    draft("here", "src/a.swift", 4, "++new"), draft("moved", "src/a.swift", 3, "end"),
    draft("gone", "deleted.swift", 1, "x"), draft("byNumber", "n.txt", 1)
  ], "github-pr");
  assert.deepEqual(moved.map(d => d.id), ["moved", "gone"]);
}

// The bundled @pierre/diffs parses the patch built from the host's hunks: the file keeps its own
// name, counts come from the lines even when the host's header disagrees, and a missing final
// newline survives.
(async () => {
  const { getSingularPatch } = await import("../../../Alas/Resources/RemoteWeb/diffs/diffs.js");
  const diff = getSingularPatch(view.unifiedPatch("src/a.swift", [
    { header: "@@ -0,0 +1,2 @@", oldStart: 0, newStart: 1, lines: [{ kind: "add", text: "x" }, { kind: "add", text: "y" }] },
    { header: "@@ -9,9 +11,9 @@ func f()", oldStart: 9, newStart: 11, lines: [
      { kind: "context", text: "a" }, { kind: "delete", text: "b" }, { kind: "add", text: "c", noTrailingNewline: true }] }
  ]));
  assert.equal(diff.name, "src/a.swift");
  assert.equal(diff.type, "change");
  assert.deepEqual(diff.hunks.map(h => [h.deletionStart, h.deletionCount, h.additionStart, h.additionCount, h.hunkContext]),
    [[0, 0, 1, 2, undefined], [9, 2, 11, 2, "func f()"]]);
  assert.deepEqual(diff.additionLines, ["x\n", "y\n", "a\n", "c"]);
  assert.deepEqual(diff.deletionLines, ["a\n", "b\n"]);
  console.log("remote-web-changes: ok");
})().catch(error => { console.error(error); process.exit(1); });

// hunkLinesHash matches RemoteDiffHunk.linesHash: this digest is Swift's for the same lines, whose
// JSONEncoder escapes "/" and control characters and drops an absent line number.
{
  let text = "";
  for (let i = 0; i < 0x20; i += 1) text += String.fromCharCode(i);
  text += "\"\\/ é 😀 \u007f \u2028 \u2029 <>&'";
  const hunk = { lines: [
    { kind: "add", text, newNumber: 3, noTrailingNewline: true },
    { kind: "context", text: "a/b", oldNumber: 1, newNumber: 1, noTrailingNewline: false }
  ] };
  assert.equal(view.hunkLinesHash(hunk), "e6eec82fc048e8e4ad7a86d88a7f82c9140a14ded45a9d58601a3e61e27f40f0");
}

// A hunk's actions sit under its last line, on the old side when that line was deleted.
{
  const hunks = [
    { lines: [{ kind: "add", newNumber: 4 }] },
    { lines: [{ kind: "context", oldNumber: 9, newNumber: 10 }, { kind: "delete", oldNumber: 10 }] }
  ];
  assert.deepEqual(view.hunkActionAnnotations(hunks), [
    { side: "additions", lineNumber: 4, metadata: { hunk: 0 } },
    { side: "deletions", lineNumber: 10, metadata: { hunk: 1 } }
  ]);
}

// gg stacks: land readiness and scope, cached pull request state, and reorder drafts.
{
  const entry = (position, extra) => ({ position, sha: "s" + position, ggId: "c-" + position, title: "t", approved: true, ciStatus: "success", prState: "open", ...extra });
  const stack = { name: "web", entries: [
    entry(1, { prState: "merged" }),
    entry(2),
    entry(3, { approved: false }),
    entry(4)
  ] };
  const landable = stack.entries.filter(e => view.ggLandable(stack, e)).map(e => e.position);
  // Merged can't land; 3 isn't approved, and blocks 4 above it.
  assert.deepEqual(landable, [2]);
  assert.equal(view.ggLandable({ name: "web", entries: [entry(1, { ciStatus: "failed" }), entry(2)] }, entry(2)), false);
  // gg lands over a skipped pipeline, so a skipped lower entry doesn't block.
  assert.equal(view.ggLandable({ name: "web", entries: [entry(1, { ciStatus: "skipped" }), entry(2)] }, entry(2)), true);
  // Bottom first, merged ones left out, whatever order the stack lists them in.
  assert.deepEqual(view.ggLandScope({ name: "web", entries: [...stack.entries].reverse() }, stack.entries[3]), ["c-2", "c-3", "c-4"]);

  const previous = { name: "web", entries: [entry(2, { prNumber: 7, prState: "merged" })] };
  const local = (prNumber) => ({ name: "web", entries: [entry(2, { prNumber, prState: undefined, approved: false, ciStatus: undefined })] });
  assert.equal(view.ggWithRemoteMetadata(local(7), previous).entries[0].prState, "merged");
  assert.equal(view.ggWithRemoteMetadata(local(undefined), previous).entries[0].prNumber, 7);
  // A replacement pull request doesn't inherit the old one's state.
  assert.equal(view.ggWithRemoteMetadata(local(8), previous).entries[0].prState, undefined);

  const order = [stack.entries[0], stack.entries[2], stack.entries[1], stack.entries[3]];
  assert.equal(view.ggOrderStillFits(order, { stack }), true);
  assert.equal(view.ggOrderStillFits(order, { stack, isPaused: true }), false);
  assert.equal(view.ggOrderStillFits(order, { stack: null, problem: "gg is not installed." }), false);
  assert.equal(view.ggOrderStillFits(order, { stack: { name: "web", entries: stack.entries.slice(1) } }), false);
}
