# Plugin API v20: No project plugins

> Message reference. The runtime, limits and the rest of the manifest are in
> [api-v4.md](api-v4.md), and APIs 5 to 19 in [api-v5.md](api-v5.md) to
> [api-v19.md](api-v19.md); everything there still applies.

API 20 lets a plugin run only in **No project**, the built-in sidebar entry for
the home folder. It is for plugins about the user rather than one repository,
such as an inbox of pull requests across every repository: one instance, in
one place, instead of one in each project doing the same work.

## The `api` field

Alas loads plugins with `"api": 4` to `20`. Below 20, a manifest with
`requires.noProject` is refused.

## `requires.noProject`

```json
{ "api": 20, "requires": { "noProject": true } }
```

| Key | Value |
|---|---|
| `noProject` | `true` starts the plugin only in the No project entry. `false`, or leaving it out, is no requirement. |

The plugin is activated with the project id `alas.no-project`. That entry is a
plain folder on this Mac: it has one worktree, the home folder, no branches and
no code host, so `requires.codeHost` together with `noProject` is never met.

Where the requirement is not met, the plugin is absent as in
[API 17](api-v17.md#the-requires-field): no panel, tabs, commands or work. That
includes every project when the user has turned the entry off in
**Settings → General → Sidebar**, or added their home folder as a project of
their own.

A plugin that should run everywhere and only behave differently in No project
needs no requirement: it can compare the activation's project id with
`alas.no-project`.
