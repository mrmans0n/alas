# Changelog

All notable changes to alas are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); the project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.24.27] - 2027-01-01

### 🐛 Fixes

- **Fewer inbox alerts about items that are already gone.** A paired Mac or headless host now alerts the phone app about a new Inbox item only once the item has stayed open for 30 seconds, so one that resolves by itself within that time no longer leaves an alert behind; permission and question alerts are not delayed. Items for an SSH host that can't be reached no longer send an alert at all, though they still show in the Inbox. When the phone app receives a Mac's Inbox list, which it asks for while it is open, it removes the delivered alerts for items no longer on that list, so an alert whose clear never arrived goes away, and an alert it can't fill in now names the Mac and says the item is already resolved, or that the Mac can't be reached, instead of showing generic text ([#3069](https://github.com/mrmans0n/alas/pull/3069)).

### 🏗️ Internal

- Updated the tree-sitter grammars that colour code on the Mac and in the phone app: Zig to 2.0.0, with which builtins such as `@intCast` and `@as` take the keyword colour instead of the function colour ([#3067](https://github.com/mrmans0n/alas/pull/3067)), HCL to 2.0.0 ([#3065](https://github.com/mrmans0n/alas/pull/3065)), YAML to 0.8.0 ([#3064](https://github.com/mrmans0n/alas/pull/3064)), GraphQL to 0.3.1 ([#3071](https://github.com/mrmans0n/alas/pull/3071)), C# to 0.25.2 ([#3070](https://github.com/mrmans0n/alas/pull/3070)) and Swift to 0.7.8 ([#3068](https://github.com/mrmans0n/alas/pull/3068)).
- Updated Electron to v45.8.3 in Alas Lite ([#3063](https://github.com/mrmans0n/alas/pull/3063)), serde_json to 1.0.158 in the Alas helper and the `alas` CLI ([#3066](https://github.com/mrmans0n/alas/pull/3066)), and fastlane to 2.243.1 for the phone app's TestFlight uploads ([#3062](https://github.com/mrmans0n/alas/pull/3062)).

## [0.24.26] - 2026-12-29

### ✨ Features

- **Several computer-use steps in one call.** With computer use turned on in **Settings → Computer Use**, agents now have a `computer_steps` tool (`alas tool call computer_steps` for agents that use the `alas` CLI) that runs up to 12 `click`, `type`, `key`, `scroll` and `wait` steps on one window in a single call, so an agent that is sure of several steps no longer needs a model round trip for each. Each step goes through the same checks as a single action, and the whole call goes through approval once. A step names its target by `ref`, by `x`/`y`, or with `find`: the text of a control that an earlier step makes appear, such as a menu item or a sheet button. `find` looks in titles, descriptions and values, never matches a window, list, group or other container, must name exactly one enabled control, and compares each element's whole name rather than the first 200 characters the listing shows, so a match past that cut is no longer missed or mistaken for another ([#3058](https://github.com/mrmans0n/alas/pull/3058)). The batch stops at the first step that fails or whose result needs a look, such as a click or scroll that changed nothing, and the reply lists every step as `ok`, `failed` or `not_run`, then the window once. The steps get at most 30 seconds, a `wait` step at most 5, and drags and opening apps are not steps. A macOS VM takes batches once **Update helper** in its VM tab has run, which restarts the VM; Linux VMs answer `computer_steps_unsupported` ([#3057](https://github.com/mrmans0n/alas/pull/3057)).
- **Menu bar items by name.** A new `computer_menu` tool chooses an item of an app's menu bar by its titles, such as `["File", "Export as PDF…"]`, without opening the menu on screen; one title alone is enough when only one enabled item has it. With `list` instead of `path`, it returns one level of a menu, with each item's shortcut and whether it is disabled, ticked or a submenu, and presses nothing. Case and a trailing ellipsis don't matter, a partial title never presses, and a title that isn't found comes back with the items that contain it. A press can also be a `menu` step of `computer_steps`. The Apple menu and quitting are not available, a press is refused while a password field has the focus, and Alas first makes the window key, bringing the app forward while you are idle when that can't be done in the background. Menus that an app fills only when they open may list as empty. macOS VMs take it after **Update helper**; Linux VMs don't ([#3060](https://github.com/mrmans0n/alas/pull/3060)).
- **Computer-use replies say what changed.** After `computer_click`, `computer_type`, `computer_key`, `computer_scroll` and at the end of a `computer_steps` batch, the reply now carries `changes` instead of listing the window again: elements the agent wasn't sent before, elements that read differently, and refs that no longer work, marked `partial` when the read didn't cover the whole window. A ref the reply doesn't mention still names the same element. The full list still comes back when there is nothing to compare with, when the read was cut short or when the changes would be more than half of it, and `computer_inspect`, `computer_wait` and `computer_drag` always answer in full, as do Linux VMs and macOS VMs with an older helper. Screenshots of Mac windows are now JPEG instead of PNG, at the same size, so `x`/`y` pixels mean what they did ([#3059](https://github.com/mrmans0n/alas/pull/3059)).
- **Computer-use refs keep naming their element.** On this Mac, a ref such as `e12` now names the same element for the rest of the turn while that element exists, instead of a position in the latest read, so a row inserted above it no longer shifts every ref after it. An app that rebuilds its window with new elements still gets new refs, and the old ones answer `computer_stale`. Linux VMs still number refs by position ([#3054](https://github.com/mrmans0n/alas/pull/3054)).

### ⚡ Performance

- **Computer-use clicks don't wait for the cursor.** A click or targeted scroll on this Mac is now delivered at once while the agent's drawn cursor glides to it on its own, instead of the action waiting about 300 ms for the cursor to arrive; drags, typing and keys are unchanged. Over 120 Calculator clicks with `scripts/computer-use-bench.py --runs 10` on Debug builds, the median click inside Alas went from 762 ms to 421 ms. A Stop that arrives while the cursor is still travelling can now find the click already delivered ([#3055](https://github.com/mrmans0n/alas/pull/3055)).
- **Computer-use actions settle when the app goes quiet.** After a click, key, typed text or scroll, Alas now reads the window back once the driven app has reacted and then been quiet for 60 ms, or at 600 ms if it never goes quiet, instead of always waiting 300 ms. An app that posts no accessibility notifications, and drags, keep the 300 ms wait, and a read taken earlier counts only when it shows the window changed. In the same benchmark on Debug builds, measured while clicks still waited for the cursor, the median wait went from 308 ms to 61 ms for a Calculator click, from 306 ms to 72 ms for a Chrome click and from 303 ms to 68 ms for typing in Chrome; Finder clicks and scrolls, which post nothing, and TextEdit typing and keys, whose early reads were inconclusive, stayed between 266 ms and 301 ms ([#3056](https://github.com/mrmans0n/alas/pull/3056)).

### 🏗️ Internal

- Computer-use calls can report how long each phase took, behind the hidden `computerUseTimings` default, and `scripts/computer-use-bench.py` drives Calculator, TextEdit, Finder and Chrome through the `alas` CLI to print median and p95 timings per phase; see `docs/computer-use/benchmark.md` ([#3053](https://github.com/mrmans0n/alas/pull/3053)).
- Updated tree-sitter-cmake to 0.7.7, the CMake grammar that colours code on the Mac and in the phone app ([#3061](https://github.com/mrmans0n/alas/pull/3061)).

## [0.24.25] - 2026-12-28

### 🏗️ Internal

- Updated the tree-sitter grammars that colour code on the Mac and in the phone app: PHP to 0.26.0 ([#3048](https://github.com/mrmans0n/alas/pull/3048)), C# to 0.25.1 ([#3049](https://github.com/mrmans0n/alas/pull/3049)) and Swift to 0.7.6 ([#3052](https://github.com/mrmans0n/alas/pull/3052)).
- Updated the Rust toolchain to 1.101.0 for the Alas helper and the `alas` CLI ([#3050](https://github.com/mrmans0n/alas/pull/3050)), and Ruby to 4.1 for the phone app's TestFlight upload ([#3051](https://github.com/mrmans0n/alas/pull/3051)).

## [0.24.24] - 2026-12-22

### ✨ Features

- **Disable a paired peer without forgetting it.** On this Mac, a paired Mac or headless host that this Mac connects to can now be turned off with the **Connect to** switch in its sheet in **Settings → Remote → Paired Macs**, or with **Disable** in its row's context menu. It then reads “Disabled”, this Mac stops connecting to it, and its sessions and worktrees leave this Mac until you turn it back on. In the phone app, swipe a machine on the **Peers** screen and tap **Disable**, or use its context menu: the machine reads “Disabled” with an **Enable** button, the phone stops connecting to it, and its sessions and worktrees leave the phone app's lists, inbox and new-session machine picker until you enable it. Pairing again turns a disabled peer back on. Disabling only stops this device connecting out: the other Mac can still connect in with its own pairing, and a disabled machine that holds the phone's notification token can still send it notifications ([#3045](https://github.com/mrmans0n/alas/pull/3045)).
- **No project first in the phone app.** On the phone app's **Worktrees** tab, a Mac's **No project** entry, for sessions in its home folder, is now pinned above that machine's projects, as in the Mac's sidebar, instead of being sorted among them by recency, and when the list is grouped by project, every machine's No project shares one group pinned first. Its header now looks like the sidebar's entry, with a dashed-square icon on a neutral tile, a grey wash and `~` in place of a worktree count. It has no New session button for now, because hosts don't offer No project as a place to start a session from another device. Nothing changes on the host ([#3044](https://github.com/mrmans0n/alas/pull/3044)).
- **Message times and actions in a peer session.** In a paired host's session, prompts and agent replies now have the local message gutter instead of a right-click menu: on hover, the **…** button opens the menu a local message has, with the message's time, **Restore files to before this request** when the host can restore checkpoints, **Copy message** and **Quote**, and the time shows beside the message when the transcript is wide enough. Tool cards show their time on hover, as locally. There is no **Fork from here**, because hosts don't serve forking, and no plugin items, because plugins run on this Mac. The times are the ones hosts on 0.24.1 or later already send, so the host needs no update ([#3043](https://github.com/mrmans0n/alas/pull/3043)).
- **Context compaction and background task rows in a peer session.** In a paired host's session, a context compaction now shows as the compaction marker a local session shows, with its status, and a background task as its **Background** row, which expands to the task's command, summary and any stop error, instead of both appearing as generic tool cards. As locally, a background task hidden from the transcript shows nothing. This needs the host to run 0.24.24 or later, which now sends a tool call's compaction and background-task details while keeping the adapter's other metadata to itself; with an older host the generic cards remain, and the phone app shows these calls as before ([#3041](https://github.com/mrmans0n/alas/pull/3041)).
- **Xcode projects in the Swift language server.** When the Swift language server starts in a folder on this Mac that has an Xcode project or workspace but no `Package.swift` and no `buildServer.json`, and `xcode-build-server` is installed, Alas now runs `xcode-build-server config` there in the background and restarts the server once the file exists, so sourcekit-lsp can understand the whole project instead of only the open file. It tries once per folder each time Alas launches, uses the scheme you built last, and adds `buildServer.json` to the repository's `.git/info/exclude` unless Git already ignores it. Alas never builds the project, although the setup can resolve its Swift packages first. In such a folder, C, C++, Objective-C and Objective-C++ files now go to sourcekit-lsp instead of clangd, unless you changed the clangd entry or the Swift server no longer runs `sourcekit-lsp`. The server's status popover says what is still missing: installing `xcode-build-server` with Homebrew, building the project once in Xcode or with `xcodebuild` to index it, or why setup failed. Worktrees on remote hosts are left alone ([#3046](https://github.com/mrmans0n/alas/pull/3046)).

### ⚡ Performance

- **Smoother scrolling back through a long session.** In a session on this Mac, each page of history loaded while you scroll back now costs less: recognising Alas's own tools no longer searches a tool call's whole title, which can be an entire shell script, and while you scroll through history the transcript stops growing its loaded rows without bound. Replaying a real 4,585-row session in an optimised build on an M2 MacBook Air with a 60 Hz display, flung at 2,400 pt/s with finished tool calls collapsed, the average went from 35 to 59 fps and the 95th-percentile frame time from 92.6 ms to 16.7 ms. It does not hold 120 Hz yet, and single synthetic runs were mixed ([#3042](https://github.com/mrmans0n/alas/pull/3042)).

## [0.24.23] - 2026-12-20

### ✨ Features

- **MCP, goal and task pills in a peer session.** A paired host's session now has a toolbar above its transcript with the pills a local session shows, for whatever the host sends: **MCP N**, in the warning colour when the host skipped a server or sent a warning, whose popover lists each server with its transport and the host's warning; the session's goal; and the task pill with the newest checklist, unless a prompt after it started another turn. The MCP and goal pills are read-only, and the toolbar is hidden when the host sends none of these. As in a local session, the session's checklists now show in the task pill instead of inline in the transcript, while a subagent's still show in its expanded transcript ([#3033](https://github.com/mrmans0n/alas/pull/3033)).
- **A peer's commit rows look like local ones.** In a paired host's Changes tab, commit rows now have the local row's timeline rail, conventional-commit tag, author initials and file count, and clicking the SHA copies it. Commits older than the comparison branch get the local row's warning-coloured ring instead of being dimmed. For a worktree on a gg stack on a headless host, the Commits section takes the stack's name and each commit shows its entry's pull or merge request chip, which opens the request on the code host, and CI dot, with the current-position pill, the accent bar on the current entry and merged entries dimmed. Clicking a row still lists its files below it ([#3035](https://github.com/mrmans0n/alas/pull/3035)).
- **Sync or rebase a peer's gg stack from the Prepare card.** For a worktree on a gg stack on a paired headless host running 0.24.19 or later, the Prepare card now offers **Sync stack** while commits are unsynced or lack a request, else **Rebase onto** the base while the stack is behind it, else a plain **Sync stack**, except while a gg operation is paused; it is off while another gg operation runs, and the host applies its own gg settings. While a sync runs the card shows one “Syncing stack” step, and a failed sync stays on the card with its reason until you dismiss it, instead of showing an alert. The card's unsynced count now comes from the stack, **Retry** reloads the stack, and the review menu offers the stack's open requests that haven't been reviewed yet ([#3036](https://github.com/mrmans0n/alas/pull/3036)).
- **Open in Agent for a peer's pull request.** For a paired headless host's worktree whose pull or merge request has failing checks or feedback to act on, the review drawer and the Prepare card now offer **Open in Agent**, as they do locally, when the host can start a new session there. It opens the New Session sheet on that worktree, and the session the host creates has the same handoff prompt as locally waiting in its composer, ready to send; a New Session opened later starts empty. Unlike locally, you pick the agent in the sheet, because this Mac doesn't know the host's review tool setting ([#3039](https://github.com/mrmans0n/alas/pull/3039)).

### 🐛 Fixes

- **Prompt bubbles fit their text.** In a session on this Mac, a short prompt's bubble now fits its text while its turn runs, instead of stretching across most of the transcript and shrinking only later, and the bubbles in a paired host's sessions fit their text too. A bubble that wrapped in a narrow window no longer stays wrapped after the window widens again ([#3037](https://github.com/mrmans0n/alas/pull/3037)).

### 🏗️ Internal

- Updated Electron to v45.8.2 in Alas Lite ([#3006](https://github.com/mrmans0n/alas/pull/3006)) and libc to 0.2.192 in the Alas helper and the `alas` CLI ([#3034](https://github.com/mrmans0n/alas/pull/3034)).
- Renovate now groups Swift package updates into one weekly pull request labelled `needs-resolve`, because each one needs its Xcode projects regenerated and its `Package.resolved` files re-pinned by hand ([#3038](https://github.com/mrmans0n/alas/pull/3038)).

## [0.24.22] - 2026-12-19

### ✨ Features

- **Follow a session another app holds, read-only.** When Codex won't open a session because another process, such as the Codex app, the CLI or an IDE, is working in it, and the Codex adapter serves read-only session reads, as codex-acp 2.16.1-alas.1 does, the session's tab now shows its history read-only and reads it again every few seconds to keep it current. The banner says so and keeps **Try again**; nothing is sent to the session or saved into its own transcript, its messages offer no fork, and the follow stops when the next attach starts or the tab closes. Claude sessions aren't followed yet, because no released claude-agent-acp refuses a session that a terminal's Claude Code holds, and sessions on a paired host and the phone app don't show the read-only history ([#3030](https://github.com/mrmans0n/alas/pull/3030)).
- **Every ship of a session in the phone app.** With a Mac or headless host on this version, a session that ships several pull requests, or ships one that isn't on the checked-out branch, opens the phone app's Ship sheet on a list of its ships: each row shows the ship's state, marks the checked-out branch and offers **Resume** when it can, a row opens that ship's sheet, whose switches, Resume and Stop act on that pull request, and **Ship the Checked-Out Branch** appears when no ship is on it. The pill adds how many other ships there are (“+2”). A ship's sheet now folds its CI checks behind one summary line, such as “11 passed · 1 failing · 2 running”, which opens with failing checks first, check names no longer look like links, the title card no longer repeats the number in the sheet's title, and the fix-attempt count appears only once a fix has run. With an older host the sheet keeps its single-ship form ([#3026](https://github.com/mrmans0n/alas/pull/3026)).
- **`/btw` side questions in a peer session.** On hosts that serve side questions, a host session's composer offers `/btw`: `/btw <question>` asks it and a bare `/btw` opens an empty card to type one, in the same card a local session shows above the composer. The card shows only the side session's own answer, with Copy, Insert into composer and Keep as session, which opens the kept session as a tab; closing the card deletes the side session on the host, as do selecting another session, leaving the peer and stopping. While the side agent waits for a permission or an answer, the card offers Cancel turn. The card stays above the composer, and asking again replaces the question ([#3024](https://github.com/mrmans0n/alas/pull/3024)).
- **Live terminal output and subagent transcripts in a peer session.** On hosts that serve them, an expanded tool-call card in a host session shows the command's terminal output, read about once a second while it runs, with the local card's exit footer ([#3025](https://github.com/mrmans0n/alas/pull/3025)). A subagent row now looks like a local one, with the child's name, state, task and error, and expanding it shows the child's transcript, read every 2 seconds while it runs, with its tool calls' terminal output too; a child's own subagents stay plain tool cards, and the row has no Cancel yet ([#3027](https://github.com/mrmans0n/alas/pull/3027)).
- **Next-prompt suggestions in a peer session.** When a turn ends in a session on a paired Mac, and this Mac drives the session, has suggestions turned on and has nothing waiting for an answer, the composer shows the host's suggestion as ghost text, as a local session does. It goes away when a new turn starts, when you type or dismiss it, or when you switch sessions. Headless hosts don't offer suggestions ([#3032](https://github.com/mrmans0n/alas/pull/3032)).
- **Notes under question forms.** A question form now shows the description the agent attaches to it as a muted line under the question, unless it repeats the question or its title. With codex-acp 2.14 or later, that is where Codex says that it keeps working while you answer. Sessions on a paired host and the phone app don't show the line yet ([#3023](https://github.com/mrmans0n/alas/pull/3023)).

### 🐛 Fixes

- **No fork of a session another process holds.** When Codex refuses to open a session because the Codex app, the CLI or an IDE holds it, Alas no longer starts a new session in its place and offers to send the transcript, which forked the conversation away from the one you were working in, and an imported session no longer fails with the raw error. The tab's banner now reads “Codex session is open elsewhere” with Codex's explanation and keeps **Try again**, without **Reinstall adapter**. Alas also asks the Claude adapter to refuse a session that a terminal's Claude Code holds; claude-agent-acp ignores the request until a version that supports it ships ([#3029](https://github.com/mrmans0n/alas/pull/3029)).
- **`/ship` from a device that is only watching.** In the phone app and in a paired host's session on this Mac, `/ship` sent while another device drives the session now takes the session over and then ships, instead of reaching the agent as plain text, where the agent answered that it has no such command. If the take-over doesn't arrive within 5 seconds, Ship is sent anyway and the host's refusal says that another device is driving. The Ship button on this Mac's toolbar for a host session still needs this Mac to drive it ([#3031](https://github.com/mrmans0n/alas/pull/3031)).

### 🏗️ Internal

- Updated notify to 9.0.1 for the Alas helper's file and Git watchers; on macOS, an idle watcher no longer wakes twice a second ([#3028](https://github.com/mrmans0n/alas/pull/3028)).

## [0.24.21] - 2026-12-19

### ✨ Features

- **Account quota meters for Claude and Codex.** With claude-agent-acp 0.117 or later or codex-acp 2.14 or later, which report the account's usage pools, a session's context-usage popover adds a section for each pool: every meter shows its used share, with a bar coloured by its status, or the balance it has left, and when it resets, and a pool with a usage page links to it with **Details**. The meters follow the updates the agent sends, and the context-usage button now also shows when they are all there is to show. Sessions on a paired host and the phone app don't show the meters yet ([#3016](https://github.com/mrmans0n/alas/pull/3016)).
- **Typed `/clear` starts a new Claude session.** Since claude-agent-acp 0.117.1, Claude refuses a typed `/clear`, `/reset` or `/new`. In a Claude session on this Mac, sending one of them on its own now opens a new Claude session in the same worktree or workspace checkout with the old session's model and mode, and the old session stays in its tab. A command of that name that the agent itself offers still goes to the agent, and the command can't carry attachments or be scheduled ([#3020](https://github.com/mrmans0n/alas/pull/3020)).
- **Editing a message stops background work.** With claude-agent-acp 0.118.1 or later or codex-acp 2.16 or later, editing an earlier message rewinds the session with ACP's standard `session/rewind`, which stops the session's running subagents and background terminals instead of refusing while they run. A message the agent can't go back to, such as one before a compaction, is refused with the suggestion to fork from it. Older adapters rewind as before ([#3019](https://github.com/mrmans0n/alas/pull/3019)).
- **Codex speed tiers on the bolt.** With codex-acp 2.16 or later, which replaced Codex's fast-mode switch with a Speed setting, the composer's bolt opens a menu of Standard, Fast and Ultrafast, with the current tier checked, on plans that offer more than one tier above Standard, and stays lit for any tier above Standard; the narrow composer's overflow list shows it as a **Speed** row. A plain Standard or Fast choice keeps the one-click toggle. A Codex session saved with fast mode on or off now restores at Fast or Standard instead of always at Standard ([#3017](https://github.com/mrmans0n/alas/pull/3017)).
- **The agent's setup and restore errors.** When claude-agent-acp 0.114 or later refuses to start a session because a Claude settings file is invalid, the attach failure shows the agent's message naming the file, Alas no longer falls back to a fresh session that would fail the same way, and, for an agent running on this Mac, **Reveal File** beside **Try again** shows the file in Finder. With codex-acp 2.14 or later, restoring a Codex chat tied to another model provider shows Codex's explanation of how to continue it, and deleting a Codex session whose forks still use its history says to delete its forks first or archive it instead ([#3021](https://github.com/mrmans0n/alas/pull/3021)).
- **Folder sessions, edit diffs and unsaved files from a paired host.** A paired host's folder project now lists its sessions and terminals under its header in the host's tab order, as a local folder does: clicking a row opens its tab, a row's menu closes it through the usual confirmation, a folder with none shows a **New session** row, and the header's count and + count and start sessions in the folder, while **New Session…**, **New Terminal**, **Copy Path** and **Copy Error** move to the header's menu. In a host session's transcript, a file-edit card opens the file's diff on the host when the host serves its files and the file is inside the session's worktree. Host file tabs with unsaved edits show the unsaved dot, and **Search Files…** works for a host worktree whose host serves search ([#3018](https://github.com/mrmans0n/alas/pull/3018)).

### 🐛 Fixes

- **Deny-by-default approvals and Codex spend limits.** With claude-agent-acp 0.117 or later, a permission request that Claude sends with No as the default, as its auto mode does when it can't run its safety check, now always waits for your answer, as a plan review does; before, auto-run or a remembered allow approved it without asking. Other requests are auto-approved as before. With codex-acp 2.14 or later, a prompt refused because the plan or spend budget is exhausted is now treated as a usage limit, with the reset time Codex reports when it gives one, instead of failing with "prompt failed" ([#3014](https://github.com/mrmans0n/alas/pull/3014)).
- **Claude usage limits wait for the window that lifts last.** With claude-agent-acp 0.118.1-alas.1 or later, which reports when the account can run again, a Claude usage limit uses that time when it is later than the rate limit's own reset, so a session blocked by its weekly window no longer resumes, or says it resets, at the earlier 5-hour reset. Older adapters behave as before ([#3015](https://github.com/mrmans0n/alas/pull/3015)).
- **Codex MCP approvals keep their name.** Since codex-acp 2.13, an approval for an MCP tool call that already started carries only the call's id, which its card showed as the title; the card now takes the transcript row's title, such as `github: create_issue`. The queue's Send now tooltip also says that it steers a running turn, or interrupts it ([#3022](https://github.com/mrmans0n/alas/pull/3022)).

### 🏗️ Internal

- Updated tree-sitter-c-sharp to 0.25.0, the C# grammar for syntax highlighting on the Mac and in the phone app, which no longer reads generic names as comparisons and accepts `with`, `partial` and `required` as identifiers ([#3007](https://github.com/mrmans0n/alas/pull/3007)).
- The Ghostty build script uses the cache entry a concurrent build has just published instead of building Ghostty again when it loses the race for the build lock ([#3012](https://github.com/mrmans0n/alas/pull/3012)).

## [0.24.20] - 2026-12-18

### ✨ Features

- **A folder project's sessions in the sidebar.** A folder project now lists its agent sessions and terminals under its header instead of a single row for the folder: one row per session or terminal tab, in tab-bar order and with the titles the tab bar shows. Clicking a row selects the folder and brings that tab to the front, and a row's menu has Close. A terminal running a CLI agent shows that agent's badge (in a split terminal, the focused pane's agent comes first); file, diff and preview tabs and hidden terminals stay out of the list. A folder with no sessions shows a **New session** row. The header's count and + button count the folder's sessions and open the agent launcher, and the folder's **New Session…**, **New Terminal**, **Copy Path** and, for a folder on this Mac, **Reveal in Finder** move to the header's menu ([#3003](https://github.com/mrmans0n/alas/pull/3003)).

### 🐛 Fixes

- **Session list kept current while agents work.** A Mac or `alas-host` running this version now keeps sending its session list to connected clients, such as the phone app and Remote Web, while its sessions keep changing. Before, each change cancelled the list being built, so while agents were working a client's rows, running and idle states and counts could lag behind until the host went quiet ([#2999](https://github.com/mrmans0n/alas/pull/2999)).

### 🏗️ Internal

- Updated SwiftTerm to 1.99.6 for the phone app's host terminal, which fixes a crash when tapping a link that directly follows certain Unicode prepend characters, such as U+0600, at the start of a line ([#2729](https://github.com/mrmans0n/alas/pull/2729)); @pierre/diffs to 1.7.3 ([#2991](https://github.com/mrmans0n/alas/pull/2991)) and @codemirror/view to 6.44.3 ([#3000](https://github.com/mrmans0n/alas/pull/3000)) in Remote Web; tree-sitter-scala to 0.26.15, which parses comma-separated patterns in `val` and `var` definitions ([#3004](https://github.com/mrmans0n/alas/pull/3004)); rusqlite to 0.44, bundling SQLite 3.55.0, in the Alas helper ([#3001](https://github.com/mrmans0n/alas/pull/3001)); fastlane to 2.243.0 for TestFlight uploads ([#3002](https://github.com/mrmans0n/alas/pull/3002)); and PyYAML to 6.0.5 in the VM provisioning requirements ([#3005](https://github.com/mrmans0n/alas/pull/3005)).
- The Build workflow's Linux `alas-host` job runs on the Swift 6.4.3 image, pinned by digest, because Swift 6.4.4 crashes the AlasCore tests in libdispatch on both architectures; its SwiftPM cache keys now include the image ([#3008](https://github.com/mrmans0n/alas/pull/3008)). The release workflow builds the shipped Linux `alas-host` on the Swift 6.4.3 jammy image too, also pinned by digest, so its statically linked runtime matches 0.24.19's ([#3011](https://github.com/mrmans0n/alas/pull/3011)).
- swift-tree-sitter is pinned by commit instead of the `0.25.0` tag, which upstream deleted; the pinned code is unchanged, and builds without a warm package cache resolve again ([#3010](https://github.com/mrmans0n/alas/pull/3010)).

## [0.24.19] - 2026-12-10

### ✨ Features

- **gg stack actions on a peer's Prepare card.** For a worktree on a gg stack on a paired headless host running this version, the Prepare card has the local card's **New stack commit**, **Commit & sync**, **Amend current** and **Absorb into stack**, except while a gg operation is paused. New stack commit opens the commit sheet, and with Commit & sync its publish button commits and then syncs the stack; both are off unless the host's HEAD is the stack's head, and the host itself now refuses a new commit on a gg stack whose head isn't checked out. Amend current and Absorb into stack run on the host against the stack you saw and are refused when nothing is staged; Amend current is also refused when the host's gg would amend unstaged changes too. The card leaves out the local card's landing status, sync progress and suggestions, which the peer's gg stack drawer covers ([#2994](https://github.com/mrmans0n/alas/pull/2994)).
- **Branch diff in a peer's Create PR editor.** For a paired host's worktree, with the host on this version, the Create PR editor shows the branch's diff under its commits, as the local editor does: a **Branch diff** header with `base -> HEAD`, the file count and line totals, over the diff and its file rail in this Mac's diff layout, with a note when the host cut the diff off. Nothing is saved on the host and the diff takes no comments; **Review Branch Diff** still opens a review on the host for that. An older host keeps the editor as it was ([#2995](https://github.com/mrmans0n/alas/pull/2995)).

### 🐛 Fixes

- **Cancel for a peer's Resolve all with agent.** On a headless host running this version, Cancel now stops **Resolve all with agent** before the agent starts, including while the request is still waiting behind other work on the project or running its checks; before, the agent started anyway ([#2992](https://github.com/mrmans0n/alas/pull/2992)).

### 🏗️ Internal

- Updated Electron to v45.7.0 in Alas Lite ([#2997](https://github.com/mrmans0n/alas/pull/2997), [#2998](https://github.com/mrmans0n/alas/pull/2998)) and serde to 1.0.230 ([#2996](https://github.com/mrmans0n/alas/pull/2996)).

## [0.24.18] - 2026-12-08

### ✨ Features

- **Project and machine headers on iPhone.** In the iPhone app's Worktrees tab, a project header now stands out from the rows under it: a larger icon and name, a summary line such as “3 worktrees · 1 working · 1 needs you · 1 in review · Studio” (zero counts are left out, a project with nothing going on reads “idle”, and a crowded line drops the machine name, then the review count), and a wash of the project's colour behind it, taken from its icon or, for an image icon, the image's dominant colour ([#2977](https://github.com/mrmans0n/alas/pull/2977)). In Machine grouping, each machine is a full-width neutral bar with its icon and name and blue and orange chips counting its working and needs-you worktrees; a machine with nothing active shows “N worktrees”, and an offline one shows Offline with Reconnect ([#2978](https://github.com/mrmans0n/alas/pull/2978)).
- **Commit, push and review from a peer's Prepare card.** For a worktree on a paired headless host, the Prepare card has **Push & create PR**, which pushes and then opens the Create PR editor, and the readiness actions the host serves. With the host on this version, it also has **Commit & push** (or **Commit & PR**): the commit sheet's publish button, with its draft switch, has the host commit, push and open the request from the commit message if the branch has none, and the host refuses before committing when HEAD moved, a merge or rebase is in progress, nothing is staged, or the local editor would disable it. If a later step fails, the commit stays ([#2985](https://github.com/mrmans0n/alas/pull/2985)). On such a host, the **Review…** menu also lists the branch's commits since its base, opened on the host pinned to the HEAD and base you saw, and the staged changes alone when some changes are unstaged ([#2989](https://github.com/mrmans0n/alas/pull/2989)). There, the Create PR editor also has **Review Branch Diff**, which opens the same branch review and is refused when HEAD or the base moved since the draft ([#2976](https://github.com/mrmans0n/alas/pull/2976)).
- **Agent help with peer conflicts.** On a headless host running this version, the merge editor for a host's conflicted file has **Ask Agent**: the host runs the AI tool picked in its Settings › Changes on that file without writing anything, and the proposal shows for Apply or Cancel; a refusal, such as no AI tool picked, shows in the editor's banner. The peer merge editor also explains the current conflict with this Mac's on-device model where available, as the local editor does ([#2980](https://github.com/mrmans0n/alas/pull/2980)). The host's Conflicts list has **Resolve all with agent**, which runs that AI tool to resolve and stage every conflicted file, with progress, Cancel and the agent's summary when it ends; it's refused for a worktree of an SSH project, one without conflicts or one already resolving ([#2990](https://github.com/mrmans0n/alas/pull/2990)).
- **Several ships in a peer session.** With a paired host on this version, a host session's Ship pill describes the request for the worktree's checked-out branch, or else the one that needs you soonest, counts the session's other live requests beside its number (“+2”) and lists them under **Also shipping**, each opening in the browser. While the pill's request isn't the checked-out branch's, Ship and `/ship` ship that branch; the host refuses only a branch the session already ships. Stop, Resume and the switches act on the pill's request, and the iPhone app still shows one ship per session ([#2987](https://github.com/mrmans0n/alas/pull/2987)).
- **Schedule a prompt on a peer session.** With a paired host on this version, a host session composer's Send menu has Schedule, with a preset or a custom date; the prompt waits in the host's queue with its time ([#2984](https://github.com/mrmans0n/alas/pull/2984)).
- **Outcome card actions in a peer transcript.** A host session's outcome cards now end in their button: a pull request's page opens in the browser, and Review Changes opens the host worktree's Review Changes tab on a headless host when the card names the selected worktree ([#2983](https://github.com/mrmans0n/alas/pull/2983)).
- **Kept artifacts in a peer's Artifacts tab.** With a paired host on this version, a host worktree's Artifacts tab has the local tab's **Kept** section: the artifacts kept from elsewhere in the worktree's scope, including ones whose owner is gone. Clicking a row opens its Versions, and its menu has **Remove from Kept**, which deletes the artifact when its owner is gone ([#2975](https://github.com/mrmans0n/alas/pull/2975)).
- **Skipped CI pipelines pass in gg stacks.** With gg 0.11, which reports a pipeline whose jobs were all skipped as `skipped`, Alas counts it as passed for landing, on the Mac and in Remote Web and Alas Lite, and draws its CI dot and inbox icon as a green pipeline ([#2982](https://github.com/mrmans0n/alas/pull/2982)).

### 🏗️ Internal

- Updated tree-sitter-erlang to 0.23.0, which parses parenthesised `::` and `:>` casts ([#2981](https://github.com/mrmans0n/alas/pull/2981)), serde_json to 1.0.157 ([#2979](https://github.com/mrmans0n/alas/pull/2979)) and MLX Swift to 0.33.1 ([#1656](https://github.com/mrmans0n/alas/pull/1656)).
- The `alas-host` reachability test reports the listener's stdout, requested port, process state and stderr when it fails ([#2988](https://github.com/mrmans0n/alas/pull/2988)).
- The generated Homebrew casks put each `zap launchctl` entry on its own line, as Homebrew's newer cask style check requires, so the tap's CI passes after a release ([#2993](https://github.com/mrmans0n/alas/pull/2993)).

## [0.24.17] - 2026-12-05

### ✨ Features

- **Ship several branches from one session.** A session can now shepherd one pull request per branch of its worktree instead of only its latest one: a request whose branch isn't checked out is still watched, and its fix turn switches to that branch first, waiting while the checkout has uncommitted changes or another fix turn is out in the worktree ([#2952](https://github.com/mrmans0n/alas/pull/2952)). With more than one live ship, or one off the checked-out branch, the toolbar pill reads **Ship · N** and its popover lists them most urgent first, each opening its own Ship popover, with a **Ship <branch>** row while the checked-out branch has no pull request yet. With review before push on, an off-branch request is now reviewed and merged on the heads that passed review; a ship whose first push is still held by review has to finish before the session ships another branch ([#2963](https://github.com/mrmans0n/alas/pull/2963)). The sidebar row leads with the request that needs you soonest and counts the rest (“+2”), and `pr_status` adds `other_ships` for the session's requests on other branches ([#2965](https://github.com/mrmans0n/alas/pull/2965)). Paired Macs and the iPhone app still show one ship per session.
- **Agent review in Review Changes.** The Review Changes tab for a worktree's staged and unstaged changes has **Review with <reviewer>** and its reviewer picker, as review tabs do: the findings land as draft comments in the tab, and a status line under the toolbar offers Open session and Stop while it runs and Retry after. The verdict shows when you open the review session ([#2964](https://github.com/mrmans0n/alas/pull/2964)).
- **Plugins for No project.** Plugins can now run in the **No project** entry when they ask to (plugin API 20): `noProject` adds an instance there beside the ones in your projects, and `requires.noProject` runs the plugin only there, one instance for the home folder instead of one per project. Plugins that don't ask stay out of it ([#2950](https://github.com/mrmans0n/alas/pull/2950)).
- **Alas Lite's Changes panel and composer match the Mac app's.** In Alas Lite and wide Remote Web windows, Commit, Push, Pull, Fetch, Merge and Rebase sit in a Prepare card, Commit leading with what it would take (“2 staged · +40 −2”); Branch changes, Working tree, Commits, Stashes, Checkpoints and the gg stack head their lists with a band showing an icon, a count and the line totals; and the composer has model, thinking and mode pickers under the prompt. Phones keep their layout ([#2946](https://github.com/mrmans0n/alas/pull/2946)).
- **Full-height chat on iPhone.** The iPhone app's session screen drops the Transcript / Changes / Files tabs so the conversation takes the whole screen. Changes and Files open as pages from the toolbar (the ⋯ menu on a phone), and a “N files changed” pill over the composer, shown only when the worktree has changes, opens Changes ([#2970](https://github.com/mrmans0n/alas/pull/2970)).
- **A plainer Worktrees tab on iPhone.** The iPhone app's Worktrees tab is an edge-to-edge list with three-line rows: the branch with its line counts, the session a tap opens with a chip for what it needs (Approval, Input, Working, conflicts), then the machine, commits and age. The agent logo leads each row, and the machine shows nothing with one paired machine, its icon alone when no other machine uses that icon, or its icon and name when another does ([#2972](https://github.com/mrmans0n/alas/pull/2972)).
- **Pull requests, gg stacks and project icons in the iPhone Worktrees tab.** With a host on this version, a worktree row also shows what the Mac sidebar says under the branch: the shepherd's note on its pull request, worded as on the Mac (“ready to merge”, “needs you”), a gg stack's merged and total count, a main worktree's commits ahead and behind, and, while no session is open in it, the worktree's explanation ([#2973](https://github.com/mrmans0n/alas/pull/2973)). Project headers draw the project's own icon (letters, a symbol, an emoji or an image) as the Mac sidebar does; an older host keeps the initials tile ([#2974](https://github.com/mrmans0n/alas/pull/2974)).
- **Pull requests of a peer worktree.** For a paired host's worktree, with the host on this version, the review drawer has **Create PR**: an editor with title, description, **Create as draft** and the branch's commits, which the host creates with its own `gh` or `glab` login only while HEAD is still the commit you drafted on ([#2941](https://github.com/mrmans0n/alas/pull/2941)). Its **Generate** writes the title and description with the AI tool picked in the host's Settings › Changes ([#2968](https://github.com/mrmans0n/alas/pull/2968)). An open pull request gets **Merge**, which the host runs only if the request, its head and the working tree still match what you confirmed and which says when the merge was queued, and **Rerun failed checks** ([#2940](https://github.com/mrmans0n/alas/pull/2940)).
- **Artifacts tab for peer worktrees.** With a paired host on this version, a host worktree's right pane has the **Artifacts** tab after Files: it lists Published and Unpublished artifacts, opens one in the center and publishes a listed file ([#2948](https://github.com/mrmans0n/alas/pull/2948)); a row's menu has **Keep**, **Remove from Kept** and **Delete…** ([#2966](https://github.com/mrmans0n/alas/pull/2966)); and a published row's **Versions…** opens a sheet with every Version the host keeps and a picker by date, as does clicking a row whose file was deleted ([#2969](https://github.com/mrmans0n/alas/pull/2969)). Worktrees of SSH projects are refused.
- **Peer Commits catch up.** For a paired host on this version, the Commits header has the local base branch selector, and the host compares the worktree's commits, changed files and diffs against the branch you pick, kept per worktree until Alas quits ([#2937](https://github.com/mrmans0n/alas/pull/2937)). Commit rows show how long ago they were authored, and a **Load older** footer pages in 20 earlier commits at a time, dimmed and not editable ([#2939](https://github.com/mrmans0n/alas/pull/2939)).
- **More on a peer commit's menu.** A paired host's commit rows add **Copy GG-ID** for a commit in the worktree's gg stack and **Open Commit on Remote**, which links a commit ahead only once it's pushed ([#2955](https://github.com/mrmans0n/alas/pull/2955)); with the host on this version, a commit ahead on a branch that pushes to a fork links to the fork ([#2967](https://github.com/mrmans0n/alas/pull/2967)). On a headless host running this version, **Review Commit…** opens a review of the commit in a review tab ([#2943](https://github.com/mrmans0n/alas/pull/2943)).
- **Resolve a peer conflict in the merge editor.** On a headless host running this version, clicking a conflicted file in a host worktree's Conflicts list opens the three-way merge editor instead of the raw file with markers; Mark Resolved writes and stages the result on the host. Agent resolve isn't offered, and binary files still go through Use ours or Use theirs ([#2949](https://github.com/mrmans0n/alas/pull/2949)).
- **Peer worktree rows.** A paired host's idle worktree rows now show their diff stats and commit count, read from the host every 20 seconds while its page is in the sidebar, with any host version ([#2947](https://github.com/mrmans0n/alas/pull/2947)). With the host on this version, a row whose creation failed has **Retry Create** ([#2957](https://github.com/mrmans0n/alas/pull/2957)), and on a headless host a row's menu has **Stacked Diffs Mode** to set that worktree's own mode ([#2944](https://github.com/mrmans0n/alas/pull/2944)).
- **Peer files and tabs.** On a headless host running this version that lets this Mac edit its files, **File › Rename File…** moves the open host file, after its unsaved edits are saved, and reopens it at the new path ([#2958](https://github.com/mrmans0n/alas/pull/2958)), and the Run tab has **Edit** for a repository script in `.alas/scripts` (global scripts stay without it) ([#2956](https://github.com/mrmans0n/alas/pull/2956)). A paired host's tabs can be dragged into another order; the order holds on this Mac only, and host tabs and tabs opened on this Mac reorder among themselves ([#2959](https://github.com/mrmans0n/alas/pull/2959)).

### 🐛 Fixes

- **Codex session titles without workspace context.** A Codex session could take the `<alas-workspace-context>` preamble as its title; agent-reported titles now leave it out, and a title that was only context is ignored. Sessions that already stored such a title keep it until the agent sends a real one or you rename the session ([#2960](https://github.com/mrmans0n/alas/pull/2960)).
- **Nested folders in an SSH worktree's Files tab.** Expanding a folder below the top level toggled its icon but showed no children ([#2951](https://github.com/mrmans0n/alas/pull/2951)).
- **Comments on unchanged lines in stacked diffs.** In a review pane's stacked layout, clicking the gutter of an unchanged line below a replaced block now opens the comment composer ([#2962](https://github.com/mrmans0n/alas/pull/2962)).
- In the iPhone app's Worktrees tab, a row's machine name now starts right under the session title, whatever the machine's icon ([#2971](https://github.com/mrmans0n/alas/pull/2971)).

### 🏗️ Internal

- The Linux VM playbook's `alas-host-dev` rebuilds from scratch once when an interrupted build left objects missing, and its harness runs in CI ([#2945](https://github.com/mrmans0n/alas/pull/2945)).
- Fixed a SwiftFormat failure on `main` in the peer tab bar ([#2961](https://github.com/mrmans0n/alas/pull/2961)).
- Updated cryptography to 51.0.1 in the VM provisioning requirements ([#2942](https://github.com/mrmans0n/alas/pull/2942)).

## [0.24.16] - 2026-12-03

### ✨ Features

- **Agent review from a review tab.** A review tab's header has **Review with <reviewer>**, with a chevron to pick the agent and model: the agent reviews whatever the tab shows (a commit, a range, a branch, local changes, a pull request or a draft pull request) with the same reviewer settings and prompts as Ship's review before push, and refuses on SSH worktrees as Ship does. Findings land as agent-authored draft comments inline, the verdict shows in a banner with **Review again**, which sends the reviewer the findings still open with your replies and leaves out the ones you dismissed, and the publish confirmation pre-selects the agent's verdict where the provider allows it ([#2928](https://github.com/mrmans0n/alas/pull/2928)).
- **Alas Lite and wide Remote Web windows take the Mac app's shape.** The session opens as a tab over its toolbar, the panel sits beside the chat under the branch name with Changes, Files and Terminal in an icon rail at the window's edge (it stays when the panel is folded), the sidebar has its own toolbar for search, new session and hiding it, and the composer is one card with its controls under the prompt. Phones keep their layout ([#2927](https://github.com/mrmans0n/alas/pull/2927)).
- **A code editor for files on the web.** In Remote Web and Alas Lite, Edit opens the file in CodeMirror: syntax highlighting in the page's colours, line numbers, undo and redo, search and replace (Cmd/Ctrl+F), and Cmd/Ctrl+S to save. It loads the first time a file is edited; where it can't, the plain text box is still there ([#2925](https://github.com/mrmans0n/alas/pull/2925)).
- **Open files follow the host on the web.** In Remote Web and Alas Lite, a file open from a headless host's worktree shows its new text when it changes on the host. With unsaved edits, the editor keeps them and says the file changed ([#2921](https://github.com/mrmans0n/alas/pull/2921)).
- **Upstream and file history on the web.** In Remote Web and Alas Lite, an open file has History: the commits that touched it, each opening that commit's diff of the file. On a headless host, the Changes summary also shows the branch against its upstream as last fetched (↑ ahead, ↓ behind) ([#2914](https://github.com/mrmans0n/alas/pull/2914)).
- **Edit a commit message on the web.** In Remote Web and Alas Lite connected to a headless host, an expanded branch commit under Changes has Edit message: the host rewrites it and replays the commits above it, as the Mac's commit editor does ([#2915](https://github.com/mrmans0n/alas/pull/2915)).
- **Drop a file or a hunk from a commit on the web.** In Remote Web and Alas Lite connected to a headless host, an expanded branch commit's files have Drop…, and its diff has Drop hunk… on each hunk: after you confirm, the host rewrites the commit and replays the ones above it, as the Mac's commit editor does ([#2922](https://github.com/mrmans0n/alas/pull/2922)).
- **Resize shared terminals to your pane.** A paired Mac with keyboard control of another Mac's terminal can use **Resize to Pane** to set the shared grid to its own pane, while **Fit** still only changes the local font. On a host Mac, terminals a peer opens now show as tabs without taking focus, and **Resize to Pane** gives the grid back to the host's pane when the sizes differ ([#2929](https://github.com/mrmans0n/alas/pull/2929)).
- **Search a peer worktree.** With a paired host's worktree on screen and the host on this version, the search dialog opens from the Files toolbar or the usual shortcut and searches file names and contents on the host; results open as peer tabs, the Workspace and All repos scopes are off, and a content hit opens its file without jumping to the line yet ([#2930](https://github.com/mrmans0n/alas/pull/2930)).
- **Follow-ups from the peer Agents tab.** For a session on a paired host running this version, the Agents tab's Follow up box sends a prompt that the host takes right away or queues, showing sending, sent or failed ([#2919](https://github.com/mrmans0n/alas/pull/2919)).
- **Open a peer commit as a tab.** **Open Commit** in a paired host's Commits row opens a closable center tab with the commit's header, files and each file's diff, with Copy Commit SHA and the usual close commands ([#2920](https://github.com/mrmans0n/alas/pull/2920)).
- **Ignored files in the peer Files tab.** The peer Files tab gets the local **More options** menu with **Show ignored or excluded files**, sharing the local setting, when the host runs this version ([#2926](https://github.com/mrmans0n/alas/pull/2926)).
- **Hide sidebars from the review file rail.** The diff review file rail has the VM tab's **Hide sidebars** button, in commit, draft commit, review request, review changes and agent turn diff tabs; switching tabs brings the sidebars back ([#2933](https://github.com/mrmans0n/alas/pull/2933)).
- **Designed HTML artifacts.** Agents now get a design brief for HTML artifacts: a standalone page with its own background, a palette, typefaces and layout picked for the subject, readable contrast and a narrow layout, and a new version keeps the artifact's design unless you ask to change it. Visuals still follow the Alas theme ([#2935](https://github.com/mrmans0n/alas/pull/2935)).
- **Machine on its own line on iPhone.** In the iPhone app's Worktrees list grouped by project, a project on several machines shows each worktree's machine with its icon and full name on its own line, instead of a chip cut down beside the branch name ([#2938](https://github.com/mrmans0n/alas/pull/2938)).

### 🐛 Fixes

- **Repository hooks and run scripts on a Linux host without zsh.** An approved worktree-create hook, a run script or a worktree setup script never ran on a stock Ubuntu host, which has no `/bin/zsh`, and nothing said so: the host now runs them with zsh where it's installed, else bash, else sh ([#2923](https://github.com/mrmans0n/alas/pull/2923)).
- **Send the next queued item from the keyboard.** Control-Return didn't do it, because since macOS 15 the system uses that key to show a contextual menu. In an empty composer, the steer key (Option-Return, or Return when follow-ups steer by default) now sends the first Up next item right away ([#2932](https://github.com/mrmans0n/alas/pull/2932)).
- **Readable text after a chip on iPhone.** In the iPhone app's composer, text typed right after a chip, or after deleting one such as a leading `/ship`, keeps the composer's colour instead of turning near-black, which was unreadable in dark mode ([#2936](https://github.com/mrmans0n/alas/pull/2936)).
- The shepherd popover's **Recent activity** row now expands and collapses from anywhere on the row, not only its chevron ([#2934](https://github.com/mrmans0n/alas/pull/2934)).

### 🏗️ Internal

- Updated Electron to v45.6.1 ([#2931](https://github.com/mrmans0n/alas/pull/2931)).
- Added a Linux worktree VM playbook for developing Alas Lite and `alas-host` in this repository ([#2924](https://github.com/mrmans0n/alas/pull/2924)).

## [0.24.15] - 2026-12-03

### ✨ Features

- **Edit files on the web.** In Remote Web and Alas Lite, a file of the session's worktree has Edit: Save writes it only if nothing else changed it since it was opened, and keeps your text when something did. The Files list adds New file and New folder, and the web asks before closing an editor with unsaved changes, including when you reopen the session that is already open ([#2910](https://github.com/mrmans0n/alas/pull/2910), [#2912](https://github.com/mrmans0n/alas/pull/2912)).
- **gg stacks on the web.** Remote Web and Alas Lite show a session worktree's gg stack under Changes, with each entry's pull request, CI and approval, and run Sync, Rebase, Continue and Abort, land the stack up to a ready entry, and reorder it ([#2903](https://github.com/mrmans0n/alas/pull/2903)). Settings › Projects sets each project's gg mode to Auto, On or Off on hosts that support it, so a Linux host's worktrees can show their stacks ([#2907](https://github.com/mrmans0n/alas/pull/2907)).
- **Checkpoints on the web.** Remote Web and Alas Lite list a session's worktree checkpoints under Changes, save one, preview a restore and pick which files it puts back, delete one, and recover an interrupted restore ([#2890](https://github.com/mrmans0n/alas/pull/2890)).
- **Stashes on the web.** Remote Web and Alas Lite list the repository's stashes under Changes, stash the working tree with a message and untracked files, show a stash's files and diffs, and apply, pop or drop one ([#2894](https://github.com/mrmans0n/alas/pull/2894)).
- **Commit files on the web.** In Remote Web and Alas Lite, tapping a commit under Changes lists its files, and each file opens the diff the commit made to it ([#2897](https://github.com/mrmans0n/alas/pull/2897)).
- **Repository hooks from the web.** When a host asks for approval, creating a worktree in Remote Web or Alas Lite shows the repository's worktree-create hook with **Run it and create** and **Create without it**, instead of skipping the hook unasked. An approved script is not asked about again until it changes ([#2913](https://github.com/mrmans0n/alas/pull/2913)).
- **Peer workspace parity.** For a paired Mac's worktrees, sidebar rows show detached HEADs, Workspace checkout chips and shepherd notes; the Commits header shows the branch's PR/MR chip and CI, and commit rows can copy their SHA and, where the host serves commit details, their message; the tab bar gets the Run Script menu, the run pill and Close Other/All/Left/Right; and the right pane can copy a working-tree file's diff and shows the same toolbar text as a local worktree ([#2896](https://github.com/mrmans0n/alas/pull/2896), [#2900](https://github.com/mrmans0n/alas/pull/2900), [#2905](https://github.com/mrmans0n/alas/pull/2905), [#2911](https://github.com/mrmans0n/alas/pull/2911)).
- **Default model for new sessions.** Settings › Agents › Models has **New sessions start on**: a new session starts on that model, or on the first pinned one, unless a model was chosen for it explicitly. Forks and `/btw` side sessions keep their source's model, and a model the agent no longer lists is skipped ([#2904](https://github.com/mrmans0n/alas/pull/2904)).
- **Why a PR shepherd waits.** The PR popover's **Recent activity** says why the shepherd is waiting, such as a busy session, running checks or a pending retry. Review feedback held by a busy session shows how long it has waited, and after 15 minutes the badge asks for attention and one **Feedback waiting** notification goes out. gg stack shepherds don't report this yet ([#2916](https://github.com/mrmans0n/alas/pull/2916)).
- **No project by default.** The **No project** sidebar entry, for terminals and agent sessions in your home folder, is now on by default and its setting moved out of Debug. To hide it, turn off **Show “No project”** in **Settings → General → Sidebar** ([#2909](https://github.com/mrmans0n/alas/pull/2909)).
- **Repository checklist for Workspaces.** The Workspace editor lists the repositories at its location as checkboxes, keeps the checked ones in order under Selected, reorders them by dragging, and adds a filter when there are more than five ([#2898](https://github.com/mrmans0n/alas/pull/2898)).
- **Worktree VM cleanup.** Deleting a worktree removes its VMs from every path, including the CLI, remote clients, Workspace checkouts and worktree cleanup; the delete confirmation can keep them. Settings › Virtual Machines lists VMs left by deleted worktrees with Delete and Delete All…, and cleans up leftovers from interrupted resets separately ([#2891](https://github.com/mrmans0n/alas/pull/2891)).
- **App permissions in macOS VMs.** A project with a `.alas/vm/macos.yml` playbook can list apps in `.alas/vm/macos.grants` to grant them Accessibility, Screen Recording, Full Disk Access or Input Monitoring in its macOS worktree VMs. The grants are kept in the clean point, the project template and saved bases ([#2895](https://github.com/mrmans0n/alas/pull/2895)).

### 🐛 Fixes

- **gg Sync and Land on a Linux host.** They never ran and never finished: the host now starts gg's streamed commands so a Linux shell opens their launch gate, and with signals unblocked, so the wrapper sees its child exit and can be stopped ([#2908](https://github.com/mrmans0n/alas/pull/2908)).
- **Codex MCP tool cards.** With codex-acp 2.13, Codex `visual_show` calls are recognised as visual aids again instead of generic MCP cards, and Codex `session_new` cards link to the child session ([#2906](https://github.com/mrmans0n/alas/pull/2906)).
- **Worktree create scripts get 10 minutes.** Create scripts for worktrees and Workspace checkout members, local or over SSH, were stopped after 30 seconds, failing Workspace setup or silently cutting regular worktree setup short ([#2901](https://github.com/mrmans0n/alas/pull/2901)).
- **One row per new worktree behind a symlink.** A worktree created under a symlinked folder, such as the first one of a project whose worktree folder does not exist yet, no longer shows twice in the sidebar ([#2902](https://github.com/mrmans0n/alas/pull/2902)).
- **Menu commands follow a peer worktree.** While a paired Mac's worktree covers the center pane, New File, Save, Revert, New Worktree, Launch Agent and Run Script act on the host, and commands it can't serve are disabled instead of acting on the hidden local worktree ([#2888](https://github.com/mrmans0n/alas/pull/2888)).
- **Peer image prompts confirm.** A prompt with an image sent to a paired Mac's session no longer stays pending in the composer and transcript after the host has run it ([#2889](https://github.com/mrmans0n/alas/pull/2889)).
- **Peer terminals start at the right size.** On a Retina host, terminals that a paired Mac opens in hidden host tabs start with their full grid instead of about half as many columns and rows ([#2893](https://github.com/mrmans0n/alas/pull/2893)).
- Alas Lite on Linux and the web client now use the macOS Alas icon, including browser tabs, home screens and web notifications ([#2899](https://github.com/mrmans0n/alas/pull/2899)).
- The Agent Details sheet in Settings is capped in height and scrolls, so its title and buttons stay visible in shorter windows ([#2892](https://github.com/mrmans0n/alas/pull/2892)).

### 🏗️ Internal

- Updated SwiftTerm to 1.99.5 in the iPhone app and pinned Swift Crypto 5.2.0 in AlasCore and the iPhone app ([#2884](https://github.com/mrmans0n/alas/pull/2884), [#2886](https://github.com/mrmans0n/alas/pull/2886)).
- Updated MLX Swift to 0.33.0, MLX Swift LM to 3.33.0 and swift-transformers to 1.4.0 for on-device models ([#2885](https://github.com/mrmans0n/alas/pull/2885)).
- Updated Electron to v45.6.0 ([#2887](https://github.com/mrmans0n/alas/pull/2887)).
- Test source assertions now follow the gg launch-gate change and inspect the whole Files tab function ([#2917](https://github.com/mrmans0n/alas/pull/2917), [#2918](https://github.com/mrmans0n/alas/pull/2918)).

## [0.24.14] - 2026-12-02

### ✨ Features

- **Artifacts across clients and Machines.** Artifact cards now open on iPhone, the web and paired Macs, while agents and terminals on Machines or SSH Workspace Checkouts can publish, browse, keep and delete artifacts too ([#2867](https://github.com/mrmans0n/alas/pull/2867), [#2872](https://github.com/mrmans0n/alas/pull/2872)).
- **Claude's Artifact tool.** Claude sessions now enable Claude Code's shareable Artifact tools without opening the browser automatically, while keeping Alas artifacts as the default for local work ([#2868](https://github.com/mrmans0n/alas/pull/2868)).
- **Project Linux VM bases and Ansible playbooks.** Projects can save reusable Linux VM bases, provision macOS and Linux worktree VMs with per-guest Ansible playbooks, and declare sign-in steps that Alas checks after setup and on every start ([#2877](https://github.com/mrmans0n/alas/pull/2877), [#2881](https://github.com/mrmans0n/alas/pull/2881)).
- **Update a host from the web.** Remote Web and Alas Lite can show and update the connected `alas-host`; Linux updates reuse a process-wide network session so consecutive downloads do not crash the host, and restored sessions report missing adapters again after reconnecting ([#2882](https://github.com/mrmans0n/alas/pull/2882)).
- **Peer workspace parity.** Peer workspaces open diffs, files, file history and reviews as persistent tabs, show behind and upstream counts, badge Agent activity, and expose failed-worktree errors ([#2860](https://github.com/mrmans0n/alas/pull/2860), [#2874](https://github.com/mrmans0n/alas/pull/2874), [#2878](https://github.com/mrmans0n/alas/pull/2878), [#2879](https://github.com/mrmans0n/alas/pull/2879), [#2880](https://github.com/mrmans0n/alas/pull/2880)).
- **Curated agent models.** Pin, reorder and hide models per agent across composer, reviewer and schedule pickers, while preserving hidden models used by saved automation ([#2875](https://github.com/mrmans0n/alas/pull/2875)).
- **Smoother remote setup.** The web client explains an empty host and can install a missing managed adapter, while the Mac pairing dialog fills a valid link from the clipboard ([#2865](https://github.com/mrmans0n/alas/pull/2865), [#2871](https://github.com/mrmans0n/alas/pull/2871)).
- **Native Alas Lite window chrome.** Alas Lite places its window controls in the web client's top bar and keeps the application menu available from Alt ([#2870](https://github.com/mrmans0n/alas/pull/2870)).

### 🐛 Fixes

- **Former Workspaces keep their identity.** Deleting a Workspace now records it on surviving checkouts, so their kept artifacts stay with the Workspace's other kept artifacts ([#2869](https://github.com/mrmans0n/alas/pull/2869)).
- **Readable artifacts and clean folder projects.** Full HTML artifacts choose readable text on their own backgrounds, and starting a session or terminal in a folder project no longer changes a repository's `info/exclude` ([#2876](https://github.com/mrmans0n/alas/pull/2876)).

### 🏗️ Internal

- Socket test fixtures now report the failing operation and endpoint when a listener or client connection cannot be created ([#2873](https://github.com/mrmans0n/alas/pull/2873)).
- Updated the Python `cryptography` dependency to v51 ([#2883](https://github.com/mrmans0n/alas/pull/2883)).

## [0.24.13] - 2026-12-01

### ✨ Features

- **Artifacts.** Publish files from a session's artifacts folder as versioned transcript cards, browse published and working copies in the right rail, and keep or export artifacts beyond the lifetime of their worktree or Workspace Checkout ([#2847](https://github.com/mrmans0n/alas/pull/2847), [#2850](https://github.com/mrmans0n/alas/pull/2850), [#2856](https://github.com/mrmans0n/alas/pull/2856)).
- **Alas Lite for Linux desktops.** Releases now include Alas Lite, an Electron AppImage and `.deb` that opens a headless host's web client in its own desktop window ([#2855](https://github.com/mrmans0n/alas/pull/2855)).
- **Full worktree operations on the web.** Archive or delete a session's worktree, rename its branch, add or remove projects, control run scripts and their console, and merge or rebase with conflict resolution and continue, skip, or abort controls ([#2848](https://github.com/mrmans0n/alas/pull/2848), [#2852](https://github.com/mrmans0n/alas/pull/2852), [#2853](https://github.com/mrmans0n/alas/pull/2853)).
- **Faster remote prompts.** Phone and web transcripts show sent prompts before the host echoes them, prompts sent to busy sessions appear pending in the queue, and iPhone lists offline Macs alongside their worktrees instead of in a floating banner ([#2840](https://github.com/mrmans0n/alas/pull/2840), [#2841](https://github.com/mrmans0n/alas/pull/2841), [#2843](https://github.com/mrmans0n/alas/pull/2843), [#2846](https://github.com/mrmans0n/alas/pull/2846)).
- **Peer workspace parity.** Peer tabs, sidebar rows, Changes, project controls, collapsed rollups, and diff headers now more closely match local worktrees ([#2854](https://github.com/mrmans0n/alas/pull/2854), [#2857](https://github.com/mrmans0n/alas/pull/2857)).
- **Smarter composer and workflow feedback.** Narrow the web `@` picker to files, symbols, or sessions; autocomplete pull request, merge request, and issue references; show workflow phases and agents under their tool call; and recognize speed configuration as fast mode ([#2833](https://github.com/mrmans0n/alas/pull/2833), [#2835](https://github.com/mrmans0n/alas/pull/2835), [#2845](https://github.com/mrmans0n/alas/pull/2845), [#2851](https://github.com/mrmans0n/alas/pull/2851)).
- **Python environments.** Select a Python virtual environment per workspace for language-server features ([#2837](https://github.com/mrmans0n/alas/pull/2837)).

### 🐛 Fixes

- **Linux setup.** Alas Lite starts on stock Ubuntu and can relaunch for a LAN host, Linux guests no longer start a screen locker, and agent adapters fall back to `~/.local` when npm cannot write its global prefix ([#2858](https://github.com/mrmans0n/alas/pull/2858), [#2859](https://github.com/mrmans0n/alas/pull/2859), [#2866](https://github.com/mrmans0n/alas/pull/2866)).
- **Remote side questions and forks.** Copy failures now explain why the conversation could not be copied, and phone views show only a side question's own answer ([#2834](https://github.com/mrmans0n/alas/pull/2834), [#2842](https://github.com/mrmans0n/alas/pull/2842)).
- **Language-server roots.** LSP servers receive the project root as a workspace folder ([#2836](https://github.com/mrmans0n/alas/pull/2836)).
- **Window and rail layout.** The green traffic-light control enters full screen, and rail stages remain tall enough for their button gutter ([#2844](https://github.com/mrmans0n/alas/pull/2844), [#2849](https://github.com/mrmans0n/alas/pull/2849)).

## [0.24.12] - 2026-11-30

### ✨ Features

- **Review and ship from the web.** A full-scope browser can now comment on local diffs and send feedback to an agent; inspect pull request checks, shepherd status, threads, and diffs; reply, resolve, draft line comments, and submit reviews; stage or discard files and individual hunks; and commit, fetch, pull, or push worktree changes ([#2796](https://github.com/mrmans0n/alas/pull/2796), [#2804](https://github.com/mrmans0n/alas/pull/2804), [#2806](https://github.com/mrmans0n/alas/pull/2806), [#2814](https://github.com/mrmans0n/alas/pull/2814), [#2818](https://github.com/mrmans0n/alas/pull/2818), [#2820](https://github.com/mrmans0n/alas/pull/2820)).
- **More web tools.** On supported Mac app hosts, the web client can ask `/btw` side questions, request an on-device recap for an idle session when summaries are enabled, and have the configured AI tool draft a commit message ([#2821](https://github.com/mrmans0n/alas/pull/2821), [#2822](https://github.com/mrmans0n/alas/pull/2822), [#2825](https://github.com/mrmans0n/alas/pull/2825)).
- **More from iPhone.** On hosts that advertise support, iPhone can ask `/btw` side questions and use the host's configured AI tool to draft staged commit messages ([#2815](https://github.com/mrmans0n/alas/pull/2815), [#2819](https://github.com/mrmans0n/alas/pull/2819)).
- **Symbols in remote mentions.** With the app host's symbol index, phone and paired Mac viewers now get project functions and types in `@` suggestions and a dedicated Symbols scope ([#2823](https://github.com/mrmans0n/alas/pull/2823), [#2831](https://github.com/mrmans0n/alas/pull/2831)).
- **Plugin workspace footer.** Plugin API 19 can publish labels, meters, reset countdowns, and commands to a compact native footer that follows the selected project ([#2812](https://github.com/mrmans0n/alas/pull/2812)).
- **Richer agent feedback.** Claude command cards stream output while foreground commands run, supported tool calls link to their child sessions, and supported adapters can show each model's effort levels while keeping a compatible effort across a model switch ([#2805](https://github.com/mrmans0n/alas/pull/2805), [#2811](https://github.com/mrmans0n/alas/pull/2811), [#2816](https://github.com/mrmans0n/alas/pull/2816)).
- **Clearer policy and rate-limit states.** When a compatible Claude adapter reports a managed sideload refusal, MCP status explains the policy instead of offering an ineffective transport switch. Rejected limits with a structured reset time can hold the turn until that reset ([#2803](https://github.com/mrmans0n/alas/pull/2803), [#2813](https://github.com/mrmans0n/alas/pull/2813)).
- **Safer rewinds.** For an earlier message with a checkpoint, the edit confirmation can continue into the existing selective file-restore flow after the rewind succeeds ([#2824](https://github.com/mrmans0n/alas/pull/2824)).
- **Smoother composer.** The Mac composer now animates its height as a draft gains or loses lines ([#2829](https://github.com/mrmans0n/alas/pull/2829)).
- **Optional home-folder workspace.** A new off-by-default debug setting can pin a No project entry that starts terminals and agent sessions in the home folder ([#2827](https://github.com/mrmans0n/alas/pull/2827)).

### 🐛 Fixes

- **Review anchors.** Quoted local-diff comments on the Mac follow uniquely matching code after it moves, and Mac and iPhone labels show the relocated line ([#2794](https://github.com/mrmans0n/alas/pull/2794), [#2807](https://github.com/mrmans0n/alas/pull/2807)).
- **Subagent lifecycle.** A stop received while a child starts is applied before the child reads as ready, a child state sent after a load response stays live, and the short idle gap before a follow-up no longer emits an early extra finish ([#2799](https://github.com/mrmans0n/alas/pull/2799), [#2808](https://github.com/mrmans0n/alas/pull/2808), [#2809](https://github.com/mrmans0n/alas/pull/2809)).
- **Remote mentions.** SSH worktrees now list their files and reconstructed folders in the `@` picker ([#2810](https://github.com/mrmans0n/alas/pull/2810)).
- **Diff parsing.** Real hunk content beginning with `++` or `--` is no longer mistaken for file headers, so those lines stay visible and later line numbers remain aligned ([#2826](https://github.com/mrmans0n/alas/pull/2826)).
- **iPhone navigation and layout.** The tab bar stays hidden on pages pushed from a compact-width session, long list items show their final line, and the `/btw` sheet keeps its first row clear of the Close and Keep controls ([#2800](https://github.com/mrmans0n/alas/pull/2800), [#2828](https://github.com/mrmans0n/alas/pull/2828), [#2830](https://github.com/mrmans0n/alas/pull/2830)).
- **Visual hierarchy.** The turn card's Review changes button now uses the quieter secondary style ([#2817](https://github.com/mrmans0n/alas/pull/2817)).

### 🏗️ Internal

- Claude turn settling is inferred from the adapter version instead of the retired fork advertisement ([#2798](https://github.com/mrmans0n/alas/pull/2798)).
- CI runs AlasCore tests, the iOS build, and script harnesses alongside the main build path while keeping them in the Swift success gate ([#2802](https://github.com/mrmans0n/alas/pull/2802)).
- Both generated Homebrew casks now require macOS 15, with an isolated generator harness enforcing the requirement ([#2832](https://github.com/mrmans0n/alas/pull/2832)).

## [0.24.11] - 2026-11-28

### ✨ Features

- In local Project Settings, customize one macOS VM base per project and reuse it for new worktree VMs and Reset from scratch. Existing VMs, Linux VMs, and projects without a saved base keep their current behavior ([#2743](https://github.com/mrmans0n/alas/pull/2743)).
- When the installed `gg` supports `sync --rebase-if-needed`, Stack Ship and Sync stack preserve downstream commit SHAs after an unchanged parent lands and the next merge request still merges cleanly. GitLab also gains a separately confirmed Sync and land action, while stack shepherding waits for queued merges before asking an agent to fix or restack ([#2747](https://github.com/mrmans0n/alas/pull/2747), [#2749](https://github.com/mrmans0n/alas/pull/2749)).
- Fold each turn's recorded changes into one transcript line, then open every readable edit in the review diff surface with the configured code font, file sidebar, saved split mode, and labels for files edited more than once ([#2750](https://github.com/mrmans0n/alas/pull/2750)).
- For agents that advertise rewindable cursors, choose Edit message to cut the conversation back to a user message and return its text to the composer, or fork natively through a completed earlier turn. Files are not reverted, and shortened transcripts reach phone and peer followers as a reset ([#2751](https://github.com/mrmans0n/alas/pull/2751), [#2753](https://github.com/mrmans0n/alas/pull/2753), [#2789](https://github.com/mrmans0n/alas/pull/2789), [#2797](https://github.com/mrmans0n/alas/pull/2797)).
- On localhost or HTTPS, Remote Web can notify you when a session on the active host newly needs permission or an answer while the page is in the background. Notifications are opt-in, do not repeat while the same wait remains active, and open the session when clicked ([#2752](https://github.com/mrmans0n/alas/pull/2752)).
- For agents that support `session/options`, preview current models and thinking levels before any session has run in the New Project reviewer, Changes reviewer, and schedule editor. Supported choices are stored before the first `session/new`, delegated children can start with their chosen model and reasoning, and same-agent native forks keep the source session's options; unsupported choices keep the existing post-start path ([#2754](https://github.com/mrmans0n/alas/pull/2754), [#2757](https://github.com/mrmans0n/alas/pull/2757), [#2759](https://github.com/mrmans0n/alas/pull/2759), [#2791](https://github.com/mrmans0n/alas/pull/2791), [#2793](https://github.com/mrmans0n/alas/pull/2793), [#2795](https://github.com/mrmans0n/alas/pull/2795)).
- Press Control-Return in an empty or whitespace-only composer to send the next eligible Up next item immediately. Text in the composer and queues without an eligible visible item keep the existing key behavior ([#2764](https://github.com/mrmans0n/alas/pull/2764)).
- Hover over a paired Mac in the pager to see its connection, activity, and up to three waiting or working sessions, and optionally override its icon on this Mac. With no configured icon, Macs use their hardware type when known. The latest round-trip time updates every 10 seconds in the Mac hover card and iPhone or iPad Peers, while Remote Web shows it in Settings for hosts that support web ping ([#2742](https://github.com/mrmans0n/alas/pull/2742), [#2744](https://github.com/mrmans0n/alas/pull/2744), [#2746](https://github.com/mrmans0n/alas/pull/2746), [#2760](https://github.com/mrmans0n/alas/pull/2760), [#2762](https://github.com/mrmans0n/alas/pull/2762)).
- For agents that advertise MCP over ACP, serve the built-in Alas MCP server over the ACP connection using MCP 2026-07-28. Setup-time discovery and cancellation are handled before `session/new` completes, redelivered calls whose answer was lost do not run twice, visuals use an exact tool-call match when the agent supplies one, and an unavailable SSH relay offers Reconnect session ([#2761](https://github.com/mrmans0n/alas/pull/2761), [#2763](https://github.com/mrmans0n/alas/pull/2763), [#2781](https://github.com/mrmans0n/alas/pull/2781), [#2782](https://github.com/mrmans0n/alas/pull/2782), [#2787](https://github.com/mrmans0n/alas/pull/2787)).
- When a paired peer's saved routes fail, discover Tailscale candidates, verify each address with the paired key before sending the token, and remember the route that reconnects ([#2767](https://github.com/mrmans0n/alas/pull/2767)).
- From a root session, delegate work to a named agent or model, another worktree, or another Mac. In the All mention scope, type at least two characters after `@` to choose an available agent or model on Mac, iPhone, web, or a peer view; known children appear as live cards, local children can send explicit final reports, stopping the parent stops active children, and local children only auto-approve while a readable parent's Auto-run is on ([#2768](https://github.com/mrmans0n/alas/pull/2768), [#2770](https://github.com/mrmans0n/alas/pull/2770), [#2771](https://github.com/mrmans0n/alas/pull/2771), [#2773](https://github.com/mrmans0n/alas/pull/2773), [#2777](https://github.com/mrmans0n/alas/pull/2777), [#2779](https://github.com/mrmans0n/alas/pull/2779), [#2780](https://github.com/mrmans0n/alas/pull/2780)).
- At launch, refresh installed Alas agent-skill stubs when the bundled CLI reports them outdated. Missing, removed, conflicting, and isolated-profile skills remain untouched ([#2769](https://github.com/mrmans0n/alas/pull/2769)).
- Opt into Fast Android screen reads in Settings > Computer Use for Android 16 emulators; physical phones and other Android versions keep the stock reader. On the tested emulator fixture, median warm snapshots fell from 1,980 ms to 39 ms and median tap-to-diff time from 2,484 ms to 534 ms ([#2775](https://github.com/mrmans0n/alas/pull/2775)).
- From a running iOS simulator or Android device, choose Send to agent, freeze the frame, draw a crop, add a note, and send the overview and crop to an open agent chat in the worktree without sending input to the device ([#2790](https://github.com/mrmans0n/alas/pull/2790)).
- Use standard ACP session titles and authentication status when an agent advertises those capabilities but lacks Alas's richer extensions; adapters with the extensions keep their existing behavior ([#2785](https://github.com/mrmans0n/alas/pull/2785)).
- Use `alas-host` from Chrome or Chromium on a Linux desktop over loopback, with clearer Linux setup and install guidance. Browser pairings now have useful device names, repeat pairing replaces the old entry while preserving terminal permission, stale entries can be removed from `alas-host`, browser-created terminals take control on attach, and enabled systemd services restart after upgrades even if momentarily inactive ([#2733](https://github.com/mrmans0n/alas/pull/2733), [#2748](https://github.com/mrmans0n/alas/pull/2748)).

### 🐛 Fixes

- Polish the Remote Web desktop layout with a selected-row accent, clearer file and status hierarchy, non-zero-only line counts, ages in weeks, months, or years after two weeks, stronger table headers and diff comments, always-visible code-block scrollbars, deduplicated repeated status lines, and clearer unnamed tool cards ([#2728](https://github.com/mrmans0n/alas/pull/2728), [#2730](https://github.com/mrmans0n/alas/pull/2730)).
- Fill the sidebar agent card with its context grid and aligned legend, render GitHub alert blocks in the native transcript row without rewrapping finished messages, and size peer-machine tab markers to their names up to 120 points ([#2731](https://github.com/mrmans0n/alas/pull/2731), [#2732](https://github.com/mrmans0n/alas/pull/2732), [#2741](https://github.com/mrmans0n/alas/pull/2741)).
- Publish restricted ACP broker metadata, PID, and readiness files atomically so concurrent opens cannot read a partial document ([#2755](https://github.com/mrmans0n/alas/pull/2755)).
- Keep managed adapter updates running when you switch tabs, restore their progress when you return, and show an in-app success banner when an update finishes elsewhere ([#2766](https://github.com/mrmans0n/alas/pull/2766)).
- Keep inline charts and legends above following callouts, prevent the Mac composer from hanging when Return selects a setting, and let horizontal editor flings settle at the left edge without wobbling ([#2772](https://github.com/mrmans0n/alas/pull/2772), [#2774](https://github.com/mrmans0n/alas/pull/2774), [#2776](https://github.com/mrmans0n/alas/pull/2776)).
- Keep iPhone pull-request reviews responsive by parsing and hashing large diffs off the main thread. While a review is open, refresh comments every 10 seconds, and propagate sent marks plus Mac-side draft comment adds, edits, resolutions, dismissals, and deletions to paired devices ([#2783](https://github.com/mrmans0n/alas/pull/2783), [#2786](https://github.com/mrmans0n/alas/pull/2786), [#2788](https://github.com/mrmans0n/alas/pull/2788), [#2792](https://github.com/mrmans0n/alas/pull/2792)).

### 🏗️ Internal

- Fix the held-hello test fixture so an early release cannot strand ACP broker tests ([#2745](https://github.com/mrmans0n/alas/pull/2745)).
- Update tree-sitter-scala to 0.26.14, `@pierre/diffs` to 1.7.2 with a guarded highlighter-backend contract, `actions/setup-java` to v6, and the Rust toolchain to 1.100.1 ([#2758](https://github.com/mrmans0n/alas/pull/2758), [#2756](https://github.com/mrmans0n/alas/pull/2756), [#2778](https://github.com/mrmans0n/alas/pull/2778), [#2784](https://github.com/mrmans0n/alas/pull/2784)).

## [0.24.10] - 2026-11-24

### ✨ Features

- In Mac worktree chats, open a finished turn's recorded edits from its file count or file names in a read-only tab, even after later repository changes ([#2726](https://github.com/mrmans0n/alas/pull/2726)).
- Press Command-F in a review pane to search loaded text diffs and expanded context, then use Command-G or Shift-Command-G to move between matches ([#2714](https://github.com/mrmans0n/alas/pull/2714)).
- In the Agents tab, show live sessions' context, token, cost, effort, mode and plan details, label subagents with their reported configuration, and fold settled subagents behind Show done ([#2715](https://github.com/mrmans0n/alas/pull/2715)).
- Give paired Macs distinct owner-selected icons across Mac, iPhone and web, add one Mac sidebar page per paired Mac, and reorganize Remote settings by device type ([#2720](https://github.com/mrmans0n/alas/pull/2720)).
- Show host-generated turn captions above changed-file cards on iPhone, Remote Web and Mac peer sessions when Turn captions is enabled ([#2709](https://github.com/mrmans0n/alas/pull/2709)).
- Bring wide Remote Web layouts closer to the app with its diff and file styling, chat typography, branch treatment, quieter sidebar states and compact terminal rows ([#2712](https://github.com/mrmans0n/alas/pull/2712), [#2716](https://github.com/mrmans0n/alas/pull/2716)).
- Hide both sidebars or enter full screen from a running VM tab without changing saved pane visibility ([#2718](https://github.com/mrmans0n/alas/pull/2718)).
- Use agent and model chips in the schedule editor while preserving unavailable saved choices and clearing the model when the agent changes ([#2710](https://github.com/mrmans0n/alas/pull/2710)).
- Show agent logos and the shared model selector in code-review reviewer pickers ([#2725](https://github.com/mrmans0n/alas/pull/2725)).

### 🐛 Fixes

- Keep added and removed line backgrounds rectangular in iPhone and iPad transcript diffs while preserving each card's rounded outer corners ([#2717](https://github.com/mrmans0n/alas/pull/2717)).
- Keep the View menu's top-level item count stable as plugins start or stop, avoiding a macOS 26 menu-update crash ([#2711](https://github.com/mrmans0n/alas/pull/2711)).
- Reduce editor scroll stalls by reusing minimap bitmaps and avoiding repeated layout at the end of the file ([#2721](https://github.com/mrmans0n/alas/pull/2721)).
- Keep the Ship popover compact with long reviewer names and align its review switches consistently ([#2723](https://github.com/mrmans0n/alas/pull/2723)).
- Prevent Review before push from reporting that Alas is shutting down after a successful push ([#2724](https://github.com/mrmans0n/alas/pull/2724)).
- Polish Remote Web tool rows and Changes headings, and simplify the wide-screen terminal bar ([#2719](https://github.com/mrmans0n/alas/pull/2719)).
- Use host-neutral wording in Remote Web and explain how to pair with a headless `alas-host` ([#2727](https://github.com/mrmans0n/alas/pull/2727)).
- Preserve a run's published success or failure when its shell exits before Alas can attach.

### 🏗️ Internal

- Run Swift tests in three CI shards and cancel matching pull-request builds after merge ([#2713](https://github.com/mrmans0n/alas/pull/2713)).
- Share Swift and Remote Web wire fixtures to catch protocol drift in CI ([#2722](https://github.com/mrmans0n/alas/pull/2722)).
- Harden CI and test diagnostics around dependency downloads, result reads, stalls and subprocess cleanup.

## [0.24.9] - 2026-11-24

### ✨ Features

- Let an explicitly authorized Remote Web browser list, open, close, view, and control terminals for worktree sessions ([#2695](https://github.com/mrmans0n/alas/pull/2695)).
- Render Remote Web diffs with syntax highlighting, word-level changes, and split columns on wide windows, with a plain-row fallback when the rich renderer cannot load ([#2699](https://github.com/mrmans0n/alas/pull/2699)).
- Render GitHub-style `<details>` sections in agent messages as collapsible content on Mac, iPhone, iPad, peer sessions, and Remote Web ([#2697](https://github.com/mrmans0n/alas/pull/2697)).
- Give wide Remote Web windows a persistent three-pane desktop layout with collapsible, resizable panes whose state is saved locally ([#2700](https://github.com/mrmans0n/alas/pull/2700)).
- Save enabled Mac turn captions with their session and reuse them after relaunch while the turn's edit digest still matches ([#2703](https://github.com/mrmans0n/alas/pull/2703)).
- Open one diff or file and one terminal in tabs beside Chat on wide Remote Web windows while the right panel keeps its lists visible ([#2706](https://github.com/mrmans0n/alas/pull/2706)).
- Open a searchable Remote Web command palette with Ctrl/Cmd+K, and jump to sidebar sessions with Ctrl/Cmd+1–9 ([#2708](https://github.com/mrmans0n/alas/pull/2708)).
- Add an optional, off-by-default Review before push gate that reviews local commits before Ship pushes them and routes findings through the review pane and owning session ([#2705](https://github.com/mrmans0n/alas/pull/2705)).

### 🐛 Fixes

- Keep Land waiting while GitLab processes a queued merge train instead of reporting a false landing failure ([#2698](https://github.com/mrmans0n/alas/pull/2698)).
- On iPhone and iPad, align inline chips with surrounding text, scale them with Dynamic Type, and show full symbol names ([#2702](https://github.com/mrmans0n/alas/pull/2702)).
- On iPhone and iPad, label standalone agent thoughts as Thinking disclosures and reveal the full selectable thought when tapped ([#2704](https://github.com/mrmans0n/alas/pull/2704)).

### 🏗️ Internal

- Update the esbuild dependency used to generate committed Remote Web assets to 0.28.2 ([#2701](https://github.com/mrmans0n/alas/pull/2701)).
- Move pull-request CI to Xcode 27.2 and isolate native caches for cold linker coverage ([#2696](https://github.com/mrmans0n/alas/pull/2696)).
- Move nightly, macOS release, iOS release, What's New validation, and Homebrew verification jobs to Xcode 27.2 with toolchain-specific caches ([#2707](https://github.com/mrmans0n/alas/pull/2707)).
- Include licenses and conventional notice files for every package version in the bundled Remote Web diff renderer.
- Preserve fff target symbols on Xcode 27.2 so Intel release builds link a valid dynamic library.

## [0.24.8] - 2026-11-23

### ✨ Features

- On macOS 26 and later, use Liquid Glass for the agent and peer composer pills and the go-to-newest button ([#2685](https://github.com/mrmans0n/alas/pull/2685)).
- At browser widths of 900px or more, keep the remote web session list in a sidebar beside the open session ([#2686](https://github.com/mrmans0n/alas/pull/2686)).
- On iPhone, show the target agent and latest recorded non-failed handoff time for review comments sent to an agent, and note how many open comments were already sent ([#2687](https://github.com/mrmans0n/alas/pull/2687)).
- Let host owners authorize terminal protocol access per full-scope paired browser from Mac Remote settings or the `alas-host` CLI, with browser access off by default ([#2688](https://github.com/mrmans0n/alas/pull/2688)).
- Read default worktree VM creation and guest setup from `.alas/config.json` and `.alas/vm-setup.sh`, with per-project settings taking precedence ([#2689](https://github.com/mrmans0n/alas/pull/2689)).
- Add a persistent Group by Machine option that orders each project's sidebar worktrees by machine while preserving their existing order within each machine ([#2690](https://github.com/mrmans0n/alas/pull/2690)).
- On iPhone and iPad, present staged and unstaged files as one collapsible folder tree in Changes, with working-tree stage controls, aligned counts and statuses, and file-type icons ([#2691](https://github.com/mrmans0n/alas/pull/2691)).

### 🐛 Fixes

- On iPhone, let review diffs scroll beneath the action bar; on Mac, show a compact logo-based driver pill for identifiable agent sessions that aligns with portrait Dynamic Island simulators ([#2692](https://github.com/mrmans0n/alas/pull/2692)).
- Start new sessions directly in the current peer worktree without loading or offering other worktrees ([#2693](https://github.com/mrmans0n/alas/pull/2693)).

### 🏗️ Internal

- Add a model-comparison harness and document the decision to keep Qwen3 for next-prompt suggestions ([#2694](https://github.com/mrmans0n/alas/pull/2694)).

## [0.24.7] - 2026-11-22

### ✨ Features

- Render GitHub-style alerts and top-level `visual` and valid `chart` fences in agent messages in the web transcript, with a drawing placeholder for incomplete fences and code fallback for empty or invalid ones ([#2675](https://github.com/mrmans0n/alas/pull/2675)).
- On iPhone, open eligible GitHub or GitLab review requests from compatible hosts and review their diffs with inline threads, draft comments, replies, resolution, and review submission ([#2676](https://github.com/mrmans0n/alas/pull/2676)).
- Send open draft review comments from iPhone to an available agent chat for the same worktree through a compatible Alas app host ([#2677](https://github.com/mrmans0n/alas/pull/2677)).
- After a finished turn makes two or more edits, show its files and line totals beneath the answer in the web transcript and open selected files in Changes ([#2679](https://github.com/mrmans0n/alas/pull/2679)).
- Show multi-edit file summaries beneath finished answers when viewing peer sessions on Mac ([#2681](https://github.com/mrmans0n/alas/pull/2681)).
- On iPhone, keep quoted review comments with uniquely moved code, mark ambiguous matches as outdated, and improve the review screen's VoiceOver labels and structure ([#2682](https://github.com/mrmans0n/alas/pull/2682)).
- Redesign Settings > Plugins on Mac with Installed, Available, and Updates tabs, clearer status actions, and detail pages for installed plugins ([#2683](https://github.com/mrmans0n/alas/pull/2683)).
- On iPhone, group workspace checkout sessions under their workspace and, with a compatible local Mac host, switch Changes, Files, git, reviews, pull-request status, and runs between member repositories ([#2684](https://github.com/mrmans0n/alas/pull/2684)).

### 🐛 Fixes

- Keep the iPhone review screen's position when wrapping lines or jumping between files, refresh syntax colours after theme changes, preserve rejected comment text, and prevent duplicate Send to Agent requests ([#2678](https://github.com/mrmans0n/alas/pull/2678)).
- Default new local workspace checkouts under the configured Default clone folder, with their generated path following the shared branch name until edited manually ([#2680](https://github.com/mrmans0n/alas/pull/2680)).

### 🏗️ Internal

- Default manual iOS TestFlight dispatches to nightly versioning while keeping reusable workflows and release tags on their explicit settings ([`b058180`](https://github.com/mrmans0n/alas/commit/b058180342c1bc6bd9fc645536a0fb2ff1f973a8)).

## [0.24.6] - 2026-11-22

### ✨ Features

- When Alas detects a managed Codex policy blocking its MCP server, steer affected sessions to the bundled `alas` CLI instead of missing tools, and offer optional agent skills for CLI-based reviews, delegation, previews, computer use, and devices ([#2639](https://github.com/mrmans0n/alas/pull/2639)).
- Show Mac-style chips for slash commands, skills, mentions, code-host references, and pasted text in the iPhone and iPad composer and transcript, and in Mac peer sessions ([#2632](https://github.com/mrmans0n/alas/pull/2632)).
- Accept plans and answer eligible single-choice questions directly from iPhone and iPad notifications after unlocking the device ([#2641](https://github.com/mrmans0n/alas/pull/2641)).
- On iPhone and iPad, choose whether Changes compares against the Mac's setting, the base branch, or the branch upstream ([#2642](https://github.com/mrmans0n/alas/pull/2642)).
- Browse a file's commit history on iPhone and iPad, then open the commit review focused on that file ([#2643](https://github.com/mrmans0n/alas/pull/2643)).
- Take a photo from the composer and attach it to a prompt on iPhone or iPad ([#2645](https://github.com/mrmans0n/alas/pull/2645)).
- Show the agent or recognised developer tool running in a focused terminal pane, and use it in synced terminal tab titles when available ([#2646](https://github.com/mrmans0n/alas/pull/2646)).
- Show a session's goal, state, and token use on iPhone and iPad, and generate an on-device recap of recent context on compatible Apple Intelligence devices ([#2647](https://github.com/mrmans0n/alas/pull/2647), [#2648](https://github.com/mrmans0n/alas/pull/2648), [#2655](https://github.com/mrmans0n/alas/pull/2655)).
- Open and manage the Mac's draft review comments from iPhone and iPad, including editing, resolving, dismissing, deleting, and adding file-level comments inside an existing review ([#2644](https://github.com/mrmans0n/alas/pull/2644)).
- Render `visual` fences as inline visual aids on Mac, iPhone, and iPad, retain snapshots for paused visuals, and add themed offline stats, timelines, flows, callouts, and tables ([#2656](https://github.com/mrmans0n/alas/pull/2656), [#2657](https://github.com/mrmans0n/alas/pull/2657), [#2662](https://github.com/mrmans0n/alas/pull/2662), [#2666](https://github.com/mrmans0n/alas/pull/2666)).
- See each session's MCP servers and warnings from the iPhone composer ([#2658](https://github.com/mrmans0n/alas/pull/2658)).
- Read, reply to, resolve, and reopen GitHub or GitLab review threads from iPhone when the provider and signed-in account allow it ([#2661](https://github.com/mrmans0n/alas/pull/2661)).
- Submit eligible pull or merge request reviews from iPhone with comments, approvals, or change requests ([#2665](https://github.com/mrmans0n/alas/pull/2665)).
- Review a change in one continuous scroll on iPhone and iPad, with a file strip, sticky headers, viewed marks, folding, and lazy-loaded diffs ([#2669](https://github.com/mrmans0n/alas/pull/2669)).
- Comment on a line or range while reviewing local changes on iPhone and iPad, using tap or drag selection, with comments shown beneath their lines ([#2674](https://github.com/mrmans0n/alas/pull/2674)).
- Render `chart` fences natively on Mac, iPhone, and iPad, with bar, horizontal-bar, and line charts plus values on hover or tap ([#2671](https://github.com/mrmans0n/alas/pull/2671), [#2673](https://github.com/mrmans0n/alas/pull/2673)).
- Render GitHub-style notes, tips, and warnings as native transcript alerts on Mac, iPhone, and iPad ([#2667](https://github.com/mrmans0n/alas/pull/2667)).
- After a finished turn makes two or more edits, show its files and line totals beneath the answer on Mac, iPhone, and iPad, with optional on-device captions on supported Macs ([#2670](https://github.com/mrmans0n/alas/pull/2670), [#2672](https://github.com/mrmans0n/alas/pull/2672)).
- Keep suggested prompts in a compact inline Use pill that leaves more room for iPhone and iPad composer controls ([#2660](https://github.com/mrmans0n/alas/pull/2660)).

### 🐛 Fixes

- Keep iPhone transcript rows steady during fast scrolling and beneath the navigation and composer bars ([#2659](https://github.com/mrmans0n/alas/pull/2659), [#2663](https://github.com/mrmans0n/alas/pull/2663)).
- Clear stale browser-wait cards when affected Codex turns end so next-prompt suggestions can resume ([#2668](https://github.com/mrmans0n/alas/pull/2668)).

### 🏗️ Internal

- Make host-socket and scheduled-session tests tolerate CI contention ([#2640](https://github.com/mrmans0n/alas/pull/2640), [#2649](https://github.com/mrmans0n/alas/pull/2649)).
- Retry transient dependency fetch failures in zmx builds used by Linux packaging and macOS release bundles ([#2650](https://github.com/mrmans0n/alas/pull/2650)).
- Extend preview fixture time limits under CI contention without changing the production startup timeout ([#2651](https://github.com/mrmans0n/alas/pull/2651)).
- Update the `notify` dependency to 9.0.0 ([#2652](https://github.com/mrmans0n/alas/pull/2652)).
- Fix isolated-profile design captures so the CLI addresses the seeded session ([#2654](https://github.com/mrmans0n/alas/pull/2654)).
- Update remote capability expectations for phone review threads ([#2664](https://github.com/mrmans0n/alas/pull/2664)).

### 📚 Docs

- Refresh the README's feature list and screenshots ([#2653](https://github.com/mrmans0n/alas/pull/2653)).

## [0.24.5] - 2026-11-20

### ✨ Features

- For worktrees with multiple open sessions, show one row per session on iPhone and iPad, with attention-first ordering, delegated sessions placed under their parent, and an expandable remainder ([#2625](https://github.com/mrmans0n/alas/pull/2625)).
- Name new branches from the first prompt and request next-prompt suggestions from the paired Mac app on iPhone and iPad ([#2627](https://github.com/mrmans0n/alas/pull/2627)).
- Open visible terminals for runs launched from iPhone or iPad and post local notifications when the paired host confirms success or failure ([#2628](https://github.com/mrmans0n/alas/pull/2628)).
- Suggest commit messages on compatible Apple Intelligence devices ([#2624](https://github.com/mrmans0n/alas/pull/2624)).
- Open transcript links and links from Markdown file previews in an in-app browser when they match a running Alas script in the same worktree ([#2634](https://github.com/mrmans0n/alas/pull/2634)).
- Show an online Mac app's run failures, conflicts, failed agents, and unreachable hosts in the iPhone Inbox, and dismiss the same stored item from either device ([#2626](https://github.com/mrmans0n/alas/pull/2626)).
- Show injected Ship and review instructions as cards on iPhone and iPad, with shepherd status, controls, pull request details, and stack progress ([#2635](https://github.com/mrmans0n/alas/pull/2635)).
- Add Mac Inbox push notifications and a background Dismiss action for relays with Inbox support deployed ([#2638](https://github.com/mrmans0n/alas/pull/2638)).
- Reach every built-in Alas MCP tool from the `alas` CLI, add dedicated commands for PRs, stacks, VMs, and visual previews, and choose per agent which tool groups load through MCP ([#2637](https://github.com/mrmans0n/alas/pull/2637)).
- Guide Computer Use permission setup with a drag-to-System Settings panel ([#2633](https://github.com/mrmans0n/alas/pull/2633)).

### 🐛 Fixes

- Let iPhone transcripts scroll beneath the tab picker and composer while keeping the first and last rows clear of those controls ([#2623](https://github.com/mrmans0n/alas/pull/2623), [#2631](https://github.com/mrmans0n/alas/pull/2631)).
- Read long questions and requests in full and show sessions waiting for a typed reply in the iPhone Inbox ([#2629](https://github.com/mrmans0n/alas/pull/2629)).
- Restore closed-session and copy actions to the long-press menu for iPhone worktree rows ([#2630](https://github.com/mrmans0n/alas/pull/2630)).
- Retry local session archival when a concurrent attach rotates its lease, and make the socket-close test wait for observable EOF ([#2636](https://github.com/mrmans0n/alas/pull/2636)).

## [0.24.4] - 2026-11-20

### ✨ Features

- Bring more iPhone session parity with sorting, reconnect banners, delegated-session links, mention scopes, `/ship`, auto-run controls, and path and branch copy actions (#2610).
- Stack running simulators, Android devices, and worktree VMs in the Devices rail, with per-device controls and center-tab transfer (#2613).
- Stage, unstage, and discard individual hunks from the iPhone app (#2616).
- Add initial support for sharing physical USB Android devices over paired Tailscale connections, with per-pairing View or Control grants, ticketed H.264 transport, takeover, and agent hand-back (#2618).
- Copy, quote, and select text from transcript messages on iPhone (#2619).
- Add file search, image and Markdown previews, syntax-coloured source, and larger non-wrapping hunk controls to iPhone Files (#2621).
- Show idle agent badges on worktree rows and add hover cards with session status and details (#2622).

### 🐛 Fixes

- Restore iPhone control after reopening a session and preserve the first prompt queued during takeover (#2611, #2612).
- Keep the first characters visible when opening files with line numbers enabled (#2614).
- Show progress for slow iPhone session actions and avoid implying that another device holds the session (#2615).
- Release removed iPhone host listeners only after listener-map access ends, addressing a suspected exclusivity crash (#2620).

### 🏗️ Internal

- Update `tree-sitter-php` from 0.25.1 to 0.25.2 (#2617).

## [0.24.3] - 2026-11-19

### ✨ Features

- Render full plan documents and open transcript file links in the iPhone and iPad file viewer (#2588).
- Show answered questions, outcomes, and failure incidents as Mac-style cards in iPhone and iPad transcripts (#2589, #2594).
- Show a running command's live terminal output in its iPhone and iPad tool card (#2596, #2599).
- Keep the chosen Mac and branch-naming rules when creating a mobile worktree, then open its transcript immediately while setup finishes (#2600).
- Preserve oversized tool-generated images as fetchable attachments so they appear in iPhone and iPad transcripts (#2602).
- Show subagent cards on iPhone and iPad, open live child transcripts, and identify delegated sessions by their parent (#2603, #2604).
- Keep agent issues visible above the mobile composer, install missing managed adapters, show quota-only usage, keep requests visible on every tab, and attach pasted images (#2606).
- Show live VM and device activity, stack shipping progress, and shepherd state directly on Mac sidebar worktree rows (#2605).
- Drill into commit files from the iPhone and iPad Changes tab and view syntax-coloured, add/delete-tinted diffs (#2607).
- Close, reopen, or archive sessions and rename, archive, or delete their worktrees from iPhone and iPad, with capability and stale-lineage safeguards (#2608).
- See pull request status and checks, and run, restart, or stop worktree scripts from iPhone and iPad (#2609).

### 🐛 Fixes

- Give folder and detached worktrees a name on iPhone and iPad when no branch is reported (#2590).
- Treat an empty Android device clipboard as empty text instead of a connection failure (#2591).
- Keep a commit's GG-ID when Edit Commit… saves a message where git-gud wrote GG-ID and GG-Parent as separate paragraphs (#2593).
- Prevent transcript rows from crashing after their controller is released on iPhone and iPad (#2598).

### 🏗️ Internal

- Update the Erlang and C# tree-sitter grammars (#2592, #2595).
- Upload nightly iOS builds to TestFlight for internal testers when mobile inputs change (#2597).
- Generate release-specific TestFlight notes from immutable tagged content.
- Repair timing-sensitive CI tests across Rust, Swift, Linux, and host integration suites (#2601).

## [0.24.2] - 2026-11-18

### ✨ Features

- Hide the setup-only main worktree for every linked Machine checkout, whether Alas cloned it, found it, or the user chose it (#2571).
- Group a repository's worktrees across paired machines on iPhone and iPad, with Machine/Project grouping and per-machine filtering (#2573, #2578).
- Show Mac-style tool-call cards on iPhone and iPad, including parsed diff hunks, file-edit previews, status and duration, expandable output, and images (#2576).
- Start a session from a project header on iPhone and iPad, preset to the most recently used online machine and newest worktree (#2579).
- Use merge commits for eligible git-gud stack landings and protect queued merges from rebase, sync, and restack pushes (#2581).
- Syntax-highlight fenced code blocks on iPhone and iPad with Mac theme colours, language labels, and Copy (#2584).
- Render nested lists, task lists, and tables on iPhone and iPad with source numbering, accessibility labels, and horizontal scrolling for wide tables (#2585).
- Add Mac-style syntax colours to diff hunks on iPhone and iPad (#2586).
- Render closed Mermaid fences on iPhone and iPad with light and dark themes, bounded rendering, failure fallback, and tap-to-view (#2587).

### 🐛 Fixes

- Prevent codex-acp 2.7+ role tokens such as `default` from replacing subagent task labels (#2570).
- Keep the Mac right-pane icon rail visible beside the Devices toolbar and let the device chip truncate in narrow panes (#2582).

### 🏗️ Internal

- Give time-limited AlasCore tests five minutes so parallel runs do not trip one-minute limits while retaining the ten-minute stall watchdog (#2572).
- Move shared tool-call presentation and diff parsers into AlasRemoteKit (#2574).
- Update tree-sitter-proto to 0.6.1 (#2577).
- Stabilize the closed-pipe test under parallel Linux spawning (#2580).
- Move syntax highlighting and symbol extraction to the shared AlasHighlight module for Mac and mobile (#2583).
- Prevent verbose AlasCore tests from backpressuring CI logs while retaining complete failure diagnostics.

## [0.24.1] - 2026-11-17

### ✨ Features

- Show iPhone worktrees as attention-first rows that match the Mac sidebar (#2565).
- Slim iOS simulators with simslim while keeping Store and web services available (#2562).
- Filter the device switcher, see running devices first, and boot devices in place (#2567).
- Join the iPhone TestFlight beta from Remote settings (#2560).
- Record and replay Maestro-compatible device flows and simulate GPS routes (#2557).
- Open transcript images in a full-screen viewer on iPhone and iPad (#2558).
- Fold iOS transcript activity into the same compact groups as the Mac (#2554).
- Configure Android devices and inspect their logs (#2552).
- Send activity-fold metadata and message times to remote transcripts (#2551).
- Install `alas-host` on Linux with one command (#2546).
- Drive Android devices with agent device tools (#2545).
- Fold Machine checkouts in phone and peer views (#2541).
- Keep the Inbox beside its session on iPad (#2540).

### 🐛 Fixes

- Keep the older-runtimes toggle beside the iOS groups it expands (#2569).
- Serve terminals to phones paired before device-kind negotiation was added (#2566).
- Let wide visual aids scroll horizontally on iPhone and iPad (#2563).
- Show newly created mobile sessions before the next host refresh (#2564).
- Start Codex when lifecycle hooks report warnings but no errors (#2559).
- Deduplicate Inbox requests across paired hosts (#2556).
- Restart headless peers after updates (#2549).
- Forward small standard-input payloads without a dispatch thread (#2544).
- Support the SwiftTerm 1.99.3 build plugin on iOS (#2543).

### 🏗️ Internal

- Run ForkWatch stress tests off the cooperative pool (#2568).
- Repair process and device-flow replay flakes in CI (#2561).
- Support Swift Crypto 5 (#2555).
- Update Fastlane to 2.242.0 (#2553).
- Detect and fail stalled AlasCore test runs (#2550).
- Move transcript activity folding into AlasRemoteKit (#2547).
- Publish the iOS app to TestFlight from release CI (#2542).

## [0.24.0] - 2026-11-16

### ✨ Features

- Set up a machine on first use by finding or cloning the project's checkout before creating a worktree (#2539).
- Ship a session's pull request from iPhone or iPad and control its shepherd from the session screen (#2537).
- Run Alas on iPad with sessions beside their worktree list (#2531).
- Check and push a base branch before creating a worktree on another machine (#2536).
- Stage, commit, and sync a session's worktree from iPhone or iPad (#2533).
- Choose whether a new worktree runs on this Mac or a paired machine (#2534).
- View and control a worktree's terminals from iPhone or iPad (#2530).
- View and control Android devices from the Devices tab (#2528).
- Install, package, and update `alas-host` on Linux (#2527).
- Choose which alerts each Mac sends and receive alerts when turns finish (#2526).
- Give linked SSH projects their local project's settings (#2525).
- Run `alas-host` on Linux (#2517).
- List linked SSH projects under their local project throughout the app (#2520).
- Change Simulator accessibility settings and inspect accessibility elements in an overlay (#2521).
- Send iOS push notifications when a session needs input or permission (#2515).
- Show lifecycle hook states for agents in persistent SSH terminals (#2513).
- Fold linked SSH projects into their local project's sidebar group (#2516).
- Link SSH projects to a matching local project (#2508).
- Hold agent device calls while the user controls a worktree VM (#2507).
- Return changed text, screenshots, and other results after agent Simulator actions (#2501).
- Manage SSH machines in Settings (#2503).
- Run chat-agent schedules for SSH projects (#2505).
- Add Changes, Files, visual aids, new sessions, and a cached session list to the iOS app (#2496).
- Show a host shepherd's switches and actions in the review drawer (#2502).
- Offer Shepherd in an eligible host worktree's review drawer (#2499).
- Show a host's Ship and shepherd turns as cards on the Mac (#2497).
- Land and reorder a host's gg stack from the Mac (#2495).
- Compose and queue prompts, answer requests, and change session settings from iPhone or iPad (#2492).
- Sync, rebase, continue, and abort a host gg stack from the Mac (#2493).
- Show a host worktree's gg stack in the Changes tab (#2491).
- Run `/ship` in host sessions and adopt the branch's open pull request (#2490).
- Set a host project's gg mode from the Mac (#2489).
- Pair the iOS app with Macs or hosts, list sessions, and open live transcripts (#2482).
- Add the native iOS app target and a large-transcript performance prototype (#2480).
- Start new worktree VMs from a reusable per-project template (#2477).
- Rotate and record Simulators, and hide device tools when agent control is disabled (#2478).
- Copy and paste Unicode text through the Simulator clipboard (#2473).
- Select any file from the chat attachment picker, attaching supported media and inserting other files as references (#2474).

### 🐛 Fixes

- Group mobile worktrees by their owning host and deduplicate direct and relayed reports (#2538).
- Fade the transcript beneath its toolbar and keep inactive stage controls readable (#2532).
- Lead with sessions that need attention in the sidebar, approval card, right pane, and composer footer (#2524).
- Update `rusqlite` to 0.43 (#2518).
- Prevent listener starvation and repair timing-sensitive fixtures (#2519).
- Detect agents in persistent SSH terminals without offering local hook installation (#2510).
- Detect Claude Code and Codex running in persistent local terminals (#2506).
- Leave gg stacks without reviews out of remote stack inventory (#2504).
- Show the full branch name where it matters and improve hover, secondary text, and icon contrast (#2500).
- Clarify section hierarchy, failure states, approval cards, and light-mode selection contrast (#2498).
- Show short line counts in the working tree to match the sidebar (#2494).
- Apply the configured branch prefix to worktrees created on a peer (#2488).
- Group the composer footer by job, with input tools on the left and turn settings in one tray (#2481).
- Use one compact stat format per sidebar row and remove the redundant diff bar (#2479).
- Prevent topology refresh crashes when symlink aliases resolve to the same directory (#2476).
- Show Ship's loading row as soon as the session accepts the prompt (#2472).

### 🏗️ Internal

- Refine the iOS session, Changes, and new-session screens (#2529).
- Add a script that archives and uploads the iOS app to TestFlight (#2523).
- Update Node.js to 26 (#2522).
- Build the ACP, session, and agent modules on Linux (#2514).
- Build the platform, feature, integration, and code modules on Linux (#2512).
- Plan Linux support and make the lowest-level modules build on Linux (#2509).
- Extract an iOS-buildable `AlasRemoteKit` package (#2475).
- Update `tree-sitter-scala` to 0.26.13 (#2471).

## [0.23.7] - 2026-11-13

### ✨ Features

- Show each landed stack entry and explain what a background `stack_ship` completed (#2459).
- Chain folders in the composer's `@` picker with Tab navigation, breadcrumbs, and path-segment fuzzy matching (#2460).
- Ship, resume, and stop a host session's shepherd from a paired Mac (#2463).
- Show prompt attachments in the native paired-session transcript (#2464).
- Let each agent name the built-in Alas MCP server and explain when Codex managed requirements block it (#2466).
- Stream Simulator logs, filter them by level or process, and open symbolicated crash reports from the Devices tab (#2467).
- Run terminal-agent schedules in headless-host consoles that paired Macs can inspect (#2470).

### 🐛 Fixes

- End a child request when its JSON-RPC transport terminates before session startup records it (#2457).
- Size code hovers to their text and keep disabled dialog actions legible (#2458).
- Collapse blocked gg actions into one notice and use consistent composer chip labels (#2461).
- Keep the `@` picker highlight on the top result while results stream in (#2465).
- Raise dim and faint theme text one step for more legible secondary labels (#2469).

### 🏗️ Internal

- Repair lifecycle races and timing-sensitive CI fixtures (#2462).
- Update the Rust toolchain to 1.100.0 (#2468).

## [0.23.6] - 2026-11-12

### ✨ Features

- Apply the density-aware `DesignScale` to the diff and image diff views (#2433), peer sidebar (#2440), checkout details and VM tab (#2447), Devices tab (#2452), and run reports, web previews, and run-script dialogs (#2453).
- Preserve answered agent questions in transcript cards, including custom answers and skipped or cancelled outcomes, while excluding secret values (#2434).
- Expand the experimental Simulator workflow with appearance, text, privacy, location, push, and URL controls, plus automatic app installation and launch for successful run scripts that declare `# alas-app:`; agent control remains disabled by default (#2436).
- Update Homebrew-installed paired hosts from Alas and surface version-aware update reminders in the Inbox (#2437, #2449).
- Add transcript cards when a shepherded pull request or gg stack reaches a terminal outcome (#2444).
- Show a prompt's attached images as tappable thumbnails in the phone web client (#2450).
- Suggest editable, low-risk answers when an assistant ends with a preference question, while abstaining from unknown personal facts and consequential consent (#2456).

### 🐛 Fixes

- Lower stale full-access device grants when a host re-pairs for delegation, and close peer sockets that stop answering liveness pings (#2431, #2432).
- Allow approved plugin command declarations to contain arguments up to 16 KiB so MR Inbox's GraphQL query no longer prevents installation, and show plugin installation, update, and removal failures as separate warnings (#2445).
- Keep `stack_ship` and `pr_status` within agent tool deadlines by reporting progress while slow gg work continues in the background (#2448).
- Update Cua Driver to 0.46.1, restore reliable replace typing, prompt when only a Linux guest's driver is stale, and click visible Linux references by position to avoid modal accessibility lockups (#2441, #2443, #2454).
- Move provider and account status out of the composer control cluster, and make chat hover cards and pickers honor Compact density (#2451, #2455).

### 🏗️ Internal

- Update the bundled zmx to v1.0.1 and Zig 0.17 without changing the frozen v1 wire protocol (#2439).
- Update `rusqlite` to 0.42 and refresh the bundled SQL and Scala tree-sitter grammars (#2435, #2438, #2446).

## [0.23.5] - 2026-11-10

### ✨ Features

- Install and launch simulator-built apps from agent tools or by dropping an `.app`; device calls now wait for manual simulator control to end before timing out (#2412).
- Offer a **Paste image** shortcut when the clipboard contains a bitmap, without reading clipboard contents during detection (#2423).
- Apply the density-aware `DesignScale` to the gg screens (#2411), remote screens (#2413), code editor screens (#2419), plugin screens (#2422), Attention inbox (#2424), update sheets and What's New card (#2425), and diff review views (#2427).

### 🐛 Fixes

- Judge child-agent plan reviews against the child's own plan revisions and context resets (#2414).
- Detect incomplete ACP adapter native payloads and offer a clean reinstall locally or over SSH (#2415).
- Label each file above its diff in the remote web view and side-question approvals (#2416).
- Let the local transcript and composer grow to 960 points on wide panes again (#2417).
- Delete staged chat attachments when their worktree is deleted, while keeping attachments for archived worktrees (#2418).
- Run gg, git, and code-host CLIs with the login shell's environment so stack syncs can use variables such as `ANDROID_HOME`, and show gg's sync error instead of a generic error code (#2428).
- Restore sidebar hover controls, including the new-worktree button, when lazy rows reappear after scrolling (#2429).

### 🏗️ Internal

- Update the `tree-sitter-sequel` SQL grammar to 0.3.12 (#2420).
- Update the `tree-sitter-scala` grammar through 0.26.11 (#2421, #2430).

## [0.23.4] - 2026-11-09

### ✨ Features

- Let agents delegate child sessions to paired Macs and headless hosts, including inbound-only Macs, with per-peer consent, verified worktree bases, outage-aware waiting, and durable results returned to the parent (#2363, #2388).
- Attach PDFs for supported Claude sessions from the composer, with per-message limits, visible refusal reasons, and prompt-size checks before destructive send actions (#2367).
- Replace the experimental Device panel with a Devices tab for iOS simulators and worktree VMs, including simulator controls, screenshots, and driver handoff. Simulator support requires Xcode; agent control stays opt-in and uses private APIs validated with Xcode 26.6, with no Android or physical-device support (#2368).
- Show richer permission reasons and option details, mark adapter-recommended models and reasoning effort, open agent skill files, and run negotiated command actions such as `/plan` (#2373, #2379, #2390).
- Install missing managed adapters during SSH host setup or directly from a paired Mac, then reconnect the affected session (#2375, #2378).
- Bring host worktrees' Changes tabs in line with local worktrees, with the shared Prepare workflow, unified history, and automatic refreshes (#2376).
- Add Comfortable and Compact interface density options and apply the shared typography, spacing, radius, and control scale across the sidebar, chat, right pane, dialogs, Settings, center pane, review chrome, and shared search and controls (#2381, #2382, #2383, #2391, #2395, #2396, #2400, #2401, #2402, #2403, #2406, #2408).
- Expose native gg stack inventory and Alas's native sync, rebase, and landing workflows to plugins, with ownership and fresh-state checks before mutations (#2389).
- Restore ACP sessions held only by a remote agent while preserving replayed history and child-session context (#2397).
- Show diff totals once in the Changes tab, keeping the branch name, Working Tree totals, and per-file totals readable (#2398).
- Use agent-provided next-prompt suggestions when supported, while keeping the on-device model for other sessions (#2404).
- Render transcript images and Mermaid diagrams inline across local, SSH, peer, and browser sessions, and open images in a zoomable viewer. Transcript paths may load readable images outside the worktree from the session machine; reads are image-validated and size-limited, and older peer hosts show a placeholder (#2405, #2409).

### 🐛 Fixes

- Keep SSH host setup from cleaning unrelated Homebrew state or upgrading a full app, detect stale casks, retry with a fresh probe, and fall back to the bundled host when safe (#2361).
- Make Ship recover from stalled fixes, late pushes, CI reruns, and delivery failures, and show only gg's current stack in the Ship popover (#2365, #2410).
- Preserve delegated final replies, require peers to prove their identity before attribution, limit new headless-host credentials to delegation traffic, resume result collection after database recreation, and prevent false lost-turn reports and mismatched completion quotes. Previously paired hosts must be forgotten and re-added to revoke their old full-access token (#2370, #2380, #2384, #2385, #2386).
- Improve composer suggestions so they follow the latest turn, use the user's voice, avoid guessing unknown preferences, and survive memory pressure when supplied by the agent (#2374, #2407).
- Remove duplicate background-task tooltip text and restore distinct colors, icons, and outlines for composer controls (#2392, #2394).
- Apply the active light theme and interface density to sheets and alerts presented from the root view (#2399).

### 🏗️ Internal

- Add the dormant, fail-closed foundation for explicitly qualified local ACP v2 preview sessions, including ordered startup barriers, while keeping standard sessions on ACP v1 (#2364, #2369, #2387).
- Update the Scala tree-sitter parser through 0.26.9, including fixes for typed lambdas and tuple-shaped `given` patterns (#2366, #2371, #2372).
- Stabilize host shutdown tests under parallel load by waiting for shutdown's first suspension instead of repeatedly yielding (#2377).
- Update the Rust `notify` dependency to 8.2.2 (#2393).

## [0.23.3] - 2026-11-06

### ✨ Features

- Let worktree agents inspect and interact with the experimental iOS Simulator through `device_*` tools, with user takeover controls. The feature is disabled by default, uses private Simulator APIs, and is validated with Xcode 26.6 (#2356).
- Show adapter-reported file changes on supported Claude and Codex turns, with safe file links and access to current Git diffs where available (#2357).
- Refresh Load more rows in the session browser with direct batch lookups when supported, avoiding repeated scans through older pages (#2362).
- Tell CLI-only agents when `alas computer` targets an attached worktree VM, including guest selection and transient startup retries (#2359).

### 🐛 Fixes

- Show visual aids in paired-session transcripts instead of only their titles, with expanded previews and question answering when the peer owns the session (#2360).
- Warn agents when a Linux app stops answering accessibility reads after a ref click and suggest screenshot coordinates as a fallback (#2358).

### 🏗️ Internal

- Add groundwork for ordered ACP broker intake while keeping production ACP 2 selection unchanged (#2354).
- Update the Scala tree-sitter grammar to 0.26.4 for more accurate syntax highlighting (#2315).

## [0.23.2] - 2026-11-05

### ✨ Features

- Add an experimental Device tab for viewing and controlling an iOS Simulator beside the current session, disabled by default in Advanced settings (#2348).
- Add unified undo and redo for typing, proposals, and local, remote, or per-block decisions in the three-way merge editor (#2351).
- Show structured agent failure incidents with accurate turn outcomes and adapter-provided recovery actions (#2352).
- Resize web previews to phone, tablet, laptop, desktop, or custom viewports from the tab or through agent tools (#2353).

### 🐛 Fixes

- Keep plugin right-rail badges fully visible without clipping their top or right edges (#2347).
- Preserve successful Linux computer-input results when the target window closes, and keep guest apps running across helper restarts (#2350).
- Guide agents toward a worktree VM when testing an app they built before they drive the user's Mac (#2355).
- Build the experimental iOS Simulator service for Intel releases as well as Apple silicon.

### ⚡ Performance

- Keep the left sidebar responsive at 90 fps with expanded peers by reducing hover, icon, and row-update work (#2349).

### 🏗️ Internal

- Extend the disabled-by-default ACP 2 foundation with an opt-in FIFO runner for fresh stdio sessions (#2346).
- Keep Swift test-product validation strict for Xcode and architecture while tolerating rolling macOS runner-image updates.

## [0.23.1] - 2026-11-04

### ✨ Features

- Pause idle macOS worktree VMs, resume their saved state, create and restore clean points, run per-project guest setup scripts, and inspect or clean up VM disk use from Settings (#2333, #2337).
- Show negotiated exact Git patches in agent tool rows and approval cards, including proposed and written states, change kinds, and line counts (#2338).
- Render Markdown plans as first-class transcript rows and bind plan approvals to dedicated review cards, including file-backed Claude plans (#2344).

### 🐛 Fixes

- Make Linux VM computer use reliable after captures and with running apps, report incomplete non-ASCII ref typing, refresh stale guest helpers, and reserve system shortcuts for active takeovers (#2340).
- Skip macOS 27.2 first-login panes when creating new VM base images (#2342).
- Match Markdown preview typography to chat settings and improve spacing, list indentation, code blocks, and hard line breaks (#2341).
- Detect installed agent harnesses during SSH host setup, and keep long setup errors readable, scrollable, selectable, and copyable (#2335, #2336).
- Attach detached source sessions before attempting a native fork instead of prematurely falling back to a transcript import (#2334).

### 🏗️ Internal

- Continue the disabled-by-default ACP 2 runtime foundation with fresh attachment bootstrap, durable session projection, and coordinated interactive request decisions (#2332, #2339, #2343).
- Keep blocking core test calls off Swift's cooperative thread pool (#2345).

## [0.23.0] - 2026-11-03

### ✨ Features

- Expand worktree VMs with one-click macOS setup, a polished management tab, Linux guests, Linux computer use through Cua Driver, automatic starts, driver status, and Take over / Hand back controls (#2271, #2280, #2309, #2314, #2326).
- Install, configure, pair, update, and inspect a headless host over SSH from the Mac (#2330).
- Browse a paired host file's history and stage or discard individual remote hunks from the Mac (#2270, #2272, #2273).
- Open a paired host run's forwarded endpoint in the in-app preview and inspect image diffs across stashes, checkpoints, reviews, and pull requests, including images whose commits are absent on the host (#2274, #2305, #2313, #2319).
- Keep remote web previews off the Mac and its private networks with a per-preview egress proxy that blocks loopback, local, tailnet, and own-address destinations (#2304, #2320, #2324).
- Fork native agent sessions from an earlier message, let non-blocking Codex questions stay optional, allow Claude turns to finish while background children continue, and preserve native child configuration and delegation links (#2300, #2306, #2323, #2328).
- Launch an agent directly from a folder schedule (#2268).

### 🐛 Fixes

- Close the update progress sheet before relaunching the app (#2267).
- Recover interrupted paired-host restores, resolve missing worktrees under symlinked roots, refresh re-created worktrees before checkpoints, and print reachable host addresses (#2275, #2278, #2279).
- Unstage a newly added file's hunk by removing it from the index (#2303).
- Explain why either side of an image diff could not be loaded (#2318).
- Read hook-review kinds and broker stderr from decoded ACP error data (#2331).

### 🏗️ Internal

- Continue the disabled-by-default ACP 2 durability and ownership foundation for prompt outcomes, inbound receipts, broker and stdio replies, response intents, and attachment runtime (#2269, #2276, #2281, #2299, #2302, #2308, #2311, #2317, #2325, #2329).
- Reduce checkpoint latency by skipping redundant work and batching Git state and object reads (#2282, #2301, #2307).
- Split right-pane state by area and update the CMake tree-sitter grammar (#2277, #2310).
- Strengthen paired-host restore coverage and re-enable the Ghostty smoke, Bonjour, and SSH integration suites on CI while removing recurring flakes (#2312, #2316, #2321).

### 📚 Docs

- Document why HTTP/3 does not bypass the remote-preview egress proxy (#2322).

## [0.22.2] - 2026-10-30

### ✨ Features

- Give a worktree its own macOS VM, shown live in a tab, and let agent sessions drive it with the computer-use tools plus `vm_run` and `vm_status`, without approval cards and without touching your desktop (#2249, #2262).
- Preview a paired host's images, image diffs and other binary files on the Mac (#2259, #2260).
- Forward a paired host run's loopback web endpoint to the Mac and open it from the host Run tab (#2253, #2254).

### 🐛 Fixes

- Detect manually launched Claude Code and Codex in persistent terminal panes again, restoring their running status and the hook-install prompt (#2255).
- Offer reconnect in the MCP popover when changed settings need a new session attachment (#2257).
- Show agent startup diagnostics, including runtime requirements and recovery commands, above expandable ACP error details instead of a bare protocol error (#2258).
- Bound adapter output draining after process exit so descendants holding stdout or stderr open cannot leave agent requests pending indefinitely (#2258).

### 🏗️ Internal

- Update the embedded Ghostty to 1.4.0, built with Zig 0.17, and adopt its MIME-aware clipboard API (#2261).
- Add the disabled-by-default ACP 2 durable update journal and its ordered update owner (#2256, #2264).
- Preserve raw ACP 2 RPC response deliveries with their request binding and broker provenance (#2265).
- Update the Clojure tree-sitter grammar (#2263).

## [0.22.1] - 2026-10-28

### ✨ Features

- Review a paired host's local changes, commit ranges, branches, pull requests and merge requests from the Mac, with comments, thread actions and review publishing (#2218, #2219, #2220, #2223, #2224).
- Manage a paired host worktree from the Mac: stash changes; resolve, continue or abort Git operations; cherry-pick or revert commits; edit commits; manage checkpoints; and merge or rebase branches (#2228, #2229, #2230, #2232, #2239).
- Edit a paired host's worktree files from the Mac, with guarded saves, external-change reloads, unsaved-change protections and new file or folder creation (#2235, #2236).
- Let auto-run approve computer-use apps for the current session, and drag inside supported apps without bringing them to the front (#2242, #2243).
- Improve computer-use typing for Chromium and Electron web fields and document windows, and make Chrome's accessibility tree available on first contact (#2234, #2237).
- Render agent-defined boolean options as pill toggles in local and paired-host composers (#2244).

### 🐛 Fixes

- Preserve cancellation, refusal and unknown ACP stop outcomes instead of treating every accepted prompt as a successful turn (#2221).
- Keep in-flight host pairing alive during policy refreshes and improve paired-host review, palette and session behavior (#2225, #2226).
- Make computer-use reads and drag confirmation more reliable in Electron apps and large windows, and retry a Stop shortcut after another app releases it (#2246, #2247).
- Refuse unsafe ref-less typing, send terminal text as keys, preserve submit and newline behavior, and make Chrome web clicks reliable (#2251).

### 🏗️ Internal

- Build the disabled-by-default ACP 2 foundation for negotiation, transcripts, tool and plan state, ordered sessions, lossless stdio, raw broker transport and guarded persistence (#2217, #2222, #2227, #2233, #2238, #2240, #2241, #2250).
- Move checkpoint services into the shared features package for the app and headless host (#2231).
- Update SwiftTransformers, rusqlite, and the Dart and PowerShell tree-sitter grammars (#1888, #2215, #2248, #2252).

## [0.22.0] - 2026-10-25

### ✨ Features

- Let agents operate Mac apps in the background with clicking, typing, scrolling and dragging, while a visible traveling cursor and hardened safety controls keep their actions understandable and contained (#2188, #2189, #2192, #2207).
- Pair a Mac with a headless `alas-host` without requiring a connection back, then browse and manage its worktrees and sessions with peer-menu parity (#2184, #2186, #2200).
- Open host shells and run scripts from the paired Mac in consoles that remain visible and interactive from the peer view (#2187, #2193, #2195).
- Use the Alas CLI and MCP tools with agents and shells running directly on a headless host (#2199).
- Run PR and stack shepherds plus scheduled runs on a headless host, with their pills and worktree notices relayed to the paired Mac (#2203, #2204).
- Stage, discard, commit, fetch, pull and push a host worktree from the paired Mac (#2208, #2209).
- Approve a host's worktree setup hook from the Mac that creates it and run approved session-open setup inside remote shells (#2211, #2212).

### 🐛 Fixes

- Keep SQLite-backed stores off the shared cooperative concurrency pool so blocking database work cannot stall unrelated tasks (#2216).
- Stop the Codex hooks check from briefly flashing an approval card during startup (#2214).
- Turn Ship's preparing row into the final card in place instead of replacing it after preparation (#2210).
- Align sidebar workspace counts with their repository headers (#2206).
- Restart stdio and HTTP agents that remain connected to an older Alas MCP after an app update (#2201, #2205).
- Keep a host shell listed when a failed launch cannot be cleaned up immediately (#2197).
- Show a remote run's Terminal action as soon as its console becomes available (#2196).
- Let Ship's “ship below” line move on gg stacks that have never been synced, preserve its boundary through amended titles and settle it where the rows part (#2185).

### 🏗️ Internal

- Update `notify` to 8.2.1, `rusqlite` to 0.41 and `tree-sitter-md` to 0.5.4 (#2190, #2191, #2202).
- Move the CLI command router into `AlasHostCore` for reuse by the app and headless host (#2198).

## [0.21.12] - 2026-10-23

### ✨ Features

- Explain to Remote clients why a session's agent cannot run, including missing adapters, authentication, setup errors, and launch failures (#2183).
- Allow up to 30 shepherd fix attempts while keeping the default at three (#2182).
- Turn Homebrew self-updates into a normal app-update flow with concise progress, hidden logs, retry controls, and a Relaunch Now action (#2180).
- Choose how much of a gg stack Ship publishes, open new requests as drafts, hold back upper entries, and publish them later with Ship more (#2176).
- Pair a headless `alas-host` with the Mac app as a peer and manage its paired Macs from the command line (#2178).
- Let agents list apps and windows, capture screenshots, and inspect accessibility trees, with dedicated development identity and permission onboarding (#2167, #2173).
- Let plugins target only GitHub or GitLab projects with the plugin API 17 `requires.codeHost` field (#2174).
- Search, install, and uninstall ACP registry agents from the `alas-host` command line (#2171).
- Configure session-scoped Claude hooks that persist across restarts, SSH takeovers, and same-agent forks (#2172).

### 🐛 Fixes

- Accept Codex hook reviews for SSH worktrees by comparing normalized agent-side paths (#2181).
- Advertise the Mac's real Bonjour name instead of constructing invalid `.local` names from reverse DNS (#2179).
- Keep shipped gg stacks moving after their bottom entry lands by restacking before the next sync (#2177).
- Show Preparing to ship feedback while Alas reads branch or stack state, and prevent duplicate Ship requests (#2169).
- Load existing projects' worktrees when `alas-host` starts and avoid stalling on unavailable terminal state (#2168).

### 🎨 Changed

- Make the Ship pill prominent when available, distinguish branches from gg stacks, and expand its popover with behavior, defaults, and stack-entry details (#2175).
- Group `alas-host config list` by section and make interactive setup scroll and fit the current terminal (#2170).

## [0.21.11] - 2026-10-22

### ✨ Features

- Review Codex hooks before execution, inspect their definitions and diagnostics, and explicitly trust selected hook versions (#2162).
- Set up and configure the headless host from the command line, including reachability, agents, projects, worktrees, pairing, and restarts (#2163).
- Dictate into the focused chat composer with a tap-or-hold keyboard shortcut that can be rebound in Settings (#2153).
- Ship whole gg stacks from the toolbar or `/ship`, shepherding every pull or merge request until the complete stack is ready to land (#2156).
- Suggest project cleanup from the inbox when enough worktrees are ready to remove (#2157).
- Render symbol mentions as interactive inline badges in sent messages, with previews and click-to-open behavior (#2155).
- Give the session browser more room and animate the launcher as it opens and closes (#2161).

### 🐛 Fixes

- Preserve terminal sessions across the frozen zmx v1 IPC upgrade by detecting and restarting pre-upgrade daemons on launch (#2158, #2159, #2160).
- Launch ACP adapters with the login shell's `PATH`, supporting installations managed by nvm, fnm, asdf, mise, and similar tools (#2166).
- Keep automatic restart continuations out of the queue UI and discard them when live activity makes them unnecessary (#2154).
- Skip context-recovery warnings for empty ACP sessions.

### 🎨 Changed

- Speed up worktree cleanup by narrowing code-host queries and scanning or deleting selected worktrees concurrently (#2157).

### 🏗️ Internal

- Stabilize data-directory locking, host socket lifecycle tests, and other CI flakes observed on main (#2165).

## [0.21.10] - 2026-10-21

### ✨ Features

- Relay PR creation and status requests from SSH-hosted sessions so remote agents can open and shepherd reviews (#2142).
- Show a one-time, hand-curated What's New card after stable updates, with optional media, actions, and additional highlights (#2149).
- Configure the PR shepherd's fix-attempt limit globally or per PR, and resume escalated reviews by raising it (#2147).
- Give project icon squircles preset or custom gradient backgrounds, with safe fallback to their solid color (#2148).
- Choose the microphone chat dictation records from in Settings or the mic button's context menu, with fallback when it is disconnected (#2146).
- Add animated lovebird poses for new chats, connection waits, and usage-limit banners (#2145).
- Animate a lovebird on the empty tab view (#2141).
- Show gg landing progress in the source worktree's sidebar and make waiting, cancellation, failures, merged entries, and queued entries clearer (#2136).
- Guide compatible agents toward `visual_show` with concrete triggers for diagrams and visual explanations (#2137).
- Turn a commit tab into its review session in place, reusing the diff that is already loaded (#2134).
- Render goal changes as structured transcript cards (#2133).

### 🐛 Fixes

- Treat GitLab entries already on the merge train as queued in landing counts, status, and rows instead of completed merges (#2136).
- Hide HTML comment metadata in review cards while preserving code literals, quotes, and Markdown structure (#2140).
- Show bulk conflict-resolution results as in-app notifications instead of inline Changes-tab messages (#2143).
- Keep Prepare available on clean GG stacks, with manual Sync and Review actions and clearer unpublished-commit status (#2138).

### 🏗️ Internal

- Split agent infrastructure into `AlasACP`, `AlasSessions`, `AlasAgentKit`, and a smaller `AlasAgents` module to reduce release-build memory (#2152).
- Split integrations, issues, projects, and shepherding out of `AlasFeatures` into `AlasIntegrations` (#2151).
- Split AlasCore into seven layered SwiftPM module targets with dependency-boundary CI (#2144).
- Show review sessions before their diffs finish loading (#2139).
- Move misplaced AlasCore types into their owning layers (#2135).
- Move host extensions from feature folders into Core (#2132).

## [0.21.9] - 2026-10-20

### ✨ Features

- Review branch commits, branch commits plus uncommitted changes, only staged changes, everything since your last review feedback, or the branch's open pull/merge requests (including every gg stack entry) from the Prepare card's review menu.
- Run Alas headlessly with `alas-host`, including startup migrations, login-shell PATH resolution, Remote access, device pairing, and keep-awake support (#2110, #2113, #2114).
- Install `alas-host` with the app or as a standalone Homebrew cask, with its bundled web client available through symlinked installations (#2116, #2117, #2118, #2127).
- Manage a per-profile launchd agent with `alas-host install-agent` and `uninstall-agent`, and wait for an occupied profile with `--wait-for-lock` (#2119).
- Offer `/ship` when an agent asks to create a pull request (#2125).

### Fixes

- Restore keyboard focus to diff comment composers when their row is reattached, while respecting intentional focus changes to other controls.
- Read partial `app.json` files while preserving configured settings and defaulting missing or unreadable fields (#2128).
- Install Codex hooks in the supported format and register trust for Alas-owned user hooks. Existing installations require one Update action in Settings (#2123).
- Render hover message timestamps as plain captions (#2120).

### 🏗️ Internal

- Build `alas-host` as an Xcode target sharing the app's AlasCore build (#2121).
- Increase the nightly workflow timeout to 150 minutes (#2122).
- Isolate core tests from the user's profile and replace load-sensitive timing checks with deterministic assertions (#2111, #2115).
- Document headless-host setup, Remote access, pairing, and supported capabilities (#2112, #2129).
- Plan splitting AlasCore into smaller modules to reduce release build time and memory use (#2130).

## [0.21.8] - 2026-10-18

### ✨ Features

- Render visual aids inline with agent replies, with chat typography, theme variables, and optional card presentation. Preserve existing cards in saved sessions (#2092).
- Fit oversized peer consoles to the pane or pan across the host's terminal grid (#2083).
- Quote selected transcript text into the composer, expand prompt cards to inspect their instructions, and show Alas command badges with live Ship status (#2075, #2077, #2076).
- Open and close Workspace checkout session tabs remotely without changing the host's active tab (#2073).
- Refresh review status for followed worktrees and add host-protocol worktree following, event opt-in, and capability discovery (#2093, #2095).

### 🐛 Fixes

- Reject next-prompt suggestions that repeat the agent's closing question (#2094).
- Let the context breakdown popover expand without clipping its legend (#2069).
- Clear hidden local sidebar highlights while viewing a peer worktree (#2068).
- Preserve the last known review request during provider outages while continuing to show missing-CLI or authentication errors (#2107).

### 🏗️ Internal

- Move Remote mention lookup, session loading, transcript reads, and streaming into the shared host API (#2067, #2070, #2071).
- Route CLI caller resolution, notifications, delegated-session commands, and worktree validation through the host (#2078, #2079, #2084, #2086).
- Move delegation orchestration, recovery, message delivery, parent tracking, and session admission into AlasCore (#2080, #2081, #2082, #2085).
- Centralize review stores, comments, status, and review opening in the host (#2088, #2089, #2090, #2102).
- Route plugin runs, agent and session reads, task startup, PR shepherd commands, and snapshots through the host (#2098, #2099, #2100, #2101).
- Add exclusive data-directory ownership, profile-based headless host boot, and the `alas-host` executable with socket and run-output protocol coverage (#2104, #2106, #2108, #2109).
- Replace timing-sensitive test waits with explicit synchronization and fail clearly when integration waits time out (#2087, #2091, #2105).
- Update tree-sitter-scala to 0.26.3 and libc to 0.2.191 (#2096, #2072).
- Remove the accidentally tracked local benchmark installation (#2097).
- Document the CLI, MCP, and plugin migration plan and standalone host phase (#2074, #2103).

## [0.21.7] - 2026-10-16

### ✨ Features

- Browse live Claude and Codex sessions across linked worktrees, filter active and archived sessions, and rename, archive, or unarchive sessions when supported by the adapter (#2052).
- Render review feedback, Ship requests, and shepherd turns as structured prompt cards with live comment status and navigation actions (#2054).
- Move session recaps into a compact composer strip and offer the next action as an insertable ghost prompt (#2062).
- Normalize and validate shared Workspace branch names before advancing to checkout review (#2057).
- Expose exact run, script, worktree, and project identity to native and headless scripts through plugin API 16 (#2055).

### 🐛 Fixes

- Keep the built-in Alas MCP connected to agents that survive an Alas restart. With the HTTP transport, the server now comes back at the address the running agent already uses; an agent left with an outdated Alas MCP is restarted once idle instead of silently losing its Alas tools. HTTP servers now exit with the app, and ones leaked by earlier versions are cleaned up.
- Show pull/merge requests created by a terminal or agent `gg sync` in the stacked-diffs Changes tab right away, instead of only after a later ref or branch change reloads the stack.
- Finish a goal-popover update when the agent publishes the requested objective, rather than waiting for its whole turn to end (#2053).
- Preserve renamed session titles when an older session-list refresh completes (#2061).

### 🏗️ Internal

- Add session creation, control, request answers, transcript following, and pending-request events to `AlasHost` and the host protocol (#2050, #2056, #2058).
- Route Remote session tabs through a presenter and move session operations, creation, lists, and worktree inspection from app wrappers into the host and core (#2060, #2061, #2064, #2065, #2066).

## [0.21.6] - 2026-10-16

### ✨ Features

- Add Chat material and Terminal material settings under Appearance, each with a per-theme background opacity. Choosing one of the AppKit materials shows it behind agent chat or terminal panes; terminal text and app-painted cells stay opaque. Both default to None, which keeps the current opaque look. A terminal material change applies to terminals opened after it.
- Move the Changes tab's review scope entrypoint from the Commits header into the Prepare card: a split segment on "Review current changes" opens the ⇧⌘R palette, and a "Review…" button stands in when there are no uncommitted changes to review.
- Automatically show a persistent, on-device "Where you left off" recap when returning to an idle session after a configurable interval, with background precomputation for hidden tabs (#2048).
- Add captured, persistent session instructions for Claude and compatible Codex adapters, preserved across reconnects, restores, and same-agent forks (#2051).
- Make `/btw` cards dockable and resizable, pin pending prompts outside the answer scroll view, and group read-only refusals into a quieter summary (#2045).
- Add `/ship` and offer Ship and PR shepherding in SSH projects; show the shepherd as a chip in the Changes review drawer (#2022, #2037, #2019).
- Serve the authenticated host protocol over a private local Unix socket and paired-device Remote connections (#2038, #2049).
- Briefly wait for requested MCP servers when starting compatible Codex sessions, improving tool availability for the first prompt (#2046).

### 🐛 Fixes

- Support Claude's revised native subagent protocol, preserving child identity on resume, mapping waiting states, and cancelling children independently (#2047).
- Record Ship-generated instructions as Alas actions rather than user messages across queues, retries, persistence, and export (#2021).
- Hand wheel scrolling over visual aids back to the transcript when the page cannot scroll further (#2024).
- Fuse fully expanded diff hunks into one card and avoid review-rail animations at file boundaries (#2020, #2036).
- Preserve loaded older commit pages across watcher refreshes unless the displayed history changes (#2032).
- Allow project-dialog contents to grow when resizing horizontally (#2033).
- Prevent the sidebar worktree filter from becoming the initial first responder on cold launch (#2018).

### ⚡ Performance

- Push session and worktree list changes from host events instead of periodically polling web clients and federation peers (#2023, #2025, #2026).

### 🏗️ Internal

- Add cursor-based host event streams and session summaries, typed wire messages, authenticated caller attribution, and a transport-independent host protocol server with stale-identity checks (#2016, #2017, #2028, #2031, #2034).
- Update the Rust toolchain to 1.99.1 (#2035).

## [0.21.5] - 2026-10-15

### ✨ Features

- Shepherd pull and merge requests from the agent session that opened them: the new `pr_create` and `pr_status` MCP tools, background watching of CI, trusted review threads and merge conflicts on GitHub and GitLab, fix turns queued into the owning session, optional auto-merge through the existing merge gate, project shepherd rules from `.alas/shepherd.md`, and a PR status pill in the agent toolbar whose "Ship with agent" action has the session write, open and shepherd the PR. PRs created from the Changes tab's Draft PR and Commit & PR flows can go to a session through a "Shepherd with" picker.
- Run remote plugin commands on macOS SSH hosts as well as Linux. Remote helper 0.9.0 is installed on connect; on macOS, cleanup tracks process groups, descendants, and processes still holding command output (#2012).

### 🐛 Fixes

- Align diff hunk context-expansion labels, chevrons, hover backgrounds, and click targets (#2013).

### 🏗️ Internal

- Introduce the `AlasHost` facade with value snapshots for projects, worktrees, Workspace checkouts, and runs; route CLI worktree and Workspace commands through it (#2011, #2014).
- Make the remote-tracking-ref test fixture compatible with newer Git versions (#2015).

## [0.21.4] - 2026-10-14

### Added

- Plugins that declare `remote` run their commands on macOS SSH hosts too, not only Linux ones. The helper stops what a command started by its process group, its descendants, and any process still holding the command's output; this needs remote helper 0.9.0, which Alas installs on connect.
- Show visual aids in ACP sessions of SSH projects. The remote helper relays the built-in `visual_show` tool, and only that tool, back to the Mac that owns the session, with no port forwarding or listening port; this needs remote helper 0.8.0, which Alas installs on connect (#1996).
- Enable the Needs Attention inbox for everyone (#1985).
- Add a resizable, settings-style project dialog and vendor logos in the default agent picker (#1991, #2005).
- Open the review scope palette from the Commits header or an anchored commit row (#2003).
- Prune archived local worktree registrations when their directory is gone, preserving branches and locked worktrees (#1995).

### Changed

- Start sidebar peers collapsed instead of automatically expanding them.
- Check for Alas updates periodically while the app is running and keep available releases in Needs Attention across app restarts instead of opening an automatic update sheet. Limit automatic attempts, including failed checks, to once per day.
- Use segmented controls for the default chat launch surface and follow-up behavior (#2007).
- Always show the review's Send to agent control, attach restored chat targets when sending, and default AI-tool selection to Automatic. Previously saved legacy None settings now resolve to Automatic; choose None again to opt out (#1994).

### Fixes

- Align inline diff highlights with their text in the CoreText renderer, including wrapped lines.
- Keep the repository's Build run script console hidden by using the correct `alas-console` header.
- Keep the sidebar worktree filter from taking focus at launch (#2009).
- Open transcript path-and-line links from Workspace checkout tabs and show a File Not Found alert for missing local paths (#1997).
- Show matching `/goal` confirmations as transcript notices rather than agent prose (#1998).
- Restore native transcript code-block header bands, outlines, and Copy icons (#1988).
- Preserve zsh PATH during checkout hooks and fall back to upstream when a local submodule cache lacks the pinned commit.

### Performance

- Draw transcript tables with up to five columns natively, retaining selection, links, copy, and accessibility while reducing scrolling hitches. Wider tables retain the SwiftUI renderer (#2001).

### Internal

- Replace core hook closures with `AlasHostEnvironment`, restrict app-only plumbing to `AppHost` SPI, and share script execution through one core routine and `RunLauncher` (#1983, #1984, #1986, #1999).

## [0.21.3] - 2026-10-14

### ✨ Features

- Add plain folders as a first-class project type, with dedicated sidebar and welcome-screen entry points (#1976).
- Simplify peer host chrome and show connection state and session counts in the peer marker (#1975).
- Share worktree creation scripts and approved repository hooks with headless clients (#1966).

### 🐛 Fixes

- Fix a crash about a second after splitting a terminal pane, restoring a terminal tab, or opening a Workspace checkout terminal, when the harness detector polled the pane off the main thread (regression in 0.21.1; #1968, #1970).
- Release worktree operation claims only from the operation that acquired them, and protect Workspace members while their checkout is being unarchived (#1972, #1973).
- Retry failed worktree deletions in batch cleanup and preserve edits made after deletion confirmation (#1979, #1980).

### ⚡ Performance

- Render common finished transcript rows natively with CoreText and tiled drawing, reducing scrolling overhead while preserving selection, links, message actions, and accessibility (#1969, #1978).
- Preserve expanded tool cards and thoughts when scrolling away and back (#1978).

### 🏗️ Internal

- Route worktree archive, unarchive, deletion, creation, and Workspace member claims through `AlasCoreContext` (#1965, #1967, #1977, #1979, #1980, #1981).
- Restrict project claim and hidden-state mutation to core operations, exposing fixture helpers only through the testing SPI (#1982).
- Document the shared AlasCore host API design (#1974).

## [0.21.2] - 2026-10-13

### ✨ Features

- Preserve unfinished goal drafts per agent session across worktree switches, popover closures, and app restarts (#1954).
- Rework the three-way conflict editor with synchronized scrolling, conflict ribbons, full-pane syntax highlighting, clearer word differences, and automatic explanations (#1958).
- Make CoreText diff rows the default, with text selection, copy controls, keyboard navigation, LSP actions, and accessibility support (#1953, #1960).
- Block new runs and agent sessions while a worktree operation prevents admission (#1962).
- Use one guarded worktree-removal flow for the app and headless clients, including preflight checks, orderly shutdown, revalidation, and cleanup (#1964).

### 🐛 Fixes

- Lower the default worktree-cleanup idle threshold from 14 days to three days while preserving explicit user settings (#1957).
- Clear stale selections from recycled diff rows, add horizontal autoscrolling during selection, and report accurate visible accessibility ranges (#1963).

### ⚡ Performance

- Render CoreText diff rows in tiles to reduce dropped frames, main-thread CPU use, and repeated redraws in large multi-file reviews (#1959).

### 🏗️ Internal

- Share worktree removal, run teardown, and session disposal primitives through `AlasCoreContext` (#1951).
- Move attention intake and startup-signal suppression into the core context (#1955).
- Move transcript Markdown caches next to the renderer and tie their eviction to the visible row window (#1961).

## [0.21.1] - 2026-10-12

### ✨ Features

- Add optional HTTPS remote access through Tailscale Serve, with MagicDNS discovery and a tailnet-only mode (#1910).
- Prevent local projects from claiming the same directory and identify the project that already owns it (#1911).
- Show a detailed context-window breakdown for compatible Claude adapters (#1914).
- Bring the local rich composer to peer chats, including code blocks, images, slash commands, dictation, quoting, and draft preservation (#1944).
- Create worktrees with temporary branch names that can be renamed from the first chat prompt (#1948).
- Delete individual archived worktrees, or all eligible archived worktrees, from Settings (#1949).

### 🐛 Fixes

- Add a working built-in YAML language-server preset and correct the GitHub Actions language-server command (#1924).
- Stop stage and discard buttons in diff hunk headers from blinking (#1932).
- Rebind mounted ACP tabs to the correct project configuration after directory ownership changes (#1933).
- Restore the Install action when a managed ACP adapter is missing after an earlier setup prompt was dismissed (#1940).

### ⚡ Performance

- Reduce dropped frames while scrolling and streaming ACP transcripts (#1939).
- Improve multi-file diff-review scrolling, row reuse, highlighting, and layout performance (#1941).

### 🏗️ Internal

- Establish the headless `AlasCore` package and move core models, persistence, projects, sessions, runs, scheduling, workspace coordination, and local-text services behind framework-neutral APIs and `AlasCoreContext` (#1925, #1928, #1929, #1930, #1931, #1934, #1937, #1938, #1943, #1945, #1946, #1947, #1950).
- Update `serde_json` to 1.0.154 (#1926, #1927).
- Stabilize recurring CI fixtures and share one in-memory persistence store across test suites (#1909, #1942).

## [0.21.0] - 2026-10-11

### ✨ Features

- Support plain local and SSH folders as non-git projects, including terminals, agent sessions, filesystem browsing, search, and folder-aware project controls (#1901).
- Add dictation and safe host-resolved `@` mentions to native and web peer composers (#1900).
- Hide Changes and skip change requests for plain-folder projects viewed through peers (#1907).

### 🐛 Fixes

- Reconcile already-answered prompts during cached ACP session recovery so stale queued prompts are not restored (#1902).
- Keep the peer composer toolbar within narrow columns by adapting its controls and overflow presentation (#1903).

### 🏗️ Internal

- Update `serde_json` to 1.0.152 (#1904).

## [0.20.11] - 2026-10-10

### ✨ Features

- List available plugin updates in the Attention Inbox (#1893).
- Move add-agent actions below the agents grid in Settings (#1895).
- Add attachments, usage, queue reordering, and slash-command picking to the peer composer (#1897).

### 🐛 Fixes

- Size the run activity pill to its content (#1892).
- Count built-in MCP tool calls as registration proof (#1894).
- Preserve config-option mode when reattaching to an ACP session (#1899).

### 🏗️ Internal

- Rebind the harness socket after its directory is removed (#1896).
- Hide build-script exit cleanup and fix five CI flakes observed over the previous 36 hours (#1898).

## [0.20.10] - 2026-10-10

### ✨ Features

- Add model, thinking, mode, parameter, auto-run, queue, steer, and takeover controls to native peer composers and the phone web client (#1881).
- Add a run-activity pill and let run scripts start without a visible console tab through metadata or a one-off Option-key override (#1884).
- Show restart continuations as system notices instead of user messages while preserving delivery and replay behavior (#1885).
- Match the local empty-worktree presentation for peers and offer New Session when the peer supports sessions (#1890).
- Show each live session's native subagents in the Agents tab with status, duration, cancellation, and delegated-session labels (#1891).

### ⚡ Performance

- Keep long ACP transcripts at 60 fps by avoiding whole-transcript republishes, reducing row layout work, and lazily measuring off-screen history (#1886).
- Keep the sidebar responsive with many repositories and peers by eliminating redundant polling updates, using lazy rows, and moving status animation to Core Animation (#1887).

### 🐛 Fixes

- Allow next-prompt suggestions after a submitted prompt by separating in-flight input from real pending composer input (#1883).
- Restore queued peer text to its original session when an Edit reply arrives after switching sessions (#1889).

## [0.20.9] - 2026-10-09

### ✨ Features

- Summarize the Attention Inbox on-device into source-linked groups without exposing acknowledged, historical, informational, or peer items (#1875).
- Show every project from an online peer in the sidebar, including projects with no sessions or consoles (#1877).
- Add Plugin API 15 right-rail panels for native views, canvases, and sandboxed web pages, with badges, command opening, remembered selection, and allowlisted web images (#1878).
- Remove the redundant background-task tray header when only one task is running, and simplify the multi-task header indicators (#1879).
- Show live Active duration for ACP goals from their creation time, while keeping non-zero agent-reported work as a separate Working duration (#1880).

### 🐛 Fixes

- Keep a failed ACP send marked as unsent when its transport handoff is reported after the failure (#1874).

## [0.20.8] - 2026-10-09

### ✨ Features

- Show visual aids in the phone web client and let their questions be answered there (#1841).
- Forward mouse input while controlling a peer console, and surface peer consoles inside their worktree rows (#1845, #1857).
- Streamline the new-worktree dialog and normalize branch names while typing in both local and peer flows (#1859, #1861).
- Show each symbol's start line in the `@` picker and preview the highlighted symbol's code beside the picker, so overloads are easy to tell apart (#1860).
- Render ACP background tasks as tool-call rows in the transcript (#1862).
- Select peer worktrees and manage their console, session, and Agent tabs from a native tab strip (#1864, #1867, #1870, #1871, #1872, #1873).

### ⚡ Performance

- Batch peer-console input from the local bridge to reduce per-message overhead during typing and large pastes (#1865).

### 🐛 Fixes

- Keep agent logos at compact menu size in peer session overflow menus (#1847).
- Hide visual-aid answer prompts from the transcript after submission (#1858).
- Close stored ACP message-sequence gaps before a runner writes, preventing later rows from being overwritten (#1868).
- Record turns interrupted by connection restarts and persist session usage in send order (#1869).

### 🏗️ Internal

- Log why a completed turn is not offered an on-device next-prompt suggestion (#1846).
- Isolate CLI routing tests from persisted developer projects and deflake visual-aid ordering and SQLite lock-wait coverage (#1856, #1866).
- Update `tree-sitter-language` to 0.1.9 (#1863).

## [0.20.7] - 2026-10-08

### ✨ Features

- Keep approved catalog plugins trusted across updates that request no new permissions, and present only newly requested access when approval is required (#1828).
- Move ACP session takeover into the composer's bottom-left controls, matching peer transcripts while preserving read-only safeguards (#1830).
- Make Workspaces generally available by removing the preview flag and its disabled-state paths (#1831).
- Let ACP agents show sandboxed HTML visuals inline in the transcript through the `visual_show` MCP tool, with optional questions answered from a native card (#1832).
- Open a worktree's Workspace checkout directly from its sidebar label or context menu (#1833).
- Warn when a composer symbol declaration is gone, and preview sent or current code from symbol badges in the transcript (#1835).
- View paired Macs' zmx-backed consoles and, with an explicit lease, control them over the existing peer connection without SSH or Remote Login (#1840).

### 🐛 Fixes

- Describe checkpoint-blocked Workspace checkout deletion instead of reporting an opaque error (#1834).
- Keep Workspace navigation compiling after removal of the preview flag (#1836).
- Keep cached review status and publish actions steady during local filesystem refreshes instead of flashing loading feedback on every inspection (#1837).
- Preserve the GG Prepare card and stack presentation during shared-ref refreshes when the live branch and HEAD still match the cached snapshot, and invalidate changed repository identities before reloading (#1837).

## [0.20.6] - 2026-10-07

### ✨ Features

- Render local Markdown images inline in ACP transcripts, with bounded previews, safe worktree path checks, and an Open action (#1813).
- Create a worktree and start its session directly from a peer's new-session sheet (#1814).
- Detect Bun, npm, and Homebrew installations for agent CLIs that Alas did not install, then offer in-place updates (#1815).
- Mention project symbols in the composer. `@` now searches declarations, shows code on hover, and can send a bounded code excerpt with the prompt (#1821).
- Add progress bars and vertically centered rows to plugin API 14 (#1826).
- Normalize new worktree names as they are typed by converting spaces to hyphens and rejecting Git-forbidden characters (#1829).

### 🐛 Fixes

- Keep on-device next-prompt suggestions when trailing metadata arrives, while still refreshing session summaries when the goal changes (#1816, #1818).
- Keep editor gutter line numbers stable while typing or deleting beside blank lines (#1817).
- Show the SSH session takeover banner only when another owner actually holds the session (#1819).
- Preserve inline skill badges in submitted user messages, including their hover details and copied command text (#1820).
- Expand language-server details by default when the status list is small (#1822).
- Prevent false restart-continuation prompts after taking over a session whose direct turn already finished (#1824).
- Support Workspace member lineage IDs in checkpoint and writer-lease storage (#1825).
- Match workspace titles to the typography used by repository rows (#1827).

### 🏗️ Internal

- Update the bundled `tree-sitter-erlang` crate to 0.21.0 (#1823).

## [0.20.5] - 2026-10-07

### ✨ Features

- Show language server status in editor, diff, and review toolbars. Loading badges now cover indexing, and the status details report progress and crashes (#1809).
- Let plugins color buttons by action and use a new `success` tone through plugin API 13 (#1810).
- Support "Disable native subagents" for Copilot 1.0.76 and later without widening user tool allowlists (#1811).
- Draft an on-device branch summary from the Draft PR/MR tab, with exact commit, file, diff, and run details and explicit coverage limits (#1812).

### 🐛 Fixes

- Release MLX's cached buffers when the local text model unloads, returning its memory to macOS (#1805).
- Open plugin web tabs reliably instead of leaving Kanban, Agent Usage, and other web tabs blank (#1808).

### 🏗️ Internal

- Update the bundled `tree-sitter-php` crate to 0.25.0 (#1807).

## [0.20.4] - 2026-10-06

### ✨ Features

- Browse, search, and install agents from the official ACP Registry in Settings → Agents. Installed agents join the chat launch catalog alongside the curated built-ins (#1794).
- Continue direct-send ACP turns interrupted by an app restart when session recovery is enabled (#1795).
- Pick model thinking effort when starting sessions on a peer, with a clearer worktree, agent, and model picker (#1797).

### ⚡ Performance

- Page large broker replays and parse incoming frames incrementally so large backlogs do not block the shared ACP transport (#1800).

### 🐛 Fixes

- Resolve uv-based ACP Registry agents at install time so a bad package fails there and the first chat skips the download. Hide agents installed only on this Mac from remote-control pickers for SSH repositories (#1796).
- Render image references in sent user messages as compact `🖼` markers (#1798).
- Preserve OMP task plans when reminder updates omit completed items, and stop task animations when sessions are idle or waiting (#1799).
- Keep inlay hints from disappearing after edits and avoid CoreText crashes while measuring inlay labels (#1803).
- Keep each background task's stop button visible and clickable (#1804).
- Show the sidebar filter-row background only while filtering (#1806).
- Batch simultaneous Codex background-task completions into one follow-up instead of producing a delayed stream of repetitive replies (#1801).

## [0.20.3] - 2026-10-05

### ✨ Features

- Add Antigravity CLI as a built-in agent and let individual sessions disable its native subagents (#1774, #1784).
- Add branch-name templates for new worktrees, start sessions directly on peers, and tailor the first agent prompt to the ticket kind (#1776, #1779, #1787).
- Expand ACP sessions with docked background tasks, collapsed paste badges, and opt-in continuation after an app restart (#1789, #1792, #1786).
- Refresh ACP goal controls and report web-tab page failures from plugins (#1778, #1788).

### 🐛 Fixes

- Keep remote and plugin panes aligned and uncluttered, including native component styling and baseline alignment (#1777, #1780, #1781).
- Prevent tab dragging from moving the window and keep dictation audio work off the main actor (#1782, #1783).
- Resolve concurrency races exposed by Swift CI (#1785).

### 🏗️ Internal

- Give CI batches more headroom and wait for cleanup to complete (#1790).

## [0.20.2] - 2026-10-05

### ✨ Features

- Expand ACP orchestration with attachable session context, background-work tracking, fork-context merging, typed child roles, batched delegated results, follow-ups injected into running turns, and recovery after provider usage limits (#1754, #1757, #1765, #1766, #1770, #1771).
- Add `session_read`, `session_search`, `session_wait`, and `session_interrupt` to the Alas MCP server (#1763).
- Extend plugins through API 11 and API 12 with remote file and process access, web tabs, and usage history (#1758, #1769).
- Suggest commit messages on device from staged changes (#1752).
- Show failed ACP sessions explicitly in the sidebar (#1768).

### 🐛 Fixes

- Stop sent prompts from reappearing after relaunch (#1767).
- Handle OpenCode 2 correctly in the OpenCode agent integration (#1751).

### 🏗️ Internal

- Temporarily use the public [Codex ACP fork](https://github.com/mrmans0n/codex-acp) and [Claude Agent ACP fork](https://github.com/mrmans0n/claude-agent-acp) while upstream goal and async-task releases are pending. The minimum candidate versions are `@alas-ide/codex-acp@2.1.1-alas.1` and `@alas-ide/claude-agent-acp@0.85.1-alas.1` (#1773).
- Update `tree-sitter-swift` to 0.7.4 and Rust `libc` to 0.2.190 (#1759, #1760).
- Remove a race between editor inlay edits and post-edit hint refresh in the test suite (#1756).

## [0.20.1] - 2026-10-03

### ✨ Features

- Make plugins generally available and extend them through API 8, API 9, and API 10 with tab-opening commands, progress and link nodes, configuration screens, shared storage, runtime prompts, tab visibility, Markdown content, and remote-host identity (#1726, #1727, #1729, #1733).
- Expand individual commit files in the native peer changes sidebar, preserving paths, badges, and expanded content across reconnects (#1736).
- Fold tool activity inside `/btw` side-question cards (#1735).

### 🐛 Fixes

- Resume bare Claude native forks before starting `/btw` side sessions, close failed forks, and report attachment errors accurately (#1734).
- Reconnect SSH helper clients after upgrades while preserving watch streams and subscriptions (#1731).
- Restore the initial collapsed state of the worktree filter (#1730).
- Start child processes in owned process groups before execution, reap them reliably, query plugin context providers concurrently, and bound `file/list` directory reads (#1732).

### 🏗️ Internal

- Harden architecture-scoped release builds and make workflow-dispatched releases repair historical project files before generation (#1724, #1725).
- Define the design and safety requirements for plugin webview panels and remote execution (#1728).

## [0.20.0] - 2026-10-03

### ✨ Features

- Extend plugins through API 6 and API 7 with slots, decorations, inline panels, events and requests, process execution, file capabilities, message and session menus, slash prompts, and context providers (#1713, #1716, #1720).
- Add production-ready On-device AI settings with reasoned Apple Intelligence availability, independent helper preferences, shared-model consent, and managed download, retry, cancellation, and removal flows (#1715).
- Coordinate SSH ACP sessions across Macs with one remote writer, persisted read-only transcript mirrors, and fenced takeover (#1714).
- Render delegated prompts as folding incoming bubbles, and let every agent answer side-agent input directly in the `/btw` card (#1697, #1709).
- Fill otherwise-empty non-main worktree metadata with a concise local task explanation, using Apple Intelligence first and the installed Qwen model as fallback (#1706).
- Give Alas-owned slash commands a moving prism badge and matching inline chips, with a static accessible treatment under Reduce Motion (#1710).

### ⚡ Performance

- Reuse recently released ACP transcript rows, park a full transcript window of row views, and stop re-measuring Markdown tables on every scroll tick (#1702, #1719, #1721).
- Compress compatible remote WebSocket traffic with negotiated `permessage-deflate` while retaining decoded-size limits and compatibility with uncompressed clients (#1707).
- Draw diff theme colors directly in standard sRGB (#1718).

### 🐛 Fixes

- Recover ACP sessions cleanly after terminal sign-in and stop warning that the Alas MCP server failed to start when an HTTP session reconnects to its existing agent (#1699, #1701).
- Keep large Remote Web and native-peer transcripts responsive and connected, with bounded snapshots, history pages, live batches, and explicit notices for oversized rows (#1705, #1712).
- Reconsider next-prompt suggestions after temporary focus loss, reject suggestions that manufacture approval for destructive operations, and cancel only the On-device AI requests owned by a disabled feature (#1700, #1715).
- Restore the right rail after startup recovery and include repository names in sidebar pull notifications (#1698, #1711).
- Reuse the established chip label font to prevent CoreText aborts during appearance changes (#1703).

### 🏗️ Internal

- Build each release artifact only for its requested architecture, verify bundled binaries before signing, and avoid duplicate PR-scoped compiler caches (#1708).
- Update the Rust `libc` and `rusqlite` dependencies (#1717, #1722).

## [0.19.22] - 2026-10-02

### ✨ Features

- Turn the Kanban plugin into a ticket tracker with `KAN-<n>` tickets, assignment to installed agents, worktree-backed execution, and agent replies captured as comments (#1666).
- Add native ACP goal controls and the `/btw` flow for read-only side questions, backed by hidden forked sessions and a dedicated side-question card (#1674, #1682, #1683, #1684, #1686).
- Move plugins to the `alas-plugins` catalog, run them as JavaScript in JavaScriptCore, and support catalog installation (#1678, #1680, #1688).
- Add plugin API 5 commands, notifications, session events, settings, secrets, web requests, timers, and right-pane panels (#1689, #1690, #1691).

### 🐛 Fixes

- Align inline ACP chips with the surrounding text baseline and avoid duplicate setup warnings (#1676, #1685).

### ⚡ Performance

- Keep diff panes, ACP transcripts, and the sidebar responsive by avoiding repeated re-tiling and whole-tree rendering during scrolling (#1679, #1687, #1692).

### 🏗️ Internal

- Update Rust to 1.99.0 and `tree-sitter-graphql` to 0.3.0 (#1675, #1694).
- Replace fixed waits in editor and repository-hook tests with deadline-based synchronization (#1693, #1695).
- Document macro validation, silent test-suite skips, and local submodule behavior (#1696).

## [0.19.21] - 2026-10-01

### ✨ Features

- Spin the sidebar's `↓N` badge while its pull runs, keep the current worktree selected on the first click, and only switch to that worktree when the badge is clicked again mid-pull (#1672).
- Show changelogs for skipped stable versions in the update dialog, newest first, down to the installed version (#1670).

### 🐛 Fixes

- Head Alas's own prompts about a delegated child as Alas notices in the parent transcript instead of as reports from the child, and say when the user cancelled a child's turn (#1664).
- Write plugin storage off the main thread, make clickable plugin view cards keyboard-accessible, and align plugin settings panes with the standard settings layout (#1661, #1667).
- Make the full issue and pull-request badge in ACP user messages trigger its hover card (#1668).
- Stop warning that the agent harness didn't start the Alas MCP server after a session re-attaches to an agent that survived an app restart (#1665).
- Hide the question message that repeats the first form field label (#1671).
- Theme invisible-character glyphs and the minimap background consistently with the selected code theme (#1660).
- Keep the main worktree first in the Peers sidebar, follow local project ordering, and resolve symlinked worktree destinations correctly (#1669, #1673).

## [0.19.20] - 2026-10-01

### ✨ Features

- Add plugin API 3 with native view tabs, a `tasks.start` capability, per-project plugin storage, and a Kanban plugin whose cards start agents in new worktrees (#1653).
- Persist an agent's advertised slash commands and skills so their pills and composer chips survive an app restart, appear in mirrors and forks before any attach, and keep their hover cards (#1659).
- Add selectable code themes for editors, diffs, merge views, ACP code blocks, and previews (#1658).
- Let a remote project share a path with a local project (#1648).
- Show directory names for detached worktrees in the sidebar (#1651).
- Show peer branch changes as an expandable folder tree and compare them using the viewing Mac's configured commit comparison mode (#1650).
- Badge absolute paths in the ACP composer and transcript (#1649).
- Let "Disable native subagents" cover Pi: sessions start through an Alas-owned `PI_ACP_PI_COMMAND` wrapper that excludes the `subagent`, `bg_wait`, and `subagent_supervisor` tools of the `pi-subagents` extension, chaining to any `PI_ACP_PI_COMMAND` you already set. Settings names installed Pi extensions Alas does not recognize instead of claiming full enforcement. Local sessions only (#1643).
- Add plugin canvas tabs, a Release plugin setting, and the Pixel Office plugin (#1635).
- Group peer working tree changes (#1636).

### 🐛 Fixes

- Hold every prompt to a delegated child with a requested model or reasoning until the selection is acknowledged. Prompts typed in the child's tab and tabs restored at launch can no longer run on the previous model (#1655).
- Render delegated prompts and child reports as cards instead of user bubbles, and keep them out of the user's Up next queue (#1654).
- Keep delegated children connected to Alas across an app restart by reattaching sessions that had a turn in progress (#1646).
- Isolate plugins per profile and keep Pixel Office within its fuel budget (#1647).
- Ignore editor hover while an overlay covers the editor (#1645).
- Hide the Peers section until a peer is paired (#1644).
- Set existing hook socket and isolated-profile runtime directories owned by the user to `0700`, and refuse directories that group or others can write (#1640).
- Mute the "Show earlier" button inside ACP tool-call bundles (#1637).

### 🏗️ Internal

- Tile peer transcripts on the AppKit scroller to reduce view overhead (#1642).
- Remove the experimental next-prompt suggestions.
- Update the Rust `png` and `tree-sitter-haskell` dependencies (#1638, #1652).

## [0.19.19] - 2026-09-29

### ✨ Features

- Make remote peers available without an experimental flag, following remote access and discoverability settings (#1625).
- Add an opt-in "Keep awake on power" setting that prevents idle sleep while remote control is ready and the Mac uses external power (#1624).
- Preselect a repository's own icon in the Add project dialog and keep following the repository file (#1622).
- Default new installations to chat launch mode, collapsed activity, an enabled minimap, and terminal tab title sync. Preserve saved preferences (#1621).

### 🐛 Fixes

- Open native peer transcripts at the latest message and load earlier messages while scrolling up (#1627).
- Show the active ACP task's one-based position in the chat task affordance (#1626).
- Label a delegated child's `session_send` report in its parent's transcript as "Report from <agent> child · <id>" instead of "Delegated prompt", and prefix the text the parent agent receives with the sending child's session and agent (#1632).
- Stop delegated Claude children from reporting through Claude's `SendMessage`/`ListAgents`, which reach unrelated Claude Code sessions on the same host: children never get those tools and are told to report only with `session_send`. "Disable native subagents" for Claude now also removes `Workflow`, `SendMessage`, and `ListAgents` (#1631).
- Stop false needs-input and permission notifications in ACP chats, and notify only when a permission is waiting for a human (#1628).

### 🏗️ Internal

- Support launching an isolated second instance with `ALAS_APP_SUPPORT_DIR`: its state, hook and zmx sockets, ACP brokers, remote Keychain items, and written preferences stay separate from the main instance (#1623).
- Add the v1 WebAssembly plugin contract and a Debug-only plugin host with capability approvals and execution limits (#1619).
- Stabilize Swift tests and remove remaining sources of flaky CI failures (#1633, #1634).
- Sync the SwiftTreeSitter package lockfile.

## [0.19.18] - 2026-09-29

### ✨ Features

- Add read-only delegation discovery (`agent_list` MCP tool, `alas agent list`) listing available ACP agents and their remembered model catalogs (#1608).
- Let `session_new` and `alas session new` pick the delegated child's model (`model`) and, for agents with a reasoning setting, its reasoning level (`reasoning`). Alas applies both before the child's first prompt and fails the child instead of falling back to a default (#1613).
- Add a per-agent "Disable native subagents" setting for Claude and Codex ACP sessions that removes their native subagent tools so they delegate through Alas child sessions; delegated children no longer see `session_new` in MCP discovery (#1609).
- Extend "Disable native subagents" to OMP: a launch-only settings overlay removes the `task` tool and makes eval `agent()`/`workpool()` spawning fail, without changing `~/.omp` or project settings (#1615).
- Support "Disable native subagents" for OpenCode: Alas denies the `task` tool for every OpenCode agent and verifies the effective permissions before each launch, failing the session when managed or other configuration keeps it enabled (#1616).
- Show the selected peer's worktree in the right rail (#1614).
- Keep the worktree filter hidden until needed, then pin it magnetically while scrolling (#1618).
- Limit auto-expanded live activity to the latest groups (#1612).

### 🐛 Fixes

- Preserve trailing reference chips when the composer remounts (#1598).
- Stop worktree rows from stretching under the filter scroll view (#1599).
- Keep dictation authorization callbacks off the main actor (#1611).

### 🏗️ Internal

- Update FFF, MLX Swift, Swift Collections, Swift Transformers, SwiftTreeSitter, and ZMX (#1600, #1601, #1602, #1603, #1604, #1605, #1606).
- Record the native-subagent adapter probe matrix (#1607).
- Widen the git-gud stream collection deadline for loaded CI shards (#1617).

## [0.19.17] - 2026-09-28

### ✨ Features

- Add a worktree filter row to the sidebar (#1584).
- Make the behind-upstream badge clickable to pull the latest changes (#1597).
- Prewarm issue branch names and show progress while creating worktrees (#1582).
- Show the active agent logo in the native peer transcript header (#1585).
- Show short ACP thoughts inline in their collapsed disclosure, stripping surrounding `**` markers (#1587).

### 🐛 Fixes

- Keep the main window movable outside the titlebar band and preserve its position when displays change (#1586).

### 🏗️ Internal

- Avoid quadratic alias rebinding in the attention inbox (#1583).
- Rebalance Swift tests into four measured CI shards (#1580).
- Update the tree-sitter-groovy grammar digest (#1581).

### 🐛 Fixes

- Keep rejected restored references as text and sync queued drafts after normalization.

## [0.19.16] - 2026-09-28

### ✨ Features

- Redesign the first-run welcome screen as an animated dusk sky (#1576).
- Add a forest scene to empty and loading worktree states (#1577).
- Generate on-device briefs for failed run scripts (#1573).

### 🐛 Fixes

- Improve light-theme contrast and remove dark-only color assumptions (#1578).
- Hide Summarize for empty ACP sessions and present completed summaries correctly (#1579).

### 🔧 Internal

- Isolate the cross-process model lease test from large concurrent CI batches.

## [0.19.15] - 2026-09-27

### ✨ Features

- Redesign the ACP activity fold so tool progress stays compact without hiding useful context (#1572).
- Render slash commands as pills anywhere in the ACP composer (#1567).
- Explain merge conflicts with the installed local text model (#1562).
- Report how scheduled chat agents finish (#1565).
- Transition newly created pull requests and merge requests directly to Inspect (#1548).

### 🐛 Fixes

- Compile ACP activity summary labels with Swift 6.3.
- Keep native peer transcript tails above the floating composer and align typed text with its placeholder (#1564).
- Make Summarize Session work when auto-run is enabled (#1569).
- Move blocking process, pipe, and checkpoint Git batch I/O off Swift's cooperative pool (#1561, #1568).
- Resolve timing races in peer, run, browser, and stack flows (#1553).

### 🏗️ Internal

- Replace fixed waits in terminal, ACP hydration, local-text download, and protocol-stop tests with event-driven synchronization (#1559, #1563, #1570).
- Update the tree-sitter-groovy grammar digest (#1566, #1571).

## [0.19.14] - 2026-09-27

### ✨ Features

- Add a Prepare action that pushes the branch and creates a GitHub pull request or GitLab merge request (#1546).
- Render remote peer sessions with native ACP transcript cards and show upstream pull request, merge request, and issue context in transcripts (#1537, #1556).
- Show file mention paths in composer popovers (#1535).
- Prefer Apple Intelligence for worktree name suggestions and fall back to an installed Qwen model for session titles (#1543, #1544).
- Enable MLX inference in release builds (#1549).

### 🐛 Fixes

- Bound and evenly space next-prompt fallback candidates (#1534, #1538).
- Defer mount changes while compensating transcript row height (#1539).

### 🏗️ Internal

- Reduce checkpoint Git and disk overhead by reusing resolved paths, batching object reads and index listings, hashing prepared blobs in one call, and removing incidental `fsync` calls (#1545, #1547, #1554, #1555).
- Rebalance CI test batches and stabilize run, local-text, settings, and concurrency-sensitive tests (#1533, #1536, #1540, #1542, #1550).
- Document the conventional commit title format.

## [0.19.13] - 2026-09-26

### ✨ Features

- Suggest concise worktree names from attached tickets with the on-device local text model, while preserving deterministic fallbacks and user edits (#1531).

### 🏗️ Internal

- Stabilize four settings and run-record tests that failed under CI scheduling contention (#1532).

## [0.19.12] - 2026-09-26

### ✨ Features

- Add on-device ACP session summaries and resume cards, backed by a shared local text model runtime (#1506).
- Recognize GitHub and GitLab pull request, merge request, and issue references in the composer and transcript, with inline chips and previews (#1522).
- Render ACP skills and slash commands as pills in the composer and transcript (#1474).
- Notify parent sessions automatically when delegated children finish or fail (#1499).
- Tell parent sessions when a delegated child blocks on a human decision (#1524).
- Redesign the native peer sidebar to match the repository tree (#1493).

### 🐛 Fixes

- Preserve typed reference chips through editing, copy, paste, and undo (#1497, #1529).
- Close deferred delegated-outcome gaps (#1507).
- Remove the checkpoint staging tree after a completed restore (#1528).
- Fix ACP composer sizing and a duplicate `insertText` override that broke the main build (#1494, #1496).
- Compile memory-pressure cancellation under Swift 6.3 strict concurrency.

### 🏗️ Internal

- Replace timing sleeps with deterministic waits across the test suites (#1500, #1501, #1502, #1505, #1511, #1514, #1515, #1516, #1517, #1518, #1520, #1521).
- Prune oversized suites, speed up Git-heavy suites, add test-growth reporting, and document the Swift test cost policy (#1503, #1504, #1510, #1512, #1519, #1530).
- Add the Swift Testing expert skill and fix nightly macro validation (#1508, #1509).

## [0.19.11] - 2026-09-25

### ✨ Features

- Add an opt-in, Debug-only experiment that suggests the next ACP prompt on-device and lets the user accept it with Tab (#1476).

### 🐛 Fixes

- Move the agent-hook socket accept loop off Swift's cooperative pool so long-lived listeners cannot starve async work or tests (#1473).

### 🏗️ Internal

- Wait for runs to reach the running state in tests instead of relying on a fixed delay (#1475).
- Update SwiftTransformers from 1.3.0 to 1.3.4 (#1478).

## [0.19.10] - 2026-09-25

### ✨ Features

- Group web-client sessions by their owning server and derive badge counts from gateway state (#1470).

### 🐛 Fixes

- Keep the ACP composer aligned with the transcript column on wide panes instead of stretching it across the window (#1471).
- Submit a required federated elicitation array with an empty selection: "required" now means the property must be present, and only a declared `minItems` constrains the item count (#1469).
- Report a failed submit to the composer and to remote clients when the writer lease is lost mid-send, and close a remote ACP session whose creation completed after its chat was disposed (#1468).
- Hide the new-chat empty state as soon as a prompt is queued (#1472).

## [0.19.9] - 2026-09-25

### ✨ Features

- Recover ACP chats after stalled startup or failed reconnection, with an immediate retry action and safeguards against stale attempts or uncertain prompt delivery (#1464).
- Show trusted peer sessions in the native sidebar and open their transcripts without switching to the remote hub (#1462).
- Preview pasted composer images on hover at their original aspect ratio (#1467).
- Show live narration and recent tool activity inside collapsed ACP activity groups (#1461, #1466).
- Use one clear "Insert code" action in review comment composers (#1463).

### 🐛 Fixes

- Keep explanations visible in activity-heavy ACP turns, preserve logical transcript sections across forks, and show the total duration only on the final activity block (#1466).

### 🏗️ Internal

- Restore Release configuration compilation for image hover previews.

## [0.19.8] - 2026-09-24

### 🐛 Fixes

- Preserve ACP tail scrolling when activity folds during scroll settling, retaining any bottom elastic overscroll without jumping back to the activity header. Layout corrections no longer count as user scrolling or resume paused tail-follow; downward scrollbar-track clicks continue paging into hidden newer messages.
- Keep workspaces checked out after deleting their originating workspace and recheck worktree ownership after checkpoint discovery (#1452, #1453).
- Refresh installed-language status immediately after installation (#1454).
- Adapt the ACP composer to narrow and wide windows without crowding its controls (#1456).
- Keep indeterminate loading indicators at their intended size (#1459).

### 🏗️ Internal

- Fix LSP hook approval test compilation and replace timing-based inlay-hint assertions with deterministic request synchronization (#1451, #1460).
- Add a repository worktree-create hook and update the Lassie review workflow.

## [0.19.7] - 2026-09-24

### ✨ Features

- Make scheduled tabs available by default and remove the Remote Hub feature flag (#1440, #1443).
- Approve nearby peer pairing inside Alas and run trusted repository startup hooks when a worktree opens (#1434, #1435).
- Generate fallback ACP session titles on-device, group transcript activity into readable sections, and fold completed turn activity (#1433, #1441, #1444).
- Scroll to staged review comments from the draft summary and include the selected comment in the composer context (#1442).

### 🐛 Fixes

- Restore ACP model and mode choices after reconnecting or detaching, serialize reconnect edits, and avoid duplicate ACP form prompts (#1430, #1431, #1446, #1450).
- Adapt composer controls to narrow windows and collapse the right rail when its selected worktree is deleted (#1423, #1448).
- Remove the duplicate remote server identity initializer (#1447).

## [0.19.6] - 2026-09-23

### 🐛 Fixes

- Refuse bulk checkout deletion when Alas cannot confirm the risk, keep worktree name carets stable during programmatic edits, and present the project icon picker correctly (#1420, #1425, #1429).
- Refresh federated peer lists after every state transition and close live remote sockets synchronously during shutdown (#1421, #1422).
- Preserve LSP semantic tokens and inlay-hint presentation while applying local editor changes (#1428).

### 🎨 Changed

- Replace the Alas app icon (#1424).

### 🏗️ Internal

- Isolate the web preview automation suite and split Swift CI into seven batches so the subprocess lane stays within its time budget (#1427).

## [0.19.5] - 2026-09-22

### ✨ Features

- Aggregate sessions from trusted Macs in the remote hub, route scoped messages to the owning peer, and keep peer session state in sync (#1419).
- Run approved repository startup hooks for terminal sessions and new worktrees, with content-hash approvals and local or SSH loading.

### 🐛 Fixes

- Fold checkout deletion into the forget workflow and fix Former Workspace entries, ownership tracking, and deletion safeguards (#1411).
- Restore each ACP session's mode, thinking level, permission level, and other configuration when reconnecting its worktree.
- Stop syntax colors and inlay hints from churning while typing (#1413).
- Collapse the right rail when the selected worktree is deleted, leaving the pane open for every other worktree.

## [0.19.4] - 2026-09-22

### ✨ Features

- Discover nearby Alas instances over Bonjour as the second phase of Mac-to-Mac federation, and bind peer records to verified key material (#1395, #1406).
- Shimmer the ACP thinking and working header while activity is live (#1394).
- Launch ACP-capable scheduled agents in a chat session with configurable agent and model selection (#1407).

### 🐛 Fixes

- Make ACP cursor dispatch atomic, start authentication-status listening before session creation, and send Cursor extension replies synchronously (#1392, #1402, #1403).
- Resolve and connect to discovered peers over IPv6 and handle deferred pairing edge cases (#1396, #1404).
- Prevent AppKit-injected menu items from crashing Alas on macOS 26 (#1399).
- Keep generated worktree and gg stack names free of duplicated branch prefixes (#1397, #1400).
- Center the gg action spinner and make Land Through Here start immediately while waiting for approvals (#1398, #1405).
- Prevent the Kotlin tree-sitter parser from hanging on truncated annotations (#1414).

### 🏗️ Internal

- Keep real Bonjour integration checks off hosted runners and isolate rename formatting tests from large ordinary Swift batches (#1412).

## [0.19.3] - 2026-09-22

### ✨ Features

- Record recent schedule firings, link them to run reports, and redesign the schedule editor with previews, weekday presets, and optional agent prompts (#1358, #1390).
- Add the first phase of Mac-to-Mac federation for reciprocal peer trust behind the Remote peers experiment (#1346).
- Render native ACP subagents as expandable child transcripts and support session notices, richer tool metadata, authentication status, and permission details (#1372, #1374, #1375, #1377, #1378, #1381).
- Open transcript links to absolute paths outside the current worktree and simplify worktree deletion (#1371, #1379).

### 🐛 Fixes

- Generate schedule worktree names accepted by the host and validate worktree branch names without filtering user input (#1361, #1370).
- Preserve GG trailers and fenced examples that use nested code-fence delimiters (#1376, #1383).
- Improve ACP compatibility and recovery for Cursor, Gemini, Copilot, OpenCode, Codex, and legacy brokers (#1373, #1380, #1385).

### 🎨 Changed

- Restyle checkpoint rows as inset cards with clearer state and actions (#1382).

### 🏗️ Internal

- Update Swift Markdown to 0.9.0 and relax timing in detached-child watchdog tests under heavy CI load (#1386, #1387).

## [0.19.2] - 2026-09-21

### ✨ Features

- Schedule scripts and agent launches by interval or time of day, with optional worktree creation, missed-run policies, and project-level pauses. The feature is available behind the Schedules preview flag (#1353).

### 🐛 Fixes

- Retry transient SQLite failures while saving run history and keep raw SQL out of user-facing alerts (#1355).
- Keep filtered worktree branch-name fields editable without dropping or moving keystrokes (#1354).
- Preserve short ACP conversation context during bursts of tool calls (#1357).
- Mark the original position of attached images in ACP user messages (#1356).

## [0.19.1] - 2026-09-20

### ✨ Features

- Show ghost-text argument hints for slash commands in the ACP composer (#1351).
- Animate completed ACP tool calls as they fold into their bundle header (#1344).

### 🐛 Fixes

- Keep transcript scrolling responsive over horizontally scrollable blocks and align collapsed tool-call cards to their bundle header (#1348, #1349).
- Fix run report header alignment and colors (#1347).
- Prevent the worktree branch-name caret from racing the first keystroke and give branch names more room before truncation (#1345, #1350).
- Restore hover and press feedback for the sparkle and run-script toolbar menus (#1342).

### 🎨 Changed

- Replace generic ellipsis icons with brain and hammer icons in ACP transcript rows (#1343).

## [0.19.0] - 2026-09-20

### ✨ Features

- Add an experimental remote hub to pair the web client with several Macs, switch between them, and see which ones need attention, with agent logos in the PWA (#1337, #1338).
- Collapse completed ACP tool calls into expandable groups and present expanded bundles as a header with individual member rows (#1332, #1340).
- Improve automatic checkpoint creation, status, and restore workflows (#1339).

### 🐛 Fixes

- Render Mermaid diagrams in the correct orientation (#1335).
- Preserve the selected worktree across multiple remote sessions (#1336).
- Collapse the draft summary rail on narrow review panes (#1333).

### 🏗️ Internal

- Rebalance Swift test shards to reduce CI runner contention (#1334).

## [0.18.7] - 2026-09-19

### 🐛 Fixes

- Prevent recursive minimap viewport updates from overflowing the stack (#1331).

### 🏗️ Internal

- Skip the build workflow for documentation-only and agent-configuration changes (#1330).

## [0.18.6] - 2026-09-19

### ✨ Features

- Redesign the agent launcher as a keyboard-driven switcher with persistent search (#1321).
- Redesign the mobile PWA and improve the run report output viewer (#1328, #1329).

### 🚀 Performance

- Improve editor undo performance (#1325).

### 🐛 Fixes

- Hide the project Spaces submenu when no spaces exist and stop sidebar commit counts from flickering (#1319, #1323).
- Show a loading state while opening discovered agent sessions and preserve unmatched launcher searches (#1324, #1327).
- Keep the worktree branch-name field responsive while typing (#1326).

### 🏗️ Internal

- Expose repository skills to Claude Code and update the Ubuntu CI dependency (#1313, #1322).

## [0.18.5] - 2026-09-18

### ✨ Features

- Add automatic ACP checkpoints before prompts and restore them from the transcript (#1317).
- Show incoming diffs and outgoing commits on sidebar worktree rows (#1310).

### 🐛 Fixes

- Coalesce concurrent ACP session attachments to avoid duplicate work (#1308).
- Restore agent availability when connecting to SSH hosts (#1293).
- Keep worktree branch fields editable and honor forced deletion of submodules (#1311, #1315).
- Make force deletion safer during worktree cleanup (#1318).
- Avoid a context-menu crash on macOS 27 (#1320).

### 🎨 Changed

- Simplify the composer hint row by removing the pulse dot and agent icon (#1312).
- Add the shared repository icon used by Alas configuration.

### 🏗️ Internal

- Restore, rebalance, and stabilize Swift CI coverage and asynchronous test fixtures (#1307, #1309, #1314, #1316).

## [0.18.4] - 2026-09-18

### ✨ Features

- Add repository-local `.alas/` configuration for shared icons, MCP servers, and default agents (#1296).
- Show the workspace checkout on worktree rows (#1301).

### 🐛 Fixes

- Correct Pi ACP background activity badges (#1298).
- Restrict repository configuration reads to bounded regular files and use every discovered icon (#1304).
- Recover stale remote Codex adapters after reconnecting (#1306).

### 🏗️ Internal

- Restore and stabilize Swift test coverage, split the suite into three CI lanes, and synchronize fake LSP transport messages (#1277, #1300, #1302, #1303).
- Measure Swift compilation performance and cache compiler outputs in CI (#1305).

## [0.18.3] - 2026-09-17

### ✨ Features

- Redesign the mobile PWA with a searchable repository list, bottom tab bar, and restyled session UI (#1285).
- Prefill attached issue links from the clipboard when creating a worktree (#1287).
- Show live reconnect status and recovery actions in ACP transcripts after an agent disconnects (#1290).
- Refine overflow badges for worktree agents in the sidebar (#1295).

### 🚀 Performance

- Improve worktree switching responsiveness (#1289).

### 🐛 Fixes

- Drain pending run-history writes before purging history (#1284).
- Prevent commit header chips from being truncated (#1288).
- Preserve compacted file-tree expansion state (#1291).
- Restore window dragging from empty regions in the workspace chrome (#1299).

### 🏗️ Internal

- Run the missing Rust, shell, and remote-web test harnesses in CI (#1286).
- Refresh the README screenshots and product artwork (#1294).

## [0.18.2] - 2026-09-16

### ✨ Features

- Add durable run history with report tabs (#1275).
- Show gg stack counts from the shared inbox stream (#1279).
- Collapse the base branch selector to an icon when the branch name does not fit (#1281).
- Show the main worktree's upstream status in the sidebar (#1283).

### 🐛 Fixes

- Correct review-feedback workspace routing (#1278).
- Restore toolbar menu hover feedback (#1280).
- Fix the repository header accessory layout (#1282).

## [0.18.1] - 2026-09-16

### ✨ Features

- Redesign sidebar rows and show local and remote worktree dirty or conflict status (#1266).
- Add content-shaped loading skeletons for the Files, Agent, and Run tabs (#1267).

### 🐛 Fixes

- Avoid unnecessary universal native builds when Xcode provides a single architecture (#1274).
- Make Alas CLI and Helper cache fingerprints stable across checkout paths while tracking toolchain and target inputs (#1276).

### 🏗️ Internal

- Add the local Lassie skill and update repository agent guidance.

## [0.18.0] - 2026-09-16

### ✨ Features

- Add repository-shared file and folder bookmarks with a resizable Files drawer (#1256).
- Show an in-app notification after a run completes successfully (#1265).

### 🚀 Performance

- Improve editor scrolling and preserve stable inlay hints with chunked caching and targeted layout updates (#1258).

### 🐛 Fixes

- Keep newly written attention observations from being pruned in the same operation (#1259).
- Add press feedback to the Sparkles and Run toolbar menus (#1260).
- Prevent AppKit from showing a text-view description dump as an editor tooltip (#1262).
- Move the workspace checkout preview launcher into the ACP toolbar (#1263).

### 🎨 Changed

- Make the worktree Run tab always available (#1261).
- Replace thick pane dividers with thin hairlines while preserving their drag targets (#1264).

### 🏗️ Internal

- Isolate worktree cleanup test fixtures from production persistence (#1257).
- Refresh the README to match the current product (#1255).

## [0.17.8] - 2026-09-16

### 🐛 Fixes

- Make Ghostty runtime callbacks executor-safe under Swift 6 (#1252).
- Synchronize cross-thread ACP terminal, Mermaid layout, and pasteboard callback state (#1253).
- Keep shortcut and Markdown preview resources confined to the main actor through teardown (#1254).

### 🏗️ Internal

- Increase the release workflow timeout to accommodate signed Intel builds.

## [0.17.7] - 2026-09-15

### ✨ Features

- Allow transparent backgrounds for project icons (#1245).
- Show editor LSP results and progress as in-app notifications (#1249).

### 🐛 Fixes

- Prevent retired transcript rows from remounting during delayed layout invalidation, and avoid redundant same-width row-root updates (#1246).
- Wait for cancelled ACP prompt requests to settle before sending steering replacements (#1248).
- Prevent cleanup from restoring worktrees while another deletion is still moving them to Git trash (#1247).
- Prevent project FSEvents watcher teardown from trapping on its background queue under Swift 6 (#1251).

### 🎨 Changed

- Make the right-pane icon rail the permanent navigation and reveal control (#1250).

## [0.17.6] - 2026-09-15

### ✨ Features

- Allow projects to override the default agent used for new worktrees, the agent launcher, and run-script writing help (#1243).

### 🚀 Performance

- Reduce editor repaint and scroll-anchor layout work (#1233).
- Apply ordinary editor source edits incrementally (#1235).
- Update editor line offsets incrementally for source edits (#1238).
- Keep untouched inlay hints stable while typing (#1239).
- Limit editor highlight invalidation to affected display ranges (#1241).

### 🐛 Fixes

- Prevent file-watcher crashes under Swift 6 (#1237).
- Prevent FSEvents watcher teardown from trapping on its background queue under Swift 6 (#1244).
- Restore nested sidebar context menus (#1240).
- Keep worktree rows stable when agent badges appear or disappear (#1242).

### 🏗️ Internal

- Adopt Swift 6 language mode (#1234).
- Update the LSP root-exit test for the scoped-lock implementation (#1236).

## [0.17.5] - 2026-09-15

### ✨ Features

- Expand editor LSP support with code actions, rename, signature help, semantic tokens, snippets, navigation, and source-preserving inlay hints (#1232).
- Add detected stack templates to the New Run Script dialog (#1221).

## [0.17.4] - 2026-09-14

### ✨ Features

- Group remote sessions by worktree (#1230).
- Improve workspace recovery with guided repair actions (#1229).
- Add agent icons to the ACP fork menu (#1227).
- Add a material rail to the editor minimap (#1225).
- Refine notification inbox badges and grouping (#1231).

### 🐛 Fixes

- Preserve transcript scrolling over Markdown tables (#1226).
- Prevent read-only mirrored transcripts from flashing during updates (#1228).

### 🎨 Changed

- Show larger GG pull-request chips and the current branch PR in the Commits header (#1224).
- Align Run tab preview controls with the toolbar (#1223).
- Use the worker glyph for agents in the right rail (#1222).

## [0.17.3] - 2026-09-14

### ✨ Features

- Animate sidebar and right-pane collapse transitions (#1220).
- Add writing help for run scripts (#1215).
- Add hover and press feedback to center-pane toolbar controls (#1213).

### 🐛 Fixes

- Make ACP queue "Send now" non-destructive and redesign Up next rows (#1214).
- Prevent attention badge flashes while debounced transitions are pending (#1216).
- Restore reliable space-pager swipe navigation (#1219).
- Fit Agent sidebar card metadata instead of truncating it (#1206).
- Correct Homebrew cask verification trust.

### 🎨 Changed

- Float right-pane header bands inside the icon rail (#1217).

### 🏗️ Internal

- Add the Alas build run script and its test harness.
- Update `tree-sitter-cmake` to 0.7.5 (#1218).

## [0.17.2] - 2026-09-13

### ✨ Features

- Add recoverable worktree checkpoints with previews and transactional restore (#1187).

### 🐛 Fixes

- Prevent layout crashes in editor and transcript minimaps (#1205).
- Collapse earlier attention history by default and use a tray icon (#1207).
- Hide the Changes checkpoint section when it is empty (#1211).
- Match the MCP "Switch to HTTP" button styling to Reconnect (#1212).

### 🎨 Changed

- Simplify ACP transcript minimaps into conversation blocks and refine their density (#1209, #1210).
- Keep the attention sidebar UI behind its debug flag (#1208).

## [0.17.1] - 2026-09-13

### 🎨 Changed

- Enable the Agent tab by default, removing its preview gate (#1204).
- Enable the right-pane icon rail by default and migrate existing preferences (#1203).

## [0.17.0] - 2026-09-12

### ✨ Features

- Add worktree-scoped browser tabs with loading and error feedback (#1193).
- Add owner-scoped MCP and CLI automation for web previews (#1197).
- Present the attention inbox as a popover and allow dismissing individual items (#1196).
- Add minimaps to code editors and ACP transcripts (#1201).
- Add an optional icon rail for the right pane behind a preview flag (#1200).

### 🐛 Fixes

- Resolve loopback and numeric preview hosts without unnecessary DNS lookups (#1194, #1199).
- Correct the Send/Queue split-button chevron color, height, and hit target (#1195).
- Use a bell icon for the notification inbox (#1202).

### 🏗️ Internal

- Prevent cooperative-executor starvation in Agent Hook CLI socket tests (#1199).

## [0.16.3] - 2026-09-12

### ✨ Features

- Add a needs-attention inbox for worktrees with actionable notifications (#1179).
- Show delegated sessions as a tree in the Agent tab (#1191).

### 🎨 Changed

- Reopen the right pane on Changes by default (#1188).
- Unify the Send split button and prevent it from shrinking (#1189).

### 🏗️ Internal

- Stop pinning RemoteWeb asset cache-bust versions in tests (#1190).

## [0.16.2] - 2026-09-11

### ✨ Features

- Show worktree cleanup results as they arrive (#1183).
- Add loading placeholders to the Run tab (#1181).

### 🐛 Fixes

- Treat cancelled Git refreshes as cancellations instead of failures (#1186).
- Keep workspace title hover actions within their intended boundary (#1185).
- Correct OMP agent logo colors (#1182).

### 🎨 Changed

- Polish the Agent tab with provider logos, status colors, compact cards, and clearer controls (#1184).
- Unify the queue split-button color (#1180).

## [0.16.1] - 2026-09-11

### ✨ Features

- Add an Agent tab with worktree-scoped session status, history, context usage, plans, and controls (#1176).
- Add OMP as a native terminal and ACP provider (#1177).
- Use compact right-pane tab labels when space is limited (#1175).

### 🐛 Fixes

- Improve merged-worktree cleanup for forks, GitLab pagination, forge-verified branch deletion, and buffers edited during cleanup (#1174).

### 🏗️ Internal

- Make run-script failure notifications clearer and easier to dismiss (#1178).

## [0.16.0] - 2026-09-11

### ✨ Features

- Detect merged, idle worktrees and clean up or archive them in bulk (#1173).
- Schedule ACP chat messages for later delivery (#1170).
- Add an optional Run tab with per-worktree command history and controls (#1167).
- Move local worktrees to repository trash before cleaning them up in the background (#1169).
- Group changed files by directory in the remote web interface (#1172).

### 🐛 Fixes

- Stop Cmd-P content search from hanging while scrolling (#1154).
- Prevent a black viewport gap when launching the remote web interface on Mobile Safari (#1155).
- Keep GitGud's Prepare state stable while mutations rewrite refs (#1156).
- Stabilize ACP transcript scrolling during row resizing, rebound, and tail following (#1165).
- Preserve queued ACP prompts when steering an active turn (#1166).
- Retry MCP registration throughout the existing grace period (#1168).

### 🏗️ Internal

- Increase repository logo size in the workspace overview (#1153).
- Make workspace checkout creation match the repository add control (#1171).

## [0.15.5] - 2026-09-09

### ✨ Features

- Show live GitGud landing progress in a dedicated tab (#1152).
- Improve remote worktree Changes and Files tabs (#1134).
- Polish the workspace sidebar and overview (#1136).

### 🐛 Fixes

- Retry MCP registration when the first attempt does not complete (#1135).
- Restore ACP models supplied through configuration options (#1137).

## [0.15.4] - 2026-09-09

### ✨ Features

- Polish the workspace interface with sidebar creation, compact actions, themed dialogs, scoped validation, a dedicated checkout inspector, and new layout coverage (#1133).

## [0.15.3] - 2026-09-08

### ✨ Features

- Add multi-repository workspaces with coordinated checkouts, sessions, terminals, reviews, and automation (#1095).
- Add read-only Changes and Files tabs to the remote web interface (#1124).
- Show worktree session state in sidebar badges (#1130).
- Notify when run scripts finish (#1131).

### 🐛 Fixes

- Prevent duplicate project identifiers from crashing app state restoration (#1129).
- Harden workspace checkout creation, repair, and cleanup (#1128).

### 🏗️ Internal

- Refine worktree session badge layout and styling (#1132).

## [0.15.2] - 2026-09-07

### ✨ Features

- Add web-based worktree creation (#1122).
- Add the commit and publish workflow to the Changes view (#1125).

### 🐛 Fixes

- Keep long outdated-thread lists inside a scrollable drawer (#1126).
- Populate the stacked-diffs mode submenu in worktree rows (#1127).

### 🏗️ Internal

- Render Codex commentary as prose instead of raw-text cards (#1123).

## [0.15.1] - 2026-09-05

### ✨ Features

- Add styled code boxes for triple-backtick fences in Markdown editors (#1121).

### 🐛 Fixes

- Prevent startup crashes when bundled themes cannot be loaded (#1120).

### ⚡ Performance

- Skip unchanged ACP transcript scroll layout passes (#1118).

### 🏗️ Internal

- Make the AppKit scroller the only Changes, diff, and review path and remove the legacy SwiftUI implementations (#1119).

## [0.15.0] - 2026-09-05

### ✨ Features

- Add push-to-talk dictation to the ACP chat composer (#1115).

### 🐛 Fixes

- Hide the ACP provider pill when no alternative provider is available (#1117).
- Draw diff gutters only for dirty rows (#1116).
- Dismiss failed GitGud sync preparation cleanly (#1113).

### 🏗️ Internal

- Update the Rust `tree-sitter-proto` crate to 0.6.0 (#1114).

## [0.14.29] - 2026-09-04

### ✨ Features

- Add a context menu for creating files and folders at the worktree root (#1112).

### 🐛 Fixes

- Keep refresh spinners animating while active (#1110).

### 🏗️ Internal

- Update the Rust toolchain to 1.98.1 (#1111).

## [0.14.28] - 2026-09-03

### ✨ Features

- Add file and folder actions (#1109).

### 🐛 Fixes

- Keep spinners animating while active (#1108).
- Show GitGud amend progress during amend operations (#1107).
- Restore editor tab view state correctly (#1105).
- Accept code editor completions reliably (#1106).

## [0.14.27] - 2026-09-02

### ✨ Features

- Add file and image review comments (#1104).
- Show GitGud sync progress (#1102).

### 🐛 Fixes

- Hide removal actions for main worktrees (#1101).

### 🏗️ Internal

- Clean up test windows (#1103).

## [0.14.26] - 2026-09-02

### 🐛 Fixes

- Finish GitGud sync when the terminal prints its summary (#1100).
- Show stacked diff modes correctly in worktree rows (#1099).
- Avoid refreshing GitGud state before commit dialogs open (#1098).

## [0.14.25] - 2026-08-31

### ✨ Features

- Add repository import sources to new project creation (#1097).

### 🐛 Fixes

- Prevent GitGud stack refresh blinking after state updates (#1096).

## [0.14.24] - 2026-08-31

### ✨ Features

- Show ACP message timestamps and tool durations (#1092).

### 🐛 Fixes

- Keep commit headers sized correctly (#1076).

### 🏗️ Internal

- Update the Rust `tree-sitter-graphql` crate to 0.2.1 (#1077).
- Update the Rust `tree-sitter-language` crate to 0.1.8 (#1093).

## [0.14.23] - 2026-08-26

### ✨ Features

- Copy repository-relative diff filenames from regular and review diff headers (#1075).

### 🐛 Fixes

- Wait for queued staging before running `gg` amend and absorb mutations (#1074).
- Close supported live ACP adapter sessions when tabs are permanently closed or deleted (#1073).

## [0.14.22] - 2026-08-25

### ✨ Features

- Delete persisted ACP agent sessions through `session/delete` (#1072).
- Render ACP context compaction events in transcripts (#1070).

### 🐛 Fixes

- Fall back to stable glyph diff row heights (#1069).
- Hide the required default ACP provider from provider choices (#1068).

### 🏗️ Internal

- Restyle ACP working entries (#1071).

## [0.14.21] - 2026-08-25

### ✨ Features

- Preserve Codex phases and retries in ACP transcripts (#1065).

### 🐛 Fixes

- Keep focus stable in the worktree branch name field (#1066).

### 🏗️ Internal

- Update the Rust `tree-sitter-proto` crate to 0.5.0 (#1067).

## [0.14.20] - 2026-08-25

### ✨ Features

- Support configurable ACP adapter providers (#1064).
- Import MCP configs from the clipboard (#1063).

### 🐛 Fixes

- Wrap long branch names in worktree inputs (#1062).
- Place the cursor correctly after paired quotes (#1061).
- Prevent input-request scroll jumps in chat (#1060).

### 🏗️ Internal

- Update the Rust `tree-sitter` crate to 0.26.13 (#1054).

## [0.14.19] - 2026-08-22

### ✨ Features

- Enable selectable diff text (#1048).
- Speed up the stack entry picker (#1051).

### 🐛 Fixes

- Refresh stale Changes state after `gg` mutations (#1050).
- Space the followed revision row correctly in review views (#1052).

### ⚡ Performance

- Speed up diff review rendering and selection persistence (#1053).

### 🏗️ Internal

- Update Rust toolchains to 1.98.0 (#1049).

## [0.14.18] - 2026-08-20

### ✨ Features

- Restore the selected ACP model after restarting an attached session (#1046).

### 🐛 Fixes

- Show `gg` amend failures directly in the Changes preparation flow (#1047).

## [0.14.17] - 2026-08-19

### ✨ Features

- Virtualize the Changes tab scrolling for large working trees, commit lists, and stashes (#1044).
- Improve AppKit diff scrolling and row highlighting behavior (#1045).

## [0.14.16] - 2026-08-18

### 🐛 Fixes

- Recover cleanly from interrupted startup before reopening projects (#1042).
- Prevent the `gg` changes sidebar from flashing during stack updates (#1043).

## [0.14.15] - 2026-08-18

### ✨ Features

- Render invisible and warning characters in the code editor (#1041).

### 🐛 Fixes

- Resume imported ACP sessions when loading the original session fails (#1039).
- Keep the remote address picker compact (#1038).
- Restore Kotlin syntax highlighting (#1037).

### 🏗️ Internal

- Remove the hidden Missions feature and its supporting runtime (#1040).
- Update Ghostty cache guidance.

## [0.14.14] - 2026-08-15

### ✨ Features

- Autocomplete issues in the attach issue dialog (#1036).

## [0.14.13] - 2026-08-15

### ✨ Features

- Add built-in LSP presets for the newly bundled grammars (#1035).
- Add message quote actions in chat (#1034).
- Add 24 more tree-sitter language grammars (#1033).

### 🐛 Fixes

- Drop dead space in the mode-locked agent launcher (#1030).

### 🏗️ Internal

- Deliver every tree-sitter grammar through a single Rust staticlib
  (`ThirdParty/treesitter-pack`) instead of 22 SwiftPM packages and six
  vendored grammar trees. Grammars are now cargo dependencies, and highlight
  queries are compiled into the binary rather than looked up in SPM resource
  bundles at runtime.
- Kotlin highlighting moved from the stale `fwcd/tree-sitter-kotlin` grammar
  to the maintained `tree-sitter-kotlin-ng`, with a highlight query
  hand-written for it (the grammar ships none upstream).
- Warm nightly release caches for arm64 (#1029).

## [0.14.12] - 2026-08-14

### 🐛 Fixes

- Keep new draft review comments interactive (#1027).
- Group remote sessions by repository with stable ordering (#1026).

### 🏗️ Internal

- Speed up CI release builds (#1028).

## [0.14.11] - 2026-08-14

### ✨ Features

- Lock the agent launcher surface from the empty state (#1025).
- Show alerts when run scripts fail (#1023).

### 🐛 Fixes

- Rename the new repo script to the new repository script (#1024).
- Load `gg` stacks before PR status (#1021).
- Prevent ACP chat scroll jumps after reading (#1022).
- Avoid `gg` stack query timeouts (#1020).

## [0.14.10] - 2026-08-13

### 🐛 Fixes

- Keep the draft commit editor focused while typing (#1019).

## [0.14.9] - 2026-08-12

### ✨ Features

- Make AppKit diff scrolling the production implementation across diff, review, and split-preview panes (#1018).
- Move the worktree issue attachment action into the new-worktree dialog header (#1017).

### ⚡ Performance

- Cache pinned diff rows in AppKit mode to avoid repeated retention scans during viewport updates (#1016).

## [0.14.8] - 2026-08-11

### ✨ Features

- Attach issues when creating new worktrees (#1013).
- Gate the hidden Missions runtime (#1011).

### 🐛 Fixes

- Recover `gg` stacks while detached (#1015).
- Pair dead-key delimiters and keep reachable field pairing (#1010).

### 🏗️ Internal

- Extract the reusable issue flow (#1012).
- Remove the `.superpowers` directory (#1009).
- Split root presentation handlers to keep release builds type-checkable.

## [0.14.7] - 2026-08-11

### ✨ Features

- Add Mission deletion (#995).
- Add GG-ID copy actions to the commit menu (#996).
- Support dragging paths and SHAs into agents and terminals (#998).
- Filter files in the review diff rail (#999).
- Show the full `gg` stack in Changes (#1007).
- Add paired delimiters to authored composers (#1008).

### 🐛 Fixes

- Fix the global Mission center pane layout (#994).
- Mention the folder picker in ACP context (#997).
- Keep the commit description scroller at the right width (#1000).
- Fix ACP tool card scrolling (#1001).
- Ellipsize review rail feedback (#1002).
- Clear stale editor undo actions (#1003).
- Open restored review comment editors (#1004).
- Highlight review replies (#1005).
- Prevent post-sync `gg` refreshes from leaving actions loading (#1006).

## [0.14.6] - 2026-08-07

### ✨ Features

- Improve the `gg` split pane UX (#993).
- Follow `gg` stack entries by GG-ID (#992).

### 🐛 Fixes

- Keep AppKit diff scroll position when the first review comment composer appears (#988).
- Snap review file-click scrolling instead of always animating (#991).
- Anchor the follow revision popover (#990).
- Stop localizing the PR/MR number in the `gg` inbox pane (#989).

## [0.14.5] - 2026-08-07

### ✨ Features

- Make the ACP AppKit transcript scroller the only implementation (#987).
- Improve followed revision controls (#983).

### 🐛 Fixes

- Preserve `zsh` run script exit statuses (#986).
- Stop false cursor permission notifications (#985).
- Honor the default launch surface for the `⌥⌘T` launcher shortcut (#981).
- Expand the commit description scroller (#982).

### ⚡ Performance

- Cache diff syntax highlighting and hunk heights during scroll (#984).

## [0.14.4] - 2026-08-07

### ✨ Features

- Migrate diff panes to the AppKit scroller (#980).

### 🐛 Fixes

- Recover cancelled `gg` stack refreshes (#979).

### 🏗️ Internal

- Add and fix manual release workflow publication.

## [0.14.3] - 2026-08-06

### ✨ Features

- Add sticky commit review revisions (#971).
- Show worktree deletion progress (#977).

### 🐛 Fixes

- Keep short commit details non-scrollable (#973).
- Stage changes optimistically (#974).
- Avoid blocking app startup on Mission loading (#975).
- Smooth ACP transcript fling rebound (#976).
- Hide the Stacked Diffs Mode menu when `gg` is globally disabled (#978).

### ⚡ Performance

- Smooth long commit list scrolling (#972).

## [0.14.2] - 2026-08-06

### ✨ Features

- Add queue parity for the remote web client (#964).
- Redesign `git-gud` inbox cards (#965).
- Stabilize the AppKit transcript scrollbar (#966).
- Add directional tab navigation shortcuts (#970).

### 🐛 Fixes

- Show a loading screen while the repository loads (#963).
- Hide workspace context from ACP session titles (#967).
- Add the Kotlin LSP install recipe (#969).

### 🏗️ Internal

- Rename park changes terminology to stash changes (#968).

## [0.14.1] - 2026-08-05

### ✨ Features

- Prefill manual Mission ticket metadata from linked web pages (#962).

### 🐛 Fixes

- Make ACP tail-follow pause reachable while scrolling responsively and tolerate closed broker reads (#959, #960).
- Fix changed file row clicks (#961).
- Polish the sidebar worktree sort control chrome (#958).

## [0.14.0] - 2026-08-05

### ✨ Features

- Add issue-driven Mission workflows, cross-repository Mission legs, and provider-neutral Mission sources (#940, #944, #957).
- Add Finder-style file actions and worktree sorting controls in the sidebar (#952, #954).
- Add support for reopening closed tabs (#956).
- Support dragging files out of Alas into other apps (#955).
- Stream progressive `git-gud` inbox refresh and sync feedback (#938, #939).
- Improve transcript Markdown rendering and native Mermaid preview support (#929, #932).
- Add edit mode to the run script palette (#930).

### 🐛 Fixes

- Re-apply editor theme styling after remote file loads and keep autocomplete visible (#941, #953).
- Make the ACP AppKit transcript scroller usable for scrolling back, fix slash-command autocomplete, and avoid one wedged broker hanging every session (#934, #942, #950).
- Refuse outsized ACP whole-file reads and order requests by acceptance (#946).
- Fix stale `git-gud` land eligibility and preserve input across availability probes (#935, #947).
- Stop external Markdown buffer observer loops (#937).
- Keep imported worktree activity timestamps based on HEAD commits (#951).
- Cap expanded commit details and bound diff review rendering work (#936, #949).

### 🏗️ Internal

- Cover the ACP undeliverable-response fallback and new scroller behavior with focused tests (#943, #945).
- Update Rust crate `base64` to 0.23.1 and BeautifulMermaidSwift to 1.0.4 (#933, #948).
- Clarify run script activation comments (#931).

## [0.13.10] - 2026-08-02

### 🏗️ Internal

- Publish patch release from the current `0.13.10` version line.

## [0.13.9] - 2026-07-31

### ✨ Features

- Stream progressive `git-gud` inbox refresh feedback (#938).
- Show progressive `git-gud` sync feedback (#939).

### 🐛 Fixes

- Stop external Markdown buffer observer loops (#937).

## [0.13.8] - 2026-07-30

### 🐛 Fixes

- Fix ACP slash-command autocomplete rendering and missed suggestions (#934).
- Preserve `git-gud` new-worktree input across availability probes (#935).

### 🏗️ Internal

- Bound the diff review render tree to avoid excessive review surface work (#936).

## [0.13.7] - 2026-07-30

### ✨ Features

- Improve ACP transcript markdown rendering (#929).
- Add edit mode to the run script palette (#930).
- Render native Mermaid diagrams in Markdown previews (#932).

### 🏗️ Internal

- Clarify run script activation comments (#931).
- Update BeautifulMermaidSwift to 1.0.4 (#933).

## [0.13.6] - 2026-07-29

### 🐛 Fixes

- Preserve the first typed character when creating a new `git-gud` worktree (#926).
- Bound static diff pane height to avoid overexpansion (#927).
- Keep diff word wrap pane-local and off by default (#928).

## [0.13.5] - 2026-07-27

### ✨ Features

- Add semantic icons to the right sidebar sections (#925).

### 🐛 Fixes

- Lazily render diff accessory segments to reduce unnecessary diff surface work (#922).

### 🏗️ Internal

- Design the right sidebar section icon system (#923).
- Simplify active stack section titles (#924).

## [0.13.4] - 2026-07-27

### 🏗️ Internal

- Rename stacked diff mode UI text and simplify the stack icon design (#921).

## [0.13.3] - 2026-07-25

### ✨ Features

- Add per-message ACP session forking, including fork persistence, attachment restoration, and transcript presentation (#920).

### 🐛 Fixes

- Initialize the new worktree name field correctly in `git-gud` flows (#917).
- Update the new worktree `git-gud` mode control (#918).
- Remove the segmented control focus ring in the shared UI control (#919).

## [0.13.2] - 2026-07-24

### ✨ Features

- Improve the new run script creation dialog (#913).

### 🐛 Fixes

- Fix script palette sizing in run script flows (#912).
- Fix image diff scroll handling and drag panning (#914).
- Fix `git-gud` mode submenu flicker (#915).
- Break an image-section rematerialization live-lock in diff review (#916).

## [0.13.1] - 2026-07-24

### ✨ Features

- Add image diffs across commit, staged, stash, range, review request, and review changes panes (#911).

## [0.13.0] - 2026-07-24

### ✨ Features

- Add run scripts with persistent script storage, launch flow, palette support, and editor tab integration (#910).
- Surface `git-gud` stack sync readiness and sync actions in Prepare (#907).

### 🐛 Fixes

- Preserve persistent terminal tabs across Alas instances (#903).
- Match `git-gud` mode segmented control styling in the new worktree dialog (#904).
- Mute the pending stack indicator in sidebar rows (#906).
- Make stack review chips clickable from the changes preparation view (#908).
- Increase the ACP plan pill minimum size (#909).

### 🏗️ Internal

- Update Rust crate `base64` to 0.23 (#905).

## [0.12.7] - 2026-07-23

### ✨ Features

- Simplify the ACP task plan toolbar and compact plan controls (#898).

### 🐛 Fixes

- Remove the duplicate `git-gud` mode label in the new worktree dialog (#899).
- Use the stack icon for the `git-gud` sidebar badge (#900).
- Keep the Cmd-P result list in sync with the search model (#901).
- Apply data-based row identity to mention, slash, completion, repository, and review target pickers (#902).

## [0.12.6] - 2026-07-23

### ✨ Features

- Add mode selection to new `git-gud` worktree creation (#896).

### 🐛 Fixes

- Render ACP transcript rows eagerly to prevent overlapping messages (#892).
- Measure ACP transcript text height independent of view bounds (#897).

### 🏗️ Internal

- Quiet the `git-gud` sidebar stack marker (#895).

## [0.12.5] - 2026-07-22

### ✨ Features

- Add worktree-level `git-gud` mode controls (#891).

### 🐛 Fixes

- Restore composer focus after connecting a new ACP chat (#890).
- Memoize markdown row measurement to avoid transcript scroll beachballs (#889).

## [0.12.4] - 2026-07-22

### 🐛 Fixes

- Add the new diff comment composers and focus handling (#888).
- Fix feedback lane layout recursion in diff review surfaces (#886).
- Send the `Content-Type` header on GitLab `glab api --input` requests (#887).

### 🏗️ Internal

- Update Rust crate `libc` to v0.2.189 (#885).

## [0.12.3] - 2026-07-21

### ✨ Features

- Add typed `git-gud` stack mutation commands and stack-aware change preparation (#871, #873).
- Add native `git-gud` stack lifecycle workflows, split commit editor, and commit workflow menu (#874, #875, #876).
- Add graceful binary file handling and breadcrumb context menus (#881).
- Add ACP go-to-newest affordance in chat (#883).
- Add localhost HTTP transport and registration detection for the built-in Alas MCP server (#884).

### 🐛 Fixes

- Align `git-gud` workflow capability policies (#878).
- Right-align stack PR chips and make them clickable (#882).

### 🏗️ Internal

- Centralize the `git-gud` mutation lifecycle (#872).
- Add native workflow acceptance checks (#877).
- Update Rust crate `libc` to v0.2.188 (#880).

## [0.12.2] - 2026-07-21

### 🐛 Fixes

- Avoid duplicate branch username prefixes in `git-gud` workflow branches (#863).
- Lighten diff review stream row identity to reduce unnecessary row churn (#866).

### 🎨 Changed

- Simplify diff context expansion controls (#864).

### 🏗️ Internal

- Update `actions/checkout` to v7.0.1 and Rust crate `libc` to v0.2.187 (#865, #867).
- Add native `git-gud` workflow integration design and implementation plans (#868, #869).

## [0.12.1] - 2026-07-20

### ✨ Features

- Add the `git-gud` stacked-diffs inbox triage tab and harden the phase 4 flow (#860).

### 🐛 Fixes

- Avoid full-row comparisons in review rendering (#861).
- Expand row pill layout in diff views (#862).

## [0.12.0] - 2026-07-20

### ✨ Features

- Add optional `git-gud` stacked diffs integration for Alas worktrees (#850).
- Add GG stack actions and drawer flows (#854).
- Harden stacked-diffs agent integration and MCP prompt injection (#858).

### 🐛 Fixes

- Cache streamed ACP message indices and stabilize transcript tail restoration (#845, #846).
- Bound SourceKit `xcrun` availability probing (#847).
- Process incremental ACP `toolCallUpdate` content correctly (#849).
- Improve wrapped diff scroll performance (#851).
- Avoid idle durable state invalidations and keep ACP broker polling alive for connection lifetime (#852, #853).
- Address GG post-merge review feedback and refresh clean topology from a surviving worktree (#855, #857).

### 🏗️ Internal

- Update Rust crates `serde` and `serde_json` (#848, #859).

## [0.11.8] - 2026-07-18

### 🐛 Fixes

- Throttle streaming text row publishes to display rate in ACP transcripts (#838).
- Bound live terminal tail rendering for ACP sessions (#839).
- Cache ACP transcript plans incrementally (#840).
- Avoid blocking terminate-all flows on `zmx ls` (#841).

### 🏗️ Internal

- Refresh README feature list and adopt the agent-loop tagline (#833).

## [0.11.7] - 2026-07-18

### 🐛 Fixes

- Restore code-host authentication for SSH workspaces (#830).
- Preserve ACP brokers across helper restarts (#831).
- Show a loading screen instead of a disconnected flash during remote web startup (#832).

## [0.11.6] - 2026-07-18

### 🐛 Fixes

- Preserve integer parameters through ACP broker JSON round-trips (#829).

## [0.11.5] - 2026-07-18

### ✨ Features

- Make injected MCP tools discoverable via ACP first-prompt preambles (#825).
- Add pi parity for Alas tools through CLI environment injection and pi-mcp-adapter support (#828).
- Restart local ACP sessions through the broker (#826).

### 🐛 Fixes

- Break split-pane row-height sync live-locks that could beachball diff views (#827).

## [0.11.4] - 2026-07-17

### ✨ Features

- Support keyboard range selection in review flows (#822).

### 🐛 Fixes

- Prevent ACP transcript live-locks in the chat view (#823).
- Auto-expand commit descriptions in the commit details tab (#824).
- Render diff expansion actions inline (#820).
- Improve the diff comment send button (#821).

## [0.11.3] - 2026-07-16

### ✨ Features

- Add a review target palette with Shift-Command-R plus CLI and MCP range support (#818).
- Add diff context expansion controls (#817).

### 🐛 Fixes

- Keep expand pills aligned with diff text (#814).
- Avoid ACP menu tracking list invalidation (#815).
- Lazily render stacked diff hunks (#816).
- Share expand-all state before diff context loads (#819).

## [0.11.2] - 2026-07-16

### ✨ Features

- Add MCP delegated ACP sessions (#810).

### 🐛 Fixes

- Keep new worktrees creating until they are ready (#811).
- Show the GitLab inspect action in Changes (#812).

### 🏗️ Internal

- Update Rust to v1.97.1 (#813).

## [0.11.1] - 2026-07-15

### ✨ Features

- Add MCP tools for agent-facing review comments and review completion (#797, #806).
- Add MCP support for opening files at line targets and notifying the app from agent sessions (#807, #808).
- Activate selected review feedback targets in the diff UI (#800).

### 🐛 Fixes

- Improve Cmd-P search filtering reliability (#796).
- Align split diff feedback lanes and recompute handoff progress after resolving comments (#801, #802).
- Fill original paths for review comments on renamed provider-review files (#803).
- Remove transcript target visibility tracking from ACP sessions (#809).

### 🏗️ Internal

- Use the rustup toolchain when building `fff` (#805).

## [0.11.0] - 2026-07-15

### ✨ Features

- Expose the `alas` CLI as a built-in MCP server and auto-inject it into ACP sessions (#786).

## [0.10.7] - 2026-07-14

### ✨ Features

- Add a standalone `alas` CLI in Rust (#784).
- Scroll the diff review stream to a comment when its card is clicked in the draft review summary rail, including cross-file navigation (#782).

### 🐛 Fixes

- Gate ACP transcript tail pagination so repeated tail loads do not churn while a page is already loading (#783).
- Avoid SwiftUI menu churn in ACP message gutters (#785).

## [0.10.6] - 2026-07-14

### ✨ Features

- Add incremental ACP transcript delivery and faster stop handling for remote web sessions (#775).

### 🐛 Fixes

- Focus review comment composers reliably when adding diff comments (#780).
- Allow comments on unchanged diff lines during review (#781).

## [0.10.5] - 2026-07-14

### 🐛 Fixes

- Prevent launch crashes when fingerprinting deleted or inaccessible worktrees (#779).
- Stabilize pane-resize dragging to avoid jittery width updates (#777).

### 🏗️ Internal

- Cache zmx, fff, and helper prebuild artifacts in release-related workflows (#776).
- Enable Xcode compilation caching for PR builds (#778).

## [0.10.4] - 2026-07-14

### ✨ Features

- Keep remote ACP agents alive in the helper so headless sessions can survive UI disconnects (#774).

## [0.10.3] - 2026-07-14

### ✨ Features

- Replace idle remote project polling with push-based helper file and git events (#766).
- Add an interactive SSH connection assistant (#769).
- Add low-latency headless file-system and search operations (#770).
- Add automatic comparison-base mode for Changes: Auto, Branch upstream, and Manual (#773).
- Manage ACP adapters on SSH hosts (#772).

### 🐛 Fixes

- Bound the ACP transcript restore window (#771).

## [0.10.2] - 2026-07-13

### ✨ Features

- Notify when ACP sessions ask questions (#765).

### 🐛 Fixes

- Prevent worktree deletion launch crashes (#767).

## [0.10.1] - 2026-07-13

### ✨ Features

- Add remote helper bootstrap and RPC channel support (#755, #759).
- Pick remote SSH hosts from `~/.ssh/config` (#760).
- Add commit review context menu (#763).

### 🐛 Fixes

- Match elicitation text field styling (#756).
- Repair blank rows in the slash-command picker (#757).
- Cap Mason extension install options to avoid ANRs (#761).
- Fix remote helper replay timeout crashes (#762).
- Guard Git subprocess launch configuration (#764).

### 🏗️ Internal

- Update Rust to v1.97.0 (#758).

## [0.10.0] - 2026-07-13

### ✨ Features

- Add remote machine support over SSH (#738).

## [0.9.1] - 2026-07-12

### 🐛 Fixes

- Move ACP session persistence off the main actor (#740).
- Avoid ACP message copies in transcript rows (#747).
- Stabilize ACP transcript tail scrolling (#748).
- Avoid main-thread process and file stalls (#742).

## [0.9.0] - 2026-07-12

### ✨ Features

- Browse and resume ACP agent sessions (#663).
- Support standardized ACP elicitation prompts (#702).
- Attach project MCP servers to ACP sessions (#722).
- Collapse the stashes section by default (#662).
- Redesign the diff expand-context button (#734).

### 🐛 Fixes

- Surface slash-command argument hints in the picker (#661).
- Filter the ACP model picker by visible names (#664).
- Prevent duplicate diff comment composers (#704).
- Fix terminal split drag and pane width persistence churn (#706, #707).
- Avoid persisting pane focus churn (#708).
- Stop highlighting streaming ACP code fences (#709).
- Fix transcript render scaling and refresh mirrored transcripts off the main actor (#717, #726).
- Cache missing LSP availability and moved-file lookups (#720, #721).
- Avoid main-thread hangs during session restore (#723).
- Clear sent composer drafts on restore (#724).
- Merge result pane edit highlighting correctly (#730).
- Avoid full diff row height rewrites (#735).
- Cache transcript image thumbnails (#736).
- Deliver FSEvents off the main queue (#744).
- Stabilize task sidebar placement and ignore unsupported menu shortcuts (#745, #746).

### 🏗️ Internal

- Start tier 1 performance fixes (#703).
- Move ACPTerminal process tracking off the main actor (#705).
- Reduce ACP streaming invalidation and persistence work (#710, #711).
- Serve agent file-system reads off the main actor (#712).
- Coalesce incoming ACP updates (#713).
- Optimize diff syntax highlighting and precompute diff render signatures (#714, #715, #716).
- Gate row frame tracking to legacy scroll views (#718).
- Cap per-file diff rendering with a Show full diff escape hatch (#719).
- Preserve sync fetch throttling (#728).
- Cache theme colors, formatters, line-number ruler geometry, and tool-output syntax resolution (#731, #733, #743).
- Add low-severity diff rendering cleanups and trim markdown transcript rendering churn (#739, #741).
- Update the tree-sitter Swift grammar (#725).

## [0.8.20] - 2026-07-09

### ✨ Features

- Highlight active diff comment ranges (#654).

### 🐛 Fixes

- Restore Codex ACP sessions more reliably (#653).
- Auto-focus the diff pane comment composer (#652).
- Apply backpressure to terminal pipe reads (#656).
- Stop draft-commit diff live-lock beachballs (#655).

## [0.8.19] - 2026-07-08

### 🐛 Fixes

- Disable review controls while viewing commit details (#650).
- Trim hidden ACP tool output from remote transcripts (#651).

## [0.8.18] - 2026-07-08

### 🐛 Fixes

- Run `brew update` before upgrading the cask (#645).
- Stop diff pane layout invalidation churn (#647).
- Stop compacted directory rows blinking on refresh (#649).
- Improve Center diff scroll performance (#648).
- Terminate JSON-RPC child process trees (#646).

## [0.8.17] - 2026-07-07

### 🐛 Fixes

- Cache the resolved code font to prevent Center beachballs (#643).
- Fix Codex ACP composer provider logos (#644).

## [0.8.16] - 2026-07-06

### 🐛 Fixes

- Cap outdated review thread drawer height (#642).
- Stop dropping leading fragments of new ACP messages after transcript restore (#639).
- Render subscript tags in review comments (#641).
- Improve diff comment contrast.
- Measure ACP chat width during task resize (#638).

## [0.8.15] - 2026-07-05

### 🐛 Fixes

- Clarify remote QR address selection (#637).
- Stop duplicate stacked diff draft composers (#636).

## [0.8.14] - 2026-07-05

### ✨ Features

- Default main worktree comparisons to `origin/baseBranch` (#631).
- Merge PRs in-app to close the review loop (#633).
- Support GitHub merge queues in review flows (#635).

### 🐛 Fixes

- Keep ACP transcript layout stable after pane resize (#632).

## [0.8.13] - 2026-07-04

### ✨ Features

- Add custom project icons (#630).

### 🐛 Fixes

- Hide Prepare/Push affordances when there is nothing to push (#629).

## [0.8.12] - 2026-07-04

### ✨ Features

- Enrich ACP transcript event handling (#627).

### 🐛 Fixes

- Stop remote web tool cards collapsing to 1px as the transcript fills (#628).
- Make the remote web config sheet scrollable when the model list overflows (#626).

### 🏗️ Internal

- Cover superseded ACP transcript restore status in tests (#625).

## [0.8.11] - 2026-07-03

### ✨ Features

- Support ACP message IDs (#619).
- Update ACP session titles from session info notifications (#622).

### 🐛 Fixes

- Clear stranded transcript-restore spinners when ACP sessions are steered (#620).
- Render subscript tags in markdown previews (#621).
- Harden ACP JSON-RPC cancellation teardown (#624).
- Trust Sparkle cask updates from the stable cask endpoint (#623).

## [0.8.10] - 2026-07-02

### 🐛 Fixes

- Make fast mode a composer button (#618).

## [0.8.9] - 2026-07-02

### ✨ Features

- Support boolean ACP configuration options (#616).

### 🐛 Fixes

- Make the ACP context ring fully clickable (#617).
- Stop the tab strip from collapsing to a 1px sliver (#611).

### 🏗️ Internal

- Make `AGENTS.md` a symlink to `CLAUDE.md`.
- Update `actions/cache` to v6 (#610).

## [0.8.8] - 2026-06-22

### ✨ Features

- Add stash support to the Changes tab (#605).
- Make the tab bar scroll overflow tabs (#608).

### 🐛 Fixes

- Clip the line-number gutter to the scroll view bounds (#607).
- Keep the line-number gutter clear at the editor leading edge (#606).
- Render inline thread comments as markdown (#609).

## [0.8.7] - 2026-06-22

### ✨ Features

- Remove folder chevrons from file trees (#603).

### 🐛 Fixes

- Unify git menu ellipsis, destructive roles, and confirmation patterns in Changes (#602).
- Preserve the editor horizontal offset when revealing files (#604).

## [0.8.6] - 2026-06-21

### ✨ Features

- Add changed-file HEAD snapshots and history actions (#601).
- Surface GitHub feedback in the inspect summary rail (#600).
- Render inline markdown badges (#598).
- Add pull-from-upstream support in Changes (#595).

### 🐛 Fixes

- Filter ACP model dropdown results by searchable model fields (#599).
- Expand commit row actions in Changes (#597).
- Improve streamed sentence spacing and cache `fff` builds (#596).
- Disable comment affordances in read-only commit diffs (#594).
- Pin the editor's initial horizontal viewport (#593).

## [0.8.5] - 2026-06-19

### ✨ Features

- Add terminal worktree and review commands (#586).
- Compact single-child directory chains in the file tree (#585).
- Highlight inline find matches in the editor (#584).
- Bundle `fff` for file search (#580).
- Reveal content search matches in the editor (#578).
- Stage and unstage folders via checkboxes in the working tree (#582).
- Add context ring tooltip and click target improvements (#577).
- Improve the finish inspect pane (#576).
- Add worktree review scope selection for commits, ranges, and branches (#575).

### 🐛 Fixes

- Fix diff gutter alignment (#583).
- Discard replay chunks that arrive while the transcript is idle (#581).
- Improve review pane scrolling performance (#579).
- Fix SwiftUI row identity issues (#574).
- Disable the focus ring on the review status footer (#573).
- Fix diff hover cursors (#572).
- Fix release workflow version stamping.

## [0.8.4] - 2026-06-18

### ✨ Features

- Add inline self-update from the update available sheet (#559).
- Add context window usage indicator in the ACP composer footer (#560).
- Add review action loading states (#558).
- Add hover tooltips to all icon-only buttons (#557).
- Pre-populate draft PR title and description from single commits (#555).
- Keep diff whitespace hidden by default (#553).

### 🐛 Fixes

- Launch npm-backed ACP adapters from a verified absolute path (#571).
- Dismiss diff-pane hover and definition popovers on scroll (#568).
- Hide the prepare action when the Changes tab has no worktree changes (#567).
- Repoint the Codex ACP adapter to `@agentclientprotocol/codex-acp` (#566).
- Show the tail of truncated CI logs and link to the full run (#556).
- Fix remote web tool rows on mobile (#554).
- Fix stale markdown preview tab content (#552).

### ⚡ Performance

- Scan streaming markdown incrementally (#565).
- Cache visible ACP anchor lookups (#564).
- Coalesce streaming tail scrolls (#563).
- Batch streaming transcript persistence (#562).

### 🏗️ Internal

- Update `actions/checkout` to v7 (#569).

## [0.8.3] - 2026-06-17

### ✨ Features

- Add a unified PR review surface with inline threads, CI annotations, and write actions (#545).
- Highlight active remote sessions more prominently in the remote web client (#550).
- Render markdown in feedback comment cards (#548).
- Enable local review in the staged/unstaged diff pane (#546).
- Prioritise open chats in the send-to-agent dropdown (#547).
- Use the shared diff review surface in the draft commit tab (#544).

### 🐛 Fixes

- Preserve the ACP chat tail when restoring tabs (#543).
- Fix the code host icon in the changes footer (#541).

### 🏗️ Internal

- Increase the worktree removal timeout to 90 seconds (#549).

## [0.8.2] - 2026-06-16

### ✨ Features

- Add remote session creation from the web client (#539).
- Support multiline review comments in review surfaces (#540).

## [0.8.1] - 2026-06-16

### ✨ Features

- Improve the changes preparation entry point with a dedicated right-pane preparation card (#534).
- Add a house glyph for the main worktree row in the sidebar (#537).
- Improve review request drawer affordances for clearer feedback selection (#532).

### 🐛 Fixes

- Open transcript file links in the editor from remote sessions (#533).
- Prevent stale changes snapshots from flashing while the right pane refreshes (#535).
- Improve review pane interactions around feedback readiness and file selection (#536).
- Render remote tool execution metadata in the web client (#538).

## [0.8.0] - 2026-06-16

### ✨ Features

- Add provider-backed review actions for publishing review feedback (#531).
- Add expandable diff context rows for deeper review inspection (#530).
- Add in-app review sessions with local review workspaces (#525, #523).
- Add the review diff surface to the create PR dialog (#520).
- Add actionable inline feedback cards and feedback action models.

### 🐛 Fixes

- Keep editor undo teardown and autocomplete refresh state from going stale (#529, #528).
- Smooth diff review scrolling (#527).
- Fix editor find attachment handling (#526).
- Avoid duplicate remote session summaries (#524).
- Harden inline feedback cards, context models, and stacked diff replacement ordering (#519).

### 🏗️ Internal

- Update GitHub artifact actions and the Markdown dependency (#522, #521).

## [0.7.9] - 2026-06-14

### ✨ Features

- Unify the working tree changes list for review-oriented change browsing (#513).
- Add a multi-file review diff pane for PR and review workflows (#514).
- Use the review stack diff surface in commit details (#516).
- Add LSP-aware diff review support (#517).
- Add files-first PR review details (#518).

### 🐛 Fixes

- Suppress empty ACP context restore warnings (#511).
- Remediate Kotlin LSP Gatekeeper issues (#515).

## [0.7.8] - 2026-06-12

### ✨ Features

- Build a review-ready diff pane for clearer file change inspection (#512).

### 🐛 Fixes

- Restore chat scroll position when returning to a tab (#509).
- Speed up worktree selection (#510).
- Keep the ACP composer font stable while typing (#508).
- Bound retained ACP terminal output to reduce memory growth (#507).

## [0.7.7] - 2026-06-11

### 🐛 Fixes

- Restore proportional chat fonts in ACP chat and Chat settings (#506).

## [0.7.6] - 2026-06-10

### ✨ Features

- Add a dedicated Chat settings section (#505).
- Linkify bare ACP transcript URLs (#503).
- Add wide layout and typography controls for ACP chat (#502).

### 🐛 Fixes

- Persist Cursor ACP fast mode correctly (#504).

## [0.7.5] - 2026-06-10

### 🐛 Fixes

- Fix remote tool call cards (#501).

## [0.7.4] - 2026-06-09

### ✨ Features

- Harden remote LAN and tailnet access (#495).
- Close stale diff tabs after discarded file changes (#497).
- Add Open sessions management to Terminal settings (#500).

### 🐛 Fixes

- Keep queued prompt send state consistent (#494).
- Select the correct project for new worktrees (#496).
- Remove the ACP selector chip color dot (#498).
- Rename remote sessions consistently (#499).

### 🏗️ Internal

- Bump the app version to 0.7.4.

## [0.7.3] - 2026-06-09

### 🐛 Fixes

- Fix ACP intro layout overlap during the first-run connecting state (#493).
- Keep the ACP transcript tail pinned after content grows (#492).

## [0.7.2] - 2026-06-08

### ✨ Features

- Add syntax highlighting for ACP chat code blocks and tool output (#484).
- Improve remote session list worktree summaries (#488).
- Add editor find and replace (#490).
- Add a PWA shell for the remote client (#491).

### 🐛 Fixes

- Keep remote tool cards usable on mobile (#485).
- Clear restored transcript context markers correctly (#486).
- Resolve Git LFS image blobs in diff comparisons (#487).
- Keep queued ACP controls clickable (#489).

### 📚 Docs

- Refresh the README feature list for ACP, remote, and review tooling.

## [0.7.1] - 2026-06-08

### 🐛 Fixes

- Center settings dropdown controls consistently across settings panes (#482).
- Keep the ACP composer clear of hero content on short panes (#483).

## [0.7.0] - 2026-06-05

### ✨ Features

- Add phone composer parity for model, mode, auto-run, image attachments, and auto-takeover (#479).
- Allow ACP sessions to be driven from the phone, including take over, send, and stop actions (#476).
- Let the ACP `@` mention picker select directories (#478).
- Add a GitHub/GitLab review evidence inspector tab (#475).
- Watch ACP sessions and answer prompts from the phone remote control (#474).

### 🐛 Fixes

- Stabilize queued-message actions and add force-send support in the ACP pane (#481).
- Use a cleaner config gear icon on the phone client (#480).

### 🏗️ Internal

- Add the `polish` conventional commit verb (#477).

## [0.6.1] - 2026-06-04

### ✨ Features

- Add Cursor ACP question prompt support (#467).
- Add Quit and Terminate Sessions commands (#468).
- Add the `harden` conventional commit chip on the Changes tab (#469).
- Add Cursor-specific ACP chip presentations and fast dropdowns (#470).
- Auto-send transcript context when restoring ACP sessions (#471).

### 🐛 Fixes

- Improve draft PR review request panes (#472).
- Route review feedback handoffs to an existing empty ACP chat when available (#473).

### 📚 Docs

- Clarify terminal support in the README.

## [0.6.0] - 2026-06-04

### ✨ Features

- Add GitLab review request provider support (#465).

### 🐛 Fixes

- Target the correct GitLab pipeline when retrying failed jobs (#466).

## [0.5.4] - 2026-06-03

### ✨ Features

- Add AI-assisted GitHub draft PR generation (#464).
- Add GitHub PRs integration on the Changes tab (#445).
- Add ACP multi-instance session support with single-writer leases, live mirrors, and takeover (#461).
- Add ACP first-run connecting state (#458).
- Add an auto-run default setting for new chat sessions (#455).

### 🐛 Fixes

- Rebind search picker rows when the query changes (#463).
- Hide the worktree empty state while worktree creation is in progress (#462).
- Request the parameterized ACP model picker correctly (#460).
- Self-heal orphaned zmx terminal sessions (#459).
- Dismiss ACP composer pickers on tab switch (#457).
- Improve ACP mention picker search and chip alignment (#456).
- Distinguish behind-base and behind-upstream commit chips (#451).

### 🏗️ Internal

- Stage tree-sitter CSS updates atomically (#454).
- Fail embed-ghostty-resources when zmx is missing (#452).

## [0.5.3] - 2026-06-02

### 🐛 Fixes

- Restore the custom Settings titlebar without duplicate semaphore controls (#446).
- Restore ACP transcript scroll-up pagination on macOS 15 and newer (#447).
- Use the pleading-face empty state icon for tabs (#448).
- Use sparkles artwork in the ACP chat empty state (#449).
- Rename the ACP chat menu section in the tab menu (#450).

## [0.5.2] - 2026-06-02

### ✨ Features

- Match worktrees by project name in the selector (#438).
- Add optional close-tab confirmations (#439).
- Synthesize Thinking chips for cursor-agent model variants (#443).
- Add a nightly release track for update checks (#444).

### 🐛 Fixes

- Dismiss ACP slash autocomplete reliably (#442).
- Move file mention picker ranking off the main thread using FileIndex (#441).
- Prevent Settings window chrome from showing semaphore buttons twice (#440).

## [0.5.1] - 2026-06-02

### ✨ Features

- Add reverse time ordering options for worktrees (#430).
- Add update checks against GitHub releases (#431).
- Add the ACP new chat empty state (#432).
- Show agent icons in ACP pane tabs (#434).
- Add per-message ACP gutter actions menu (#435).
- Show transitional right-pane UI during worktree creating, deleting, and create-failed states (#436).

### 🐛 Fixes

- Clear focused file highlights correctly (#427).
- Center ACP inline image chips (#428).
- Preserve ACP plan sidebar layout (#429).
- Keep the ACP queue badge visible (#433).
- Close the Settings > Spaces emoji picker after selecting a space icon (#437).

## [0.5.0] - 2026-06-01

### ✨ Features

- Add sidebar spaces (#418).
- Add a Changes setting to track upstream branches in the Commits section (#426).
- Default repo worktree ordering to a stable, useful sort (#425).

### 🐛 Fixes

- Handle ACP auth failures with terminal sign-in and preserve user environment for ACP auth terminals (#419, #421).
- Hydrate ACP chat transcripts tail-first and stop older-message pagination from looping forever (#420, #422).
- Normalize ACP composer pasted rich-text styling (#423).
- Fix large conflict merge editor layout behavior (#424).

## [0.4.11] - 2026-05-31

### 🐛 Fixes

- Persist left-sidebar project expansion and collapse state across app launches (#416).
- Align Settings row dropdown controls to the left edge of their right-column area (#417).
- Reduce ACP long-session scaling work (#415).

## [0.4.10] - 2026-05-31

### 🐛 Fixes

- Size the Changes tab comparison branch dropdown so at least five refs are visible when available (#414).
- Fix merge conflict gutter alignment and scrolling behavior (#412, #413).
- Deduplicate ACP agent discovery path entries and ignore unsafe path values (#410, #411).

## [0.4.9] - 2026-05-31

### ✨ Features

- Add ACP embedded resource support (#407).
- Add paste and image attachment support to the ACP composer (#404).
- Add tree-sitter code block labels and syntax highlighting for Ruby, Lua, HTML, CSS, PHP, Markdown, HCL, Dockerfile, and zsh (#386-#396).
- Allow minimizing the ACP task sidebar (#382).

### 🐛 Fixes

- Load right-sidebar branches before showing the branch selector (#409).
- Clean up ACP mention chip insertion, text color, and chip baseline alignment (#408).
- Suppress ACP load replay after hydration (#406).
- Reduce ACP composer draft observation jank (#405).
- Preserve separate completed ACP output blocks (#403).
- Make worktree launch segments keyboard-focusable (#402).
- Keep ACP agent copy buttons clickable while hovering (#401).
- Drop the repo selector outer max-height that centered content unexpectedly (#399).
- Preserve ACP transcript recovery state (#398).
- Address tree-sitter highlight review gaps (#397).
- Improve ACP composer chip contrast and focus styling (#383, #385).
- Restore the ACP composer split action button (#384).
- Only pause ACP tail-follow on user-driven scroll (#381).

### 🏗️ Internal

- Add Xcode build-state remediation scripts (#400).

## [0.4.8] - 2026-05-30

### ✨ Features

- Auto-paginate older ACP messages while preserving scroll position (#374).
- Add queued prompt editing, restore, and atomic edit-take behavior (#378, #380).

### 🐛 Fixes

- Tune the ACP transcript tail-scroll pause threshold (#375).
- Clear accepted ACP composer drafts eagerly from memory (#376).
- Select newly created worktrees immediately (#377).
- Improve worktree deletion preflight checks (#379).

## [0.4.7] - 2026-05-30

### ✨ Features

- Default code and terminal fonts to JetBrainsMono Nerd Font (#373).
- Export ACP session as Markdown + per-message copy (#369).
- Surface current worktree's repo first in cmd+K (#368).

### 🐛 Fixes

- Persist plan/tool-call updates that mutate a non-trailing row (#372).
- Force LC_ALL=C so worktree-remove works in non-English locales (#370).

### 🏗️ Internal

- Move chat queue/steer toggle to Agents > Chat (#367).

### 📚 Docs

- Add screenshots for ACP, terminal, diff, and Markdown.

## [0.4.6] - 2026-05-29

### ✨ Features

- Add the ACP terminal channel with live tail rendering (#352).
- Render inline diffs in ACP file edit cards (#356).
- Auto-close terminal panes when their shell exits (#357).
- Nudge users when installed ACP adapters have updates (#359).
- Add an inline ACP plan sidebar on wide panes (#360).
- Add ACP agent recovery via an AgentState state machine (#361).
- Generate and rename ACP session titles (#363).
- Show ACP task progress chips in tabs (#364).

### 🐛 Fixes

- Stop keeping sent ACP chat messages as drafts (#353).
- Align Working tree and Staged header heights with Commits (#355).
- Hide the queued bubble while the head prompt is sending (#358).
- Avoid autoscrolling ACP transcripts after the user scrolls up (#366).

### 🏗️ Internal

- Move ACP session hydration off the main thread and window transcript rendering (#354).
- Add debug memory accounting and cap retained ACP transcript surfaces (#362).
- Debounce ACP composer markdown restyling and draft extraction while typing (#365).

## [0.4.5] - 2026-05-29

### ✨ Features

- Add an ACP plan pill in the toolbar (#347).
- chat queue + steering (#341).

### 🐛 Fixes

- strip ZMX_SESSION from inherited env to stop cross-pane re-attach (#351).

### 🏗️ Internal

- debounce SQLite composer draft writes (#350).
- fast-path composer draft extraction when no chips (#349).
- trim per-keystroke styling work in composer (#348).

## [0.4.4] - 2026-05-29

### ✨ Features

- Persist worktree launch defaults per project (#333).
- Persist ACP composer drafts (#338).
- Add syntax highlighting for ACP chat code blocks (#340).
- Improve ACP transcript rendering with stable row identity, streaming append buffers, and incremental markdown memoization (#342, #345, #346).

### 🐛 Fixes

- Show loading spinner while restoring worktree tabs (#330).
- Make the ACP auto-run toggle yellow to distinguish it from thinking mode (#331).
- Remove blue focus ring and disable auto-run while loading (#332).
- Restore the ACP transcript tail correctly (#334).
- Hide ACP composer shortcut hints when they overflow (#335).
- Always show the tab close icon, even with a single tab (#336).
- Surface work badges for ACP sessions (#337).
- Render tool-call output in expanded ACP chat cards (#339).

### 🏗️ Internal

- Introduce the ACPTranscript wrapper and migrate call sites to it (#343, #344).

## [0.4.3] - 2026-05-28

### 🐛 Fixes

- Fix ACP adapter PATH detection (#329).

## [0.4.2] - 2026-05-28

### ✨ Features

- Add a uniform chip row across agents (#328).
- Add a terminal/chat selector to the new worktree dialog (#324).
- Add a toggle to disable cross-quit session persistence (#323).

### 🐛 Fixes

- Isolate terminal session restore state (#326).
- Use a consistent loading spinner UI (#327).
- Route the language selector settings link to the Code section (#325).

## [0.4.1] - 2026-05-28

### 🐛 Fixes

- Fix Gatekeeper detection so only actually quarantined language server binaries are reported as blocked (#321).
- Re-probe Gatekeeper-blocked LSP availability instead of caching stale blocked states after user approval or quarantine removal (#322).

## [0.4.0] - 2026-05-27

### ✨ Features

- Add persistent terminal sessions across app quit via bundled zmx (#317).
- Add a vendor-neutral ACP chat pane (#316).
- Add a shortcut to focus the current project's main worktree (#318).
- Add worktree empty state agent entrypoints (#320).
- Add a fetch-remote-before-create-worktree setting (#315).

### 🐛 Fixes

- Hide the draft commit prompt when no changes are staged (#313).
- Refine the Changes tab visual design (#314).
- Show agent logos in harness notifications (#319).

## [0.3.14] - 2026-05-26

### ✨ Features

- Add tree-sitter syntax highlighting for YAML, JSON, TOML, Python, Rust, Go, Bash, JavaScript, TypeScript, TSX, Java, Kotlin, C, and C++ (#289, #290, #291, #292, #293, #294, #295, #296, #297, #298, #299, #300, #301).
- Replace the inline commit composer with a center-pane Draft commit tab (#310).
- Add a line number gutter to the code editor (#307).
- Show LSP status in the editor breadcrumb (#302).
- Handle macOS Gatekeeper-blocked language servers with an install/status nudge (#308).
- Add extra terminal arguments to agent settings (#312).
- Make the file breadcrumb clickable to reveal files in the Files tab (#304).

### 🐛 Fixes

- Save commit edits with Cmd+Enter from the title or description fields (#305).
- Disable format-on-save by default while preserving explicit preferences (#306).
- Re-apply the editor base style after watcher-driven revert events (#309).
- Address review feedback across the highlighting language stack (#303).

### 🏗️ Internal

- Cache Xcode SwiftPM packages in CI (#311).

## [0.3.13] - 2026-05-25

### ✨ Features

- 3-way merge editor redesign (IntelliJ-style) (#286).
- Add live commit editor (#288).
- bulk agent resolve + editable prompts + tab polish (#284).
- merge-conflicts UX followups (#281).
- use Nerd Font icons for special folders in files sidebar (#280).
- agent assist + special conflict kinds for merge editor (#278).
- clickable base branch selector in commits header (#275).
- three-column merge editor in the center pane (#276).
- detect and orchestrate git merge conflicts in the right pane (#273).
- sync terminal tab title with terminal OSC title (#272).
- allow dropping projects to empty bottom area to reorder last (#267).
- show agent icons in picker dropdowns and rename Tool to Agent (#264).

### 🐛 Fixes

- selector header spacing (#283).
- folder icon review feedback (#282).
- align conventional commit verb chip to first-line baseline (#279).
- strip trailing period from Ghostty file links when file not found (#274).
- clamp agent logo icons in settings pickers to 14pt (#269).
- show full bypass permissions description in Settings Agents (#266).

### 🏗️ Internal

- parse diffs off the main thread (#270).

## [0.3.12] - 2026-05-23

### ✨ Features

- parallelize macOS release builds for arm64 and x86_64 (#261).
- hide the left sidebar with Cmd-B (#263).

### 🏗️ Internal

- verify the published Homebrew cask during release.
- rename Advanced settings to Debug and move it last in the settings sidebar (#262).

## [0.3.11] - 2026-05-23

### ✨ Features

- add LSP-backed editor autocomplete (#257).
- add a breathing opacity animation to terminal tab icons for activity state (#258).
- redesign LSP hover with a dwell trigger and shared overlay panel (#259).
- refresh behind chips when HEAD changes (#255).
- expand the conventional commit detector verbs (#260).

### 🐛 Fixes

- resolve terminal Cmd-click links against the current working directory and worktree root (#254).

### 🏗️ Internal

- optimize Ghostty cache usage in the release workflow (#253).

## [0.3.10] - 2026-05-22

### ✨ Features

- redesign the Ghostty dead-key keyboard pipeline (#243).
- flatten Cmd-K into a grouped worktree selector (#246).
- add Kotlin LSP diagnostics support (#252).
- show a right-pane nudge when a worktree is behind its upstream branch (#251).

### 🐛 Fixes

- shrink agent logos in the tab bar menu (#244).
- resolve symlinks when opening files from the file tree (#245).
- stabilize right sidebar tree chevrons (#247).
- replace tab activity dots with stable tinted terminal icons (#248).
- stabilize worktree row height when status badges appear (#249).
- apply code font settings to diff panes (#250).

### 🏗️ Internal

- revise the documented system requirements.
- clean up generated Homebrew cask stanza grouping.

## [0.3.9] - 2026-05-22

### ✨ Features

- add terminal file-link routing with line and column positions (#222).
- add a context-menu action to delete a worktree while keeping its branch (#224).
- render markdown frontmatter as a metadata table in previews (#226).
- add vendor logos to terminal agents UI (#227).
- add advanced project cleanup settings behind the debug flag (#230).
- add image diff side-by-side, overlay, swipe, and difference modes (#231).
- show a purple submodule badge on directories in the Files pane (#232).
- add right sidebar toggle shortcut support (#236).

### 🐛 Fixes

- resolve symlinks before computing optimistic worktree IDs (#223).
- refresh terminal integration actions after install state changes (#228).
- prevent invalid git ref input for branch names and prefixes while leaving manual refs to Git validation (#229).
- polish image diff alignment, rename detection, and SVG support (#233).
- replace Files tree loading rows with inline loading indicators (#234).
- move the hidden-sidebar reveal control to the center header (#235).

### 🏗️ Internal

- release pipeline now publishes both arm64 and x86_64 DMGs; Homebrew cask serves both via `on_arm`/`on_intel`.

## [0.3.8] - 2026-05-21

### ✨ Features

- add Harness entry point from Agents settings (#208).
- add agent terminal launcher (#214).
- enable drag-to-reorder for center pane top tabs (#219).
- add drag-and-drop reordering for sidebar projects (#220).
- expand agent hook lifecycle support (#221).

### 🐛 Fixes

- broaden LSP install nudges with Mason fallback (#209).
- allow text selection in diff panes (#212).
- fix initial focus for command overlays (#216).
- make commit errors expandable (#218).

### 🏗️ Internal

- clarify Mason LSP search field (#210).
- reduce cursor-agent hook overhead and clean up harness on quit (#211).
- decouple agent bypass setting (#213).
- show copy feedback for git references (#215).
- share GhosttyKit builds across worktrees via fingerprint-keyed cache (#217).

## [0.3.7] - 2026-05-20

### ✨ Features

- add an `ao` shortcut for `alas open` (#194).
- add Cmd-K "Switch Repository" dialog (#195).
- add Files tab context menu to show or hide ignored files (#196).
- add customizable keyboard shortcuts in Settings (#197).
- add Cmd-D add-next-occurrence and Option-Shift-drag column selection (#198).
- add Archive action to failed worktree delete state (#200).
- expand commit details when clicking a commit header (#202).
- add sidebar contrast sliders (#204).
- show hook install nudge for supported terminal agents (#207).

### 🐛 Fixes

- fix right-pane reveal icon visibility and hide the button on the right pane (#193).
- fix half-dark first-launch appearance in light mode (#199).
- route Ghostty Cmd-click on workspace files to the Alas editor (#201).
- add more inter-line spacing to central-panel text surfaces (#203).
- fix Files sidebar flicker for nested ignored and excluded folders (#205).
- enlarge small touch targets (#206).

### 🏗️ Internal

- remove language server prerequisites from the README.
- forbid agent attributions in commits, PRs, and code.

## [0.3.6] - 2026-05-19

### ✨ Features

- add Alas terminal CLI support for opening files from agent/tooling flows (#189).
- show ignored files in the Files tab (#192).
- add Working Tree UI improvements: safe discard, per-hunk actions, and file context menu actions (#191).

### 🐛 Fixes

- fix repo sidebar chevron alignment (#190).

## [0.3.5] - 2026-05-18

### 🐛 Fixes

- fix tab drag reordering after separating tab drag from window drag (#186).
- hide the new worktree branch error while only the required prefix is typed (#187).
- handle missing Git LFS during worktree removal (#188).

## [0.3.4] - 2026-05-18

### ✨ Features

- add reveal control for auto-hidden right sidebar (#181).
- add context-menu Ignore action for untracked files and folders in the right pane (#182).
- allow tab drag-and-drop without dragging the window (#185).

### 🐛 Fixes

- preserve dirty-move snapshot cache fallback when rejected (#171).
- bound LSP shutdown wait for unresponsive servers (#172).
- report character columns for non-ASCII search matches (#173).
- reset commit diff state when loading commits (#174).
- clear stale commit details before loading commit (#175).
- SIGKILL child processes after SIGTERM grace period (#176).
- keep existing theme state if theme load fails (#177).
- run Codex AI commit in the worktree and skip trust check (#178).
- fix shifted TUI input in terminal sessions (#179).
- handle unmerged status paths containing spaces (#180).
- trim whitespace when saving agent and language server configs (#183).
- keep file and directory entries with the same name in the file tree (#184).

## [0.3.3] - 2026-05-17

### ✨ Features

- add Remove Project context-menu entry (#156).
- add NSTextInputClient integration for dead keys, IME, and Opt+Delete (#165).

### 🐛 Fixes

- render search line numbers without locale grouping (#155).
- only enable available agents whose binary is installed (#157).
- use UTF-8 byte offsets for tree-sitter InputEdit (#158).
- expand untracked directories in Changes (#160).
- reject decoded pane splits without exactly two children (#161).
- commit latest cursor idle harness event after debounce (#163).
- guard against pid overflow when decoding agent hook events (#164).
- drop stale LSP hover, definition, and symbols responses (#166).
- report persistence save failures from AppState (#167).
- use stdin mode for Codex commit messages (#168).
- cancel ProjectGitWatcher async start after stop (#169).
- restore editor buffer snapshot path after dirty move (#170).

### 🏗️ Internal

- inject PATH via parameter in agent tests instead of mutating the environment (#159).
- support concurrent waiters in EventHolder tests (#162).

## [0.3.2] - 2026-05-17

### ✨ Features

- add multi-cursor editing in editor panes (#153).
- add LSP format on save (#151).

### 🐛 Fixes

- pass unknown icon names through as SF Symbol names (#152).

### 🏗️ Internal

- sort Settings sections alphabetically and remove empty General section (#154).

## [0.3.1] - 2026-05-16

### ✨ Features

- add changelog-driven release notes (#150).

### 🐛 Fixes

- handle submodule worktree delete failures (#149).

## [0.1.1] - 2026-05-15

### 🏗️ Internal
- Detect new Alas cask file in release workflow.
