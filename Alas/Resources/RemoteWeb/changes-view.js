// Pure logic for the Changes tab: ordering, labels, and the diff row model.
// DOM wiring lives in app.js; everything here is unit-tested under
// scripts/tests/remote-web-changes.

function sortFiles(files) {
  return (files || []).slice().sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
}

function splitPath(path) {
  const value = path || "";
  const index = value.lastIndexOf("/");
  if (index < 0) return { dir: "", name: value };
  return { dir: value.slice(0, index + 1), name: value.slice(index + 1) };
}

function fileRows(files) {
  const rows = [];
  let previousDirectory = null;
  const sortedByDirectory = (files || []).slice().sort((a, b) => {
    const aParts = splitPath(a.path);
    const bParts = splitPath(b.path);
    if (aParts.dir < bParts.dir) return -1;
    if (aParts.dir > bParts.dir) return 1;
    return aParts.name < bParts.name ? -1 : aParts.name > bParts.name ? 1 : 0;
  });
  for (const file of sortedByDirectory) {
    const parts = splitPath(file.path);
    if (parts.dir && parts.dir !== previousDirectory) {
      rows.push({ type: "directory", dir: parts.dir.slice(0, -1) });
    }
    rows.push({ type: "file", file, path: file.path, dir: parts.dir, name: parts.name });
    previousDirectory = parts.dir;
  }
  return rows;
}

function formatFileCounts(file) {
  const add = file && file.add ? file.add : 0;
  const del = file && file.del ? file.del : 0;
  return "+" + add + " −" + del;
}

function changeSections(state) {
  const sections = [];
  const files = sortFiles(state && state.files);
  const staged = sortFiles(state && state.staged);
  const unstaged = sortFiles(state && state.unstaged);
  const commits = (state && state.commits) || [];
  if (files.length && (commits.length || (!staged.length && !unstaged.length))) sections.push({ title: "Branch changes", files });
  if (staged.length || unstaged.length) sections.push({ title: "Working tree" });
  if (staged.length) sections.push({ title: "Staged", files: staged, stage: "staged" });
  if (unstaged.length) sections.push({ title: "Unstaged", files: unstaged, stage: "unstaged" });
  if (commits.length) sections.push({ title: "Commits", commits });
  return sections;
}

function changedFiles(state) {
  const staged = (state && state.staged) || [];
  const unstaged = (state && state.unstaged) || [];
  const allFiles = (state && state.files) || [];
  return allFiles.length
    ? allFiles
    : Array.from(new Map(staged.concat(unstaged).map((file) => [file.path, file])).values());
}

function changedFileCount(state) {
  return changedFiles(state).length;
}

function formatSummary(state) {
  const files = changedFiles(state);
  let add = 0;
  let del = 0;
  for (const file of files) {
    add += file.add || 0;
    del += file.del || 0;
  }
  const count = files.length + (files.length === 1 ? " file" : " files");
  const totals = count + " · +" + add + " −" + del;
  const ref = state && state.comparisonRef;
  const commitCount = ((state && state.commits) || []).length;
  const commits = commitCount ? " · " + commitCount + (state && state.commitsTruncated ? "+" : "") + (commitCount === 1 ? " commit" : " commits") : "";
  return (ref ? "vs " + ref + " · " : "") + totals + commits + upstreamSummary(state && state.upstream);
}

// The branch against its remote-tracking ref as last fetched: " · ↑2 ↓1 origin/main", or nothing without one.
function upstreamSummary(upstream) {
  if (!upstream || typeof upstream.ref !== "string" || !upstream.ref) return "";
  const counts = [upstream.ahead > 0 ? "↑" + upstream.ahead : "", upstream.behind > 0 ? "↓" + upstream.behind : ""].filter(Boolean);
  return " · " + (counts.length ? counts.join(" ") + " " + upstream.ref : "up to date with " + upstream.ref);
}

function diffRows(hunks) {
  const rows = [];
  for (const hunk of hunks || []) {
    rows.push({ type: "hunk", text: hunk.header, kind: null, oldNumber: null, newNumber: null, noTrailingNewline: false });
    for (const line of hunk.lines || []) {
      rows.push({
        type: "line",
        text: line.text,
        kind: line.kind,
        oldNumber: typeof line.oldNumber === "number" ? line.oldNumber : null,
        newNumber: typeof line.newNumber === "number" ? line.newNumber : null,
        noTrailingNewline: !!line.noTrailingNewline
      });
    }
  }
  return rows;
}

function truncationNotice(truncated, kind) {
  if (!truncated) return "";
  if (kind === "files") return "File list truncated — too many changed files to show.";
  if (kind === "lines") return "File truncated — too many lines to show.";
  if (kind === "directory") return "Directory truncated — too many entries to show.";
  return "Diff truncated — open this file on the desktop to see the rest.";
}

// A pure rename/copy or executable-bit-only change has no `@@` hunks to
// render — an empty diff would look indistinguishable from "nothing
// changed", so the server sends `metadataNote` describing what actually
// happened (see `ParsedDiff.metadataSummary`). Only surfaced when there
// really are no hunks: a rename/mode change alongside real content edits
// already has hunks to show, and the note would just be noise there.
function metadataOnlyNotice(hunks, metadataNote) {
  if ((hunks || []).length > 0) return "";
  return metadataNote || "";
}

// One exact patch's hunks as the host flattens them into a tool call's
// `content` (ACPToolCallDiff.flattenedText): from the first `@@` line, without
// the final newline, or "Change unavailable: <path>".
function toolDiffHunks(diff) {
  const unavailable = "Change unavailable: " + diff.path;
  const text = diff.patch;
  if (typeof text !== "string" || !text) return unavailable;
  let start = 0;
  while (start < text.length && !text.startsWith("@@", start)) {
    const newline = text.indexOf("\n", start);
    if (newline < 0) return unavailable;
    start = newline + 1;
  }
  if (start >= text.length) return unavailable;
  return text.slice(start, text.endsWith("\n") ? text.length - 1 : text.length);
}

// A tool call's text for the transcript. When its `content` is exactly its
// patches' hunks run together, each file's hunks get a `--- <path>` line, so
// a multi-file edit reads per file. Content with anything else in it (a
// standard diff, text, a fallback block) is shown as sent.
function toolDiffText(content, diffs) {
  if (typeof content !== "string" || !Array.isArray(diffs) || !diffs.length) return content;
  const hunks = diffs.map(toolDiffHunks);
  if (content !== hunks.join("\n")) return content;
  return diffs.map((diff, index) => "--- " + diff.path + "\n" + hunks[index]).join("\n\n");
}

// The host's hunks as a unified patch, for @pierre/diffs. Each header's counts come from its
// lines rather than the host's header, so a hunk cut short by truncation still parses.
function unifiedPatch(path, hunks) {
  const out = ["--- " + path, "+++ " + path];
  for (const hunk of hunks || []) {
    const lines = hunk.lines || [];
    const oldCount = lines.filter(line => line.kind !== "add").length;
    const newCount = lines.filter(line => line.kind !== "delete").length;
    const section = String(hunk.header || "").replace(/^@@[^@]*@@/, "");
    out.push("@@ -" + hunk.oldStart + "," + oldCount + " +" + hunk.newStart + "," + newCount + " @@" + section);
    for (const line of lines) {
      out.push((line.kind === "add" ? "+" : line.kind === "delete" ? "-" : " ") + line.text);
      if (line.noTrailingNewline) out.push("\\ No newline at end of file");
    }
  }
  return out.join("\n") + "\n";
}

// --- Draft review comments (host.reviews.*) -----------------------------------
// The web files diff comments where the phone does: the worktree's local-changes review, under the
// diff's stage. That review takes only staged and unstaged files, so the branch diff takes no comments,
// as on the phone.

// ReviewDraftSessionID.localChanges(worktreeID:worktreePath:scope: .all), as RemoteReviewRequest builds it.
// ponytail: trims trailing slashes but doesn't resolve "." or ".."; host paths come already standardized.
function localChangesReviewID(worktreeId, worktreePath) {
  const path = String(worktreePath).replace(/\/+$/, "") || "/";
  return ["local-changes", String(worktreeId), path, "all"]
    .map(field => field.replace(/\\/g, "\\\\").replace(/\u001f/g, "\\u001f"))
    .join("\u001f");
}

// The comment anchor for a gutter selection ({ start, side, end, endSide }, sides "additions" or
// "deletions"): one side, as the Mac anchors lines, with the quoted lines a comment follows when its
// code moves. A range over both added and removed lines anchors to the new side.
function commentAnchor(hunks, range) {
  if (!range) return null;
  const rows = diffRows(hunks).filter(row => row.type === "line");
  const index = (side, line) => rows.findIndex(row => (side === "deletions" ? row.oldNumber : row.newNumber) === line);
  let from = index(range.side, range.start);
  let to = index(range.endSide || range.side, range.end);
  if (from < 0 || to < 0) return null;
  if (from > to) [from, to] = [to, from];
  const slice = rows.slice(from, to + 1);
  const oldOnly = range.side === "deletions" && (range.endSide || range.side) === "deletions";
  const useNew = !oldOnly && slice.some(row => row.newNumber !== null);
  const picked = slice.filter(row => (useNew ? row.newNumber : row.oldNumber) !== null);
  const numbers = picked.map(row => (useNew ? row.newNumber : row.oldNumber));
  // A drag from one hunk into the next skips lines the diff doesn't show, which the quote can't hold.
  if (numbers.some((number, i) => i > 0 && number !== numbers[i - 1] + 1)) return null;
  return {
    side: useNew ? "new" : "old",
    startLine: Math.min(...numbers),
    endLine: Math.max(...numbers),
    selectedText: picked.map(row => row.text).join("\n")
  };
}

function openComments(comments) {
  return (comments || []).filter(comment => comment && comment.state === "active");
}

function fileComments(comments, namespace, path) {
  return openComments(comments).filter(comment => comment.fileID && comment.fileID.namespace === namespace && comment.fileID.path === path);
}

// A file's open comments as diff annotations, under the last line they sit on; line 0 (above the first
// hunk) when they can't be placed; `metadata.placed` is { startLine, endLine } where one sits, else null. A port of ReviewCommentPlacement.place, so the web and the phone put a
// comment in the same spot: one that quotes its lines stays at its anchor while the lines there still read
// the same, else moves to the one run of lines on that side that does; with none, or several, it goes to
// line 0. One without a usable quote (none, or not spanning its anchor) places by line numbers.
function commentAnnotations(hunks, comments, namespace, path) {
  const rows = diffRows(hunks).filter(row => row.type === "line");
  const trimEnd = text => String(text).replace(/\s+$/, "");
  const sides = { new: [], old: [] };
  for (const row of rows) {
    if (row.newNumber !== null) sides.new.push({ number: row.newNumber, text: trimEnd(row.text) });
    if (row.oldNumber !== null) sides.old.push({ number: row.oldNumber, text: trimEnd(row.text) });
  }
  const place = line => {
    if (!line || (line.side !== "new" && line.side !== "old")) return null;
    const all = sides[line.side];
    const start = line.startLine;
    const end = line.endLine || start;
    const at = number => all.findIndex(entry => entry.number === number);
    const range = (from, to) => ({ startLine: from, endLine: to });
    const byNumber = at(end) >= 0 ? range(start, end) : null;
    if (typeof line.selectedText !== "string") return byNumber;
    const span = end - start + 1;
    const quoted = line.selectedText.split("\n");
    // A blank last line counts while the quote spans its lines; past that it's the newline the Mac trims.
    while (quoted.length > span && quoted[quoted.length - 1] === "") quoted.pop();
    const wanted = quoted.map(trimEnd);
    if (wanted.length !== span || !wanted.some(text => text !== "")) return byNumber;
    const reads = i => i + wanted.length <= all.length
      && wanted.every((text, k) => all[i + k].text === text && all[i + k].number === all[i].number + k);
    const here = at(start);
    if (here >= 0 && reads(here)) return range(start, end);
    const runs = all.map((_, i) => i).filter(reads);
    return runs.length === 1 ? range(all[runs[0]].number, all[runs[0] + wanted.length - 1].number) : null;
  };
  return fileComments(comments, namespace, path).map(comment => {
    const line = comment.anchor && comment.anchor.line;
    const placed = place(line);
    return { side: line && line.side === "old" ? "deletions" : "additions", lineNumber: placed ? placed.endLine : 0, metadata: { comment, placed } };
  });
}

// Open comments on files the loaded changes list doesn't show any more (staged, reverted or committed
// since), which the review bar lists so they can still be read and resolved.
function unlistedComments(comments, state) {
  if (!state || !state.loaded) return [];
  const listed = new Set();
  for (const stage of ["staged", "unstaged"]) {
    for (const file of state[stage] || []) listed.add(stage + "\u0000" + file.path);
  }
  return openComments(comments).filter(comment => !comment.fileID || !listed.has(comment.fileID.namespace + "\u0000" + comment.fileID.path));
}

// Whether the user wrote it, by its encoded author, not a name an agent could share. No author is the
// user's, as ReviewDraftComment.effectiveAuthor reads it: the Mac saves its own comments without one.
function isUserComment(comment) {
  return !!comment && (!comment.author || !!comment.author.user);
}

// "You" for the user, else the agent's name, as the Mac names comment authors.
function commentAuthor(comment) {
  const agent = comment && comment.author && comment.author.agent;
  return agent ? agent.name || "Agent" : "You";
}

// "Line 5" or "Lines 5–6" where a comment sits; given no `placed` range, where it was written
// ("Was line 2"), since its lines aren't in the diff now.
function commentLines(comment, placed) {
  const line = comment && comment.anchor && comment.anchor.line;
  if (!line) return "File";
  const { startLine, endLine } = placed || { startLine: line.startLine, endLine: line.endLine || line.startLine };
  const label = endLine > startLine ? "ines " + startLine + "–" + endLine : "ine " + startLine;
  return (placed ? "L" : "Was l") + label;
}

// "#12 · Open · Approved" for a reviewStatus pull request (RemotePullRequest), as the phone words it.
function pullRequestLine(pr) {
  const state = pr.state === "merged" ? "Merged" : pr.state === "closed" ? "Closed" : pr.isDraft ? "Draft" : "Open";
  const review = { approved: "Approved", changesRequested: "Changes requested", reviewRequired: "Review required" }[pr.reviewDecision];
  return ["#" + pr.number, state, review].filter(Boolean).join(" · ");
}

// The checks' worst bucket, by ReviewCheckBucket.severity, and "1 failed · 2 passed".
function checksSummary(checks) {
  const list = checks || [];
  const bucket = ["fail", "pending", "cancel", "unknown", "pass", "skipping"].find(b => list.some(c => c.bucket === b)) || "unknown";
  const count = b => list.filter(c => c.bucket === b).length;
  const parts = [["failed", count("fail")], ["pending", count("pending")], ["passed", count("pass")]]
    .filter(([, n]) => n > 0).map(([label, n]) => n + " " + label);
  return { bucket, text: parts.length ? parts.join(" · ") : list.length + (list.length === 1 ? " check" : " checks") };
}

// What the Mac's pill offers (HostShepherdAction.offered): Ship without a shepherd, Resume while it is
// escalated or paused, Stop until it finished, nothing once merged or closed.
function shepherdActions(shepherd) {
  if (!shepherd) return ["ship"];
  if (shepherd.badge === "merged" || shepherd.badge === "closed") return [];
  return shepherd.resumable ? ["resume", "stop"] : ["stop"];
}

// The draft session id of the worktree's newest review of pull request `number` on `remote` (the
// CodeHostRemote reviewStatus read it from), if any. A fork checkout can review the same number on
// another remote, so provider, host and repository must match too.
function pullRequestReviewID(reviews, remote, number) {
  if (!remote || !remote.kind || !remote.host || !remote.owner || !remote.repository) return null;
  const slug = (remote.owner + "/" + remote.repository).split("/").filter(Boolean).join("/").toLowerCase();
  const target = summary => summary && summary.record && summary.record.target;
  const matches = (reviews || []).filter(summary => {
    const t = target(summary);
    const request = t && t.kind === "review-request" && t.payload && t.payload.reviewRequest;
    return !!request && request.number === number && typeof t.draftSessionID === "string"
      && request.provider === remote.kind && String(request.host).toLowerCase() === remote.host.toLowerCase()
      && String(request.repositorySlug).toLowerCase() === slug;
  });
  matches.sort((a, b) => String(b.record.updatedAt).localeCompare(String(a.record.updatedAt)));
  return matches.length ? target(matches[0]).draftSessionID : null;
}

// Drafts a submission posts (ProviderReviewPublishPlanner.publishableDrafts): open line comments not yet posted.
function publishableDrafts(comments) {
  return (comments || []).filter(comment => {
    const line = comment && comment.anchor && comment.anchor.line;
    return comment.state === "active" && !comment.providerPublish && !!line && line.side !== "unknown"
      && line.startLine > 0 && String(comment.bodyMarkdown || "").trim() !== "";
  });
}

// What may be submitted, by the Mac's publish sheet's rules: a comment-only review needs a draft to post,
// a verdict needs the provider to take reviews.
function reviewDecisions(draftCount, canComment, canSubmitReview) {
  return ["comment", "approve", "requestChanges"].filter(decision =>
    decision === "comment" ? draftCount > 0 && canComment : canSubmitReview);
}

// Requesting changes needs a summary saying which.
function canSubmitDecision(decisions, decision, body) {
  return decisions.includes(decision) && (decision !== "requestChanges" || String(body || "").trim() !== "");
}

// Open threads first, then by file and line, as the phone lists them.
function sortThreads(threads) {
  const key = thread => [thread.isResolved || thread.isOutdated ? 1 : 0, thread.path || "", thread.line || thread.originalLine || 0];
  return [...(threads || [])].sort((a, b) => {
    const [x, y] = [key(a), key(b)];
    return x[0] - y[0] || x[1].localeCompare(y[1]) || x[2] - y[2];
  });
}

// "src/a.swift:12", "src/a.swift" for a file-level thread, or "General" for one on no file.
function threadLocation(thread) {
  if (!thread || !thread.path) return "General";
  const line = thread.line || thread.originalLine;
  return line ? thread.path + ":" + line : thread.path;
}

// A provider failure as the phone words it: a CLI missing or signed out on the host reads as what to do there.
function providerFailureMessage(message) {
  const text = String(message || "");
  const lower = text.toLowerCase();
  if (lower.includes("does not match head")) return "The pull request changed since you loaded it. Refresh, then submit again.";
  const cli = lower.startsWith("glab") || lower.includes("glab auth") ? "glab" : "gh";
  if (lower.includes("is not installed")) return cli + " isn't installed on the host. Install it there, then refresh.";
  const signedOut = ["auth login", "not logged in", "authentication is required", "bad credentials", "http 401", "401 unauthorized"];
  if (signedOut.some(needle => lower.includes(needle))) return "Sign in to " + cli + " on the host (run " + cli + " auth login there), then refresh.";
  return text;
}

// --- A pull request's own diff --------------------------------------------------

// The namespace the Mac files a provider review's comments under (PullRequestDiff.namespace).
function pullRequestNamespace(provider) {
  return provider === "gitlab" ? "gitlab-mr" : "github-pr";
}

// A path as git writes it: C-quoted ("a/caf\303\251") when it holds odd bytes. `at` is where it starts;
// returns { path, end }, or null when it isn't quoted.
function gitQuotedPath(text, at = 0) {
  if (text[at] !== "\"") return null;
  const bytes = [];
  const named = { n: 10, t: 9, r: 13, b: 8, f: 12, a: 7, v: 11, "\"": 34, "\\": 92 };
  let i = at + 1;
  for (; i < text.length && text[i] !== "\""; i++) {
    if (text[i] !== "\\") { bytes.push(...new TextEncoder().encode(text[i])); continue; }
    const next = text[++i];
    if (/[0-7]/.test(next)) { bytes.push(parseInt(text.slice(i, i + 3), 8)); i += 2; }
    else bytes.push(named[next] !== undefined ? named[next] : next.charCodeAt(0));
  }
  return { path: new TextDecoder().decode(new Uint8Array(bytes)), end: i + 1 };
}

// A file's path from its `diff --git a/P b/P` line (the new side's when quoted), or null.
function diffHeaderPath(header) {
  const payload = header.slice("diff --git ".length);
  const old = gitQuotedPath(payload);
  if (old) {
    let at = old.end;
    while (payload[at] === " ") at++;
    return ((gitQuotedPath(payload, at) || old).path).slice(2);
  }
  // "a/P b/P": both halves match, so P is what's left of the 5 fixed characters.
  if (!payload.startsWith("a/") || payload.length < 7 || payload.length % 2 !== 1) return null;
  return payload.slice(2, 2 + (payload.length - 5) / 2);
}

// One file's section of a raw diff, as DiffParser reads it: hunks in the host's shape, or a note for
// a binary file or one with only a rename, copy or mode change.
function diffSection(lines) {
  const value = prefix => {
    const line = lines.find(text => text.startsWith(prefix));
    if (line === undefined) return null;
    const raw = line.slice(prefix.length);
    const quoted = gitQuotedPath(raw);
    return quoted ? quoted.path : raw;
  };
  const renameFrom = value("rename from "), renameTo = value("rename to ");
  const path = renameTo || diffHeaderPath(lines[0]);
  if (!path) return null;
  const hunks = [];
  let hunk = null, oldNumber = 0, newNumber = 0, binary = false;
  for (const line of lines) {
    if (line.startsWith("@@")) {
      const match = /^@@ -(\d+)(?:,\d+)? \+(\d+)/.exec(line);
      oldNumber = match ? Number(match[1]) : 1;
      newNumber = match ? Number(match[2]) : 1;
      hunk = { header: line, oldStart: oldNumber, newStart: newNumber, lines: [] };
      hunks.push(hunk);
    } else if (!hunk) {
      if (line.startsWith("Binary files ") || line === "GIT binary patch") binary = true;
    } else if (line[0] === "+") {
      hunk.lines.push({ kind: "add", text: line.slice(1), oldNumber: null, newNumber: newNumber++ });
    } else if (line[0] === "-") {
      hunk.lines.push({ kind: "delete", text: line.slice(1), oldNumber: oldNumber++, newNumber: null });
    } else if (line[0] === " ") {
      hunk.lines.push({ kind: "context", text: line.slice(1), oldNumber: oldNumber++, newNumber: newNumber++ });
    } else if (line.startsWith("\\ ") && hunk.lines.length) {
      hunk.lines[hunk.lines.length - 1].noTrailingNewline = true;
    }
  }
  const all = hunks.flatMap(h => h.lines);
  let note = "";
  if (binary) note = "Binary file";
  else if (!hunks.length) {
    const copyFrom = value("copy from "), copyTo = value("copy to "), oldMode = value("old mode "), newMode = value("new mode ");
    if (renameFrom && renameTo) note = "Renamed from " + renameFrom + " to " + renameTo + " — no content changes.";
    else if (copyFrom && copyTo) note = "Copied from " + copyFrom + " to " + copyTo + " — no content changes.";
    else if (oldMode && newMode) note = "File mode changed from " + oldMode + " to " + newMode + " — no content changes.";
  }
  return {
    path, renameFrom,
    status: renameTo ? "R" : lines.some(l => l.startsWith("new file mode ")) ? "A" : lines.some(l => l.startsWith("deleted file mode ")) ? "D" : "M",
    add: all.filter(l => l.kind === "add").length, del: all.filter(l => l.kind === "delete").length,
    hunks: binary ? [] : hunks, note, truncated: false
  };
}

// A pull request's raw unified diff as files, in its order. `truncated`: the host cut it short, so the
// last file may be missing lines.
function pullRequestFiles(raw, truncated) {
  const sections = [];
  for (const line of String(raw || "").split("\n")) {
    if (line.startsWith("diff --git ")) sections.push([]);
    if (sections.length) sections[sections.length - 1].push(line);
  }
  const files = sections.map(diffSection).filter(Boolean);
  const last = files[files.length - 1];
  if (truncated && last && last.hunks.length) last.truncated = true;
  return files;
}

// A provider thread's lines as the Mac reads them (RemoteProviderThread.anchor): the old side for a
// LEFT one, or one with only old lines; null for a file-level thread.
function threadAnchor(thread) {
  const side = thread && thread.diffSide;
  const old = side ? String(side).toUpperCase() === "LEFT" : thread.line == null && thread.originalLine != null;
  const end = thread.line != null ? thread.line : thread.originalLine;
  if (end == null) return null;
  const start = old ? thread.originalStartLine : thread.startLine;
  return { side: old ? "old" : "new", startLine: start != null ? start : end, endLine: end };
}

// A file's threads as diff annotations under their last line; line 0 (above the first hunk) for an
// outdated one, a file-level one, or one whose line the diff doesn't show.
function threadAnnotations(hunks, threads, path) {
  const rows = diffRows(hunks).filter(row => row.type === "line");
  return (threads || []).filter(thread => thread && thread.path === path).map(thread => {
    const anchor = thread.isOutdated ? null : threadAnchor(thread);
    const shown = !!anchor && rows.some(row => (anchor.side === "old" ? row.oldNumber : row.newNumber) === anchor.endLine);
    return { side: anchor && anchor.side === "old" ? "deletions" : "additions", lineNumber: shown ? anchor.endLine : 0, metadata: { thread } };
  });
}

// Drafts that no longer sit on the lines they were saved with in the pull request's `files`: their code
// moved, or left the diff. The host posts a draft at its saved lines, so these would land on other code.
function movedDrafts(files, drafts, namespace) {
  const byPath = new Map((files || []).map(file => [file.path, file]));
  return (drafts || []).filter(draft => {
    const line = draft.anchor && draft.anchor.line;
    const file = draft.fileID && byPath.get(draft.fileID.path);
    if (!line || !file) return true;
    const placed = commentAnnotations(file.hunks, [draft], namespace, file.path)[0];
    const at = placed && placed.metadata.placed;
    return !at || at.startLine !== line.startLine || at.endLine !== (line.endLine || line.startLine);
  });
}

// `RemoteDiffHunk.linesHash`, which the host checks a hunk action against: SHA-256 of the lines as
// Swift's JSONEncoder writes them with sorted keys, which omits absent line numbers and escapes "/".
// A "/" only occurs inside strings here, so escaping every one is exact.
function hunkLinesHash(hunk) {
  const lines = (hunk.lines || []).map(line => {
    const wire = { kind: line.kind };
    if (line.newNumber != null) wire.newNumber = line.newNumber;
    wire.noTrailingNewline = !!line.noTrailingNewline;
    if (line.oldNumber != null) wire.oldNumber = line.oldNumber;
    wire.text = line.text;
    return wire;
  });
  return globalThis.RemoteHubRegistry.sha256Hex(JSON.stringify(lines).replace(/\//g, "\\/"));
}

// One annotation per hunk under its last line, which holds that hunk's actions.
function hunkActionAnnotations(hunks) {
  return (hunks || []).flatMap((hunk, index) => {
    const lines = hunk.lines || [];
    const last = lines[lines.length - 1];
    if (!last) return [];
    return [last.newNumber != null
      ? { side: "additions", lineNumber: last.newNumber, metadata: { hunk: index } }
      : { side: "deletions", lineNumber: last.oldNumber, metadata: { hunk: index } }];
  });
}

// ---- gg stacks, as the Mac decides for a host's stack drawer.

function ggEntryID(entry) { return entry.ggId || entry.sha; }

// A read without `refresh` has no pull request state: keep what the last refresh read for the same
// entry, never for one whose pull request changed (GGStack.mergingRemoteMetadata).
function ggWithRemoteMetadata(stack, previous) {
  if (!stack || !previous || stack.name !== previous.name) return stack;
  const entries = stack.entries.map(entry => {
    const match = previous.entries.find(old => {
      if (entry.ggId) return old.ggId === entry.ggId && (entry.prNumber == null || old.prNumber == null || entry.prNumber === old.prNumber);
      if (entry.prNumber != null) return old.prNumber === entry.prNumber;
      return entry.sha.startsWith(old.sha) || old.sha.startsWith(entry.sha);
    });
    return match ? { ...entry, prNumber: entry.prNumber ?? match.prNumber, prState: match.prState, approved: match.approved,
      ciStatus: match.ciStatus, autoMerge: match.autoMerge } : entry;
  });
  return { ...stack, entries };
}

// Open, approved and not red: gg land merges it at once.
function ggIsMergeable(entry) {
  return entry.prState === "open" && !!entry.approved && (!entry.ciStatus || entry.ciStatus === "success" || entry.ciStatus === "skipped");
}

// Whether a land can stop at `entry` now: it and everything below it unmerged are mergeable
// (GGLandReadiness with canWaitForReadiness false).
function ggLandable(stack, entry) {
  return entry.prState !== "merged" && ggIsMergeable(entry)
    && stack.entries.every(lower => lower.position >= entry.position || lower.prState === "merged" || ggIsMergeable(lower));
}

// The ids a land through `entry` merges, bottom first: the scope the host checks before landing.
function ggLandScope(stack, entry) {
  return stack.entries.filter(lower => lower.position <= entry.position && lower.prState !== "merged")
    .sort((a, b) => a.position - b.position).map(ggEntryID);
}

// Whether a reorder drafted from `order` still applies to `read`.
function ggOrderStillFits(order, read) {
  if (!read || read.isPaused === true || !read.stack) return false;
  const ids = entries => entries.map(ggEntryID).sort().join("\n");
  return ids(order) === ids(read.stack.entries);
}

globalThis.RemoteChangesView = {
  ggEntryID,
  ggWithRemoteMetadata,
  ggLandable,
  ggLandScope,
  ggOrderStillFits,
  hunkLinesHash,
  hunkActionAnnotations,
  movedDrafts,
  pullRequestNamespace,
  pullRequestFiles,
  threadAnchor,
  threadAnnotations,
  sortFiles,
  splitPath,
  fileRows,
  changeSections,
  changedFileCount,
  formatSummary,
  formatFileCounts,
  diffRows,
  truncationNotice,
  metadataOnlyNotice,
  toolDiffText,
  unifiedPatch,
  localChangesReviewID,
  commentAnchor,
  openComments,
  fileComments,
  unlistedComments,
  isUserComment,
  commentAnnotations,
  commentAuthor,
  commentLines,
  pullRequestLine,
  checksSummary,
  shepherdActions,
  pullRequestReviewID,
  publishableDrafts,
  reviewDecisions,
  canSubmitDecision,
  sortThreads,
  threadLocation,
  providerFailureMessage
};
