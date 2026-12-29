use serde::{Deserialize, Serialize};
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

pub const PROTOCOL_VERSION: u32 = 1;

/// The base directory `open`/`cwd` paths resolve against. Prefers the logical
/// `$PWD` (which preserves the symlinked path the user `cd`'d through) and
/// falls back to the process working directory, matching the old sh script.
pub fn logical_base() -> PathBuf {
    if let Some(pwd) = std::env::var_os("PWD") {
        let p = PathBuf::from(pwd);
        if p.is_absolute() {
            return p;
        }
    }
    std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/"))
}

/// Absolute, lexically-normalized path for `input` resolved against `base`.
/// Collapses `.`/`..`/repeated separators and strips a trailing slash. Does not
/// touch the filesystem, so symlinks in `base` are preserved.
pub fn absolutize(base: &Path, input: &str) -> String {
    let joined = if Path::new(input).is_absolute() {
        PathBuf::from(input)
    } else {
        base.join(input)
    };

    let mut out: Vec<std::ffi::OsString> = Vec::new();
    for component in joined.components() {
        match component {
            Component::RootDir | Component::Prefix(_) => {}
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            Component::Normal(part) => out.push(part.to_os_string()),
        }
    }

    let mut result = String::from("/");
    for (i, part) in out.iter().enumerate() {
        if i > 0 {
            result.push('/');
        }
        result.push_str(&part.to_string_lossy());
    }
    result
}

/// One CLI request over the Alas Unix socket. `session_id` and `cwd` are both
/// optional on the wire, but a valid request always carries at least one; the
/// app prefers `session_id`. Fields serialize only when present so an older app
/// that ignores unknown keys stays compatible.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Request {
    pub v: u32,
    pub kind: &'static str,
    pub command: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subcommand: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub force: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub keep_branch: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paths: Option<Vec<String>>,
    /// Command-specific arguments for commands added after the flat fields
    /// above. New commands put ALL their arguments here; the flat fields
    /// stay for wire compatibility with the original six commands.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub params: Option<serde_json::Value>,
    /// Set only by `alas mcp`: the transport of the built-in MCP server that
    /// sent the request. A shell `alas` never sets it, so the app can count
    /// any tagged request as proof the server is up, like its hello.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mcp_transport: Option<&'static str>,
}

impl Request {
    /// A request with all optional fields cleared and `v`/`kind` fixed.
    pub fn new(command: impl Into<String>) -> Self {
        Request {
            v: PROTOCOL_VERSION,
            kind: "cli",
            command: command.into(),
            session_id: None,
            cwd: None,
            subcommand: None,
            target: None,
            branch: None,
            base: None,
            force: None,
            keep_branch: None,
            paths: None,
            params: None,
            mcp_transport: None,
        }
    }
}

/// The app's reply. `ok` is authoritative; `lines` is present for list-style
/// output, `error` for failures.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Response {
    pub ok: bool,
    #[serde(default)]
    pub lines: Option<Vec<String>>,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub exit_code: Option<u8>,
}

/// The optional question a visual aid asks; see `Command::VisualShow`.
#[derive(Debug, Clone, PartialEq)]
pub struct VisualQuestion {
    pub prompt: String,
    pub options: Vec<VisualOption>,
    pub allow_multiple: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct VisualOption {
    pub id: String,
    pub label: String,
}

/// The parsed CLI intent, independent of transport. `Open` paths are already
/// absolutized by the caller.
#[derive(Debug, Clone, PartialEq)]
pub enum Command {
    Open {
        paths: Vec<String>,
    },
    OpenAt {
        path: String,
        line: u64,
        end_line: Option<u64>,
    },
    Notify {
        body: String,
        title: Option<String>,
        level: Option<String>,
    },
    WtList,
    WtSwitch {
        target: String,
    },
    WtNew {
        branch: String,
        base: Option<String>,
    },
    WtDelete {
        target: String,
        force: bool,
        keep_branch: bool,
    },
    Review {
        target: Option<String>,
        worktree: Option<String>,
    },
    ReviewComments {
        session_id: Option<String>,
        state: Option<String>,
    },
    ReviewReply {
        comment_id: String,
        body: String,
    },
    ReviewResolve {
        comment_id: String,
        reply: Option<String>,
        reopen: bool,
    },
    ReviewCommentAdd {
        path: String,
        start_line: u64,
        end_line: Option<u64>,
        side: Option<String>,
        body: String,
        session_id: Option<String>,
    },
    ReviewFinish {
        session_id: Option<String>,
        verdict: Option<String>,
        summary: Option<String>,
    },
    /// Push this worktree's branch, open its pull/merge request (or adopt
    /// the open one) and have Alas shepherd it for the calling session.
    PrCreate {
        title: String,
        body: String,
        draft: bool,
        base: Option<String>,
    },
    /// Fresh status of the calling session's pull/merge request.
    PrStatus,
    /// Publish this worktree's gg stack with `gg sync` and have Alas
    /// shepherd every request in it for the calling session.
    StackShip,
    /// Read-only discovery of the ACP agents (and remembered model catalogs)
    /// the calling session could delegate to.
    AgentList {
        /// Existing project worktree whose install state to report; the
        /// caller's own worktree when absent.
        worktree: Option<String>,
        /// A paired Mac (name or server id) to list instead: its matching
        /// projects, worktrees and agents.
        peer: Option<String>,
    },
    SessionList,
    SessionNew {
        prompt: String,
        agent: Option<String>,
        worktree: SessionWorktreeTarget,
        /// Model id from `agent list`'s `model_catalog`; the child's first
        /// prompt runs only after the agent acknowledges it.
        model: Option<String>,
        /// Reasoning value for an agent that exposes a reasoning config option.
        reasoning: Option<String>,
        role: Option<String>,
        /// A paired Mac (name or server id) to run the child on.
        peer: Option<String>,
        /// The peer's project (id or name) when its origin match is not unique.
        project: Option<String>,
    },
    SessionSend {
        session_id: String,
        prompt: String,
    },
    /// A delegated child's final result for its parent.
    SessionReport {
        result: String,
        failed: bool,
    },
    /// Show an HTML visual aid in the calling ACP session's transcript.
    VisualShow {
        title: String,
        html: String,
        question: Option<VisualQuestion>,
        /// `"embedded"` or `"card"`; the app picks the default when absent.
        presentation: Option<String>,
        /// The agent's id for the tool call that showed it, when the
        /// `tools/call` named one, so the transcript pairs the two exactly.
        tool_call_id: Option<String>,
    },
    /// Publish a file from the session's artifacts folder as an artifact
    /// Version. A relative `path` resolves against that folder in the app.
    ArtifactPublish {
        path: String,
        title: Option<String>,
        note: Option<String>,
        /// The agent's id for the tool call that published it, when known.
        tool_call_id: Option<String>,
    },
    /// One page of a direct parent's, child's, or this session's fork transcript. The
    /// app applies its defaults to omitted bounds.
    SessionRead {
        session_id: String,
        /// First entry to return; the latest entries when absent.
        offset: Option<u64>,
        limit: Option<u64>,
        max_chars: Option<u64>,
    },
    SessionSearch {
        query: String,
        limit: Option<u64>,
    },
    /// Block until every listed direct child settles or the timeout passes.
    SessionWait {
        session_ids: Vec<String>,
        timeout_ms: Option<u64>,
    },
    SessionInterrupt {
        session_id: String,
    },
    WorkspaceList,
    WorkspaceShow {
        checkout_id: String,
    },
    WorkspaceSwitch {
        checkout_id: String,
    },
    WorkspaceFocus {
        checkout_id: String,
        member_id: String,
    },
    Preview(PreviewCommand),
    /// The VM is the one a worktree with a macOS and a Linux VM targets;
    /// the app picks the only VM, or the desktop, when it is absent.
    Computer(ComputerCommand, Option<VmGuest>),
    /// Run a shell command in the calling session's worktree VM.
    /// The app applies the default timeout when absent.
    VmRun {
        command: String,
        timeout_seconds: Option<u32>,
        vm: Option<VmGuest>,
    },
    /// Whether the calling session's worktree has a running VM, its guest
    /// helper, and the shared transfer folder.
    VmStatus {
        vm: Option<VmGuest>,
    },
    /// Drive an iOS simulator or Android device the user also sees in the
    /// Devices tab.
    Device(DeviceCommand),
    Resolve,
}

/// Which of a worktree's VMs a `vm_*` or `computer_*` call targets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VmGuest {
    Macos,
    Linux,
}

impl VmGuest {
    /// The `vm` argument's values, as the app reads them.
    pub const NAMES: [&'static str; 2] = ["macos", "linux"];

    pub fn as_str(self) -> &'static str {
        match self {
            VmGuest::Macos => "macos",
            VmGuest::Linux => "linux",
        }
    }

    pub fn from_name(name: &str) -> Option<Self> {
        match name {
            "macos" => Some(VmGuest::Macos),
            "linux" => Some(VmGuest::Linux),
            _ => None,
        }
    }
}

/// Adds the `vm` argument a call names to its params.
fn insert_vm(request: &mut Request, vm: Option<VmGuest>) {
    if let (Some(vm), Some(serde_json::Value::Object(params))) = (vm, request.params.as_mut()) {
        params.insert("vm".into(), serde_json::Value::String(vm.as_str().into()));
    }
}

/// The keys a drag may hold, as the app names them (`ComputerUseKeyChord.Modifier`).
pub const COMPUTER_DRAG_MODIFIERS: [&str; 4] = ["command", "option", "control", "shift"];

/// `names` when each is a drag modifier and none repeats.
pub fn computer_drag_modifiers<'a>(
    names: impl IntoIterator<Item = &'a str>,
) -> Option<Vec<String>> {
    let mut modifiers: Vec<String> = Vec::new();
    for name in names {
        if !COMPUTER_DRAG_MODIFIERS.contains(&name) || modifiers.iter().any(|seen| seen == name) {
            return None;
        }
        modifiers.push(name.to_string());
    }
    Some(modifiers)
}

#[derive(Debug, Clone, PartialEq)]
pub enum ComputerCommand {
    /// `call_id` lets a later `Cancel` find the call in the app; the MCP
    /// bridge sets it, the CLI leaves it out.
    Apps {
        call_id: Option<String>,
    },
    Screenshot {
        window_id: u32,
        call_id: Option<String>,
    },
    Inspect {
        window_id: u32,
        query: Option<String>,
        limit: u64,
        max_depth: u64,
        call_id: Option<String>,
    },
    Click {
        window_id: u32,
        target: ComputerTarget,
        /// `left` or `right`.
        button: String,
        /// 1 or 2.
        count: u64,
        direct: bool,
        post: ComputerPost,
        call_id: Option<String>,
    },
    Type {
        window_id: u32,
        text: String,
        element: Option<String>,
        replace: bool,
        direct: bool,
        post: ComputerPost,
        call_id: Option<String>,
    },
    Key {
        window_id: u32,
        keys: String,
        direct: bool,
        post: ComputerPost,
        call_id: Option<String>,
    },
    Scroll {
        window_id: u32,
        target: ComputerTarget,
        dx: i64,
        dy: i64,
        direct: bool,
        post: ComputerPost,
        call_id: Option<String>,
    },
    Drag {
        window_id: u32,
        from: ComputerTarget,
        /// The window `to` is in, when it isn't `window_id`.
        to_window_id: Option<u32>,
        to: ComputerTarget,
        /// Keys held for the whole drag, from `COMPUTER_DRAG_MODIFIERS`, each at most once.
        modifiers: Vec<String>,
        direct: bool,
        post: ComputerPost,
        call_id: Option<String>,
    },
    /// Exactly one of `name` and `bundle_id` is set.
    OpenApp {
        name: Option<String>,
        bundle_id: Option<String>,
        call_id: Option<String>,
    },
    Wait {
        window_id: u32,
        query: String,
        disappear: bool,
        timeout_ms: u64,
        limit: u64,
        call_id: Option<String>,
    },
    /// Several actions on one window in one call.
    Steps {
        window_id: u32,
        steps: Vec<ComputerStep>,
        include_screenshot: bool,
        call_id: Option<String>,
    },
    /// Presses a menu bar item or lists one level of a menu; exactly one of
    /// `path` and `list` is set.
    Menu {
        window_id: u32,
        /// Titles from the menu bar down to the item.
        path: Option<Vec<String>>,
        /// Titles down to a menu; empty is the menu bar itself.
        list: Option<Vec<String>>,
        /// Only a press takes these.
        post: ComputerPost,
        call_id: Option<String>,
    },
    Cancel {
        call_id: String,
    },
}

/// One action of [`ComputerCommand::Steps`]: the single action's fields
/// without the window and what it returns afterwards.
#[derive(Debug, Clone, PartialEq)]
pub enum ComputerStep {
    Click {
        target: ComputerStepTarget,
        /// `left` or `right`.
        button: String,
        /// 1 or 2.
        count: u64,
        direct: bool,
    },
    Type {
        text: String,
        /// A ref or a find, never a point.
        target: Option<ComputerStepTarget>,
        replace: bool,
        direct: bool,
    },
    Key {
        keys: String,
        direct: bool,
    },
    Scroll {
        target: ComputerStepTarget,
        dx: i64,
        dy: i64,
        direct: bool,
    },
    Wait {
        query: String,
        disappear: bool,
        timeout_ms: u64,
    },
    Menu {
        path: Vec<String>,
    },
}

/// Where a step lands.
#[derive(Debug, Clone, PartialEq)]
pub enum ComputerStepTarget {
    Ref(String),
    Point { x: f64, y: f64 },
    /// Text of an element that may only appear after an earlier step.
    Find(String),
}

/// Where an action lands: an element ref from `computer_inspect`, or pixels
/// in the latest screenshot of the window.
#[derive(Debug, Clone, PartialEq)]
pub enum ComputerTarget {
    Ref(String),
    Point { x: f64, y: f64 },
}

/// The `device_*` tools. `udid` names the simulator; `include_screenshot`
/// makes an action reply with a screenshot taken after it.
#[derive(Debug, Clone, PartialEq)]
pub enum DeviceCommand {
    List,
    Open {
        udid: String,
    },
    Snapshot {
        udid: String,
        query: Option<String>,
        limit: u64,
    },
    Screenshot {
        udid: String,
    },
    Tap {
        udid: String,
        target: DeviceTarget,
        include_screenshot: bool,
        /// False skips settling and the diff of what changed.
        diff: bool,
    },
    Swipe {
        udid: String,
        gesture: DeviceSwipe,
        duration_ms: u64,
        include_screenshot: bool,
        /// False skips settling and the diff of what changed.
        diff: bool,
    },
    Type {
        udid: String,
        text: String,
        include_screenshot: bool,
        /// False skips settling and the diff of what changed.
        diff: bool,
    },
    Button {
        udid: String,
        name: String,
        include_screenshot: bool,
        /// False skips settling and the diff of what changed.
        diff: bool,
    },
    /// `app_path` is absolute.
    Install {
        udid: String,
        app_path: String,
    },
    Launch {
        udid: String,
        bundle_id: String,
        /// False skips settling and the diff of what changed.
        diff: bool,
    },
    /// At least one of the three is set.
    SetAppearance {
        udid: String,
        appearance: Option<String>,
        text_size: Option<String>,
        increase_contrast: Option<bool>,
    },
    /// Android only; at least one is set.
    SetNetwork {
        udid: String,
        wifi: Option<bool>,
        data: Option<bool>,
    },
    /// Android only.
    ClearData {
        udid: String,
        bundle_id: String,
    },
    /// iOS only.
    SetSlim {
        udid: String,
        on: bool,
    },
    /// At least one is set.
    SetAccessibility {
        udid: String,
        voiceover: Option<bool>,
        reduce_motion: Option<bool>,
        button_shapes: Option<bool>,
        reduce_transparency: Option<bool>,
        color_filter: Option<String>,
        liquid_glass: Option<String>,
    },
    SetPermission {
        udid: String,
        bundle_id: String,
        service: String,
        action: String,
    },
    /// `(latitude, longitude)`; None clears the simulated location.
    SetLocation {
        udid: String,
        location: Option<(f64, f64)>,
    },
    Push {
        udid: String,
        bundle_id: String,
        payload: serde_json::Value,
    },
    OpenUrl {
        udid: String,
        url: String,
        /// False skips settling and the diff of what changed.
        diff: bool,
    },
    /// `bundle_id` None means the app in front.
    Logs {
        udid: String,
        since_seconds: u64,
        bundle_id: Option<String>,
        level: String,
        include_apple: bool,
        query: Option<String>,
        limit: u64,
    },
    /// `text` None reads the pasteboard; otherwise it sets it.
    Clipboard {
        udid: String,
        text: Option<String>,
    },
    Rotate {
        udid: String,
        orientation: String,
        /// False skips settling and the diff of what changed.
        diff: bool,
    },
    /// `action` is `start` or `stop`.
    Record {
        udid: String,
        action: String,
    },
    /// `path` is absolute.
    RunFlow {
        udid: String,
        path: String,
    },
    /// An absolute `path` starts recording into that flow file; `None` stops.
    FlowRecord {
        udid: String,
        path: Option<String>,
    },
    /// Exactly one of `waypoints` (two or more) and `gpx_path` (absolute) is set.
    SetRoute {
        udid: String,
        waypoints: Option<Vec<(f64, f64)>>,
        gpx_path: Option<String>,
        speed_kmh: f64,
    },
}

/// A ref from the device's latest `device_snapshot`, or pixels in its latest
/// `device_screenshot`.
#[derive(Debug, Clone, PartialEq)]
pub enum DeviceTarget {
    Ref(String),
    Point { x: f64, y: f64 },
}

/// A swipe across the middle of the screen, or between two points in pixels
/// of the device's latest `device_screenshot`.
#[derive(Debug, Clone, PartialEq)]
pub enum DeviceSwipe {
    Direction(String),
    Points {
        from_x: f64,
        from_y: f64,
        to_x: f64,
        to_y: f64,
    },
}

impl DeviceCommand {
    /// An input action told not to settle and diff.
    pub fn skips_diff(&self) -> bool {
        matches!(
            self,
            DeviceCommand::Tap { diff: false, .. }
                | DeviceCommand::Swipe { diff: false, .. }
                | DeviceCommand::Type { diff: false, .. }
                | DeviceCommand::Button { diff: false, .. }
                | DeviceCommand::Launch { diff: false, .. }
                | DeviceCommand::OpenUrl { diff: false, .. }
                | DeviceCommand::Rotate { diff: false, .. }
        )
    }

    /// Whether the app's reply carries a screenshot for the MCP bridge to lift out.
    pub fn includes_screenshot(&self) -> bool {
        match self {
            DeviceCommand::Screenshot { .. } => true,
            DeviceCommand::Tap {
                include_screenshot, ..
            }
            | DeviceCommand::Swipe {
                include_screenshot, ..
            }
            | DeviceCommand::Type {
                include_screenshot, ..
            }
            | DeviceCommand::Button {
                include_screenshot, ..
            } => *include_screenshot,
            DeviceCommand::List
            | DeviceCommand::Open { .. }
            | DeviceCommand::Snapshot { .. }
            | DeviceCommand::Install { .. }
            | DeviceCommand::Launch { .. }
            | DeviceCommand::SetAppearance { .. }
            | DeviceCommand::SetAccessibility { .. }
            | DeviceCommand::SetNetwork { .. }
            | DeviceCommand::ClearData { .. }
            | DeviceCommand::SetSlim { .. }
            | DeviceCommand::SetPermission { .. }
            | DeviceCommand::SetLocation { .. }
            | DeviceCommand::Push { .. }
            | DeviceCommand::OpenUrl { .. }
            | DeviceCommand::Logs { .. }
            | DeviceCommand::Clipboard { .. }
            | DeviceCommand::Rotate { .. }
            | DeviceCommand::Record { .. }
            | DeviceCommand::RunFlow { .. }
            | DeviceCommand::FlowRecord { .. }
            | DeviceCommand::SetRoute { .. } => false,
        }
    }
}

/// What an input action returns afterwards: a fresh read of the window.
#[derive(Debug, Clone, PartialEq)]
pub struct ComputerPost {
    pub limit: u64,
    pub query: Option<String>,
    /// None leaves the depth to the app: 12, or 32 with a query.
    pub max_depth: Option<u64>,
    pub include_screenshot: bool,
}

impl Default for ComputerPost {
    fn default() -> Self {
        Self {
            limit: 100,
            query: None,
            max_depth: None,
            include_screenshot: false,
        }
    }
}

impl ComputerCommand {
    pub fn call_id(&self) -> Option<&str> {
        match self {
            ComputerCommand::Apps { call_id }
            | ComputerCommand::Screenshot { call_id, .. }
            | ComputerCommand::Inspect { call_id, .. }
            | ComputerCommand::Click { call_id, .. }
            | ComputerCommand::Type { call_id, .. }
            | ComputerCommand::Key { call_id, .. }
            | ComputerCommand::Scroll { call_id, .. }
            | ComputerCommand::Drag { call_id, .. }
            | ComputerCommand::OpenApp { call_id, .. }
            | ComputerCommand::Wait { call_id, .. }
            | ComputerCommand::Steps { call_id, .. }
            | ComputerCommand::Menu { call_id, .. } => call_id.as_deref(),
            ComputerCommand::Cancel { .. } => None,
        }
    }

    pub fn set_call_id(&mut self, id: String) {
        match self {
            ComputerCommand::Apps { call_id }
            | ComputerCommand::Screenshot { call_id, .. }
            | ComputerCommand::Inspect { call_id, .. }
            | ComputerCommand::Click { call_id, .. }
            | ComputerCommand::Type { call_id, .. }
            | ComputerCommand::Key { call_id, .. }
            | ComputerCommand::Scroll { call_id, .. }
            | ComputerCommand::Drag { call_id, .. }
            | ComputerCommand::OpenApp { call_id, .. }
            | ComputerCommand::Wait { call_id, .. }
            | ComputerCommand::Steps { call_id, .. }
            | ComputerCommand::Menu { call_id, .. } => *call_id = Some(id),
            ComputerCommand::Cancel { .. } => {}
        }
    }

    /// Whether the call returns a screenshot image next to its elements.
    pub fn includes_screenshot(&self) -> bool {
        match self {
            ComputerCommand::Screenshot { .. } => true,
            ComputerCommand::Click { post, .. }
            | ComputerCommand::Type { post, .. }
            | ComputerCommand::Key { post, .. }
            | ComputerCommand::Scroll { post, .. }
            | ComputerCommand::Drag { post, .. }
            | ComputerCommand::Menu { post, .. } => post.include_screenshot,
            ComputerCommand::Steps {
                include_screenshot, ..
            } => *include_screenshot,
            _ => false,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum PreviewCommand {
    List,
    Open {
        url: Option<String>,
        script_key: Option<String>,
    },
    Navigate {
        preview_id: String,
        url: String,
    },
    Reload {
        preview_id: String,
    },
    Back {
        preview_id: String,
    },
    Forward {
        preview_id: String,
    },
    Inspect {
        preview_id: String,
        selector: Option<String>,
        limit: u64,
    },
    Capture {
        preview_id: String,
        target: PreviewCaptureTarget,
    },
    Console {
        preview_id: String,
        clear: bool,
    },
    Click {
        preview_id: String,
        element_id: String,
    },
    Type {
        preview_id: String,
        element_id: String,
        text: String,
        append: bool,
    },
    Scroll {
        preview_id: String,
        x: f64,
        y: f64,
    },
    Resize {
        preview_id: String,
        /// Width and height in CSS pixels; `None` fills the pane.
        size: Option<(u32, u32)>,
    },
    Wait {
        preview_id: String,
        condition: PreviewWaitCondition,
        selector: Option<String>,
        timeout_ms: u64,
    },
    Cancel {
        preview_id: String,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub enum PreviewCaptureTarget {
    Viewport,
    Element {
        element_id: String,
    },
    Region {
        x: f64,
        y: f64,
        width: f64,
        height: f64,
    },
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum PreviewWaitCondition {
    Loaded,
    Visible,
    Hidden,
}

impl PreviewWaitCondition {
    pub fn as_str(self) -> &'static str {
        match self {
            PreviewWaitCondition::Loaded => "loaded",
            PreviewWaitCondition::Visible => "visible",
            PreviewWaitCondition::Hidden => "hidden",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum SessionWorktreeTarget {
    Current,
    Existing {
        worktree: String,
    },
    New {
        branch: String,
        base: Option<String>,
    },
}

fn is_workspace_command(command: &Command) -> bool {
    matches!(
        command,
        Command::WorkspaceList
            | Command::WorkspaceShow { .. }
            | Command::WorkspaceSwitch { .. }
            | Command::WorkspaceFocus { .. }
    )
}

/// Build the wire request for a command, attaching whichever addressing the
/// caller resolved (`session_id` inside Alas, else `cwd`).
pub fn build_request(
    command: &Command,
    session_id: Option<String>,
    cwd: Option<String>,
) -> Request {
    let mut req = match command {
        Command::Open { paths } => {
            let mut r = Request::new("open");
            r.paths = Some(paths.clone());
            r
        }
        Command::OpenAt {
            path,
            line,
            end_line,
        } => {
            let mut r = Request::new("open");
            r.paths = Some(vec![path.clone()]);
            let mut params = serde_json::Map::new();
            params.insert("line".into(), serde_json::Value::from(*line));
            if let Some(end_line) = end_line {
                params.insert("end_line".into(), serde_json::Value::from(*end_line));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::Notify { body, title, level } => {
            let mut r = Request::new("notify");
            let mut params = serde_json::Map::new();
            params.insert("body".into(), serde_json::Value::String(body.clone()));
            if let Some(title) = title {
                params.insert("title".into(), serde_json::Value::String(title.clone()));
            }
            if let Some(level) = level {
                params.insert("level".into(), serde_json::Value::String(level.clone()));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::WtList => {
            let mut r = Request::new("wt");
            r.subcommand = Some("list".into());
            r
        }
        Command::WtSwitch { target } => {
            let mut r = Request::new("wt");
            r.subcommand = Some("switch".into());
            r.target = Some(target.clone());
            r
        }
        Command::WtNew { branch, base } => {
            let mut r = Request::new("wt");
            r.subcommand = Some("new".into());
            r.branch = Some(branch.clone());
            r.base = base.clone();
            r
        }
        Command::WtDelete {
            target,
            force,
            keep_branch,
        } => {
            let mut r = Request::new("wt");
            r.subcommand = Some("delete".into());
            r.target = Some(target.clone());
            r.force = Some(*force);
            r.keep_branch = Some(*keep_branch);
            r
        }
        Command::Review { target, worktree } => {
            let mut r = Request::new("review");
            r.target = target.clone();
            if let Some(worktree) = worktree {
                r.params = Some(serde_json::json!({ "worktree": worktree }));
            }
            r
        }
        Command::ReviewComments { session_id, state } => {
            let mut r = Request::new("review_comments");
            let mut params = serde_json::Map::new();
            if let Some(session_id) = session_id {
                params.insert(
                    "session_id".into(),
                    serde_json::Value::String(session_id.clone()),
                );
            }
            if let Some(state) = state {
                params.insert("state".into(), serde_json::Value::String(state.clone()));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::ReviewReply { comment_id, body } => {
            let mut r = Request::new("review_reply");
            r.params = Some(serde_json::json!({ "comment_id": comment_id, "body": body }));
            r
        }
        Command::ReviewResolve {
            comment_id,
            reply,
            reopen,
        } => {
            let mut r = Request::new("review_resolve");
            let mut params = serde_json::Map::new();
            params.insert(
                "comment_id".into(),
                serde_json::Value::String(comment_id.clone()),
            );
            if let Some(reply) = reply {
                params.insert("reply".into(), serde_json::Value::String(reply.clone()));
            }
            if *reopen {
                params.insert("reopen".into(), serde_json::Value::Bool(true));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::ReviewCommentAdd {
            path,
            start_line,
            end_line,
            side,
            body,
            session_id,
        } => {
            let mut r = Request::new("review_comment_add");
            let mut params = serde_json::Map::new();
            params.insert("path".into(), serde_json::Value::String(path.clone()));
            params.insert("start_line".into(), serde_json::Value::from(*start_line));
            if let Some(end_line) = end_line {
                params.insert("end_line".into(), serde_json::Value::from(*end_line));
            }
            if let Some(side) = side {
                params.insert("side".into(), serde_json::Value::String(side.clone()));
            }
            params.insert("body".into(), serde_json::Value::String(body.clone()));
            if let Some(session_id) = session_id {
                params.insert(
                    "session_id".into(),
                    serde_json::Value::String(session_id.clone()),
                );
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::ReviewFinish {
            session_id,
            verdict,
            summary,
        } => {
            let mut r = Request::new("review_finish");
            let mut params = serde_json::Map::new();
            if let Some(session_id) = session_id {
                params.insert(
                    "session_id".into(),
                    serde_json::Value::String(session_id.clone()),
                );
            }
            if let Some(verdict) = verdict {
                params.insert("verdict".into(), serde_json::Value::String(verdict.clone()));
            }
            if let Some(summary) = summary {
                params.insert("summary".into(), serde_json::Value::String(summary.clone()));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::PrCreate {
            title,
            body,
            draft,
            base,
        } => {
            let mut r = Request::new("pr_create");
            let mut params = serde_json::Map::new();
            params.insert("title".into(), serde_json::Value::String(title.clone()));
            params.insert("body".into(), serde_json::Value::String(body.clone()));
            params.insert("draft".into(), serde_json::Value::Bool(*draft));
            if let Some(base) = base {
                params.insert("base".into(), serde_json::Value::String(base.clone()));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::PrStatus => {
            let mut r = Request::new("pr_status");
            r.params = Some(serde_json::json!({}));
            r
        }
        Command::StackShip => {
            let mut r = Request::new("stack_ship");
            r.params = Some(serde_json::json!({}));
            r
        }
        Command::AgentList { worktree, peer } => {
            let mut r = Request::new("agent_list");
            let mut params = serde_json::Map::new();
            if let Some(worktree) = worktree {
                params.insert(
                    "worktree".into(),
                    serde_json::Value::String(worktree.clone()),
                );
            }
            if let Some(peer) = peer {
                params.insert("peer".into(), serde_json::Value::String(peer.clone()));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::SessionList => {
            let mut r = Request::new("session_list");
            r.params = Some(serde_json::json!({}));
            r
        }
        Command::SessionNew {
            prompt,
            agent,
            worktree,
            model,
            reasoning,
            role,
            peer,
            project,
        } => {
            let mut r = Request::new("session_new");
            let mut params = serde_json::Map::new();
            params.insert("prompt".into(), serde_json::Value::String(prompt.clone()));
            if let Some(agent) = agent {
                params.insert("agent".into(), serde_json::Value::String(agent.clone()));
            }
            if let Some(model) = model {
                params.insert("model".into(), serde_json::Value::String(model.clone()));
            }
            if let Some(reasoning) = reasoning {
                params.insert(
                    "reasoning".into(),
                    serde_json::Value::String(reasoning.clone()),
                );
            }
            if let Some(role) = role {
                params.insert("role".into(), serde_json::Value::String(role.clone()));
            }
            if let Some(peer) = peer {
                params.insert("peer".into(), serde_json::Value::String(peer.clone()));
            }
            if let Some(project) = project {
                params.insert("project".into(), serde_json::Value::String(project.clone()));
            }
            match worktree {
                SessionWorktreeTarget::Current => {}
                SessionWorktreeTarget::Existing { worktree } => {
                    params.insert(
                        "worktree".into(),
                        serde_json::Value::String(worktree.clone()),
                    );
                }
                SessionWorktreeTarget::New { branch, base } => {
                    let mut target = serde_json::Map::new();
                    target.insert("branch".into(), serde_json::Value::String(branch.clone()));
                    if let Some(base) = base {
                        target.insert("base".into(), serde_json::Value::String(base.clone()));
                    }
                    params.insert("new_worktree".into(), serde_json::Value::Object(target));
                }
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::SessionSend { session_id, prompt } => {
            let mut r = Request::new("session_send");
            r.params = Some(serde_json::json!({ "session_id": session_id, "prompt": prompt }));
            r
        }
        Command::SessionReport { result, failed } => {
            let mut r = Request::new("session_report");
            r.params = Some(serde_json::json!({
                "result": result,
                "outcome": if *failed { "failed" } else { "done" },
            }));
            r
        }
        Command::VisualShow { title, html, question, presentation, tool_call_id } => {
            let mut r = Request::new("visual_show");
            let mut params = serde_json::json!({ "title": title, "html": html });
            if let Some(question) = question {
                params["question"] = serde_json::json!({
                    "prompt": question.prompt,
                    "options": question
                        .options
                        .iter()
                        .map(|option| serde_json::json!({ "id": option.id, "label": option.label }))
                        .collect::<Vec<_>>(),
                    "allow_multiple": question.allow_multiple,
                });
            }
            if let Some(presentation) = presentation {
                params["presentation"] = serde_json::json!(presentation);
            }
            if let Some(tool_call_id) = tool_call_id {
                params["tool_call_id"] = serde_json::json!(tool_call_id);
            }
            r.params = Some(params);
            r
        }
        Command::ArtifactPublish { path, title, note, tool_call_id } => {
            let mut r = Request::new("artifact_publish");
            let mut params = serde_json::json!({ "path": path });
            for (key, value) in [("title", title), ("note", note), ("tool_call_id", tool_call_id)] {
                if let Some(value) = value {
                    params[key] = serde_json::json!(value);
                }
            }
            r.params = Some(params);
            r
        }
        Command::SessionRead {
            session_id,
            offset,
            limit,
            max_chars,
        } => {
            let mut r = Request::new("session_read");
            let mut params = serde_json::Map::new();
            params.insert(
                "session_id".into(),
                serde_json::Value::String(session_id.clone()),
            );
            for (key, value) in [
                ("offset", offset),
                ("limit", limit),
                ("max_chars", max_chars),
            ] {
                if let Some(value) = value {
                    params.insert(key.into(), serde_json::Value::from(*value));
                }
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::SessionSearch { query, limit } => {
            let mut r = Request::new("session_search");
            let mut params = serde_json::Map::new();
            params.insert("query".into(), serde_json::Value::String(query.clone()));
            if let Some(limit) = limit {
                params.insert("limit".into(), serde_json::Value::from(*limit));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::SessionWait {
            session_ids,
            timeout_ms,
        } => {
            let mut r = Request::new("session_wait");
            let mut params = serde_json::Map::new();
            params.insert("session_ids".into(), serde_json::json!(session_ids));
            if let Some(timeout_ms) = timeout_ms {
                params.insert("timeout_ms".into(), serde_json::Value::from(*timeout_ms));
            }
            r.params = Some(serde_json::Value::Object(params));
            r
        }
        Command::SessionInterrupt { session_id } => {
            let mut r = Request::new("session_interrupt");
            r.params = Some(serde_json::json!({ "session_id": session_id }));
            r
        }
        Command::WorkspaceList => {
            let mut r = Request::new("workspace");
            r.subcommand = Some("list".into());
            r.params = Some(serde_json::json!({}));
            r
        }
        Command::WorkspaceShow { checkout_id } => {
            let mut r = Request::new("workspace");
            r.subcommand = Some("show".into());
            r.params = Some(serde_json::json!({ "checkout_id": checkout_id }));
            r
        }
        Command::WorkspaceSwitch { checkout_id } => {
            let mut r = Request::new("workspace");
            r.subcommand = Some("switch".into());
            r.params = Some(serde_json::json!({ "checkout_id": checkout_id }));
            r
        }
        Command::WorkspaceFocus {
            checkout_id,
            member_id,
        } => {
            let mut r = Request::new("workspace");
            r.subcommand = Some("focus".into());
            r.params =
                Some(serde_json::json!({ "checkout_id": checkout_id, "member_id": member_id }));
            r
        }
        Command::Preview(preview) => preview_request(preview),
        Command::Computer(computer, vm) => {
            let mut r = computer_request(computer);
            insert_vm(&mut r, *vm);
            r
        }
        Command::VmRun {
            command,
            timeout_seconds,
            vm,
        } => {
            let mut r = Request::new("vm_run");
            let mut params = serde_json::Map::new();
            params.insert("command".into(), serde_json::Value::String(command.clone()));
            if let Some(timeout) = timeout_seconds {
                params.insert("timeout_seconds".into(), serde_json::Value::from(*timeout));
            }
            r.params = Some(serde_json::Value::Object(params));
            insert_vm(&mut r, *vm);
            r
        }
        Command::VmStatus { vm } => {
            let mut r = Request::new("vm_status");
            r.params = Some(serde_json::json!({}));
            insert_vm(&mut r, *vm);
            r
        }
        Command::Device(device) => device_request(device),
        Command::Resolve => Request::new("resolve"),
    };
    req.session_id = session_id;
    req.cwd = cwd;
    req
}

fn device_request(command: &DeviceCommand) -> Request {
    use serde_json::{json, Value};
    let (name, mut params) = match command {
        DeviceCommand::List => ("device_list", json!({})),
        DeviceCommand::Open { udid } => ("device_open", json!({ "udid": udid })),
        DeviceCommand::Snapshot { udid, query, limit } => {
            let mut params = json!({ "udid": udid, "limit": limit });
            if let Some(query) = query {
                params["query"] = Value::String(query.clone());
            }
            ("device_snapshot", params)
        }
        DeviceCommand::Screenshot { udid } => ("device_screenshot", json!({ "udid": udid })),
        DeviceCommand::Tap {
            udid,
            target,
            include_screenshot,
            ..
        } => {
            let mut params = json!({ "udid": udid, "include_screenshot": include_screenshot });
            match target {
                DeviceTarget::Ref(reference) => params["ref"] = Value::String(reference.clone()),
                DeviceTarget::Point { x, y } => {
                    params["x"] = json!(x);
                    params["y"] = json!(y);
                }
            }
            ("device_tap", params)
        }
        DeviceCommand::Swipe {
            udid,
            gesture,
            duration_ms,
            include_screenshot,
            ..
        } => {
            let mut params = json!({
                "udid": udid,
                "duration_ms": duration_ms,
                "include_screenshot": include_screenshot,
            });
            match gesture {
                DeviceSwipe::Direction(direction) => {
                    params["direction"] = Value::String(direction.clone())
                }
                DeviceSwipe::Points {
                    from_x,
                    from_y,
                    to_x,
                    to_y,
                } => {
                    params["from_x"] = json!(from_x);
                    params["from_y"] = json!(from_y);
                    params["to_x"] = json!(to_x);
                    params["to_y"] = json!(to_y);
                }
            }
            ("device_swipe", params)
        }
        DeviceCommand::Type {
            udid,
            text,
            include_screenshot,
            ..
        } => (
            "device_type",
            json!({ "udid": udid, "text": text, "include_screenshot": include_screenshot }),
        ),
        DeviceCommand::Button {
            udid,
            name,
            include_screenshot,
            ..
        } => (
            "device_button",
            json!({ "udid": udid, "name": name, "include_screenshot": include_screenshot }),
        ),
        DeviceCommand::Install { udid, app_path } => {
            ("device_install", json!({ "udid": udid, "app_path": app_path }))
        }
        DeviceCommand::Launch { udid, bundle_id, .. } => {
            ("device_launch", json!({ "udid": udid, "bundle_id": bundle_id }))
        }
        DeviceCommand::SetAppearance {
            udid,
            appearance,
            text_size,
            increase_contrast,
        } => {
            let mut params = json!({ "udid": udid });
            if let Some(value) = appearance {
                params["appearance"] = json!(value);
            }
            if let Some(value) = text_size {
                params["text_size"] = json!(value);
            }
            if let Some(value) = increase_contrast {
                params["increase_contrast"] = json!(value);
            }
            ("device_set_appearance", params)
        }
        DeviceCommand::SetNetwork { udid, wifi, data } => {
            let mut params = json!({ "udid": udid });
            if let Some(value) = wifi {
                params["wifi"] = json!(value);
            }
            if let Some(value) = data {
                params["data"] = json!(value);
            }
            ("device_set_network", params)
        }
        DeviceCommand::ClearData { udid, bundle_id } => (
            "device_clear_data",
            json!({ "udid": udid, "bundle_id": bundle_id }),
        ),
        DeviceCommand::SetSlim { udid, on } => {
            ("device_set_slim", json!({ "udid": udid, "on": on }))
        }
        DeviceCommand::SetAccessibility {
            udid,
            voiceover,
            reduce_motion,
            button_shapes,
            reduce_transparency,
            color_filter,
            liquid_glass,
        } => {
            let mut params = json!({ "udid": udid });
            for (key, value) in [
                ("voiceover", voiceover),
                ("reduce_motion", reduce_motion),
                ("button_shapes", button_shapes),
                ("reduce_transparency", reduce_transparency),
            ] {
                if let Some(value) = value {
                    params[key] = json!(value);
                }
            }
            for (key, value) in [("color_filter", color_filter), ("liquid_glass", liquid_glass)] {
                if let Some(value) = value {
                    params[key] = json!(value);
                }
            }
            ("device_set_accessibility", params)
        }
        DeviceCommand::SetPermission {
            udid,
            bundle_id,
            service,
            action,
        } => (
            "device_set_permission",
            json!({ "udid": udid, "bundle_id": bundle_id, "service": service, "action": action }),
        ),
        DeviceCommand::SetLocation { udid, location } => match location {
            Some((latitude, longitude)) => (
                "device_set_location",
                json!({ "udid": udid, "latitude": latitude, "longitude": longitude }),
            ),
            None => ("device_set_location", json!({ "udid": udid, "clear": true })),
        },
        DeviceCommand::Push {
            udid,
            bundle_id,
            payload,
        } => (
            "device_push",
            json!({ "udid": udid, "bundle_id": bundle_id, "payload": payload }),
        ),
        DeviceCommand::OpenUrl { udid, url, .. } => {
            ("device_open_url", json!({ "udid": udid, "url": url }))
        }
        DeviceCommand::Logs {
            udid,
            since_seconds,
            bundle_id,
            level,
            include_apple,
            query,
            limit,
        } => {
            let mut params = json!({
                "udid": udid,
                "since_seconds": since_seconds,
                "level": level,
                "include_apple": include_apple,
                "limit": limit,
            });
            if let Some(bundle_id) = bundle_id {
                params["bundle_id"] = json!(bundle_id);
            }
            if let Some(query) = query {
                params["query"] = json!(query);
            }
            ("device_logs", params)
        }
        DeviceCommand::Clipboard { udid, text } => {
            let mut params = json!({ "udid": udid });
            if let Some(text) = text {
                params["text"] = json!(text);
            }
            ("device_clipboard", params)
        }
        DeviceCommand::Rotate {
            udid, orientation, ..
        } => {
            ("device_rotate", json!({ "udid": udid, "orientation": orientation }))
        }
        DeviceCommand::Record { udid, action } => {
            ("device_record", json!({ "udid": udid, "action": action }))
        }
        DeviceCommand::RunFlow { udid, path } => {
            ("device_run_flow", json!({ "udid": udid, "path": path }))
        }
        DeviceCommand::FlowRecord { udid, path } => match path {
            Some(path) => (
                "device_flow_record",
                json!({ "udid": udid, "action": "start", "path": path }),
            ),
            None => (
                "device_flow_record",
                json!({ "udid": udid, "action": "stop" }),
            ),
        },
        DeviceCommand::SetRoute {
            udid,
            waypoints,
            gpx_path,
            speed_kmh,
        } => {
            let mut params = json!({ "udid": udid, "speed_kmh": speed_kmh });
            if let Some(points) = waypoints {
                params["waypoints"] = points
                    .iter()
                    .map(|(latitude, longitude)| json!({ "latitude": latitude, "longitude": longitude }))
                    .collect();
            }
            if let Some(path) = gpx_path {
                params["gpx_path"] = json!(path);
            }
            ("device_set_route", params)
        }
    };
    // Sent only when false, so the default request is unchanged.
    if command.skips_diff() {
        params["diff"] = json!(false);
    }
    let mut request = Request::new(name);
    request.params = Some(params);
    request
}

fn computer_request(command: &ComputerCommand) -> Request {
    let mut params = serde_json::Map::new();
    let name = match command {
        ComputerCommand::Apps { .. } => "computer_apps",
        ComputerCommand::Screenshot { window_id, .. } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            "computer_screenshot"
        }
        ComputerCommand::Inspect {
            window_id,
            query,
            limit,
            max_depth,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            if let Some(query) = query {
                params.insert("query".into(), serde_json::Value::String(query.clone()));
            }
            params.insert("limit".into(), serde_json::Value::from(*limit));
            params.insert("max_depth".into(), serde_json::Value::from(*max_depth));
            "computer_inspect"
        }
        ComputerCommand::Click {
            window_id,
            target,
            button,
            count,
            direct,
            post,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            insert_target(&mut params, target, "ref", "x", "y");
            if button != "left" {
                params.insert("button".into(), serde_json::Value::String(button.clone()));
            }
            if *count != 1 {
                params.insert("count".into(), serde_json::Value::from(*count));
            }
            insert_direct(&mut params, *direct);
            insert_post(&mut params, post);
            "computer_click"
        }
        ComputerCommand::Type {
            window_id,
            text,
            element,
            replace,
            direct,
            post,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            params.insert("text".into(), serde_json::Value::String(text.clone()));
            if let Some(element) = element {
                params.insert("ref".into(), serde_json::Value::String(element.clone()));
            }
            if *replace {
                params.insert("mode".into(), serde_json::Value::String("replace".into()));
            }
            insert_direct(&mut params, *direct);
            insert_post(&mut params, post);
            "computer_type"
        }
        ComputerCommand::Key {
            window_id,
            keys,
            direct,
            post,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            params.insert("keys".into(), serde_json::Value::String(keys.clone()));
            insert_direct(&mut params, *direct);
            insert_post(&mut params, post);
            "computer_key"
        }
        ComputerCommand::Scroll {
            window_id,
            target,
            dx,
            dy,
            direct,
            post,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            insert_target(&mut params, target, "ref", "x", "y");
            if *dx != 0 {
                params.insert("dx".into(), serde_json::Value::from(*dx));
            }
            if *dy != 0 {
                params.insert("dy".into(), serde_json::Value::from(*dy));
            }
            insert_direct(&mut params, *direct);
            insert_post(&mut params, post);
            "computer_scroll"
        }
        ComputerCommand::Drag {
            window_id,
            from,
            to_window_id,
            to,
            modifiers,
            direct,
            post,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            insert_target(&mut params, from, "ref", "x", "y");
            if let Some(to_window_id) = to_window_id {
                params.insert(
                    "to_window_id".into(),
                    serde_json::Value::from(*to_window_id),
                );
            }
            insert_target(&mut params, to, "to_ref", "to_x", "to_y");
            if !modifiers.is_empty() {
                params.insert(
                    "modifiers".into(),
                    serde_json::Value::from(modifiers.clone()),
                );
            }
            insert_direct(&mut params, *direct);
            insert_post(&mut params, post);
            "computer_drag"
        }
        ComputerCommand::OpenApp {
            name, bundle_id, ..
        } => {
            if let Some(name) = name {
                params.insert("name".into(), serde_json::Value::String(name.clone()));
            }
            if let Some(bundle_id) = bundle_id {
                params.insert(
                    "bundle_id".into(),
                    serde_json::Value::String(bundle_id.clone()),
                );
            }
            "computer_open_app"
        }
        ComputerCommand::Wait {
            window_id,
            query,
            disappear,
            timeout_ms,
            limit,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            params.insert("query".into(), serde_json::Value::String(query.clone()));
            if *disappear {
                params.insert(
                    "condition".into(),
                    serde_json::Value::String("disappear".into()),
                );
            }
            if *timeout_ms != 5000 {
                params.insert("timeout_ms".into(), serde_json::Value::from(*timeout_ms));
            }
            if *limit != 100 {
                params.insert("limit".into(), serde_json::Value::from(*limit));
            }
            "computer_wait"
        }
        ComputerCommand::Steps {
            window_id,
            steps,
            include_screenshot,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            params.insert(
                "steps".into(),
                serde_json::Value::Array(steps.iter().map(computer_step_params).collect()),
            );
            if *include_screenshot {
                params.insert("include_screenshot".into(), serde_json::Value::Bool(true));
            }
            "computer_steps"
        }
        ComputerCommand::Menu {
            window_id,
            path,
            list,
            post,
            ..
        } => {
            params.insert("window_id".into(), serde_json::Value::from(*window_id));
            if let Some(path) = path {
                params.insert("path".into(), serde_json::Value::from(path.clone()));
                insert_post(&mut params, post);
            }
            // An empty list names the menu bar, so it is sent.
            if let Some(list) = list {
                params.insert("list".into(), serde_json::Value::from(list.clone()));
            }
            "computer_menu"
        }
        ComputerCommand::Cancel { call_id } => {
            params.insert("call_id".into(), serde_json::Value::String(call_id.clone()));
            "computer_cancel"
        }
    };
    if let Some(call_id) = command.call_id() {
        params.insert("call_id".into(), serde_json::Value::String(call_id.into()));
    }
    let mut request = Request::new(name);
    request.params = Some(serde_json::Value::Object(params));
    request
}

/// Like the single action's params, non-default values only, plus `action`.
fn computer_step_params(step: &ComputerStep) -> serde_json::Value {
    let mut params = serde_json::Map::new();
    let action = match step {
        ComputerStep::Click {
            target,
            button,
            count,
            direct,
        } => {
            insert_step_target(&mut params, target);
            if button != "left" {
                params.insert("button".into(), serde_json::Value::String(button.clone()));
            }
            if *count != 1 {
                params.insert("count".into(), serde_json::Value::from(*count));
            }
            insert_direct(&mut params, *direct);
            "click"
        }
        ComputerStep::Type {
            text,
            target,
            replace,
            direct,
        } => {
            params.insert("text".into(), serde_json::Value::String(text.clone()));
            if let Some(target) = target {
                insert_step_target(&mut params, target);
            }
            if *replace {
                params.insert("mode".into(), serde_json::Value::String("replace".into()));
            }
            insert_direct(&mut params, *direct);
            "type"
        }
        ComputerStep::Key { keys, direct } => {
            params.insert("keys".into(), serde_json::Value::String(keys.clone()));
            insert_direct(&mut params, *direct);
            "key"
        }
        ComputerStep::Scroll {
            target,
            dx,
            dy,
            direct,
        } => {
            insert_step_target(&mut params, target);
            if *dx != 0 {
                params.insert("dx".into(), serde_json::Value::from(*dx));
            }
            if *dy != 0 {
                params.insert("dy".into(), serde_json::Value::from(*dy));
            }
            insert_direct(&mut params, *direct);
            "scroll"
        }
        ComputerStep::Wait {
            query,
            disappear,
            timeout_ms,
        } => {
            params.insert("query".into(), serde_json::Value::String(query.clone()));
            if *disappear {
                params.insert(
                    "condition".into(),
                    serde_json::Value::String("disappear".into()),
                );
            }
            if *timeout_ms != 5000 {
                params.insert("timeout_ms".into(), serde_json::Value::from(*timeout_ms));
            }
            "wait"
        }
        ComputerStep::Menu { path } => {
            params.insert("path".into(), serde_json::Value::from(path.clone()));
            "menu"
        }
    };
    params.insert("action".into(), serde_json::Value::String(action.into()));
    serde_json::Value::Object(params)
}

fn insert_step_target(
    params: &mut serde_json::Map<String, serde_json::Value>,
    target: &ComputerStepTarget,
) {
    let target = match target {
        ComputerStepTarget::Ref(element) => ComputerTarget::Ref(element.clone()),
        ComputerStepTarget::Point { x, y } => ComputerTarget::Point { x: *x, y: *y },
        ComputerStepTarget::Find(text) => {
            params.insert("find".into(), serde_json::Value::String(text.clone()));
            return;
        }
    };
    insert_target(params, &target, "ref", "x", "y");
}

fn insert_target(
    params: &mut serde_json::Map<String, serde_json::Value>,
    target: &ComputerTarget,
    ref_key: &str,
    x_key: &str,
    y_key: &str,
) {
    match target {
        ComputerTarget::Ref(element) => {
            params.insert(ref_key.into(), serde_json::Value::String(element.clone()));
        }
        ComputerTarget::Point { x, y } => {
            params.insert(x_key.into(), serde_json::Value::from(*x));
            params.insert(y_key.into(), serde_json::Value::from(*y));
        }
    }
}

/// Background delivery is the default on the app side, so only `direct` is sent.
fn insert_direct(params: &mut serde_json::Map<String, serde_json::Value>, direct: bool) {
    if direct {
        params.insert(
            "delivery".into(),
            serde_json::Value::String("direct".into()),
        );
    }
}

/// The app applies the same defaults, so only non-default values are sent.
fn insert_post(params: &mut serde_json::Map<String, serde_json::Value>, post: &ComputerPost) {
    if post.limit != 100 {
        params.insert("limit".into(), serde_json::Value::from(post.limit));
    }
    if let Some(query) = &post.query {
        params.insert("query".into(), serde_json::Value::String(query.clone()));
    }
    if let Some(max_depth) = post.max_depth {
        params.insert("max_depth".into(), serde_json::Value::from(max_depth));
    }
    if post.include_screenshot {
        params.insert("include_screenshot".into(), serde_json::Value::Bool(true));
    }
}

fn preview_request(command: &PreviewCommand) -> Request {
    match command {
        PreviewCommand::List => {
            let mut request = Request::new("preview_list");
            request.params = Some(serde_json::json!({}));
            request
        }
        PreviewCommand::Open { url, script_key } => {
            let mut request = Request::new("preview_open");
            let mut params = serde_json::Map::new();
            if let Some(url) = url {
                params.insert("url".into(), serde_json::Value::String(url.clone()));
            }
            if let Some(script_key) = script_key {
                params.insert(
                    "script_key".into(),
                    serde_json::Value::String(script_key.clone()),
                );
            }
            request.params = Some(serde_json::Value::Object(params));
            request
        }
        PreviewCommand::Navigate { preview_id, url } => {
            preview_request_with_params("preview_navigate", preview_id, |params| {
                params.insert("url".into(), serde_json::Value::String(url.clone()));
            })
        }
        PreviewCommand::Reload { preview_id } => {
            preview_request_with_params("preview_reload", preview_id, |_| {})
        }
        PreviewCommand::Back { preview_id } => {
            preview_request_with_params("preview_back", preview_id, |_| {})
        }
        PreviewCommand::Forward { preview_id } => {
            preview_request_with_params("preview_forward", preview_id, |_| {})
        }
        PreviewCommand::Inspect {
            preview_id,
            selector,
            limit,
        } => preview_request_with_params("preview_inspect", preview_id, |params| {
            if let Some(selector) = selector {
                params.insert(
                    "selector".into(),
                    serde_json::Value::String(selector.clone()),
                );
            }
            params.insert("limit".into(), serde_json::Value::from(*limit));
        }),
        PreviewCommand::Capture { preview_id, target } => {
            preview_request_with_params("preview_capture", preview_id, |params| match target {
                PreviewCaptureTarget::Viewport => {}
                PreviewCaptureTarget::Element { element_id } => {
                    params.insert(
                        "element_id".into(),
                        serde_json::Value::String(element_id.clone()),
                    );
                }
                PreviewCaptureTarget::Region {
                    x,
                    y,
                    width,
                    height,
                } => {
                    params.insert(
                        "region".into(),
                        serde_json::json!({
                            "x": x,
                            "y": y,
                            "width": width,
                            "height": height
                        }),
                    );
                }
            })
        }
        PreviewCommand::Console { preview_id, clear } => {
            preview_request_with_params("preview_console", preview_id, |params| {
                params.insert("clear".into(), serde_json::Value::Bool(*clear));
            })
        }
        PreviewCommand::Click {
            preview_id,
            element_id,
        } => preview_request_with_params("preview_click", preview_id, |params| {
            params.insert(
                "element_id".into(),
                serde_json::Value::String(element_id.clone()),
            );
        }),
        PreviewCommand::Type {
            preview_id,
            element_id,
            text,
            append,
        } => preview_request_with_params("preview_type", preview_id, |params| {
            params.insert(
                "element_id".into(),
                serde_json::Value::String(element_id.clone()),
            );
            params.insert("text".into(), serde_json::Value::String(text.clone()));
            params.insert("append".into(), serde_json::Value::Bool(*append));
        }),
        PreviewCommand::Scroll { preview_id, x, y } => {
            preview_request_with_params("preview_scroll", preview_id, |params| {
                params.insert("x".into(), serde_json::Value::from(*x));
                params.insert("y".into(), serde_json::Value::from(*y));
            })
        }
        PreviewCommand::Resize { preview_id, size } => {
            preview_request_with_params("preview_resize", preview_id, |params| match size {
                Some((width, height)) => {
                    params.insert("width".into(), serde_json::Value::from(*width));
                    params.insert("height".into(), serde_json::Value::from(*height));
                }
                None => {
                    params.insert("fill".into(), serde_json::Value::Bool(true));
                }
            })
        }
        PreviewCommand::Wait {
            preview_id,
            condition,
            selector,
            timeout_ms,
        } => preview_request_with_params("preview_wait", preview_id, |params| {
            params.insert(
                "condition".into(),
                serde_json::Value::String(condition.as_str().into()),
            );
            if let Some(selector) = selector {
                params.insert(
                    "selector".into(),
                    serde_json::Value::String(selector.clone()),
                );
            }
            params.insert("timeout_ms".into(), serde_json::Value::from(*timeout_ms));
        }),
        PreviewCommand::Cancel { preview_id } => {
            preview_request_with_params("preview_cancel", preview_id, |_| {})
        }
    }
}

fn preview_request_with_params(
    name: &'static str,
    preview_id: &str,
    add: impl FnOnce(&mut serde_json::Map<String, serde_json::Value>),
) -> Request {
    let mut request = Request::new(name);
    let mut params = serde_json::Map::new();
    params.insert(
        "preview_id".into(),
        serde_json::Value::String(preview_id.to_string()),
    );
    add(&mut params);
    request.params = Some(serde_json::Value::Object(params));
    request
}

pub fn build_session_request(command: &Command, session_id: String, cwd: String) -> Request {
    build_request(command, Some(session_id), Some(cwd))
}

/// The per-user socket directory Alas binds its `pid-<pid>` sockets under.
pub fn socket_dir() -> PathBuf {
    let uid = unsafe { libc::getuid() };
    PathBuf::from(format!("/tmp/alas-{}", uid))
}

/// True if a process with `pid` exists and we may signal it. Same-uid callers
/// get `0` for a live process; a missing process yields `ESRCH`.
fn process_alive(pid: i32) -> bool {
    unsafe { libc::kill(pid, 0) == 0 }
}

/// True if `dir` is safe to trust for socket discovery: a real directory (not
/// a symlink), owned by the current uid, with no group/other permission
/// bits. Mirrors the app's own guard
/// (`AgentHookSocketServer.prepareSocketDirectory`) — another local user
/// could otherwise pre-create a permissive `/tmp/alas-<uid>` at our
/// predictable path and plant sockets we'd trust.
fn socket_dir_is_safe(dir: &Path) -> bool {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    let Ok(c_path) = CString::new(dir.as_os_str().as_bytes()) else {
        return false;
    };
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::lstat(c_path.as_ptr(), &mut st) } != 0 {
        return false;
    }
    let is_dir = (st.st_mode & libc::S_IFMT) == libc::S_IFDIR;
    let owned_by_us = st.st_uid == unsafe { libc::getuid() };
    let no_group_or_other_bits = (st.st_mode as u32 & 0o777) & 0o077 == 0;
    is_dir && owned_by_us && no_group_or_other_bits
}

/// Live `pid-<pid>` sockets in `dir`, filtering out entries whose process has
/// exited. Non-`pid-` entries (e.g. per-leaf `sock-` symlinks) are ignored.
/// Refuses to trust `dir` at all unless it passes [`socket_dir_is_safe`].
pub fn discover_live_sockets_in(dir: &Path) -> Vec<PathBuf> {
    let mut result = Vec::new();
    if !socket_dir_is_safe(dir) {
        return result;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return result;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        let Some(pid_str) = name.strip_prefix("pid-") else {
            continue;
        };
        let Ok(pid) = pid_str.parse::<i32>() else {
            continue;
        };
        if pid > 0 && process_alive(pid) {
            result.push(entry.path());
        }
    }
    result.sort();
    result
}

/// Live Alas sockets under the standard per-user directory.
pub fn discover_live_sockets() -> Vec<PathBuf> {
    discover_live_sockets_in(&socket_dir())
}

#[derive(Debug)]
pub enum TransportError {
    Connect,
    Io,
    Malformed,
    ResponseTooLarge,
}

/// Bound on how long `send` will wait for a reply. Comfortably covers the
/// slowest CLI operations (`wt new`, `review`), which the old shell script
/// bounded the same way, while keeping a wedged app from hanging the shell
/// forever.
const READ_TIMEOUT: Duration = Duration::from_secs(30);

/// `computer_*` calls may wait on the user's approval prompt the first time
/// an app is used (up to the app's 50-second approval wait), so they get
/// longer than [`READ_TIMEOUT`]. The app cancels a computer call whose client
/// closes the connection, so giving up sooner would cancel an approved call.
pub const COMPUTER_READ_TIMEOUT: Duration = Duration::from_secs(120);

/// `device_open` may boot the simulator and wait for it (the app allows 300 s);
/// `device_install` may wait 50 s for the user to hand the simulator back, then
/// take up to 90 s.
pub const DEVICE_OPEN_READ_TIMEOUT: Duration = Duration::from_secs(330);

/// The guest's own bound on a `vm_run` command when the call gives none.
pub const VM_RUN_DEFAULT_TIMEOUT_SECONDS: u32 = 120;

/// How much longer than its command a `vm_run` waits, so the guest's
/// timed-out reply arrives before the connection gives up.
const VM_RUN_REPLY_GRACE: Duration = Duration::from_secs(30);

/// How long the app holds a `vm_run` while the user drives the VM, before it
/// runs: the connection waits that out too, so the command keeps its budget.
const VM_RUN_HOLD: Duration = Duration::from_secs(50);

/// `pr_create` and `stack_ship` check the branch, push it, and open the
/// PR/MRs with `gh`/`glab` before replying; on an SSH worktree each of those
/// runs over ssh. `pr_status` lists a gg stack with `gg ls` and reads every
/// request from the provider, which takes over 30 seconds on a large GitLab
/// stack. The remote helper's relay waits slightly longer than this.
const PR_READ_TIMEOUT: Duration = Duration::from_secs(120);

/// How long `dispatch` waits for the reply to `command`.
pub fn read_timeout(command: &Command) -> Duration {
    match command {
        Command::Computer(..) => COMPUTER_READ_TIMEOUT,
        Command::PrCreate { .. } | Command::PrStatus | Command::StackShip => PR_READ_TIMEOUT,
        Command::Device(DeviceCommand::Open { .. } | DeviceCommand::Install { .. }) => {
            DEVICE_OPEN_READ_TIMEOUT
        }
        Command::Device(..) => COMPUTER_READ_TIMEOUT,
        Command::VmRun {
            timeout_seconds, ..
        } => {
            Duration::from_secs(u64::from(
                timeout_seconds.unwrap_or(VM_RUN_DEFAULT_TIMEOUT_SECONDS),
            )) + VM_RUN_REPLY_GRACE
                + VM_RUN_HOLD
        }
        _ => READ_TIMEOUT,
    }
}
const MAX_RESPONSE_BYTES: usize = 12 * 1024 * 1024;

/// Bound on how long a single non-mutating `resolve` probe (used to find the
/// owning instance among several live sockets) may take. Kept short and
/// applied in parallel across sockets so a wedged, unrelated Alas instance
/// cannot stall directory dispatch by anywhere near [`READ_TIMEOUT`].
const PROBE_TIMEOUT: Duration = Duration::from_secs(2);

/// Send one request over `socket` and return the parsed reply. Writes the JSON
/// bytes (the app parses as soon as the object is complete), then reads to EOF
/// (bounded by [`READ_TIMEOUT`]).
pub fn send(socket: &Path, req: &Request) -> Result<Response, TransportError> {
    send_with_timeout(socket, req, READ_TIMEOUT)
}

/// `send`, parameterized on the read timeout for calls that legitimately
/// take longer than [`READ_TIMEOUT`], and for tests.
pub fn send_with_timeout(
    socket: &Path,
    req: &Request,
    read_timeout: Duration,
) -> Result<Response, TransportError> {
    send_polling(socket, req, read_timeout, read_timeout, || true)
        .unwrap_or(Err(TransportError::Io))
}

/// How often [`send_while`] asks whether its caller still wants the reply.
const SEND_WHILE_POLL: Duration = Duration::from_millis(100);

/// `send_with_timeout` that gives up once `keep_going` turns false, checked
/// at least every [`SEND_WHILE_POLL`]: it closes the connection, so the app
/// stops a call that ends with its client, and returns None.
pub fn send_while(
    socket: &Path,
    req: &Request,
    read_timeout: Duration,
    keep_going: impl Fn() -> bool,
) -> Option<Result<Response, TransportError>> {
    send_polling(
        socket,
        req,
        read_timeout,
        read_timeout.min(SEND_WHILE_POLL),
        keep_going,
    )
}

/// Writes the request, then reads to EOF, failing after `read_timeout`
/// without data. Wakes every `poll` to ask `keep_going`; None once it says no.
fn send_polling(
    socket: &Path,
    req: &Request,
    read_timeout: Duration,
    poll: Duration,
    keep_going: impl Fn() -> bool,
) -> Option<Result<Response, TransportError>> {
    let payload = match serde_json::to_vec(req) {
        Ok(payload) => payload,
        Err(_) => return Some(Err(TransportError::Malformed)),
    };
    let Ok(mut stream) = UnixStream::connect(socket) else {
        return Some(Err(TransportError::Connect));
    };
    if stream.set_read_timeout(Some(poll)).is_err()
        || stream.write_all(&payload).is_err()
        || stream.flush().is_err()
    {
        return Some(Err(TransportError::Io));
    }
    let mut buf = Vec::new();
    let mut chunk = [0u8; 8192];
    let mut last_data = std::time::Instant::now();
    loop {
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(read) => {
                if buf.len() + read > MAX_RESPONSE_BYTES {
                    return Some(Err(TransportError::ResponseTooLarge));
                }
                buf.extend_from_slice(&chunk[..read]);
                last_data = std::time::Instant::now();
            }
            Err(err)
                if matches!(
                    err.kind(),
                    std::io::ErrorKind::WouldBlock
                        | std::io::ErrorKind::TimedOut
                        | std::io::ErrorKind::Interrupted
                ) =>
            {
                if !keep_going() {
                    return None;
                }
                if last_data.elapsed() >= read_timeout {
                    return Some(Err(TransportError::Io));
                }
            }
            Err(_) => return Some(Err(TransportError::Io)),
        }
    }
    Some(serde_json::from_slice(&buf).map_err(|_| TransportError::Malformed))
}

/// The one-shot registration ping `alas mcp` sends over the unix socket so
/// the app knows the server actually started (stdio) or the adapter
/// connected (http). Its own `kind`, distinct from the "cli" request path and
/// the hook-event path.
pub fn hello_payload(session_id: &str, transport: &str) -> serde_json::Value {
    serde_json::json!({
        "v": PROTOCOL_VERSION,
        "kind": "mcp_hello",
        "session_id": session_id,
        "transport": transport,
    })
}

/// Best-effort: retry the hello without delaying MCP initialization.
pub fn send_hello(socket: &Path, session_id: &str, transport: &str) {
    let payload = match serde_json::to_vec(&hello_payload(session_id, transport)) {
        Ok(p) => p,
        Err(_) => return,
    };
    let socket = socket.to_path_buf();
    let _ = std::thread::Builder::new()
        .name("alas-mcp-hello".into())
        .spawn(move || {
            for attempt in 0..3 {
                let sent = UnixStream::connect(&socket).and_then(|mut stream| {
                    stream.set_read_timeout(Some(PROBE_TIMEOUT))?;
                    stream.write_all(&payload)?;
                    stream.flush()?;
                    let mut buf = Vec::new();
                    stream.read_to_end(&mut buf)?;
                    Ok(())
                });
                if sent.is_ok() {
                    return;
                }
                if attempt < 2 {
                    std::thread::sleep(Duration::from_secs(4));
                }
            }
        });
}

/// How the CLI addresses the app: an exact pane (inside Alas) or a directory
/// (anywhere else).
#[derive(Debug, Clone, PartialEq)]
pub enum Target {
    Session { socket: String, session_id: String },
    Directory { cwd: String },
}

/// Resolve the target from the environment. Inside Alas both vars are set and
/// we address the exact session; otherwise we address the logical directory.
pub fn resolve_target() -> Target {
    let socket = std::env::var("ALAS_SOCKET_PATH")
        .ok()
        .filter(|s| !s.is_empty());
    let session = std::env::var("ALAS_SESSION_ID")
        .ok()
        .filter(|s| !s.is_empty());
    if let (Some(socket), Some(session_id)) = (socket, session) {
        return Target::Session { socket, session_id };
    }
    let cwd = absolutize(&logical_base(), ".");
    Target::Directory { cwd }
}

#[derive(Debug)]
pub enum DispatchError {
    NoAlas,
    NotInWorktree,
    Ambiguous,
    Transport(TransportError),
}

/// Send `command` to the right app. Session targets go straight to their
/// socket. Directory targets discover live sockets and pick the unique owner
/// (via a non-mutating `resolve` probe) before sending the real command.
pub fn dispatch(command: &Command, target: &Target) -> Result<Response, DispatchError> {
    match target {
        Target::Session { socket, session_id } => {
            let cwd = absolutize(&logical_base(), ".");
            let req = build_session_request(command, session_id.clone(), cwd);
            send_with_timeout(Path::new(socket), &req, read_timeout(command))
                .map_err(DispatchError::Transport)
        }
        Target::Directory { .. } => {
            let sockets = discover_live_sockets();
            dispatch_to_sockets(command, target, &sockets)
        }
    }
}

/// Directory-mode dispatch against an explicit socket list (separated out so it
/// is testable without touching `/tmp`).
pub fn dispatch_to_sockets(
    command: &Command,
    target: &Target,
    sockets: &[PathBuf],
) -> Result<Response, DispatchError> {
    let Target::Directory { cwd } = target else {
        unreachable!("dispatch_to_sockets is directory-only");
    };
    if sockets.is_empty() {
        return Err(DispatchError::NoAlas);
    }
    if is_workspace_command(command) {
        return match sockets {
            [socket] => {
                let req = build_request(command, None, Some(cwd.clone()));
                send_with_timeout(socket, &req, read_timeout(command)).map_err(DispatchError::Transport)
            }
            _ => Err(DispatchError::Ambiguous),
        };
    }

    // Probe every live socket with a non-mutating resolve first, then send
    // the real command only to the unique owner. This applies uniformly
    // regardless of socket count (even a single running app is probed) so
    // "not inside an Alas worktree" maps to the same DispatchError, and thus
    // the same exit code, whether one or many instances are running.
    //
    // Probes run in parallel with a short [`PROBE_TIMEOUT`] rather than
    // sequentially with the normal (30s) timeout, so a single wedged,
    // unrelated Alas instance cannot stall dispatch for everyone else.
    let probe = build_request(&Command::Resolve, None, Some(cwd.clone()));
    let mut owners = Vec::new();
    std::thread::scope(|scope| {
        let handles: Vec<_> = sockets
            .iter()
            .map(|socket| {
                let probe = &probe;
                scope.spawn(move || {
                    let ok = matches!(
                        send_with_timeout(socket, probe, PROBE_TIMEOUT),
                        Ok(resp) if resp.ok
                    );
                    (socket, ok)
                })
            })
            .collect();
        for handle in handles {
            let (socket, ok) = handle.join().expect("probe thread should not panic");
            if ok {
                owners.push(socket.clone());
            }
        }
    });
    match owners.len() {
        0 => Err(DispatchError::NotInWorktree),
        1 => {
            let req = build_request(command, None, Some(cwd.clone()));
            send_with_timeout(&owners[0], &req, read_timeout(command))
                .map_err(DispatchError::Transport)
        }
        _ => Err(DispatchError::Ambiguous),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::UnixListener;
    use std::path::Path;
    use std::sync::mpsc;
    use std::thread;
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

    #[test]
    fn visual_show_request_carries_presentation_only_when_set() {
        let request = |presentation: Option<&str>| {
            build_request(
                &Command::VisualShow {
                    title: "T".into(),
                    html: "<p>".into(),
                    question: None,
                    presentation: presentation.map(String::from),
                    tool_call_id: None,
                },
                None,
                None,
            )
            .params
        };
        assert_eq!(
            request(Some("card")),
            Some(serde_json::json!({ "title": "T", "html": "<p>", "presentation": "card" }))
        );
        assert_eq!(request(None), Some(serde_json::json!({ "title": "T", "html": "<p>" })));
    }

    #[test]
    fn visual_show_request_carries_the_question_in_params() {
        let request = build_request(
            &Command::VisualShow {
                title: "Layouts".into(),
                html: "<h2>Pick</h2>".into(),
                question: Some(VisualQuestion {
                    prompt: "Which?".into(),
                    options: vec![
                        VisualOption { id: "a".into(), label: "One".into() },
                        VisualOption { id: "b".into(), label: "Two".into() },
                    ],
                    allow_multiple: true,
                }),
                presentation: None,
                tool_call_id: None,
            },
            Some("acp-1".into()),
            Some("/wt".into()),
        );
        assert_eq!(request.command, "visual_show");
        assert_eq!(request.session_id.as_deref(), Some("acp-1"));
        assert_eq!(
            request.params,
            Some(serde_json::json!({
                "title": "Layouts",
                "html": "<h2>Pick</h2>",
                "question": {
                    "prompt": "Which?",
                    "options": [{ "id": "a", "label": "One" }, { "id": "b", "label": "Two" }],
                    "allow_multiple": true
                }
            }))
        );
    }

    #[test]
    fn artifact_publish_request_carries_its_arguments_in_params() {
        let full = build_request(
            &Command::ArtifactPublish {
                path: "/wt/.alas/artifacts/a.html".into(),
                title: Some("T".into()),
                note: Some("n".into()),
                tool_call_id: Some("t1".into()),
            },
            Some("acp-1".into()),
            Some("/wt".into()),
        );
        assert_eq!(full.command, "artifact_publish");
        assert_eq!(
            full.params,
            Some(serde_json::json!({
                "path": "/wt/.alas/artifacts/a.html",
                "title": "T",
                "note": "n",
                "tool_call_id": "t1"
            }))
        );
        let bare = build_request(
            &Command::ArtifactPublish {
                path: "/wt/.alas/artifacts/a.html".into(),
                title: None,
                note: None,
                tool_call_id: None,
            },
            None,
            None,
        );
        assert_eq!(bare.params, Some(serde_json::json!({ "path": "/wt/.alas/artifacts/a.html" })));
    }

    #[test]
    fn absolutize_joins_relative_against_base_without_resolving_symlinks() {
        let base = Path::new("/logical/dir with spaces");
        assert_eq!(
            absolutize(base, "sub/file.txt"),
            "/logical/dir with spaces/sub/file.txt"
        );
    }

    #[test]
    fn absolutize_normalizes_dot_and_dotdot_lexically() {
        let base = Path::new("/a/b");
        assert_eq!(absolutize(base, "../c/./d"), "/a/c/d");
        assert_eq!(absolutize(base, "/x//y/"), "/x/y");
    }

    #[test]
    fn absolutize_keeps_absolute_input() {
        let base = Path::new("/a/b");
        assert_eq!(absolutize(base, "/etc/hosts"), "/etc/hosts");
    }

    #[test]
    fn hello_payload_shape() {
        let v = hello_payload("SID-1", "stdio");
        assert_eq!(v["v"], PROTOCOL_VERSION);
        assert_eq!(v["kind"], "mcp_hello");
        assert_eq!(v["session_id"], "SID-1");
        assert_eq!(v["transport"], "stdio");
    }

    #[test]
    fn send_hello_retries_across_registration_grace_period() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let socket =
            std::env::temp_dir().join(format!("alas-hello-{}-{unique}.sock", std::process::id()));
        let server_socket = socket.clone();
        let server = thread::spawn(move || {
            thread::sleep(Duration::from_millis(2_500));
            let listener = UnixListener::bind(&server_socket).unwrap();
            listener.set_nonblocking(true).unwrap();
            let deadline = Instant::now() + Duration::from_millis(2_500);
            loop {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        let mut payload = [0; 512];
                        let count = stream.read(&mut payload).unwrap();
                        stream.write_all(b"{}").unwrap();
                        return Some(payload[..count].to_vec());
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        if Instant::now() >= deadline {
                            return None;
                        }
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(error) => panic!("accept failed: {error}"),
                }
            }
        });

        send_hello(&socket, "SID-retry", "stdio");

        let payload = server.join().unwrap().expect("hello was not retried");
        let hello: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(hello["session_id"], "SID-retry");
        let _ = std::fs::remove_file(socket);
    }

    #[test]
    fn send_hello_does_not_block_when_ack_is_delayed() {
        let socket =
            std::env::temp_dir().join(format!("alas-hello-{}-delayed.sock", std::process::id()));
        let listener = UnixListener::bind(&socket).unwrap();
        let (accepted_tx, accepted_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut payload = [0; 512];
            stream.read(&mut payload).unwrap();
            accepted_tx.send(()).unwrap();
            release_rx.recv().unwrap();
        });

        let started = Instant::now();
        send_hello(&socket, "SID-delayed", "stdio");
        assert!(started.elapsed() < Duration::from_millis(100));
        accepted_rx
            .recv_timeout(Duration::from_millis(300))
            .unwrap();

        release_tx.send(()).unwrap();
        server.join().unwrap();
        let _ = std::fs::remove_file(socket);
    }

    #[test]
    fn open_request_omits_absent_fields() {
        let mut req = Request::new("open");
        req.session_id = Some("s1".into());
        req.paths = Some(vec!["/tmp/a.txt".into()]);
        let json = serde_json::to_string(&req).unwrap();
        assert_eq!(
            json,
            r#"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["/tmp/a.txt"]}"#
        );
    }

    #[test]
    fn open_line_range_uses_params_with_legacy_paths() {
        let command = Command::OpenAt {
            path: "/tmp/a.txt".into(),
            line: 12,
            end_line: Some(15),
        };
        let request = build_request(&command, Some("s1".into()), None);
        let json = serde_json::to_string(&request).unwrap();
        assert_eq!(
            json,
            r#"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["/tmp/a.txt"],"params":{"end_line":15,"line":12}}"#
        );
    }

    #[test]
    fn open_line_target_omits_absent_end_line() {
        let command = Command::OpenAt {
            path: "/tmp/a.txt".into(),
            line: 12,
            end_line: None,
        };
        let request = build_request(&command, None, None);
        let json = serde_json::to_string(&request).unwrap();
        assert_eq!(
            json,
            r#"{"v":1,"kind":"cli","command":"open","paths":["/tmp/a.txt"],"params":{"line":12}}"#
        );
    }

    #[test]
    fn params_envelope_serializes_only_when_present() {
        let mut req = Request::new("review_comments");
        req.session_id = Some("s1".into());
        req.params = Some(serde_json::json!({ "state": "all" }));
        let json = serde_json::to_string(&req).unwrap();
        assert_eq!(
            json,
            r#"{"v":1,"kind":"cli","command":"review_comments","session_id":"s1","params":{"state":"all"}}"#
        );

        let bare = serde_json::to_string(&Request::new("resolve")).unwrap();
        assert!(!bare.contains("params"), "absent params must not serialize");
    }

    #[test]
    fn session_commands_use_params_and_preserve_the_injected_session_id() {
        let new = Command::SessionNew {
            prompt: "Task".into(),
            agent: Some("codex".into()),
            worktree: SessionWorktreeTarget::New {
                branch: "child".into(),
                base: Some("origin/main".into()),
            },
            model: Some("gpt-5.2".into()),
            reasoning: Some("high".into()),
            role: Some("reviewer".into()),
            peer: Some("mini".into()),
            project: Some("alas".into()),
        };
        let request = build_request(&new, Some("acp-1".into()), None);
        assert_eq!(request.session_id.as_deref(), Some("acp-1"));
        assert_eq!(
            request.params,
            Some(serde_json::json!({
                "prompt": "Task",
                "agent": "codex",
                "model": "gpt-5.2",
                "reasoning": "high",
                "role": "reviewer",
                "peer": "mini",
                "project": "alas",
                "new_worktree": { "branch": "child", "base": "origin/main" }
            }))
        );

        let send = build_request(
            &Command::SessionSend {
                session_id: "child".into(),
                prompt: "Follow up".into(),
            },
            Some("acp-1".into()),
            None,
        );
        assert_eq!(send.command, "session_send");
        assert_eq!(send.session_id.as_deref(), Some("acp-1"));

        let agents = build_request(
            &Command::AgentList {
                worktree: None,
                peer: None,
            },
            Some("acp-1".into()),
            None,
        );
        assert_eq!(agents.command, "agent_list");
        assert_eq!(agents.session_id.as_deref(), Some("acp-1"));
        assert_eq!(agents.params, Some(serde_json::json!({})));
        let scoped = build_request(
            &Command::AgentList {
                worktree: Some("feature".into()),
                peer: Some("mini".into()),
            },
            Some("acp-1".into()),
            None,
        );
        assert_eq!(
            scoped.params,
            Some(serde_json::json!({ "worktree": "feature", "peer": "mini" }))
        );
        assert_eq!(
            send.params,
            Some(serde_json::json!({ "session_id": "child", "prompt": "Follow up" }))
        );

        let read = build_request(
            &Command::SessionRead {
                session_id: "child".into(),
                offset: Some(0),
                limit: None,
                max_chars: Some(500),
            },
            Some("acp-1".into()),
            None,
        );
        assert_eq!(read.command, "session_read");
        assert_eq!(
            read.params,
            Some(serde_json::json!({ "session_id": "child", "offset": 0, "max_chars": 500 }))
        );
        let wait = build_request(
            &Command::SessionWait {
                session_ids: vec!["a".into(), "b".into()],
                timeout_ms: None,
            },
            Some("acp-1".into()),
            None,
        );
        assert_eq!(
            wait.params,
            Some(serde_json::json!({ "session_ids": ["a", "b"] }))
        );
    }

    #[test]
    fn response_parses_lines_and_error_defaults() {
        let ok: Response = serde_json::from_str(r#"{"ok":true}"#).unwrap();
        assert!(ok.ok && ok.lines.is_none() && ok.error.is_none() && ok.exit_code.is_none());
        let err: Response = serde_json::from_str(r#"{"ok":false,"error":"nope"}"#).unwrap();
        assert_eq!(err.error.as_deref(), Some("nope"));
        assert_eq!(err.exit_code, None);
        let coded: Response = serde_json::from_str(
            r#"{"ok":false,"error":"workspace_recovery_required: recover","exit_code":3}"#,
        )
        .unwrap();
        assert_eq!(coded.exit_code, Some(3));
    }

    #[test]
    fn builds_wt_new_with_base() {
        let cmd = Command::WtNew {
            branch: "feature".into(),
            base: Some("main".into()),
        };
        let req = build_request(&cmd, Some("s1".into()), None);
        let json = serde_json::to_string(&req).unwrap();
        assert_eq!(
            json,
            r#"{"v":1,"kind":"cli","command":"wt","session_id":"s1","subcommand":"new","branch":"feature","base":"main"}"#
        );
    }

    #[test]
    fn builds_wt_delete_flags_and_cwd() {
        let cmd = Command::WtDelete {
            target: "feature".into(),
            force: true,
            keep_branch: false,
        };
        let req = build_request(&cmd, None, Some("/repo".into()));
        assert_eq!(req.command, "wt");
        assert_eq!(req.subcommand.as_deref(), Some("delete"));
        assert_eq!(req.cwd.as_deref(), Some("/repo"));
        assert_eq!(req.force, Some(true));
        assert_eq!(req.keep_branch, Some(false));
    }

    #[test]
    fn builds_review_local_and_provider() {
        let local = build_request(
            &Command::Review {
                target: None,
                worktree: None,
            },
            Some("s1".into()),
            None,
        );
        assert_eq!(local.command, "review");
        assert!(local.target.is_none());
        let provider = build_request(
            &Command::Review {
                target: Some("123".into()),
                worktree: None,
            },
            Some("s1".into()),
            None,
        );
        assert_eq!(provider.target.as_deref(), Some("123"));
    }

    #[test]
    fn review_worktree_travels_in_params() {
        let req = build_request(
            &Command::Review {
                target: Some("abc123".into()),
                worktree: Some("feature-x".into()),
            },
            Some("s1".into()),
            None,
        );
        assert_eq!(req.command, "review");
        assert_eq!(req.target.as_deref(), Some("abc123"));
        assert_eq!(
            req.params,
            Some(serde_json::json!({ "worktree": "feature-x" }))
        );

        let bare = build_request(
            &Command::Review {
                target: None,
                worktree: None,
            },
            Some("s1".into()),
            None,
        );
        assert_eq!(bare.params, None);
    }

    #[test]
    fn builds_notify_params() {
        let cmd = Command::Notify {
            body: "Blocked on input".into(),
            title: Some("Need input".into()),
            level: Some("attention".into()),
        };
        let req = build_request(&cmd, Some("s1".into()), None);
        assert_eq!(req.command, "notify");
        assert_eq!(
            req.params,
            Some(serde_json::json!({
                "body": "Blocked on input",
                "title": "Need input",
                "level": "attention"
            }))
        );
    }

    #[test]
    fn builds_review_comments_with_params_envelope() {
        let cmd = Command::ReviewComments {
            session_id: Some("sid".into()),
            state: Some("all".into()),
        };
        let req = build_request(&cmd, None, Some("/wt".into()));
        assert_eq!(req.command, "review_comments");
        let params = req.params.expect("params must be set");
        assert_eq!(params["session_id"], serde_json::json!("sid"));
        assert_eq!(params["state"], serde_json::json!("all"));

        let bare = build_request(
            &Command::ReviewComments {
                session_id: None,
                state: None,
            },
            None,
            Some("/wt".into()),
        );
        assert_eq!(bare.params, Some(serde_json::json!({})));
    }

    #[test]
    fn builds_review_reply_and_resolve_params() {
        let reply = build_request(
            &Command::ReviewReply {
                comment_id: "c1".into(),
                body: "done".into(),
            },
            None,
            Some("/wt".into()),
        );
        assert_eq!(reply.command, "review_reply");
        assert_eq!(
            reply.params,
            Some(serde_json::json!({"comment_id": "c1", "body": "done"}))
        );

        let resolve = build_request(
            &Command::ReviewResolve {
                comment_id: "c1".into(),
                reply: Some("fixed".into()),
                reopen: false,
            },
            None,
            Some("/wt".into()),
        );
        assert_eq!(resolve.command, "review_resolve");
        assert_eq!(
            resolve.params,
            Some(serde_json::json!({"comment_id": "c1", "reply": "fixed"}))
        );

        let reopen = build_request(
            &Command::ReviewResolve {
                comment_id: "c1".into(),
                reply: None,
                reopen: true,
            },
            None,
            Some("/wt".into()),
        );
        assert_eq!(
            reopen.params,
            Some(serde_json::json!({"comment_id": "c1", "reopen": true}))
        );
    }

    #[test]
    fn builds_review_comment_add_params() {
        let cmd = Command::ReviewCommentAdd {
            path: "src/a.swift".into(),
            start_line: 10,
            end_line: Some(12),
            side: Some("new".into()),
            body: "consider guard".into(),
            session_id: None,
        };
        let req = build_request(&cmd, None, Some("/wt".into()));
        assert_eq!(req.command, "review_comment_add");
        assert_eq!(
            req.params,
            Some(serde_json::json!({
                "path": "src/a.swift",
                "start_line": 10,
                "end_line": 12,
                "side": "new",
                "body": "consider guard"
            }))
        );
    }

    #[test]
    fn builds_review_finish_params() {
        let cmd = Command::ReviewFinish {
            session_id: Some("sid".into()),
            verdict: Some("request_changes".into()),
            summary: Some("Fix the race.".into()),
        };
        let req = build_request(&cmd, None, Some("/wt".into()));
        assert_eq!(req.command, "review_finish");
        assert_eq!(
            req.params,
            Some(serde_json::json!({
                "session_id": "sid",
                "verdict": "request_changes",
                "summary": "Fix the race."
            }))
        );
    }

    #[test]
    fn builds_pr_create_and_status_params() {
        let create = build_request(
            &Command::PrCreate {
                title: "fix: retry".into(),
                body: "Why.".into(),
                draft: false,
                base: None,
            },
            Some("acp-1".into()),
            Some("/wt".into()),
        );
        assert_eq!(create.command, "pr_create");
        assert_eq!(create.session_id.as_deref(), Some("acp-1"));
        assert_eq!(
            create.params,
            Some(serde_json::json!({ "title": "fix: retry", "body": "Why.", "draft": false }))
        );

        let with_base = build_request(
            &Command::PrCreate {
                title: "fix: retry".into(),
                body: "Why.".into(),
                draft: true,
                base: Some("release".into()),
            },
            None,
            Some("/wt".into()),
        );
        assert_eq!(
            with_base.params,
            Some(serde_json::json!({
                "title": "fix: retry",
                "body": "Why.",
                "draft": true,
                "base": "release"
            }))
        );

        let status = build_request(&Command::PrStatus, Some("acp-1".into()), Some("/wt".into()));
        assert_eq!(status.command, "pr_status");
        assert_eq!(status.params, Some(serde_json::json!({})));

        let ship = build_request(&Command::StackShip, Some("acp-1".into()), Some("/wt".into()));
        assert_eq!(ship.command, "stack_ship");
        assert_eq!(ship.params, Some(serde_json::json!({})));
    }

    #[test]
    fn builds_resolve_with_cwd_only() {
        let req = build_request(&Command::Resolve, None, Some("/repo".into()));
        assert_eq!(req.command, "resolve");
        assert_eq!(req.cwd.as_deref(), Some("/repo"));
        assert!(req.session_id.is_none());
    }

    #[test]
    fn session_target_request_includes_logical_cwd() {
        let req = build_session_request(&Command::Resolve, "s1".into(), "/repo/member".into());
        assert_eq!(req.command, "resolve");
        assert_eq!(req.session_id.as_deref(), Some("s1"));
        assert_eq!(req.cwd.as_deref(), Some("/repo/member"));
    }

    #[test]
    fn workspace_commands_build_versioned_requests() {
        let checkout = "7D064822-8491-4E33-BD74-355FD2AB3330".to_string();
        let member = "C2476427-94B2-423F-A490-568775E8B309".to_string();

        let list = build_request(&Command::WorkspaceList, None, Some("/repo".into()));
        assert_eq!(list.command, "workspace");
        assert_eq!(list.subcommand.as_deref(), Some("list"));
        assert_eq!(list.cwd.as_deref(), Some("/repo"));

        let show = build_request(
            &Command::WorkspaceShow {
                checkout_id: checkout.clone(),
            },
            Some("s1".into()),
            None,
        );
        assert_eq!(show.command, "workspace");
        assert_eq!(show.subcommand.as_deref(), Some("show"));
        assert_eq!(show.params.as_ref().unwrap()["checkout_id"], checkout);

        let focus = build_request(
            &Command::WorkspaceFocus {
                checkout_id: checkout.clone(),
                member_id: member.clone(),
            },
            Some("s1".into()),
            None,
        );
        assert_eq!(focus.command, "workspace");
        assert_eq!(focus.subcommand.as_deref(), Some("focus"));
        assert_eq!(focus.params.as_ref().unwrap()["checkout_id"], checkout);
        assert_eq!(focus.params.as_ref().unwrap()["member_id"], member);
    }

    #[test]
    fn computer_calls_outwait_the_approval_card() {
        let apps = Command::Computer(ComputerCommand::Apps { call_id: None }, None);
        assert_eq!(read_timeout(&apps), COMPUTER_READ_TIMEOUT);
        assert_eq!(read_timeout(&Command::Resolve), READ_TIMEOUT);
    }

    #[test]
    fn vm_run_outwaits_its_guest_timeout() {
        let run = |timeout_seconds| Command::VmRun {
            command: "ls".into(),
            timeout_seconds,
            vm: None,
        };
        // The command's own bound, the reply grace, and up to 50 s held while the user drives the VM.
        assert_eq!(read_timeout(&run(None)), Duration::from_secs(200));
        assert_eq!(read_timeout(&run(Some(600))), Duration::from_secs(680));
        assert_eq!(read_timeout(&Command::VmStatus { vm: None }), READ_TIMEOUT);
    }

    #[test]
    fn device_commands_serialize_as_params_only_requests() {
        let build = |device: DeviceCommand| {
            let request = build_request(&Command::Device(device), Some("acp-1".into()), None);
            (request.command, request.params.unwrap())
        };
        let udid = || "U-1".to_string();
        assert_eq!(build(DeviceCommand::List), ("device_list".into(), serde_json::json!({})));
        assert_eq!(
            build(DeviceCommand::Snapshot {
                udid: udid(),
                query: None,
                limit: 200
            }),
            (
                "device_snapshot".into(),
                serde_json::json!({ "udid": "U-1", "limit": 200 })
            )
        );
        assert_eq!(
            build(DeviceCommand::Tap {
                diff: true,
                udid: udid(),
                target: DeviceTarget::Ref("s2e3".into()),
                include_screenshot: true
            }),
            (
                "device_tap".into(),
                serde_json::json!({ "udid": "U-1", "ref": "s2e3", "include_screenshot": true })
            )
        );
        assert_eq!(
            build(DeviceCommand::Tap {
                diff: true,
                udid: udid(),
                target: DeviceTarget::Point { x: 120.5, y: 300.0 },
                include_screenshot: false
            })
            .1,
            serde_json::json!({ "udid": "U-1", "x": 120.5, "y": 300.0, "include_screenshot": false })
        );
        assert_eq!(
            build(DeviceCommand::Swipe {
                diff: true,
                udid: udid(),
                gesture: DeviceSwipe::Direction("up".into()),
                duration_ms: 300,
                include_screenshot: false
            }),
            (
                "device_swipe".into(),
                serde_json::json!({ "udid": "U-1", "direction": "up", "duration_ms": 300, "include_screenshot": false })
            )
        );
        assert_eq!(
            build(DeviceCommand::Type {
                diff: true,
                udid: udid(),
                text: "Hi\n".into(),
                include_screenshot: false
            })
            .0,
            "device_type"
        );
        assert_eq!(
            build(DeviceCommand::Install {
                udid: udid(),
                app_path: "/b/Hello.app".into()
            }),
            (
                "device_install".into(),
                serde_json::json!({ "udid": "U-1", "app_path": "/b/Hello.app" })
            )
        );
        assert_eq!(
            build(DeviceCommand::Launch {
                diff: true,
                udid: udid(),
                bundle_id: "com.example.hello".into()
            }),
            (
                "device_launch".into(),
                serde_json::json!({ "udid": "U-1", "bundle_id": "com.example.hello" })
            )
        );
        assert_eq!(
            build(DeviceCommand::SetRoute {
                udid: udid(),
                waypoints: Some(vec![(1.0, 2.0), (3.0, 4.0)]),
                gpx_path: None,
                speed_kmh: 5.0
            }),
            (
                "device_set_route".into(),
                serde_json::json!({ "udid": "U-1", "speed_kmh": 5.0, "waypoints": [{ "latitude": 1.0, "longitude": 2.0 }, { "latitude": 3.0, "longitude": 4.0 }] })
            )
        );
        assert_eq!(
            build(DeviceCommand::FlowRecord {
                udid: udid(),
                path: None
            }),
            (
                "device_flow_record".into(),
                serde_json::json!({ "udid": "U-1", "action": "stop" })
            )
        );
        assert_eq!(
            build(DeviceCommand::SetLocation {
                udid: udid(),
                location: Some((41.5, 2.0))
            }),
            (
                "device_set_location".into(),
                serde_json::json!({ "udid": "U-1", "latitude": 41.5, "longitude": 2.0 })
            )
        );
        assert_eq!(
            build(DeviceCommand::SetLocation {
                udid: udid(),
                location: None
            })
            .1,
            serde_json::json!({ "udid": "U-1", "clear": true })
        );
        assert_eq!(
            build(DeviceCommand::Logs {
                udid: udid(),
                since_seconds: 60,
                bundle_id: None,
                level: "default".into(),
                include_apple: false,
                query: None,
                limit: 200
            })
            .1,
            serde_json::json!({ "udid": "U-1", "since_seconds": 60, "level": "default", "include_apple": false, "limit": 200 })
        );
        assert_eq!(
            build(DeviceCommand::Clipboard {
                udid: udid(),
                text: None
            })
            .1,
            serde_json::json!({ "udid": "U-1" })
        );
        assert_eq!(
            build(DeviceCommand::Button {
                udid: udid(),
                name: "home".into(),
                include_screenshot: false,
                diff: false
            })
            .1,
            serde_json::json!({ "udid": "U-1", "name": "home", "include_screenshot": false, "diff": false })
        );
        assert_eq!(
            build(DeviceCommand::Record {
                udid: udid(),
                action: "stop".into()
            })
            .1,
            serde_json::json!({ "udid": "U-1", "action": "stop" })
        );
        assert_eq!(
            read_timeout(&Command::Device(DeviceCommand::Install {
                udid: udid(),
                app_path: "/a.app".into()
            })),
            DEVICE_OPEN_READ_TIMEOUT
        );
        assert_eq!(
            read_timeout(&Command::Device(DeviceCommand::Open { udid: udid() })),
            DEVICE_OPEN_READ_TIMEOUT
        );
        assert_eq!(
            read_timeout(&Command::Device(DeviceCommand::List)),
            COMPUTER_READ_TIMEOUT
        );
    }

    #[test]
    fn vm_commands_serialize_as_params_only_requests() {
        let run = build_request(
            &Command::VmRun {
                command: "open x.app".into(),
                timeout_seconds: None,
                vm: None,
            },
            Some("acp-1".into()),
            Some("/wt".into()),
        );
        assert_eq!(run.command, "vm_run");
        assert_eq!(
            run.params,
            Some(serde_json::json!({ "command": "open x.app" }))
        );
        let bounded = build_request(
            &Command::VmRun {
                command: "make".into(),
                timeout_seconds: Some(5),
                vm: Some(VmGuest::Linux),
            },
            None,
            Some("/wt".into()),
        );
        assert_eq!(
            bounded.params,
            Some(serde_json::json!({ "command": "make", "timeout_seconds": 5, "vm": "linux" }))
        );
        let status = build_request(&Command::VmStatus { vm: None }, Some("acp-1".into()), None);
        assert_eq!(status.command, "vm_status");
        assert_eq!(status.params, Some(serde_json::json!({})));
        let named = build_request(
            &Command::VmStatus {
                vm: Some(VmGuest::Macos),
            },
            None,
            None,
        );
        assert_eq!(named.params, Some(serde_json::json!({ "vm": "macos" })));
        let computer = build_request(
            &Command::Computer(
                ComputerCommand::Cancel {
                    call_id: "42-1".into(),
                },
                Some(VmGuest::Macos),
            ),
            None,
            None,
        );
        assert_eq!(
            computer.params,
            Some(serde_json::json!({ "call_id": "42-1", "vm": "macos" }))
        );
    }

    #[test]
    fn computer_commands_serialize_as_versioned_params_only_requests() {
        let shot = build_request(
            &Command::Computer(
                ComputerCommand::Screenshot {
                    window_id: 7,
                    call_id: None,
                },
                None,
            ),
            Some("s1".into()),
            None,
        );
        assert_eq!(shot.command, "computer_screenshot");
        assert_eq!(shot.params, Some(serde_json::json!({ "window_id": 7 })));
        assert!(shot.subcommand.is_none());
        assert!(shot.target.is_none());

        let inspect = build_request(
            &Command::Computer(
                ComputerCommand::Inspect {
                    window_id: 7,
                    query: Some("Save".into()),
                    limit: 300,
                    max_depth: 12,
                    call_id: Some("42-1".into()),
                },
                None,
            ),
            None,
            None,
        );
        assert_eq!(inspect.command, "computer_inspect");
        assert_eq!(
            inspect.params,
            Some(serde_json::json!({
                "window_id": 7, "query": "Save", "limit": 300, "max_depth": 12, "call_id": "42-1"
            }))
        );

        let click = build_request(
            &Command::Computer(
                ComputerCommand::Click {
                    window_id: 7,
                    target: ComputerTarget::Ref("e12".into()),
                    button: "right".into(),
                    count: 2,
                    direct: true,
                    post: ComputerPost {
                        limit: 50,
                        query: Some("Save".into()),
                        max_depth: Some(20),
                        include_screenshot: true,
                    },
                    call_id: Some("42-2".into()),
                },
                None,
            ),
            None,
            None,
        );
        assert_eq!(click.command, "computer_click");
        assert_eq!(
            click.params,
            Some(serde_json::json!({
                "window_id": 7, "ref": "e12", "button": "right", "count": 2,
                "delivery": "direct", "limit": 50, "query": "Save", "max_depth": 20,
                "include_screenshot": true, "call_id": "42-2"
            }))
        );

        let drag = build_request(
            &Command::Computer(
                ComputerCommand::Drag {
                    window_id: 7,
                    from: ComputerTarget::Point { x: 10.5, y: 20.0 },
                    to_window_id: Some(9),
                    to: ComputerTarget::Ref("e3".into()),
                    modifiers: vec!["option".into(), "command".into()],
                    direct: true,
                    post: ComputerPost::default(),
                    call_id: None,
                },
                None,
            ),
            None,
            None,
        );
        assert_eq!(drag.command, "computer_drag");
        assert_eq!(
            drag.params,
            Some(
                serde_json::json!({ "window_id": 7, "x": 10.5, "y": 20.0, "to_window_id": 9, "to_ref": "e3", "modifiers": ["option", "command"], "delivery": "direct" })
            )
        );

        let wait = build_request(
            &Command::Computer(
                ComputerCommand::Wait {
                    window_id: 7,
                    query: "Done".into(),
                    disappear: true,
                    timeout_ms: 5000,
                    limit: 100,
                    call_id: None,
                },
                None,
            ),
            None,
            None,
        );
        assert_eq!(wait.command, "computer_wait");
        assert_eq!(
            wait.params,
            Some(serde_json::json!({ "window_id": 7, "query": "Done", "condition": "disappear" }))
        );

        let open_app = build_request(
            &Command::Computer(
                ComputerCommand::OpenApp {
                    name: None,
                    bundle_id: Some("com.apple.TextEdit".into()),
                    call_id: None,
                },
                None,
            ),
            None,
            None,
        );
        assert_eq!(open_app.command, "computer_open_app");
        assert_eq!(
            open_app.params,
            Some(serde_json::json!({ "bundle_id": "com.apple.TextEdit" }))
        );

        let batch = |include_screenshot| ComputerCommand::Steps {
            window_id: 7,
            steps: vec![
                ComputerStep::Click {
                    target: ComputerStepTarget::Ref("e12".into()),
                    button: "left".into(),
                    count: 1,
                    direct: false,
                },
                ComputerStep::Click {
                    target: ComputerStepTarget::Point { x: 10.5, y: 20.0 },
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
                    disappear: false,
                    timeout_ms: 5000,
                },
                ComputerStep::Menu {
                    path: vec!["File".into(), "Save".into()],
                },
            ],
            include_screenshot,
            call_id: Some("42-3".into()),
        };
        assert!(batch(true).includes_screenshot());
        assert!(!batch(false).includes_screenshot());
        let steps = build_request(&Command::Computer(batch(true), None), None, None);
        assert_eq!(steps.command, "computer_steps");
        assert_eq!(
            steps.params,
            Some(serde_json::json!({
                "window_id": 7, "include_screenshot": true, "call_id": "42-3",
                "steps": [
                    { "action": "click", "ref": "e12" },
                    { "action": "click", "x": 10.5, "y": 20.0, "button": "right", "count": 2, "delivery": "direct" },
                    { "action": "type", "text": "a", "find": "Name", "mode": "replace" },
                    { "action": "key", "keys": "return" },
                    { "action": "scroll", "find": "List", "dy": 3 },
                    { "action": "wait", "query": "Done" },
                    { "action": "menu", "path": ["File", "Save"] }
                ]
            }))
        );

        let press = ComputerCommand::Menu {
            window_id: 7,
            path: Some(vec!["File".into(), "Export as PDF\u{2026}".into()]),
            list: None,
            post: ComputerPost {
                include_screenshot: true,
                ..ComputerPost::default()
            },
            call_id: Some("42-4".into()),
        };
        assert!(press.includes_screenshot());
        let press = build_request(&Command::Computer(press, None), None, None);
        assert_eq!(press.command, "computer_menu");
        assert_eq!(
            press.params,
            Some(serde_json::json!({
                "window_id": 7, "path": ["File", "Export as PDF\u{2026}"],
                "include_screenshot": true, "call_id": "42-4"
            }))
        );

        let list = build_request(
            &Command::Computer(
                ComputerCommand::Menu {
                    window_id: 7,
                    path: None,
                    list: Some(vec![]),
                    post: ComputerPost::default(),
                    call_id: None,
                },
                None,
            ),
            None,
            None,
        );
        assert_eq!(
            list.params,
            Some(serde_json::json!({ "window_id": 7, "list": [] }))
        );

        let cancel = build_request(
            &Command::Computer(
                ComputerCommand::Cancel {
                    call_id: "42-1".into(),
                },
                None,
            ),
            None,
            None,
        );
        assert_eq!(cancel.command, "computer_cancel");
        assert_eq!(
            cancel.params,
            Some(serde_json::json!({ "call_id": "42-1" }))
        );
    }

    #[test]
    fn preview_commands_serialize_as_versioned_params_only_requests() {
        let open = build_request(
            &Command::Preview(PreviewCommand::Open {
                url: Some("http://127.0.0.1:5173".into()),
                script_key: None,
            }),
            Some("s1".into()),
            None,
        );
        assert_eq!(open.command, "preview_open");
        assert_eq!(open.session_id.as_deref(), Some("s1"));
        assert_eq!(
            open.params,
            Some(serde_json::json!({ "url": "http://127.0.0.1:5173" }))
        );
        assert!(open.subcommand.is_none());
        assert!(open.target.is_none());

        let inspect = build_request(
            &Command::Preview(PreviewCommand::Inspect {
                preview_id: "p1".into(),
                selector: Some("button.primary".into()),
                limit: 25,
            }),
            None,
            Some("/repo".into()),
        );
        assert_eq!(inspect.command, "preview_inspect");
        assert_eq!(inspect.cwd.as_deref(), Some("/repo"));
        assert_eq!(
            inspect.params,
            Some(serde_json::json!({
                "preview_id": "p1",
                "selector": "button.primary",
                "limit": 25
            }))
        );

        let capture = build_request(
            &Command::Preview(PreviewCommand::Capture {
                preview_id: "p1".into(),
                target: PreviewCaptureTarget::Region {
                    x: 1.0,
                    y: 2.0,
                    width: 300.0,
                    height: 200.0,
                },
            }),
            None,
            None,
        );
        assert_eq!(capture.command, "preview_capture");
        assert_eq!(
            capture.params,
            Some(serde_json::json!({
                "preview_id": "p1",
                "region": { "x": 1.0, "y": 2.0, "width": 300.0, "height": 200.0 }
            }))
        );
    }

    #[test]
    fn preview_wait_type_scroll_and_console_defaults_serialize() {
        let wait = build_request(
            &Command::Preview(PreviewCommand::Wait {
                preview_id: "p1".into(),
                condition: PreviewWaitCondition::Loaded,
                selector: None,
                timeout_ms: 5_000,
            }),
            None,
            None,
        );
        assert_eq!(
            wait.params,
            Some(serde_json::json!({
                "preview_id": "p1",
                "condition": "loaded",
                "timeout_ms": 5000
            }))
        );

        let typed = build_request(
            &Command::Preview(PreviewCommand::Type {
                preview_id: "p1".into(),
                element_id: "e1".into(),
                text: "hello".into(),
                append: false,
            }),
            None,
            None,
        );
        assert_eq!(
            typed.params,
            Some(serde_json::json!({
                "preview_id": "p1",
                "element_id": "e1",
                "text": "hello",
                "append": false
            }))
        );

        let console = build_request(
            &Command::Preview(PreviewCommand::Console {
                preview_id: "p1".into(),
                clear: true,
            }),
            None,
            None,
        );
        assert_eq!(
            console.params,
            Some(serde_json::json!({ "preview_id": "p1", "clear": true }))
        );
    }

    #[test]
    fn discovers_only_live_pid_sockets() {
        let root = std::env::temp_dir().join(format!("alas-cli-disc-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();

        // A second live process we actually own, to exercise multi-entry sort
        // order (string-sorted paths, not numeric pid order).
        let mut child = std::process::Command::new("sleep")
            .arg("5")
            .spawn()
            .unwrap();

        // Live: our own pid and the spawned child. Dead: pid 999999999 (out of
        // range, guaranteed absent). Junk: non-`pid-` entry and a non-numeric
        // pid suffix, both ignored.
        let live_a = root.join(format!("pid-{}", std::process::id()));
        let live_b = root.join(format!("pid-{}", child.id()));
        let dead = root.join("pid-999999999");
        let junk = root.join("sock-abc"); // symlink-style entry, ignored by prefix
        let non_numeric = root.join("pid-abc"); // unparsable pid, skipped
        std::fs::write(&live_a, b"").unwrap();
        std::fs::write(&live_b, b"").unwrap();
        std::fs::write(&dead, b"").unwrap();
        std::fs::write(&junk, b"").unwrap();
        std::fs::write(&non_numeric, b"").unwrap();

        let found = discover_live_sockets_in(&root);
        let mut expected = vec![live_a, live_b];
        expected.sort();
        assert_eq!(found, expected);

        let _ = child.kill();
        let _ = child.wait();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn discover_live_sockets_in_skips_non_positive_pids() {
        let root =
            std::env::temp_dir().join(format!("alas-cli-disc-pidguard-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();

        let live = root.join(format!("pid-{}", std::process::id()));
        let zero = root.join("pid-0");
        let negative = root.join("pid--5");
        std::fs::write(&live, b"").unwrap();
        std::fs::write(&zero, b"").unwrap();
        std::fs::write(&negative, b"").unwrap();

        let found = discover_live_sockets_in(&root);
        assert_eq!(found, vec![live]);

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn discover_live_sockets_in_rejects_dir_with_group_or_other_bits() {
        let root = std::env::temp_dir().join(format!("alas-cli-disc-perm-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o755)).unwrap();
        let live = root.join(format!("pid-{}", std::process::id()));
        std::fs::write(&live, b"").unwrap();

        let found = discover_live_sockets_in(&root);
        assert!(
            found.is_empty(),
            "a dir with group/other permission bits must not be trusted"
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn send_times_out_instead_of_hanging_forever() {
        // A stub server that accepts the connection but never replies,
        // modeling a wedged app. `send_with_timeout` must give up instead of
        // blocking the caller forever.
        let path = std::env::temp_dir().join(format!(
            "alas-cli-timeout-{}-{}.sock",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_file(&path);
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let handle = std::thread::spawn(move || {
            let (_stream, _) = listener.accept().unwrap();
            // Hold the connection open without ever writing a reply.
            std::thread::sleep(std::time::Duration::from_secs(2));
        });

        let req = Request::new("resolve");
        let started = std::time::Instant::now();
        let result = send_with_timeout(&path, &req, Duration::from_millis(200));
        assert!(matches!(result, Err(TransportError::Io)));
        assert!(
            started.elapsed() < std::time::Duration::from_secs(1),
            "send_with_timeout should give up around the configured timeout, not hang"
        );

        let _ = handle.join();
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn send_rejects_response_over_twelve_mib() {
        let path = std::env::temp_dir().join(format!(
            "alas-cli-large-{}-{}.sock",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_file(&path);
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let handle = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = stream.read(&mut buf).unwrap();
            let oversized = vec![b' '; MAX_RESPONSE_BYTES + 1];
            stream.write_all(&oversized).unwrap();
        });

        let req = Request::new("preview_capture");
        let result = send_with_timeout(&path, &req, Duration::from_secs(2));
        assert!(matches!(result, Err(TransportError::ResponseTooLarge)));

        let _ = handle.join();
        let _ = std::fs::remove_file(&path);
    }
}
