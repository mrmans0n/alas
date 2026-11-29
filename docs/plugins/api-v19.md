# Plugin API 19 — workspace footer

An active plugin can publish a single-line status display below the workspace, visible even when both side panes are closed. Alas shows the selected project's instances in plugin order. A window with no items gives the space back to the workspace.

Send the notification `footer/set` with the complete ordered list for this instance. An empty list clears it. Items also clear on stop, failure or restart. Declare `"api": 19` and include `"workspace.footer"` in the manifest’s `capabilities`. The approval sheet describes the footer before the plugin runs. Adding this capability in an update requires fresh approval. Alas ignores `footer/set` from older instances and instances without the grant.

```json
{
  "jsonrpc": "2.0",
  "method": "footer/set",
  "params": {
    "items": [
      {
        "id": "tests", "label": "Tests", "meter": 0.75,
        "values": [{ "label": "Passed", "text": "15/20" }],
        "command": "open-report"
      },
      { "id": "sync", "label": "Refresh", "symbol": "arrow.clockwise", "trailing": true, "command": "refresh" }
    ]
  }
}
```

Each item needs a stable `id` and a human-readable `label`. An optional SF Symbol stands alone when there are no values. `meter` is a fraction from 0 to 1. `tone` uses the native view tones. Each value has a unique `label`, a `text` string, and an optional `deadline` in Unix milliseconds. Alas displays time remaining and updates it every minute. Plugins should refresh or remove expired observations. `help` adds a description for hover and VoiceOver. A `command` names a declared command and receives the project target. Its usual `opens` behavior applies.

Leading and trailing items preserve their order within each group. At narrow widths Alas drops the meters and countdowns, keeping labeled values. If those still exceed the window, they scroll horizontally.

One instance can publish up to eight items, each with up to six values. IDs are unique within the instance. Text limits in UTF-8 bytes are 64 for IDs, 80 for item labels and value text, 32 for value labels, 100 for symbols and 512 for help. A malformed notification fails the instance, as with other native plugin UI.

A quota plugin with sample readings shows meters and countdowns in a wide window.

![Wide workspace footer with Claude and Codex percentages and countdowns](images/footer-full.png)

The same readings in a narrower window keep their labels and percentages.

![Compact workspace footer showing Claude and Codex percentages](images/footer-compact.png)
