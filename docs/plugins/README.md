# Alas plugins

Alas plugins are JavaScript files that extend Alas without changing or
rebuilding the app. A plugin never touches Alas's internals. It exchanges small
JSON messages with Alas, and Alas answers only the requests the user approved.

> Plugins are on by default, but none runs until you approve it. **Settings →
> Plugins** lists installed plugins, where you approve, enable, revoke and
> restart them and read their logs; its **Enable plugins** switch turns plugins
> off altogether. Its **Available** section
> lists the plugins published in
> [alas-plugins](https://github.com/mrmans0n/alas-plugins) and installs, updates
> and removes them; a download is checked against the catalog's hash and still
> needs your approval before it runs. Canvas tabs open from
> **View → Plugins**. The API may still change: API 4 replaced the WebAssembly
> runtime of API 1 to 3 with JavaScript, and older plugins no longer load (see
> [Migrating](api-v4.md#6-migrating-from-api-1-to-3)). Progress is tracked in
> [#1560](https://github.com/mrmans0n/alas/issues/1560).

## The idea in one picture

```
   Alas (Swift)                                        Your plugin (JavaScriptCore)
 ┌──────────────────────────┐   one JSON message    ┌──────────────────────────┐
 │ PluginHost               │ ──── handle(json) ───▶│  your code               │
 │  · checks capabilities   │                       │  (JavaScript or          │
 │  · limits time per call  │◀──── alas.send() ──── │   TypeScript, bundled)   │
 └──────────────────────────┘   JSON messages       └──────────────────────────┘
```

Alas calls into the plugin with one message at a time. The plugin answers by
sending messages back. That is the whole interface: the network only through
`http/fetch`, and files and processes only through the full-access capabilities
you approve separately.

## What a plugin can do today

- **Read** a snapshot of one project: its worktrees, whether each is dirty, and
  what every agent session in it is doing (running, waiting for input, waiting
  for permission, idle).
- **Be told** when that snapshot changes.
- **Switch** Alas to another worktree of the same project.
- **Draw** canvas tabs with clickable regions, and focus an agent session.
- **Build native view tabs**, **start tasks** (a new worktree with an agent) and
  **store data** per project.
- **Log** lines that show up in **Settings → Plugins**.
- **Add commands** to menus and the palette, **panels** to the right pane, the
  Changes tab and run reports, and **badges** to rows (API 5 and 6).
- **Hear about** sessions, git changes, worktrees, runs and pull requests, and
  **act** on them: send to an agent, start a run, add a review comment (API 6).
- **Make web requests** to listed hosts, keep **settings and secrets**, and run
  on **timers** (API 5).
- With **full access**, approved on its own: **run the commands** its manifest
  declares and **read and write files** inside a worktree (API 6).
- **Join the agent conversation**: commands in a message's menu, slash prompts
  it expands in the composer, and context it adds to every prompt (API 7).
- **Configure itself** from Settings → Plugins, keep data shared by every
  project, and set slash prompts while it runs (API 9).
- **Know where it runs**: the SSH host of a remote project (API 10), and use
  files and run commands there (API 11).
- **Draw web pages** in tabs, and read agents' token usage, cost and usage
  limits over time (API 12).
- **Color buttons** by the kind of action, with a `success` tone (API 13).
- **Show step progress** as a bar, and center a row's items vertically (API 14).
- **Show any UI in the right rail**: canvas and web panels, rail badges, commands that open a panel, and images from the plugin's hosts in web pages (API 15).
- **Limit a plugin to some projects**: `requires.codeHost` starts it only in projects with a GitHub or GitLab remote (API 17).
- **Run a plugin in No project**: `noProject` adds an instance in the home folder's entry, and `requires.noProject` runs the plugin only there, for plugins about the user rather than one repository (API 20).

The roadmap lives in [#1560](https://github.com/mrmans0n/alas/issues/1560).

## Where to go next

| I want to… | Read |
|---|---|
| Run the sample plugin and see it work | [Getting started](getting-started.md) |
| Understand how plugins run, what they are trusted with, and how they fail | [Concepts](concepts.md) |
| Look up the runtime, limits, and every method | [API v4 reference](api-v4.md) |
| Add commands, notifications and session events | [API v5](api-v5.md) |
| Add badges, Changes and Run commands and panels, git/run/review events, act on sessions and runs, run commands and use files | [API v6](api-v6.md) |
| Add message commands, slash prompts and prompt context | [API v7](api-v7.md) |
| Open a tab from a command, show loading spinners and links | [API v8](api-v8.md) |
| Add a configure screen, storage shared across projects, runtime slash prompts, tab visibility and Markdown | [API v9](api-v9.md) |
| Learn which SSH host a project runs on | [API v10](api-v10.md) |
| Use files and run commands on a remote project's SSH host | [API v11](api-v11.md) |
| Show web tabs, and read agents' token usage, cost and usage-limit history | [API v12](api-v12.md) |
| Color buttons as positive, neutral or risky actions | [API v13](api-v13.md) |
| Show done, running and remaining steps; center a row vertically | [API v14](api-v14.md) |
| Show a canvas or web page in the right rail, badge it, open it from a command, show images in web pages | [API 15](api-v15.md) |
| Bind capture wrappers to exact run/project/worktree/script identity before execution | [API 16](api-v16.md) |
| Show a plugin only in projects with a GitHub or GitLab remote | [API 17](api-v17.md) |
| Present native stack workflows and reserve project mutations | [API 18](api-v18.md) |
| Display meters, countdowns and commands in the workspace footer | [API 19](api-v19.md) |
| Run a plugin in the No project entry, as well or only | [API 20](api-v20.md) |
| Look up an exact message, field, or error | [API v1](api-v1.md), [API v2](api-v2.md), [API v3](api-v3.md) message references |
| Write a plugin: structure, testing, TypeScript | [Writing plugins](writing-plugins.md) |
| Work out why my plugin does not load or stops | [Troubleshooting](troubleshooting.md) |

A complete working plugin lives in
[`plugins/samples/hello-workspace`](../../plugins/samples/hello-workspace).

Kanban, Pixel Office, the TypeScript SDK (`@alas/plugin`, in progress) and any
plugin you want others to install live in
[mrmans0n/alas-plugins](https://github.com/mrmans0n/alas-plugins).
