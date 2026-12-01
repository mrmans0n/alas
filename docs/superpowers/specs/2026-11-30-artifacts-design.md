# Artifacts design

## Why

An agent in Alas can show HTML with `visual_show` or a `visual` fence, but the
result is a transcript row. Every call makes a new `ACPVisualAid` with a new
id, nothing updates it afterwards, the pop-out tab is not restorable, and the
only export is Copy HTML. Reports and prototypes an agent writes as files land
in the worktree, where they show up in `git status`, and an `.html` file opens
as source.

Claude Code, Orca and GitHub Issues each ship something called artifacts. The
part that fits Alas is a named output that has versions, has a place of its
own, and works with any agent. Hosting public links does not fit yet.

## Goals

- An agent writes a file into a known folder and it appears in Alas, rendered,
  without any tool call.
- A publish call gives that file a transcript card and a version, and
  publishing the same file again adds a version instead of a new artifact.
- Artifacts belong to the Session Owner and are shared by all its sessions.
  The user can Keep one so it outlives the worktree.
- A published artifact opens in a restorable center tab on the Mac, and from
  its transcript card on iOS, RemoteWeb and a paired Mac.
- The user can save, open or copy any version.
- Claude sessions also get Claude Code's own `Artifact` tool.

## Out of scope

- Public or shared links, and any hosting.
- A channel from an HTML artifact back to the session.
- Showing a child session's artifacts in its parent, or attaching them to its
  report.
- A PDF viewer. PDFs get the existing placeholder.
- Artifacts made of several files. One artifact is one self-contained file.
- An artifacts list, Keep, or export on the phone and on a paired Mac's rail.
- Raising `RemoteWorktreeFileAccess.maxFileBytes`.

## Approaches

- **A. A store on the host, with the folder as working copy (chosen).**
  Publishing copies the file into Alas storage as a version. The transcript
  row holds a reference and clients fetch the bytes when opened.
- B. Add an id and a version to `ACPVisualAid`. Rejected: HTML only, capped at
  512 KiB, every version is duplicated into the session database, and files
  that were never published have nowhere to appear.
- C. Keep versions and the index inside the folder. Rejected: Keep breaks when
  the worktree is deleted, and the agent can rewrite history.

## Terms

Add these to `CONTEXT.md`.

- **Artifacts Folder**: `<owner root>/.alas/artifacts`, where the owner root
  is the worktree path or the Workspace Checkout root.
- **Artifact**: a file in a Session Owner's Artifacts Folder, identified by
  its path relative to that folder. Renaming the file makes a new Artifact.
- **Published**: an Artifact with at least one Version. **Unpublished**: a
  file in the folder with none.
- **Version**: an immutable copy of an Artifact's bytes taken at publish.
- **Kept**: an Artifact the user marked to outlive its Session Owner.

"Artifacts" already names leftover files in the Workspace Checkout forget
dialog ("Forget Workspace Checkout and Preserve Artifacts?"). Reword that
dialog to "leftover files". The `confirmedPreserveArtifacts` identifiers stay.

## Decisions

| Concern | Decision |
| --- | --- |
| Identity | The relative path as the volume spells it, without `.` or `..` components. Subfolders are allowed. Entries whose name starts with `.` are ignored. |
| Kind | From the extension: HTML (`.html`, `.htm`), Markdown (`.md`, `.markdown`, `.mdx`), image (`ImageFileType`), other. |
| Title | The `title` given at publish, else the HTML `<title>`, else the first Markdown `#` heading, else the file name. At most 120 Unicode scalars. Derivation reads the first 64 KiB. |
| Version | Numbered from 1. Records the SHA-256, byte size, publish time, publishing session id when there is one, and an optional note of at most 500 characters. |
| Unchanged content | Publishing bytes whose hash equals the latest Version adds nothing and returns that Version with `unchanged: true`. A new `title` is still stored. |
| Size | 16 MiB per Version on a local owner. On a Machine the limit is `RemoteWorktreeFileAccess.maxFileBytes`, 512 KiB today. |
| Retention | The newest 20 Versions of each Artifact. Blobs no Version references are deleted. |
| Listing | At most 500 files per folder, most recently modified first. The list says when it is cut. |
| Owner | The Session Owner. All its sessions and terminals see and publish the same Artifacts. |
| Lifetime | When the worktree is deleted or the Workspace Checkout is forgotten, its Artifacts are deleted, except Kept ones. Alas keeps the session database past that point, so a card whose Artifact is gone says it is no longer available. |
| Deleted file | A Published Artifact whose file is gone stays, with its Versions and no working copy. |
| HTML policy | The non-question policy of `RemoteVisualAidWebPolicy`: scripts run, HTTPS static resources load, `connect-src 'none'`. |

## Agent contract

### Folder

Alas sets `ALAS_ARTIFACTS_DIR` to the Artifacts Folder for ACP agents
(`AlasCLIEnvInjection.environment`), for worktree terminals
(`EnvBuilder.build`) and for a Workspace Checkout's shared terminal
(`TerminalService.checkoutLaunchContext`). On a Machine it is the path on that
host. Alas does not create the folder; the agent does, with `mkdir -p`.

For a git owner, Alas appends `.alas/artifacts/` to the worktree's
`info/exclude` when a session or terminal starts, with
`GitIgnoreService.appendIgnore` and the `git rev-parse --git-path
info/exclude` resolution already used for `.pi/`. A failure is ignored, as it
is there. A folder project runs no git, so it never gets the entry, even when
its folder is a repository's root.

For a Workspace Checkout the folder sits at the checkout root, outside the
member repositories, so nothing is excluded. Its
root cleanup (`inspectRoot`, `remoteInspectRoot`) treats an `.alas` directory
that holds only `artifacts` as Alas-managed, so it is removed with the
checkout and never reported as a leftover.

### Publish

MCP tool `artifact_publish` and CLI `alas artifact publish <path> [--title
<text>] [--note <text>]`:

```json
{ "path": "status.html", "title": "Migration status", "note": "added skips" }
```

`path` is absolute, or relative to the Artifacts Folder for the tool and to
the working directory for the CLI. Alas resolves the owner from the calling
session, never from the environment, and requires the resolved path to be a
regular file inside that owner's Artifacts Folder. A symlink as the final
component is refused.

The result is `{path, version, title, kind, bytes, unchanged}`. Alas reports
success only after the store has written the Version and, for an ACP session,
the transcript row, the guarantee `visual_show` gives today.

Errors, each with a message that names the limit or path involved:
`outside_artifacts_folder`, `not_found`, `symlink`, `too_large`, `unreadable`,
`store_failed`.

There is no list tool. An agent lists its folder with `ls`.

### SSH sessions

`artifact_publish` joins `RemoteVisualMCPBridge.relayedToolNames` and the
CLI's remote tool scope. Alas reads the file on the Machine with the
contained, bounded read (`RemotePathContainment.containedRead`) capped at
`RemoteWorktreeFileAccess.maxFileBytes`, so containment, the symlink refusal
and file types are checked on the Machine by the same script that reads the
bytes. On a Machine every symlink below the Artifacts Folder is refused, not
only a final one: a folder symlink is `symlink`, or `outside_artifacts_folder`
when it leads out of the folder. The stored path is therefore the file's path
on disk, which the folder listing shows. A missing Artifacts Folder is
`not_found`, as locally. A name with a line break is not an artifact on a
Machine: the listing leaves it out and publish, read and delete refuse it,
because the shell drops a trailing line break when it captures a path.

`ALAS_ARTIFACTS_DIR` holds the real path on the Machine for Machine agents,
Machine worktree terminals, terminals an agent creates over SSH, and SSH
Workspace Checkout agents and terminals. A Machine git worktree gets the
`info/exclude` entry over SSH. Agents and shells that were already running
before this change get the variable on their next start.

### Preamble

`ACPMCPPromptPreamble` gains the folder, the tool, and a rule for choosing. A
visual is a shape inside an answer. An artifact is something the user comes
back to or that changes while work goes on. It also says that one artifact is
one self-contained file.

## Store

A UI-free `ArtifactStore` in `Packages/AlasCore`, so the headless host can use
it. It lives in the data directory of the host that owns the session:

```
artifacts/owners/<owner.storageKey>/   index and blobs for one Session Owner
artifacts/kept/<scope id>/             Kept Artifacts whose owner is gone
```

Blobs are named by SHA-256, so equal content is stored once per owner. One
process writes a data directory.

Operations: publish, list, read a Version's bytes, set title, set Kept,
delete an Artifact, and delete an owner.

### Keep

Kept is a flag on the Artifact. While the owner exists it is still one
Artifact and publishing keeps adding Versions.

Deleting an owner removes its Artifacts that are not Kept and moves the Kept
ones to the kept area of their scope:

- a worktree's scope is its Project, or the primary Project when the
  worktree's Project is a Linked Project;
- a Workspace Checkout's scope is its Workspace. A Former Workspace checkout
  keeps its source Workspace's scope; only a checkout that became former
  before Alas recorded that id falls back to the checkout itself.

The kept area of a scope holds one ordinary store per gone owner, at
`artifacts/kept/<scope>/<owner key>/`, with an `origin.json` naming the
owner and when it was removed. Removing an owner whose key already has a
kept store (a worktree recreated at the same path) continues that store: a
Kept Artifact with the same path gets the incoming Versions numbered after
its own. Owner keys of worktrees are paths, so stores nest. Removing an owner
deletes its blobs and leaves its index as a tombstone with no Artifacts that
records each path's last Version number, so a worktree recreated at the same
path continues the numbering and an old card never opens new bytes.

Owner removal runs after a worktree is removed (app, headless host and CLI
alike) and after a Workspace Checkout is forgotten. A member worktree deleted
through its checkout is cleaned up by the app only.

A Kept Artifact whose owner is gone is read-only and identified by its origin
owner key and path, so two worktrees can each keep a `report.html`. Removing
Keep from it deletes it, after a confirmation.

## Mac UI

### Transcript card

A publish from an ACP session appends `ACPMessage.artifact`, stored kind
`"artifact"`, holding the path, Version number, title, kind, byte size and
tool call id. If the same path already has a card after the latest user
message, the publish replaces that row instead. Cards from earlier turns keep
their Version and open it.

The card shows the title, the kind and the Version, and opens the tab. The
`artifact_publish` tool chip is hidden when its card is shown, as
`hiddenVisualShowToolCallIds` does for visuals. A publish from a terminal
adds no row.

### Right rail

A new `RightPaneTab.artifacts` for local owners and Machines, not for peer
worktrees. Three sections:

- **Published**: title, kind, latest Version, time, and a mark when the
  working copy differs from the latest Version.
- **Unpublished**: files in the folder with no Version, with a Publish
  button. The user's publish is the same store call with no session id.
- **Kept**: every Kept Artifact of the scope, including ones from other
  worktrees and from owners that are gone.

A row's menu has Keep, Reveal in Finder, and Delete. Delete asks first,
then moves the file to the Trash, so a mistaken delete can be undone from
Finder, and only then removes the Artifact's Versions. For an Unpublished
file it only moves the file. The store remembers a deleted path's last
Version number, and publishing that path again continues after it, so a
card for a deleted Version never opens another file's bytes. A publish
from the rail adds no transcript card.

The list follows the folder through a `WorktreeWatcher` on the owner root
while the rail or an artifact tab is shown, so it also sees the folder being
created. On a Machine there is no watcher: the list and an open Working copy
refresh when the rail or tab becomes visible, after each publish, and from
the rail's Refresh button, with one SSH command that lists the folder. Reveal
in Finder is not offered there, and Delete deletes the file instead of
moving it to the Trash, which its confirmation says.

### Tab

`Tab.artifact(ArtifactTabState)`, restorable, with id
`artifact:<owner key>:<path>` so opening the same Artifact focuses its tab.
The state holds the owner key, the path and the selected Version.

The header has the title, a Version picker, a Source toggle for text kinds,
Keep, and an export menu. The picker lists Working copy when the file exists,
then Latest, then each Version. Latest follows new publishes. Working copy
re-renders when the file changes. Opening from a card selects that card's
Version; opening from the rail selects Latest, or Working copy when
Unpublished.

Rendering reuses what exists:

- HTML: `VisualAidWebPage` filling the tab. A full document is served as it
  is; a fragment is wrapped in `frame.html` so theme variables apply. The 512
  KiB check belongs to `ACPVisualAid` and does not apply. The page counts
  against `VisualAidPageBudget`.
- Markdown: the transcript's renderer, `ACPMarkdownText`, in a scroll view,
  so `visual` and `chart` fences draw too.
- Image: an `NSImage` made from the Version's bytes. `ImagePreviewTabView`
  reads a worktree file, which a Version is not.
- Other: a placeholder with the kind and size. `BinaryPreviewTabView` also
  needs a worktree file.

### Export

- **Save a copy…**: a save panel that writes the shown Version. It starts in
  the worktree for a local owner and in Downloads otherwise.
- **Open in Browser** (HTML) or **Open in Default App** (other kinds):
  writes the shown Version to a temporary file and opens it. HTML goes to
  the app that handles `https` links, whatever `.html` is associated with;
  this leaves the sandbox, on the user's click.
- **Copy source**, for text kinds.

## Phone and paired Macs

The row syncs as `RemoteWireMessage(kind: "artifact")` with the reference in
`json` and `text` set to `Artifact: <title> (v<N>)`. A client that predates
the kind shows that text: `RemoteTranscriptRow.init` and RemoteWeb's
`renderMessage` both fall back to `text` for an unknown kind.

Content is fetched when the card is opened. A host that serves it advertises
`host.artifacts.v1`.

- Request: `readArtifact(sessionId, path, version)`.
- Answers: `artifactContents(sessionId, path, version, kind, data)`, or
  `artifactUnavailable` with reason `notFound`, `tooLarge` (with the byte
  size) or `unreadable`.
- Limit: `RemoteArtifactAccess.maxBytes`, 4 MiB, below the transcript's
  frame budget once base64-encoded. Above it the host answers `tooLarge`
  with the size and the card says to open the Artifact on the Mac.
- The session id is resolved through the host's known sessions; the path
  and Version address only that owner's store. A Version no longer kept, a
  deleted Artifact and a removed owner are `notFound`; a blob that exists
  but cannot be read is `unreadable`. A federated session on a peer without
  `host.artifacts.v1` is answered `unreadable` by the relay.

Viewers:

- RemoteWeb opens a modal dialog: HTML in the `sandbox="allow-scripts"`
  `srcdoc` iframe with the CSP `visual-aid.js` injects, Markdown through
  `md()`, and images as an image. Other kinds show the title and size
  without fetching the bytes.
- The iOS app opens a full-screen cover, and a paired Mac's transcript a
  sheet, with the same per-kind views.

Without `host.artifacts.v1` the card shows its title and Version and does not
open.

### Unstyled documents

A full HTML document is served as written, so one without styles of its own
would draw black text over a dark theme. Wherever a client draws a full
document over the theme background, it puts
`@layer alas-defaults { :where(html) { color: var(--alas-text); } }` first
in the document's head: the earliest layer and no specificity, so any rule
of the document wins, layered or not. A document that paints its own opaque
background but leaves its text to inherit gets, in the same layer, near-black
or near-white text when the theme's text color reads below 3:1 on that
background (`RemoteVisualAidWebPolicy.readableTextFunction`, and
`readableText` in `visual-aid.js`). It checks once the document's styles
apply and again after each theme push.

## Claude Code's Artifact tool

A separate change. Claude Code turns its `Artifact`, `ArtifactComments` and
`ArtifactData` tools off under the Agent SDK unless `CLAUDE_CODE_ARTIFACT` is
set. Alas sets `CLAUDE_CODE_ARTIFACT=1` and `CLAUDE_CODE_ARTIFACT_AUTO_OPEN=0`
in the Claude adapter's launch environment, each only when the user has not
set it. The preamble says Alas artifacts are local and Claude's publish to
claude.ai, so the agent uses Claude's only when the user asks for a link.
`ACPClaudeLaunchPolicy` holds the rule; `ACPSessionManager` applies it next
to the launch controls on every attach. A value in the agent's settings
(`extraEnv`) or in Alas's own environment counts as set; for an SSH launch
only `extraEnv` counts. Claude Code applies its settings files' `env` after
the process environment, so a value there still wins.

Check on a live session before shipping: the three tools appear in the init
tool list, a publish renders as an ordinary tool call with its link, no
browser opens on the host, and the watcher a publish starts does not leave
the session shown as working.

## Left to the builder

- The index format of `ArtifactStore`.
- Where owner deletion calls the store. Alas does not delete an owner's
  session database today, so the store needs its own calls: where a deleted
  worktree's state is cleaned up, and where a Workspace Checkout is
  forgotten.
- How the working copy is compared with the latest Version without hashing
  on every file event.
- How the rail and an open Working copy refresh for a Machine. Refreshing
  when the tab becomes visible and after each publish is enough.
- Tests: Version numbering, the unchanged case and retention; Keep moving on
  owner deletion; path containment and the symlink refusal; title derivation;
  the card replace rule; the wire codec for the new row and messages. No view
  tests.

## Slices

1. Store, `artifact_publish` and the CLI, the transcript card, and the tab
   with its Version picker, for local owners.
2. The folder watcher, Working copy in the tab, the right-rail list, and
   Publish and Delete from it.
3. Keep, deleting Artifacts with their owner, the checkout root cleanup, and
   the export menu. Until this slice, deleting a worktree leaves its
   Artifacts in the store.
4. Machines and SSH sessions.
5. Phone and paired Macs.
6. Claude Code's Artifact tool, independent of the others.
