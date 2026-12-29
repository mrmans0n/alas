//! MCP stdio server mode: newline-delimited JSON-RPC on stdin/stdout,
//! translating tool calls into the same socket requests the CLI sends.
//! Hand-rolled on purpose — the surface is a handful of methods; an MCP SDK
//! would be the largest dependency in the workspace.
//!
//! It speaks both MCP eras. A legacy client opens with `initialize`; a
//! 2026-07-28 client may open with `server/discover` and carries its protocol
//! version in every request's `params._meta`, with no handshake. Results
//! carry the 2026-07-28 fields either way, which legacy clients ignore.

use alas_client::{Command, Response, TransportError, VisualOption, VisualQuestion};
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
};

pub const PROTOCOL_VERSION: &str = "2025-06-18";
/// The handshake-free MCP version, which MCP-over-ACP servers must speak.
pub const MODERN_PROTOCOL_VERSION: &str = "2026-07-28";
const PROTOCOL_VERSION_META: &str = "io.modelcontextprotocol/protocolVersion";
/// Where Alas puts the agent's tool call id when it forwards a `tools/call`
/// the agent sent over ACP (`mcp/message`'s `toolCallId`).
const TOOL_CALL_ID_META: &str = "io.nlopez.alas/toolCallId";
/// Claude Code's own id for the tool use behind a `tools/call`, which its
/// ACP adapter also uses as the tool call id.
const CLAUDE_TOOL_USE_ID_META: &str = "claudecode/toolUseId";

/// Injected by the app in the MCP server definition. Both values are
/// required: `alas mcp` is launched by Alas itself and deliberately has no
/// discovery fallback (a hand-run `alas mcp` is not a supported mode).
pub struct McpEnv {
    pub socket: PathBuf,
    pub worktree_dir: String,
    pub session_id: String,
    pub parent_session_id: Option<String>,
    pub workspace_only: bool,
    /// Set by `ALAS_MCP_HEADLESS`: the agent runs under a headless `alas-host`,
    /// which has no UI, so screen-bound tools are hidden.
    pub headless: bool,
    /// False when `ALAS_MCP_DEVICES=0`: the user hasn't let agents use iOS
    /// simulators, so `device_*` tools are hidden.
    pub devices: bool,
    /// From `ALAS_MCP_HIDDEN_TOOL_GROUPS`: the tool groups the agent's
    /// settings leave out of `tools/list`, as the name prefixes they share,
    /// like `device_`. Their calls still work; the agent reaches them with
    /// `alas tool call`.
    pub hidden_tool_prefixes: Vec<String>,
    /// Set by `alas mcp --visual-only`, `--visual-artifacts`, or `--remote`:
    /// the backend of the remote-session relay, which lists and accepts only
    /// that relay's tools, whatever the other restrictions say.
    pub relay: Option<RelayScope>,
    /// "stdio" or "http"; tags every request this server dispatches.
    pub transport: &'static str,
}

/// The tools an SSH session's relay backend exposes. Alas picks `Remote` only
/// when the remote helper waits long enough for `pr_create` to finish, and
/// `VisualArtifacts` when that helper's session cannot use the PR tools.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum RelayScope {
    /// `visual_show` only.
    Visual,
    /// `visual_show` and `artifact_publish`.
    VisualArtifacts,
    /// `visual_show`, `artifact_publish`, `pr_create`, and `pr_status`.
    Remote,
}

impl McpEnv {
    fn tool_scope(&self) -> ToolScope {
        if let Some(relay) = self.relay {
            match relay {
                RelayScope::Visual => ToolScope::Visual,
                RelayScope::VisualArtifacts => ToolScope::VisualArtifacts,
                RelayScope::Remote => ToolScope::Remote,
            }
        } else if self.headless {
            ToolScope::Headless
        } else if self.workspace_only {
            ToolScope::Workspace
        } else if !self.devices {
            ToolScope::NoDevices
        } else {
            ToolScope::All
        }
    }
}

/// Which tools a server lists and accepts.
#[derive(Clone, Copy, Debug, PartialEq)]
enum ToolScope {
    All,
    /// Workspace Checkout sessions: read-only workspace, preview, and visual tools.
    Workspace,
    /// The remote-session bridge behind an older helper: `visual_show` only.
    Visual,
    /// The bridge of an SSH session that cannot use the PR tools, such as a
    /// Workspace Checkout: `visual_show` and `artifact_publish`.
    VisualArtifacts,
    /// The remote-session bridge: `visual_show`, `artifact_publish`, and the
    /// PR shepherd tools.
    Remote,
    /// A headless `alas-host`: everything except screen-bound tools.
    Headless,
    /// Everything except `device_*`, which the user hasn't allowed.
    NoDevices,
}

impl ToolScope {
    fn allows(self, name: &str) -> bool {
        match self {
            ToolScope::All => true,
            ToolScope::Workspace => is_workspace_tool(name),
            ToolScope::Visual => name == "visual_show",
            ToolScope::VisualArtifacts => matches!(name, "visual_show" | "artifact_publish"),
            ToolScope::Remote => matches!(
                name,
                "visual_show" | "pr_create" | "pr_status" | "artifact_publish"
            ),
            ToolScope::Headless => !is_headless_hidden(name),
            ToolScope::NoDevices => !name.starts_with("device_"),
        }
    }

    /// The error for a call outside the scope, before anything is dispatched.
    fn rejection(self, name: &str) -> (i64, String) {
        match self {
            ToolScope::Workspace => (
                -32602,
                format!("tool unavailable in Workspace Checkout context: {name}"),
            ),
            ToolScope::Headless => (
                -32602,
                format!("Not available on a headless host: {name}"),
            ),
            ToolScope::NoDevices => (-32602, DEVICE_DISABLED.into()),
            ToolScope::All | ToolScope::Visual | ToolScope::VisualArtifacts | ToolScope::Remote => {
                (-32602, format!("unknown tool: {name}"))
            }
        }
    }
}

impl Clone for McpEnv {
    fn clone(&self) -> Self {
        Self {
            socket: self.socket.clone(),
            worktree_dir: self.worktree_dir.clone(),
            session_id: self.session_id.clone(),
            parent_session_id: self.parent_session_id.clone(),
            workspace_only: self.workspace_only,
            headless: self.headless,
            devices: self.devices,
            hidden_tool_prefixes: self.hidden_tool_prefixes.clone(),
            relay: self.relay,
            transport: self.transport,
        }
    }
}

const MAX_MCP_WORKERS: usize = 8;
const MAX_MCP_PREVIEW_CALLS: usize = MAX_MCP_WORKERS - 1;
const MAX_HTTP_CONNECTION_WORKERS: usize = 8;
const HTTP_IO_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

#[derive(Clone)]
struct McpRuntime {
    pending: Arc<Mutex<std::collections::HashMap<String, Command>>>,
    active_workers: Arc<AtomicUsize>,
}

impl McpRuntime {
    fn new() -> Self {
        Self {
            pending: Arc::new(Mutex::new(std::collections::HashMap::new())),
            active_workers: Arc::new(AtomicUsize::new(0)),
        }
    }
}

/// Build the env from a lookup function (`std::env::var` in production,
/// a fixture map in tests — process-global env mutation is racy in tests).
pub fn env_from(get: impl Fn(&str) -> Option<String>) -> Result<McpEnv, String> {
    let socket = get("ALAS_SOCKET_PATH")
        .filter(|s| !s.is_empty())
        .ok_or("alas mcp requires ALAS_SOCKET_PATH (it is launched by Alas, not by hand)")?;
    let worktree_dir = get("ALAS_WORKTREE_DIR")
        .filter(|s| !s.is_empty())
        .ok_or("alas mcp requires ALAS_WORKTREE_DIR (it is launched by Alas, not by hand)")?;
    if !worktree_dir.starts_with('/') {
        return Err("ALAS_WORKTREE_DIR must be an absolute path".into());
    }
    let session_id = get("ALAS_SESSION_ID")
        .filter(|s| !s.is_empty())
        .ok_or("alas mcp requires ALAS_SESSION_ID (it is launched by Alas, not by hand)")?;
    Ok(McpEnv {
        socket: PathBuf::from(socket),
        worktree_dir,
        session_id,
        parent_session_id: get("ALAS_PARENT_SESSION_ID").filter(|s| !s.is_empty()),
        workspace_only: get("ALAS_MCP_WORKSPACE_ONLY")
            .map(|value| value == "1" || value.eq_ignore_ascii_case("true"))
            .unwrap_or(false),
        headless: get("ALAS_MCP_HEADLESS")
            .map(|value| value == "1" || value.eq_ignore_ascii_case("true"))
            .unwrap_or(false),
        devices: get("ALAS_MCP_DEVICES").is_none_or(|value| value != "0"),
        hidden_tool_prefixes: hidden_tool_prefixes(get("ALAS_MCP_HIDDEN_TOOL_GROUPS").as_deref()),
        relay: None,
        transport: "stdio",
    })
}

/// The groups an agent's settings may hide, named like their tools' prefix.
const HIDEABLE_TOOL_GROUPS: [&str; 4] = ["preview", "computer", "vm", "device"];

/// Comma-separated group names to tool-name prefixes. Names this build does
/// not know are ignored, so a newer app cannot break an older server.
fn hidden_tool_prefixes(value: Option<&str>) -> Vec<String> {
    value
        .unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|group| HIDEABLE_TOOL_GROUPS.contains(group))
        .map(|group| format!("{group}_"))
        .collect()
}

/// `handle_line_with_parent` for a running server: its tool list also
/// leaves out the hidden groups. Hiding only shortens what the agent loads,
/// for harnesses that cap MCP tools, so calls to hidden tools still run.
fn handle_env_line(
    env: &McpEnv,
    line: &str,
    dispatch: impl FnMut(&Command) -> Result<Response, TransportError>,
) -> Option<Value> {
    let mut reply = handle_line_with_parent(
        line,
        &env.worktree_dir,
        env.parent_session_id.as_deref(),
        env.tool_scope(),
        dispatch,
    )?;
    if let Some(tools) = reply.pointer_mut("/result/tools").and_then(Value::as_array_mut) {
        tools.retain(|tool| {
            tool["name"].as_str().is_none_or(|name| {
                !env.hidden_tool_prefixes.iter().any(|prefix| name.starts_with(prefix.as_str()))
            })
        });
    }
    Some(reply)
}

/// Handle one raw input line. Returns the JSON-RPC reply to write, or None
/// when no reply must be produced (notifications — replying to one is a
/// protocol violation).
pub fn handle_line(
    line: &str,
    worktree_dir: &str,
    dispatch: impl FnMut(&Command) -> Result<Response, TransportError>,
) -> Option<Value> {
    handle_line_with_parent(line, worktree_dir, None, ToolScope::All, dispatch)
}

fn handle_line_with_parent(
    line: &str,
    worktree_dir: &str,
    parent_session_id: Option<&str>,
    scope: ToolScope,
    mut dispatch: impl FnMut(&Command) -> Result<Response, TransportError>,
) -> Option<Value> {
    let msg: Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(_) => return Some(error_reply(Value::Null, -32700, "parse error")),
    };
    if !msg.is_object() {
        return Some(error_reply(Value::Null, -32600, "invalid request"));
    }
    // Messages without an id are notifications (e.g. notifications/initialized).
    let id = msg.get("id").cloned()?;
    if let Some(reply) = unsupported_version_reply(&msg) {
        return Some(reply);
    }
    let method = msg
        .get("method")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let reply = match method {
        "initialize" => Ok(initialize_result(parent_session_id, scope)),
        "server/discover" => Ok(discover_result(parent_session_id, scope)),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({
            "resultType": "complete",
            "tools": tool_definitions_for_session(scope, parent_session_id),
            // The list changes with the app build, so nothing may reuse it.
            "ttlMs": 0,
            "cacheScope": "private",
        })),
        "tools/call" => {
            let params = msg.get("params").cloned().unwrap_or(Value::Null);
            match call_tool(&params, worktree_dir, scope, &mut dispatch) {
                Ok(result) => return Some(tool_call_reply(id, result)),
                Err(error) => Err(error),
            }
        }
        other => Err((-32601, format!("method not found: {other}"))),
    };
    Some(match reply {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": id, "result": result }),
        Err((code, message)) => error_reply(id, code, &message),
    })
}

/// The `UnsupportedProtocolVersion` error for a request whose `params._meta`
/// names a version other than 2026-07-28, or None to serve it. A request
/// without that key is legacy and follows its `initialize`.
fn unsupported_version_reply(msg: &Value) -> Option<Value> {
    let id = msg.get("id")?;
    let requested = msg
        .get("params")
        .and_then(|params| params.get("_meta"))
        .and_then(|meta| meta.get(PROTOCOL_VERSION_META))?;
    if requested.as_str() == Some(MODERN_PROTOCOL_VERSION) {
        return None;
    }
    Some(json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": -32022,
            "message": "Unsupported protocol version",
            "data": { "supported": [MODERN_PROTOCOL_VERSION], "requested": requested },
        },
    }))
}

/// A `tools/call` reply. `resultType` is required from 2026-07-28 on.
fn tool_call_reply(id: Value, mut result: Value) -> Value {
    if let Some(object) = result.as_object_mut() {
        object.insert("resultType".into(), json!("complete"));
    }
    json!({ "jsonrpc": "2.0", "id": id, "result": result })
}

fn initialize_result(parent_session_id: Option<&str>, scope: ToolScope) -> Value {
    json!({
        "protocolVersion": PROTOCOL_VERSION,
        "capabilities": { "tools": {} },
        "serverInfo": { "name": "alas", "version": env!("CARGO_PKG_VERSION") },
        "instructions": server_instructions(parent_session_id, scope)
    })
}

/// The 2026-07-28 counterpart of `initialize`. Nothing may cache it: an app
/// update changes the instructions and tools behind the same server.
fn discover_result(parent_session_id: Option<&str>, scope: ToolScope) -> Value {
    json!({
        "resultType": "complete",
        "supportedVersions": [MODERN_PROTOCOL_VERSION],
        "capabilities": { "tools": {} },
        "_meta": {
            "io.modelcontextprotocol/serverInfo": { "name": "alas", "version": env!("CARGO_PKG_VERSION") },
        },
        "instructions": server_instructions(parent_session_id, scope),
        "ttlMs": 0,
        "cacheScope": "private",
    })
}

fn server_instructions(parent_session_id: Option<&str>, scope: ToolScope) -> &'static str {
    match parent_session_id {
        _ if scope == ToolScope::Remote => {
            "Shows visuals to the user in Alas with visual_show, and opens pull requests with pr_create/pr_status. When an explanation has shape (how parts connect: architecture, data or control flow, state machines, sequences; options compared on several dimensions; before/after layouts or UI sketches; numbers that read better as a chart), draw it: put a ```visual fenced block of HTML in your reply, with an optional title after the tag, and Alas renders it inline in the user's theme; style it with the --alas-* CSS variables listed in visual_show's description. A chart on its own can be a ```chart fenced block of JSON data ({\"labels\":[...],\"series\":[{\"name\":\"...\",\"values\":[...]}]}) with its type and options after the tag (```chart line unit=ms label=\"Build time\"). Use visual_show instead to ask the user a question about a visual or to show a mockup in a titled card. Skip visuals for short answers, single facts, code edits, and status updates. Put long logs, full command output and side explanations in a <details> section with a <summary> line, which Alas shows collapsed. A visual_show visual may ask one optional question; the user's answer arrives as their next prompt, so end your turn after showing it. artifact_publish publishes a file from this session's artifacts folder ($ALAS_ARTIFACTS_DIR) as an artifact the user can reopen in Alas. pr_create pushes this worktree's branch, opens its PR/MR, and has Alas watch it until it merges; offer it when you've finished a change the user will want reviewed, and call it only after the user agrees or asks. pr_status reports that PR/MR."
        }
        _ if scope == ToolScope::VisualArtifacts => {
            "Shows visuals to the user in Alas with visual_show, and publishes artifacts with artifact_publish. When an explanation has shape (how parts connect: architecture, data or control flow, state machines, sequences; options compared on several dimensions; before/after layouts or UI sketches; numbers that read better as a chart), draw it: put a ```visual fenced block of HTML in your reply, with an optional title after the tag, and Alas renders it inline in the user's theme; style it with the --alas-* CSS variables listed in visual_show's description. A chart on its own can be a ```chart fenced block of JSON data ({\"labels\":[...],\"series\":[{\"name\":\"...\",\"values\":[...]}]}) with its type and options after the tag (```chart line unit=ms label=\"Build time\"). Use visual_show instead to ask the user a question about a visual or to show a mockup in a titled card. Skip visuals for short answers, single facts, code edits, and status updates. Put long logs, full command output and side explanations in a <details> section with a <summary> line, which Alas shows collapsed. A visual_show visual may ask one optional question; the user's answer arrives as their next prompt, so end your turn after showing it. artifact_publish publishes a file from this session's artifacts folder ($ALAS_ARTIFACTS_DIR) as an artifact the user can reopen in Alas."
        }
        _ if scope == ToolScope::Visual => {
            "Shows visuals to the user in Alas with visual_show. When an explanation has shape (how parts connect: architecture, data or control flow, state machines, sequences; options compared on several dimensions; before/after layouts or UI sketches; numbers that read better as a chart), draw it: put a ```visual fenced block of HTML in your reply, with an optional title after the tag, and Alas renders it inline in the user's theme; style it with the --alas-* CSS variables listed in visual_show's description. A chart on its own can be a ```chart fenced block of JSON data ({\"labels\":[...],\"series\":[{\"name\":\"...\",\"values\":[...]}]}) with its type and options after the tag (```chart line unit=ms label=\"Build time\"). Use visual_show instead to ask the user a question about a visual or to show a mockup in a titled card. Skip visuals for short answers, single facts, code edits, and status updates. Put long logs, full command output and side explanations in a <details> section with a <summary> line, which Alas shows collapsed. A visual_show visual may ask one optional question; the user's answer arrives as their next prompt, so end your turn after showing it."
        }
        Some(_) if is_peer_child(parent_session_id) => {
            "Tools that drive the user's Alas host. This session was delegated from another machine: it cannot create descendants. Your final message is your report to the parent. It cannot be messaged in any other way. Do not use SendMessage, ListAgents, or any other messaging or agent tool for that."
        }
        Some(_) if scope == ToolScope::Headless => {
            "Tools that drive the user's Alas host. This session was delegated by a parent session: it cannot create descendants. When you finish, send your result to the parent once with this server's session_report tool; send questions or progress with its session_send tool. Do not use SendMessage, ListAgents, or any other messaging or agent tool for either."
        }
        Some(_) => {
            "Tools that drive the user's Alas workspace UI. This session was delegated by a parent session: it cannot create descendants. When you finish, send your result to the parent once with this server's session_report tool; send questions or progress with its session_send tool. Do not use SendMessage, ListAgents, or any other messaging or agent tool for either."
        }
        None if scope == ToolScope::Headless => {
            "Tools that drive the user's Alas host: manage linked worktrees and reviews. Root ACP sessions may delegate direct child sessions: call agent_list first to pick an available agent id (and see its remembered models), then session_new. When an explanation has shape (architecture, flows, multi-dimension comparisons, layouts, charts), draw it in a ```visual fenced block of HTML in your reply (or a ```chart block of JSON data for a chart); use visual_show to ask a question about a visual or show a mockup card."
        }
        None => {
            "Tools that drive the user's Alas workspace UI: open files for the user to look at, manage linked worktrees, and open reviews. Root ACP sessions may delegate direct child sessions: call agent_list first to pick an available agent id (and see its remembered models), then session_new. When an explanation has shape (architecture, flows, multi-dimension comparisons, layouts, charts), draw it in a ```visual fenced block of HTML in your reply (or a ```chart block of JSON data for a chart); use visual_show to ask a question about a visual or show a mockup card."
        }
    }
}

fn error_reply(id: Value, code: i64, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

/// The agent-facing tools. Each one is also reachable from the shell with
/// `alas tool call`; most also mirror a readable CLI command. Descriptions
/// make explicit that these act on the user's Alas UI — that is what makes
/// the agent-side permission prompt legible. `resolve` is internal and not
/// exposed.
///
/// This is the list `alas tool list` shows a session with the given parent:
/// the whole surface, since Alas, not the CLI, decides what this session may
/// call.
pub(crate) fn session_tool_definitions(parent_session_id: Option<&str>) -> Vec<Value> {
    tool_definitions_for_session(ToolScope::All, parent_session_id)
}

fn tool_definitions_for_mode(scope: ToolScope) -> Vec<Value> {
    all_tool_definitions()
        .into_iter()
        .filter(|tool| {
            tool.get("name")
                .and_then(Value::as_str)
                .is_some_and(|name| scope.allows(name))
        })
        .collect()
}

/// Tools that only act on a session's own children.
const CHILD_ONLY_TOOLS: [&str; 3] = ["session_new", "session_wait", "session_interrupt"];

/// Tools only a delegated child uses: a root session has no parent.
const DELEGATED_ONLY_TOOLS: [&str; 1] = ["session_report"];

/// What a child delegated from another Mac never gets: the machine and the
/// workspace belong to the person at the delegating Mac, and its final message
/// is its report. Mirrors `AlasCLICommandRouter.peerChildRemovedTools`, which
/// refuses direct calls.
const PEER_CHILD_REMOVED_TOOLS: [&str; 5] =
    ["open", "worktree_new", "worktree_delete", "worktree_switch", "session_report"];
const PEER_CHILD_REMOVED_PREFIXES: [&str; 5] = ["computer_", "vm_", "device_", "preview_", "workspace_"];

/// The parent value Alas gives a child started for a paired Mac: `peer:` and
/// that Mac's server id.
fn is_peer_child(parent: Option<&str>) -> bool {
    parent
        .and_then(|parent| parent.strip_prefix("peer:"))
        .is_some_and(|server_id| !server_id.is_empty())
}

/// Delegated children are leaves: tools that act on children are left out
/// of their discovery, and a child of another Mac also loses the machine and
/// workspace tools. Direct or forged calls still reach Alas, whose
/// orchestration policy and router reject them.
fn tool_definitions_for_session(scope: ToolScope, parent_session_id: Option<&str>) -> Vec<Value> {
    let tools = tool_definitions_for_mode(scope);
    if parent_session_id.is_none() {
        return tools
            .into_iter()
            .filter(|tool| {
                tool.get("name")
                    .and_then(Value::as_str)
                    .is_none_or(|name| !DELEGATED_ONLY_TOOLS.contains(&name))
            })
            .collect();
    }
    let peer = is_peer_child(parent_session_id);
    tools
        .into_iter()
        .filter(|tool| {
            tool.get("name").and_then(Value::as_str).is_none_or(|name| {
                !CHILD_ONLY_TOOLS.contains(&name)
                    && !(peer
                        && (PEER_CHILD_REMOVED_TOOLS.contains(&name)
                            || PEER_CHILD_REMOVED_PREFIXES
                                .iter()
                                .any(|prefix| name.starts_with(prefix))))
            })
        })
        .collect()
}

fn all_tool_definitions() -> Vec<Value> {
    let mut tools = vec![
        json!({
            "name": "open",
            "description": "Open one or more files in Alas. Use path with line/end_line to reveal source; use paths for multiple files.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "path": { "type": "string", "description": "One file to open, relative to the worktree root or absolute." },
                    "paths": {
                        "type": "array",
                        "items": { "type": "string" },
                        "minItems": 1,
                        "description": "Files to open in Alas."
                    },
                    "line": { "type": "integer", "minimum": 1, "description": "First line to reveal (1-based)." },
                    "end_line": { "type": "integer", "minimum": 1, "description": "Last line to reveal (1-based). Requires line." }
                }
            }
        }),
        json!({
            "name": "notify",
            "description": "Post a macOS notification through Alas and optionally flag this session's sidebar row for attention.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "body": { "type": "string", "description": "Notification body." },
                    "title": { "type": "string", "description": "Optional notification title." },
                    "level": {
                        "type": "string",
                        "enum": ["info", "attention"],
                        "description": "Default: attention. Attention also marks the session row as needing input."
                    }
                },
                "required": ["body"]
            }
        }),
        json!({
            "name": "visual_show",
            "description": "Show the user an HTML visual inline in their Alas transcript. Reach for it when an explanation has shape: how parts connect (architecture, data or control flow, state machines, sequences), options compared on several dimensions, before/after layouts or UI sketches, or numbers that read better as a chart. For a visual without a question, a ```visual fenced block of the same HTML in your reply (optional title after the tag) renders the same embedded page without a tool call. Answer in text for short answers, single facts, code edits, and status updates. `presentation`: \"embedded\" (default) draws the page with no frame as part of your reply, on the transcript background at the width of your reply text; \"card\" puts it in a titled frame, better for UI prototypes and mockups to inspect. A visual with `question` is always a card. For embedded pages leave html, body and the outermost element without background, border, padding or a banner title; boxes that need a fill use var(--alas-card) with at least 12px padding and var(--alas-radius) corners, borders use var(--alas-border), highlights var(--alas-accent). Use these variables for every colour and font so the page follows the user's theme: --alas-text, --alas-dim, --alas-muted, --alas-accent, --alas-accent-soft, --alas-card, --alas-border, --alas-line, --alas-background, --alas-tone-info/success/warning/danger, --alas-chart-1 to 6, --alas-radius, --alas-font-sans, --alas-font-mono, --alas-font-size. Give charts fixed pixel heights, never 100vh. `html` may be a fragment, which Alas wraps in a themed frame providing these classes: options/option (with letter and content children) for A/B/C choices, cards/card/card-image/card-body, mockup/mockup-header/mockup-body, split (side by side), pros-cons/pros/cons, mock-nav, mock-sidebar, mock-content, mock-button, mock-input, placeholder, subtitle, section, label. Data components (fragments only): <alas-chart type=\"bar|hbar|line\" height=\"200\" unit=\"ms\" data='{\"labels\":[...],\"series\":[{\"name\":\"...\",\"values\":[...]}]}'></alas-chart> draws a themed SVG chart, so prefer it to hand-drawn SVG or a chart library; stats/stat with value, label and delta (up|down) children for metrics; timeline (an ol of li, each with a .when) for sequences in time; flow (children in order) for linear steps; callout (info, success, warn, danger) for asides; plain tables are styled, with th.num/td.num right-aligned. A document starting with <!DOCTYPE or <html is used as is. Scripts, styles, fonts and images may load from https CDNs; fetch, XHR and WebSockets are blocked. To ask the user to pick, pass `question` and put data-choice=\"<option id>\" on the matching elements: clicking one selects that option on a native card under the visual. The tool returns at once; the user's answer, if any, arrives as their next message, so end your turn after asking.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": { "type": "string", "minLength": 1, "maxLength": 120, "description": "Short title shown above the visual." },
                    "html": { "type": "string", "minLength": 1, "description": "HTML fragment or full document. Must contain non-whitespace; at most 512 KiB (524288 bytes) of UTF-8." },
                    "question": {
                        "type": "object",
                        "description": "Optional single question answered from a native card.",
                        "properties": {
                            "prompt": { "type": "string", "minLength": 1, "maxLength": 500 },
                            "options": {
                                "type": "array",
                                "description": "Option ids must be unique.",
                                "minItems": 2,
                                "maxItems": 8,
                                "items": {
                                    "type": "object",
                                    "properties": {
                                        "id": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$" },
                                        "label": { "type": "string", "minLength": 1, "maxLength": 200 }
                                    },
                                    "required": ["id", "label"]
                                }
                            },
                            "allow_multiple": { "type": "boolean" }
                        },
                        "required": ["prompt", "options"]
                    },
                    "presentation": { "type": "string", "enum": ["embedded", "card"], "description": "Default: embedded. Ignored when question is set (always a card)." }
                },
                "required": ["title", "html"]
            }
        }),
        json!({
            "name": "artifact_publish",
            "description": "Publish a file from this session's artifacts folder ($ALAS_ARTIFACTS_DIR, the .alas/artifacts folder of the worktree or Workspace Checkout) as an artifact: something the user comes back to, or that you update while work goes on, such as a report, a status page or a prototype. Write or edit the file first, then publish it. Publishing the same path again with changed content adds a version to the same artifact (unchanged content keeps the current one), and the user sees a card that opens it. One artifact is one self-contained file: HTML renders under the same rules as visual_show (scripts and https CDN resources load; fetch, XHR and WebSockets are blocked, so inline the data the page shows), Markdown and images render natively, anything else is listed. An HTML artifact is a standalone page, not a visual: the --alas-* variables and the visual classes do not apply. Write a full document (<!DOCTYPE html>) that paints its own background, and design it for its subject as a studio designer would for a client. Before writing code, choose 4-6 named colours, one or two clearly distinct typefaces from an https font CDN such as Google Fonts, and a layout, all drawn from the subject's own world: a flaky-test report and a launch plan should not look alike. Check that plan against the page you would make for any similar request and change what matches the generic defaults: cream background with a serif and terracotta accent, near-black with one acid-green accent, identical rounded cards with soft grey shadows, decorative gradients, all-caps labels over every heading, system-ui, Inter or Arial. Put the boldness in one memorable element and keep the rest quiet; use motion once at most. Keep readable contrast, lines under 80 characters, a layout that works when narrow, and reduced motion respected. A new version keeps the artifact's design unless the user asks to change it. `path` is absolute or relative to the artifacts folder. For a shape inside your answer, use a visual instead.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "path": { "type": "string", "minLength": 1, "description": "The file to publish: absolute, or relative to the artifacts folder." },
                    "title": { "type": "string", "maxLength": 120, "description": "Title for the artifact. Default: derived from the file." },
                    "note": { "type": "string", "maxLength": 500, "description": "What changed in this version." }
                },
                "required": ["path"]
            }
        }),
        json!({
            "name": "agent_list",
            "description": "Read-only: list the ACP agents this session could delegate to with session_new. Returns versioned JSON with each agent's id, display name, availability, model-selection support, and remembered model catalog state. Only agents with available=true are valid session_new targets. Never starts a session or model request.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "worktree": { "type": "string", "description": "Optional existing project worktree name or branch you plan to pass to session_new. Defaults to this session's worktree." },
                    "peer": { "type": "string", "description": "Optional paired Mac (name or server id) to ask instead: returns its matching projects, worktrees and agents. Without it, the answer also lists the paired Macs. Cannot be combined with worktree." }
                }
            }
        }),
        json!({
            "name": "session_list",
            "description": "List this ACP session and its direct parent or children only. Returns structured state summaries without transcript content.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "session_new",
            "description": "Asynchronously ask Alas to create a direct child ACP session. The child may use the current worktree, an existing project worktree, or a new linked worktree. The prompt is text-only and the child sees nothing of this conversation, so make it self-contained. Alas does not automatically focus the child. Use it, not your native subagent tool, when the user names another agent or model, another worktree or Mac, or a session they can watch. The child's report arrives as a message to this session, so end your turn instead of waiting unless your next step needs the result.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "prompt": { "type": "string", "description": "Initial text-only task for the child session." },
                    "agent": { "type": "string", "description": "Optional agent id from agent_list with available=true. Defaults to this session's agent." },
                    "model": { "type": "string", "description": "Optional model id for the child, taken from that agent's agent_list model_catalog. Alas sets it and waits for the agent to acknowledge it before sending the prompt. An id the agent does not offer fails the child instead of falling back to its default model. Omit to keep the agent's default." },
                    "role": { "type": "string", "description": "Optional child role, such as planner, implementer, or reviewer. Shown in Alas and included in the child context." },
                    "reasoning": { "type": "string", "description": "Optional reasoning level (for example low, medium, high) for agents that expose a reasoning config option. Applied before the prompt. Agents without one reject it instead of ignoring it." },
                    "peer": { "type": "string", "description": "Optional paired Mac (name or server id from agent_list) to run the child on. Requires worktree or new_worktree." },
                    "project": { "type": "string", "description": "The peer's project id or name, when peer is set and the repository does not match exactly one of its projects." },
                    "worktree": { "type": "string", "description": "Existing project worktree name or branch. Mutually exclusive with new_worktree." },
                    "new_worktree": {
                        "type": "object",
                        "description": "New linked worktree selector. Mutually exclusive with worktree.",
                        "properties": {
                            "branch": { "type": "string", "description": "Branch for the new linked worktree." },
                            "base": { "type": "string", "description": "Optional base ref." }
                        },
                        "required": ["branch"]
                    }
                },
                "required": ["prompt"]
            }
        }),
        json!({
            "name": "session_send",
            "description": "Queue a text-only prompt for this session's direct parent or child. Delivery is asynchronous and does not automatically focus either session.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session_id": { "type": "string", "description": "Direct parent or child session id." },
                    "prompt": { "type": "string", "description": "Text-only prompt to queue." }
                },
                "required": ["session_id", "prompt"]
            }
        }),
        json!({
            "name": "session_report",
            "description": "Delegated sessions only: send your parent your final result, once, when you finish the task you were given. Include what you changed, the evidence that it works, and open problems. Use session_send instead for questions or progress updates.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "result": { "type": "string", "description": "Your final result, as text." },
                    "outcome": { "type": "string", "enum": ["done", "failed"], "description": "failed if you could not do the task. Default: done." }
                },
                "required": ["result"]
            }
        }),
        json!({
            "name": "session_read",
            "description": "Read-only: one page of a direct parent's, child's, or this session's fork transcript, or of a session the user attached to your prompt, as JSON entries (user and agent messages, one-line tool-call summaries; thoughts omitted). Archived forks remain readable. Without offset, returns the latest entries. Pass the returned end as offset to read on.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session_id": { "type": "string", "description": "Direct parent, child, fork, or attached session id." },
                    "offset": { "type": "integer", "minimum": 0, "description": "First entry index to return. Omit for the latest entries." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 100, "description": "Maximum entries. Default: 20." },
                    "max_chars": { "type": "integer", "minimum": 1, "maximum": 100000, "description": "Text budget across entries; an entry over it is cut and marked truncated. Default: 8000." }
                },
                "required": ["session_id"]
            }
        }),
        json!({
            "name": "session_search",
            "description": "Read-only: case-insensitive text search across the transcripts of this session's direct parent and children. Returns session id, entry index (usable as session_read offset), role, and a snippet per match.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": { "type": "string", "description": "Text to find." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 100, "description": "Maximum matches. Default: 20." }
                },
                "required": ["query"]
            }
        }),
        json!({
            "name": "session_wait",
            "description": "Wait until every listed direct child has no turn running or queued, or the timeout passes, then return each child's state and latest agent text together. A child blocked on a permission or question counts as settled (state awaiting_input): only the user can answer it. Call again if timed_out is true. Only for when your very next step needs a child's result: otherwise end your turn, and the child's report or a system message wakes you.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session_ids": {
                        "type": "array",
                        "items": { "type": "string" },
                        "minItems": 1,
                        "maxItems": 20,
                        "description": "Direct child session ids."
                    },
                    "timeout_ms": { "type": "integer", "minimum": 1, "maximum": 20000, "description": "Default: 20000." }
                },
                "required": ["session_ids"]
            }
        }),
        json!({
            "name": "session_interrupt",
            "description": "Cancel a direct child's running turn, like the user pressing Stop. A pending permission request is cancelled, never approved. Queued prompts stay queued.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session_id": { "type": "string", "description": "Direct child session id." }
                },
                "required": ["session_id"]
            }
        }),
        json!({
            "name": "worktree_list",
            "description": "List this project's worktrees in Alas. The current worktree is marked with an asterisk.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "worktree_switch",
            "description": "Switch the user's Alas window focus to another worktree of this project.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "target": { "type": "string", "description": "Worktree name or branch name." }
                },
                "required": ["target"]
            }
        }),
        json!({
            "name": "worktree_new",
            "description": "Create a new linked worktree in Alas for the given branch and focus it.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "branch": { "type": "string", "description": "Branch name for the new worktree." },
                    "base": { "type": "string", "description": "Base ref to branch from. Defaults to the repository's default base." }
                },
                "required": ["branch"]
            }
        }),
        json!({
            "name": "worktree_delete",
            "description": "Delete a linked worktree in Alas. Refuses when the worktree has uncommitted changes unless force is set.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "target": { "type": "string", "description": "Worktree name or branch name." },
                    "force": { "type": "boolean", "description": "Delete even with uncommitted changes. Default false." },
                    "keep_branch": { "type": "boolean", "description": "Keep the git branch, delete only the worktree. Default false." }
                },
                "required": ["target"]
            }
        }),
        json!({
            "name": "review",
            "description": "Open Alas's review pane for the user: on the current local changes when target is omitted, or on the given target — a provider pull/merge request (number or URL), a commit SHA or revision, a commit range (base..head, or base...head for a merge-base diff), or a local branch (reviewed against the repository's base branch). Returns the review session id for use with review_comment_add.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "target": { "type": "string", "description": "PR/MR number or URL, commit SHA/revision, commit range (base..head or base...head), or branch name. Omit to review local changes." },
                    "worktree": { "type": "string", "description": "Worktree to review in: name, branch, or absolute path. Defaults to the current worktree." }
                }
            }
        }),
        json!({
            "name": "review_comments",
            "description": "List review comments from the user's Alas review pane for this worktree, as a JSON array. Each comment has an id, path, anchor_kind (line/file/image), side, state (active/resolved/dismissed), author, body, and replies. Line anchors include start_line and optional end_line. Image anchors include x_percent and y_percent. Defaults to active comments only.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session_id": { "type": "string", "description": "Limit to one review session (from the review tool). Omit to list across the worktree's review sessions." },
                    "state": { "type": "string", "enum": ["active", "resolved", "dismissed", "all"], "description": "Filter by comment state. Default: active." }
                }
            }
        }),
        json!({
            "name": "review_reply",
            "description": "Reply to a review comment thread in the user's Alas review pane. Use review_resolve instead when the reply also settles the comment.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "comment_id": { "type": "string", "description": "Comment id, from review_comments." },
                    "body": { "type": "string", "description": "Reply body, Markdown." }
                },
                "required": ["comment_id", "body"]
            }
        }),
        json!({
            "name": "review_resolve",
            "description": "Resolve a review comment in the user's Alas review pane after addressing it, optionally posting a reply first. Pass state 'active' to reopen a comment instead.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "comment_id": { "type": "string", "description": "Comment id, from review_comments." },
                    "reply": { "type": "string", "description": "Optional reply to post before changing state, e.g. a one-line summary of the fix." },
                    "state": { "type": "string", "enum": ["resolved", "active"], "description": "Target state. Default: resolved." }
                },
                "required": ["comment_id"]
            }
        }),
        json!({
            "name": "review_comment_add",
            "description": "File a review comment into the user's Alas review pane, attributed to the agent. The user sees it inline in the diff. Use after the review tool to leave findings on specific lines.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "path": { "type": "string", "description": "File path relative to the worktree root." },
                    "start_line": { "type": "integer", "minimum": 1, "description": "First line the comment refers to." },
                    "end_line": { "type": "integer", "minimum": 1, "description": "Last line of the range, when commenting on a range." },
                    "side": { "type": "string", "enum": ["old", "new"], "description": "Which side of the diff the lines refer to. Default: new." },
                    "body": { "type": "string", "description": "Comment body, Markdown." },
                    "session_id": { "type": "string", "description": "Review session to file into (returned by the review tool). Omit for the worktree's local-changes review." }
                },
                "required": ["path", "start_line", "body"]
            }
        }),
        json!({
            "name": "review_finish",
            "description": "Finish an Alas review session with its capstone verdict and optional summary after filing findings. Requesting changes requires a summary.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session_id": { "type": "string", "description": "Review session to finish, returned by the review tool. Defaults to the current worktree's local-changes review." },
                    "verdict": { "type": "string", "enum": ["approve", "request_changes", "comment"], "description": "Review verdict. Default: comment." },
                    "summary": { "type": "string", "description": "Optional review summary. Required when verdict is request_changes." }
                }
            }
        }),
        json!({
            "name": "pr_create",
            "description": "Open a pull/merge request for this worktree's branch and have Alas watch it. Offer this when you've finished a change the user will want reviewed, and call it only after the user agrees or asks. Alas pushes the exact HEAD (never force), creates the PR/MR (or adopts the open one for this branch), and later sends this session a new turn when CI fails, a trusted reviewer leaves a thread, or the branch conflicts with base. Returns JSON with number, url, provider, head_sha, created, uncommitted_changes, and the shepherd's auto_fix/auto_merge settings. With review before push on, it may answer `{\"status\": \"reviewing\"}` instead: Alas reviews the commits first, sends findings back as a new turn, and pushes and opens the request itself once the review is clean. Never run git push yourself.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": { "type": "string", "description": "PR/MR title, written from the actual diff." },
                    "body": { "type": "string", "description": "PR/MR description, Markdown." },
                    "draft": { "type": "boolean", "description": "Create as a draft. Default: false." },
                    "base": { "type": "string", "description": "Target branch. Default: the worktree's base branch." }
                },
                "required": ["title", "body"]
            }
        }),
        json!({
            "name": "pr_status",
            "description": "Show the pull/merge request Alas watches for this session, else the one for this worktree's branch, as JSON from a fresh provider fetch: state, head_sha, merge_state, check counts with failing checks, actionable threads from trusted reviewers, required reviewers still missing on the current head, and the shepherd's phase and settings. pull_request is null when there is none; shepherd is null when Alas is not watching it. When this session also ships other branches of the worktree, other_ships lists those requests (number, url, branch, phase, status); check out a branch to read its request in full. For a gg stack (one this session ships, or the worktree's stack in gg mode) it returns {stack, shepherd} instead: stack has name, base and its entries bottom-up, each with position, entry_id, title, its pull_request in the shape above (null until published) and the shepherd's phase for it; shepherd adds ready_to_land, and restack_needed when an entry landed while the stack still holds it (call stack_ship to rebase it away and publish the rest). While a stack_ship still runs in the background it returns that call's {status: \"in_progress\", phase, progress, elapsed_seconds, message} instead. When a fresh read takes longer than about 20 seconds (gg ls and the provider can be slow on a large stack), it keeps reading in the background and returns the last status it read with stale: true and as_of, or {status: \"in_progress\", message} before the first read finishes; call it again for the fresh one. Includes `review` (state, round, reviewer, open findings) when review before push is on.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "stack_ship",
            "description": "The pr_create of a gg stacked-diffs worktree: publish its stack with gg sync, one pull/merge request per entry, and have Alas watch every one of them. Offer this when the stack is ready for review, and call it only after the user agrees or asks; call it again after fixing entries to publish the fixes, and after entries at the bottom land. Run it from the top of the stack (gg last) with the work committed into stack entries. When entries already landed on the base, it first runs gg rebase to drop them, then syncs the rest; if that rebase stops on a conflict, resolve it, run gg continue, and call it again. With review before push on, it may answer `{\"status\": \"reviewing\"}` instead: Alas reviews the stack's commits before gg sync, sends findings back as a new turn, and syncs the stack itself once the review is clean. Never run gg sync or git push yourself. Alas later sends this session one turn listing every entry with failing CI, threads from trusted reviewers, or conflicts, bottom-up, and one when an entry lands while the stack still holds it. It never lands: the user lands the stack with gg land. Returns JSON with stack, base, provider, entries (position, entry_id, title, number, url, state, draft), uncommitted_changes, restacked (whether it rebased landed entries away first), and the shepherd's auto_fix setting. When the ship takes longer than about 20 seconds (gg sync runs gg's lint first, which can take minutes), it returns {status: \"in_progress\", phase (checking, rebasing, syncing, linting, pushing or reading), progress (such as \"linting 3/6\"), elapsed_seconds, message} instead and keeps going: Alas then sends this session one turn with the result above or the error. Meanwhile pr_status reports its progress; do not run gg sync or call stack_ship again.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
    ];
    tools.extend(preview_tool_definitions());
    tools.extend(computer_tool_definitions());
    tools.extend(vm_tool_definitions());
    tools.extend(device_tool_definitions());
    tools.extend(workspace_tool_definitions());
    tools
}

fn workspace_tool_definitions() -> Vec<Value> {
    vec![
        json!({
            "name": "workspace_list",
            "description": "List Workspace Checkouts visible in Alas as versioned JSON. This observes Workspace state only and never mutates checkout lifecycle.",
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "workspace_show",
            "description": "Show one Workspace Checkout by UUID as versioned JSON, including independent operation, health, member availability, and diagnostics.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "checkout_id": { "type": "string", "description": "Workspace Checkout UUID." }
                },
                "required": ["checkout_id"]
            }
        }),
        json!({
            "name": "workspace_switch",
            "description": "Select one Workspace Checkout in Alas by UUID. This changes UI focus only; it does not create, repair, archive, or delete checkouts.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "checkout_id": { "type": "string", "description": "Workspace Checkout UUID." }
                },
                "required": ["checkout_id"]
            }
        }),
        json!({
            "name": "workspace_focus",
            "description": "Focus a specific member inside a Workspace Checkout. The member UUID is required so repository-specific operations never use Repository Focus implicitly.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "checkout_id": { "type": "string", "description": "Workspace Checkout UUID." },
                    "member_id": { "type": "string", "description": "Workspace Checkout member UUID." }
                },
                "required": ["checkout_id", "member_id"]
            }
        }),
    ]
}

/// What agents need to know about a stopped or user-driven worktree VM.
const VM_DRIVING_NOTE: &str = "A stopped VM starts by itself on the first call. `computer_vm_starting` and `computer_vm_slot_pending` mean try again shortly (an auto-started vm_run usually answers `computer_vm_starting` first). While the user drives the VM, a call waits up to 50 seconds for them to hand it back; `computer_user_active` means it is still theirs: try again later.";

fn computer_tool_definitions() -> Vec<Value> {
    let description = format!(
        "Which of this worktree's VMs to drive, needed when it has a macOS and a Linux VM. {VM_DRIVING_NOTE}"
    );
    with_vm_argument(&description, computer_tools_without_vm())
}

/// Adds the optional `vm` argument to each tool's input schema.
fn with_vm_argument(description: &str, mut tools: Vec<Value>) -> Vec<Value> {
    for tool in &mut tools {
        if let Some(properties) = tool["inputSchema"]["properties"].as_object_mut() {
            properties.insert(
                "vm".into(),
                json!({ "type": "string", "enum": alas_client::VmGuest::NAMES, "description": description }),
            );
        }
    }
    tools
}

fn computer_tools_without_vm() -> Vec<Value> {
    vec![
        json!({
            "name": "computer_apps",
            "description": "List running apps on the user's Mac and their on-screen windows (window_id, title, frame) with each app's approval state. A window with `off_screen: true` is on another Space or workspace: screenshots and refs still work, x/y clicks and scrolls go through accessibility or are refused, and a drag brings it back by activating the app. An app showing a system password prompt has `credential_prompt: true` and no windows: it can't be seen or driven until the user answers the prompt. `credential_prompt: \"unchecked\"` means a prompt may be showing and the app wasn't checked in time; its windows are left out too. computer_open_app on that app checks it alone and lists its windows when no prompt shows. Without a worktree VM these tools drive the user's real desktop: to test an app you built, ask for a VM from the worktree's VM tab first, unless the user asked you to use their Mac. Does not need approval.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "computer_screenshot",
            "description": "Capture a screenshot of one on-screen window by window_id (long edge at most 1280 px). Returns native MCP image content plus JSON metadata, including `scale` (image pixels per screen point). Its pixel coordinates hold for the current turn only: after a stop, a resume or a new turn, take a fresh screenshot before using x/y. The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "window_id": { "type": "integer", "minimum": 0, "maximum": 4294967295u64, "description": "A window_id from computer_apps." }
                },
                "required": ["window_id"]
            }
        }),
        json!({
            "name": "computer_inspect",
            "description": "Read a window's Accessibility tree as numbered elements (ref, role, title, value, frame). In a Linux VM, roles are AT-SPI names such as `push button`. Use `query` to filter (a query searches 32 levels unless max_depth is given) and `limit`/`max_depth` to bound the result. Prefer this over screenshots. On this Mac, a ref keeps naming the same element for the rest of the turn, across later reads and actions, and an element that is gone answers computer_stale; in a VM, a read may replace the refs. An action answers with `changes` when it can: `added` lists elements you were not sent before, `changed` lists elements that read differently now, and `removed` lists refs that no longer work (the element may still be there; inspect again to find it). A ref it does not mention still names the same element. `changes` compares only the elements the action's read lists: with `partial: true` (a `query`, the `limit` or the depth cut that read) elements outside it may have changed too. Otherwise the action answers with the full `elements` list, and then a ref missing from the list may no longer work. In a VM whose actions answer with `elements`, take refs only from the latest list. Refs hold for the current turn only: after a stop, a resume or a new turn, inspect again before using them. The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "window_id": { "type": "integer", "minimum": 0, "maximum": 4294967295u64, "description": "A window_id from computer_apps." },
                    "query": { "type": "string", "maxLength": 256, "description": "Optional text filter on element role, title and value." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 3000, "description": "Maximum elements returned. Default: 300." },
                    "max_depth": { "type": "integer", "minimum": 1, "maximum": 32, "description": "Maximum tree depth, at most 32. Default: 12, or 32 when query is given." }
                },
                "required": ["window_id"]
            }
        }),
        json!({
            "name": "computer_click",
            "description": "Click an element or a point in a window. Target it with `ref` (an element ref from the latest computer_inspect or computer_wait of this window) or with `x` and `y` (pixels in the latest computer_screenshot of this window). Returns what changed among the elements it lists (`changes`), or the full element list (see computer_inspect). Works in the background without moving the user's cursor or changing the user's focus, though it may change which of the target app's windows is key; `delivery: \"direct\"` briefly activates the app instead. The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": computer_action_schema(
                json!({
                    "ref": computer_ref_property("The element to click."),
                    "x": computer_pixel_property("Pixels from the left edge of the latest screenshot. Use with y, instead of ref."),
                    "y": computer_pixel_property("Pixels from the top edge of the latest screenshot. Use with x, instead of ref."),
                    "button": { "type": "string", "enum": ["left", "right"], "description": "Default: left." },
                    "count": { "type": "integer", "minimum": 1, "maximum": 2, "description": "2 double-clicks. Default: 1." },
                    "delivery": computer_delivery_property()
                }),
                &[]
            )
        }),
        json!({
            "name": "computer_type",
            "description": "Type text into a window. With `ref` (from the latest computer_inspect or computer_wait of this window) the element is focused first; `mode: \"replace\"` (needs ref) sets the element's whole value. Without ref the text goes to the focused element. Returns what changed among the elements it lists (`changes`), or the full element list (see computer_inspect). Works in the background; `delivery: \"direct\"` briefly activates the app and pastes the text in one step when the user's clipboard is empty or holds only plain text (the check that the user isn't using the app then runs once, before it); otherwise it types the text, checking for the user between chunks, and may stop part-way, reporting how much was typed (\"stopped after typing N of M characters\"). When text goes as keys, a line break inside it is Shift+Return and a trailing one is Return (in terminals, every line break is Return). The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": computer_action_schema(
                json!({
                    "text": { "type": "string", "minLength": 1, "maxLength": 10000, "description": "The text to type (at most 40000 UTF-8 bytes)." },
                    "ref": computer_ref_property("The element to focus and type into."),
                    "mode": { "type": "string", "enum": ["insert", "replace"], "description": "replace sets the element's whole value and needs ref. Default: insert." },
                    "delivery": computer_delivery_property()
                }),
                &["text"]
            )
        }),
        json!({
            "name": "computer_key",
            "description": "Press a key or chord in a window, such as `return`, `cmd+s` or `shift+tab`. In a Linux VM, use `ctrl` (`cmd` also maps to Ctrl). Keys go to the window's app, not to the user's focused app. macOS: a bare `escape` or `return` on a window with a sheet or dialog presses its cancel or default button (the result's `button` names it). Returns what changed among the elements it lists (`changes`), or the full element list (see computer_inspect). The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": computer_action_schema(
                json!({
                    "keys": { "type": "string", "minLength": 1, "maxLength": 64, "description": "A key or chord, for example `cmd+shift+p`." },
                    "delivery": computer_delivery_property()
                }),
                &["keys"]
            )
        }),
        json!({
            "name": "computer_scroll",
            "description": "Scroll at an element or a point in a window. Target it with `ref` (from the latest computer_inspect or computer_wait of this window) or with `x` and `y` (pixels in the latest computer_screenshot of this window). `dx` and `dy` are scroll-wheel lines, at most 100 each: positive dy scrolls down, positive dx scrolls right. Returns what changed among the elements it lists (`changes`), or the full element list (see computer_inspect). The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": computer_action_schema(
                json!({
                    "ref": computer_ref_property("The element to scroll over."),
                    "x": computer_pixel_property("Pixels from the left edge of the latest screenshot. Use with y, instead of ref."),
                    "y": computer_pixel_property("Pixels from the top edge of the latest screenshot. Use with x, instead of ref."),
                    "dx": { "type": "integer", "minimum": -100, "maximum": 100, "description": "Horizontal lines. Default: 0." },
                    "dy": { "type": "integer", "minimum": -100, "maximum": 100, "description": "Vertical lines. Default: 0. dx and dy are not both 0." },
                    "delivery": computer_delivery_property()
                }),
                &[]
            )
        }),
        json!({
            "name": "computer_drag",
            "description": "Drag from one element or point to another in a window, or into another window with `to_window_id`. Each end is a `ref` (from the latest computer_inspect or computer_wait of its window) or an `x`+`y` pair (pixels in the latest computer_screenshot of its window); the start uses ref/x/y in window_id, the end uses to_ref/to_x/to_y in to_window_id (default: window_id). to_window_id must be another window of the same app; dragging between apps is refused. Drags inside one window stay in the app in the background when they can (sliders, canvases, splitters). Drags that go to the front briefly bring the app forward and move the real cursor, and are refused while the user is typing or using the mouse: drags into another window, drags that start on a list or table item (a file or a row), drags in Chrome and other Chromium or Electron apps, drags in a window that's off screen or on another space, drags with delivery \"direct\", and a background drag that starts a file-style drag and drop. A drag that goes to the front needs its drop point visible: when another window covers it, the drag is cancelled in place with an error. A window that's off screen or on another space is placed only once the app comes forward, so its refusals (windows that overlap, a hidden drop point) can briefly bring the app forward, and the error says so. `modifiers` are held for the whole drag, for example `[\"option\"]` copies a Finder file drag. Returns the start window's elements and the drop window's under `to_window`. The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": computer_action_schema(
                json!({
                    "ref": computer_ref_property("The element to start the drag on."),
                    "x": computer_pixel_property("Start pixels from the left edge of the latest screenshot. Use with y, instead of ref."),
                    "y": computer_pixel_property("Start pixels from the top edge of the latest screenshot. Use with x, instead of ref."),
                    "to_window_id": { "type": "integer", "minimum": 0, "maximum": 4294967295u64, "description": "Another window of the same app to drop into, a window_id from computer_apps. Default: window_id." },
                    "to_ref": computer_ref_property("The element to drop on."),
                    "to_x": computer_pixel_property("End pixels from the left edge of the latest screenshot. Use with to_y, instead of to_ref."),
                    "to_y": computer_pixel_property("End pixels from the top edge of the latest screenshot. Use with to_x, instead of to_ref."),
                    "modifiers": {
                        "type": "array",
                        "items": { "type": "string", "enum": alas_client::COMPUTER_DRAG_MODIFIERS },
                        "uniqueItems": true,
                        "maxItems": 4,
                        "description": "Keys held from the press to the release. Default: none."
                    },
                    "delivery": computer_drag_delivery_property()
                }),
                &[]
            )
        }),
        json!({
            "name": "computer_open_app",
            "description": "Launch or unhide an app without bringing it to the front, then wait for its window. Give exactly one of `name` or `bundle_id`. Returns the app and its windows like computer_apps, so you can pick a window_id for computer_screenshot and computer_inspect. Asks the user for approval for that app before launching.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "name": { "type": "string", "maxLength": 256, "description": "The app's name, such as `TextEdit`. Use instead of bundle_id." },
                    "bundle_id": { "type": "string", "maxLength": 256, "description": "The app's bundle identifier, such as `com.apple.TextEdit`; in a Linux VM, its `.desktop` id, such as `org.xfce.mousepad`. Use instead of name." }
                }
            }
        }),
        json!({
            "name": "computer_wait",
            "description": "Wait until an element matching `query` (on role, title and value) appears in or disappears from a window, then return the matching elements as computer_inspect does. Times out with an error. The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "window_id": { "type": "integer", "minimum": 0, "maximum": 4294967295u64, "description": "A window_id from computer_apps." },
                    "query": { "type": "string", "minLength": 1, "maxLength": 256, "description": "Text to look for in element role, title and value." },
                    "condition": { "type": "string", "enum": ["appear", "disappear"], "description": "Default: appear." },
                    "timeout_ms": { "type": "integer", "minimum": 100, "maximum": 20000, "description": "Default: 5000." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 3000, "description": "Maximum elements returned. Default: 100." }
                },
                "required": ["window_id", "query"]
            }
        }),
        json!({
            "name": "computer_steps",
            "description": "Run up to 12 actions on one window in a single call, when you are sure of each one: `click`, `type`, `key`, `scroll`, `wait` and `menu` steps, in order. Target a step with `ref`, with `x` and `y`, or with `find`: the text of an element that has no ref yet because an earlier step makes it appear (a menu item, a sheet button). It is looked up in titles, descriptions and values (not in what a text field holds), an exact match wins over a partial one, and it must name exactly one enabled control; windows, lists, groups and other containers never match. For a `type` step it must name a text field. Put a `wait` step where something must appear before the next step. The batch stops at the first step that fails or whose result needs a look (the app didn't confirm the input, a retry was needed, the user was active, a click or scroll changed nothing); later steps answer `not_run`. A key or typed text that changed nothing is noted on its step and the batch goes on. Returns each step's status, then, once, what changed among the elements it lists (`changes`) or the full element list (see computer_inspect), as it is after the last step that ran. A `menu` step (`{\"action\": \"menu\", \"path\": [...]}`) chooses a menu bar item as computer_menu does. Drags and opening apps are not steps. Not available in Linux VMs. The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "window_id": { "type": "integer", "minimum": 0, "maximum": 4294967295u64, "description": "A window_id from computer_apps." },
                    "steps": {
                        "type": "array",
                        "minItems": 1,
                        "maxItems": COMPUTER_MAX_STEPS,
                        "description": "The actions, run in order.",
                        "items": computer_step_schema()
                    },
                    "include_screenshot": { "type": "boolean", "description": "Also return a screenshot of the window after the last step. Default: false." }
                },
                "required": ["window_id", "steps"]
            }
        }),
        json!({
            "name": "computer_menu",
            "description": "Choose an item of the app's menu bar by its titles, without opening the menu on screen. `path` is the titles from the menu bar down to the item, like [\"File\", \"Export as PDF…\"]; case and a trailing ellipsis don't matter, but each title must otherwise be whole. One title alone names an item anywhere in the menus when only one enabled item has it; when several have it, give the full path. To see what a menu holds, pass `list` instead of `path`: the titles down to a menu ([] for the menu bar itself). It returns that menu's items (`title`, `shortcut`, `disabled`, `checked`, `submenu`) and presses nothing; a longer menu is cut at 300 items and has `truncated: true`, and a `warning` says when items may only read as `disabled` because the app's window couldn't be made key. A title that isn't found comes back with the items that contain it. A press returns `menu_item` and what changed, like computer_key. The Apple menu and quitting are not available. Context menus are not here: right-click, then click with `find`. Not available in Linux VMs. The first use of each app asks the user for approval.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": computer_action_schema(
                json!({
                    "path": computer_menu_titles_property(1, "The item to press. Give this or list, not both."),
                    "list": computer_menu_titles_property(0, "The menu to list. Give this or path, not both; it takes no query, limit, max_depth or include_screenshot.")
                }),
                &[]
            )
        }),
    ]
}

fn vm_tool_definitions() -> Vec<Value> {
    with_vm_argument(
        "Which of this worktree's VMs to use. Default: its only VM. vm_run needs it when the worktree has a macOS and a Linux VM; vm_status then lists both.",
        vm_tools_without_vm(),
    )
}

fn vm_tools_without_vm() -> Vec<Value> {
    vec![
        json!({
            "name": "vm_run",
            "description": "Run a shell command inside this worktree's VM, as the logged-in user. Built apps are in /Volumes/My Shared Files/transfer and the worktree is at /Volumes/My Shared Files/worktree (read-only); in a Linux VM, under /mnt/alas instead. A stopped VM starts by itself, and an auto-started run usually answers `computer_vm_starting` first. `computer_vm_starting` and `computer_vm_slot_pending` mean try again shortly; while the user drives the VM, a call waits up to 50 seconds for them to hand it back, and `computer_user_active` means it is still theirs: try again later.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "command": { "type": "string", "minLength": 1, "maxLength": VM_RUN_COMMAND_MAX_BYTES, "description": "The shell command to run." },
                    "timeout_seconds": { "type": "integer", "minimum": 1, "maximum": 600, "description": "Default: 120." }
                },
                "required": ["command"]
            }
        }),
        json!({
            "name": "vm_status",
            "description": "Report whether this worktree has a VM, whether it is running, its guest helper's version and permissions (capabilities in a Linux VM), or helper_error when it doesn't answer, and the transfer folder: copy a build to transfer_host_path on the Mac and it appears at transfer_guest_path in the VM. When the worktree has a macOS and a Linux VM and vm is omitted, returns {\"vms\": [...]} with one such status per VM, each naming its vm.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": { "type": "object", "properties": {} }
        }),
    ]
}

/// The longest `vm_run` command accepted.
const VM_RUN_COMMAND_MAX_BYTES: usize = 64 * 1024;

/// The buttons `device_button` presses.
const DEVICE_BUTTONS: &[&str] = &["home", "lock", "siri", "side_button", "app_switcher", "back", "volume_up", "volume_down"];

/// The same refusal the app gives a device call while the setting is off.
const DEVICE_DISABLED: &str = "device_disabled: Agents can't use simulators or Android devices. Ask the user to turn on Settings › Computer Use › Let agents use simulators and Android devices.";

/// How input actions report their effect.
const DEVICE_DIFF_NOTE: &str = "Returns what changed on the screen once it settles: added and removed elements with refs, and changed values; or the whole screen when it changed completely. Refs of elements still on screen keep working. Pass diff: false to skip that.";

const DEVICE_DRIVING_NOTE: &str = "The user sees the device in Alas's Devices tab. While they drive it, a call waits up to 50 seconds for them to hand it back; `device_user_active` means it is still theirs: try again later. `device_disabled` means the user hasn't let agents use iOS simulators in Alas's Computer Use settings.";

fn device_tool_definitions() -> Vec<Value> {
    let udid = json!({ "type": "string", "minLength": 1, "maxLength": 64, "description": "A simulator UDID or an Android serial, from device_list." });
    let include_screenshot = json!({ "type": "boolean", "description": "Also return a screenshot taken after the action. Default: false." });
    let diff = json!({ "type": "boolean", "description": "Return what changed on the screen once it settles. Default: true." });
    let coordinate = json!({ "type": "number", "minimum": 0 });
    vec![
        json!({
            "name": "device_list",
            "description": "List the iOS simulators and Android devices on this Mac: udid, name, platform (ios or android), runtime, and state (booted, shutdown, or for a phone unauthorized or offline). Android AVDs that aren't running are listed as avd:<name>; device_open boots one and returns its serial, which later calls use.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "device_open",
            "description": format!("Open an iOS simulator or Android device for this session: boot it if it is shut down (this can take a minute), and show it in the Devices tab of this worktree. Call it before the other device_* tools. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": { "udid": udid },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_snapshot",
            "description": "Read the device screen's accessibility elements: ref, role, label, value, id and frame in screen points, plus the screen size. Refs such as s2e3 are valid until the next device_snapshot of the same device. Prefer this over screenshots to find what to tap.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "query": { "type": "string", "maxLength": 256, "description": "Only elements whose role, label, value or id contain this text." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 1000, "description": "Default: 200." }
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_screenshot",
            "description": "Capture a PNG of the device screen (long edge at most 1280 px), with its width and height. x/y arguments of device_tap and device_swipe are pixels in the latest screenshot of the device.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": {
                "type": "object",
                "properties": { "udid": udid },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_tap",
            "description": format!("Tap the device screen: on an element ref from the latest device_snapshot, or at x/y pixels in the latest device_screenshot. {DEVICE_DIFF_NOTE} {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "diff": diff,
                    "ref": { "type": "string", "description": "An element ref such as s2e3. Use instead of x/y." },
                    "x": coordinate,
                    "y": coordinate,
                    "include_screenshot": include_screenshot
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_swipe",
            "description": format!("Swipe on the device screen: a direction across the middle of the screen (up scrolls content up), or from one point to another in pixels of the latest device_screenshot. {DEVICE_DIFF_NOTE} {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "diff": diff,
                    "direction": { "type": "string", "enum": ["up", "down", "left", "right"] },
                    "from_x": coordinate,
                    "from_y": coordinate,
                    "to_x": coordinate,
                    "to_y": coordinate,
                    "duration_ms": { "type": "integer", "minimum": 50, "maximum": 5000, "description": "Default: 300." },
                    "include_screenshot": include_screenshot
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_type",
            "description": format!("Type text into the focused field of the device. ASCII is typed as key presses on a US keyboard, and \\n presses Return; other characters, such as accents and emoji, are pasted. Tap the field first. {DEVICE_DIFF_NOTE} {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "diff": diff,
                    "text": { "type": "string", "minLength": 1, "maxLength": DEVICE_TYPE_MAX_BYTES },
                    "include_screenshot": include_screenshot
                },
                "required": ["udid", "text"]
            }
        }),
        json!({
            "name": "device_button",
            "description": format!("Press a hardware button on the device. back and the volume buttons are Android's; siri is iOS's. {DEVICE_DIFF_NOTE} {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "diff": diff,
                    "name": { "type": "string", "enum": DEVICE_BUTTONS },
                    "include_screenshot": include_screenshot
                },
                "required": ["udid", "name"]
            }
        }),
        json!({
            "name": "device_install",
            "description": format!("Install a built .app on a booted simulator, or an .apk on an Android device, replacing an installed copy. Build it for the simulator first, for example with xcodebuild -destination 'platform=iOS Simulator,id=<udid>'. Returns the app's bundle_id and name; then call device_launch. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "app_path": { "type": "string", "minLength": 1, "maxLength": 4096, "description": "The .app folder, relative to the worktree root or absolute." }
                },
                "required": ["udid", "app_path"]
            }
        }),
        json!({
            "name": "device_launch",
            "description": format!("Launch an installed app on a booted device, ending a running copy first. Returns its pid. {DEVICE_DIFF_NOTE} {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "diff": diff,
                    "bundle_id": { "type": "string", "minLength": 1, "maxLength": 255, "description": "The app's bundle ID, or its Android package, from device_install." }
                },
                "required": ["udid", "bundle_id"]
            }
        }),
        json!({
            "name": "device_set_appearance",
            "description": format!("Change the device's appearance (light or dark), text size (Dynamic Type, or Android's font scale) and Increase Contrast (Android's high-contrast text); pass at least one. Returns the three values read back; a value is \"unsupported\" when the runtime lacks that setting. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "appearance": { "type": "string", "enum": ["light", "dark"] },
                    "text_size": { "type": "string", "enum": DEVICE_TEXT_SIZES },
                    "increase_contrast": { "type": "boolean" }
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_set_accessibility",
            "description": format!("iOS simulators only. Turn the simulator's accessibility settings on or off: VoiceOver, Reduce Motion, Button Shapes, Reduce Transparency, a color filter and the Liquid Glass look (iOS 26); pass at least one. Running apps pick changes up live. Returns all six read back; a value is \"unsupported\" when the runtime lacks that setting (Liquid Glass before iOS 26) and \"unknown\" when it doesn't report it. With VoiceOver on, a tap selects an element and a double tap activates it; turn it off when done. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "voiceover": { "type": "boolean" },
                    "reduce_motion": { "type": "boolean" },
                    "button_shapes": { "type": "boolean" },
                    "reduce_transparency": { "type": "boolean" },
                    "color_filter": { "type": "string", "enum": DEVICE_COLOR_FILTERS },
                    "liquid_glass": { "type": "string", "enum": DEVICE_LIQUID_GLASS }
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_set_network",
            "description": format!("Turn Wi-Fi and mobile data on or off on an Android device; pass at least one. Returns both read back; a value is \"unknown\" when the device doesn't report it. iOS simulators don't support it. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "wifi": { "type": "boolean" },
                    "data": { "type": "boolean", "description": "Mobile data." }
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_clear_data",
            "description": format!("Clear an installed app's data on an Android device, as a fresh install would have it; this also stops the app. iOS simulators don't support it. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "bundle_id": { "type": "string", "minLength": 1, "maxLength": 255, "description": "The app's Android package." }
                },
                "required": ["udid", "bundle_id"]
            }
        }),
        json!({
            "name": "device_set_slim",
            "description": format!("Slim an iOS simulator with simslim, or bring it back to stock, without a reboot. Slim turns off about 150 background services and cuts the simulator's memory about 4x, so more simulators fit on the Mac; Siri, Spotlight, iCloud, widgets and the Photos and Contacts pickers stop working, while push notifications and universal links keep working. It stays slim across reboots on iOS 18.5 and newer. Takes up to 20 seconds. Returns slim, services_off, services, persistent and memory_mb. Needs simslim installed; Android devices don't support it. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "on": { "type": "boolean", "description": "true slims the simulator; false brings every service back." }
                },
                "required": ["udid", "on"]
            }
        }),
        json!({
            "name": "device_set_permission",
            "description": format!("Grant, revoke or reset a privacy permission for an installed app, without the system prompt. On Android the services map to runtime permissions; those Android lacks answer device_unsupported. Changing a permission may end the running app. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "bundle_id": { "type": "string", "minLength": 1, "maxLength": 255 },
                    "service": { "type": "string", "enum": DEVICE_PRIVACY_SERVICES },
                    "action": { "type": "string", "enum": ["grant", "revoke", "reset"] }
                },
                "required": ["udid", "bundle_id", "service", "action"]
            }
        }),
        json!({
            "name": "device_set_location",
            "description": format!("Set the device's simulated location, or clear it. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "latitude": { "type": "number", "minimum": -90, "maximum": 90 },
                    "longitude": { "type": "number", "minimum": -180, "maximum": 180 },
                    "clear": { "type": "boolean", "description": "Clear the simulated location instead of setting one." }
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_push",
            "description": format!("iOS simulators only. Deliver a push notification to an installed app. payload is the notification's JSON, with an aps object, at most {DEVICE_PUSH_MAX_BYTES} bytes. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "bundle_id": { "type": "string", "minLength": 1, "maxLength": 255 },
                    "payload": { "type": "object", "description": "For example {\"aps\":{\"alert\":{\"title\":\"Hi\",\"body\":\"There\"}}}." }
                },
                "required": ["udid", "bundle_id", "payload"]
            }
        }),
        json!({
            "name": "device_open_url",
            "description": format!("Open a URL on the device: a web page in the browser, or a deep link into an app. {DEVICE_DIFF_NOTE} {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "diff": diff,
                    "url": { "type": "string", "minLength": 1, "maxLength": 4096 }
                },
                "required": ["udid", "url"]
            }
        }),
        json!({
            "name": "device_logs",
            "description": "Read an app's recent logs and crash reports on a booted device: by default the app in front, its own lines at Default level and above, without Apple's subsystems, from the last 60 seconds. Returns lines oldest first (the newest `limit`; `truncated` says when more matched) and `crashes` with each report's exception and crashing frames. Debug and Info lines are only there if the app's logging keeps them. A crash report appears about 30 seconds after the crash: if the logs end in a fatal error and `crashes` is empty, call again shortly.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "since_seconds": { "type": "integer", "minimum": 1, "maximum": 600, "description": "Default: 60." },
                    "bundle_id": { "type": "string", "minLength": 1, "maxLength": 255, "description": "Default: the app in front." },
                    "level": { "type": "string", "enum": ["default", "info", "debug", "error"], "description": "default: Default and above. error: errors and faults only. Default: default." },
                    "include_apple": { "type": "boolean", "description": "Keep Apple's subsystems (com.apple.*) inside the app; iOS only. Default: false." },
                    "query": { "type": "string", "maxLength": 256, "description": "Only lines whose message, subsystem or category contain this text." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 1000, "description": "Default: 200." }
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_clipboard",
            "description": format!("Read the device's clipboard, or set it by passing text. To paste it into a field, tap the field and type with device_type, or use the app's Paste menu. Setting it waits while the user drives. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "text": { "type": "string", "maxLength": 65536, "description": "Omit to read the pasteboard." }
                },
                "required": ["udid"]
            }
        }),
        json!({
            "name": "device_rotate",
            "description": format!("Turn the device to an orientation, as rotating the device. Returns the device orientation and the interface's: an app that supports only portrait stays portrait. After rotating, take a new device_screenshot or device_snapshot; x/y and refs follow the screen as it looks. {DEVICE_DIFF_NOTE} {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "diff": diff,
                    "orientation": { "type": "string", "enum": DEVICE_ORIENTATIONS }
                },
                "required": ["udid", "orientation"]
            }
        }),
        json!({
            "name": "device_record",
            "description": "Record the device's screen as a video. start begins a recording; stop ends it and returns the file path and length in seconds. A recording ends by itself after 10 minutes on iOS or 3 minutes on Android, or when the device shuts down; stop still returns it. Recording doesn't touch the screen, so it works while the user drives.",
            "annotations": { "readOnlyHint": false, "destructiveHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "action": { "type": "string", "enum": ["start", "stop"] }
                },
                "required": ["udid", "action"]
            }
        }),
        json!({
            "name": "device_run_flow",
            "description": format!("Run a flow file on a booted device: Maestro YAML, in the subset Alas runs itself (launchApp, tapOn, inputText, eraseText, pressKey, scroll, swipe, assertVisible, assertNotVisible, openLink, waitForAnimationToEnd). Each step waits up to 5 seconds for its element, and the run stops at the first step that fails. Returns {{\"passed\": true, \"steps\": n}}, or failed_step, line and reason. A step waiting for its element can take 5 seconds, so keep a flow short enough to finish within your tool-call time limit. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "path": { "type": "string", "minLength": 1, "maxLength": 4096, "description": "The flow file, relative to the worktree root or absolute, such as .maestro/login.yaml." }
                },
                "required": ["udid", "path"]
            }
        }),
        json!({
            "name": "device_flow_record",
            "description": "Record your device_* calls on a device as a flow file. start begins recording into .maestro/<name>.yaml in the worktree; each tap, text, button, swipe, launch and URL you then send becomes a step, with taps named by their element's label or id. stop writes the file and returns its path and step count. Replay it with device_run_flow.",
            "annotations": { "readOnlyHint": false, "destructiveHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "action": { "type": "string", "enum": ["start", "stop"] },
                    "name": { "type": "string", "pattern": "^[A-Za-z0-9_-]{1,64}$", "description": "The flow's file name without .yaml; start only." }
                },
                "required": ["udid", "action"]
            }
        }),
        json!({
            "name": "device_set_route",
            "description": format!("Move the device's simulated location along a route at a constant speed, from waypoints or a GPX file (its track, else route, else waypoints); it stays at the last point when it ends. It replaces a fixed location; device_set_location with clear stops it. iOS simulators need iOS 17 or later. Returns the point count, the length in km and the duration in seconds. {DEVICE_DRIVING_NOTE}"),
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "udid": udid,
                    "waypoints": {
                        "type": "array", "minItems": 2, "maxItems": 10000,
                        "items": {
                            "type": "object",
                            "properties": {
                                "latitude": { "type": "number", "minimum": -90, "maximum": 90 },
                                "longitude": { "type": "number", "minimum": -180, "maximum": 180 }
                            },
                            "required": ["latitude", "longitude"]
                        }
                    },
                    "gpx_path": { "type": "string", "minLength": 1, "maxLength": 4096, "description": "A .gpx file, relative to the worktree root or absolute." },
                    "speed_kmh": { "type": "number", "minimum": 1, "maximum": 500, "description": "Defaults to 30." }
                },
                "required": ["udid"]
            }
        }),
    ]
}

/// The orientations `device_rotate` turns a simulator to.
const DEVICE_ORIENTATIONS: &[&str] = &["portrait", "landscape_left", "landscape_right", "portrait_upside_down"];

/// The longest `device_type` text accepted.
const DEVICE_TYPE_MAX_BYTES: usize = 4096;

/// simctl's text sizes, smallest first.
const DEVICE_COLOR_FILTERS: &[&str] = &["none", "grayscale", "red-green", "green-red", "blue-yellow"];
const DEVICE_LIQUID_GLASS: &[&str] = &["clear", "tinted"];
const DEVICE_TEXT_SIZES: &[&str] = &[
    "extra-small",
    "small",
    "medium",
    "large",
    "extra-large",
    "extra-extra-large",
    "extra-extra-extra-large",
    "accessibility-medium",
    "accessibility-large",
    "accessibility-extra-large",
    "accessibility-extra-extra-large",
    "accessibility-extra-extra-extra-large",
];

/// simctl privacy's services.
const DEVICE_PRIVACY_SERVICES: &[&str] = &[
    "all",
    "calendar",
    "contacts-limited",
    "contacts",
    "location",
    "location-always",
    "photos-add",
    "photos",
    "media-library",
    "microphone",
    "motion",
    "reminders",
    "siri",
];

/// The largest push payload simctl delivers.
const DEVICE_PUSH_MAX_BYTES: usize = 4096;

/// The input schema shared by the actions that operate a window and return a
/// fresh read of it.
fn computer_action_schema(extra: Value, required: &[&str]) -> Value {
    let mut properties = serde_json::Map::new();
    properties.insert(
        "window_id".into(),
        json!({ "type": "integer", "minimum": 0, "maximum": 4294967295u64, "description": "A window_id from computer_apps." }),
    );
    if let Value::Object(extra) = extra {
        properties.extend(extra);
    }
    properties.insert(
        "query".into(),
        json!({ "type": "string", "maxLength": 256, "description": "Optional text filter on the returned elements' role, title and value." }),
    );
    properties.insert(
        "limit".into(),
        json!({ "type": "integer", "minimum": 1, "maximum": 3000, "description": "Maximum elements returned. Default: 100." }),
    );
    properties.insert(
        "max_depth".into(),
        json!({ "type": "integer", "minimum": 1, "maximum": 32, "description": "Maximum depth of the returned elements' tree, at most 32. Default: 12, or 32 when query is given." }),
    );
    properties.insert(
        "include_screenshot".into(),
        json!({ "type": "boolean", "description": "Also return a screenshot of the window afterwards. Default: false." }),
    );
    let mut required = required.to_vec();
    required.insert(0, "window_id");
    json!({ "type": "object", "properties": properties, "required": required })
}

/// The most steps one `computer_steps` call may hold.
const COMPUTER_MAX_STEPS: usize = 12;

/// The most titles a menu `path` or `list` may hold, and the bytes of each.
const COMPUTER_MENU_MAX_TITLES: usize = 7;
const COMPUTER_MENU_TITLE_MAX_BYTES: usize = 256;

fn computer_menu_titles_property(min_items: usize, description: &str) -> Value {
    json!({
        "type": "array",
        "items": { "type": "string", "minLength": 1, "maxLength": COMPUTER_MENU_TITLE_MAX_BYTES },
        "minItems": min_items,
        "maxItems": COMPUTER_MENU_MAX_TITLES,
        "description": description
    })
}

/// One `computer_steps` step: `action` and the union of the actions' keys.
fn computer_step_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "action": { "type": "string", "enum": ["click", "type", "key", "scroll", "wait", "menu"] },
            "ref": computer_ref_property("click, type, scroll: the element to act on."),
            "x": computer_pixel_property("click, scroll: pixels from the left edge of the latest screenshot. Use with y."),
            "y": computer_pixel_property("click, scroll: pixels from the top edge of the latest screenshot. Use with x."),
            "find": { "type": "string", "minLength": 1, "maxLength": 256, "description": "click, type, scroll: text of the element to act on, instead of ref or x and y." },
            "button": { "type": "string", "enum": ["left", "right"], "description": "click. Default: left." },
            "count": { "type": "integer", "minimum": 1, "maximum": 2, "description": "click: 2 double-clicks. Default: 1." },
            "text": { "type": "string", "minLength": 1, "maxLength": 10000, "description": "type: the text to type (at most 40000 UTF-8 bytes)." },
            "mode": { "type": "string", "enum": ["insert", "replace"], "description": "type: replace sets the element's whole value and needs ref or find. Default: insert." },
            "keys": { "type": "string", "minLength": 1, "maxLength": 64, "description": "key: a key or chord, for example `cmd+s`." },
            "dx": { "type": "integer", "minimum": -100, "maximum": 100, "description": "scroll: horizontal lines. Default: 0." },
            "dy": { "type": "integer", "minimum": -100, "maximum": 100, "description": "scroll: vertical lines. Default: 0. dx and dy are not both 0." },
            "delivery": computer_delivery_property(),
            "query": { "type": "string", "minLength": 1, "maxLength": 256, "description": "wait: text to look for in element role, title and value." },
            "condition": { "type": "string", "enum": ["appear", "disappear"], "description": "wait. Default: appear." },
            "timeout_ms": { "type": "integer", "minimum": 100, "maximum": 5000, "description": "wait. Default: 5000." },
            "path": computer_menu_titles_property(1, "menu: titles from the menu bar down to the item, or the item's title alone.")
        },
        "required": ["action"]
    })
}

fn computer_ref_property(description: &str) -> Value {
    json!({ "type": "string", "pattern": "^e[1-9][0-9]{0,4}$", "description": format!("{description} An element ref such as `e12`.") })
}

fn computer_pixel_property(description: &str) -> Value {
    json!({ "type": "number", "minimum": 0, "maximum": 100000, "description": description })
}

fn computer_delivery_property() -> Value {
    json!({ "type": "string", "enum": ["background", "direct"], "description": "background posts to the app without touching the user's focus; it may change the target app's key window, and activates the app briefly when that window can't be made key. direct briefly activates the app and is refused while the user is active. Default: background. The result's `delivery` reports how the input went: ax, background or activation." })
}

fn computer_drag_delivery_property() -> Value {
    json!({ "type": "string", "enum": ["background", "direct"], "description": "background drags inside the app without touching the user's focus or cursor when the drag can stay there, and in the front otherwise (see the tool's description); it may change the target app's key window. direct always drags in the front. Default: background. The result's `delivery` reports how the drag went: background or activation." })
}

fn preview_tool_definitions() -> Vec<Value> {
    vec![
        json!({
            "name": "preview_list",
            "description": "List open web previews in Alas as versioned JSON. Read-only.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": { "type": "object", "properties": {} }
        }),
        json!({
            "name": "preview_open",
            "description": "Open or focus a web preview in Alas. May navigate to an external URL or configured script endpoint.",
            "annotations": { "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "url": { "type": "string", "description": "Optional URL to open. Mutually exclusive with script_key." },
                    "script_key": { "type": "string", "description": "Optional configured preview endpoint key. Mutually exclusive with url." }
                }
            }
        }),
        json!({
            "name": "preview_navigate",
            "description": "Navigate an existing Alas web preview. This can trigger external side effects from page loading.",
            "annotations": { "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "url": { "type": "string" }
                },
                "required": ["preview_id", "url"]
            }
        }),
        simple_preview_tool(
            "preview_reload",
            "Reload an Alas web preview. Page loading can trigger external side effects.",
        ),
        simple_preview_tool(
            "preview_back",
            "Move an Alas web preview backward in history. Navigation can trigger external side effects.",
        ),
        simple_preview_tool(
            "preview_forward",
            "Move an Alas web preview forward in history. Navigation can trigger external side effects.",
        ),
        json!({
            "name": "preview_inspect",
            "description": "Inspect bounded main-frame DOM metadata from an Alas web preview. Password and file inputs are not read.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "selector": { "type": "string", "description": "Optional CSS selector. Defaults to interactive elements." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 100, "description": "Default: 50." }
                },
                "required": ["preview_id"]
            }
        }),
        json!({
            "name": "preview_capture",
            "description": "Capture a PNG screenshot from an Alas web preview. Returns native MCP image content plus JSON metadata.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "element_id": { "type": "string", "description": "Optional inspected element reference. Mutually exclusive with region." },
                    "region": {
                        "type": "object",
                        "properties": {
                            "x": { "type": "number" },
                            "y": { "type": "number" },
                            "width": { "type": "number", "exclusiveMinimum": 0 },
                            "height": { "type": "number", "exclusiveMinimum": 0 }
                        },
                        "required": ["x", "y", "width", "height"]
                    }
                },
                "required": ["preview_id"]
            }
        }),
        json!({
            "name": "preview_console",
            "description": "Read console metadata from an Alas web preview; optionally clear stored entries after returning them. By default this is read-only, but clear resets stored history.",
            "annotations": { "readOnlyHint": false, "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "clear": { "type": "boolean", "description": "Return current console metadata, then clear stored entries. This is destructive." }
                },
                "required": ["preview_id"]
            }
        }),
        json!({
            "name": "preview_click",
            "description": "Click an inspected element in an Alas web preview using DOM interaction. Trusted user gestures are unsupported and page code may have external side effects.",
            "annotations": { "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "element_id": { "type": "string" }
                },
                "required": ["preview_id", "element_id"]
            }
        }),
        json!({
            "name": "preview_type",
            "description": "Type text into an inspected element in an Alas web preview using DOM interaction. Trusted user gestures are unsupported; file inputs cannot be populated.",
            "annotations": { "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "element_id": { "type": "string" },
                    "text": { "type": "string", "maxLength": 10000 },
                    "append": { "type": "boolean", "description": "Default: false." }
                },
                "required": ["preview_id", "element_id", "text"]
            }
        }),
        json!({
            "name": "preview_scroll",
            "description": "Scroll an Alas web preview by CSS pixel deltas. Scrolling can trigger page side effects such as lazy loading.",
            "annotations": { "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "x": { "type": "number", "minimum": -100000, "maximum": 100000 },
                    "y": { "type": "number", "minimum": -100000, "maximum": 100000 }
                },
                "required": ["preview_id", "x", "y"]
            }
        }),
        json!({
            "name": "preview_resize",
            "description": "Set the size an Alas web preview's page lays out at, in CSS pixels, to test responsive layouts: for example 390x844 (phone), 820x1180 (tablet), 1280x800 (laptop), 1920x1080 (desktop). Or pass fill to follow the pane again. The user's tab shows the same page and changes too. A size larger than the pane is scaled to fit on screen; the page still lays out at full size. Sizes only: this does not emulate touch input, pixel density, or a device's user agent. Returns once the page has re-laid out, with the size it sees in `viewport`; capture and other tools then use it. `viewport.layout_width` is the width media queries use, which is narrower on a scrolling page if the Mac shows classic scrollbars.",
            "annotations": { "destructiveHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "width": { "type": "integer", "minimum": 200, "maximum": 4096, "description": "Requires height." },
                    "height": { "type": "integer", "minimum": 200, "maximum": 4096, "description": "Requires width." },
                    "fill": { "type": "boolean", "description": "Follow the pane's size. Mutually exclusive with width and height." }
                },
                "required": ["preview_id"]
            }
        }),
        json!({
            "name": "preview_wait",
            "description": "Wait for loaded state or selector visibility in an Alas web preview. Deadlines are bounded.",
            "annotations": { "readOnlyHint": true },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "preview_id": { "type": "string" },
                    "condition": { "type": "string", "enum": ["loaded", "visible", "hidden"] },
                    "selector": { "type": "string", "description": "Required for visible/hidden; forbidden for loaded." },
                    "timeout_ms": { "type": "integer", "minimum": 1, "maximum": 20000, "description": "Default: 5000." }
                },
                "required": ["preview_id", "condition"]
            }
        }),
        json!({
            "name": "preview_cancel",
            "description": "Cancel the active operation for this preview owner without closing the tab.",
            "annotations": { "destructiveHint": true },
            "inputSchema": {
                "type": "object",
                "properties": { "preview_id": { "type": "string" } },
                "required": ["preview_id"]
            }
        }),
    ]
}

fn simple_preview_tool(name: &str, description: &str) -> Value {
    json!({
        "name": name,
        "description": description,
        "annotations": { "destructiveHint": true },
        "inputSchema": {
            "type": "object",
            "properties": { "preview_id": { "type": "string" } },
            "required": ["preview_id"]
        }
    })
}

fn is_headless_hidden(name: &str) -> bool {
    name.starts_with("workspace_")
        || name.starts_with("preview_")
        || name.starts_with("computer_")
        || name.starts_with("vm_")
        || name.starts_with("device_")
        || matches!(name, "open" | "worktree_switch")
}

fn is_workspace_tool(name: &str) -> bool {
    name.starts_with("workspace_")
        || name.starts_with("preview_")
        || matches!(name, "session_read" | "visual_show" | "artifact_publish")
}

/// Translate a tool call into the CLI command it mirrors. Relative `open`
/// paths absolutize against the injected worktree dir — never the process
/// cwd, which the agent controls.
pub fn command_for_tool(name: &str, args: &Value, worktree_dir: &str) -> Result<Command, String> {
    match name {
        "open" => {
            let singular = match args.get("path") {
                None => None,
                Some(Value::String(path)) if !path.trim().is_empty() => Some(path.as_str()),
                Some(Value::String(_)) => return Err("open path must be non-empty".into()),
                Some(_) => return Err("open path must be a string".into()),
            };
            if singular.is_some() && args.get("paths").is_some() {
                return Err("open accepts either 'path' or 'paths', not both".into());
            }
            let base = std::path::Path::new(worktree_dir);
            let resolved = if let Some(path) = singular {
                vec![alas_client::absolutize(base, path)]
            } else {
                let paths = args
                    .get("paths")
                    .and_then(Value::as_array)
                    .ok_or("open requires 'path' or a 'paths' array")?;
                if paths.is_empty() {
                    return Err("open requires at least one path".into());
                }
                paths
                    .iter()
                    .map(|path| {
                        let path = path.as_str().ok_or("open paths must be strings")?;
                        if path.trim().is_empty() {
                            return Err("open paths must be non-empty".into());
                        }
                        Ok(alas_client::absolutize(base, path))
                    })
                    .collect::<Result<Vec<_>, String>>()?
            };
            let line = args.get("line").and_then(Value::as_u64);
            let end_line = args.get("end_line").and_then(Value::as_u64);
            if args.get("line").is_some_and(|_| line.is_none())
                || args.get("end_line").is_some_and(|_| end_line.is_none())
                || line == Some(0)
                || end_line == Some(0)
            {
                return Err("open line targets must be positive integers".into());
            }
            if let Some(line) = line {
                if resolved.len() != 1 {
                    return Err("open line targets require exactly one path".into());
                }
                if end_line.is_some_and(|end| end < line) {
                    return Err("open 'end_line' must be greater than or equal to 'line'".into());
                }
                return Ok(Command::OpenAt {
                    path: resolved.into_iter().next().ok_or("open requires a path")?,
                    line,
                    end_line,
                });
            }
            if end_line.is_some() {
                return Err("open 'end_line' requires 'line'".into());
            }
            Ok(Command::Open { paths: resolved })
        }
        "notify" => {
            let level = optional_string(args, "level");
            if let Some(level) = &level {
                if level != "info" && level != "attention" {
                    return Err("notify 'level' must be 'info' or 'attention'".into());
                }
            }
            Ok(Command::Notify {
                body: required_string(args, "body")?,
                title: optional_string(args, "title"),
                level,
            })
        }
        "agent_list" => Ok(Command::AgentList {
            worktree: optional_non_blank_string(args, "worktree")?,
            peer: optional_non_blank_string(args, "peer")?,
        }),
        "session_list" => Ok(Command::SessionList),
        "session_new" => {
            let worktree = optional_non_blank_string(args, "worktree")?;
            let agent = optional_non_blank_string(args, "agent")?;
            let model = optional_non_blank_string(args, "model")?;
            let reasoning = optional_non_blank_string(args, "reasoning")?;
            let role = optional_non_blank_string(args, "role")?;
            let peer = optional_non_blank_string(args, "peer")?;
            let project = optional_non_blank_string(args, "project")?;
            let new_worktree = match args.get("new_worktree") {
                None => None,
                Some(Value::Object(new_worktree)) => {
                    let branch = required_object_string(new_worktree, "branch", "new_worktree")?;
                    let base = optional_object_string(new_worktree, "base", "new_worktree")?;
                    Some((branch, base))
                }
                Some(_) => return Err("session_new 'new_worktree' must be an object".into()),
            };
            if worktree.is_some() && new_worktree.is_some() {
                return Err(
                    "session_new accepts either 'worktree' or 'new_worktree', not both".into(),
                );
            }
            let worktree = match (worktree, new_worktree) {
                (Some(worktree), None) => alas_client::SessionWorktreeTarget::Existing { worktree },
                (None, Some((branch, base))) => {
                    alas_client::SessionWorktreeTarget::New { branch, base }
                }
                (None, None) => alas_client::SessionWorktreeTarget::Current,
                (Some(_), Some(_)) => unreachable!("mutual exclusion checked above"),
            };
            Ok(Command::SessionNew {
                prompt: required_string(args, "prompt")?,
                agent,
                worktree,
                model,
                reasoning,
                role,
                peer,
                project,
            })
        }
        "visual_show" => visual_show_command(args),
        "artifact_publish" => artifact_publish_command(args),
        "session_send" => Ok(Command::SessionSend {
            session_id: required_string(args, "session_id")?,
            prompt: required_string(args, "prompt")?,
        }),
        "session_report" => Ok(Command::SessionReport {
            result: required_string(args, "result")?,
            failed: match args.get("outcome").and_then(Value::as_str) {
                None | Some("done") => false,
                Some("failed") => true,
                Some(_) => return Err("session_report 'outcome' must be done or failed".into()),
            },
        }),
        "session_read" => Ok(Command::SessionRead {
            session_id: required_non_blank_string(args, "session_id")?,
            offset: optional_bounded_u64(args, "offset", 0, u64::MAX)?,
            limit: optional_bounded_u64(args, "limit", 1, 100)?,
            max_chars: optional_bounded_u64(args, "max_chars", 1, 100_000)?,
        }),
        "session_search" => Ok(Command::SessionSearch {
            query: required_non_blank_string(args, "query")?,
            limit: optional_bounded_u64(args, "limit", 1, 100)?,
        }),
        "session_wait" => {
            let ids = args
                .get("session_ids")
                .and_then(Value::as_array)
                .filter(|ids| (1..=20).contains(&ids.len()))
                .ok_or("session_wait requires a 'session_ids' array of 1 to 20 ids")?;
            let session_ids = ids
                .iter()
                .map(|id| {
                    id.as_str()
                        .map(str::trim)
                        .filter(|id| !id.is_empty())
                        .map(str::to_string)
                        .ok_or_else(|| {
                            "session_wait 'session_ids' must be non-empty strings".to_string()
                        })
                })
                .collect::<Result<Vec<_>, String>>()?;
            Ok(Command::SessionWait {
                session_ids,
                timeout_ms: optional_bounded_u64(args, "timeout_ms", 1, 20_000)?,
            })
        }
        "session_interrupt" => Ok(Command::SessionInterrupt {
            session_id: required_non_blank_string(args, "session_id")?,
        }),
        "worktree_list" => Ok(Command::WtList),
        "worktree_switch" => Ok(Command::WtSwitch {
            target: required_string(args, "target")?,
        }),
        "worktree_new" => Ok(Command::WtNew {
            branch: required_string(args, "branch")?,
            base: optional_string(args, "base"),
        }),
        "worktree_delete" => Ok(Command::WtDelete {
            target: required_string(args, "target")?,
            force: args.get("force").and_then(Value::as_bool).unwrap_or(false),
            keep_branch: args
                .get("keep_branch")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        }),
        "review" => Ok(Command::Review {
            target: review_target(args)?,
            worktree: optional_non_blank_string(args, "worktree")?,
        }),
        "review_comments" => {
            let state = optional_string(args, "state");
            if let Some(state) = &state {
                if !["active", "resolved", "dismissed", "all"].contains(&state.as_str()) {
                    return Err(
                        "review_comments 'state' must be one of active|resolved|dismissed|all"
                            .into(),
                    );
                }
            }
            Ok(Command::ReviewComments {
                session_id: optional_string(args, "session_id"),
                state,
            })
        }
        "review_reply" => Ok(Command::ReviewReply {
            comment_id: required_string(args, "comment_id")?,
            body: required_string(args, "body")?,
        }),
        "review_resolve" => {
            let reopen = match optional_string(args, "state").as_deref() {
                None | Some("resolved") => false,
                Some("active") => true,
                Some(_) => {
                    return Err("review_resolve 'state' must be 'resolved' or 'active'".into());
                }
            };
            Ok(Command::ReviewResolve {
                comment_id: required_string(args, "comment_id")?,
                reply: optional_string(args, "reply"),
                reopen,
            })
        }
        "review_comment_add" => {
            let start_line = args
                .get("start_line")
                .and_then(Value::as_u64)
                .filter(|line| *line >= 1)
                .ok_or("review_comment_add requires an integer 'start_line' >= 1")?;
            let end_line = match args.get("end_line") {
                None | Some(Value::Null) => None,
                Some(value) => Some(
                    value
                        .as_u64()
                        .filter(|line| *line >= start_line)
                        .ok_or("review_comment_add 'end_line' must be an integer >= start_line")?,
                ),
            };
            let side = optional_string(args, "side");
            if let Some(side) = &side {
                if side != "old" && side != "new" {
                    return Err("review_comment_add 'side' must be 'old' or 'new'".into());
                }
            }
            Ok(Command::ReviewCommentAdd {
                path: required_string(args, "path")?,
                start_line,
                end_line,
                side,
                body: required_string(args, "body")?,
                session_id: optional_string(args, "session_id"),
            })
        }
        "review_finish" => {
            let verdict = optional_string(args, "verdict");
            if let Some(verdict) = &verdict {
                if !["approve", "request_changes", "comment"].contains(&verdict.as_str()) {
                    return Err(
                        "review_finish 'verdict' must be approve, request_changes, or comment"
                            .into(),
                    );
                }
            }
            Ok(Command::ReviewFinish {
                session_id: optional_string(args, "session_id"),
                verdict,
                summary: optional_string(args, "summary"),
            })
        }
        "pr_create" => Ok(Command::PrCreate {
            title: required_string(args, "title")?,
            body: required_string(args, "body")?,
            draft: optional_bool(args, "draft")?.unwrap_or(false),
            base: match args.get("base") {
                None | Some(Value::Null) | Some(Value::String(_)) => optional_string(args, "base"),
                Some(_) => return Err("base must be a string".into()),
            },
        }),
        "pr_status" => Ok(Command::PrStatus),
        "stack_ship" => Ok(Command::StackShip),
        "workspace_list" => Ok(Command::WorkspaceList),
        "workspace_show" => Ok(Command::WorkspaceShow {
            checkout_id: required_uuid(args, "checkout_id")?,
        }),
        "workspace_switch" => Ok(Command::WorkspaceSwitch {
            checkout_id: required_uuid(args, "checkout_id")?,
        }),
        "workspace_focus" => Ok(Command::WorkspaceFocus {
            checkout_id: required_uuid(args, "checkout_id")?,
            member_id: required_uuid(args, "member_id")?,
        }),
        "computer_apps" => {
            reject_arguments(args, name, &["vm"])?;
            Ok(Command::Computer(
                alas_client::ComputerCommand::Apps { call_id: None },
                optional_vm(args)?,
            ))
        }
        "computer_screenshot" => {
            reject_arguments(args, name, &["window_id", "vm"])?;
            Ok(Command::Computer(
                alas_client::ComputerCommand::Screenshot {
                    window_id: required_window_id(args)?,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_inspect" => {
            reject_arguments(
                args,
                name,
                &["window_id", "query", "limit", "max_depth", "vm"],
            )?;
            let query = optional_limited_string(args, "query", 256)?;
            // A query searches as deep as a read may go, as on input actions.
            let default_depth = if query.is_some() { 32 } else { 12 };
            Ok(Command::Computer(
                alas_client::ComputerCommand::Inspect {
                    window_id: required_window_id(args)?,
                    limit: optional_bounded_u64(args, "limit", 1, 3000)?.unwrap_or(300),
                    max_depth: optional_bounded_u64(args, "max_depth", 1, 32)?
                        .unwrap_or(default_depth),
                    query,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_click" => {
            reject_arguments(
                args,
                name,
                &[
                    "window_id",
                    "ref",
                    "x",
                    "y",
                    "button",
                    "count",
                    "delivery",
                    "query",
                    "limit",
                    "max_depth",
                    "include_screenshot",
                    "vm",
                ],
            )?;
            let button = optional_enum(args, "button", &["left", "right"])?.unwrap_or("left");
            Ok(Command::Computer(
                alas_client::ComputerCommand::Click {
                    window_id: required_window_id(args)?,
                    target: computer_target(args, "ref", "x", "y")?,
                    button: button.into(),
                    count: optional_bounded_u64(args, "count", 1, 2)?.unwrap_or(1),
                    direct: computer_direct(args)?,
                    post: computer_post(args)?,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_type" => {
            reject_arguments(
                args,
                name,
                &[
                    "window_id",
                    "text",
                    "ref",
                    "mode",
                    "delivery",
                    "query",
                    "limit",
                    "max_depth",
                    "include_screenshot",
                    "vm",
                ],
            )?;
            let element = optional_computer_ref(args, "ref")?;
            let replace = optional_enum(args, "mode", &["insert", "replace"])? == Some("replace");
            if replace && element.is_none() {
                return Err("mode replace needs a ref".into());
            }
            Ok(Command::Computer(
                alas_client::ComputerCommand::Type {
                    window_id: required_window_id(args)?,
                    text: required_computer_text(args)?,
                    element,
                    replace,
                    direct: computer_direct(args)?,
                    post: computer_post(args)?,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_key" => {
            reject_arguments(
                args,
                name,
                &[
                    "window_id",
                    "keys",
                    "delivery",
                    "query",
                    "limit",
                    "max_depth",
                    "include_screenshot",
                    "vm",
                ],
            )?;
            let keys = required_computer_keys(args)?;
            Ok(Command::Computer(
                alas_client::ComputerCommand::Key {
                    window_id: required_window_id(args)?,
                    keys,
                    direct: computer_direct(args)?,
                    post: computer_post(args)?,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_scroll" => {
            reject_arguments(
                args,
                name,
                &[
                    "window_id",
                    "ref",
                    "x",
                    "y",
                    "dx",
                    "dy",
                    "delivery",
                    "query",
                    "limit",
                    "max_depth",
                    "include_screenshot",
                    "vm",
                ],
            )?;
            let (dx, dy) = computer_scroll_delta(args)?;
            Ok(Command::Computer(
                alas_client::ComputerCommand::Scroll {
                    window_id: required_window_id(args)?,
                    target: computer_target(args, "ref", "x", "y")?,
                    dx,
                    dy,
                    direct: computer_direct(args)?,
                    post: computer_post(args)?,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_drag" => {
            reject_arguments(
                args,
                name,
                &[
                    "window_id",
                    "ref",
                    "x",
                    "y",
                    "to_window_id",
                    "to_ref",
                    "to_x",
                    "to_y",
                    "modifiers",
                    "delivery",
                    "query",
                    "limit",
                    "max_depth",
                    "include_screenshot",
                    "vm",
                ],
            )?;
            let modifiers = match args.get("modifiers") {
                None | Some(Value::Null) => Vec::new(),
                Some(Value::Array(items)) => items
                    .iter()
                    .map(Value::as_str)
                    .collect::<Option<Vec<_>>>()
                    .and_then(alas_client::computer_drag_modifiers)
                    .ok_or_else(|| {
                        format!(
                            "modifiers must list each of {} at most once",
                            alas_client::COMPUTER_DRAG_MODIFIERS.join(", ")
                        )
                    })?,
                Some(_) => {
                    return Err(format!(
                        "modifiers must list each of {} at most once",
                        alas_client::COMPUTER_DRAG_MODIFIERS.join(", ")
                    ));
                }
            };
            Ok(Command::Computer(
                alas_client::ComputerCommand::Drag {
                    window_id: required_window_id(args)?,
                    from: computer_target(args, "ref", "x", "y")?,
                    to_window_id: optional_bounded_u64(args, "to_window_id", 0, u32::MAX.into())?
                        .map(|value| value as u32),
                    to: computer_target(args, "to_ref", "to_x", "to_y")?,
                    modifiers,
                    direct: computer_direct(args)?,
                    post: computer_post(args)?,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_open_app" => {
            reject_arguments(args, name, &["name", "bundle_id", "vm"])?;
            let app_name = optional_limited_string_raw(args, "name", 256)?;
            let bundle_id = optional_limited_string_raw(args, "bundle_id", 256)?;
            if app_name.is_some() == bundle_id.is_some() {
                return Err("computer_open_app needs exactly one of name or bundle_id".into());
            }
            Ok(Command::Computer(
                alas_client::ComputerCommand::OpenApp {
                    name: app_name,
                    bundle_id,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_wait" => {
            reject_arguments(
                args,
                name,
                &[
                    "window_id",
                    "query",
                    "condition",
                    "timeout_ms",
                    "limit",
                    "vm",
                ],
            )?;
            let query = optional_limited_string_raw(args, "query", 256)?
                .ok_or_else(|| "query is required".to_string())?;
            Ok(Command::Computer(
                alas_client::ComputerCommand::Wait {
                    window_id: required_window_id(args)?,
                    query,
                    disappear: optional_enum(args, "condition", &["appear", "disappear"])?
                        == Some("disappear"),
                    timeout_ms: optional_bounded_u64(args, "timeout_ms", 100, 20000)?
                        .unwrap_or(5000),
                    limit: optional_bounded_u64(args, "limit", 1, 3000)?.unwrap_or(100),
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_steps" => {
            reject_arguments(
                args,
                name,
                &["window_id", "steps", "include_screenshot", "vm"],
            )?;
            Ok(Command::Computer(
                alas_client::ComputerCommand::Steps {
                    window_id: required_window_id(args)?,
                    steps: computer_steps(args)?,
                    include_screenshot: optional_bool(args, "include_screenshot")?
                        .unwrap_or(false),
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "computer_menu" => {
            const PRESS_ONLY: [&str; 4] = ["limit", "query", "max_depth", "include_screenshot"];
            reject_arguments(
                args,
                name,
                &[
                    "window_id",
                    "path",
                    "list",
                    "query",
                    "limit",
                    "max_depth",
                    "include_screenshot",
                    "vm",
                ],
            )?;
            let path = optional_computer_menu_titles(args, "path", 1)?;
            let list = optional_computer_menu_titles(args, "list", 0)?;
            if path.is_some() == list.is_some() {
                return Err("computer_menu needs exactly one of path or list".into());
            }
            if list.is_some() {
                let given = |key: &&str| !matches!(args.get(*key), None | Some(Value::Null));
                if let Some(key) = PRESS_ONLY.iter().find(|key| given(key)) {
                    return Err(format!("computer_menu does not accept '{key}' with list"));
                }
            }
            Ok(Command::Computer(
                alas_client::ComputerCommand::Menu {
                    window_id: required_window_id(args)?,
                    path,
                    list,
                    post: computer_post(args)?,
                    call_id: None,
                },
                optional_vm(args)?,
            ))
        }
        "vm_run" => {
            reject_arguments(args, name, &["command", "timeout_seconds", "vm"])?;
            let command = optional_limited_string_raw(args, "command", VM_RUN_COMMAND_MAX_BYTES)?
                .ok_or_else(|| "command is required".to_string())?;
            Ok(Command::VmRun {
                command,
                timeout_seconds: optional_bounded_u64(args, "timeout_seconds", 1, 600)?
                    .map(|seconds| seconds as u32),
                vm: optional_vm(args)?,
            })
        }
        "vm_status" => {
            reject_arguments(args, name, &["vm"])?;
            Ok(Command::VmStatus {
                vm: optional_vm(args)?,
            })
        }
        "device_list" => {
            reject_arguments(args, name, &[])?;
            Ok(Command::Device(alas_client::DeviceCommand::List))
        }
        "device_open" => {
            reject_arguments(args, name, &["udid"])?;
            Ok(Command::Device(alas_client::DeviceCommand::Open {
                udid: required_limited_string(args, "udid", 64)?,
            }))
        }
        "device_snapshot" => {
            reject_arguments(args, name, &["udid", "query", "limit"])?;
            Ok(Command::Device(alas_client::DeviceCommand::Snapshot {
                udid: required_limited_string(args, "udid", 64)?,
                query: optional_limited_string(args, "query", 256)?,
                limit: optional_bounded_u64(args, "limit", 1, 1000)?.unwrap_or(200),
            }))
        }
        "device_screenshot" => {
            reject_arguments(args, name, &["udid"])?;
            Ok(Command::Device(alas_client::DeviceCommand::Screenshot {
                udid: required_limited_string(args, "udid", 64)?,
            }))
        }
        "device_tap" => {
            reject_arguments(args, name, &["udid", "ref", "x", "y", "include_screenshot", "diff"])?;
            Ok(Command::Device(alas_client::DeviceCommand::Tap {
                udid: required_limited_string(args, "udid", 64)?,
                target: device_target(args)?,
                include_screenshot: optional_bool(args, "include_screenshot")?.unwrap_or(false),
                diff: optional_bool(args, "diff")?.unwrap_or(true),
            }))
        }
        "device_swipe" => {
            reject_arguments(
                args,
                name,
                &[
                    "udid",
                    "direction",
                    "from_x",
                    "from_y",
                    "to_x",
                    "to_y",
                    "duration_ms",
                    "include_screenshot",
                    "diff",
                ],
            )?;
            Ok(Command::Device(alas_client::DeviceCommand::Swipe {
                udid: required_limited_string(args, "udid", 64)?,
                gesture: device_swipe(args)?,
                duration_ms: optional_bounded_u64(args, "duration_ms", 50, 5000)?.unwrap_or(300),
                include_screenshot: optional_bool(args, "include_screenshot")?.unwrap_or(false),
                diff: optional_bool(args, "diff")?.unwrap_or(true),
            }))
        }
        "device_type" => {
            reject_arguments(args, name, &["udid", "text", "include_screenshot", "diff"])?;
            let text = match args.get("text") {
                Some(Value::String(text)) if !text.is_empty() && text.len() <= DEVICE_TYPE_MAX_BYTES => {
                    text.clone()
                }
                _ => {
                    return Err(format!(
                        "text must be a non-empty string of at most {DEVICE_TYPE_MAX_BYTES} bytes"
                    ))
                }
            };
            Ok(Command::Device(alas_client::DeviceCommand::Type {
                udid: required_limited_string(args, "udid", 64)?,
                text,
                include_screenshot: optional_bool(args, "include_screenshot")?.unwrap_or(false),
                diff: optional_bool(args, "diff")?.unwrap_or(true),
            }))
        }
        "device_button" => {
            reject_arguments(args, name, &["udid", "name", "include_screenshot", "diff"])?;
            let button = optional_enum(args, "name", DEVICE_BUTTONS)?
                .ok_or_else(|| "missing required argument 'name'".to_string())?;
            Ok(Command::Device(alas_client::DeviceCommand::Button {
                udid: required_limited_string(args, "udid", 64)?,
                name: button.to_string(),
                include_screenshot: optional_bool(args, "include_screenshot")?.unwrap_or(false),
                diff: optional_bool(args, "diff")?.unwrap_or(true),
            }))
        }
        "device_install" => {
            reject_arguments(args, name, &["udid", "app_path"])?;
            let app_path = required_limited_string(args, "app_path", 4096)?;
            Ok(Command::Device(alas_client::DeviceCommand::Install {
                udid: required_limited_string(args, "udid", 64)?,
                app_path: alas_client::absolutize(std::path::Path::new(worktree_dir), &app_path),
            }))
        }
        "device_launch" => {
            reject_arguments(args, name, &["udid", "bundle_id", "diff"])?;
            Ok(Command::Device(alas_client::DeviceCommand::Launch {
                udid: required_limited_string(args, "udid", 64)?,
                bundle_id: required_limited_string(args, "bundle_id", 255)?,
                diff: optional_bool(args, "diff")?.unwrap_or(true),
            }))
        }
        "device_set_appearance" => {
            reject_arguments(args, name, &["udid", "appearance", "text_size", "increase_contrast"])?;
            let appearance = optional_enum(args, "appearance", &["light", "dark"])?.map(String::from);
            let text_size = optional_enum(args, "text_size", DEVICE_TEXT_SIZES)?.map(String::from);
            let increase_contrast = optional_bool(args, "increase_contrast")?;
            if appearance.is_none() && text_size.is_none() && increase_contrast.is_none() {
                return Err("pass at least one of appearance, text_size, increase_contrast".into());
            }
            Ok(Command::Device(alas_client::DeviceCommand::SetAppearance {
                udid: required_limited_string(args, "udid", 64)?,
                appearance,
                text_size,
                increase_contrast,
            }))
        }
        "device_set_accessibility" => {
            reject_arguments(
                args,
                name,
                &[
                    "udid",
                    "voiceover",
                    "reduce_motion",
                    "button_shapes",
                    "reduce_transparency",
                    "color_filter",
                    "liquid_glass",
                ],
            )?;
            let voiceover = optional_bool(args, "voiceover")?;
            let reduce_motion = optional_bool(args, "reduce_motion")?;
            let button_shapes = optional_bool(args, "button_shapes")?;
            let reduce_transparency = optional_bool(args, "reduce_transparency")?;
            let color_filter =
                optional_enum(args, "color_filter", DEVICE_COLOR_FILTERS)?.map(String::from);
            let liquid_glass =
                optional_enum(args, "liquid_glass", DEVICE_LIQUID_GLASS)?.map(String::from);
            if voiceover.is_none()
                && reduce_motion.is_none()
                && button_shapes.is_none()
                && reduce_transparency.is_none()
                && color_filter.is_none()
                && liquid_glass.is_none()
            {
                return Err("pass at least one of voiceover, reduce_motion, button_shapes, reduce_transparency, color_filter, liquid_glass".into());
            }
            Ok(Command::Device(alas_client::DeviceCommand::SetAccessibility {
                udid: required_limited_string(args, "udid", 64)?,
                voiceover,
                reduce_motion,
                button_shapes,
                reduce_transparency,
                color_filter,
                liquid_glass,
            }))
        }
        "device_set_network" => {
            reject_arguments(args, name, &["udid", "wifi", "data"])?;
            let wifi = optional_bool(args, "wifi")?;
            let data = optional_bool(args, "data")?;
            if wifi.is_none() && data.is_none() {
                return Err("pass at least one of wifi, data".into());
            }
            Ok(Command::Device(alas_client::DeviceCommand::SetNetwork {
                udid: required_limited_string(args, "udid", 64)?,
                wifi,
                data,
            }))
        }
        "device_clear_data" => {
            reject_arguments(args, name, &["udid", "bundle_id"])?;
            Ok(Command::Device(alas_client::DeviceCommand::ClearData {
                udid: required_limited_string(args, "udid", 64)?,
                bundle_id: required_limited_string(args, "bundle_id", 255)?,
            }))
        }
        "device_set_slim" => {
            reject_arguments(args, name, &["udid", "on"])?;
            Ok(Command::Device(alas_client::DeviceCommand::SetSlim {
                udid: required_limited_string(args, "udid", 64)?,
                on: optional_bool(args, "on")?.ok_or_else(|| "missing required argument 'on'".to_string())?,
            }))
        }
        "device_set_permission" => {
            reject_arguments(args, name, &["udid", "bundle_id", "service", "action"])?;
            let service = optional_enum(args, "service", DEVICE_PRIVACY_SERVICES)?
                .ok_or_else(|| "missing required argument 'service'".to_string())?;
            let action = optional_enum(args, "action", &["grant", "revoke", "reset"])?
                .ok_or_else(|| "missing required argument 'action'".to_string())?;
            Ok(Command::Device(alas_client::DeviceCommand::SetPermission {
                udid: required_limited_string(args, "udid", 64)?,
                bundle_id: required_limited_string(args, "bundle_id", 255)?,
                service: service.into(),
                action: action.into(),
            }))
        }
        "device_set_location" => {
            reject_arguments(args, name, &["udid", "latitude", "longitude", "clear"])?;
            let clear = optional_bool(args, "clear")?.unwrap_or(false);
            let location = match (args.get("latitude"), args.get("longitude"), clear) {
                (Some(_), Some(_), false) => Some((
                    required_bounded_f64(args, "latitude", -90.0, 90.0)?,
                    required_bounded_f64(args, "longitude", -180.0, 180.0)?,
                )),
                (None, None, true) => None,
                _ => return Err("pass latitude and longitude, or clear: true".into()),
            };
            Ok(Command::Device(alas_client::DeviceCommand::SetLocation {
                udid: required_limited_string(args, "udid", 64)?,
                location,
            }))
        }
        "device_push" => {
            reject_arguments(args, name, &["udid", "bundle_id", "payload"])?;
            let payload = args.get("payload").cloned().unwrap_or(Value::Null);
            let fits = payload.get("aps").is_some_and(Value::is_object)
                && serde_json::to_vec(&payload).is_ok_and(|bytes| bytes.len() <= DEVICE_PUSH_MAX_BYTES);
            if !payload.is_object() || !fits {
                return Err(format!(
                    "payload must be a JSON object with an 'aps' object, at most {DEVICE_PUSH_MAX_BYTES} bytes"
                ));
            }
            Ok(Command::Device(alas_client::DeviceCommand::Push {
                udid: required_limited_string(args, "udid", 64)?,
                bundle_id: required_limited_string(args, "bundle_id", 255)?,
                payload,
            }))
        }
        "device_open_url" => {
            reject_arguments(args, name, &["udid", "url", "diff"])?;
            let url = required_limited_string(args, "url", 4096)?;
            let has_scheme = url.split_once(':').is_some_and(|(scheme, _)| {
                scheme.starts_with(|c: char| c.is_ascii_alphabetic())
                    && scheme.chars().all(|c| c.is_ascii_alphanumeric() || "+-.".contains(c))
            });
            if !has_scheme {
                return Err("url must have a scheme, such as https: or myapp:".into());
            }
            Ok(Command::Device(alas_client::DeviceCommand::OpenUrl {
                udid: required_limited_string(args, "udid", 64)?,
                url,
                diff: optional_bool(args, "diff")?.unwrap_or(true),
            }))
        }
        "device_logs" => {
            reject_arguments(
                args,
                name,
                &["udid", "since_seconds", "bundle_id", "level", "include_apple", "query", "limit"],
            )?;
            Ok(Command::Device(alas_client::DeviceCommand::Logs {
                udid: required_limited_string(args, "udid", 64)?,
                since_seconds: optional_bounded_u64(args, "since_seconds", 1, 600)?.unwrap_or(60),
                bundle_id: optional_limited_string(args, "bundle_id", 255)?,
                level: optional_enum(args, "level", &["default", "info", "debug", "error"])?
                    .unwrap_or("default")
                    .into(),
                include_apple: optional_bool(args, "include_apple")?.unwrap_or(false),
                query: optional_limited_string(args, "query", 256)?,
                limit: optional_bounded_u64(args, "limit", 1, 1000)?.unwrap_or(200),
            }))
        }
        "device_clipboard" => {
            reject_arguments(args, name, &["udid", "text"])?;
            let text = match args.get("text") {
                None => None,
                Some(Value::String(text)) if text.len() <= 65536 => Some(text.clone()),
                _ => return Err("text must be a string of at most 65536 bytes".into()),
            };
            Ok(Command::Device(alas_client::DeviceCommand::Clipboard {
                udid: required_limited_string(args, "udid", 64)?,
                text,
            }))
        }
        "device_rotate" => {
            reject_arguments(args, name, &["udid", "orientation", "diff"])?;
            let orientation = optional_enum(args, "orientation", DEVICE_ORIENTATIONS)?
                .ok_or_else(|| "missing required argument 'orientation'".to_string())?;
            Ok(Command::Device(alas_client::DeviceCommand::Rotate {
                udid: required_limited_string(args, "udid", 64)?,
                orientation: orientation.into(),
                diff: optional_bool(args, "diff")?.unwrap_or(true),
            }))
        }
        "device_record" => {
            reject_arguments(args, name, &["udid", "action"])?;
            let action = optional_enum(args, "action", &["start", "stop"])?
                .ok_or_else(|| "missing required argument 'action'".to_string())?;
            Ok(Command::Device(alas_client::DeviceCommand::Record {
                udid: required_limited_string(args, "udid", 64)?,
                action: action.into(),
            }))
        }
        "device_run_flow" => {
            reject_arguments(args, name, &["udid", "path"])?;
            let path = required_limited_string(args, "path", 4096)?;
            Ok(Command::Device(alas_client::DeviceCommand::RunFlow {
                udid: required_limited_string(args, "udid", 64)?,
                path: alas_client::absolutize(std::path::Path::new(worktree_dir), &path),
            }))
        }
        "device_flow_record" => {
            reject_arguments(args, name, &["udid", "action", "name"])?;
            let action = optional_enum(args, "action", &["start", "stop"])?
                .ok_or_else(|| "missing required argument 'action'".to_string())?;
            let flow = optional_limited_string(args, "name", 64)?;
            let path = match (action, flow) {
                ("start", Some(flow)) => {
                    if !flow.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-') {
                        return Err("name may only use letters, digits, '_' and '-'".into());
                    }
                    Some(alas_client::absolutize(
                        std::path::Path::new(worktree_dir),
                        &format!(".maestro/{flow}.yaml"),
                    ))
                }
                ("start", None) => return Err("missing required argument 'name'".into()),
                (_, Some(_)) => return Err("name is only for start".into()),
                _ => None,
            };
            Ok(Command::Device(alas_client::DeviceCommand::FlowRecord {
                udid: required_limited_string(args, "udid", 64)?,
                path,
            }))
        }
        "device_set_route" => {
            reject_arguments(args, name, &["udid", "waypoints", "gpx_path", "speed_kmh"])?;
            let speed_kmh = match args.get("speed_kmh") {
                Some(_) => required_bounded_f64(args, "speed_kmh", 1.0, 500.0)?,
                None => 30.0,
            };
            let gpx_path = optional_limited_string(args, "gpx_path", 4096)?
                .map(|path| alas_client::absolutize(std::path::Path::new(worktree_dir), &path));
            let waypoints = match args.get("waypoints") {
                None => None,
                Some(value) => {
                    let points = value
                        .as_array()
                        .filter(|points| (2..=10_000).contains(&points.len()))
                        .ok_or("waypoints must be an array of 2 to 10000 points")?;
                    Some(
                        points
                            .iter()
                            .map(|point| {
                                Ok((
                                    required_bounded_f64(point, "latitude", -90.0, 90.0)?,
                                    required_bounded_f64(point, "longitude", -180.0, 180.0)?,
                                ))
                            })
                            .collect::<Result<Vec<_>, String>>()?,
                    )
                }
            };
            if waypoints.is_some() == gpx_path.is_some() {
                return Err("pass either waypoints or gpx_path".into());
            }
            Ok(Command::Device(alas_client::DeviceCommand::SetRoute {
                udid: required_limited_string(args, "udid", 64)?,
                waypoints,
                gpx_path,
                speed_kmh,
            }))
        }
        "preview_list" => Ok(Command::Preview(alas_client::PreviewCommand::List)),
        "preview_open" => {
            let url = optional_limited_string(args, "url", 8192)?;
            let script_key = optional_limited_string(args, "script_key", 4096)?;
            if url.is_some() && script_key.is_some() {
                return Err("preview_open accepts either 'url' or 'script_key', not both".into());
            }
            Ok(Command::Preview(alas_client::PreviewCommand::Open {
                url,
                script_key,
            }))
        }
        "preview_navigate" => Ok(Command::Preview(alas_client::PreviewCommand::Navigate {
            preview_id: required_limited_string(args, "preview_id", 4096)?,
            url: required_limited_string(args, "url", 8192)?,
        })),
        "preview_reload" => preview_id_command(args, |preview_id| {
            alas_client::PreviewCommand::Reload { preview_id }
        }),
        "preview_back" => preview_id_command(args, |preview_id| {
            alas_client::PreviewCommand::Back { preview_id }
        }),
        "preview_forward" => preview_id_command(args, |preview_id| {
            alas_client::PreviewCommand::Forward { preview_id }
        }),
        "preview_inspect" => Ok(Command::Preview(alas_client::PreviewCommand::Inspect {
            preview_id: required_limited_string(args, "preview_id", 4096)?,
            selector: optional_limited_string(args, "selector", 4096)?,
            limit: optional_bounded_u64(args, "limit", 1, 100)?.unwrap_or(50),
        })),
        "preview_capture" => {
            let preview_id = required_limited_string(args, "preview_id", 4096)?;
            let element_id = optional_limited_string(args, "element_id", 4096)?;
            let region = optional_region(args)?;
            if element_id.is_some() && region.is_some() {
                return Err(
                    "preview_capture accepts either 'element_id' or 'region', not both".into(),
                );
            }
            let target = match (element_id, region) {
                (Some(element_id), None) => {
                    alas_client::PreviewCaptureTarget::Element { element_id }
                }
                (None, Some(region)) => region,
                (None, None) => alas_client::PreviewCaptureTarget::Viewport,
                (Some(_), Some(_)) => unreachable!("mutual exclusion checked above"),
            };
            Ok(Command::Preview(alas_client::PreviewCommand::Capture {
                preview_id,
                target,
            }))
        }
        "preview_console" => Ok(Command::Preview(alas_client::PreviewCommand::Console {
            preview_id: required_limited_string(args, "preview_id", 4096)?,
            clear: optional_bool(args, "clear")?.unwrap_or(false),
        })),
        "preview_click" => Ok(Command::Preview(alas_client::PreviewCommand::Click {
            preview_id: required_limited_string(args, "preview_id", 4096)?,
            element_id: required_limited_string(args, "element_id", 4096)?,
        })),
        "preview_type" => {
            let text = required_exact_string(args, "text")?;
            if text.chars().count() > 10_000 || text.len() > 40_000 {
                return Err(
                    "preview_type 'text' must be at most 10000 characters and 40000 bytes".into(),
                );
            }
            Ok(Command::Preview(alas_client::PreviewCommand::Type {
                preview_id: required_limited_string(args, "preview_id", 4096)?,
                element_id: required_limited_string(args, "element_id", 4096)?,
                text,
                append: optional_bool(args, "append")?.unwrap_or(false),
            }))
        }
        "preview_scroll" => Ok(Command::Preview(alas_client::PreviewCommand::Scroll {
            preview_id: required_limited_string(args, "preview_id", 4096)?,
            x: required_bounded_f64(args, "x", -100_000.0, 100_000.0)?,
            y: required_bounded_f64(args, "y", -100_000.0, 100_000.0)?,
        })),
        "preview_resize" => {
            let width = optional_bounded_u64(args, "width", 200, 4096)?;
            let height = optional_bounded_u64(args, "height", 200, 4096)?;
            let fill = optional_bool(args, "fill")?.unwrap_or(false);
            let size = match (width, height, fill) {
                (Some(width), Some(height), false) => Some((width as u32, height as u32)),
                (None, None, true) => None,
                _ => {
                    return Err(
                        "preview_resize takes both 'width' and 'height', or 'fill': true".into(),
                    );
                }
            };
            Ok(Command::Preview(alas_client::PreviewCommand::Resize {
                preview_id: required_limited_string(args, "preview_id", 4096)?,
                size,
            }))
        }
        "preview_wait" => {
            let condition = match required_non_blank_string(args, "condition")?.as_str() {
                "loaded" => alas_client::PreviewWaitCondition::Loaded,
                "visible" => alas_client::PreviewWaitCondition::Visible,
                "hidden" => alas_client::PreviewWaitCondition::Hidden,
                _ => {
                    return Err(
                        "preview_wait 'condition' must be loaded, visible, or hidden".into(),
                    );
                }
            };
            let selector = optional_limited_string(args, "selector", 4096)?;
            match condition {
                alas_client::PreviewWaitCondition::Loaded if selector.is_some() => {
                    return Err("preview_wait 'loaded' does not accept 'selector'".into());
                }
                alas_client::PreviewWaitCondition::Visible
                | alas_client::PreviewWaitCondition::Hidden
                    if selector.is_none() =>
                {
                    return Err("preview_wait 'selector' is required for visible and hidden".into());
                }
                _ => {}
            }
            Ok(Command::Preview(alas_client::PreviewCommand::Wait {
                preview_id: required_limited_string(args, "preview_id", 4096)?,
                condition,
                selector,
                timeout_ms: optional_bounded_u64(args, "timeout_ms", 1, 20_000)?.unwrap_or(5_000),
            }))
        }
        "preview_cancel" => preview_id_command(args, |preview_id| {
            alas_client::PreviewCommand::Cancel { preview_id }
        }),
        other => Err(format!("unknown tool: {other}")),
    }
}

/// `review` targets are commonly numeric PR/MR ids, so JSON numbers are
/// coerced to strings; other non-string shapes are rejected instead of being
/// silently treated as "review local changes".
fn review_target(args: &Value) -> Result<Option<String>, String> {
    match args.get("target") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => {
            let s = s.trim();
            Ok(if s.is_empty() {
                None
            } else {
                Some(s.to_string())
            })
        }
        Some(Value::Number(n)) => Ok(Some(n.to_string())),
        Some(_) => Err("review 'target' must be a string (PR/MR number or URL)".into()),
    }
}

fn required_string(args: &Value, key: &str) -> Result<String, String> {
    optional_string(args, key).ok_or_else(|| format!("missing required argument '{key}'"))
}

fn required_non_blank_string(args: &Value, key: &str) -> Result<String, String> {
    optional_non_blank_string(args, key)?
        .ok_or_else(|| format!("missing required argument '{key}'"))
}

fn required_limited_string(args: &Value, key: &str, max_bytes: usize) -> Result<String, String> {
    optional_limited_string(args, key, max_bytes)?
        .ok_or_else(|| format!("missing required argument '{key}'"))
}

const VISUAL_TITLE_MAX_CHARS: usize = 120;
const VISUAL_HTML_MAX_BYTES: usize = 512 * 1024;
const VISUAL_PROMPT_MAX_CHARS: usize = 500;
const VISUAL_OPTION_ID_MAX_CHARS: usize = 64;
const VISUAL_OPTION_LABEL_MAX_CHARS: usize = 200;
const ARTIFACT_TITLE_MAX_CHARS: usize = 120;
const ARTIFACT_NOTE_MAX_CHARS: usize = 500;

/// `path` stays as given: Alas resolves a relative path against the owner's
/// artifacts folder, not the worktree.
fn artifact_publish_command(args: &Value) -> Result<Command, String> {
    let path = required_string(args, "path")?;
    let title = optional_string(args, "title");
    if title.as_ref().is_some_and(|t| t.chars().count() > ARTIFACT_TITLE_MAX_CHARS) {
        return Err(format!("title must be at most {ARTIFACT_TITLE_MAX_CHARS} characters"));
    }
    let note = optional_string(args, "note");
    if note.as_ref().is_some_and(|n| n.chars().count() > ARTIFACT_NOTE_MAX_CHARS) {
        return Err(format!("note must be at most {ARTIFACT_NOTE_MAX_CHARS} characters"));
    }
    Ok(Command::ArtifactPublish { path, title, note, tool_call_id: None })
}

fn visual_show_command(args: &Value) -> Result<Command, String> {
    let title = required_string(args, "title")?;
    if title.chars().count() > VISUAL_TITLE_MAX_CHARS {
        return Err(format!("title must be at most {VISUAL_TITLE_MAX_CHARS} characters"));
    }
    // Exact: the HTML reaches the page byte for byte.
    let html = required_exact_string(args, "html")?;
    if html.trim().is_empty() {
        return Err("html must be non-empty".into());
    }
    if html.len() > VISUAL_HTML_MAX_BYTES {
        return Err(format!("html must be at most {VISUAL_HTML_MAX_BYTES} bytes"));
    }
    let question = match args.get("question") {
        None | Some(Value::Null) => None,
        Some(value @ Value::Object(_)) => Some(visual_question(value)?),
        Some(_) => return Err("question must be an object".into()),
    };
    let presentation = match args.get("presentation") {
        None | Some(Value::Null) => None,
        Some(Value::String(value)) if value == "embedded" || value == "card" => Some(value.clone()),
        Some(_) => return Err("presentation must be \"embedded\" or \"card\"".into()),
    };
    Ok(Command::VisualShow { title, html, question, presentation, tool_call_id: None })
}

/// The agent's id for the tool call a `tools/call` belongs to, read from its
/// `_meta`: what Alas adds when it forwards the call, else Claude Code's.
fn tool_call_id(params: &Value) -> Option<String> {
    let meta = params.get("_meta")?;
    [TOOL_CALL_ID_META, CLAUDE_TOOL_USE_ID_META]
        .iter()
        .find_map(|key| meta.get(*key).and_then(Value::as_str))
        .filter(|id| !id.is_empty() && id.len() <= 256)
        .map(String::from)
}

/// `command` with the id of the tool call behind it, for the commands whose
/// transcript entry pairs with that call.
fn with_tool_call_id(mut command: Command, params: &Value) -> Command {
    match &mut command {
        Command::VisualShow { tool_call_id: id, .. }
        | Command::ArtifactPublish { tool_call_id: id, .. } => *id = tool_call_id(params),
        _ => {}
    }
    command
}

fn visual_question(value: &Value) -> Result<VisualQuestion, String> {
    let prompt = required_string(value, "prompt")
        .map_err(|_| "question.prompt is required".to_string())?;
    if prompt.chars().count() > VISUAL_PROMPT_MAX_CHARS {
        return Err(format!("question.prompt must be at most {VISUAL_PROMPT_MAX_CHARS} characters"));
    }
    let raw_options = value
        .get("options")
        .and_then(Value::as_array)
        .ok_or("question.options must be an array")?;
    if !(2..=8).contains(&raw_options.len()) {
        return Err("question.options must have 2 to 8 items".into());
    }
    let mut seen = std::collections::HashSet::new();
    let mut options = Vec::with_capacity(raw_options.len());
    for option in raw_options {
        let id = option.get("id").and_then(Value::as_str).unwrap_or_default();
        let valid_id = (1..=VISUAL_OPTION_ID_MAX_CHARS).contains(&id.chars().count())
            && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
        if !valid_id {
            return Err(format!(
                "question option id '{id}' must be 1 to {VISUAL_OPTION_ID_MAX_CHARS} characters of A-Z, a-z, 0-9, '-' or '_'"
            ));
        }
        if !seen.insert(id.to_string()) {
            return Err(format!("question option id '{id}' is duplicated"));
        }
        let label = option.get("label").and_then(Value::as_str).map(str::trim).unwrap_or_default();
        if !(1..=VISUAL_OPTION_LABEL_MAX_CHARS).contains(&label.chars().count()) {
            return Err(format!(
                "question option '{id}' label must be 1 to {VISUAL_OPTION_LABEL_MAX_CHARS} characters"
            ));
        }
        options.push(VisualOption { id: id.into(), label: label.into() });
    }
    let allow_multiple = match value.get("allow_multiple") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(flag)) => *flag,
        Some(_) => return Err("question.allow_multiple must be a boolean".into()),
    };
    Ok(VisualQuestion { prompt, options, allow_multiple })
}

fn required_exact_string(args: &Value, key: &str) -> Result<String, String> {
    match args.get(key) {
        Some(Value::String(value)) => Ok(value.clone()),
        Some(_) => Err(format!("{key} must be a string")),
        None => Err(format!("missing required argument '{key}'")),
    }
}

fn required_uuid(args: &Value, key: &str) -> Result<String, String> {
    let value = required_string(args, key)?;
    if is_uuid(&value) {
        Ok(value)
    } else {
        Err(format!("{key} must be a UUID"))
    }
}

fn is_uuid(value: &str) -> bool {
    let bytes = value.as_bytes();
    let hyphens = [8, 13, 18, 23];
    bytes.len() == 36
        && bytes.iter().enumerate().all(|(index, byte)| {
            if hyphens.contains(&index) {
                *byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
}

fn optional_string(args: &Value, key: &str) -> Option<String> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
}

fn optional_bool(args: &Value, key: &str) -> Result<Option<bool>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(value)) => Ok(Some(*value)),
        Some(_) => Err(format!("{key} must be a boolean")),
    }
}

/// The `vm` argument of the `vm_*` and `computer_*` tools.
fn optional_vm(args: &Value) -> Result<Option<alas_client::VmGuest>, String> {
    Ok(optional_enum(args, "vm", &alas_client::VmGuest::NAMES)?
        .and_then(alas_client::VmGuest::from_name))
}

/// The computer_* tools accept exactly their documented arguments.
fn reject_arguments(args: &Value, tool: &str, allowed: &[&str]) -> Result<(), String> {
    if let Some(object) = args.as_object() {
        if let Some(key) = object.keys().find(|key| !allowed.contains(&key.as_str())) {
            return Err(format!("{tool} does not accept '{key}'"));
        }
    }
    Ok(())
}

fn required_window_id(args: &Value) -> Result<u32, String> {
    args.get("window_id")
        .and_then(Value::as_u64)
        .and_then(|value| u32::try_from(value).ok())
        .ok_or_else(|| "window_id must be an integer from a computer_apps window".to_string())
}

fn optional_bounded_u64(
    args: &Value,
    key: &str,
    min: u64,
    max: u64,
) -> Result<Option<u64>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_u64()
            .filter(|value| *value >= min && *value <= max)
            .map(Some)
            .ok_or_else(|| format!("{key} must be an integer from {min} to {max}")),
    }
}

fn optional_bounded_i64(
    args: &Value,
    key: &str,
    min: i64,
    max: i64,
) -> Result<Option<i64>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_i64()
            .filter(|value| *value >= min && *value <= max)
            .map(Some)
            .ok_or_else(|| format!("{key} must be an integer from {min} to {max}")),
    }
}

fn optional_enum<'a>(
    args: &Value,
    key: &str,
    allowed: &[&'a str],
) -> Result<Option<&'a str>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) => allowed
            .iter()
            .copied()
            .find(|candidate| candidate == value)
            .map(Some)
            .ok_or_else(|| format!("{key} must be one of {}", allowed.join(", "))),
        Some(_) => Err(format!("{key} must be one of {}", allowed.join(", "))),
    }
}

/// A non-blank string of at most `max_bytes`, passed on untrimmed like the app reads it.
fn optional_limited_string_raw(
    args: &Value,
    key: &str,
    max_bytes: usize,
) -> Result<Option<String>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) if !value.trim().is_empty() && value.len() <= max_bytes => {
            Ok(Some(value.clone()))
        }
        Some(_) => Err(format!(
            "{key} must be a non-blank string of at most {max_bytes} bytes"
        )),
    }
}

/// A finite, non-negative coordinate.
fn optional_coordinate(args: &Value, key: &str) -> Result<Option<f64>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_f64()
            .filter(|value| value.is_finite() && *value >= 0.0 && *value <= 100_000.0)
            .map(Some)
            .ok_or_else(|| format!("{key} must be a number from 0 to 100000")),
    }
}

/// An `s<snapshot>e<element>` ref from `device_snapshot`.
fn optional_device_ref(args: &Value, key: &str) -> Result<Option<String>, String> {
    let valid = |value: &str| {
        let Some(rest) = value.strip_prefix('s') else {
            return false;
        };
        let Some((snapshot, element)) = rest.split_once('e') else {
            return false;
        };
        [snapshot, element].iter().all(|digits| {
            (1..=9).contains(&digits.len()) && digits.bytes().all(|byte| byte.is_ascii_digit())
        })
    };
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) if valid(value) => Ok(Some(value.clone())),
        Some(_) => Err(format!("{key} must be a ref such as s2e3 from device_snapshot")),
    }
}

/// Exactly one of `ref` or both `x` and `y`.
fn device_target(args: &Value) -> Result<alas_client::DeviceTarget, String> {
    let reference = optional_device_ref(args, "ref")?;
    let x = optional_coordinate(args, "x")?;
    let y = optional_coordinate(args, "y")?;
    match (reference, x, y) {
        (Some(reference), None, None) => Ok(alas_client::DeviceTarget::Ref(reference)),
        (None, Some(x), Some(y)) => Ok(alas_client::DeviceTarget::Point { x, y }),
        (Some(_), _, _) => Err("pass either 'ref' or 'x' and 'y', not both".into()),
        _ => Err("pass 'ref', or both 'x' and 'y'".into()),
    }
}

/// Exactly one of `direction` or all four point coordinates.
fn device_swipe(args: &Value) -> Result<alas_client::DeviceSwipe, String> {
    let direction = optional_enum(args, "direction", &["up", "down", "left", "right"])?;
    let points = [
        optional_coordinate(args, "from_x")?,
        optional_coordinate(args, "from_y")?,
        optional_coordinate(args, "to_x")?,
        optional_coordinate(args, "to_y")?,
    ];
    match (direction, points) {
        (Some(direction), [None, None, None, None]) => {
            Ok(alas_client::DeviceSwipe::Direction(direction.to_string()))
        }
        (None, [Some(from_x), Some(from_y), Some(to_x), Some(to_y)]) => {
            Ok(alas_client::DeviceSwipe::Points {
                from_x,
                from_y,
                to_x,
                to_y,
            })
        }
        (Some(_), _) => Err("pass either 'direction' or the from/to points, not both".into()),
        _ => Err("pass 'direction', or all of from_x, from_y, to_x and to_y".into()),
    }
}

/// An `eN` ref: `^e[1-9][0-9]{0,4}$`.
fn optional_computer_ref(args: &Value, key: &str) -> Result<Option<String>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) => {
            let digits = value.strip_prefix('e').unwrap_or("");
            if (1..=5).contains(&digits.len())
                && digits.bytes().all(|byte| byte.is_ascii_digit())
                && !digits.starts_with('0')
            {
                Ok(Some(value.clone()))
            } else {
                Err(format!("{key} must be an element ref such as e12"))
            }
        }
        Some(_) => Err(format!("{key} must be an element ref such as e12")),
    }
}

/// Exactly one of a ref or an x+y pair, under the given keys.
fn computer_target(
    args: &Value,
    ref_key: &str,
    x_key: &str,
    y_key: &str,
) -> Result<alas_client::ComputerTarget, String> {
    let coordinate = |key: &str| match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(_) => required_bounded_f64(args, key, 0.0, 100_000.0).map(Some),
    };
    match (
        optional_computer_ref(args, ref_key)?,
        coordinate(x_key)?,
        coordinate(y_key)?,
    ) {
        (Some(element), None, None) => Ok(alas_client::ComputerTarget::Ref(element)),
        (None, Some(x), Some(y)) => Ok(alas_client::ComputerTarget::Point { x, y }),
        _ => Err(format!(
            "give exactly one target: {ref_key}, or {x_key} and {y_key}"
        )),
    }
}

fn required_computer_text(args: &Value) -> Result<String, String> {
    match args.get("text") {
        Some(Value::String(text))
            if (1..=10000).contains(&text.chars().count()) && text.len() <= 40000 =>
        {
            Ok(text.clone())
        }
        _ => Err("text must be 1 to 10000 characters and at most 40000 bytes".into()),
    }
}

fn required_computer_keys(args: &Value) -> Result<String, String> {
    match args.get("keys") {
        Some(Value::String(keys)) if !keys.trim().is_empty() && keys.len() <= 64 => {
            Ok(keys.clone())
        }
        _ => Err("keys must be a non-blank string of at most 64 bytes".into()),
    }
}

fn computer_scroll_delta(args: &Value) -> Result<(i64, i64), String> {
    let dx = optional_bounded_i64(args, "dx", -100, 100)?.unwrap_or(0);
    let dy = optional_bounded_i64(args, "dy", -100, 100)?.unwrap_or(0);
    if dx == 0 && dy == 0 {
        return Err("dx and dy must not both be 0".into());
    }
    Ok((dx, dy))
}

fn computer_steps(args: &Value) -> Result<Vec<alas_client::ComputerStep>, String> {
    let steps = args
        .get("steps")
        .and_then(Value::as_array)
        .filter(|steps| (1..=COMPUTER_MAX_STEPS).contains(&steps.len()))
        .ok_or_else(|| format!("steps must list 1 to {COMPUTER_MAX_STEPS} steps"))?;
    steps
        .iter()
        .enumerate()
        .map(|(index, step)| {
            computer_step(step).map_err(|error| format!("step {}: {error}", index + 1))
        })
        .collect()
}

fn computer_step(step: &Value) -> Result<alas_client::ComputerStep, String> {
    use alas_client::{ComputerStep, ComputerStepTarget};
    if !step.is_object() {
        return Err("a step must be an object".into());
    }
    let actions = ["click", "type", "key", "scroll", "wait", "menu"];
    let action = optional_enum(step, "action", &actions)?
        .ok_or_else(|| format!("action must be one of {}", actions.join(", ")))?;
    let keys: &[&str] = match action {
        "click" => &["action", "ref", "x", "y", "find", "button", "count", "delivery"],
        "type" => &["action", "text", "ref", "find", "mode", "delivery"],
        "key" => &["action", "keys", "delivery"],
        "scroll" => &["action", "ref", "x", "y", "find", "dx", "dy", "delivery"],
        "wait" => &["action", "query", "condition", "timeout_ms"],
        "menu" => &["action", "path"],
        _ => unreachable!("optional_enum returns only the listed actions"),
    };
    reject_arguments(step, &format!("a {action} step"), keys)?;
    Ok(match action {
        "click" => ComputerStep::Click {
            target: computer_step_target(step)?,
            button: optional_enum(step, "button", &["left", "right"])?
                .unwrap_or("left")
                .into(),
            count: optional_bounded_u64(step, "count", 1, 2)?.unwrap_or(1),
            direct: computer_direct(step)?,
        },
        "type" => {
            let element = optional_computer_ref(step, "ref")?;
            let find = optional_limited_string_raw(step, "find", 256)?;
            let target = match (element, find) {
                (Some(_), Some(_)) => return Err("give at most one of ref and find".into()),
                (Some(element), None) => Some(ComputerStepTarget::Ref(element)),
                (None, find) => find.map(ComputerStepTarget::Find),
            };
            let replace = optional_enum(step, "mode", &["insert", "replace"])? == Some("replace");
            if replace && target.is_none() {
                return Err("mode replace needs a ref or find".into());
            }
            ComputerStep::Type {
                text: required_computer_text(step)?,
                target,
                replace,
                direct: computer_direct(step)?,
            }
        }
        "key" => ComputerStep::Key {
            keys: required_computer_keys(step)?,
            direct: computer_direct(step)?,
        },
        "scroll" => {
            let (dx, dy) = computer_scroll_delta(step)?;
            ComputerStep::Scroll {
                target: computer_step_target(step)?,
                dx,
                dy,
                direct: computer_direct(step)?,
            }
        }
        "wait" => ComputerStep::Wait {
            query: optional_limited_string_raw(step, "query", 256)?
                .ok_or_else(|| "query is required".to_string())?,
            disappear: optional_enum(step, "condition", &["appear", "disappear"])?
                == Some("disappear"),
            timeout_ms: optional_bounded_u64(step, "timeout_ms", 100, 5000)?.unwrap_or(5000),
        },
        "menu" => ComputerStep::Menu {
            path: optional_computer_menu_titles(step, "path", 1)?
                .ok_or_else(|| "path is required".to_string())?,
        },
        _ => unreachable!("optional_enum returns only the listed actions"),
    })
}

/// Menu titles from `min` to `COMPUTER_MENU_MAX_TITLES`. The app compares them without a trailing
/// ellipsis, so one that is nothing else names no item.
fn optional_computer_menu_titles(
    args: &Value,
    key: &str,
    min: usize,
) -> Result<Option<Vec<String>>, String> {
    let error = || {
        format!(
            "{key} must list {min} to {COMPUTER_MENU_MAX_TITLES} titles, each a string of at most {COMPUTER_MENU_TITLE_MAX_BYTES} bytes that is not blank or only an ellipsis"
        )
    };
    let title = |value: &Value| {
        value
            .as_str()
            .filter(|title| {
                !matches!(title.trim(), "" | "\u{2026}" | "...")
                    && title.len() <= COMPUTER_MENU_TITLE_MAX_BYTES
            })
            .map(str::to_string)
            .ok_or_else(error)
    };
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Array(titles)) if (min..=COMPUTER_MENU_MAX_TITLES).contains(&titles.len()) => {
            titles.iter().map(title).collect::<Result<_, _>>().map(Some)
        }
        Some(_) => Err(error()),
    }
}

/// Exactly one of a ref, an x+y pair or a find.
fn computer_step_target(step: &Value) -> Result<alas_client::ComputerStepTarget, String> {
    use alas_client::{ComputerStepTarget, ComputerTarget};
    const ONE_TARGET: &str = "give exactly one target: ref, x and y, or find";
    let given = |key: &str| !matches!(step.get(key), None | Some(Value::Null));
    if let Some(find) = optional_limited_string_raw(step, "find", 256)? {
        if given("ref") || given("x") || given("y") {
            return Err(ONE_TARGET.into());
        }
        return Ok(ComputerStepTarget::Find(find));
    }
    let (element, x, y) = (given("ref"), given("x"), given("y"));
    // A ref alone or a full point; `computer_target` then checks the values.
    if !(element && !x && !y || !element && x && y) {
        return Err(ONE_TARGET.into());
    }
    Ok(match computer_target(step, "ref", "x", "y")? {
        ComputerTarget::Ref(element) => ComputerStepTarget::Ref(element),
        ComputerTarget::Point { x, y } => ComputerStepTarget::Point { x, y },
    })
}

fn computer_direct(args: &Value) -> Result<bool, String> {
    Ok(optional_enum(args, "delivery", &["background", "direct"])? == Some("direct"))
}

fn computer_post(args: &Value) -> Result<alas_client::ComputerPost, String> {
    Ok(alas_client::ComputerPost {
        limit: optional_bounded_u64(args, "limit", 1, 3000)?.unwrap_or(100),
        query: optional_limited_string_raw(args, "query", 256)?,
        max_depth: optional_bounded_u64(args, "max_depth", 1, 32)?,
        include_screenshot: optional_bool(args, "include_screenshot")?.unwrap_or(false),
    })
}

fn required_bounded_f64(args: &Value, key: &str, min: f64, max: f64) -> Result<f64, String> {
    args.get(key)
        .and_then(Value::as_f64)
        .filter(|value| value.is_finite() && *value >= min && *value <= max)
        .ok_or_else(|| format!("{key} must be a number from {min} to {max}"))
}

fn optional_region(args: &Value) -> Result<Option<alas_client::PreviewCaptureTarget>, String> {
    let Some(value) = args.get("region") else {
        return Ok(None);
    };
    let Value::Object(region) = value else {
        return Err("preview_capture 'region' must be an object".into());
    };
    let x = required_region_number(region, "x", false)?;
    let y = required_region_number(region, "y", false)?;
    let width = required_region_number(region, "width", true)?;
    let height = required_region_number(region, "height", true)?;
    Ok(Some(alas_client::PreviewCaptureTarget::Region {
        x,
        y,
        width,
        height,
    }))
}

fn required_region_number(
    region: &serde_json::Map<String, Value>,
    key: &str,
    positive: bool,
) -> Result<f64, String> {
    let value = region
        .get(key)
        .and_then(Value::as_f64)
        .filter(|value| value.is_finite() && value.abs() <= 100_000.0)
        .ok_or_else(|| format!("preview_capture 'region.{key}' must be a number"))?;
    if positive && value <= 0.0 {
        Err(format!(
            "preview_capture 'region.{key}' must be greater than 0"
        ))
    } else {
        Ok(value)
    }
}

fn preview_id_command(
    args: &Value,
    build: impl FnOnce(String) -> alas_client::PreviewCommand,
) -> Result<Command, String> {
    Ok(Command::Preview(build(required_limited_string(
        args,
        "preview_id",
        4096,
    )?)))
}

fn optional_limited_string(
    args: &Value,
    key: &str,
    max_bytes: usize,
) -> Result<Option<String>, String> {
    match optional_non_blank_string(args, key)? {
        Some(value) if value.len() > max_bytes => {
            Err(format!("{key} must be at most {max_bytes} bytes"))
        }
        value => Ok(value),
    }
}

fn optional_non_blank_string(args: &Value, key: &str) -> Result<Option<String>, String> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) if !value.trim().is_empty() => {
            Ok(Some(value.trim().to_string()))
        }
        Some(Value::String(_)) => Err(format!("{key} must be non-empty")),
        Some(_) => Err(format!("{key} must be a string")),
    }
}

fn required_object_string(
    object: &serde_json::Map<String, Value>,
    key: &str,
    object_name: &str,
) -> Result<String, String> {
    match object.get(key) {
        Some(Value::String(value)) if !value.trim().is_empty() => Ok(value.trim().to_string()),
        Some(Value::String(_)) => Err(format!(
            "session_new '{object_name}.{key}' must be non-empty"
        )),
        Some(_) => Err(format!(
            "session_new '{object_name}.{key}' must be a string"
        )),
        None => Err(format!("session_new requires '{object_name}.{key}'")),
    }
}

fn optional_object_string(
    object: &serde_json::Map<String, Value>,
    key: &str,
    object_name: &str,
) -> Result<Option<String>, String> {
    match object.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) if !value.trim().is_empty() => {
            Ok(Some(value.trim().to_string()))
        }
        Some(Value::String(_)) => Err(format!(
            "session_new '{object_name}.{key}' must be non-empty"
        )),
        Some(_) => Err(format!(
            "session_new '{object_name}.{key}' must be a string"
        )),
    }
}

/// Send one command to the owning app instance, addressed by worktree
/// directory (never session id — the MCP server has no terminal session).
pub fn dispatch(env: &McpEnv, command: &Command) -> Result<Response, TransportError> {
    let mut req = alas_client::build_request(
        command,
        Some(env.session_id.clone()),
        Some(env.worktree_dir.clone()),
    );
    req.mcp_transport = Some(env.transport);
    alas_client::send_with_timeout(&env.socket, &req, alas_client::read_timeout(command))
}

/// `dispatch` for a call the app stops when its client leaves (`vm_run`):
/// closes the connection once `keep_going` turns false, and returns None.
fn dispatch_while(
    env: &McpEnv,
    command: &Command,
    keep_going: impl Fn() -> bool,
) -> Option<Result<Response, TransportError>> {
    let mut req = alas_client::build_request(
        command,
        Some(env.session_id.clone()),
        Some(env.worktree_dir.clone()),
    );
    req.mcp_transport = Some(env.transport);
    alas_client::send_while(
        &env.socket,
        &req,
        alas_client::read_timeout(command),
        keep_going,
    )
}

/// Unknown tools and invalid arguments are JSON-RPC protocol errors
/// (-32602); failures while executing a valid call are tool results with
/// isError:true, per the MCP spec's split between the two.
fn call_tool(
    params: &Value,
    worktree_dir: &str,
    scope: ToolScope,
    mut dispatch: impl FnMut(&Command) -> Result<Response, TransportError>,
) -> Result<Value, (i64, String)> {
    let name = params
        .get("name")
        .and_then(Value::as_str)
        .ok_or((-32602, "tools/call requires a tool name".to_string()))?;
    let args = params
        .get("arguments")
        .cloned()
        .unwrap_or_else(|| json!({}));
    if !scope.allows(name) {
        return Err(scope.rejection(name));
    }
    let command = command_for_tool(name, &args, worktree_dir)
        .map(|command| with_tool_call_id(command, params))
        .map_err(|msg| (-32602, msg))?;
    Ok(match dispatch(&command) {
        Ok(resp) => tool_result(&command, resp),
        Err(err) => transport_error_result(&command, &err),
    })
}

/// What to tell the agent after `visual_show`: Ok when the app confirmed
/// the visual, Err when it did not.
pub(crate) fn visual_show_message(lines: Option<&[String]>) -> Result<String, String> {
    let reply = lines
        .and_then(|lines| lines.first())
        .and_then(|line| serde_json::from_str::<Value>(line).ok());
    let visual_id = reply
        .as_ref()
        .and_then(|reply| reply.get("visual_id").and_then(Value::as_str).map(String::from));
    let embedded = reply
        .as_ref()
        .and_then(|reply| reply.get("presentation").and_then(Value::as_str))
        == Some("embedded");
    match visual_id {
        Some(id) if embedded => Ok(format!(
            "Shown to the user as visual {id}, above your reply. Don't restate or describe it; reply with only what it doesn't already say."
        )),
        Some(id) => Ok(format!(
            "Shown to the user as visual {id}. Their selection, if any, arrives as their next message. End your turn unless you have more to show."
        )),
        None => Err("Alas did not confirm the visual.".into()),
    }
}

/// Whether the app's reply to `command` carries an image in its first line.
pub(crate) fn returns_image(command: &Command) -> bool {
    matches!(command, Command::Preview(alas_client::PreviewCommand::Capture { .. }))
        || matches!(command, Command::Computer(computer, _) if computer.includes_screenshot())
        || matches!(command, Command::Device(device) if device.includes_screenshot())
}

fn tool_result(command: &Command, resp: Response) -> Value {
    if !resp.ok {
        return text_result(resp.error.unwrap_or_else(|| "request failed".into()), true);
    }
    if matches!(command, Command::VisualShow { .. }) {
        return match visual_show_message(resp.lines.as_deref()) {
            Ok(text) => text_result(text, false),
            Err(text) => text_result(text, true),
        };
    }
    if returns_image(command) {
        if let Some(result) = capture_tool_result(resp.lines.as_ref()) {
            return result;
        }
    }
    match resp.lines.filter(|lines| !lines.is_empty()) {
        Some(lines) => text_result(lines.join("\n"), false),
        None => text_result(success_message(command), false),
    }
}

/// The app replies to UI-action commands with a bare ok; agents read better
/// with an explicit confirmation than with empty content.
pub(crate) fn success_message(command: &Command) -> String {
    match command {
        Command::Open { paths } => format!("Opened {} file(s) in Alas.", paths.len()),
        Command::OpenAt { .. } => "Opened file at the requested lines in Alas.".into(),
        Command::Notify { .. } => "Notification sent.".into(),
        Command::WtSwitch { target } => format!("Switched Alas to worktree '{target}'."),
        Command::WtNew { branch, .. } => format!("Created worktree for branch '{branch}' in Alas."),
        Command::WtDelete { target, .. } => format!("Deleted worktree '{target}'."),
        Command::Review {
            target: Some(target),
            ..
        } => format!("Opened review for '{target}' in Alas."),
        Command::Review { target: None, .. } => "Opened review of local changes in Alas.".into(),
        Command::ReviewComments { .. } => "No review comments found.".into(),
        Command::ReviewReply { .. } => "Reply posted.".into(),
        Command::ReviewResolve { reopen: false, .. } => "Comment resolved.".into(),
        Command::ReviewResolve { reopen: true, .. } => "Comment reopened.".into(),
        Command::ReviewCommentAdd { path, .. } => format!("Filed review comment on {path}."),
        Command::ReviewFinish { .. } => "Review finished.".into(),
        Command::ArtifactPublish { .. } => "Artifact published.".into(),
        Command::PrCreate { .. } | Command::PrStatus | Command::StackShip => "OK".into(),
        Command::AgentList { .. } => "No delegation agents found.".into(),
        Command::SessionList => "No delegated sessions found.".into(),
        Command::SessionNew { .. } => "Delegated session creation accepted.".into(),
        Command::SessionSend { .. } => "Delegated prompt queued.".into(),
        Command::SessionReport { .. } => "Result reported to the parent session.".into(),
        Command::VisualShow { .. } => "Visual shown.".into(),
        Command::SessionRead { .. }
        | Command::SessionSearch { .. }
        | Command::SessionWait { .. }
        | Command::SessionInterrupt { .. } => "OK".into(),
        Command::WorkspaceList => "No Workspace Checkouts found.".into(),
        Command::WorkspaceShow { .. } => "Workspace Checkout shown.".into(),
        Command::WorkspaceSwitch { .. } => "Switched Alas to Workspace Checkout.".into(),
        Command::WorkspaceFocus { .. } => "Focused Workspace Checkout member.".into(),
        Command::Preview(_) => "Preview command completed.".into(),
        Command::Computer(..) => "Computer command completed.".into(),
        Command::VmRun { .. } | Command::VmStatus { .. } => "OK".into(),
        Command::Device(_) => "Done.".into(),
        Command::WtList | Command::Resolve => "OK".into(),
    }
}

/// The error for a call Alas took but did not answer in time, when that is
/// not a failure: a publish keeps running in the app, so its push and PR/MRs
/// may still land, and a slow `pr_status` is most likely still reading.
pub(crate) fn unanswered_call_message(command: &Command, err: &TransportError) -> Option<String> {
    if !matches!(err, TransportError::Io) {
        return None;
    }
    if let Some(tool) = publish_tool(command) {
        return Some(format!("Alas did not reply before the {tool} deadline; the push and PR/MR(s) may still complete. Call pr_status before retrying."));
    }
    matches!(command, Command::PrStatus).then(|| {
        "Alas took pr_status but did not reply in time. It is most likely still listing the gg stack and reading its pull/merge requests, which can be slow. Call pr_status again in a moment.".into()
    })
}

fn transport_error_result(command: &Command, err: &TransportError) -> Value {
    if let Some(message) = unanswered_call_message(command, err) {
        return text_result(message, true);
    }
    // Mirrors describe() in main.rs so agents and humans read the same words.
    let message = match err {
        TransportError::Malformed => "malformed response from Alas",
        TransportError::ResponseTooLarge => "response from Alas exceeded 12 MiB",
        TransportError::Connect | TransportError::Io => "could not reach Alas",
    };
    text_result(message.into(), true)
}

fn text_result(text: String, is_error: bool) -> Value {
    json!({ "content": [{ "type": "text", "text": text }], "isError": is_error })
}

fn capture_tool_result(lines: Option<&Vec<String>>) -> Option<Value> {
    let first = lines?.first()?;
    let mut metadata: Value = serde_json::from_str(first).ok()?;
    let image = metadata.get("image")?;
    let mime_type = image.get("mime_type").and_then(Value::as_str)?.to_string();
    let data = image.get("data").and_then(Value::as_str)?.to_string();
    metadata.as_object_mut()?.remove("image");
    let metadata_text =
        serde_json::to_string_pretty(&metadata).unwrap_or_else(|_| metadata.to_string());
    let mut content = vec![
        json!({ "type": "image", "mimeType": mime_type, "data": data }),
        json!({ "type": "text", "text": metadata_text }),
    ];
    if let Some(extra_lines) = lines {
        if extra_lines.len() > 1 {
            content.push(json!({ "type": "text", "text": extra_lines[1..].join("\n") }));
        }
    }
    Some(json!({ "content": content, "isError": false }))
}

fn tools_call_command(
    msg: &Value,
    worktree_dir: &str,
    scope: ToolScope,
) -> Result<Option<(Value, Command)>, Value> {
    if msg.get("method").and_then(Value::as_str) != Some("tools/call") {
        return Ok(None);
    }
    if let Some(reply) = unsupported_version_reply(msg) {
        return Err(reply);
    }
    let id = msg.get("id").cloned().unwrap_or(Value::Null);
    let params = msg.get("params").cloned().unwrap_or(Value::Null);
    let name = match params.get("name").and_then(Value::as_str) {
        Some(name) => name,
        None => {
            return Err(error_reply(id, -32602, "tools/call requires a tool name"));
        }
    };
    if !scope.allows(name) {
        let (code, message) = scope.rejection(name);
        return Err(error_reply(id, code, &message));
    }
    let args = params
        .get("arguments")
        .cloned()
        .unwrap_or_else(|| json!({}));
    match command_for_tool(name, &args, worktree_dir) {
        Ok(command) => Ok(Some((id, with_tool_call_id(command, &params)))),
        Err(message) => Err(error_reply(id, -32602, &message)),
    }
}

fn request_key(id: &Value) -> String {
    id.to_string()
}

fn preview_id_for_cancel(command: &Command) -> Option<String> {
    match command {
        Command::Preview(alas_client::PreviewCommand::Navigate { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Reload { preview_id })
        | Command::Preview(alas_client::PreviewCommand::Back { preview_id })
        | Command::Preview(alas_client::PreviewCommand::Forward { preview_id })
        | Command::Preview(alas_client::PreviewCommand::Inspect { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Capture { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Console { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Click { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Type { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Scroll { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Resize { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Wait { preview_id, .. })
        | Command::Preview(alas_client::PreviewCommand::Cancel { preview_id }) => {
            Some(preview_id.clone())
        }
        Command::Preview(alas_client::PreviewCommand::List)
        | Command::Preview(alas_client::PreviewCommand::Open { .. }) => None,
        _ => None,
    }
}

fn is_preview_command(command: &Command) -> bool {
    matches!(command, Command::Preview(_))
}

/// Calls that can block for seconds in the app. The stdio loop runs them on
/// a worker so it keeps reading other calls and cancellations meanwhile.
fn runs_on_worker(command: &Command) -> bool {
    is_preview_command(command)
        || matches!(
            command,
            Command::Computer(..)
                | Command::VmRun { .. }
                | Command::VmStatus { .. }
                | Command::Device(..)
        )
        || publishes(command)
        || matches!(command, Command::SessionWait { .. })
}

/// The calls that push and open pull/merge requests, which outlast the
/// default read timeout: the tool name, or None for any other command.
fn publish_tool(command: &Command) -> Option<&'static str> {
    match command {
        Command::PrCreate { .. } => Some("pr_create"),
        Command::StackShip => Some("stack_ship"),
        _ => None,
    }
}

fn publishes(command: &Command) -> bool {
    publish_tool(command).is_some()
}

/// Longest single `session_wait` request sent to the app by a worker.
const SESSION_WAIT_SLICE_MS: u64 = 1_000;

/// Dispatches `command`, running a `session_wait` as a series of short
/// waits so a cancelled request stops within one slice instead of holding a
/// worker until its timeout. Returns None once `still_pending` turns false,
/// for any command: a cancelled computer call still runs to its end in the
/// app's reply, but its result is dropped. A cancelled `vm_run` closes its
/// connection at once, which stops the guest command.
fn dispatch_session_wait(
    env: &McpEnv,
    command: &Command,
    still_pending: impl Fn() -> bool,
) -> Option<Result<Response, TransportError>> {
    let Command::SessionWait {
        session_ids,
        timeout_ms,
    } = command
    else {
        if ends_with_its_connection(command) {
            return dispatch_while(env, command, still_pending);
        }
        let result = dispatch(env, command);
        return still_pending().then_some(result);
    };
    let deadline =
        std::time::Instant::now() + std::time::Duration::from_millis(timeout_ms.unwrap_or(20_000));
    loop {
        let remaining = deadline
            .saturating_duration_since(std::time::Instant::now())
            .as_millis() as u64;
        let slice = Command::SessionWait {
            session_ids: session_ids.clone(),
            timeout_ms: Some(remaining.clamp(1, SESSION_WAIT_SLICE_MS)),
        };
        let result = dispatch(env, &slice);
        if !still_pending() {
            return None;
        }
        let timed_out = result.as_ref().is_ok_and(session_wait_timed_out);
        if !timed_out || remaining <= SESSION_WAIT_SLICE_MS {
            return Some(result);
        }
    }
}

fn session_wait_timed_out(resp: &Response) -> bool {
    resp.ok
        && resp
            .lines
            .as_ref()
            .and_then(|lines| lines.first())
            .and_then(|line| serde_json::from_str::<Value>(line).ok())
            .and_then(|reply| reply.get("timed_out")?.as_bool())
            .unwrap_or(false)
}

fn is_preview_cancel_command(command: &Command) -> bool {
    matches!(
        command,
        Command::Preview(alas_client::PreviewCommand::Cancel { .. })
    )
}

/// A computer call that may block in the app; its cancel is quick.
fn is_computer_call(command: &Command) -> bool {
    matches!(command, Command::Computer(computer, _) if !matches!(computer, alas_client::ComputerCommand::Cancel { .. }))
}

/// Calls the app stops when their connection closes (`endsWithItsClient`),
/// which is how a cancelled one ends: a `vm_run`'s guest command, and a device
/// call, which may be waiting for the user to hand the simulator back.
fn ends_with_its_connection(command: &Command) -> bool {
    matches!(command, Command::VmRun { .. })
        || matches!(command, Command::Device(device) if *device != alas_client::DeviceCommand::List)
}

/// Process-unique ids for computer calls, so a cancellation can name one.
fn next_computer_call_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    format!(
        "{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    )
}

/// Records a call a cancellation can reach, first tagging a computer call
/// with a fresh call id. Returns the key to remove once the call finishes.
fn register_pending_call(
    pending: &Mutex<std::collections::HashMap<String, Command>>,
    id: &Value,
    command: &mut Command,
) -> Option<String> {
    if is_computer_call(command) {
        if let Command::Computer(computer, _) = command {
            computer.set_call_id(next_computer_call_id());
        }
    } else if preview_id_for_cancel(command).is_none()
        && !matches!(command, Command::SessionWait { .. })
        && !ends_with_its_connection(command)
    {
        return None;
    }
    let key = request_key(id);
    if let Ok(mut pending) = pending.lock() {
        pending.insert(key.clone(), command.clone());
        Some(key)
    } else {
        None
    }
}

fn remove_pending_call(
    pending: &Mutex<std::collections::HashMap<String, Command>>,
    key: Option<&str>,
) {
    if let Some(key) = key {
        if let Ok(mut pending) = pending.lock() {
            pending.remove(key);
        }
    }
}

fn try_reserve_worker(active_workers: &AtomicUsize, limit: usize) -> bool {
    active_workers
        .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |count| {
            (count < limit).then_some(count + 1)
        })
        .is_ok()
}

fn release_worker(active_workers: &AtomicUsize) {
    active_workers.fetch_sub(1, Ordering::SeqCst);
}

fn cancellation_request_key(msg: &Value) -> Option<String> {
    if msg.get("id").is_some() {
        return None;
    }
    let method = msg.get("method").and_then(Value::as_str)?;
    if method != "notifications/cancelled" && method != "$/cancelRequest" {
        return None;
    }
    let request_id = msg.get("params")?.get("requestId")?;
    Some(request_key(request_id))
}

fn cancellation_command_for_message(
    msg: &Value,
    pending: &Mutex<std::collections::HashMap<String, Command>>,
) -> Option<Command> {
    let key = cancellation_request_key(msg)?;
    let mut pending = pending.lock().ok()?;
    let command = pending.get(&key).cloned()?;
    // A wait has nothing to cancel in the app: dropping it from `pending`
    // stops its worker at the next slice (see `dispatch_session_wait`). A
    // `vm_run` or device worker then closes its connection, which ends the
    // call in the app.
    if matches!(command, Command::SessionWait { .. }) || ends_with_its_connection(&command) {
        pending.remove(&key);
        return None;
    }
    // Retired like a wait, so its worker answers nothing (stdio) or the
    // cancellation error (HTTP) instead of a late result.
    // The cancel targets the VM its call did.
    if let Command::Computer(computer, vm) = &command {
        let call_id = computer.call_id()?.to_string();
        pending.remove(&key);
        return Some(Command::Computer(
            alas_client::ComputerCommand::Cancel { call_id },
            *vm,
        ));
    }
    let preview_id = preview_id_for_cancel(&command)?;
    Some(Command::Preview(alas_client::PreviewCommand::Cancel {
        preview_id,
    }))
}

/// Blocking stdio server loop: one JSON-RPC message per line in, one per
/// line out. EOF on stdin means the agent hung up — exit cleanly.
pub fn serve(env: &McpEnv) -> std::io::Result<()> {
    use std::io::{BufRead, Write};

    // Announce startup so the app can tell an injected-but-spawned server from
    // one the harness silently dropped. Best-effort; never blocks serving.
    // The relay backend starts before any agent talks to it, so its startup
    // proves nothing and it stays quiet.
    if env.relay.is_none() {
        alas_client::send_hello(&env.socket, &env.session_id, "stdio");
    }

    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let (reply_tx, reply_rx) = std::sync::mpsc::channel::<Value>();
    let writer = std::thread::spawn(move || -> std::io::Result<()> {
        let mut out = stdout.lock();
        for reply in reply_rx {
            out.write_all(reply.to_string().as_bytes())?;
            out.write_all(b"\n")?;
            out.flush()?;
        }
        Ok(())
    });
    let runtime = McpRuntime::new();

    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let msg = match serde_json::from_str::<Value>(&line) {
            Ok(Value::Object(_)) => serde_json::from_str::<Value>(&line).unwrap(),
            Ok(_) => {
                let _ = reply_tx.send(error_reply(Value::Null, -32600, "invalid request"));
                continue;
            }
            Err(_) => {
                let _ = reply_tx.send(error_reply(Value::Null, -32700, "parse error"));
                continue;
            }
        };
        if let Some(cancel) = cancellation_command_for_message(&msg, &runtime.pending) {
            if !try_reserve_worker(&runtime.active_workers, MAX_MCP_WORKERS) {
                continue;
            }
            let env = env.clone();
            let active_workers = Arc::clone(&runtime.active_workers);
            let spawn = std::thread::Builder::new()
                .name("alas-mcp-cancel".into())
                .spawn(move || {
                    let _ = dispatch(&env, &cancel);
                    release_worker(&active_workers);
                });
            if spawn.is_err() {
                release_worker(&runtime.active_workers);
            }
            continue;
        }
        match tools_call_command(&msg, &env.worktree_dir, env.tool_scope()) {
            Ok(Some((id, mut command))) => {
                if !runs_on_worker(&command) {
                    let result = match dispatch(env, &command) {
                        Ok(resp) => tool_result(&command, resp),
                        Err(err) => transport_error_result(&command, &err),
                    };
                    let _ = reply_tx.send(tool_call_reply(id, result));
                    continue;
                }
                let limit = if is_preview_cancel_command(&command) {
                    MAX_MCP_WORKERS
                } else {
                    MAX_MCP_PREVIEW_CALLS
                };
                if !try_reserve_worker(&runtime.active_workers, limit) {
                    let _ = reply_tx.send(error_reply(
                        id,
                        -32000,
                        "too many concurrent Alas MCP worker calls",
                    ));
                    continue;
                }
                let key = register_pending_call(&runtime.pending, &id, &mut command);
                let env = env.clone();
                let reply_tx = reply_tx.clone();
                let pending = Arc::clone(&runtime.pending);
                let active_workers = Arc::clone(&runtime.active_workers);
                let fallback_id = id.clone();
                let fallback_key = key.clone();
                let worker_reply_tx = reply_tx.clone();
                let spawn = std::thread::Builder::new()
                    .name("alas-mcp-tool-worker".into())
                    .spawn(move || {
                        let still_pending = || {
                            key.as_ref().is_none_or(|key| {
                                pending
                                    .lock()
                                    .map_or(true, |pending| pending.contains_key(key))
                            })
                        };
                        let dispatched = dispatch_session_wait(&env, &command, still_pending);
                        remove_pending_call(&pending, key.as_deref());
                        release_worker(&active_workers);
                        // A cancelled request gets no response.
                        let Some(dispatched) = dispatched else { return };
                        let result = match dispatched {
                            Ok(resp) => tool_result(&command, resp),
                            Err(err) => transport_error_result(&command, &err),
                        };
                        let _ = worker_reply_tx.send(tool_call_reply(id, result));
                    });
                if spawn.is_err() {
                    remove_pending_call(&runtime.pending, fallback_key.as_deref());
                    release_worker(&runtime.active_workers);
                    let _ = reply_tx.send(error_reply(
                        fallback_id,
                        -32000,
                        "could not start tool worker",
                    ));
                }
            }
            Ok(None) => {
                if let Some(reply) = handle_env_line(env, &line, |cmd| dispatch(env, cmd)) {
                    let _ = reply_tx.send(reply);
                }
            }
            Err(reply) => {
                let _ = reply_tx.send(reply);
            }
        }
    }
    drop(reply_tx);
    writer
        .join()
        .unwrap_or_else(|_| Err(std::io::Error::other("mcp writer thread panicked")))
}

/// A parsed HTTP/1.1 request. Only the fields the MCP transport needs are
/// kept; everything else in the request is ignored.
struct HttpRequest {
    method: String,
    path: String,
    bearer: Option<String>,
    body: String,
}

/// Parse an HTTP/1.1 request from raw bytes. Returns None when the request is
/// incomplete (headers not yet terminated, or fewer body bytes than
/// Content-Length) or malformed. Headers are matched case-insensitively; the
/// bearer token is taken from `Authorization: Bearer <token>`.
fn parse_http_request(bytes: &[u8]) -> Option<HttpRequest> {
    let split = bytes.windows(4).position(|w| w == b"\r\n\r\n")?;
    let head = std::str::from_utf8(&bytes[..split]).ok()?;
    let body_bytes = &bytes[split + 4..];

    let mut lines = head.split("\r\n");
    let mut request_line = lines.next()?.split_whitespace();
    let method = request_line.next()?.to_string();
    let path = request_line.next()?.to_string();
    // The HTTP version token must be present for a well-formed request line.
    request_line.next()?;

    let mut bearer = None;
    let mut content_length: usize = 0;
    for line in lines {
        let Some((name, value)) = line.split_once(':') else {
            continue;
        };
        let name = name.trim();
        let value = value.trim();
        if name.eq_ignore_ascii_case("authorization") {
            let scheme = "bearer ";
            // `value.get(..len)` returns None on a non-char boundary instead of
            // panicking, so a multibyte char in the first bytes of a malicious
            // pre-auth header can't crash the accept thread. When it's Some, the
            // offset is a valid boundary and the tail slice is safe.
            if let Some(prefix) = value.get(..scheme.len()) {
                if prefix.eq_ignore_ascii_case(scheme) {
                    bearer = Some(value[scheme.len()..].trim().to_string());
                }
            }
        } else if name.eq_ignore_ascii_case("content-length") {
            content_length = value.parse().ok()?;
        }
    }

    if body_bytes.len() < content_length {
        return None;
    }
    let body = String::from_utf8_lossy(&body_bytes[..content_length]).into_owned();
    Some(HttpRequest {
        method,
        path,
        bearer,
        body,
    })
}

/// Build a minimal HTTP/1.1 response. Content-Length is the body's byte
/// length; the connection is always closed after one response.
fn http_response(status: u16, content_type: &str, body: &str) -> String {
    let reason = match status {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        503 => "Service Unavailable",
        _ => "OK",
    };
    format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {len}\r\nConnection: close\r\n\r\n{body}",
        len = body.len(),
    )
}

/// Options for `alas mcp --http`.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct HttpOptions {
    /// Bind this exact port instead of an ephemeral one. Used when the app
    /// respawns a session's server so an adopted agent's URL keeps working.
    pub port: Option<u16>,
    /// Exit once stdin reaches EOF, i.e. when the parent holding the pipe dies.
    pub exit_with_parent: bool,
}

/// Set once the first authenticated HTTP request has announced this process.
static HTTP_HELLO_SENT: AtomicBool = AtomicBool::new(false);

/// HTTP transport for the same MCP server as `serve`. Binds a localhost port
/// (ephemeral unless `options.port` is set), prints `PORT <n>` on stdout so
/// the app can wire up `http://localhost:<n>/mcp`, and requires a bearer
/// token matching `ALAS_MCP_HTTP_TOKEN` on every request.
pub fn serve_http(env: &McpEnv, options: &HttpOptions) -> std::io::Result<()> {
    use std::io::Write;
    use std::net::TcpListener;

    let token = std::env::var("ALAS_MCP_HTTP_TOKEN").unwrap_or_default();
    let runtime = McpRuntime::new();
    let active_connections = Arc::new(AtomicUsize::new(0));

    // Bind IPv4 loopback first so the OS picks the port, then reuse that same
    // port for IPv6 loopback. We advertise `http://localhost:<port>` (the
    // enterprise allowlist matches the literal `http://localhost:*`, not
    // `127.0.0.1`), and `localhost` resolves to `::1` before `127.0.0.1` on
    // many modern clients (Node/undici, which the claude ACP adapter uses).
    // Serving both loopback families on the same port keeps the server
    // reachable regardless of resolution order — while staying loopback-only.
    // A failed bind returns before `PORT` is printed, so the caller sees EOF.
    let v4_listener = TcpListener::bind(("127.0.0.1", options.port.unwrap_or(0)))?;
    let port = v4_listener.local_addr()?.port();

    // Best-effort: a missing or busy IPv6 loopback must not sink the server.
    let v6_listener = match TcpListener::bind(("::1", port)) {
        Ok(listener) => Some(listener),
        Err(err) => {
            eprintln!("alas: mcp http ipv6 bind failed on port {port}: {err}");
            None
        }
    };

    if options.exit_with_parent {
        // The parent holds the write end of our stdin pipe; EOF (or a read
        // error) means it is gone, so take the server down with it.
        std::thread::Builder::new()
            .name("alas-mcp-http-parent-watch".into())
            .spawn(|| {
                use std::io::Read;
                let mut stdin = std::io::stdin();
                let mut buf = [0u8; 1024];
                while matches!(stdin.read(&mut buf), Ok(n) if n > 0) {}
                std::process::exit(0);
            })?;
    }

    println!("PORT {port}");
    std::io::stdout().flush()?;

    fn serve_one(
        env: McpEnv,
        listener: TcpListener,
        token: String,
        runtime: McpRuntime,
        active_connections: Arc<AtomicUsize>,
    ) {
        for stream in listener.incoming() {
            match stream {
                Ok(stream) => {
                    if !try_reserve_worker(&active_connections, MAX_HTTP_CONNECTION_WORKERS) {
                        reject_http_connection(stream);
                        continue;
                    }
                    let env = env.clone();
                    let token = token.clone();
                    let runtime = runtime.clone();
                    let active_connections = Arc::clone(&active_connections);
                    let worker_active_connections = Arc::clone(&active_connections);
                    let spawn = std::thread::Builder::new()
                        .name("alas-mcp-http-connection".into())
                        .spawn(move || {
                            let mut stream = stream;
                            if let Err(err) =
                                handle_http_connection(&env, &mut stream, &token, &runtime)
                            {
                                // A single bad connection must not take down the server.
                                eprintln!("alas: mcp http connection error: {err}");
                            }
                            release_worker(&worker_active_connections);
                        });
                    if spawn.is_err() {
                        release_worker(&active_connections);
                    }
                }
                Err(err) => eprintln!("alas: mcp http accept error: {err}"),
            }
        }
    }

    if let Some(v6) = v6_listener {
        let env = env.clone();
        let token = token.clone();
        let runtime = runtime.clone();
        let active_connections = Arc::clone(&active_connections);
        let _ = std::thread::Builder::new()
            .name("alas-mcp-http-v6".into())
            .spawn(move || serve_one(env, v6, token, runtime, active_connections));
    }
    serve_one(env.clone(), v4_listener, token, runtime, active_connections);
    Ok(())
}

fn reject_http_connection(mut stream: std::net::TcpStream) {
    use std::io::Write;

    let response = http_response(
        503,
        "text/plain",
        "too many concurrent MCP HTTP connections",
    );
    let _ = stream.write_all(response.as_bytes());
    let _ = stream.flush();
}

fn handle_http_connection(
    env: &McpEnv,
    stream: &mut std::net::TcpStream,
    token: &str,
    runtime: &McpRuntime,
) -> std::io::Result<()> {
    use std::io::{ErrorKind, Read, Write};
    // The accept loop is single-threaded, so a client that connects and never
    // sends a complete request must not wedge every other session. Bound the
    // (pre-auth) read with a timeout; on timeout we answer 400 and move on.
    let _ = stream.set_read_timeout(Some(HTTP_IO_TIMEOUT));

    // A 512 KiB `visual_show` html argument can grow several-fold under JSON
    // escaping; 4 MiB keeps every schema-valid call transportable.
    const MAX_REQUEST_BYTES: usize = 4 * 1024 * 1024;
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 8192];
    let request = loop {
        if buf.len() > MAX_REQUEST_BYTES {
            break Err("bad request");
        }
        if let Some(req) = parse_http_request(&buf) {
            break Ok(Some(req));
        }
        let read = match stream.read(&mut chunk) {
            Ok(read) => read,
            Err(err)
                if err.kind() == ErrorKind::WouldBlock || err.kind() == ErrorKind::TimedOut =>
            {
                // Client stalled mid-request; drop it so the loop stays free.
                break Err("request timeout");
            }
            Err(err) => return Err(err),
        };
        if read == 0 {
            // Peer hung up: accept whatever completed, else treat as malformed.
            break Ok(parse_http_request(&buf));
        }
        buf.extend_from_slice(&chunk[..read]);
    };

    let response = match request {
        Ok(Some(req)) => build_http_response(env, &req, token, runtime),
        Ok(None) => http_response(400, "text/plain", "bad request"),
        Err(message) => http_response(400, "text/plain", message),
    };
    let _ = stream.set_write_timeout(Some(HTTP_IO_TIMEOUT));
    stream.write_all(response.as_bytes())?;
    stream.flush()?;
    Ok(())
}

/// Claims the once-per-process HTTP hello; true only for the first caller.
fn claim_http_hello() -> bool {
    !HTTP_HELLO_SENT.swap(true, Ordering::SeqCst)
}

/// True iff `body` parses as JSON whose `method` opens a client's use of the
/// server: `initialize`, or `server/discover` for a 2026-07-28 client.
fn is_handshake_message(body: &str) -> bool {
    serde_json::from_str::<Value>(body)
        .ok()
        .and_then(|value| {
            value
                .get("method")
                .and_then(Value::as_str)
                .map(|method| method == "initialize" || method == "server/discover")
        })
        .unwrap_or(false)
}

fn build_http_response(
    env: &McpEnv,
    req: &HttpRequest,
    token: &str,
    runtime: &McpRuntime,
) -> String {
    // No token configured, or a mismatch, is a flat 401 with no detail so the
    // response never distinguishes "no token here" from "wrong token".
    if token.is_empty() || req.bearer.as_deref() != Some(token) {
        return http_response(401, "text/plain", "");
    }
    if req.method != "POST" || !req.path.starts_with("/mcp") {
        return http_response(404, "text/plain", "not found");
    }

    // Announce on the first authenticated request of any method — a server
    // respawned on its old port serves an already-initialized client that may
    // only ever send `tools/call` — and again on every `initialize` or
    // `server/discover`, a 2026-07-28 client's first request: the
    // supervisor reuses the process across ACP reattaches while the app clears
    // its registration per attach, so a reconnecting harness must re-announce.
    let first_request = claim_http_hello();
    if env.relay.is_none() && (first_request || is_handshake_message(&req.body)) {
        alas_client::send_hello(&env.socket, &env.session_id, "http");
    }

    let msg = match serde_json::from_str::<Value>(&req.body) {
        Ok(Value::Object(_)) => serde_json::from_str::<Value>(&req.body).ok(),
        Ok(_) => {
            return http_response(
                200,
                "application/json",
                &error_reply(Value::Null, -32600, "invalid request").to_string(),
            );
        }
        Err(_) => {
            return http_response(
                200,
                "application/json",
                &error_reply(Value::Null, -32700, "parse error").to_string(),
            );
        }
    };
    if let Some(msg) = msg {
        if let Some(cancel) = cancellation_command_for_message(&msg, &runtime.pending) {
            let _ = dispatch(env, &cancel);
            return http_response(202, "application/json", "");
        }
        match tools_call_command(&msg, &env.worktree_dir, env.tool_scope()) {
            Ok(Some((id, mut command))) if runs_on_worker(&command) => {
                let limit = if is_preview_cancel_command(&command) {
                    MAX_MCP_WORKERS
                } else {
                    MAX_MCP_PREVIEW_CALLS
                };
                if !try_reserve_worker(&runtime.active_workers, limit) {
                    return http_response(
                        200,
                        "application/json",
                        &error_reply(id, -32000, "too many concurrent Alas MCP worker calls")
                            .to_string(),
                    );
                }
                let key = register_pending_call(&runtime.pending, &id, &mut command);
                let still_pending = || {
                    key.as_ref().is_none_or(|key| {
                        runtime
                            .pending
                            .lock()
                            .map_or(true, |pending| pending.contains_key(key))
                    })
                };
                let dispatched = dispatch_session_wait(env, &command, still_pending);
                remove_pending_call(&runtime.pending, key.as_deref());
                release_worker(&runtime.active_workers);
                // An HTTP request still needs a reply once its wait is cancelled.
                let Some(dispatched) = dispatched else {
                    let reply = error_reply(id, -32800, "request cancelled");
                    return http_response(200, "application/json", &reply.to_string());
                };
                let result = match dispatched {
                    Ok(resp) => tool_result(&command, resp),
                    Err(err) => transport_error_result(&command, &err),
                };
                let reply = tool_call_reply(id, result);
                return http_response(200, "application/json", &reply.to_string());
            }
            Ok(Some(_)) => {}
            Ok(None) => {}
            Err(reply) => {
                return http_response(200, "application/json", &reply.to_string());
            }
        }
    }

    match handle_env_line(env, &req.body, |cmd| dispatch(env, cmd)) {
        Some(reply) => http_response(200, "application/json", &reply.to_string()),
        // Notifications (e.g. notifications/initialized) get no JSON-RPC reply.
        None => http_response(202, "application/json", ""),
    }
}

#[cfg(test)]
mod tests {
    use super::{
        CHILD_ONLY_TOOLS, HttpRequest, MODERN_PROTOCOL_VERSION, McpEnv, McpRuntime, PROTOCOL_VERSION,
        RelayScope, ToolScope,
        build_http_response, cancellation_command_for_message, command_for_tool, dispatch,
        env_from, handle_env_line, handle_line, handle_line_with_parent, http_response, initialize_result, is_peer_child,
        parse_http_request, register_pending_call, runs_on_worker, session_wait_timed_out,
        session_tool_definitions, tool_definitions_for_session, tool_result, tools_call_command, transport_error_result,
    };
    use alas_client::{Command, Response, TransportError, VisualOption, VisualQuestion};
    use serde_json::{Value, json};

    #[test]
    fn parses_post_body_and_token() {
        let raw = "POST /mcp HTTP/1.1\r\nAuthorization: Bearer TOK\r\nContent-Length: 2\r\n\r\n{}";
        let req = parse_http_request(raw.as_bytes()).unwrap();
        assert_eq!(req.bearer.as_deref(), Some("TOK"));
        assert_eq!(req.body, "{}");
    }

    #[test]
    fn multibyte_authorization_does_not_panic() {
        // A multibyte char within the first bytes of the header value must not
        // cause a non-char-boundary slice panic; it simply isn't a bearer.
        let raw = "POST /mcp HTTP/1.1\r\nAuthorization: Béarer x\r\nContent-Length: 0\r\n\r\n";
        let req = parse_http_request(raw.as_bytes()).unwrap();
        assert_eq!(req.bearer, None);
    }

    #[test]
    fn builds_json_http_response() {
        let resp = http_response(200, "application/json", "{\"ok\":true}");
        assert!(resp.starts_with("HTTP/1.1 200"));
        assert!(resp.contains("Content-Length: 11"));
        assert!(resp.ends_with("{\"ok\":true}"));
    }

    fn ok_dispatch(_: &alas_client::Command) -> Result<Response, alas_client::TransportError> {
        Ok(Response {
            ok: true,
            lines: None,
            error: None,
            exit_code: None,
        })
    }

    fn env<'a>(vars: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
        move |key| {
            vars.iter()
                .find(|(k, _)| *k == key)
                .map(|(_, v)| v.to_string())
        }
    }

    #[test]
    fn env_from_requires_both_vars() {
        assert!(
            env_from(env(&[
                ("ALAS_WORKTREE_DIR", "/wt"),
                ("ALAS_SESSION_ID", "s1")
            ]))
            .is_err()
        );
        assert!(
            env_from(env(&[
                ("ALAS_SOCKET_PATH", "/tmp/s"),
                ("ALAS_SESSION_ID", "s1")
            ]))
            .is_err()
        );
        assert!(
            env_from(env(&[
                ("ALAS_SOCKET_PATH", "/tmp/s"),
                ("ALAS_WORKTREE_DIR", "/wt")
            ]))
            .is_err()
        );
        assert!(
            env_from(env(&[
                ("ALAS_SOCKET_PATH", ""),
                ("ALAS_WORKTREE_DIR", "/wt"),
                ("ALAS_SESSION_ID", "s1")
            ]))
            .is_err()
        );
        let ok = env_from(env(&[
            ("ALAS_SOCKET_PATH", "/tmp/s"),
            ("ALAS_WORKTREE_DIR", "/wt"),
            ("ALAS_SESSION_ID", "s1"),
        ]))
        .unwrap();
        assert_eq!(ok.socket, std::path::PathBuf::from("/tmp/s"));
        assert_eq!(ok.worktree_dir, "/wt");
        assert_eq!(ok.session_id, "s1");
        assert!(!ok.workspace_only);
        let workspace = env_from(env(&[
            ("ALAS_SOCKET_PATH", "/tmp/s"),
            ("ALAS_WORKTREE_DIR", "/wt"),
            ("ALAS_SESSION_ID", "s1"),
            ("ALAS_MCP_WORKSPACE_ONLY", "true"),
        ]))
        .unwrap();
        assert!(workspace.workspace_only);
    }

    #[test]
    fn device_tools_are_hidden_and_refused_while_agents_may_not_use_simulators() {
        let base = [("ALAS_SOCKET_PATH", "/s"), ("ALAS_WORKTREE_DIR", "/wt"), ("ALAS_SESSION_ID", "s1")];
        assert_eq!(env_from(env(&base)).unwrap().tool_scope(), ToolScope::All);
        let mut off = base.to_vec();
        off.push(("ALAS_MCP_DEVICES", "0"));
        let scope = env_from(env(&off)).unwrap().tool_scope();
        let names: Vec<String> = tool_definitions_for_session(scope, None)
            .iter()
            .map(|t| t["name"].as_str().unwrap().to_string())
            .collect();
        assert!(!names.iter().any(|name| name.starts_with("device_")));
        assert!(names.iter().any(|name| name == "computer_apps"));
        let reply = handle_line_with_parent(&call("device_list", json!({})), "/wt", None, scope, |_| unreachable!()).unwrap();
        assert!(reply["error"]["message"].as_str().unwrap().starts_with("device_disabled:"));
    }

    #[test]
    fn headless_scope_hides_screen_bound_tools() {
        let env = env_from(env(&[
            ("ALAS_SOCKET_PATH", "/s"),
            ("ALAS_WORKTREE_DIR", "/wt"),
            ("ALAS_SESSION_ID", "s1"),
            ("ALAS_MCP_HEADLESS", "1"),
        ]))
        .unwrap();
        let scope = env.tool_scope();
        assert_eq!(scope, ToolScope::Headless);
        let listed = tool_definitions_for_session(scope, None);
        let names: Vec<&str> = listed.iter().map(|t| t["name"].as_str().unwrap()).collect();
        for hidden in [
            "open",
            "preview_list",
            "computer_apps",
            "vm_run",
            "vm_status",
            "device_list",
            "device_tap",
            "worktree_switch",
            "workspace_list",
            "workspace_focus",
        ] {
            assert!(!names.contains(&hidden), "{hidden}");
            let reply = handle_line_with_parent(&call(hidden, json!({})), "/wt", None, scope, |_| {
                unreachable!()
            })
            .unwrap();
            assert_eq!(
                reply["error"]["message"],
                json!(format!("Not available on a headless host: {hidden}"))
            );
        }
        for kept in [
            "session_new",
            "review",
            "review_comments",
            "visual_show",
            "worktree_new",
            "worktree_delete",
            "notify",
            "pr_create",
        ] {
            assert!(names.contains(&kept), "{kept}");
        }
        // A paired Mac shows the local-changes review, so review tools keep
        // the app's schemas: no target or session is required.
        let review_tools = |tools: Vec<Value>| -> Vec<Value> {
            tools
                .into_iter()
                .filter(|t| t["name"].as_str().is_some_and(|n| n.starts_with("review")))
                .collect()
        };
        assert_eq!(
            review_tools(listed.clone()),
            review_tools(tool_definitions_for_session(ToolScope::All, None))
        );
        for parent in [None, Some("p")] {
            let text = initialize_result(parent, scope)["instructions"].as_str().unwrap().to_string();
            for banned in ["open files", "preview", "workspace_", "workspace UI"] {
                assert!(!text.contains(banned), "{parent:?}: {banned}");
            }
        }
        // A delegated child keeps both filters.
        let child: Vec<String> = tool_definitions_for_session(scope, Some("p"))
            .iter()
            .map(|t| t["name"].as_str().unwrap().into())
            .collect();
        assert!(!child.contains(&"session_new".into()) && !child.contains(&"open".into()));
    }

    #[test]
    fn peer_child_discovery_omits_machine_and_workspace_tools() {
        let names = |parent: Option<&str>| -> Vec<String> {
            tool_definitions_for_session(ToolScope::All, parent)
                .iter()
                .map(|t| t["name"].as_str().unwrap().to_string())
                .collect()
        };
        let peer = names(Some("peer:mac-1"));
        let removed = |name: &str| {
            [
                "session_new",
                "session_wait",
                "session_interrupt",
                "open",
                "worktree_new",
                "worktree_delete",
                "worktree_switch",
            ]
            .contains(&name)
                || ["computer_", "vm_", "device_", "preview_", "workspace_"]
                    .iter()
                    .any(|prefix| name.starts_with(prefix))
        };
        assert_eq!(
            peer,
            names(None)
                .into_iter()
                .filter(|name| !removed(name))
                .collect::<Vec<_>>()
        );
        for kept in ["notify", "pr_create", "pr_status", "review", "worktree_list"] {
            assert!(peer.contains(&kept.to_string()), "{kept}");
        }
        // A local child keeps what a peer child loses.
        assert!(names(Some("parent")).contains(&"computer_click".to_string()));
    }

    #[test]
    fn peer_child_is_recognized_by_the_sentinel_parent() {
        assert!(is_peer_child(Some("peer:mac-1")));
        for other in [None, Some("peer:"), Some("parent-session"), Some("xpeer:a")] {
            assert!(!is_peer_child(other), "{other:?}");
        }
    }

    #[test]
    fn peer_child_initialize_instructions_name_the_final_message_as_the_report() {
        for scope in [ToolScope::All, ToolScope::Headless] {
            let text = initialize_result(Some("peer:mac-1"), scope)["instructions"]
                .as_str()
                .unwrap()
                .to_string();
            assert!(
                text.contains("Your final message is your report to the parent."),
                "{scope:?}"
            );
            assert!(!text.contains("session_send"), "{scope:?}");
        }
    }

    #[test]
    fn env_from_rejects_relative_worktree_dir() {
        assert!(
            env_from(env(&[
                ("ALAS_SOCKET_PATH", "/tmp/s"),
                ("ALAS_WORKTREE_DIR", "wt"),
                ("ALAS_SESSION_ID", "s1")
            ]))
            .is_err()
        );
    }

    #[test]
    fn hidden_tool_groups_leave_the_list_but_stay_callable() {
        let env = env_from(env(&[
            ("ALAS_SOCKET_PATH", "/tmp/s"),
            ("ALAS_WORKTREE_DIR", "/wt"),
            ("ALAS_SESSION_ID", "s1"),
            ("ALAS_MCP_HIDDEN_TOOL_GROUPS", "device, vm,session,bogus"),
        ]))
        .unwrap();
        let list = handle_env_line(&env, r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#, |_| {
            unreachable!()
        })
        .unwrap();
        let names: Vec<&str> = list["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|tool| tool["name"].as_str().unwrap())
            .collect();
        assert!(!names.iter().any(|name| name.starts_with("device_") || name.starts_with("vm_")));
        // Only hideable groups go: a core or unknown name hides nothing.
        assert!(names.contains(&"session_list") && names.contains(&"computer_click"));

        let mut dispatched = None;
        let call = handle_env_line(
            &env,
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"vm_status","arguments":{}}}"#,
            |command| {
                dispatched = Some(command.clone());
                ok_dispatch(command)
            },
        )
        .unwrap();
        assert_eq!(dispatched, Some(Command::VmStatus { vm: None }));
        assert_eq!(call["result"]["isError"], json!(false));
    }

    #[test]
    fn initialize_returns_server_info_and_tools_capability() {
        let line = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#;
        let reply = handle_line(line, "/wt", ok_dispatch).unwrap();
        assert_eq!(reply["id"], json!(1));
        assert_eq!(reply["result"]["protocolVersion"], json!(PROTOCOL_VERSION));
        assert_eq!(reply["result"]["serverInfo"]["name"], json!("alas"));
        assert!(reply["result"]["capabilities"]["tools"].is_object());
        assert!(reply["result"]["instructions"].is_string());
    }

    const MODERN_META: &str = r#""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"c","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}"#;

    #[test]
    fn discover_describes_the_server_without_letting_it_be_cached() {
        let line = format!(
            r#"{{"jsonrpc":"2.0","id":"d","method":"server/discover","params":{{{MODERN_META}}}}}"#
        );
        let result = handle_line(&line, "/wt", |_| unreachable!()).unwrap()["result"].clone();
        assert_eq!(result["resultType"], json!("complete"));
        assert_eq!(
            result["supportedVersions"],
            json!([MODERN_PROTOCOL_VERSION])
        );
        assert!(result["capabilities"]["tools"].is_object());
        assert_eq!(
            result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"],
            json!("alas")
        );
        assert_eq!(
            result["instructions"],
            initialize_result(None, ToolScope::All)["instructions"]
        );
        assert_eq!(
            (result["ttlMs"].clone(), result["cacheScope"].clone()),
            (json!(0), json!("private"))
        );
    }

    #[test]
    fn modern_requests_get_complete_results_without_a_handshake() {
        let list = format!(
            r#"{{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{{{MODERN_META}}}}}"#
        );
        let list = handle_line(&list, "/wt", |_| unreachable!()).unwrap()["result"].clone();
        assert_eq!(list["resultType"], json!("complete"));
        assert_eq!(
            (list["ttlMs"].clone(), list["cacheScope"].clone()),
            (json!(0), json!("private"))
        );

        let call = format!(
            r#"{{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{{"name":"vm_status","arguments":{{}},{MODERN_META}}}}}"#
        );
        let msg: Value = serde_json::from_str(&call).unwrap();
        assert!(matches!(
            tools_call_command(&msg, "/wt", ToolScope::All),
            Ok(Some(_))
        ));
        let reply = handle_line(&call, "/wt", ok_dispatch).unwrap();
        assert_eq!(reply["result"]["resultType"], json!("complete"));
        assert_eq!(reply["result"]["isError"], json!(false));
    }

    #[test]
    fn a_visual_names_the_tool_call_that_showed_it() {
        let call = |meta: &str| {
            let line = format!(
                r#"{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"visual_show","arguments":{{"title":"T","html":"<p>x</p>"}},"_meta":{{{meta}}}}}}}"#
            );
            let msg: Value = serde_json::from_str(&line).unwrap();
            let Ok(Some((_, command))) = tools_call_command(&msg, "/wt", ToolScope::All) else {
                panic!("expected a visual_show command");
            };
            let mut dispatched = None;
            handle_line(&line, "/wt", |cmd| {
                dispatched = Some(cmd.clone());
                ok_dispatch(cmd)
            });
            assert_eq!(dispatched.as_ref(), Some(&command), "both server paths agree");
            match command {
                Command::VisualShow { tool_call_id, .. } => tool_call_id,
                _ => unreachable!(),
            }
        };
        assert_eq!(call(r#""io.nlopez.alas/toolCallId":"acp-1""#), Some("acp-1".into()));
        assert_eq!(call(r#""claudecode/toolUseId":"toolu_1""#), Some("toolu_1".into()));
        assert_eq!(
            call(r#""io.nlopez.alas/toolCallId":"acp-1","claudecode/toolUseId":"toolu_1""#),
            Some("acp-1".into())
        );
        assert_eq!(call(""), None);
        let artifact = r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"artifact_publish","arguments":{"path":"a.html"},"_meta":{"io.nlopez.alas/toolCallId":"acp-2"}}}"#;
        let msg: Value = serde_json::from_str(artifact).unwrap();
        let Ok(Some((_, command))) = tools_call_command(&msg, "/wt", ToolScope::All) else {
            panic!("expected an artifact_publish command");
        };
        assert!(matches!(
            command,
            Command::ArtifactPublish { tool_call_id: Some(id), .. } if id == "acp-2"
        ));
    }

    #[test]
    fn artifact_publish_maps_arguments() {
        let command =
            command_for_tool("artifact_publish", &json!({ "path": " status.html ", "title": " T " }), "/wt")
                .unwrap();
        assert_eq!(
            command,
            Command::ArtifactPublish {
                path: "status.html".into(),
                title: Some("T".into()),
                note: None,
                tool_call_id: None,
            }
        );
        for args in [
            json!({}),
            json!({ "path": "  " }),
            json!({ "path": "a.html", "title": "x".repeat(121) }),
            json!({ "path": "a.html", "note": "x".repeat(501) }),
        ] {
            assert!(command_for_tool("artifact_publish", &args, "/wt").is_err(), "accepted {args}");
        }
    }

    #[test]
    fn a_request_for_another_protocol_version_is_refused_before_it_runs() {
        let call = r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"vm_status","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2099-01-01"}}}"#;
        let reply = handle_line(call, "/wt", |_| unreachable!()).unwrap();
        assert_eq!(reply["id"], json!(3));
        assert_eq!(reply["error"]["code"], json!(-32022));
        assert_eq!(
            reply["error"]["data"],
            json!({ "supported": [MODERN_PROTOCOL_VERSION], "requested": "2099-01-01" })
        );
        // The worker path the stdio and HTTP servers take refuses it too.
        let msg: Value = serde_json::from_str(call).unwrap();
        assert_eq!(
            tools_call_command(&msg, "/wt", ToolScope::All).unwrap_err(),
            reply
        );
    }

    #[test]
    fn delegated_initialize_instructions_route_results_through_session_report() {
        let instructions = initialize_result(Some("parent"), ToolScope::All)["instructions"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(instructions.contains("once with this server's session_report tool"));
        assert!(instructions.contains("Do not use SendMessage, ListAgents"));
        let root = initialize_result(None, ToolScope::All)["instructions"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(!root.contains("SendMessage"));
    }

    #[test]
    fn initialized_notification_gets_no_reply() {
        let line = r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#;
        assert_eq!(handle_line(line, "/wt", ok_dispatch), None);
    }

    #[test]
    fn ping_returns_empty_result() {
        let line = r#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#;
        let reply = handle_line(line, "/wt", ok_dispatch).unwrap();
        assert_eq!(reply["id"], json!("p1"));
        assert_eq!(reply["result"], json!({}));
    }

    #[test]
    fn command_for_notify_tool_validates_and_maps_arguments() {
        let cmd = command_for_tool(
            "notify",
            &json!({ "body": "Blocked on input", "title": "Need input", "level": "attention" }),
            "/wt",
        )
        .unwrap();
        assert_eq!(
            cmd,
            alas_client::Command::Notify {
                body: "Blocked on input".into(),
                title: Some("Need input".into()),
                level: Some("attention".into()),
            }
        );

        assert!(
            command_for_tool(
                "notify",
                &json!({ "body": "Done", "level": "urgent" }),
                "/wt"
            )
            .is_err()
        );
        assert!(command_for_tool("notify", &json!({ "title": "Missing body" }), "/wt").is_err());
    }

    #[test]
    fn visual_show_maps_arguments_and_keeps_html_bytes() {
        let cmd = command_for_tool(
            "visual_show",
            &json!({
                "title": " Layouts ",
                "html": "  <h2>Pick</h2>\n",
                "presentation": "card",
                "question": {
                    "prompt": "Which?",
                    "options": [{ "id": "a", "label": "One" }, { "id": "b", "label": "Two" }],
                    "allow_multiple": true
                }
            }),
            "/wt",
        )
        .unwrap();
        assert_eq!(
            cmd,
            Command::VisualShow {
                title: "Layouts".into(),
                html: "  <h2>Pick</h2>\n".into(),
                question: Some(VisualQuestion {
                    prompt: "Which?".into(),
                    options: vec![
                        VisualOption { id: "a".into(), label: "One".into() },
                        VisualOption { id: "b".into(), label: "Two".into() },
                    ],
                    allow_multiple: true,
                }),
                presentation: Some("card".into()),
                tool_call_id: None,
            }
        );
        let omitted = command_for_tool("visual_show", &json!({ "title": "T", "html": "<p>" }), "/wt").unwrap();
        assert!(matches!(omitted, Command::VisualShow { presentation: None, .. }));
    }

    #[test]
    fn visual_show_rejects_out_of_contract_arguments() {
        let one = json!([{ "id": "a", "label": "One" }]);
        let duplicate = json!([{ "id": "a", "label": "One" }, { "id": "a", "label": "Two" }]);
        let bad_id = json!([{ "id": "a b", "label": "One" }, { "id": "b", "label": "Two" }]);
        let cases = [
            json!({ "title": "T" }),
            json!({ "title": "T", "html": "   " }),
            json!({ "title": "T", "html": "x".repeat(512 * 1024 + 1) }),
            json!({ "title": "x".repeat(121), "html": "<p>" }),
            json!({ "title": "T", "html": "<p>", "question": { "prompt": "Q", "options": one } }),
            json!({ "title": "T", "html": "<p>", "question": { "prompt": "Q", "options": duplicate } }),
            json!({ "title": "T", "html": "<p>", "question": { "prompt": "Q", "options": bad_id } }),
            json!({ "title": "T", "html": "<p>", "question": "Which?" }),
            json!({ "title": "T", "html": "<p>", "presentation": "banner" }),
            json!({ "title": "T", "html": "<p>", "presentation": 3 }),
        ];
        for args in cases {
            let err = command_for_tool("visual_show", &args, "/wt").expect_err(&format!("accepted {args}"));
            if args.get("presentation").is_some() {
                assert!(err.contains("presentation must be \"embedded\" or \"card\""), "{err}");
            }
        }
    }

    #[test]
    fn visual_show_result_reports_the_visual_id() {
        let old = "Shown to the user as visual ABC. Their selection, if any, arrives as their next message. End your turn unless you have more to show.";
        let embedded = "Shown to the user as visual ABC, above your reply. Don't restate or describe it; reply with only what it doesn't already say.";
        let cases = [
            (r#"{"visual_id":"ABC"}"#, old),
            (r#"{"visual_id":"ABC","presentation":"card"}"#, old),
            (r#"{"visual_id":"ABC","presentation":"embedded"}"#, embedded),
        ];
        for (line, expected) in cases {
            let cmd = Command::VisualShow {
                title: "T".into(),
                html: "<p>".into(),
                question: None,
                presentation: None,
                tool_call_id: None,
            };
            let result = tool_result(
                &cmd,
                Response { ok: true, lines: Some(vec![line.into()]), error: None, exit_code: None },
            );
            assert_eq!(result["isError"], json!(false));
            assert_eq!(result["content"][0]["text"], json!(expected), "{line}");
        }
    }

    #[test]
    fn unknown_method_is_method_not_found() {
        let line = r#"{"jsonrpc":"2.0","id":2,"method":"resources/list"}"#;
        let reply = handle_line(line, "/wt", ok_dispatch).unwrap();
        assert_eq!(reply["error"]["code"], json!(-32601));
    }

    #[test]
    fn malformed_line_is_parse_error_with_null_id() {
        let reply = handle_line("{not json", "/wt", ok_dispatch).unwrap();
        assert_eq!(reply["error"]["code"], json!(-32700));
        assert_eq!(reply["id"], Value::Null);
    }

    #[test]
    fn non_object_json_line_is_invalid_request() {
        for line in [r#""hello""#, "42", "[1,2]", "true", "null"] {
            let reply = handle_line(line, "/wt", ok_dispatch).unwrap();
            assert_eq!(reply["error"]["code"], json!(-32600), "line: {line}");
            assert_eq!(reply["id"], Value::Null);
        }
    }

    #[test]
    fn tools_list_returns_all_tools() {
        let line = r#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#;
        let reply = handle_line(line, "/wt", ok_dispatch).unwrap();
        let tools = reply["result"]["tools"].as_array().unwrap();
        let names: Vec<&str> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert_eq!(
            names,
            [
                "open",
                "notify",
                "visual_show",
                "artifact_publish",
                "agent_list",
                "session_list",
                "session_new",
                "session_send",
                "session_read",
                "session_search",
                "session_wait",
                "session_interrupt",
                "worktree_list",
                "worktree_switch",
                "worktree_new",
                "worktree_delete",
                "review",
                "review_comments",
                "review_reply",
                "review_resolve",
                "review_comment_add",
                "review_finish",
                "pr_create",
                "pr_status",
                "stack_ship",
                "preview_list",
                "preview_open",
                "preview_navigate",
                "preview_reload",
                "preview_back",
                "preview_forward",
                "preview_inspect",
                "preview_capture",
                "preview_console",
                "preview_click",
                "preview_type",
                "preview_scroll",
                "preview_resize",
                "preview_wait",
                "preview_cancel",
                "computer_apps",
                "computer_screenshot",
                "computer_inspect",
                "computer_click",
                "computer_type",
                "computer_key",
                "computer_scroll",
                "computer_drag",
                "computer_open_app",
                "computer_wait",
                "computer_steps",
                "computer_menu",
                "vm_run",
                "vm_status",
                "device_list",
                "device_open",
                "device_snapshot",
                "device_screenshot",
                "device_tap",
                "device_swipe",
                "device_type",
                "device_button",
                "device_install",
                "device_launch",
                "device_set_appearance",
                "device_set_accessibility",
                "device_set_network",
                "device_clear_data",
                "device_set_slim",
                "device_set_permission",
                "device_set_location",
                "device_push",
                "device_open_url",
                "device_logs",
                "device_clipboard",
                "device_rotate",
                "device_record",
                "device_run_flow",
                "device_flow_record",
                "device_set_route",
                "workspace_list",
                "workspace_show",
                "workspace_switch",
                "workspace_focus"
            ]
        );
        assert!(!names.contains(&"workspace_create"));
        assert!(!names.contains(&"workspace_delete"));
        for tool in tools {
            assert!(tool["description"].as_str().unwrap().len() > 20);
            assert_eq!(tool["inputSchema"]["type"], json!("object"));
        }
        let open_schema = &reply["result"]["tools"][0]["inputSchema"];
        assert!(open_schema.get("oneOf").is_none());
        assert!(open_schema.get("anyOf").is_none());
    }

    #[test]
    fn workspace_tools_map_to_read_only_workspace_commands() {
        let checkout = "7D064822-8491-4E33-BD74-355FD2AB3330";
        let member = "C2476427-94B2-423F-A490-568775E8B309";

        assert_eq!(
            command_for_tool("workspace_list", &json!({}), "/wt").unwrap(),
            Command::WorkspaceList
        );
        assert_eq!(
            command_for_tool("workspace_show", &json!({ "checkout_id": checkout }), "/wt").unwrap(),
            Command::WorkspaceShow {
                checkout_id: checkout.into()
            }
        );
        assert_eq!(
            command_for_tool(
                "workspace_switch",
                &json!({ "checkout_id": checkout }),
                "/wt"
            )
            .unwrap(),
            Command::WorkspaceSwitch {
                checkout_id: checkout.into()
            }
        );
        assert_eq!(
            command_for_tool(
                "workspace_focus",
                &json!({ "checkout_id": checkout, "member_id": member }),
                "/wt"
            )
            .unwrap(),
            Command::WorkspaceFocus {
                checkout_id: checkout.into(),
                member_id: member.into()
            }
        );
        assert!(
            command_for_tool(
                "workspace_focus",
                &json!({ "checkout_id": checkout }),
                "/wt"
            )
            .is_err()
        );
    }

    #[test]
    fn workspace_mode_allows_fork_reads_and_keeps_project_tools_blocked() {
        let list = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |_| unreachable!(),
        )
        .unwrap();
        let names: Vec<_> = list["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|tool| tool["name"].as_str().unwrap())
            .collect();
        assert_eq!(
            names,
            vec![
                "visual_show",
                "artifact_publish",
                "session_read",
                "preview_list",
                "preview_open",
                "preview_navigate",
                "preview_reload",
                "preview_back",
                "preview_forward",
                "preview_inspect",
                "preview_capture",
                "preview_console",
                "preview_click",
                "preview_type",
                "preview_scroll",
                "preview_resize",
                "preview_wait",
                "preview_cancel",
                "workspace_list",
                "workspace_show",
                "workspace_switch",
                "workspace_focus"
            ]
        );

        let open = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"open","arguments":{"path":"README.md"}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |_| unreachable!(),
        )
        .unwrap();
        assert_eq!(open["error"]["code"], json!(-32602));

        let read = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"session_read","arguments":{"session_id":"fork"}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |command| {
                assert!(matches!(command, Command::SessionRead { session_id, .. } if session_id == "fork"));
                Ok(Response { ok: true, lines: Some(vec!["{}".into()]), error: None, exit_code: None })
            },
        )
        .unwrap();
        assert!(read.get("error").is_none());
        let send = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"session_send","arguments":{"session_id":"fork","prompt":"Run this"}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |_| unreachable!(),
        )
        .unwrap();
        assert_eq!(send["error"]["code"], json!(-32602));

        let artifact = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"artifact_publish","arguments":{"path":"a.html"}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |command| {
                assert!(matches!(command, Command::ArtifactPublish { path, .. } if path == "a.html"));
                Ok(Response { ok: true, lines: Some(vec!["{}".into()]), error: None, exit_code: None })
            },
        )
        .unwrap();
        assert!(artifact.get("error").is_none());

        let workspace = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"workspace_list","arguments":{}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |command| {
                assert_eq!(*command, Command::WorkspaceList);
                Ok(Response { ok: true, lines: Some(vec!["[]".into()]), error: None, exit_code: None })
            },
        )
        .unwrap();
        assert!(workspace.get("error").is_none());

        let preview = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"preview_list","arguments":{}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |command| {
                assert_eq!(*command, Command::Preview(alas_client::PreviewCommand::List));
                Ok(Response {
                    ok: true,
                    lines: Some(vec![r#"{"version":1,"previews":[]}"#.into()]),
                    error: None,
                    exit_code: None,
                })
            },
        )
        .unwrap();
        assert!(preview.get("error").is_none());

        let preview_open = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"preview_open","arguments":{"url":"http://127.0.0.1:5173"}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |command| {
                assert_eq!(
                    *command,
                    Command::Preview(alas_client::PreviewCommand::Open {
                        url: Some("http://127.0.0.1:5173".into()),
                        script_key: None,
                    })
                );
                Ok(Response {
                    ok: true,
                    lines: Some(vec![r#"{"version":1,"preview_id":"p1"}"#.into()]),
                    error: None,
                    exit_code: None,
                })
            },
        )
        .unwrap();
        assert!(preview_open.get("error").is_none());

        let visual = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"visual_show","arguments":{"title":"Pick","html":"<p>hi</p>"}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |command| {
                assert!(matches!(command, Command::VisualShow { title, .. } if title == "Pick"));
                Ok(Response {
                    ok: true,
                    lines: Some(vec![r#"{"visual_id":"v1"}"#.into()]),
                    error: None,
                    exit_code: None,
                })
            },
        )
        .unwrap();
        assert!(visual.get("error").is_none());
    }

    #[test]
    fn a_publish_without_a_reply_reports_an_unknown_outcome() {
        let create = Command::PrCreate {
            title: "t".into(),
            body: "b".into(),
            draft: false,
            base: None,
        };
        let text = |command: &Command, err: TransportError| {
            transport_error_result(command, &err)["content"][0]["text"]
                .as_str()
                .unwrap()
                .to_string()
        };
        assert!(text(&create, TransportError::Io).contains("Call pr_status before retrying"));
        assert!(text(&Command::StackShip, TransportError::Io).contains("stack_ship deadline"));
        // Nothing was sent, or the call is read-only: a plain failure.
        assert_eq!(text(&create, TransportError::Connect), "could not reach Alas");
        assert_eq!(text(&Command::StackShip, TransportError::Connect), "could not reach Alas");
        assert_eq!(text(&Command::PrStatus, TransportError::Connect), "could not reach Alas");
        // pr_status reached Alas but got no reply in time: it is slow, not down.
        assert!(text(&Command::PrStatus, TransportError::Io).contains("did not reply in time"));
    }

    #[test]
    fn relay_modes_list_and_accept_only_their_tools() {
        for (relay, allowed) in [
            (RelayScope::Visual, &["visual_show"][..]),
            (RelayScope::VisualArtifacts, &["artifact_publish", "visual_show"][..]),
            (
                RelayScope::Remote,
                &["artifact_publish", "pr_create", "pr_status", "visual_show"][..],
            ),
        ] {
            // Workspace and delegated restrictions must not widen a relay mode.
            let env = McpEnv {
                socket: "/tmp/alas-no-such-socket-for-relay-test".into(),
                worktree_dir: "/wt".into(),
                session_id: "s1".into(),
                parent_session_id: Some("parent".into()),
                workspace_only: true,
                headless: false,
                devices: true,
                hidden_tool_prefixes: Vec::new(),
                relay: Some(relay),
                transport: "stdio",
            };
            let scope = env.tool_scope();
            let instructions = initialize_result(Some("parent"), scope)["instructions"]
                .as_str()
                .unwrap()
                .to_string();
            for name in allowed {
                assert!(instructions.contains(name), "{relay:?} {name}");
            }
            assert!(!instructions.contains("session_send"), "{relay:?}");

            let list = handle_line_with_parent(
                r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
                "/wt",
                Some("parent"),
                scope,
                |_| unreachable!(),
            )
            .unwrap();
            let expected: Vec<Value> = session_tool_definitions(None)
                .into_iter()
                .filter(|tool| allowed.contains(&tool["name"].as_str().unwrap()))
                .collect();
            assert_eq!(list["result"]["tools"], json!(expected), "{relay:?}");
            if relay == RelayScope::Visual {
                assert!(!list["result"]["tools"].to_string().contains("artifact_publish"));
            }

            // Every other name, listed or hidden, is refused before dispatch on
            // both the shared path and the stdio/HTTP pre-parse path.
            let mut names: Vec<String> = session_tool_definitions(None)
                .iter()
                .map(|tool| tool["name"].as_str().unwrap().to_string())
                .filter(|name| !allowed.contains(&name.as_str()))
                .collect();
            names.extend(["resolve".to_string(), "workspace_create".to_string()]);
            for name in names {
                let line = call(&name, json!({}));
                let reply =
                    handle_line_with_parent(&line, "/wt", Some("parent"), scope, |_| unreachable!())
                        .unwrap();
                assert_eq!(reply["error"]["code"], json!(-32602), "{relay:?} {name}");
                assert_eq!(reply["error"]["message"], json!(format!("unknown tool: {name}")));
                let msg: Value = serde_json::from_str(&line).unwrap();
                assert!(tools_call_command(&msg, "/wt", scope).is_err(), "{relay:?} {name}");
            }
        }
    }

    #[test]
    fn workspace_only_preparsed_tool_call_accepts_preview_tools() {
        let msg: Value = serde_json::from_str(
            r#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"preview_open","arguments":{"url":"http://127.0.0.1:5173"}}}"#,
        )
        .unwrap();
        let (id, command) = tools_call_command(&msg, "/checkout", ToolScope::Workspace)
            .unwrap()
            .expect("preview tool call");
        assert_eq!(id, json!(9));
        assert_eq!(
            command,
            Command::Preview(alas_client::PreviewCommand::Open {
                url: Some("http://127.0.0.1:5173".into()),
                script_key: None,
            })
        );
    }

    #[test]
    fn child_role_reaches_the_session_request() {
        let command = command_for_tool(
            "session_new",
            &json!({"prompt": "Review", "role": "reviewer"}),
            "/wt",
        )
        .unwrap();
        let request = alas_client::build_session_request(&command, "parent".into(), "/wt".into());
        assert_eq!(request.params.unwrap()["role"], "reviewer");
    }

    #[test]
    fn delegated_child_discovery_omits_session_new_but_calls_still_reach_alas() {
        let tool_names = |parent: Option<&str>| -> Vec<String> {
            let list = handle_line_with_parent(
                r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
                "/wt",
                parent,
                ToolScope::All,
                |_| unreachable!(),
            )
            .unwrap();
            list["result"]["tools"]
                .as_array()
                .unwrap()
                .iter()
                .map(|tool| tool["name"].as_str().unwrap().to_string())
                .collect()
        };
        let root = tool_names(None);
        let child = tool_names(Some("parent-session"));
        assert!(root.iter().any(|name| name == "session_new"));
        assert!(!child.iter().any(|name| name == "session_new"));
        assert!(!root.iter().any(|name| name == "session_report"));
        assert_eq!(
            child
                .iter()
                .filter(|name| *name != "session_report")
                .cloned()
                .collect::<Vec<_>>(),
            root.iter()
                .filter(|name| !CHILD_ONLY_TOOLS.contains(&name.as_str()))
                .cloned()
                .collect::<Vec<_>>()
        );
        assert!(child.iter().any(|name| name == "session_report"));
        assert!(child.iter().any(|name| name == "session_read"));

        // Authorization stays server-side: a forged call is forwarded to
        // Alas, which rejects it.
        let mut forwarded = false;
        let reply = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"session_new","arguments":{"prompt":"x"}}}"#,
            "/wt",
            Some("parent-session"),
            ToolScope::All,
            |command| {
                assert!(matches!(command, Command::SessionNew { .. }));
                forwarded = true;
                Ok(Response {
                    ok: false,
                    lines: None,
                    error: Some("delegated sessions cannot create descendants".into()),
                    exit_code: None,
                })
            },
        )
        .unwrap();
        assert!(forwarded);
        assert_eq!(reply["result"]["isError"], json!(true));
    }

    #[test]
    fn pr_tools_stay_with_delegated_children_and_leave_workspace_checkouts() {
        let tool_names = |parent: Option<&str>, scope: ToolScope| -> Vec<String> {
            let list = handle_line_with_parent(
                r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
                "/wt",
                parent,
                scope,
                |_| unreachable!(),
            )
            .unwrap();
            list["result"]["tools"]
                .as_array()
                .unwrap()
                .iter()
                .map(|tool| tool["name"].as_str().unwrap().to_string())
                .collect()
        };
        let child = tool_names(Some("parent-session"), ToolScope::All);
        let checkout = tool_names(None, ToolScope::Workspace);
        for tool in ["pr_create", "pr_status", "stack_ship"] {
            assert!(child.iter().any(|name| name == tool), "child lacks {tool}");
            assert!(!checkout.iter().any(|name| name == tool), "checkout exposes {tool}");
        }

        let reply = handle_line_with_parent(
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"pr_status","arguments":{}}}"#,
            "/checkout",
            None,
            ToolScope::Workspace,
            |_| unreachable!(),
        )
        .unwrap();
        assert_eq!(reply["error"]["code"], json!(-32602));
    }

    #[test]
    fn preview_tools_validate_arguments_and_map_to_commands() {
        assert_eq!(
            command_for_tool(
                "preview_open",
                &json!({ "url": "http://127.0.0.1:5173" }),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::Preview(alas_client::PreviewCommand::Open {
                url: Some("http://127.0.0.1:5173".into()),
                script_key: None
            })
        );
        assert_eq!(
            command_for_tool(
                "preview_capture",
                &json!({ "preview_id": "p1", "element_id": "e1" }),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::Preview(alas_client::PreviewCommand::Capture {
                preview_id: "p1".into(),
                target: alas_client::PreviewCaptureTarget::Element {
                    element_id: "e1".into()
                }
            })
        );
        assert!(
            command_for_tool(
                "preview_open",
                &json!({ "url": "http://localhost", "script_key": "web" }),
                "/wt"
            )
            .is_err()
        );
        assert!(
            command_for_tool(
                "preview_inspect",
                &json!({ "preview_id": "p1", "limit": 101 }),
                "/wt"
            )
            .is_err()
        );
        assert!(
            command_for_tool(
                "preview_scroll",
                &json!({ "preview_id": "p1", "x": 0, "y": -100001 }),
                "/wt"
            )
            .is_err()
        );
        assert_eq!(
            command_for_tool(
                "preview_resize",
                &json!({ "preview_id": "p1", "width": 390, "height": 844 }),
                "/wt"
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Resize {
                preview_id: "p1".into(),
                size: Some((390, 844)),
            })
        );
        assert_eq!(
            command_for_tool(
                "preview_resize",
                &json!({ "preview_id": "p1", "fill": true }),
                "/wt"
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Resize {
                preview_id: "p1".into(),
                size: None,
            })
        );
        for arguments in [
            json!({ "preview_id": "p1" }),
            json!({ "preview_id": "p1", "width": 390 }),
            json!({ "preview_id": "p1", "width": 199, "height": 844 }),
            json!({ "preview_id": "p1", "fill": true, "width": 390, "height": 844 }),
        ] {
            assert!(command_for_tool("preview_resize", &arguments, "/wt").is_err());
        }
        assert!(
            command_for_tool(
                "preview_wait",
                &json!({ "preview_id": "p1", "condition": "hidden" }),
                "/wt"
            )
            .is_err()
        );
    }

    #[test]
    fn preview_tools_validate_swift_schema_bounds() {
        assert!(
            command_for_tool("preview_open", &json!({ "url": "h".repeat(8193) }), "/wt").is_err()
        );
        assert!(
            command_for_tool(
                "preview_inspect",
                &json!({ "preview_id": "p".repeat(4097) }),
                "/wt"
            )
            .is_err()
        );
        assert!(
            command_for_tool(
                "preview_type",
                &json!({ "preview_id": "p1", "element_id": "e1", "text": "é".repeat(20_001) }),
                "/wt"
            )
            .is_err()
        );
        assert!(
            command_for_tool(
                "preview_capture",
                &json!({ "preview_id": "p1", "region": { "x": 100001.0, "y": 0, "width": 1, "height": 1 } }),
                "/wt"
            )
            .is_err()
        );
        assert_eq!(
            command_for_tool(
                "preview_scroll",
                &json!({ "preview_id": "p1", "x": 0.5, "y": -1.25 }),
                "/wt"
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Scroll {
                preview_id: "p1".into(),
                x: 0.5,
                y: -1.25
            })
        );
    }

    #[test]
    fn cancellation_notification_maps_pending_preview_request_to_cancel_command() {
        let pending = std::sync::Mutex::new(std::collections::HashMap::from([(
            json!(7).to_string(),
            Command::Preview(alas_client::PreviewCommand::Wait {
                preview_id: "runtime-preview-id".into(),
                condition: alas_client::PreviewWaitCondition::Loaded,
                selector: None,
                timeout_ms: 20_000,
            }),
        )]));
        let msg: Value = serde_json::from_str(
            r#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7,"reason":"user requested cancellation"}}"#,
        )
        .unwrap();
        assert_eq!(
            cancellation_command_for_message(&msg, &pending),
            Some(Command::Preview(alas_client::PreviewCommand::Cancel {
                preview_id: "runtime-preview-id".into()
            }))
        );
    }

    #[test]
    fn cancellation_notification_maps_pending_computer_call_to_cancel_by_call_id() {
        use alas_client::ComputerCommand;
        let pending = std::sync::Mutex::new(std::collections::HashMap::new());
        // Its cancel goes to the VM the call named.
        let mut first = Command::Computer(
            ComputerCommand::Screenshot {
                window_id: 7,
                call_id: None,
            },
            Some(alas_client::VmGuest::Macos),
        );
        let mut second = Command::Computer(
            ComputerCommand::Wait {
                window_id: 7,
                query: "Done".into(),
                disappear: false,
                timeout_ms: 5000,
                limit: 100,
                call_id: None,
            },
            None,
        );
        assert!(register_pending_call(&pending, &json!(7), &mut first).is_some());
        assert!(register_pending_call(&pending, &json!(8), &mut second).is_some());
        let call_id = |command: &Command| match command {
            Command::Computer(computer, _) => computer.call_id().unwrap().to_string(),
            _ => unreachable!(),
        };
        assert_ne!(call_id(&first), call_id(&second));
        let msg: Value = serde_json::from_str(
            r#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}"#,
        )
        .unwrap();
        assert_eq!(
            cancellation_command_for_message(&msg, &pending),
            Some(Command::Computer(
                ComputerCommand::Cancel {
                    call_id: call_id(&first)
                },
                Some(alas_client::VmGuest::Macos)
            ))
        );
        assert!(!pending.lock().unwrap().contains_key(&json!(7).to_string()));
    }

    #[test]
    fn cancelling_a_pending_session_wait_vm_run_or_device_call_drops_it_without_an_app_command() {
        let commands = [
            Command::SessionWait {
                session_ids: vec!["child".into()],
                timeout_ms: None,
            },
            // Its worker closes the connection instead, which ends the run.
            Command::VmRun {
                command: "make".into(),
                timeout_seconds: None,
                vm: None,
            },
            // So does a device call's, which the app may be holding for the user.
            Command::Device(alas_client::DeviceCommand::Type {
                diff: true,
                udid: "U".into(),
                text: "hello".into(),
                include_screenshot: false,
            }),
        ];
        for mut command in commands {
            let pending = std::sync::Mutex::new(std::collections::HashMap::new());
            assert!(register_pending_call(&pending, &json!(9), &mut command).is_some());
            let msg: Value = serde_json::from_str(
                r#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":9}}"#,
            )
            .unwrap();
            assert_eq!(cancellation_command_for_message(&msg, &pending), None);
            assert!(pending.lock().unwrap().is_empty());
        }
    }

    #[test]
    fn session_wait_slices_continue_only_on_timed_out_replies() {
        let reply = |line: &str| Response {
            ok: true,
            lines: Some(vec![line.into()]),
            error: None,
            exit_code: None,
        };
        assert!(session_wait_timed_out(&reply(
            r#"{"sessions":[],"timed_out":true}"#
        )));
        assert!(!session_wait_timed_out(&reply(
            r#"{"sessions":[],"timed_out":false}"#
        )));
        assert!(!session_wait_timed_out(&Response {
            ok: false,
            lines: None,
            error: Some("denied".into()),
            exit_code: None,
        }));
    }

    #[test]
    fn http_cancellation_notification_uses_pending_preview_map() {
        for pending in [
            Command::Preview(alas_client::PreviewCommand::Wait {
                preview_id: "runtime-preview-id".into(),
                condition: alas_client::PreviewWaitCondition::Loaded,
                selector: None,
                timeout_ms: 20_000,
            }),
            Command::Computer(
                alas_client::ComputerCommand::Screenshot {
                    window_id: 7,
                    call_id: Some("42-1".into()),
                },
                None,
            ),
        ] {
            assert_http_cancellation_is_accepted(pending);
        }
    }

    fn assert_http_cancellation_is_accepted(pending: Command) {
        let runtime = McpRuntime::new();
        runtime
            .pending
            .lock()
            .unwrap()
            .insert(json!("wait-1").to_string(), pending);
        let env = McpEnv {
            socket: "/tmp/alas-no-such-socket-for-cancel-test".into(),
            worktree_dir: "/wt".into(),
            session_id: "s1".into(),
            parent_session_id: None,
            workspace_only: false,
            headless: false,
            devices: true,
            hidden_tool_prefixes: Vec::new(),
            relay: None,
            transport: "stdio",
        };
        let req = HttpRequest {
            method: "POST".into(),
            path: "/mcp".into(),
            bearer: Some("tok".into()),
            body: r#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"wait-1"}}"#.into(),
        };

        let response = build_http_response(&env, &req, "tok", &runtime);

        assert!(response.starts_with("HTTP/1.1 202 Accepted"));
    }

    #[test]
    fn preview_capture_result_extracts_mcp_image_and_keeps_metadata_text() {
        let line = json!({
            "version": 1,
            "url": "http://127.0.0.1:5173/",
            "captured_at": "2026-09-12T10:00:00Z",
            "viewport": { "width": 800, "height": 600 },
            "image": { "mime_type": "image/png", "data": "iVBORw0KGgo=" }
        })
        .to_string();
        let reply = handle_line(
            r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"preview_capture","arguments":{"preview_id":"p1"}}}"#,
            "/wt",
            |command| {
                assert!(matches!(
                    command,
                    Command::Preview(alas_client::PreviewCommand::Capture { .. })
                ));
                Ok(Response {
                    ok: true,
                    lines: Some(vec![line.clone()]),
                    error: None,
                    exit_code: None,
                })
            },
        )
        .unwrap();

        let content = reply["result"]["content"].as_array().unwrap();
        assert_eq!(content[0]["type"], json!("image"));
        assert_eq!(content[0]["mimeType"], json!("image/png"));
        assert_eq!(content[0]["data"], json!("iVBORw0KGgo="));
        assert_eq!(content[1]["type"], json!("text"));
        assert!(content[1]["text"].as_str().unwrap().contains("\"url\""));
        assert!(!content[1]["text"].as_str().unwrap().contains("\"image\""));
    }

    #[test]
    fn device_tools_validate_arguments_and_map_to_commands() {
        use alas_client::{DeviceCommand, DeviceSwipe, DeviceTarget};
        let map = |name: &str, args: Value| command_for_tool(name, &args, "/wt");
        assert_eq!(
            map("device_list", json!({})).unwrap(),
            Command::Device(DeviceCommand::List)
        );
        assert_eq!(
            map("device_snapshot", json!({ "udid": "U" })).unwrap(),
            Command::Device(DeviceCommand::Snapshot {
                udid: "U".into(),
                query: None,
                limit: 200
            })
        );
        assert_eq!(
            map("device_tap", json!({ "udid": "U", "ref": "s2e13" })).unwrap(),
            Command::Device(DeviceCommand::Tap {
                diff: true,
                udid: "U".into(),
                target: DeviceTarget::Ref("s2e13".into()),
                include_screenshot: false
            })
        );
        assert_eq!(
            map(
                "device_tap",
                json!({ "udid": "U", "x": 10, "y": 20.5, "include_screenshot": true })
            )
            .unwrap(),
            Command::Device(DeviceCommand::Tap {
                diff: true,
                udid: "U".into(),
                target: DeviceTarget::Point { x: 10.0, y: 20.5 },
                include_screenshot: true
            })
        );
        assert_eq!(
            map("device_swipe", json!({ "udid": "U", "direction": "up" })).unwrap(),
            Command::Device(DeviceCommand::Swipe {
                diff: true,
                udid: "U".into(),
                gesture: DeviceSwipe::Direction("up".into()),
                duration_ms: 300,
                include_screenshot: false
            })
        );
        assert_eq!(
            map("device_type", json!({ "udid": "U", "text": " " })).unwrap(),
            Command::Device(DeviceCommand::Type {
                diff: true,
                udid: "U".into(),
                text: " ".into(),
                include_screenshot: false
            })
        );
        let ok = map("device_button", json!({ "udid": "U", "name": "home" })).unwrap();
        assert!(runs_on_worker(&ok));
        assert_eq!(
            map(
                "device_flow_record",
                json!({ "udid": "U", "action": "start", "name": "login" })
            )
            .unwrap(),
            Command::Device(DeviceCommand::FlowRecord {
                udid: "U".into(),
                path: Some("/wt/.maestro/login.yaml".into())
            })
        );
        assert_eq!(
            map(
                "device_set_route",
                json!({ "udid": "U", "waypoints": [{ "latitude": 1, "longitude": 2 }, { "latitude": 3, "longitude": 4 }] })
            )
            .unwrap(),
            Command::Device(DeviceCommand::SetRoute {
                udid: "U".into(),
                waypoints: Some(vec![(1.0, 2.0), (3.0, 4.0)]),
                gpx_path: None,
                speed_kmh: 30.0
            })
        );
        assert_eq!(
            map("device_run_flow", json!({ "udid": "U", "path": ".maestro/a.yaml" })).unwrap(),
            Command::Device(DeviceCommand::RunFlow {
                udid: "U".into(),
                path: "/wt/.maestro/a.yaml".into()
            })
        );
        assert_eq!(
            map(
                "device_install",
                json!({ "udid": "U", "app_path": "build/../out/Hello.app" })
            )
            .unwrap(),
            Command::Device(DeviceCommand::Install {
                udid: "U".into(),
                app_path: "/wt/out/Hello.app".into()
            })
        );
        assert_eq!(
            map(
                "device_launch",
                json!({ "udid": "U", "bundle_id": "com.example.hello" })
            )
            .unwrap(),
            Command::Device(DeviceCommand::Launch {
                diff: true,
                udid: "U".into(),
                bundle_id: "com.example.hello".into()
            })
        );
        assert_eq!(
            map("device_set_appearance", json!({ "udid": "U", "appearance": "dark" })).unwrap(),
            Command::Device(DeviceCommand::SetAppearance {
                udid: "U".into(),
                appearance: Some("dark".into()),
                text_size: None,
                increase_contrast: None
            })
        );
        assert_eq!(
            map(
                "device_set_accessibility",
                json!({ "udid": "U", "voiceover": true, "color_filter": "grayscale" })
            )
            .unwrap(),
            Command::Device(DeviceCommand::SetAccessibility {
                udid: "U".into(),
                voiceover: Some(true),
                reduce_motion: None,
                button_shapes: None,
                reduce_transparency: None,
                color_filter: Some("grayscale".into()),
                liquid_glass: None,
            })
        );
        assert_eq!(
            map("device_set_location", json!({ "udid": "U", "clear": true })).unwrap(),
            Command::Device(DeviceCommand::SetLocation {
                udid: "U".into(),
                location: None
            })
        );
        assert_eq!(
            map(
                "device_push",
                json!({ "udid": "U", "bundle_id": "b", "payload": { "aps": { "alert": "hi" } } })
            )
            .unwrap(),
            Command::Device(DeviceCommand::Push {
                udid: "U".into(),
                bundle_id: "b".into(),
                payload: json!({ "aps": { "alert": "hi" } })
            })
        );
        assert_eq!(
            map("device_logs", json!({ "udid": "U" })).unwrap(),
            Command::Device(DeviceCommand::Logs {
                udid: "U".into(),
                since_seconds: 60,
                bundle_id: None,
                level: "default".into(),
                include_apple: false,
                query: None,
                limit: 200
            })
        );
        assert_eq!(
            map("device_button", json!({ "udid": "U", "name": "home", "diff": false })).unwrap(),
            Command::Device(DeviceCommand::Button {
                udid: "U".into(),
                name: "home".into(),
                include_screenshot: false,
                diff: false
            })
        );
        assert_eq!(
            map("device_rotate", json!({ "udid": "U", "orientation": "landscape_left" })).unwrap(),
            Command::Device(DeviceCommand::Rotate {
                diff: true,
                udid: "U".into(),
                orientation: "landscape_left".into()
            })
        );
        assert_eq!(
            map("device_clipboard", json!({ "udid": "U", "text": "é" })).unwrap(),
            Command::Device(DeviceCommand::Clipboard {
                udid: "U".into(),
                text: Some("é".into())
            })
        );
        for (name, args, error) in [
            ("device_tap", json!({ "udid": "U", "window_id": 1, "x": 1, "y": 1 }), "device_tap does not accept 'window_id'"),
            ("device_tap", json!({ "udid": "U", "ref": "s1e1", "x": 1, "y": 1 }), "pass either 'ref' or 'x' and 'y', not both"),
            ("device_tap", json!({ "udid": "U", "x": 1 }), "pass 'ref', or both 'x' and 'y'"),
            ("device_tap", json!({ "udid": "U", "ref": "e1" }), "ref must be a ref such as s2e3 from device_snapshot"),
            ("device_swipe", json!({ "udid": "U", "direction": "up", "from_x": 1 }), "pass either 'direction' or the from/to points, not both"),
            ("device_button", json!({ "udid": "U", "name": "volume" }), "name must be one of home, lock, siri, side_button, app_switcher, back, volume_up, volume_down"),
            ("device_snapshot", json!({ "udid": "U", "limit": 0 }), "limit must be an integer from 1 to 1000"),
            ("device_snapshot", json!({ "udid": "U", "limit": 1001 }), "limit must be an integer from 1 to 1000"),
            ("device_type", json!({ "udid": "U", "text": "" }), "text must be a non-empty string of at most 4096 bytes"),
            ("device_open", json!({}), "missing required argument 'udid'"),
            ("device_install", json!({ "udid": "U" }), "missing required argument 'app_path'"),
            ("device_launch", json!({ "udid": "U", "bundle_id": "x", "app_path": "/a.app" }), "device_launch does not accept 'app_path'"),
            ("device_set_appearance", json!({ "udid": "U" }), "pass at least one of appearance, text_size, increase_contrast"),
            ("device_set_network", json!({ "udid": "U" }), "pass at least one of wifi, data"),
            ("device_set_slim", json!({ "udid": "U" }), "missing required argument 'on'"),
            ("device_set_slim", json!({ "udid": "U", "on": "yes" }), "on must be a boolean"),
            ("device_flow_record", json!({ "udid": "U", "action": "start" }), "missing required argument 'name'"),
            ("device_flow_record", json!({ "udid": "U", "action": "start", "name": "../x" }), "name may only use letters, digits, '_' and '-'"),
            ("device_flow_record", json!({ "udid": "U", "action": "stop", "name": "x" }), "name is only for start"),
            ("device_set_route", json!({ "udid": "U" }), "pass either waypoints or gpx_path"),
            ("device_set_route", json!({ "udid": "U", "waypoints": [{ "latitude": 1, "longitude": 2 }] }), "waypoints must be an array of 2 to 10000 points"),
            ("device_set_route", json!({ "udid": "U", "gpx_path": "a.gpx", "speed_kmh": 0 }), "speed_kmh must be a number from 1 to 500"),
            ("device_set_accessibility", json!({ "udid": "U" }), "pass at least one of voiceover, reduce_motion, button_shapes, reduce_transparency, color_filter, liquid_glass"),
            ("device_set_accessibility", json!({ "udid": "U", "liquid_glass": "frosted" }), "liquid_glass must be one of clear, tinted"),
            ("device_set_permission", json!({ "udid": "U", "bundle_id": "b", "service": "camera", "action": "grant" }), "service must be one of all, calendar, contacts-limited, contacts, location, location-always, photos-add, photos, media-library, microphone, motion, reminders, siri"),
            ("device_set_location", json!({ "udid": "U", "latitude": 91, "longitude": 0 }), "latitude must be a number from -90 to 90"),
            ("device_set_location", json!({ "udid": "U" }), "pass latitude and longitude, or clear: true"),
            ("device_push", json!({ "udid": "U", "bundle_id": "b", "payload": { "alert": "hi" } }), "payload must be a JSON object with an 'aps' object, at most 4096 bytes"),
            ("device_open_url", json!({ "udid": "U", "url": "nothing" }), "url must have a scheme, such as https: or myapp:"),
            ("device_logs", json!({ "udid": "U", "since_seconds": 601 }), "since_seconds must be an integer from 1 to 600"),
            ("device_logs", json!({ "udid": "U", "level": "verbose" }), "level must be one of default, info, debug, error"),
            ("device_clipboard", json!({ "udid": "U", "text": 1 }), "text must be a string of at most 65536 bytes"),
            ("device_rotate", json!({ "udid": "U" }), "missing required argument 'orientation'"),
            ("device_record", json!({ "udid": "U", "action": "pause" }), "action must be one of start, stop"),
        ] {
            assert_eq!(map(name, args).unwrap_err(), error, "{name}");
        }
    }

    #[test]
    fn device_screenshots_return_mcp_images() {
        let line = json!({
            "width": 589,
            "height": 1280,
            "image": { "mime_type": "image/png", "data": "iVBORw0KGgo=" }
        })
        .to_string();
        for request in [
            r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"device_screenshot","arguments":{"udid":"U"}}}"#,
            r#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"device_button","arguments":{"udid":"U","name":"home","include_screenshot":true}}}"#,
        ] {
            let reply = handle_line(request, "/wt", |_| {
                Ok(Response {
                    ok: true,
                    lines: Some(vec![line.clone()]),
                    error: None,
                    exit_code: None,
                })
            })
            .unwrap();
            let content = reply["result"]["content"].as_array().unwrap();
            assert_eq!(content[0]["type"], json!("image"));
            assert_eq!(content[0]["data"], json!("iVBORw0KGgo="));
            assert!(content[1]["text"].as_str().unwrap().contains("\"width\""));
            assert!(!content[1]["text"].as_str().unwrap().contains("\"image\""));
        }
    }

    #[test]
    fn device_tools_mark_what_they_change_and_stay_out_of_relays_and_workspace_mode() {
        let tools = session_tool_definitions(None);
        let annotation = |name: &str, hint: &str| {
            tools.iter().find(|tool| tool["name"] == json!(name)).unwrap()["annotations"][hint]
                .clone()
        };
        for name in ["device_list", "device_snapshot", "device_screenshot", "device_logs"] {
            assert_eq!(annotation(name, "readOnlyHint"), json!(true), "{name}");
        }
        for name in ["device_open", "device_tap", "device_swipe", "device_type", "device_button", "device_install", "device_launch", "device_set_appearance", "device_set_accessibility", "device_set_network", "device_clear_data", "device_set_slim", "device_set_permission", "device_set_location", "device_push", "device_open_url", "device_run_flow", "device_set_route"] {
            assert_eq!(annotation(name, "destructiveHint"), json!(true), "{name}");
        }
        for scope in [
            ToolScope::Visual,
            ToolScope::VisualArtifacts,
            ToolScope::Remote,
            ToolScope::Workspace,
        ] {
            assert!(super::tool_definitions_for_mode(scope)
                .iter()
                .all(|tool| !tool["name"].as_str().unwrap().starts_with("device_")));
        }
    }

    #[test]
    fn vm_tools_validate_arguments_and_map_to_commands() {
        assert_eq!(
            command_for_tool("vm_run", &json!({ "command": "open -a Safari" }), "/wt").unwrap(),
            Command::VmRun {
                command: "open -a Safari".into(),
                timeout_seconds: None,
                vm: None
            }
        );
        let ranged = command_for_tool(
            "vm_run",
            &json!({ "command": "make", "timeout_seconds": 600 }),
            "/wt",
        )
        .unwrap();
        assert_eq!(
            ranged,
            Command::VmRun {
                command: "make".into(),
                timeout_seconds: Some(600),
                vm: None
            }
        );
        // Up to ten minutes in the guest: never on the stdio loop.
        assert!(runs_on_worker(&ranged));
        assert_eq!(
            command_for_tool("vm_status", &json!({}), "/wt").unwrap(),
            Command::VmStatus { vm: None }
        );
        // Waits on the guest helper's hello for seconds.
        assert!(runs_on_worker(&Command::VmStatus { vm: None }));
        assert_eq!(
            command_for_tool(
                "vm_run",
                &json!({ "command": "uname -a", "vm": "linux" }),
                "/wt"
            )
            .unwrap(),
            Command::VmRun {
                command: "uname -a".into(),
                timeout_seconds: None,
                vm: Some(alas_client::VmGuest::Linux)
            }
        );
        assert_eq!(
            command_for_tool("vm_status", &json!({ "vm": "macos" }), "/wt").unwrap(),
            Command::VmStatus {
                vm: Some(alas_client::VmGuest::Macos)
            }
        );
        for (name, args) in [
            ("vm_run", json!({})),
            ("vm_run", json!({ "command": "  " })),
            ("vm_run", json!({ "command": 7 })),
            ("vm_run", json!({ "command": "ls", "timeout_seconds": 0 })),
            ("vm_run", json!({ "command": "ls", "timeout_seconds": 601 })),
            ("vm_run", json!({ "command": "ls", "cwd": "/tmp" })),
            ("vm_status", json!({ "verbose": true })),
            ("vm_status", json!({ "vm": "macOS" })),
            ("vm_run", json!({ "command": "ls", "vm": "windows" })),
        ] {
            assert!(
                command_for_tool(name, &args, "/wt").is_err(),
                "{name} {args}"
            );
        }
    }

    #[test]
    fn vm_tool_docs_say_a_stopped_vm_starts_and_when_to_retry() {
        for tool in super::computer_tool_definitions()
            .into_iter()
            .chain(super::vm_tool_definitions())
            .filter(|tool| tool["name"] != "vm_status")
        {
            let text = format!(
                "{} {}",
                tool["description"].as_str().unwrap(),
                tool["inputSchema"]["properties"]["vm"]["description"]
                    .as_str()
                    .unwrap()
            );
            let name = tool["name"].as_str().unwrap();
            assert!(text.contains("starts by itself"), "{name}");
            assert!(text.contains("computer_vm_starting"), "{name}");
            assert!(text.contains("computer_vm_slot_pending"), "{name}");
            assert!(text.contains("computer_user_active"), "{name}");
        }
    }

    #[test]
    fn vm_and_computer_tools_take_an_optional_vm() {
        let tools: Vec<Value> = super::computer_tool_definitions()
            .into_iter()
            .chain(super::vm_tool_definitions())
            .collect();
        assert_eq!(tools.len(), 14);
        for tool in &tools {
            let name = tool["name"].as_str().unwrap();
            let schema = &tool["inputSchema"];
            assert_eq!(
                schema["properties"]["vm"]["enum"],
                json!(["macos", "linux"]),
                "{name}"
            );
            let required = schema["required"].as_array().cloned().unwrap_or_default();
            assert!(!required.contains(&json!("vm")), "{name}");
        }
        // A Linux VM names apps by their `.desktop` id.
        let open_app = tools
            .iter()
            .find(|tool| tool["name"] == "computer_open_app")
            .unwrap();
        assert!(
            open_app["inputSchema"]["properties"]["bundle_id"]["description"]
                .as_str()
                .unwrap()
                .contains("`.desktop` id")
        );
        // Every computer tool takes `vm`, with arguments it otherwise accepts.
        for (tool, args) in [
            ("computer_apps", json!({})),
            ("computer_screenshot", json!({ "window_id": 7 })),
            ("computer_inspect", json!({ "window_id": 7 })),
            ("computer_click", json!({ "window_id": 7, "ref": "e1" })),
            ("computer_type", json!({ "window_id": 7, "text": "a" })),
            ("computer_key", json!({ "window_id": 7, "keys": "a" })),
            (
                "computer_scroll",
                json!({ "window_id": 7, "ref": "e1", "dy": 1 }),
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_ref": "e2" }),
            ),
            ("computer_open_app", json!({ "name": "Notes" })),
            ("computer_wait", json!({ "window_id": 7, "query": "x" })),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "key", "keys": "a" }] }),
            ),
            ("computer_menu", json!({ "window_id": 7, "list": [] })),
        ] {
            let mut named = args.clone();
            named["vm"] = json!("linux");
            let unnamed = command_for_tool(tool, &args, "/wt").unwrap();
            let Command::Computer(computer, None) = unnamed else {
                panic!("{tool}: {unnamed:?}");
            };
            assert_eq!(
                command_for_tool(tool, &named, "/wt").unwrap(),
                Command::Computer(computer, Some(alas_client::VmGuest::Linux)),
                "{tool}"
            );
        }
    }

    #[test]
    fn computer_tools_validate_arguments_and_map_to_commands() {
        use alas_client::{ComputerCommand, ComputerStep, ComputerStepTarget};
        assert_eq!(
            command_for_tool("computer_apps", &json!({}), "/wt").unwrap(),
            Command::Computer(ComputerCommand::Apps { call_id: None }, None)
        );
        assert_eq!(
            command_for_tool("computer_screenshot", &json!({ "window_id": 7 }), "/wt").unwrap(),
            Command::Computer(
                ComputerCommand::Screenshot {
                    window_id: 7,
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            command_for_tool(
                "computer_inspect",
                &json!({ "window_id": 7, "query": "Save" }),
                "/wt"
            )
            .unwrap(),
            Command::Computer(
                ComputerCommand::Inspect {
                    window_id: 7,
                    query: Some("Save".into()),
                    limit: 300,
                    max_depth: 32,
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            command_for_tool(
                "computer_inspect",
                &json!({ "window_id": 7, "max_depth": 32 }),
                "/wt"
            )
            .unwrap(),
            Command::Computer(
                ComputerCommand::Inspect {
                    window_id: 7,
                    query: None,
                    limit: 300,
                    max_depth: 32,
                    call_id: None
                },
                None
            )
        );
        let post = alas_client::ComputerPost::default();
        let at = |x, y| alas_client::ComputerTarget::Point { x, y };
        let element = |value: &str| alas_client::ComputerTarget::Ref(value.into());
        for (tool, args, expected) in [
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e12", "button": "right", "count": 2, "delivery": "direct" }),
                ComputerCommand::Click {
                    window_id: 7,
                    target: element("e12"),
                    button: "right".into(),
                    count: 2,
                    direct: true,
                    post: post.clone(),
                    call_id: None,
                },
            ),
            (
                "computer_type",
                json!({ "window_id": 7, "text": " hi ", "ref": "e1", "mode": "replace", "include_screenshot": true, "limit": 5, "query": "ok", "max_depth": 20 }),
                ComputerCommand::Type {
                    window_id: 7,
                    text: " hi ".into(),
                    element: Some("e1".into()),
                    replace: true,
                    direct: false,
                    post: alas_client::ComputerPost {
                        limit: 5,
                        query: Some("ok".into()),
                        max_depth: Some(20),
                        include_screenshot: true,
                    },
                    call_id: None,
                },
            ),
            (
                "computer_key",
                json!({ "window_id": 7, "keys": "cmd+s" }),
                ComputerCommand::Key {
                    window_id: 7,
                    keys: "cmd+s".into(),
                    direct: false,
                    post: post.clone(),
                    call_id: None,
                },
            ),
            (
                "computer_scroll",
                json!({ "window_id": 7, "x": 10.5, "y": 0, "dy": -3 }),
                ComputerCommand::Scroll {
                    window_id: 7,
                    target: at(10.5, 0.0),
                    dx: 0,
                    dy: -3,
                    direct: false,
                    post: post.clone(),
                    call_id: None,
                },
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_window_id": 9, "to_ref": "e4" }),
                ComputerCommand::Drag {
                    window_id: 7,
                    from: element("e1"),
                    to_window_id: Some(9),
                    to: element("e4"),
                    modifiers: vec![],
                    direct: false,
                    post: post.clone(),
                    call_id: None,
                },
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_ref": "e2", "modifiers": ["option", "shift"], "delivery": "direct" }),
                ComputerCommand::Drag {
                    window_id: 7,
                    from: element("e1"),
                    to_window_id: None,
                    to: element("e2"),
                    modifiers: vec!["option".into(), "shift".into()],
                    direct: true,
                    post: post.clone(),
                    call_id: None,
                },
            ),
            (
                "computer_open_app",
                json!({ "bundle_id": "com.apple.TextEdit" }),
                ComputerCommand::OpenApp {
                    name: None,
                    bundle_id: Some("com.apple.TextEdit".into()),
                    call_id: None,
                },
            ),
            (
                "computer_wait",
                json!({ "window_id": 7, "query": "Done", "condition": "disappear", "timeout_ms": 100 }),
                ComputerCommand::Wait {
                    window_id: 7,
                    query: "Done".into(),
                    disappear: true,
                    timeout_ms: 100,
                    limit: 100,
                    call_id: None,
                },
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "include_screenshot": true, "steps": [
                    { "action": "click", "ref": "e1" },
                    { "action": "click", "x": 1, "y": 2, "button": "right", "count": 2, "delivery": "direct" },
                    { "action": "type", "text": "a", "find": "Name", "mode": "replace" },
                    { "action": "type", "text": "b" },
                    { "action": "key", "keys": "return" },
                    { "action": "scroll", "find": "List", "dy": 3 },
                    { "action": "wait", "query": "Done", "condition": "disappear", "timeout_ms": 100 },
                    { "action": "menu", "path": ["File", "Save"] }
                ] }),
                ComputerCommand::Steps {
                    window_id: 7,
                    steps: vec![
                        ComputerStep::Click {
                            target: ComputerStepTarget::Ref("e1".into()),
                            button: "left".into(),
                            count: 1,
                            direct: false,
                        },
                        ComputerStep::Click {
                            target: ComputerStepTarget::Point { x: 1.0, y: 2.0 },
                            button: "right".into(),
                            count: 2,
                            direct: true,
                        },
                        ComputerStep::Type {
                            text: "a".into(),
                            target: Some(ComputerStepTarget::Find("Name".into())),
                            replace: true,
                            direct: false,
                        },
                        ComputerStep::Type {
                            text: "b".into(),
                            target: None,
                            replace: false,
                            direct: false,
                        },
                        ComputerStep::Key {
                            keys: "return".into(),
                            direct: false,
                        },
                        ComputerStep::Scroll {
                            target: ComputerStepTarget::Find("List".into()),
                            dx: 0,
                            dy: 3,
                            direct: false,
                        },
                        ComputerStep::Wait {
                            query: "Done".into(),
                            disappear: true,
                            timeout_ms: 100,
                        },
                        ComputerStep::Menu {
                            path: vec!["File".into(), "Save".into()],
                        },
                    ],
                    include_screenshot: true,
                    call_id: None,
                },
            ),
            (
                "computer_menu",
                json!({ "window_id": 7, "path": ["File", "Save"], "limit": 5, "query": "ok", "max_depth": 20, "include_screenshot": true }),
                ComputerCommand::Menu {
                    window_id: 7,
                    path: Some(vec!["File".into(), "Save".into()]),
                    list: None,
                    post: alas_client::ComputerPost {
                        limit: 5,
                        query: Some("ok".into()),
                        max_depth: Some(20),
                        include_screenshot: true,
                    },
                    call_id: None,
                },
            ),
            (
                "computer_menu",
                json!({ "window_id": 7, "list": [] }),
                ComputerCommand::Menu {
                    window_id: 7,
                    path: None,
                    list: Some(vec![]),
                    post: post.clone(),
                    call_id: None,
                },
            ),
        ] {
            assert_eq!(
                command_for_tool(tool, &args, "/wt").unwrap(),
                Command::Computer(expected, None),
                "{tool} {args}"
            );
        }
        let long_query = "q".repeat(257);
        let long_text = "a".repeat(10001);
        // 10000 characters of 4 bytes each is the largest accepted text: 40000 bytes.
        let wide_text = "\u{1F600}".repeat(10000);
        assert!(
            command_for_tool(
                "computer_type",
                &json!({ "window_id": 7, "text": wide_text }),
                "/wt"
            )
            .is_ok()
        );
        for (tool, args) in [
            ("computer_click", json!({ "window_id": 7 })),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "x": 1, "y": 2 }),
            ),
            ("computer_click", json!({ "window_id": 7, "x": 1 })),
            (
                "computer_click",
                json!({ "window_id": 7, "x": 1, "y": 100001 }),
            ),
            ("computer_click", json!({ "window_id": 7, "x": -1, "y": 1 })),
            ("computer_click", json!({ "window_id": 7, "ref": "e0" })),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e123456" }),
            ),
            ("computer_click", json!({ "window_id": 7, "ref": "12" })),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "count": 3 }),
            ),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "button": "middle" }),
            ),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "delivery": "teleport" }),
            ),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "text": "x" }),
            ),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "limit": 0 }),
            ),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "include_screenshot": "yes" }),
            ),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "call_id": "forged" }),
            ),
            ("computer_type", json!({ "window_id": 7, "text": "" })),
            (
                "computer_type",
                json!({ "window_id": 7, "text": long_text }),
            ),
            (
                "computer_type",
                json!({ "window_id": 7, "text": "x", "mode": "replace" }),
            ),
            (
                "computer_type",
                json!({ "window_id": 7, "text": "x", "x": 1, "y": 1 }),
            ),
            ("computer_type", json!({ "window_id": 7 })),
            ("computer_key", json!({ "window_id": 7, "keys": "  " })),
            (
                "computer_key",
                json!({ "window_id": 7, "keys": "k".repeat(65) }),
            ),
            (
                "computer_key",
                json!({ "window_id": 7, "keys": "a", "ref": "e1" }),
            ),
            ("computer_scroll", json!({ "window_id": 7, "ref": "e1" })),
            (
                "computer_scroll",
                json!({ "window_id": 7, "ref": "e1", "dx": 0, "dy": 0 }),
            ),
            (
                "computer_scroll",
                json!({ "window_id": 7, "ref": "e1", "dy": 101 }),
            ),
            (
                "computer_scroll",
                json!({ "window_id": 7, "ref": "e1", "dx": -101 }),
            ),
            ("computer_drag", json!({ "window_id": 7, "ref": "e1" })),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_ref": "e2", "modifiers": ["option", "option"] }),
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_ref": "e2", "modifiers": ["fn"] }),
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_ref": "e2", "modifiers": "option" }),
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_window_id": -1, "to_ref": "e2" }),
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_window_id": 4294967296u64, "to_ref": "e2" }),
            ),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "to_window_id": 2 }),
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_x": 1 }),
            ),
            (
                "computer_drag",
                json!({ "window_id": 7, "ref": "e1", "to_ref": "e2", "to_x": 1, "to_y": 1 }),
            ),
            ("computer_open_app", json!({})),
            (
                "computer_open_app",
                json!({ "name": "A", "bundle_id": "b" }),
            ),
            ("computer_open_app", json!({ "name": "  " })),
            ("computer_open_app", json!({ "name": "n".repeat(257) })),
            ("computer_open_app", json!({ "name": "A", "window_id": 7 })),
            ("computer_wait", json!({ "window_id": 7 })),
            ("computer_wait", json!({ "window_id": 7, "query": "  " })),
            (
                "computer_wait",
                json!({ "window_id": 7, "query": "x", "timeout_ms": 99 }),
            ),
            (
                "computer_wait",
                json!({ "window_id": 7, "query": "x", "timeout_ms": 20001 }),
            ),
            (
                "computer_wait",
                json!({ "window_id": 7, "query": "x", "condition": "later" }),
            ),
            (
                "computer_wait",
                json!({ "window_id": 7, "query": "x", "include_screenshot": true }),
            ),
            ("computer_apps", json!({ "window_id": 7 })),
            ("computer_apps", json!({ "query": "x" })),
            ("computer_screenshot", json!({})),
            ("computer_screenshot", json!({ "window_id": -1 })),
            ("computer_screenshot", json!({ "window_id": 4294967296u64 })),
            (
                "computer_screenshot",
                json!({ "window_id": 7, "query": "x" }),
            ),
            (
                "computer_screenshot",
                json!({ "window_id": 7, "call_id": "forged" }),
            ),
            ("computer_inspect", json!({})),
            ("computer_inspect", json!({ "window_id": 7, "query": "  " })),
            (
                "computer_inspect",
                json!({ "window_id": 7, "query": long_query }),
            ),
            ("computer_inspect", json!({ "window_id": 7, "limit": 0 })),
            ("computer_inspect", json!({ "window_id": 7, "limit": 3001 })),
            (
                "computer_inspect",
                json!({ "window_id": 7, "max_depth": 0 }),
            ),
            (
                "computer_inspect",
                json!({ "window_id": 7, "max_depth": 33 }),
            ),
            (
                "computer_click",
                json!({ "window_id": 7, "ref": "e1", "max_depth": 33 }),
            ),
            (
                "computer_open_app",
                json!({ "name": "Notes", "max_depth": 12 }),
            ),
            ("computer_steps", json!({ "window_id": 7, "steps": [] })),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": vec![json!({ "action": "key", "keys": "a" }); 13] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "drag", "ref": "e1", "to_ref": "e2" }] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "click", "ref": "e1", "window_id": 7 }] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "click", "ref": "e1", "find": "Save" }] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "wait", "query": "x", "timeout_ms": 5001 }] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "type", "text": "a", "ref": "e1", "find": "Name" }] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "type", "text": "a", "mode": "replace" }] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "click", "find": "  " }] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "steps": [{ "action": "click", "find": long_query }] }),
            ),
            (
                "computer_steps",
                json!({ "window_id": 7, "query": "x", "steps": [{ "action": "key", "keys": "a" }] }),
            ),
            ("computer_apps", json!({ "vm": "ubuntu" })),
            ("computer_apps", json!({ "vm": "macOS" })),
        ] {
            assert!(
                command_for_tool(tool, &args, "/wt").is_err(),
                "{tool} {args}"
            );
        }
    }

    #[test]
    fn computer_menu_errors_name_the_field() {
        for (args, field) in [
            (json!({ "path": ["File"], "list": [] }), "path or list"),
            (json!({}), "path or list"),
            (json!({ "list": [], "limit": 100 }), "'limit'"),
            (
                json!({ "list": [], "include_screenshot": false }),
                "'include_screenshot'",
            ),
            (json!({ "path": [] }), "path must"),
            (
                json!({ "path": ["a", "b", "c", "d", "e", "f", "g", "h"] }),
                "path must",
            ),
            (json!({ "list": ["File", "  "] }), "list must"),
            (json!({ "path": [" ..."] }), "path must"),
            (json!({ "path": ["x".repeat(257)] }), "path must"),
            (json!({ "path": "File" }), "path must"),
        ] {
            let mut args = args;
            args["window_id"] = json!(7);
            let error = command_for_tool("computer_menu", &args, "/wt").unwrap_err();
            assert!(error.contains(field), "{args}: {error}");
        }
    }

    #[test]
    fn computer_steps_errors_name_the_step() {
        for step in [
            json!("key"),
            json!({ "action": "key" }),
            json!({ "action": "menu", "list": [] }),
        ] {
            let args = json!({ "window_id": 7, "steps": [{ "action": "key", "keys": "a" }, step] });
            let error = command_for_tool("computer_steps", &args, "/wt").unwrap_err();
            assert!(error.starts_with("step 2: "), "{error}");
        }
    }

    #[test]
    fn computer_screenshot_result_extracts_mcp_image_and_keeps_metadata_text() {
        let line = json!({
            "version": 1,
            "scale": 2.0,
            "image": { "mime_type": "image/png", "data": "iVBORw0KGgo=" }
        })
        .to_string();
        let reply = handle_line(
            r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"computer_screenshot","arguments":{"window_id":7}}}"#,
            "/wt",
            |command| {
                assert!(matches!(
                    command,
                    Command::Computer(alas_client::ComputerCommand::Screenshot { .. }, None)
                ));
                Ok(Response {
                    ok: true,
                    lines: Some(vec![line.clone()]),
                    error: None,
                    exit_code: None,
                })
            },
        )
        .unwrap();

        let content = reply["result"]["content"].as_array().unwrap();
        assert_eq!(content[0]["type"], json!("image"));
        assert_eq!(content[0]["mimeType"], json!("image/png"));
        assert_eq!(content[0]["data"], json!("iVBORw0KGgo="));
        assert_eq!(content[1]["type"], json!("text"));
        assert!(content[1]["text"].as_str().unwrap().contains("\"scale\""));
        assert!(!content[1]["text"].as_str().unwrap().contains("\"image\""));
    }

    #[test]
    fn computer_action_with_include_screenshot_returns_mcp_image() {
        let line = json!({
            "version": 1,
            "action": "click",
            "elements": [],
            "image": { "mime_type": "image/png", "data": "iVBORw0KGgo=" }
        })
        .to_string();
        let reply = handle_line(
            r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"computer_key","arguments":{"window_id":7,"keys":"return","include_screenshot":true}}}"#,
            "/wt",
            |_| {
                Ok(Response {
                    ok: true,
                    lines: Some(vec![line.clone()]),
                    error: None,
                    exit_code: None,
                })
            },
        )
        .unwrap();
        let content = reply["result"]["content"].as_array().unwrap();
        assert_eq!(content[0]["type"], json!("image"));
        assert_eq!(content[1]["type"], json!("text"));
        assert!(content[1]["text"].as_str().unwrap().contains("\"action\""));
    }

    #[test]
    fn computer_tools_are_read_only_and_absent_from_relays_and_workspace_mode() {
        let reply = handle_line(
            r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
            "/wt",
            |_| unreachable!(),
        )
        .unwrap();
        let tools = reply["result"]["tools"].as_array().unwrap();
        let annotation = |name: &str, hint: &str| {
            let tool = tools
                .iter()
                .find(|tool| tool["name"] == json!(name))
                .unwrap();
            tool["annotations"][hint].clone()
        };
        for name in ["computer_apps", "computer_screenshot", "computer_inspect"] {
            assert_eq!(annotation(name, "readOnlyHint"), json!(true), "{name}");
        }
        for name in [
            "computer_click",
            "computer_type",
            "computer_key",
            "computer_scroll",
            "computer_drag",
            "computer_open_app",
            "computer_wait",
            "computer_steps",
            "computer_menu",
        ] {
            assert_eq!(annotation(name, "readOnlyHint"), json!(false), "{name}");
            assert_eq!(annotation(name, "destructiveHint"), json!(true), "{name}");
        }
        for scope in [
            ToolScope::Visual,
            ToolScope::VisualArtifacts,
            ToolScope::Remote,
            ToolScope::Workspace,
        ] {
            let names: Vec<String> = super::tool_definitions_for_mode(scope)
                .iter()
                .map(|tool| tool["name"].as_str().unwrap().to_string())
                .collect();
            assert!(
                names.iter().all(|name| !name.starts_with("computer_")),
                "{scope:?}"
            );
        }
        let msg: Value = serde_json::from_str(&call("computer_apps", json!({}))).unwrap();
        let err = tools_call_command(&msg, "/wt", ToolScope::Workspace).unwrap_err();
        assert_eq!(err["error"]["code"], json!(-32602));
    }

    #[test]
    fn preview_tool_schemas_include_security_hints() {
        let reply = handle_line(
            r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
            "/wt",
            |_| unreachable!(),
        )
        .unwrap();
        let tools = reply["result"]["tools"].as_array().unwrap();
        let by_name = |name: &str| {
            tools
                .iter()
                .find(|tool| tool["name"] == json!(name))
                .expect("tool exists")
        };
        assert_eq!(
            by_name("preview_list")["annotations"]["readOnlyHint"],
            json!(true)
        );
        assert_eq!(
            by_name("preview_click")["annotations"]["destructiveHint"],
            json!(true)
        );
        assert_eq!(
            by_name("preview_type")["annotations"]["destructiveHint"],
            json!(true)
        );
        assert_eq!(
            by_name("preview_console")["annotations"]["readOnlyHint"],
            json!(false)
        );
        assert_eq!(
            by_name("preview_console")["annotations"]["destructiveHint"],
            json!(true)
        );
        assert_eq!(
            by_name("preview_console")["inputSchema"]["properties"]["clear"]["description"],
            json!(
                "Return current console metadata, then clear stored entries. This is destructive."
            )
        );
    }

    #[test]
    fn open_maps_paths_and_absolutizes_relative_ones() {
        let cmd =
            command_for_tool("open", &json!({"paths": ["a.txt", "/abs/b.txt"]}), "/wt").unwrap();
        assert_eq!(
            cmd,
            alas_client::Command::Open {
                paths: vec!["/wt/a.txt".into(), "/abs/b.txt".into()]
            }
        );
    }

    #[test]
    fn session_tools_validate_and_map_arguments() {
        assert_eq!(
            command_for_tool("agent_list", &json!({}), "/wt").unwrap(),
            alas_client::Command::AgentList {
                worktree: None,
                peer: None
            }
        );
        assert_eq!(
            command_for_tool(
                "agent_list",
                &json!({ "worktree": "feature", "peer": "mini" }),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::AgentList {
                worktree: Some("feature".into()),
                peer: Some("mini".into())
            }
        );
        assert!(command_for_tool("agent_list", &json!({ "worktree": 3 }), "/wt").is_err());
        assert_eq!(
            command_for_tool("session_list", &json!({}), "/wt").unwrap(),
            alas_client::Command::SessionList
        );
        assert_eq!(
            command_for_tool(
                "session_new",
                &json!({
                    "prompt": "Task",
                    "agent": "codex",
                    "model": "gpt-5.2",
                    "reasoning": "high",
                    "peer": "mini",
                    "project": "alas",
                    "new_worktree": { "branch": "child", "base": "origin/main" }
                }),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::SessionNew {
                prompt: "Task".into(),
                agent: Some("codex".into()),
                worktree: alas_client::SessionWorktreeTarget::New {
                    branch: "child".into(),
                    base: Some("origin/main".into())
                },
                model: Some("gpt-5.2".into()),
                reasoning: Some("high".into()),
                role: None,
                peer: Some("mini".into()),
                project: Some("alas".into()),
            }
        );
        let tools = session_tool_definitions(None);
        let schema = |name: &str| {
            tools
                .iter()
                .find(|tool| tool["name"] == name)
                .unwrap()["inputSchema"]["properties"]
                .clone()
        };
        assert!(schema("session_new")["peer"].is_object());
        assert!(schema("session_new")["project"].is_object());
        assert!(schema("agent_list")["peer"].is_object());
        for invalid in [
            json!({ "prompt": "Task", "peer": " " }),
            json!({ "prompt": "Task", "project": 5 }),
            json!({ "prompt": "Task", "model": " " }),
            json!({ "prompt": "Task", "model": 5 }),
            json!({ "prompt": "Task", "reasoning": ["high"] }),
            json!({ "prompt": "Task", "role": " " }),
            json!({ "prompt": "Task", "role": 5 }),
        ] {
            assert!(command_for_tool("session_new", &invalid, "/wt").is_err());
        }
        assert_eq!(
            command_for_tool(
                "session_send",
                &json!({ "session_id": "child", "prompt": "Follow up" }),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::SessionSend {
                session_id: "child".into(),
                prompt: "Follow up".into()
            }
        );
        assert_eq!(
            command_for_tool(
                "session_report",
                &json!({ "result": "Done", "outcome": "failed" }),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::SessionReport {
                result: "Done".into(),
                failed: true
            }
        );
        assert!(command_for_tool(
            "session_report",
            &json!({ "result": "Done", "outcome": "maybe" }),
            "/wt"
        )
        .is_err());
        assert!(command_for_tool(
            "session_new",
            &json!({ "prompt": "Task", "worktree": "main", "new_worktree": { "branch": "child" } }),
            "/wt"
        )
        .is_err());
        assert!(
            command_for_tool(
                "session_send",
                &json!({ "session_id": "child", "prompt": "  " }),
                "/wt"
            )
            .is_err()
        );
        assert_eq!(
            command_for_tool(
                "session_wait",
                &json!({ "session_ids": ["a", "b"], "timeout_ms": 500 }),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::SessionWait {
                session_ids: vec!["a".into(), "b".into()],
                timeout_ms: Some(500),
            }
        );
        assert_eq!(
            command_for_tool("session_read", &json!({ "session_id": "child" }), "/wt").unwrap(),
            alas_client::Command::SessionRead {
                session_id: "child".into(),
                offset: None,
                limit: None,
                max_chars: None,
            }
        );
        // A wait blocks for seconds; the stdio loop must keep reading meanwhile.
        assert!(runs_on_worker(&alas_client::Command::SessionWait {
            session_ids: vec!["a".into()],
            timeout_ms: None,
        }));
        assert!(!runs_on_worker(&alas_client::Command::SessionInterrupt {
            session_id: "a".into(),
        }));
        for (tool, invalid) in [
            ("session_wait", json!({ "session_ids": [] })),
            ("session_wait", json!({ "session_ids": "a" })),
            ("session_wait", json!({ "session_ids": [" "] })),
            (
                "session_wait",
                json!({ "session_ids": ["a"], "timeout_ms": 20_001 }),
            ),
            ("session_read", json!({ "session_id": "child", "limit": 0 })),
            (
                "session_read",
                json!({ "session_id": "child", "offset": -1 }),
            ),
            ("session_search", json!({ "query": "  " })),
            ("session_interrupt", json!({})),
        ] {
            assert!(
                command_for_tool(tool, &invalid, "/wt").is_err(),
                "{tool} {invalid}"
            );
        }
    }

    #[test]
    fn open_maps_a_line_range_target() {
        let cmd = command_for_tool(
            "open",
            &json!({"path": "a.txt", "line": 12, "end_line": 15}),
            "/wt",
        )
        .unwrap();
        assert_eq!(
            cmd,
            alas_client::Command::OpenAt {
                path: "/wt/a.txt".into(),
                line: 12,
                end_line: Some(15),
            }
        );
    }

    #[test]
    fn open_rejects_missing_empty_or_non_string_paths() {
        assert!(command_for_tool("open", &json!({}), "/wt").is_err());
        assert!(command_for_tool("open", &json!({"path": null}), "/wt").is_err());
        assert!(command_for_tool("open", &json!({"path": 1}), "/wt").is_err());
        assert!(command_for_tool("open", &json!({"path": "  "}), "/wt").is_err());
        assert!(command_for_tool("open", &json!({"paths": []}), "/wt").is_err());
        assert!(command_for_tool("open", &json!({"paths": [1]}), "/wt").is_err());
        assert!(command_for_tool("open", &json!({"paths": ["  "]}), "/wt").is_err());
    }

    #[test]
    fn open_rejects_invalid_line_targets() {
        assert!(command_for_tool("open", &json!({"path": "a", "line": 0}), "/wt").is_err());
        assert!(command_for_tool("open", &json!({"path": "a", "end_line": 2}), "/wt").is_err());
        assert!(
            command_for_tool(
                "open",
                &json!({"path": "a", "line": 3, "end_line": 2}),
                "/wt"
            )
            .is_err()
        );
        assert!(command_for_tool("open", &json!({"paths": ["a", "b"], "line": 2}), "/wt").is_err());
        assert!(command_for_tool("open", &json!({"path": "a", "paths": ["a"]}), "/wt").is_err());
    }

    #[test]
    fn worktree_tools_map_to_wt_commands() {
        assert_eq!(
            command_for_tool("worktree_list", &json!({}), "/wt").unwrap(),
            alas_client::Command::WtList
        );
        assert_eq!(
            command_for_tool("worktree_switch", &json!({"target": "feat"}), "/wt").unwrap(),
            alas_client::Command::WtSwitch {
                target: "feat".into()
            }
        );
        assert_eq!(
            command_for_tool(
                "worktree_new",
                &json!({"branch": "feat", "base": "main"}),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::WtNew {
                branch: "feat".into(),
                base: Some("main".into())
            }
        );
        assert_eq!(
            command_for_tool("worktree_new", &json!({"branch": "feat"}), "/wt").unwrap(),
            alas_client::Command::WtNew {
                branch: "feat".into(),
                base: None
            }
        );
        assert_eq!(
            command_for_tool(
                "worktree_delete",
                &json!({"target": "feat", "force": true, "keep_branch": true}),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::WtDelete {
                target: "feat".into(),
                force: true,
                keep_branch: true
            }
        );
        assert_eq!(
            command_for_tool("worktree_delete", &json!({"target": "feat"}), "/wt").unwrap(),
            alas_client::Command::WtDelete {
                target: "feat".into(),
                force: false,
                keep_branch: false
            }
        );
    }

    #[test]
    fn worktree_tools_reject_missing_required_args() {
        assert!(command_for_tool("worktree_switch", &json!({}), "/wt").is_err());
        assert!(command_for_tool("worktree_new", &json!({}), "/wt").is_err());
        assert!(command_for_tool("worktree_delete", &json!({}), "/wt").is_err());
    }

    #[test]
    fn review_target_is_optional() {
        assert_eq!(
            command_for_tool("review", &json!({}), "/wt").unwrap(),
            alas_client::Command::Review {
                target: None,
                worktree: None
            }
        );
        assert_eq!(
            command_for_tool("review", &json!({"target": "123"}), "/wt").unwrap(),
            alas_client::Command::Review {
                target: Some("123".into()),
                worktree: None
            }
        );
    }

    #[test]
    fn review_tool_maps_worktree_argument() {
        let cmd = command_for_tool(
            "review",
            &serde_json::json!({ "target": "main..HEAD", "worktree": "feature-x" }),
            "/wt",
        )
        .unwrap();
        assert_eq!(
            cmd,
            alas_client::Command::Review {
                target: Some("main..HEAD".into()),
                worktree: Some("feature-x".into()),
            }
        );

        let bare = command_for_tool("review", &serde_json::json!({}), "/wt").unwrap();
        assert_eq!(
            bare,
            alas_client::Command::Review {
                target: None,
                worktree: None,
            }
        );
    }

    #[test]
    fn review_rejects_non_string_worktree_argument() {
        assert!(command_for_tool("review", &json!({"worktree": 123}), "/wt").is_err());
        assert!(command_for_tool("review", &json!({"worktree": true}), "/wt").is_err());
    }

    #[test]
    fn review_accepts_valid_or_omitted_worktree_argument() {
        assert_eq!(
            command_for_tool("review", &json!({"worktree": "feature-x"}), "/wt").unwrap(),
            alas_client::Command::Review {
                target: None,
                worktree: Some("feature-x".into())
            }
        );
        assert_eq!(
            command_for_tool("review", &json!({}), "/wt").unwrap(),
            alas_client::Command::Review {
                target: None,
                worktree: None
            }
        );
    }

    #[test]
    fn review_coerces_numeric_target_and_rejects_other_types() {
        assert_eq!(
            command_for_tool("review", &json!({"target": 123}), "/wt").unwrap(),
            alas_client::Command::Review {
                target: Some("123".into()),
                worktree: None
            }
        );
        assert_eq!(
            command_for_tool("review", &json!({"target": null}), "/wt").unwrap(),
            alas_client::Command::Review {
                target: None,
                worktree: None
            }
        );
        assert!(command_for_tool("review", &json!({"target": true}), "/wt").is_err());
        assert!(command_for_tool("review", &json!({"target": ["1"]}), "/wt").is_err());
    }

    #[test]
    fn review_comments_tool_maps_and_validates_state() {
        assert_eq!(
            command_for_tool("review_comments", &json!({}), "/wt").unwrap(),
            alas_client::Command::ReviewComments {
                session_id: None,
                state: None
            }
        );
        assert_eq!(
            command_for_tool(
                "review_comments",
                &json!({"session_id": "sid", "state": "resolved"}),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::ReviewComments {
                session_id: Some("sid".into()),
                state: Some("resolved".into())
            }
        );
        assert!(command_for_tool("review_comments", &json!({"state": "bogus"}), "/wt").is_err());
    }

    #[test]
    fn review_reply_and_resolve_tools_map_to_commands() {
        assert_eq!(
            command_for_tool(
                "review_reply",
                &json!({"comment_id": "c1", "body": "hi"}),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::ReviewReply {
                comment_id: "c1".into(),
                body: "hi".into()
            }
        );
        assert!(command_for_tool("review_reply", &json!({"comment_id": "c1"}), "/wt").is_err());

        assert_eq!(
            command_for_tool("review_resolve", &json!({"comment_id": "c1"}), "/wt").unwrap(),
            alas_client::Command::ReviewResolve {
                comment_id: "c1".into(),
                reply: None,
                reopen: false
            }
        );
        assert_eq!(
            command_for_tool(
                "review_resolve",
                &json!({"comment_id": "c1", "reply": "done", "state": "active"}),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::ReviewResolve {
                comment_id: "c1".into(),
                reply: Some("done".into()),
                reopen: true
            }
        );
        assert!(
            command_for_tool(
                "review_resolve",
                &json!({"comment_id": "c1", "state": "bogus"}),
                "/wt"
            )
            .is_err()
        );
    }

    #[test]
    fn review_comment_add_tool_maps_and_validates() {
        assert_eq!(
            command_for_tool(
                "review_comment_add",
                &json!({"path": "a.swift", "start_line": 3, "body": "hm"}),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::ReviewCommentAdd {
                path: "a.swift".into(),
                start_line: 3,
                end_line: None,
                side: None,
                body: "hm".into(),
                session_id: None,
            }
        );
        assert!(
            command_for_tool(
                "review_comment_add",
                &json!({"path": "a.swift", "body": "hm"}),
                "/wt"
            )
            .is_err()
        );
        assert!(
            command_for_tool(
                "review_comment_add",
                &json!({"path": "a.swift", "start_line": 0, "body": "hm"}),
                "/wt"
            )
            .is_err()
        );
        assert!(
            command_for_tool(
                "review_comment_add",
                &json!({"path": "a.swift", "start_line": 3, "body": "hm", "side": "sideways"}),
                "/wt"
            )
            .is_err()
        );
    }

    #[test]
    fn review_finish_tool_maps_and_validates_verdict() {
        assert_eq!(
            command_for_tool("review_finish", &json!({}), "/wt").unwrap(),
            alas_client::Command::ReviewFinish {
                session_id: None,
                verdict: None,
                summary: None
            }
        );
        assert_eq!(
            command_for_tool(
                "review_finish",
                &json!({"session_id": "sid", "verdict": "approve", "summary": "Looks good."}),
                "/wt"
            )
            .unwrap(),
            alas_client::Command::ReviewFinish {
                session_id: Some("sid".into()),
                verdict: Some("approve".into()),
                summary: Some("Looks good.".into()),
            }
        );
        assert!(command_for_tool("review_finish", &json!({"verdict": "reject"}), "/wt").is_err());
    }

    #[test]
    fn pr_tools_map_to_commands_and_validate_arguments() {
        assert_eq!(
            command_for_tool(
                "pr_create",
                &json!({"title": "fix: retry", "body": "Why.", "draft": true, "base": "release"}),
                "/wt"
            )
            .unwrap(),
            Command::PrCreate {
                title: "fix: retry".into(),
                body: "Why.".into(),
                draft: true,
                base: Some("release".into())
            }
        );
        assert_eq!(
            command_for_tool(
                "pr_create",
                &json!({"title": " fix: retry ", "body": "Why.", "base": "  "}),
                "/wt"
            )
            .unwrap(),
            Command::PrCreate {
                title: "fix: retry".into(),
                body: "Why.".into(),
                draft: false,
                base: None
            }
        );
        for bad in [
            json!({"body": "Why."}),
            json!({"title": "   ", "body": "Why."}),
            json!({"title": "fix: retry"}),
            json!({"title": "fix: retry", "body": "Why.", "draft": "yes"}),
            json!({"title": "fix: retry", "body": "Why.", "base": 123}),
        ] {
            assert!(
                command_for_tool("pr_create", &bad, "/wt").is_err(),
                "accepted {bad}"
            );
        }
        assert_eq!(
            command_for_tool("pr_status", &json!({}), "/wt").unwrap(),
            Command::PrStatus
        );
        assert_eq!(
            command_for_tool("stack_ship", &json!({}), "/wt").unwrap(),
            Command::StackShip
        );
    }

    #[test]
    fn unknown_tool_is_an_error() {
        assert!(command_for_tool("resolve", &json!({}), "/wt").is_err());
        assert!(command_for_tool("nope", &json!({}), "/wt").is_err());
    }

    fn call(name: &str, arguments: Value) -> String {
        json!({
            "jsonrpc": "2.0", "id": 7, "method": "tools/call",
            "params": { "name": name, "arguments": arguments }
        })
        .to_string()
    }

    #[test]
    fn tools_call_returns_joined_lines_on_success() {
        let reply = handle_line(&call("worktree_list", json!({})), "/wt", |_| {
            Ok(Response {
                ok: true,
                lines: Some(vec!["main *".into(), "feat".into()]),
                error: None,
                exit_code: None,
            })
        })
        .unwrap();
        let result = &reply["result"];
        assert_eq!(result["isError"], json!(false));
        assert_eq!(result["content"][0]["type"], json!("text"));
        assert_eq!(result["content"][0]["text"], json!("main *\nfeat"));
    }

    #[test]
    fn tools_call_synthesizes_confirmation_when_no_lines() {
        let reply = handle_line(
            &call("open", json!({"paths": ["a.txt", "b.txt"]})),
            "/wt",
            |cmd| {
                assert_eq!(
                    cmd,
                    &alas_client::Command::Open {
                        paths: vec!["/wt/a.txt".into(), "/wt/b.txt".into()]
                    }
                );
                Ok(Response {
                    ok: true,
                    lines: None,
                    error: None,
                    exit_code: None,
                })
            },
        )
        .unwrap();
        assert_eq!(reply["result"]["isError"], json!(false));
        assert_eq!(
            reply["result"]["content"][0]["text"],
            json!("Opened 2 file(s) in Alas.")
        );
    }

    #[test]
    fn tools_call_maps_app_failure_to_error_result() {
        let reply = handle_line(&call("review", json!({})), "/wt", |_| {
            Ok(Response {
                ok: false,
                lines: None,
                error: Some("no changes to review".into()),
                exit_code: None,
            })
        })
        .unwrap();
        assert_eq!(reply["result"]["isError"], json!(true));
        assert_eq!(
            reply["result"]["content"][0]["text"],
            json!("no changes to review")
        );
    }

    #[test]
    fn tools_call_maps_transport_failure_to_error_result() {
        let reply = handle_line(&call("worktree_list", json!({})), "/wt", |_| {
            Err(alas_client::TransportError::Connect)
        })
        .unwrap();
        assert_eq!(reply["result"]["isError"], json!(true));
        assert_eq!(
            reply["result"]["content"][0]["text"],
            json!("could not reach Alas")
        );

        let reply = handle_line(&call("worktree_list", json!({})), "/wt", |_| {
            Err(alas_client::TransportError::Malformed)
        })
        .unwrap();
        assert_eq!(
            reply["result"]["content"][0]["text"],
            json!("malformed response from Alas")
        );
        assert_eq!(reply["result"]["isError"], json!(true));
    }

    #[test]
    fn empty_lines_vec_falls_back_to_confirmation_text() {
        let reply = handle_line(&call("worktree_list", json!({})), "/wt", |_| {
            Ok(Response {
                ok: true,
                lines: Some(vec![]),
                error: None,
                exit_code: None,
            })
        })
        .unwrap();
        assert_eq!(reply["result"]["isError"], json!(false));
        assert_eq!(reply["result"]["content"][0]["text"], json!("OK"));
    }

    #[test]
    fn tools_call_with_unknown_tool_or_bad_args_is_invalid_params() {
        let reply = handle_line(&call("nope", json!({})), "/wt", ok_dispatch).unwrap();
        assert_eq!(reply["error"]["code"], json!(-32602));

        let reply = handle_line(&call("open", json!({})), "/wt", ok_dispatch).unwrap();
        assert_eq!(reply["error"]["code"], json!(-32602));
    }

    #[test]
    fn dispatch_sends_session_and_cwd_addressed_request_over_the_socket() {
        use std::io::{Read, Write};

        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base_dir = if cfg!(target_os = "macos") {
            std::path::PathBuf::from("/private/tmp")
        } else {
            std::env::temp_dir()
        };
        let dir = base_dir.join(format!("alas-mcp-it-{}-{unique}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("stub.sock");
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let (tx, rx) = std::sync::mpsc::channel::<String>();
        let handle = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 65536];
            let n = stream.read(&mut buf).unwrap();
            tx.send(String::from_utf8_lossy(&buf[..n]).into_owned())
                .unwrap();
            stream
                .write_all(br#"{"ok":true,"lines":["main *"]}"#)
                .unwrap();
        });

        let env = McpEnv {
            socket: path.clone(),
            worktree_dir: "/wt".into(),
            session_id: "acp-1".into(),
            parent_session_id: None,
            workspace_only: false,
            headless: false,
            devices: true,
            hidden_tool_prefixes: Vec::new(),
            relay: None,
            transport: "stdio",
        };
        let resp = dispatch(&env, &alas_client::Command::WtList).unwrap();
        assert!(resp.ok);
        assert_eq!(resp.lines, Some(vec!["main *".into()]));

        let seen: Value = serde_json::from_str(&rx.recv().unwrap()).unwrap();
        assert_eq!(seen["kind"], json!("cli"));
        assert_eq!(seen["v"], json!(1));
        assert_eq!(seen["command"], json!("wt"));
        assert_eq!(seen["subcommand"], json!("list"));
        assert_eq!(seen["cwd"], json!("/wt"));
        assert_eq!(seen["session_id"], json!("acp-1"));
        assert_eq!(seen["mcp_transport"], json!("stdio"));

        let _ = handle.join();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
