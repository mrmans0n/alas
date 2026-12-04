# Plugin API v20: No project plugins

> Message reference. The runtime, limits and the rest of the manifest are in
> [api-v4.md](api-v4.md), and APIs 5 to 19 in [api-v5.md](api-v5.md) to
> [api-v19.md](api-v19.md); everything there still applies.

**No project** is the built-in sidebar entry for the home folder. It is not one
of the user's projects, so plugins stay out of it unless they ask. API 20 adds
the two ways to ask: run there as well, or run there only.

## The `api` field

Alas loads plugins with `"api": 4` to `20`. Below 20, a manifest with either
field set to `true` is refused.

## `noProject`: there as well

```json
{ "api": 20, "noProject": true }
```

The plugin runs in the user's projects as before, and gets one more instance in
No project. It is for plugins whose data is not about one repository, such as
usage across every project or subscription quotas. `false`, or leaving it out,
keeps the plugin out of the entry. `requires.codeHost` still applies, and No
project never meets it.

## `requires.noProject`: there only

```json
{ "api": 20, "requires": { "noProject": true } }
```

| Key | Value |
|---|---|
| `noProject` | `true` starts the plugin only in the No project entry. `false`, or leaving it out, is no requirement. |

It is for plugins about the user rather than one repository, such as an inbox
of pull requests across every repository: one instance, in one place, instead
of one in each project doing the same work. With it, the top-level `noProject`
changes nothing.

## What the instance sees

The plugin is activated with the project id `alas.no-project`. That entry is a
plain folder on this Mac: it has one worktree, the home folder, no branches and
no code host.

Where a plugin does not run, it is absent as in
[API 17](api-v17.md#the-requires-field): no panel, tabs, commands or work. For
a `requires.noProject` plugin that is every project when the user has turned
the entry off in **Settings → General → Sidebar**, or added their home folder
as a project of their own.
