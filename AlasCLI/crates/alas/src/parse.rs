use alas_client::Command;

/// Program invocation name → whether we're the `ao` alias.
pub fn is_ao(argv0: &str) -> bool {
    std::path::Path::new(argv0)
        .file_name()
        .map(|n| n == "ao")
        .unwrap_or(false)
}

/// Usage text for the whole tool (stderr on top-level misuse).
pub const USAGE_ALL: &str = "\
usage: alas open <path> [path...]
usage: alas open <path> --line <n> [--end-line <n>]
usage: alas notify <body> [--title <title>] [--level <info|attention>]
usage: alas wt list
usage: alas wt switch <name-or-branch>
usage: alas wt new <branch> [--base <ref>]
usage: alas wt delete <name-or-branch> [--force] [--keep-branch]
usage: alas workspace list
usage: alas workspace show <checkout-uuid>
usage: alas workspace switch <checkout-uuid>
usage: alas workspace focus <checkout-uuid> --member <member-uuid>
usage: alas preview <list|open|navigate|reload|back|forward|inspect|capture|console|click|type|scroll|resize|wait|cancel> ...
usage: alas computer <apps|screenshot|inspect|click|type|key|scroll|drag|open-app|wait> ... [--vm macos|linux]
usage: alas vm run <command> [--timeout-seconds <1...600>] [--vm macos|linux]
usage: alas vm status [--vm macos|linux]
usage: alas agent list [--worktree <name-or-branch>] [--peer <name-or-server-id>]
usage: alas session list
usage: alas session new --prompt <text> [--agent <id>] [--model <id>] [--reasoning <value>] [--role <name>] [--worktree <name-or-branch> | --new-worktree <branch> [--base <ref>]] [--peer <name-or-server-id> [--project <id-or-name>]]
usage: alas session send <session-id> <prompt>
usage: alas session report [--failed] <result>
usage: alas session read <session-id> [--offset <n>] [--limit <1...100>] [--max-chars <1...100000>]
usage: alas session search <query> [--limit <1...100>]
usage: alas session wait <session-id> [session-id...] [--timeout-ms <1...20000>]
usage: alas session interrupt <session-id>
usage: alas review [target] [--worktree <name-or-path>]
usage: alas review -- <target> [--worktree <name-or-path>]  (escapes a target named like a review subcommand)
usage: alas review comments [--state <active|resolved|dismissed|all>] [--session <id>]
usage: alas review reply <comment-id> <body>
usage: alas review resolve <comment-id> [--reply <body>] [--reopen]
usage: alas review comment <path> <line> <body> [--end-line <n>] [--side <old|new>] [--session <id>]
usage: alas review finish [--session <id>] [--verdict <approve|request-changes|comment>] [--summary <body>]
usage: alas pr create --title <title> --body <body> [--draft] [--base <ref>]
usage: alas pr status
usage: alas stack ship
usage: alas visual show --title <title> (--html <html> | --html-file <path>) [--presentation embedded|card] [--question <prompt> --option <id>=<label>... [--multiple]]
usage: alas artifact publish <path> [--title <text>] [--note <text>]
usage: alas tool list | alas tool schema <name> | alas tool call <name> [<json-arguments> | -]  (every built-in MCP tool, devices included)
usage: alas skill guide [topic] | alas skill install|remove|status [--dir <skills-dir>]...  (agent skills that teach the CLI)";

/// Parse arguments (excluding argv0) into a Command. `base` is the directory
/// `open` paths resolve against. On misuse, returns the usage string to print.
pub fn parse(args: &[String], base: &std::path::Path) -> Result<Command, String> {
    let mut it = args.iter();
    match it.next().map(String::as_str) {
        Some("open") => {
            let rest: Vec<&str> = it.map(String::as_str).collect();
            parse_open(&rest, base)
        }
        Some("notify") => parse_notify(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("wt") => parse_wt(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("workspace") => parse_workspace(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("preview") => parse_preview(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("computer") => parse_computer(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("vm") => parse_vm(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("agent") => parse_agent(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("session") => parse_session(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("pr") => parse_pr(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("stack") => parse_stack(&it.map(|s| s.as_str()).collect::<Vec<_>>()),
        Some("visual") => {
            let rest: Vec<&str> = it.map(String::as_str).collect();
            parse_visual(&rest, base)
        }
        Some("artifact") => {
            let rest: Vec<&str> = it.map(String::as_str).collect();
            parse_artifact(&rest, base)
        }
        Some("review") => {
            let rest: Vec<&str> = it.map(String::as_str).collect();
            parse_review(&rest, base)
        }
        _ => Err(USAGE_ALL.into()),
    }
}

/// `alas computer … [--vm macos|linux]`: `--vm` names the VM in a worktree
/// with a macOS and a Linux VM. It goes right after the action or at the very
/// end, so a literal `--vm` typed as text stays text.
fn parse_computer(args: &[&str]) -> Result<Command, String> {
    const VM_USAGE: &str = "--vm must be macos or linux, given once";
    let mut rest = args.to_vec();
    let mut vm = None;
    let mut take = |rest: &mut Vec<&str>, at: usize| -> Result<(), String> {
        if vm.is_some() {
            return Err(VM_USAGE.into());
        }
        vm = Some(alas_client::VmGuest::from_name(rest[at + 1]).ok_or(VM_USAGE)?);
        rest.drain(at..at + 2);
        Ok(())
    };
    if rest.len() >= 3 && rest[1] == "--vm" {
        take(&mut rest, 1)?;
    }
    if rest.len() >= 3 && rest[rest.len() - 2] == "--vm" {
        let at = rest.len() - 2;
        take(&mut rest, at)?;
    }
    match parse_computer_command(&rest)? {
        Command::Computer(command, None) => Ok(Command::Computer(command, vm)),
        other => Ok(other),
    }
}

fn parse_computer_command(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas computer apps | screenshot <window-id> | inspect <window-id> [--query <text>] [--limit <1...3000>] [--max-depth <1...32>] [--vm macos|linux]";
    let window_id = |value: &str| {
        value
            .parse::<u32>()
            .map_err(|_| "window-id must be a non-negative integer".to_string())
    };
    match args.first().copied() {
        Some("apps") if args.len() == 1 => Ok(Command::Computer(
            alas_client::ComputerCommand::Apps { call_id: None },
            None,
        )),
        Some("screenshot") if args.len() == 2 => Ok(Command::Computer(
            alas_client::ComputerCommand::Screenshot {
                window_id: window_id(args[1])?,
                call_id: None,
            },
            None,
        )),
        Some("inspect") if args.len() >= 2 => {
            let window_id = window_id(args[1])?;
            let rest = &args[2..];
            let mut query = None;
            let mut limit = 300;
            let mut max_depth = None;
            let (mut seen_limit, mut seen_depth) = (false, false);
            let mut i = 0;
            while i < rest.len() {
                match rest[i] {
                    "--query" => {
                        if query.is_some() {
                            return Err(USAGE.into());
                        }
                        i += 1;
                        query = Some(limited_non_empty(
                            flag_value(rest, i).ok_or(USAGE)?,
                            "query",
                            256,
                        )?);
                    }
                    "--limit" if !seen_limit => {
                        seen_limit = true;
                        i += 1;
                        limit = bounded_u64(flag_value(rest, i).ok_or(USAGE)?, 1, 3000, USAGE)?;
                    }
                    "--max-depth" if !seen_depth => {
                        seen_depth = true;
                        i += 1;
                        max_depth = Some(bounded_u64(
                            flag_value(rest, i).ok_or(USAGE)?,
                            1,
                            32,
                            USAGE,
                        )?);
                    }
                    _ => return Err(USAGE.into()),
                }
                i += 1;
            }
            // A query searches as deep as a read may go, as on input actions.
            let max_depth = max_depth.unwrap_or(if query.is_some() { 32 } else { 12 });
            Ok(Command::Computer(
                alas_client::ComputerCommand::Inspect {
                    window_id,
                    query,
                    limit,
                    max_depth,
                    call_id: None,
                },
                None,
            ))
        }
        Some(action @ ("click" | "type" | "key" | "scroll" | "drag" | "wait"))
            if args.len() >= 2 =>
        {
            parse_computer_action(action, window_id(args[1])?, &args[2..])
        }
        Some("open-app") => {
            let (mut name, mut bundle_id) = (None, None);
            let rest = &args[1..];
            let mut i = 0;
            while i < rest.len() {
                let slot = match rest[i] {
                    "--name" if name.is_none() => &mut name,
                    "--bundle-id" if bundle_id.is_none() => &mut bundle_id,
                    _ => return Err(OPEN_APP_USAGE.into()),
                };
                i += 1;
                *slot = Some(limited_raw(
                    rest.get(i).copied().ok_or(OPEN_APP_USAGE)?,
                    256,
                )?);
                i += 1;
            }
            if name.is_some() == bundle_id.is_some() {
                return Err(OPEN_APP_USAGE.into());
            }
            Ok(Command::Computer(
                alas_client::ComputerCommand::OpenApp {
                    name,
                    bundle_id,
                    call_id: None,
                },
                None,
            ))
        }
        _ => Err(USAGE.into()),
    }
}

const OPEN_APP_USAGE: &str = "usage: alas computer open-app (--name <name> | --bundle-id <id>)";

/// A non-blank value of at most `max_bytes`, kept untrimmed.
fn limited_raw(value: &str, max_bytes: usize) -> Result<String, String> {
    if value.trim().is_empty() || value.len() > max_bytes {
        Err(format!(
            "value must be non-blank and at most {max_bytes} bytes"
        ))
    } else {
        Ok(value.to_string())
    }
}

/// `click`, `type`, `key`, `scroll`, `drag` and `wait`: `rest` follows the window id.
fn parse_computer_action(action: &str, window_id: u32, rest: &[&str]) -> Result<Command, String> {
    // Every action but `wait` reads the window afterwards and prints its elements
    // or what changed among them. `--query`, `--limit` and `--max-depth` shape
    // that read, and `--include-screenshot` adds an image.
    let usage = match action {
        "click" => {
            "usage: alas computer click <window-id> (--ref <eN> | --x <px> --y <px>) [--button left|right] [--count 1|2] [--direct] [--query <text>] [--limit <1...3000>] [--max-depth <1...32>] [--include-screenshot]"
        }
        "type" => {
            "usage: alas computer type <window-id> <text> [--ref <eN>] [--replace] [--direct] [--query <text>] [--limit <1...3000>] [--max-depth <1...32>] [--include-screenshot]"
        }
        "key" => "usage: alas computer key <window-id> <keys> [--direct] [--query <text>] [--limit <1...3000>] [--max-depth <1...32>] [--include-screenshot]",
        "scroll" => {
            "usage: alas computer scroll <window-id> (--ref <eN> | --x <px> --y <px>) [--dx <-100...100>] [--dy <-100...100>] [--direct] [--query <text>] [--limit <1...3000>] [--max-depth <1...32>] [--include-screenshot]"
        }
        "drag" => {
            "usage: alas computer drag <window-id> (--ref <eN> | --x <px> --y <px>) [--to-window-id <window-id>] (--to-ref <eN> | --to-x <px> --to-y <px>) [--modifiers <command,option,control,shift>] [--direct] [--query <text>] [--limit <1...3000>] [--max-depth <1...32>] [--include-screenshot]"
        }
        _ => {
            "usage: alas computer wait <window-id> <query> [--disappear] [--timeout-ms <100...20000>] [--limit <1...3000>]"
        }
    };
    // `type`, `key` and `wait` take one positional value right after the window id.
    let (positional, flags) = match action {
        "type" | "key" | "wait" => match rest.split_first() {
            Some((value, flags)) => (Some(*value), flags),
            None => return Err(usage.into()),
        },
        _ => (None, rest),
    };
    const POST_FLAGS: [&str; 5] = ["--direct", "--query", "--limit", "--max-depth", "--include-screenshot"];
    let action_flags: &[&str] = match action {
        "click" => &["--ref", "--x", "--y", "--button", "--count"],
        "type" => &["--ref", "--replace"],
        "key" => &[],
        "scroll" => &["--ref", "--x", "--y", "--dx", "--dy"],
        "drag" => &[
            "--ref",
            "--x",
            "--y",
            "--to-window-id",
            "--to-ref",
            "--to-x",
            "--to-y",
            "--modifiers",
        ],
        _ => &["--disappear", "--timeout-ms", "--limit"],
    };
    let allowed = |flag: &str| {
        action_flags.contains(&flag) || (action != "wait" && POST_FLAGS.contains(&flag))
    };
    const BOOLEAN_FLAGS: [&str; 4] = ["--direct", "--replace", "--disappear", "--include-screenshot"];
    let mut values: std::collections::HashMap<&str, &str> = std::collections::HashMap::new();
    let mut i = 0;
    while i < flags.len() {
        let flag = flags[i];
        if !allowed(flag) || values.contains_key(flag) {
            return Err(usage.into());
        }
        if BOOLEAN_FLAGS.contains(&flag) {
            values.insert(flag, "");
        } else {
            i += 1;
            values.insert(flag, flag_value(flags, i).ok_or(usage)?);
        }
        i += 1;
    }
    let flag = |name: &str| values.get(name).copied();
    let target = |ref_flag: &str, x_flag: &str, y_flag: &str| {
        let coordinate = |name: &str| {
            flag(name)
                .map(|value| {
                    value
                        .parse::<f64>()
                        .ok()
                        .filter(|value| value.is_finite() && (0.0..=100_000.0).contains(value))
                        .ok_or_else(|| usage.to_string())
                })
                .transpose()
        };
        let element = flag(ref_flag)
            .map(|value| valid_computer_ref(value).ok_or_else(|| usage.to_string()))
            .transpose()?;
        match (element, coordinate(x_flag)?, coordinate(y_flag)?) {
            (Some(element), None, None) => Ok(alas_client::ComputerTarget::Ref(element)),
            (None, Some(x), Some(y)) => Ok(alas_client::ComputerTarget::Point { x, y }),
            _ => Err(usage.to_string()),
        }
    };
    let direct = flag("--direct").is_some();
    let limit = flag("--limit")
        .map(|value| bounded_u64(value, 1, 3000, usage))
        .transpose()?
        .unwrap_or(100);
    let post = alas_client::ComputerPost {
        limit,
        query: flag("--query").map(|value| limited_raw(value, 256)).transpose()?,
        max_depth: flag("--max-depth")
            .map(|value| bounded_u64(value, 1, 32, usage))
            .transpose()?,
        include_screenshot: flag("--include-screenshot").is_some(),
    };
    use alas_client::ComputerCommand as C;
    let command = match action {
        "click" => C::Click {
            window_id,
            target: target("--ref", "--x", "--y")?,
            button: match flag("--button") {
                None | Some("left") => "left".into(),
                Some("right") => "right".into(),
                Some(_) => return Err(usage.into()),
            },
            count: flag("--count")
                .map(|value| bounded_u64(value, 1, 2, usage))
                .transpose()?
                .unwrap_or(1),
            direct,
            post,
            call_id: None,
        },
        "type" => {
            let text = positional.unwrap_or_default();
            if !(1..=10000).contains(&text.chars().count()) || text.len() > 40000 {
                return Err(usage.into());
            }
            let element = flag("--ref")
                .map(|value| valid_computer_ref(value).ok_or_else(|| usage.to_string()))
                .transpose()?;
            let replace = flag("--replace").is_some();
            if replace && element.is_none() {
                return Err(usage.into());
            }
            C::Type {
                window_id,
                text: text.to_string(),
                element,
                replace,
                direct,
                post,
                call_id: None,
            }
        }
        "key" => {
            let keys = positional.unwrap_or_default();
            if keys.trim().is_empty() || keys.len() > 64 {
                return Err(usage.into());
            }
            C::Key {
                window_id,
                keys: keys.to_string(),
                direct,
                post,
                call_id: None,
            }
        }
        "scroll" => {
            let lines = |name: &str| {
                flag(name)
                    .map(|value| {
                        value
                            .parse::<i64>()
                            .ok()
                            .filter(|value| (-100..=100).contains(value))
                            .ok_or_else(|| usage.to_string())
                    })
                    .transpose()
                    .map(|value| value.unwrap_or(0))
            };
            let (dx, dy) = (lines("--dx")?, lines("--dy")?);
            if dx == 0 && dy == 0 {
                return Err(usage.into());
            }
            C::Scroll {
                window_id,
                target: target("--ref", "--x", "--y")?,
                dx,
                dy,
                direct,
                post,
                call_id: None,
            }
        }
        "drag" => C::Drag {
            window_id,
            from: target("--ref", "--x", "--y")?,
            to_window_id: flag("--to-window-id")
                .map(|value| value.parse::<u32>().map_err(|_| usage.to_string()))
                .transpose()?,
            to: target("--to-ref", "--to-x", "--to-y")?,
            modifiers: match flag("--modifiers") {
                None => Vec::new(),
                Some(list) => alas_client::computer_drag_modifiers(list.split(',')).ok_or(usage)?,
            },
            direct,
            post,
            call_id: None,
        },
        _ => C::Wait {
            window_id,
            query: limited_raw(positional.unwrap_or_default(), 256)?,
            disappear: flag("--disappear").is_some(),
            timeout_ms: flag("--timeout-ms")
                .map(|value| bounded_u64(value, 100, 20000, usage))
                .transpose()?
                .unwrap_or(5000),
            limit,
            call_id: None,
        },
    };
    Ok(Command::Computer(command, None))
}

/// An `eN` ref: `^e[1-9][0-9]{0,4}$`.
fn valid_computer_ref(value: &str) -> Option<String> {
    let digits = value.strip_prefix('e')?;
    ((1..=5).contains(&digits.len())
        && digits.bytes().all(|byte| byte.is_ascii_digit())
        && !digits.starts_with('0'))
    .then(|| value.to_string())
}

fn parse_preview(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas preview <list|open|navigate|reload|back|forward|inspect|capture|console|click|type|scroll|resize|wait|cancel> ...";
    match args.first().copied() {
        Some("list") if args.len() == 1 => Ok(Command::Preview(alas_client::PreviewCommand::List)),
        Some("open") => parse_preview_open(&args[1..]),
        Some("navigate") if args.len() == 3 => {
            Ok(Command::Preview(alas_client::PreviewCommand::Navigate {
                preview_id: non_empty(args[1], "preview_id")?,
                url: limited_non_empty(args[2], "url", 8192)?,
            }))
        }
        Some("reload") if args.len() == 2 => Ok(preview_id_command(args[1], |preview_id| {
            alas_client::PreviewCommand::Reload { preview_id }
        })?),
        Some("back") if args.len() == 2 => Ok(preview_id_command(args[1], |preview_id| {
            alas_client::PreviewCommand::Back { preview_id }
        })?),
        Some("forward") if args.len() == 2 => Ok(preview_id_command(args[1], |preview_id| {
            alas_client::PreviewCommand::Forward { preview_id }
        })?),
        Some("inspect") => parse_preview_inspect(&args[1..]),
        Some("capture") => parse_preview_capture(&args[1..]),
        Some("console") => parse_preview_console(&args[1..]),
        Some("click") if args.len() == 3 => {
            Ok(Command::Preview(alas_client::PreviewCommand::Click {
                preview_id: non_empty(args[1], "preview_id")?,
                element_id: non_empty(args[2], "element_id")?,
            }))
        }
        Some("type") => parse_preview_type(&args[1..]),
        Some("scroll") if args.len() == 4 => {
            Ok(Command::Preview(alas_client::PreviewCommand::Scroll {
                preview_id: non_empty(args[1], "preview_id")?,
                x: bounded_scroll(args[2])?,
                y: bounded_scroll(args[3])?,
            }))
        }
        Some("resize") => parse_preview_resize(&args[1..]),
        Some("wait") => parse_preview_wait(&args[1..]),
        Some("cancel") if args.len() == 2 => Ok(preview_id_command(args[1], |preview_id| {
            alas_client::PreviewCommand::Cancel { preview_id }
        })?),
        _ => Err(USAGE.into()),
    }
}

fn preview_id_command(
    preview_id: &str,
    build: impl FnOnce(String) -> alas_client::PreviewCommand,
) -> Result<Command, String> {
    Ok(Command::Preview(build(non_empty(
        preview_id,
        "preview_id",
    )?)))
}

fn parse_preview_open(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas preview open [--url <url> | --script-key <key>]";
    let mut url = None;
    let mut script_key = None;
    let mut i = 0;
    while i < args.len() {
        match args[i] {
            "--url" => {
                if url.is_some() {
                    return Err(USAGE.into());
                }
                i += 1;
                url = Some(limited_non_empty(
                    flag_value(args, i).ok_or(USAGE)?,
                    "url",
                    8192,
                )?);
            }
            "--script-key" => {
                if script_key.is_some() {
                    return Err(USAGE.into());
                }
                i += 1;
                script_key = Some(non_empty(flag_value(args, i).ok_or(USAGE)?, "script_key")?);
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    if url.is_some() && script_key.is_some() {
        return Err(USAGE.into());
    }
    Ok(Command::Preview(alas_client::PreviewCommand::Open {
        url,
        script_key,
    }))
}

fn parse_preview_inspect(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str =
        "usage: alas preview inspect <preview-id> [--selector <selector>] [--limit <1...100>]";
    let (preview_id, rest) = args.split_first().ok_or(USAGE)?;
    let mut selector = None;
    let mut limit = 50;
    let mut i = 0;
    while i < rest.len() {
        match rest[i] {
            "--selector" => {
                if selector.is_some() {
                    return Err(USAGE.into());
                }
                i += 1;
                selector = Some(non_empty(flag_value(rest, i).ok_or(USAGE)?, "selector")?);
            }
            "--limit" => {
                i += 1;
                limit = bounded_u64(flag_value(rest, i).ok_or(USAGE)?, 1, 100, USAGE)?;
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    Ok(Command::Preview(alas_client::PreviewCommand::Inspect {
        preview_id: non_empty(preview_id, "preview_id")?,
        selector,
        limit,
    }))
}

fn parse_preview_capture(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas preview capture <preview-id> [--element-id <id> | --region <x> <y> <width> <height>]";
    let (preview_id, rest) = args.split_first().ok_or(USAGE)?;
    let target = match rest {
        [] => alas_client::PreviewCaptureTarget::Viewport,
        ["--element-id", element_id] => alas_client::PreviewCaptureTarget::Element {
            element_id: non_empty(element_id, "element_id")?,
        },
        ["--region", x, y, width, height] => alas_client::PreviewCaptureTarget::Region {
            x: finite_f64(x, USAGE)?,
            y: finite_f64(y, USAGE)?,
            width: positive_f64(width, USAGE)?,
            height: positive_f64(height, USAGE)?,
        },
        _ => return Err(USAGE.into()),
    };
    Ok(Command::Preview(alas_client::PreviewCommand::Capture {
        preview_id: non_empty(preview_id, "preview_id")?,
        target,
    }))
}

fn parse_preview_console(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas preview console <preview-id> [--clear]";
    let (preview_id, rest) = args.split_first().ok_or(USAGE)?;
    let clear = match rest {
        [] => false,
        ["--clear"] => true,
        _ => return Err(USAGE.into()),
    };
    Ok(Command::Preview(alas_client::PreviewCommand::Console {
        preview_id: non_empty(preview_id, "preview_id")?,
        clear,
    }))
}

fn parse_preview_type(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas preview type <preview-id> <element-id> <text> [--append]";
    if args.len() != 3 && args.len() != 4 {
        return Err(USAGE.into());
    }
    let append = match args.get(3).copied() {
        None => false,
        Some("--append") => true,
        Some(_) => return Err(USAGE.into()),
    };
    let text = args[2].to_string();
    if text.chars().count() > 10_000 || text.len() > 40_000 {
        return Err(USAGE.into());
    }
    Ok(Command::Preview(alas_client::PreviewCommand::Type {
        preview_id: non_empty(args[0], "preview_id")?,
        element_id: non_empty(args[1], "element_id")?,
        text,
        append,
    }))
}

fn parse_preview_resize(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str =
        "usage: alas preview resize <preview-id> (<width> <height> | --fill), sizes 200 to 4096";
    let size = match args {
        [_, "--fill"] => None,
        [_, width, height] => {
            let dimension = |value: &str| {
                value
                    .parse::<u32>()
                    .ok()
                    .filter(|value| (200..=4096).contains(value))
                    .ok_or_else(|| USAGE.to_string())
            };
            Some((dimension(width)?, dimension(height)?))
        }
        _ => return Err(USAGE.into()),
    };
    Ok(Command::Preview(alas_client::PreviewCommand::Resize {
        preview_id: non_empty(args[0], "preview_id")?,
        size,
    }))
}

fn parse_preview_wait(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas preview wait <preview-id> <loaded|visible|hidden> [selector] [--timeout-ms <1...20000>]";
    if args.len() < 2 {
        return Err(USAGE.into());
    }
    let condition = match args[1] {
        "loaded" => alas_client::PreviewWaitCondition::Loaded,
        "visible" => alas_client::PreviewWaitCondition::Visible,
        "hidden" => alas_client::PreviewWaitCondition::Hidden,
        _ => return Err(USAGE.into()),
    };
    let mut selector = None;
    let mut timeout_ms = 5_000;
    let mut i = 2;
    while i < args.len() {
        match args[i] {
            "--timeout-ms" => {
                i += 1;
                timeout_ms = bounded_u64(flag_value(args, i).ok_or(USAGE)?, 1, 20_000, USAGE)?;
            }
            value if !value.starts_with("--") && selector.is_none() => {
                selector = Some(non_empty(value, "selector")?);
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    match condition {
        alas_client::PreviewWaitCondition::Loaded if selector.is_some() => return Err(USAGE.into()),
        alas_client::PreviewWaitCondition::Visible | alas_client::PreviewWaitCondition::Hidden
            if selector.is_none() =>
        {
            return Err(USAGE.into());
        }
        _ => {}
    }
    Ok(Command::Preview(alas_client::PreviewCommand::Wait {
        preview_id: non_empty(args[0], "preview_id")?,
        condition,
        selector,
        timeout_ms,
    }))
}

fn non_empty(value: &str, name: &str) -> Result<String, String> {
    limited_non_empty(value, name, 4096)
}

fn limited_non_empty(value: &str, name: &str, max_bytes: usize) -> Result<String, String> {
    let value = value.trim();
    if value.is_empty() || value.len() > max_bytes {
        Err(format!("{name} must be non-empty"))
    } else {
        Ok(value.to_string())
    }
}

fn bounded_u64(value: &str, min: u64, max: u64, usage: &str) -> Result<u64, String> {
    value
        .parse::<u64>()
        .ok()
        .filter(|value| *value >= min && *value <= max)
        .ok_or_else(|| usage.to_string())
}

fn bounded_scroll(value: &str) -> Result<f64, String> {
    value
        .parse::<f64>()
        .ok()
        .filter(|value| value.is_finite() && value.abs() <= 100_000.0)
        .ok_or_else(|| "usage: alas preview scroll <preview-id> <x> <y>".to_string())
}

fn finite_f64(value: &str, usage: &str) -> Result<f64, String> {
    value
        .parse::<f64>()
        .ok()
        .filter(|value| value.is_finite() && value.abs() <= 100_000.0)
        .ok_or_else(|| usage.to_string())
}

fn positive_f64(value: &str, usage: &str) -> Result<f64, String> {
    finite_f64(value, usage).and_then(|value| {
        if value > 0.0 && value.abs() <= 100_000.0 {
            Ok(value)
        } else {
            Err(usage.to_string())
        }
    })
}

fn parse_workspace(args: &[&str]) -> Result<Command, String> {
    match args.first().copied() {
        Some("list") if args.len() == 1 => Ok(Command::WorkspaceList),
        Some("show") if args.len() == 2 => Ok(Command::WorkspaceShow {
            checkout_id: validated_uuid(args[1])?,
        }),
        Some("switch") if args.len() == 2 => Ok(Command::WorkspaceSwitch {
            checkout_id: validated_uuid(args[1])?,
        }),
        Some("focus") if args.len() == 4 && args[2] == "--member" => Ok(Command::WorkspaceFocus {
            checkout_id: validated_uuid(args[1])?,
            member_id: validated_uuid(args[3])?,
        }),
        _ => Err(USAGE_ALL.into()),
    }
}

fn validated_uuid(value: &str) -> Result<String, String> {
    let bytes = value.as_bytes();
    let hyphens = [8, 13, 18, 23];
    let valid = bytes.len() == 36
        && bytes.iter().enumerate().all(|(index, byte)| {
            if hyphens.contains(&index) {
                *byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        });
    if valid {
        Ok(value.to_string())
    } else {
        Err("workspace commands require UUID targets".into())
    }
}

fn parse_agent(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str =
        "usage: alas agent list [--worktree <name-or-branch>] [--peer <name-or-server-id>]";
    if args.first() != Some(&"list") {
        return Err(USAGE.into());
    }
    let mut worktree = None;
    let mut peer = None;
    let mut i = 1;
    while i < args.len() {
        let value = match args[i] {
            "--worktree" => &mut worktree,
            "--peer" => &mut peer,
            _ => return Err(USAGE.into()),
        };
        if value.is_some() {
            return Err(USAGE.into());
        }
        i += 1;
        let Some(argument) = flag_value(args, i).filter(|argument| !argument.trim().is_empty())
        else {
            return Err(USAGE.into());
        };
        *value = Some(argument.to_string());
        i += 1;
    }
    Ok(Command::AgentList { worktree, peer })
}

fn parse_session(args: &[&str]) -> Result<Command, String> {
    match args.first().copied() {
        Some("list") if args.len() == 1 => Ok(Command::SessionList),
        Some("new") => parse_session_new(&args[1..]),
        Some("send") => {
            const USAGE: &str = "usage: alas session send <session-id> <prompt>";
            if args.len() != 3 || args[1].trim().is_empty() || args[2].trim().is_empty() {
                return Err(USAGE.into());
            }
            Ok(Command::SessionSend {
                session_id: args[1].to_string(),
                prompt: args[2].to_string(),
            })
        }
        Some("report") => {
            const USAGE: &str = "usage: alas session report [--failed] <result>";
            // `--failed` may come before or after the result.
            let rest: Vec<&str> = args[1..].iter().copied().filter(|arg| *arg != "--failed").collect();
            let failed = rest.len() < args.len() - 1;
            match rest.as_slice() {
                [result] if !result.trim().is_empty() && args.len() - 1 - rest.len() <= 1 => {
                    Ok(Command::SessionReport {
                        result: (*result).to_string(),
                        failed,
                    })
                }
                _ => Err(USAGE.into()),
            }
        }
        Some("read") => parse_session_read(&args[1..]),
        Some("search") => parse_session_search(&args[1..]),
        Some("wait") => parse_session_wait(&args[1..]),
        Some("interrupt") => {
            const USAGE: &str = "usage: alas session interrupt <session-id>";
            if args.len() != 2 {
                return Err(USAGE.into());
            }
            Ok(Command::SessionInterrupt {
                session_id: non_empty(args[1], "session-id").map_err(|_| USAGE)?,
            })
        }
        _ => Err(USAGE_ALL.into()),
    }
}

fn parse_session_read(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas session read <session-id> [--offset <n>] [--limit <1...100>] [--max-chars <1...100000>]";
    let session_id = match args.first() {
        Some(id) if !id.starts_with("--") => non_empty(id, "session-id").map_err(|_| USAGE)?,
        _ => return Err(USAGE.into()),
    };
    let (mut offset, mut limit, mut max_chars) = (None, None, None);
    let mut i = 1;
    while i < args.len() {
        let (slot, min, max) = match args[i] {
            "--offset" => (&mut offset, 0, u64::MAX),
            "--limit" => (&mut limit, 1, 100),
            "--max-chars" => (&mut max_chars, 1, 100_000),
            _ => return Err(USAGE.into()),
        };
        if slot.is_some() {
            return Err(USAGE.into());
        }
        i += 1;
        *slot = Some(bounded_u64(
            flag_value(args, i).ok_or(USAGE)?,
            min,
            max,
            USAGE,
        )?);
        i += 1;
    }
    Ok(Command::SessionRead {
        session_id,
        offset,
        limit,
        max_chars,
    })
}

fn parse_session_search(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas session search <query> [--limit <1...100>]";
    let query = match args.first() {
        Some(query) if !query.starts_with("--") => non_empty(query, "query").map_err(|_| USAGE)?,
        _ => return Err(USAGE.into()),
    };
    let limit = match &args[1..] {
        [] => None,
        ["--limit", value] => Some(bounded_u64(value, 1, 100, USAGE)?),
        _ => return Err(USAGE.into()),
    };
    Ok(Command::SessionSearch { query, limit })
}

fn parse_session_wait(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str =
        "usage: alas session wait <session-id> [session-id...] [--timeout-ms <1...20000>]";
    let mut session_ids = Vec::new();
    let mut timeout_ms = None;
    let mut i = 0;
    while i < args.len() {
        match args[i] {
            "--timeout-ms" if timeout_ms.is_none() => {
                i += 1;
                timeout_ms = Some(bounded_u64(
                    flag_value(args, i).ok_or(USAGE)?,
                    1,
                    20_000,
                    USAGE,
                )?);
            }
            id if !id.starts_with("--") => {
                session_ids.push(non_empty(id, "session-id").map_err(|_| USAGE)?);
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    if session_ids.is_empty() || session_ids.len() > 20 {
        return Err(USAGE.into());
    }
    Ok(Command::SessionWait {
        session_ids,
        timeout_ms,
    })
}

fn parse_session_new(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas session new --prompt <text> [--agent <id>] [--model <id>] [--reasoning <value>] [--role <name>] [--worktree <name-or-branch> | --new-worktree <branch> [--base <ref>]] [--peer <name-or-server-id> [--project <id-or-name>]]";
    let mut prompt = None;
    let mut agent = None;
    let mut model = None;
    let mut reasoning = None;
    let mut role = None;
    let mut existing_worktree = None;
    let mut new_worktree = None;
    let mut base = None;
    let mut peer = None;
    let mut project = None;
    let mut i = 0;
    while i < args.len() {
        let value = match args[i] {
            "--peer" => &mut peer,
            "--project" => &mut project,
            "--prompt" => &mut prompt,
            "--agent" => &mut agent,
            "--model" => &mut model,
            "--reasoning" => &mut reasoning,
            "--role" => &mut role,
            "--worktree" => &mut existing_worktree,
            "--new-worktree" => &mut new_worktree,
            "--base" => &mut base,
            _ => return Err(USAGE.into()),
        };
        if value.is_some() {
            return Err(USAGE.into());
        }
        i += 1;
        let Some(argument) = flag_value(args, i).filter(|argument| !argument.trim().is_empty())
        else {
            return Err(USAGE.into());
        };
        *value = Some(argument.to_string());
        i += 1;
    }
    let prompt = prompt.ok_or(USAGE)?;
    if existing_worktree.is_some() && new_worktree.is_some() {
        return Err(USAGE.into());
    }
    if base.is_some() && new_worktree.is_none() {
        return Err(USAGE.into());
    }
    if project.is_some() && peer.is_none() {
        return Err(USAGE.into());
    }
    let worktree = match (existing_worktree, new_worktree) {
        (Some(worktree), None) => alas_client::SessionWorktreeTarget::Existing { worktree },
        (None, Some(branch)) => alas_client::SessionWorktreeTarget::New { branch, base },
        (None, None) => alas_client::SessionWorktreeTarget::Current,
        (Some(_), Some(_)) => unreachable!("mutual exclusion checked above"),
    };
    Ok(Command::SessionNew {
        prompt,
        agent,
        worktree,
        model,
        reasoning,
        role,
        peer,
        project,
    })
}

fn parse_notify(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas notify <body> [--title <title>] [--level <info|attention>]";
    let (body, rest) = match args.split_first() {
        Some((first, rest)) if !first.starts_with("--") => (first.to_string(), rest),
        _ => return Err(USAGE.into()),
    };
    let mut title: Option<String> = None;
    let mut level: Option<String> = None;
    let mut i = 0;
    while i < rest.len() {
        match rest[i] {
            "--title" => {
                i += 1;
                title = Some(flag_value(rest, i).ok_or(USAGE)?.to_string());
            }
            "--level" => {
                i += 1;
                let value = flag_value(rest, i).ok_or(USAGE)?;
                if value != "info" && value != "attention" {
                    return Err(USAGE.into());
                }
                level = Some(value.to_string());
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    Ok(Command::Notify { body, title, level })
}

fn parse_open(args: &[&str], base: &std::path::Path) -> Result<Command, String> {
    const USAGE: &str = "usage: alas open <path> [path...]\n\
usage: alas open <path> --line <n> [--end-line <n>]";
    if args.len() > 1
        && let Some(separator) = args.iter().position(|arg| *arg == "--")
    {
        let paths: Vec<String> = args[..separator]
            .iter()
            .chain(&args[separator + 1..])
            .map(|path| alas_client::absolutize(base, path))
            .collect();
        if paths.is_empty() {
            return Err(USAGE.into());
        }
        return Ok(Command::Open { paths });
    }
    let (first, rest) = args.split_first().ok_or(USAGE)?;
    if rest
        .iter()
        .all(|arg| !matches!(*arg, "--line" | "--end-line"))
    {
        let paths = args
            .iter()
            .map(|path| alas_client::absolutize(base, path))
            .collect();
        return Ok(Command::Open { paths });
    }

    let mut line = None;
    let mut end_line = None;
    let mut i = 0;
    while i < rest.len() {
        match rest[i] {
            "--line" => {
                if line.is_some() {
                    return Err(USAGE.into());
                }
                i += 1;
                line = Some(
                    flag_value(rest, i)
                        .ok_or(USAGE)?
                        .parse::<u64>()
                        .map_err(|_| USAGE)?,
                );
            }
            "--end-line" => {
                if end_line.is_some() {
                    return Err(USAGE.into());
                }
                i += 1;
                end_line = Some(
                    flag_value(rest, i)
                        .ok_or(USAGE)?
                        .parse::<u64>()
                        .map_err(|_| USAGE)?,
                );
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    let line = line.filter(|line| *line >= 1).ok_or(USAGE)?;
    if end_line.is_some_and(|end| end < line) {
        return Err(USAGE.into());
    }
    Ok(Command::OpenAt {
        path: alas_client::absolutize(base, first),
        line,
        end_line,
    })
}

pub const REVIEW_STATES: [&str; 4] = ["active", "resolved", "dismissed", "all"];

fn parse_review(args: &[&str], base: &std::path::Path) -> Result<Command, String> {
    if let Some(separator) = args.iter().position(|arg| *arg == "--") {
        // Force review-open interpretation regardless of what the target
        // looks like — lets a branch/tag literally named `finish`,
        // `comments`, etc. be reviewed instead of misfiring into the
        // matching subcommand below (e.g. `alas review finish` would
        // otherwise silently finish the current review).
        let mut without_separator: Vec<&str> = args[..separator].to_vec();
        without_separator.extend_from_slice(&args[separator + 1..]);
        return parse_review_open(&without_separator, base);
    }
    match args.first().copied() {
        None => Ok(Command::Review {
            target: None,
            worktree: None,
        }),
        Some("comments") => parse_review_comments(&args[1..]),
        Some("comment") => parse_review_comment(&args[1..], base),
        Some("reply") => {
            const USAGE: &str = "usage: alas review reply <comment-id> <body>";
            if args.len() != 3 || args[1].starts_with("--") {
                return Err(USAGE.into());
            }
            Ok(Command::ReviewReply {
                comment_id: args[1].to_string(),
                body: args[2].to_string(),
            })
        }
        Some("resolve") => parse_review_resolve(&args[1..]),
        Some("finish") => parse_review_finish(&args[1..]),
        Some(_) => parse_review_open(args, base),
    }
}

/// `alas review [target] [--worktree <name-or-path>]`. The target is a PR/MR
/// number or URL, a commit range (`base..head` / `base...head`), a branch, or
/// a revision — classified by the app, not here.
fn parse_review_open(args: &[&str], base: &std::path::Path) -> Result<Command, String> {
    const USAGE: &str = "usage: alas review [target] [--worktree <name-or-path>]";
    let mut target: Option<String> = None;
    let mut worktree: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i] {
            "--worktree" => {
                if worktree.is_some() {
                    return Err(USAGE.into());
                }
                i += 1;
                let value = flag_value(args, i).ok_or(USAGE)?;
                worktree = Some(
                    if value == "."
                        || value == ".."
                        || value.starts_with('/')
                        || value.starts_with("./")
                        || value.starts_with("../")
                    {
                        alas_client::absolutize(base, value)
                    } else {
                        value.to_string()
                    },
                );
            }
            value if !value.starts_with("--") && target.is_none() => {
                target = Some(value.to_string());
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    Ok(Command::Review { target, worktree })
}

fn parse_review_finish(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas review finish [--session <id>] [--verdict <approve|request-changes|comment>] [--summary <body>]";
    let mut session_id: Option<String> = None;
    let mut verdict: Option<String> = None;
    let mut summary: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i] {
            "--session" => {
                i += 1;
                session_id = Some(flag_value(args, i).ok_or(USAGE)?.to_string());
            }
            "--verdict" => {
                i += 1;
                let value = flag_value(args, i).ok_or(USAGE)?;
                let wire_value = match value {
                    "approve" | "comment" => value,
                    "request-changes" => "request_changes",
                    _ => return Err(USAGE.into()),
                };
                verdict = Some(wire_value.to_string());
            }
            "--summary" => {
                i += 1;
                summary = Some(flag_value(args, i).ok_or(USAGE)?.to_string());
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    Ok(Command::ReviewFinish {
        session_id,
        verdict,
        summary,
    })
}

fn parse_review_resolve(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas review resolve <comment-id> [--reply <body>] [--reopen]";
    let (comment_id, rest) = match args.split_first() {
        Some((first, rest)) if !first.starts_with("--") => (first.to_string(), rest),
        _ => return Err(USAGE.into()),
    };
    let mut reply: Option<String> = None;
    let mut reopen = false;
    let mut i = 0;
    while i < rest.len() {
        match rest[i] {
            "--reply" => {
                i += 1;
                reply = Some(flag_value(rest, i).ok_or(USAGE)?.to_string());
            }
            "--reopen" => reopen = true,
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    Ok(Command::ReviewResolve {
        comment_id,
        reply,
        reopen,
    })
}

fn parse_review_comments(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str =
        "usage: alas review comments [--state <active|resolved|dismissed|all>] [--session <id>]";
    let mut state: Option<String> = None;
    let mut session_id: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i] {
            "--state" => {
                i += 1;
                let value = flag_value(args, i).ok_or(USAGE)?;
                if !REVIEW_STATES.contains(&value) {
                    return Err(USAGE.into());
                }
                state = Some(value.to_string());
            }
            "--session" => {
                i += 1;
                session_id = Some(flag_value(args, i).ok_or(USAGE)?.to_string());
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    Ok(Command::ReviewComments { session_id, state })
}

fn parse_review_comment(args: &[&str], base: &std::path::Path) -> Result<Command, String> {
    const USAGE: &str = "usage: alas review comment <path> <line> <body> [--end-line <n>] [--side <old|new>] [--session <id>]";
    if args.len() < 3 || args[..3].iter().any(|a| a.starts_with("--")) {
        return Err(USAGE.into());
    }
    // Resolved against the caller's cwd, same as `open`: the app treats an
    // already-relative path as worktree-root-relative, which is wrong when
    // the command is run from a subdirectory.
    let path = alas_client::absolutize(base, args[0]);
    let start_line: u64 = args[1].parse().map_err(|_| USAGE.to_string())?;
    if start_line == 0 {
        return Err(USAGE.into());
    }
    let body = args[2].to_string();

    let mut end_line: Option<u64> = None;
    let mut side: Option<String> = None;
    let mut session_id: Option<String> = None;
    let rest = &args[3..];
    let mut i = 0;
    while i < rest.len() {
        match rest[i] {
            "--end-line" => {
                i += 1;
                let value = flag_value(rest, i).ok_or(USAGE)?;
                let parsed: u64 = value.parse().map_err(|_| USAGE.to_string())?;
                if parsed < start_line {
                    return Err(USAGE.into());
                }
                end_line = Some(parsed);
            }
            "--side" => {
                i += 1;
                let value = flag_value(rest, i).ok_or(USAGE)?;
                if value != "old" && value != "new" {
                    return Err(USAGE.into());
                }
                side = Some(value.to_string());
            }
            "--session" => {
                i += 1;
                session_id = Some(flag_value(rest, i).ok_or(USAGE)?.to_string());
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    Ok(Command::ReviewCommentAdd {
        path,
        start_line,
        end_line,
        side,
        body,
        session_id,
    })
}

/// Value at `i` unless it is missing or looks like another flag.
fn flag_value<'a>(args: &[&'a str], i: usize) -> Option<&'a str> {
    args.get(i).copied().filter(|v| !v.starts_with("--"))
}

fn parse_wt(args: &[&str]) -> Result<Command, String> {
    match args.first().copied() {
        Some("list") => {
            if args.len() != 1 {
                return Err("usage: alas wt list".into());
            }
            Ok(Command::WtList)
        }
        Some("switch") => {
            if args.len() != 2 {
                return Err("usage: alas wt switch <name-or-branch>".into());
            }
            Ok(Command::WtSwitch {
                target: args[1].to_string(),
            })
        }
        Some("new") => parse_wt_new(&args[1..]),
        Some("delete") => parse_wt_delete(&args[1..]),
        _ => Err(USAGE_ALL.into()),
    }
}

fn parse_wt_new(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas wt new <branch> [--base <ref>]";
    let (branch, rest) = match args.split_first() {
        Some((first, rest)) if !first.starts_with("--") => (first.to_string(), rest),
        _ => return Err(USAGE.into()),
    };
    let mut base: Option<String> = None;
    let mut i = 0;
    while i < rest.len() {
        match rest[i] {
            "--base" => {
                i += 1;
                if i >= rest.len() || rest[i].starts_with("--") {
                    return Err(USAGE.into());
                }
                base = Some(rest[i].to_string());
            }
            _ => return Err(USAGE.into()),
        }
        i += 1;
    }
    Ok(Command::WtNew { branch, base })
}

fn parse_wt_delete(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas wt delete <name-or-branch> [--force] [--keep-branch]";
    let (target, rest) = match args.split_first() {
        Some((first, rest)) if !first.starts_with("--") => (first.to_string(), rest),
        _ => return Err(USAGE.into()),
    };
    let mut force = false;
    let mut keep_branch = false;
    for a in rest {
        match *a {
            "--force" => force = true,
            "--keep-branch" => keep_branch = true,
            _ => return Err(USAGE.into()),
        }
    }
    Ok(Command::WtDelete {
        target,
        force,
        keep_branch,
    })
}

/// How a flag of a tool-backed command becomes a JSON argument.
#[derive(Clone, Copy)]
enum Arg {
    Text,
    Integer,
    /// Takes no value; present means `true`.
    Switch,
}

/// Maps `args` onto a tool's JSON arguments. Each flag may appear once; an
/// unknown, repeated or valueless flag is a usage error.
fn tool_arguments(
    args: &[&str],
    spec: &[(&str, &str, Arg)],
    usage: &str,
) -> Result<serde_json::Map<String, serde_json::Value>, String> {
    let mut arguments = serde_json::Map::new();
    let mut i = 0;
    while i < args.len() {
        let (_, key, kind) = spec
            .iter()
            .find(|(flag, _, _)| *flag == args[i])
            .ok_or(usage)?;
        if arguments.contains_key(*key) {
            return Err(usage.into());
        }
        let value = match kind {
            Arg::Switch => serde_json::Value::Bool(true),
            Arg::Text => {
                i += 1;
                serde_json::Value::from(flag_value(args, i).ok_or(usage)?)
            }
            Arg::Integer => {
                i += 1;
                let value = flag_value(args, i).ok_or(usage)?;
                serde_json::Value::from(value.parse::<u64>().map_err(|_| usage.to_string())?)
            }
        };
        arguments.insert(key.to_string(), value);
        i += 1;
    }
    Ok(arguments)
}

/// A readable command for a tool: `mcp::command_for_tool` checks the
/// arguments, so the command accepts exactly what the tool does. Only for
/// tools without path arguments, which would need the caller's directory.
fn tool_command(
    tool: &str,
    arguments: serde_json::Map<String, serde_json::Value>,
    usage: &str,
) -> Result<Command, String> {
    crate::mcp::command_for_tool(tool, &serde_json::Value::Object(arguments), "/")
        .map_err(|message| format!("alas: {message}\n{usage}"))
}

const PR_USAGE: &str = "\
usage: alas pr create --title <title> --body <body> [--draft] [--base <ref>]
usage: alas pr status";

fn parse_pr(args: &[&str]) -> Result<Command, String> {
    match args.split_first() {
        Some((&"status", [])) => tool_command("pr_status", Default::default(), PR_USAGE),
        Some((&"create", rest)) => {
            let spec = [
                ("--title", "title", Arg::Text),
                ("--body", "body", Arg::Text),
                ("--draft", "draft", Arg::Switch),
                ("--base", "base", Arg::Text),
            ];
            tool_command("pr_create", tool_arguments(rest, &spec, PR_USAGE)?, PR_USAGE)
        }
        _ => Err(PR_USAGE.into()),
    }
}

fn parse_stack(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "usage: alas stack ship";
    match args {
        ["ship"] => tool_command("stack_ship", Default::default(), USAGE),
        _ => Err(USAGE.into()),
    }
}

fn parse_vm(args: &[&str]) -> Result<Command, String> {
    const USAGE: &str = "\
usage: alas vm run <command> [--timeout-seconds <1...600>] [--vm macos|linux]
usage: alas vm status [--vm macos|linux]";
    let vm = ("--vm", "vm", Arg::Text);
    match args.split_first() {
        Some((&"status", rest)) => tool_command("vm_status", tool_arguments(rest, &[vm], USAGE)?, USAGE),
        Some((&"run", [command, rest @ ..])) => {
            let spec = [("--timeout-seconds", "timeout_seconds", Arg::Integer), vm];
            let mut arguments = tool_arguments(rest, &spec, USAGE)?;
            arguments.insert("command".into(), serde_json::Value::from(*command));
            tool_command("vm_run", arguments, USAGE)
        }
        _ => Err(USAGE.into()),
    }
}

const VISUAL_USAGE: &str = "usage: alas visual show --title <title> (--html <html> | --html-file <path>) [--presentation embedded|card] [--question <prompt> --option <id>=<label>... [--multiple]]";

/// `--option` repeats, so it is split out before the single-use flags.
fn parse_visual(args: &[&str], base: &std::path::Path) -> Result<Command, String> {
    let Some((&"show", rest)) = args.split_first() else {
        return Err(VISUAL_USAGE.into());
    };
    let mut options = Vec::new();
    let mut flags = Vec::new();
    let mut i = 0;
    while i < rest.len() {
        if rest[i] == "--option" {
            let (id, label) = flag_value(rest, i + 1)
                .and_then(|option| option.split_once('='))
                .ok_or(VISUAL_USAGE)?;
            options.push(serde_json::json!({ "id": id, "label": label }));
            i += 2;
        } else {
            flags.push(rest[i]);
            i += 1;
        }
    }
    let spec = [
        ("--title", "title", Arg::Text),
        ("--html", "html", Arg::Text),
        ("--html-file", "html_file", Arg::Text),
        ("--presentation", "presentation", Arg::Text),
        ("--question", "question", Arg::Text),
        ("--multiple", "allow_multiple", Arg::Switch),
    ];
    let mut arguments = tool_arguments(&flags, &spec, VISUAL_USAGE)?;
    if let Some(path) = arguments.remove("html_file") {
        if arguments.contains_key("html") {
            return Err(VISUAL_USAGE.into());
        }
        let path = alas_client::absolutize(base, path.as_str().unwrap_or_default());
        let html = std::fs::read_to_string(&path).map_err(|err| format!("alas: could not read {path}: {err}"))?;
        arguments.insert("html".into(), serde_json::Value::from(html));
    }
    let allow_multiple = arguments.remove("allow_multiple");
    match arguments.remove("question") {
        Some(prompt) => {
            let mut question = serde_json::json!({ "prompt": prompt, "options": options });
            if let Some(allow_multiple) = allow_multiple {
                question["allow_multiple"] = allow_multiple;
            }
            arguments.insert("question".into(), question);
        }
        None if options.is_empty() && allow_multiple.is_none() => {}
        None => return Err(VISUAL_USAGE.into()),
    }
    tool_command("visual_show", arguments, VISUAL_USAGE)
}

const ARTIFACT_USAGE: &str = "usage: alas artifact publish <path> [--title <text>] [--note <text>]";

/// The path absolutizes against the caller's directory, so a relative path
/// means the shell's working directory rather than the artifacts folder.
fn parse_artifact(args: &[&str], base: &std::path::Path) -> Result<Command, String> {
    let ["publish", path, rest @ ..] = args else {
        return Err(ARTIFACT_USAGE.into());
    };
    if path.starts_with("--") {
        return Err(ARTIFACT_USAGE.into());
    }
    let spec = [("--title", "title", Arg::Text), ("--note", "note", Arg::Text)];
    let mut arguments = tool_arguments(rest, &spec, ARTIFACT_USAGE)?;
    arguments.insert("path".into(), serde_json::Value::from(alas_client::absolutize(base, path)));
    tool_command("artifact_publish", arguments, ARTIFACT_USAGE)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn artifact_publish_absolutizes_its_path() {
        assert_eq!(
            parse(&s(&["artifact", "publish", "out/a.html", "--title", "T"]), Path::new("/wt")).unwrap(),
            Command::ArtifactPublish {
                path: "/wt/out/a.html".into(),
                title: Some("T".into()),
                note: None,
                tool_call_id: None,
            }
        );
        for args in [&["artifact"][..], &["artifact", "publish"], &["artifact", "publish", "a.html", "--bogus", "x"]] {
            assert_eq!(parse(&s(args), Path::new("/wt")), Err(ARTIFACT_USAGE.to_string()), "{args:?}");
        }
    }

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn open_requires_a_path() {
        assert!(parse(&s(&["open"]), Path::new("/b")).is_err());
    }

    #[test]
    fn open_absolutizes_relative_paths() {
        let cmd = parse(&s(&["open", "a.txt"]), Path::new("/b")).unwrap();
        assert_eq!(
            cmd,
            Command::Open {
                paths: vec!["/b/a.txt".into()]
            }
        );
    }

    #[test]
    fn notify_parses_body_title_and_level() {
        let cmd = parse(
            &s(&[
                "notify",
                "Blocked on input",
                "--title",
                "Need input",
                "--level",
                "attention",
            ]),
            Path::new("/b"),
        )
        .unwrap();
        assert_eq!(
            cmd,
            Command::Notify {
                body: "Blocked on input".into(),
                title: Some("Need input".into()),
                level: Some("attention".into()),
            }
        );
    }

    #[test]
    fn notify_rejects_missing_body_and_bad_level() {
        assert!(parse(&s(&["notify"]), Path::new("/b")).is_err());
        assert!(
            parse(
                &s(&["notify", "Done", "--level", "urgent"]),
                Path::new("/b")
            )
            .is_err()
        );
    }

    #[test]
    fn open_preserves_flag_shaped_legacy_paths() {
        let cmd = parse(&s(&["open", "--notes"]), Path::new("/b")).unwrap();
        assert_eq!(
            cmd,
            Command::Open {
                paths: vec!["/b/--notes".into()]
            }
        );

        let cmd = parse(&s(&["open", "--"]), Path::new("/b")).unwrap();
        assert_eq!(
            cmd,
            Command::Open {
                paths: vec!["/b/--".into()]
            }
        );

        let cmd = parse(&s(&["open", "a.txt", "--", "--line"]), Path::new("/b")).unwrap();
        assert_eq!(
            cmd,
            Command::Open {
                paths: vec!["/b/a.txt".into(), "/b/--line".into()]
            }
        );
    }

    #[test]
    fn open_parses_line_range_for_one_path() {
        let cmd = parse(
            &s(&["open", "a.txt", "--line", "12", "--end-line", "15"]),
            Path::new("/b"),
        )
        .unwrap();
        assert_eq!(
            cmd,
            Command::OpenAt {
                path: "/b/a.txt".into(),
                line: 12,
                end_line: Some(15),
            }
        );
    }

    #[test]
    fn open_rejects_invalid_line_targets() {
        assert!(parse(&s(&["open", "a.txt", "--line", "0"]), Path::new("/b")).is_err());
        assert!(parse(&s(&["open", "a.txt", "--end-line", "12"]), Path::new("/b")).is_err());
        assert!(
            parse(
                &s(&["open", "a.txt", "--line", "15", "--end-line", "12"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&["open", "a.txt", "b.txt", "--line", "12"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&["open", "a.txt", "--line", "12", "--line", "13"]),
                Path::new("/b")
            )
            .is_err()
        );
    }

    #[test]
    fn wt_new_parses_base_flag() {
        let cmd = parse(
            &s(&["wt", "new", "feature", "--base", "main"]),
            Path::new("/b"),
        )
        .unwrap();
        assert_eq!(
            cmd,
            Command::WtNew {
                branch: "feature".into(),
                base: Some("main".into())
            }
        );
    }

    #[test]
    fn wt_new_no_base_is_ok() {
        let cmd = parse(&s(&["wt", "new", "feat"]), Path::new("/b")).unwrap();
        assert_eq!(
            cmd,
            Command::WtNew {
                branch: "feat".into(),
                base: None
            }
        );
    }

    #[test]
    fn wt_new_rejects_leading_flag() {
        assert!(parse(&s(&["wt", "new", "--base"]), Path::new("/b")).is_err());
        assert!(
            parse(
                &s(&["wt", "new", "--base", "main", "feature-x"]),
                Path::new("/b")
            )
            .is_err()
        );
    }

    #[test]
    fn wt_new_rejects_second_positional() {
        assert!(parse(&s(&["wt", "new", "feature", "extra"]), Path::new("/b")).is_err());
    }

    #[test]
    fn wt_new_rejects_base_with_missing_value() {
        assert!(parse(&s(&["wt", "new", "feature", "--base"]), Path::new("/b")).is_err());
    }

    #[test]
    fn wt_new_rejects_base_value_that_is_a_flag() {
        assert!(
            parse(
                &s(&["wt", "new", "feature", "--base", "--x"]),
                Path::new("/b")
            )
            .is_err()
        );
    }

    #[test]
    fn wt_new_rejects_unknown_flag() {
        assert!(parse(&s(&["wt", "new", "feature", "--unknown"]), Path::new("/b")).is_err());
    }

    #[test]
    fn wt_delete_parses_flags() {
        let cmd = parse(
            &s(&["wt", "delete", "target", "--force", "--keep-branch"]),
            Path::new("/b"),
        )
        .unwrap();
        assert_eq!(
            cmd,
            Command::WtDelete {
                target: "target".into(),
                force: true,
                keep_branch: true
            }
        );
    }

    #[test]
    fn wt_delete_no_flags_is_ok() {
        let cmd = parse(&s(&["wt", "delete", "target"]), Path::new("/b")).unwrap();
        assert_eq!(
            cmd,
            Command::WtDelete {
                target: "target".into(),
                force: false,
                keep_branch: false
            }
        );
    }

    #[test]
    fn wt_delete_rejects_leading_flag() {
        assert!(
            parse(
                &s(&["wt", "delete", "--force", "some-target"]),
                Path::new("/b")
            )
            .is_err()
        );
    }

    #[test]
    fn wt_delete_rejects_second_positional() {
        assert!(parse(&s(&["wt", "delete", "target", "extra"]), Path::new("/b")).is_err());
    }

    #[test]
    fn review_takes_at_most_one_target() {
        assert!(parse(&s(&["review", "1", "2"]), Path::new("/b")).is_err());
        assert_eq!(
            parse(&s(&["review"]), Path::new("/b")).unwrap(),
            Command::Review {
                target: None,
                worktree: None
            }
        );
    }

    #[test]
    fn review_comments_parses_flags_and_rejects_bad_state() {
        assert_eq!(
            parse(&s(&["review", "comments"]), Path::new("/b")).unwrap(),
            Command::ReviewComments {
                session_id: None,
                state: None
            }
        );
        assert_eq!(
            parse(
                &s(&["review", "comments", "--state", "all", "--session", "sid"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::ReviewComments {
                session_id: Some("sid".into()),
                state: Some("all".into())
            }
        );
        assert!(
            parse(
                &s(&["review", "comments", "--state", "bogus"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(parse(&s(&["review", "comments", "--session"]), Path::new("/b")).is_err());
        assert!(parse(&s(&["review", "comments", "extra"]), Path::new("/b")).is_err());
    }

    #[test]
    fn review_reply_takes_exactly_id_and_body() {
        assert_eq!(
            parse(
                &s(&["review", "reply", "c1", "looks good"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::ReviewReply {
                comment_id: "c1".into(),
                body: "looks good".into()
            }
        );
        assert!(parse(&s(&["review", "reply", "c1"]), Path::new("/b")).is_err());
        assert!(parse(&s(&["review", "reply", "c1", "a", "b"]), Path::new("/b")).is_err());
    }

    #[test]
    fn review_resolve_parses_flags() {
        assert_eq!(
            parse(&s(&["review", "resolve", "c1"]), Path::new("/b")).unwrap(),
            Command::ReviewResolve {
                comment_id: "c1".into(),
                reply: None,
                reopen: false
            }
        );
        assert_eq!(
            parse(
                &s(&["review", "resolve", "c1", "--reply", "fixed", "--reopen"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::ReviewResolve {
                comment_id: "c1".into(),
                reply: Some("fixed".into()),
                reopen: true
            }
        );
        assert!(parse(&s(&["review", "resolve"]), Path::new("/b")).is_err());
        assert!(parse(&s(&["review", "resolve", "--reopen"]), Path::new("/b")).is_err());
        assert!(parse(&s(&["review", "resolve", "c1", "--reply"]), Path::new("/b")).is_err());
    }

    #[test]
    fn review_finish_parses_flags_and_normalizes_request_changes() {
        assert_eq!(
            parse(&s(&["review", "finish"]), Path::new("/b")).unwrap(),
            Command::ReviewFinish {
                session_id: None,
                verdict: None,
                summary: None
            }
        );
        assert_eq!(
            parse(
                &s(&[
                    "review",
                    "finish",
                    "--session",
                    "sid",
                    "--verdict",
                    "request-changes",
                    "--summary",
                    "Fix it"
                ]),
                Path::new("/b")
            )
            .unwrap(),
            Command::ReviewFinish {
                session_id: Some("sid".into()),
                verdict: Some("request_changes".into()),
                summary: Some("Fix it".into()),
            }
        );
        assert!(
            parse(
                &s(&["review", "finish", "--verdict", "reject"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(parse(&s(&["review", "finish", "summary"]), Path::new("/b")).is_err());
    }

    #[test]
    fn review_comment_parses_positionals_and_flags() {
        assert_eq!(
            parse(
                &s(&["review", "comment", "src/a.swift", "10", "fix this"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::ReviewCommentAdd {
                path: "/b/src/a.swift".into(),
                start_line: 10,
                end_line: None,
                side: None,
                body: "fix this".into(),
                session_id: None,
            }
        );
        assert_eq!(
            parse(
                &s(&[
                    "review",
                    "comment",
                    "a.swift",
                    "3",
                    "b",
                    "--end-line",
                    "5",
                    "--side",
                    "old",
                    "--session",
                    "sid"
                ]),
                Path::new("/b")
            )
            .unwrap(),
            Command::ReviewCommentAdd {
                path: "/b/a.swift".into(),
                start_line: 3,
                end_line: Some(5),
                side: Some("old".into()),
                body: "b".into(),
                session_id: Some("sid".into()),
            }
        );
        assert!(
            parse(
                &s(&["review", "comment", "a.swift", "0", "b"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&["review", "comment", "a.swift", "x", "b"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&[
                    "review", "comment", "a.swift", "3", "b", "--side", "sideways"
                ]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(parse(&s(&["review", "comment", "a.swift"]), Path::new("/b")).is_err());
    }

    #[test]
    fn review_comment_resolves_relative_path_against_the_callers_subdirectory() {
        // `cd Sources && alas review comment App.swift 10 "..."` must resolve
        // to the actual changed file `/repo/Sources/App.swift`, not
        // `/repo/App.swift` (base is the worktree root; the caller's cwd is
        // a subdirectory of it, same as `open`).
        let cmd = parse(
            &s(&["review", "comment", "App.swift", "10", "fix this"]),
            Path::new("/repo/Sources"),
        )
        .unwrap();
        assert_eq!(
            cmd,
            Command::ReviewCommentAdd {
                path: "/repo/Sources/App.swift".into(),
                start_line: 10,
                end_line: None,
                side: None,
                body: "fix this".into(),
                session_id: None,
            }
        );
    }

    #[test]
    fn review_comment_keeps_an_already_absolute_path_unchanged() {
        let cmd = parse(
            &s(&[
                "review",
                "comment",
                "/repo/Sources/App.swift",
                "10",
                "fix this",
            ]),
            Path::new("/repo/Sources"),
        )
        .unwrap();
        assert_eq!(
            cmd,
            Command::ReviewCommentAdd {
                path: "/repo/Sources/App.swift".into(),
                start_line: 10,
                end_line: None,
                side: None,
                body: "fix this".into(),
                session_id: None,
            }
        );
    }

    #[test]
    fn plain_review_targets_still_parse() {
        assert_eq!(
            parse(&s(&["review", "123"]), Path::new("/b")).unwrap(),
            Command::Review {
                target: Some("123".into()),
                worktree: None
            }
        );
    }

    #[test]
    fn review_parses_worktree_flag_with_and_without_target() {
        assert_eq!(
            parse(
                &s(&["review", "abc123", "--worktree", "feature-x"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Review {
                target: Some("abc123".into()),
                worktree: Some("feature-x".into())
            }
        );
        assert_eq!(
            parse(&s(&["review", "--worktree", "feature-x"]), Path::new("/b")).unwrap(),
            Command::Review {
                target: None,
                worktree: Some("feature-x".into())
            }
        );
        assert_eq!(
            parse(
                &s(&["review", "main..HEAD", "--worktree", "feature-x"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Review {
                target: Some("main..HEAD".into()),
                worktree: Some("feature-x".into())
            }
        );
    }

    #[test]
    fn review_rejects_bad_worktree_flag_usage() {
        assert!(parse(&s(&["review", "--worktree"]), Path::new("/b")).is_err());
        assert!(
            parse(
                &s(&["review", "x", "--worktree", "--flag"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&["review", "x", "--worktree", "a", "--worktree", "b"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(parse(&s(&["review", "x", "--unknown", "v"]), Path::new("/b")).is_err());
    }

    #[test]
    fn review_double_dash_escapes_subcommand_like_targets() {
        for name in ["finish", "comments", "comment", "reply", "resolve"] {
            assert_eq!(
                parse(&s(&["review", "--", name]), Path::new("/b")).unwrap(),
                Command::Review {
                    target: Some(name.into()),
                    worktree: None
                },
                "target {name:?} should escape to a plain review target"
            );
        }
    }

    #[test]
    fn review_absolutizes_path_shaped_worktree_values() {
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "../sibling"]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: None,
                worktree: Some("/repo/sibling".into())
            }
        );
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "./nested"]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: None,
                worktree: Some("/repo/current/nested".into())
            }
        );
    }

    #[test]
    fn review_leaves_bare_worktree_names_untouched() {
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "feature-x"]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: None,
                worktree: Some("feature-x".into())
            }
        );
    }

    #[test]
    fn review_worktree_already_absolute_path_passes_through() {
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "/already/absolute/path"]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: None,
                worktree: Some("/already/absolute/path".into())
            }
        );
    }

    #[test]
    fn review_leaves_slash_named_worktree_branches_untouched() {
        // Branch names containing `/` are an extremely common convention
        // (`feature/foo`, `release/1.0`, `bugfix/login-crash`). They must
        // not be mistaken for paths just because they contain a slash —
        // only an `/`, `./`, or `../` prefix makes a value path-shaped.
        for name in ["feature/foo", "release/1.0", "bugfix/login-crash"] {
            assert_eq!(
                parse(
                    &s(&["review", "--worktree", name]),
                    Path::new("/repo/current")
                )
                .unwrap(),
                Command::Review {
                    target: None,
                    worktree: Some(name.into())
                },
                "worktree {name:?} should pass through unmodified"
            );
        }

        // A bare value like `sub/dir` could theoretically be a genuine
        // relative subdirectory, but without an explicit `./` prefix it is
        // treated as a name, not a path. This is an intentional tradeoff:
        // a user who means a relative subdirectory can type `./sub/dir`.
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "sub/dir"]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: None,
                worktree: Some("sub/dir".into())
            }
        );
    }

    #[test]
    fn review_absolutizes_bare_dot_and_dotdot_worktree_values() {
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "."]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: None,
                worktree: Some("/repo/current".into())
            }
        );
        assert_eq!(
            parse(
                &s(&["review", "--worktree", ".."]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: None,
                worktree: Some("/repo".into())
            }
        );

        // Regression guard: `.`/`..` handling must not broaden the check
        // back toward matching other bare, slash-containing branch names.
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "feature/foo"]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: None,
                worktree: Some("feature/foo".into())
            }
        );
    }

    #[test]
    fn review_double_dash_composes_with_absolutized_worktree() {
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "../sibling", "--", "finish"]),
                Path::new("/repo/current")
            )
            .unwrap(),
            Command::Review {
                target: Some("finish".into()),
                worktree: Some("/repo/sibling".into())
            }
        );
    }

    #[test]
    fn review_double_dash_composes_with_worktree_flag_on_either_side() {
        assert_eq!(
            parse(
                &s(&["review", "--worktree", "feature", "--", "finish"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Review {
                target: Some("finish".into()),
                worktree: Some("feature".into())
            }
        );
        assert_eq!(
            parse(
                &s(&["review", "--", "finish", "--worktree", "feature"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Review {
                target: Some("finish".into()),
                worktree: Some("feature".into())
            }
        );
    }

    #[test]
    fn workspace_commands_parse_uuid_targets_and_require_member_for_focus() {
        let checkout = "7D064822-8491-4E33-BD74-355FD2AB3330";
        let member = "C2476427-94B2-423F-A490-568775E8B309";

        assert_eq!(
            parse(&s(&["workspace", "list"]), Path::new("/b")).unwrap(),
            Command::WorkspaceList
        );
        assert_eq!(
            parse(&s(&["workspace", "show", checkout]), Path::new("/b")).unwrap(),
            Command::WorkspaceShow {
                checkout_id: checkout.into()
            }
        );
        assert_eq!(
            parse(&s(&["workspace", "switch", checkout]), Path::new("/b")).unwrap(),
            Command::WorkspaceSwitch {
                checkout_id: checkout.into()
            }
        );
        assert_eq!(
            parse(
                &s(&["workspace", "focus", checkout, "--member", member]),
                Path::new("/b")
            )
            .unwrap(),
            Command::WorkspaceFocus {
                checkout_id: checkout.into(),
                member_id: member.into()
            }
        );
        assert!(parse(&s(&["workspace", "focus", checkout]), Path::new("/b")).is_err());
        assert!(parse(&s(&["workspace", "delete", checkout]), Path::new("/b")).is_err());
    }

    #[test]
    fn child_role_is_accepted_by_the_cli() {
        let command = parse(
            &s(&["session", "new", "--prompt", "Review", "--role", "reviewer"]),
            Path::new("/wt"),
        )
        .unwrap();
        let request = alas_client::build_session_request(&command, "parent".into(), "/wt".into());
        assert_eq!(request.params.unwrap()["role"], "reviewer");
    }

    #[test]
    fn session_commands_parse_and_validate() {
        assert_eq!(
            parse(&s(&["agent", "list"]), Path::new("/b")).unwrap(),
            Command::AgentList {
                worktree: None,
                peer: None
            }
        );
        assert_eq!(
            parse(
                &s(&["agent", "list", "--worktree", "feature"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::AgentList {
                worktree: Some("feature".into()),
                peer: None
            }
        );
        assert_eq!(
            parse(&s(&["agent", "list", "--peer", "mini"]), Path::new("/b")).unwrap(),
            Command::AgentList {
                worktree: None,
                peer: Some("mini".into())
            }
        );
        for invalid in [
            ["agent"].as_slice(),
            ["agent", "list", "--all"].as_slice(),
            ["agent", "list", "--worktree"].as_slice(),
            ["agent", "list", "--worktree", " "].as_slice(),
            ["agent", "list", "--peer"].as_slice(),
            ["session", "new", "--prompt", "p", "--project", "alas"].as_slice(),
        ] {
            assert!(parse(&s(invalid), Path::new("/b")).is_err());
        }
        assert_eq!(
            parse(&s(&["session", "list"]), Path::new("/b")).unwrap(),
            Command::SessionList
        );
        assert_eq!(
            parse(
                &s(&[
                    "session",
                    "new",
                    "--prompt",
                    "Task",
                    "--agent",
                    "codex",
                    "--model",
                    "gpt-5.2",
                    "--reasoning",
                    "high",
                    "--worktree",
                    "feature",
                ]),
                Path::new("/b"),
            )
            .unwrap(),
            Command::SessionNew {
                prompt: "Task".into(),
                agent: Some("codex".into()),
                worktree: alas_client::SessionWorktreeTarget::Existing {
                    worktree: "feature".into()
                },
                model: Some("gpt-5.2".into()),
                reasoning: Some("high".into()),
                role: None,
                peer: None,
                project: None,
            }
        );
        assert_eq!(
            parse(
                &s(&[
                    "session",
                    "new",
                    "--prompt",
                    "Task",
                    "--new-worktree",
                    "child",
                    "--base",
                    "origin/main",
                ]),
                Path::new("/b"),
            )
            .unwrap(),
            Command::SessionNew {
                prompt: "Task".into(),
                agent: None,
                worktree: alas_client::SessionWorktreeTarget::New {
                    branch: "child".into(),
                    base: Some("origin/main".into())
                },
                model: None,
                reasoning: None,
                role: None,
                peer: None,
                project: None,
            }
        );
        assert_eq!(
            parse(
                &s(&[
                    "session",
                    "new",
                    "--peer",
                    "mini",
                    "--project",
                    "alas",
                    "--new-worktree",
                    "b",
                    "--prompt",
                    "p",
                ]),
                Path::new("/b"),
            )
            .unwrap(),
            Command::SessionNew {
                prompt: "p".into(),
                agent: None,
                worktree: alas_client::SessionWorktreeTarget::New {
                    branch: "b".into(),
                    base: None
                },
                model: None,
                reasoning: None,
                role: None,
                peer: Some("mini".into()),
                project: Some("alas".into()),
            }
        );
        assert_eq!(
            parse(
                &s(&["session", "send", "child", "Follow-up"]),
                Path::new("/b"),
            )
            .unwrap(),
            Command::SessionSend {
                session_id: "child".into(),
                prompt: "Follow-up".into()
            }
        );
        for invalid in [
            ["session", "new", "--prompt", "Task", "--prompt", "Again"].as_slice(),
            [
                "session",
                "new",
                "--prompt",
                "Task",
                "--worktree",
                "main",
                "--new-worktree",
                "child",
            ]
            .as_slice(),
            [
                "session",
                "new",
                "--prompt",
                "Task",
                "--base",
                "origin/main",
            ]
            .as_slice(),
            ["session", "new", "--prompt", "Task", "--role", " "].as_slice(),
            ["session", "new", "--prompt", "Task", "--role"].as_slice(),
            ["session", "new", "--prompt", "Task", "--model"].as_slice(),
            ["session", "new", "--prompt", "Task", "--model", " "].as_slice(),
            [
                "session",
                "new",
                "--prompt",
                "Task",
                "--reasoning",
                "a",
                "--reasoning",
                "b",
            ]
            .as_slice(),
            ["session", "send", "child"].as_slice(),
        ] {
            assert!(parse(&s(invalid), Path::new("/b")).is_err());
        }
    }

    #[test]
    fn session_observation_commands_parse_and_validate() {
        assert_eq!(
            parse(
                &s(&[
                    "session",
                    "read",
                    "child",
                    "--offset",
                    "0",
                    "--max-chars",
                    "500"
                ]),
                Path::new("/b")
            )
            .unwrap(),
            Command::SessionRead {
                session_id: "child".into(),
                offset: Some(0),
                limit: None,
                max_chars: Some(500),
            }
        );
        assert_eq!(
            parse(
                &s(&["session", "search", "parser bug", "--limit", "5"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::SessionSearch {
                query: "parser bug".into(),
                limit: Some(5),
            }
        );
        assert_eq!(
            parse(
                &s(&["session", "wait", "a", "--timeout-ms", "1000", "b"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::SessionWait {
                session_ids: vec!["a".into(), "b".into()],
                timeout_ms: Some(1000),
            }
        );
        assert_eq!(
            parse(&s(&["session", "interrupt", "child"]), Path::new("/b")).unwrap(),
            Command::SessionInterrupt {
                session_id: "child".into()
            }
        );
        for args in [
            ["session", "report", "--failed", "Tests fail"],
            ["session", "report", "Tests fail", "--failed"],
        ] {
            assert_eq!(
                parse(&s(&args), Path::new("/b")).unwrap(),
                Command::SessionReport {
                    result: "Tests fail".into(),
                    failed: true,
                }
            );
        }
        for invalid in [
            ["session", "report"].as_slice(),
            ["session", "report", "--failed"].as_slice(),
            ["session", "report", " "].as_slice(),
            ["session", "report", "a", "b"].as_slice(),
            ["session", "report", "--failed", "a", "--failed"].as_slice(),
            ["session", "read"].as_slice(),
            ["session", "read", "child", "--limit", "0"].as_slice(),
            ["session", "read", "child", "--limit", "5", "--limit", "6"].as_slice(),
            ["session", "read", "child", "--max-chars"].as_slice(),
            ["session", "search"].as_slice(),
            ["session", "search", " "].as_slice(),
            ["session", "search", "q", "--limit", "101"].as_slice(),
            ["session", "wait"].as_slice(),
            ["session", "wait", "a", "--timeout-ms", "20001"].as_slice(),
            ["session", "wait", "--timeout-ms", "100"].as_slice(),
            ["session", "interrupt"].as_slice(),
            ["session", "interrupt", "a", "b"].as_slice(),
        ] {
            assert!(parse(&s(invalid), Path::new("/b")).is_err(), "{invalid:?}");
        }
    }

    #[test]
    fn computer_cli_parses_subcommands_and_bounds() {
        use alas_client::ComputerCommand;
        let p = |args: &[&str]| parse(&s(args), Path::new("/b"));
        assert_eq!(
            p(&["computer", "apps"]).unwrap(),
            Command::Computer(ComputerCommand::Apps { call_id: None }, None)
        );
        assert_eq!(
            p(&["computer", "screenshot", "7"]).unwrap(),
            Command::Computer(
                ComputerCommand::Screenshot {
                    window_id: 7,
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&["computer", "inspect", "7"]).unwrap(),
            Command::Computer(
                ComputerCommand::Inspect {
                    window_id: 7,
                    query: None,
                    limit: 300,
                    max_depth: 12,
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&[
                "computer",
                "inspect",
                "7",
                "--query",
                "Save",
                "--limit",
                "3000",
                "--max-depth",
                "20"
            ])
            .unwrap(),
            Command::Computer(
                ComputerCommand::Inspect {
                    window_id: 7,
                    query: Some("Save".into()),
                    limit: 3000,
                    max_depth: 20,
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&["computer", "inspect", "7", "--query", "Save"]).unwrap(),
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
        let post = || alas_client::ComputerPost::default();
        assert_eq!(
            p(&[
                "computer",
                "click",
                "7",
                "--x",
                "10.5",
                "--y",
                "20",
                "--button",
                "right",
                "--count",
                "2",
                "--max-depth",
                "32",
                "--direct",
                "--query",
                "Save",
                "--limit",
                "3000",
                "--include-screenshot"
            ])
            .unwrap(),
            Command::Computer(
                ComputerCommand::Click {
                    window_id: 7,
                    target: alas_client::ComputerTarget::Point { x: 10.5, y: 20.0 },
                    button: "right".into(),
                    count: 2,
                    direct: true,
                    post: alas_client::ComputerPost {
                        limit: 3000,
                        query: Some("Save".into()),
                        max_depth: Some(32),
                        include_screenshot: true,
                    },
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&["computer", "type", "7", "hello", "--ref", "e3", "--replace"]).unwrap(),
            Command::Computer(
                ComputerCommand::Type {
                    window_id: 7,
                    text: "hello".into(),
                    element: Some("e3".into()),
                    replace: true,
                    direct: false,
                    post: post(),
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&["computer", "key", "7", "cmd+s", "--direct"]).unwrap(),
            Command::Computer(
                ComputerCommand::Key {
                    window_id: 7,
                    keys: "cmd+s".into(),
                    direct: true,
                    post: post(),
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&["computer", "scroll", "7", "--ref", "e1", "--dy", "-5"]).unwrap(),
            Command::Computer(
                ComputerCommand::Scroll {
                    window_id: 7,
                    target: alas_client::ComputerTarget::Ref("e1".into()),
                    dx: 0,
                    dy: -5,
                    direct: false,
                    post: post(),
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&[
                "computer",
                "drag",
                "7",
                "--ref",
                "e1",
                "--to-window-id",
                "9",
                "--to-x",
                "3",
                "--to-y",
                "4",
                "--modifiers",
                "option,command",
                "--direct"
            ])
            .unwrap(),
            Command::Computer(
                ComputerCommand::Drag {
                    window_id: 7,
                    from: alas_client::ComputerTarget::Ref("e1".into()),
                    to_window_id: Some(9),
                    to: alas_client::ComputerTarget::Point { x: 3.0, y: 4.0 },
                    modifiers: vec!["option".into(), "command".into()],
                    direct: true,
                    post: post(),
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&["computer", "open-app", "--bundle-id", "com.apple.TextEdit"]).unwrap(),
            Command::Computer(
                ComputerCommand::OpenApp {
                    name: None,
                    bundle_id: Some("com.apple.TextEdit".into()),
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&[
                "computer",
                "wait",
                "7",
                "Done",
                "--disappear",
                "--timeout-ms",
                "100",
                "--limit",
                "7"
            ])
            .unwrap(),
            Command::Computer(
                ComputerCommand::Wait {
                    window_id: 7,
                    query: "Done".into(),
                    disappear: true,
                    timeout_ms: 100,
                    limit: 7,
                    call_id: None
                },
                None
            )
        );
        assert_eq!(
            p(&["computer", "screenshot", "--vm", "linux", "7"]).unwrap(),
            Command::Computer(
                ComputerCommand::Screenshot {
                    window_id: 7,
                    call_id: None
                },
                Some(alas_client::VmGuest::Linux)
            )
        );
        assert_eq!(
            p(&["computer", "apps", "--vm", "macos"]).unwrap(),
            Command::Computer(
                ComputerCommand::Apps { call_id: None },
                Some(alas_client::VmGuest::Macos)
            )
        );
        // A literal `--vm` stays the text it was typed as.
        for (args, vm) in [
            (&["computer", "type", "7", "--vm"][..], None),
            (
                &["computer", "type", "7", "--vm", "--vm", "linux"],
                Some(alas_client::VmGuest::Linux),
            ),
        ] {
            match p(args).unwrap() {
                Command::Computer(ComputerCommand::Type { text, .. }, got) => {
                    assert_eq!((text.as_str(), got), ("--vm", vm));
                }
                other => panic!("{other:?}"),
            }
        }
        for bad in [
            &["computer"][..],
            &["computer", "apps", "--vm"],
            &["computer", "apps", "--vm", "macOS"],
            &["computer", "apps", "--vm", "linux", "--vm", "linux"],
            &["computer", "apps", "7"],
            &["computer", "screenshot"],
            &["computer", "screenshot", "x"],
            &["computer", "screenshot", "7", "--query", "a"],
            &["computer", "inspect", "-1"],
            &["computer", "inspect", "7", "--limit", "0"],
            &["computer", "inspect", "7", "--limit", "3001"],
            &["computer", "inspect", "7", "--max-depth", "33"],
            &["computer", "inspect", "7", "--query", "  "],
            &["computer", "inspect", "7", "--query"],
            &["computer", "click", "7"],
            &["computer", "click", "7", "--ref", "e1", "--max-depth", "0"],
            &["computer", "wait", "7", "Done", "--max-depth", "12"],
            &["computer", "wait", "7", "Done", "--include-screenshot"],
            &["computer", "click", "7", "--ref", "e1", "--limit", "3001"],
            &["computer", "key", "7", "a", "--query", "  "],
            &[
                "computer",
                "drag",
                "7",
                "--ref",
                "e1",
                "--to-window-id",
                "-1",
                "--to-ref",
                "e2",
            ],
            &[
                "computer", "click", "7", "--ref", "e1", "--x", "1", "--y", "2",
            ],
            &["computer", "click", "7", "--x", "1"],
            &["computer", "click", "7", "--ref", "e0"],
            &["computer", "click", "7", "--x", "100001", "--y", "1"],
            &["computer", "click", "7", "--ref", "e1", "--count", "3"],
            &[
                "computer", "click", "7", "--ref", "e1", "--button", "middle",
            ],
            &[
                "computer", "click", "7", "--ref", "e1", "--direct", "--direct",
            ],
            &["computer", "type", "7"],
            &["computer", "type", "7", ""],
            &["computer", "type", "7", "x", "--replace"],
            &["computer", "type", "7", "x", "--x", "1"],
            &["computer", "key", "7", "  "],
            &["computer", "scroll", "7", "--ref", "e1"],
            &["computer", "scroll", "7", "--ref", "e1", "--dy", "101"],
            &["computer", "drag", "7", "--ref", "e1"],
            &["computer", "drag", "7", "--ref", "e1", "--to-x", "1"],
            &[
                "computer",
                "drag",
                "7",
                "--ref",
                "e1",
                "--to-ref",
                "e2",
                "--modifiers",
                "option,option",
            ],
            &[
                "computer",
                "drag",
                "7",
                "--ref",
                "e1",
                "--to-ref",
                "e2",
                "--modifiers",
                "cmd",
            ],
            &["computer", "open-app"],
            &["computer", "open-app", "--name", "A", "--bundle-id", "b"],
            &["computer", "open-app", "--name"],
            &["computer", "wait", "7"],
            &["computer", "wait", "7", "x", "--timeout-ms", "99"],
            &["computer", "wait", "7", "x", "--timeout-ms", "20001"],
        ] {
            assert!(p(bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn tool_backed_commands_map_flags_onto_the_tool_arguments() {
        let dir = std::env::temp_dir().join(format!("alas-visual-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("v.html"), "<p>from file</p>").unwrap();
        let p = |args: &[&str]| parse(&s(args), &dir);
        assert_eq!(
            p(&["pr", "create", "--title", "T", "--body", "B", "--draft", "--base", "main"]).unwrap(),
            Command::PrCreate { title: "T".into(), body: "B".into(), draft: true, base: Some("main".into()) }
        );
        assert_eq!(p(&["pr", "status"]).unwrap(), Command::PrStatus);
        assert_eq!(p(&["stack", "ship"]).unwrap(), Command::StackShip);
        assert_eq!(
            p(&["vm", "run", "--version", "--timeout-seconds", "600", "--vm", "linux"]).unwrap(),
            Command::VmRun {
                command: "--version".into(),
                timeout_seconds: Some(600),
                vm: Some(alas_client::VmGuest::Linux),
            }
        );
        assert_eq!(p(&["vm", "status"]).unwrap(), Command::VmStatus { vm: None });
        assert_eq!(
            p(&["visual", "show", "--title", "T", "--html-file", "v.html", "--presentation", "card"]).unwrap(),
            Command::VisualShow {
                title: "T".into(),
                html: "<p>from file</p>".into(),
                question: None,
                presentation: Some("card".into()),
                tool_call_id: None,
            }
        );
        assert_eq!(
            p(&[
                "visual", "show", "--title", "T", "--html", "<p>x</p>", "--question", "Pick",
                "--option", "a=First", "--option", "b=Second=2", "--multiple",
            ])
            .unwrap(),
            Command::VisualShow {
                title: "T".into(),
                html: "<p>x</p>".into(),
                question: Some(alas_client::VisualQuestion {
                    prompt: "Pick".into(),
                    options: vec![
                        alas_client::VisualOption { id: "a".into(), label: "First".into() },
                        alas_client::VisualOption { id: "b".into(), label: "Second=2".into() },
                    ],
                    allow_multiple: true,
                }),
                presentation: None,
                tool_call_id: None,
            }
        );
        for bad in [
            &["pr"][..],
            &["pr", "create", "--title", "T"],
            &["pr", "create", "--title", "T", "--body", "B", "--title", "U"],
            &["pr", "status", "--draft"],
            &["stack", "ship", "now"],
            &["vm", "run"],
            &["vm", "run", "ls", "--timeout-seconds", "601"],
            &["vm", "run", "ls", "--timeout-seconds", "soon"],
            &["vm", "status", "--vm", "windows"],
            &["visual", "show", "--title", "T"],
            &["visual", "show", "--title", "T", "--html", "x", "--html-file", "v.html"],
            &["visual", "show", "--title", "T", "--html", "x", "--option", "a=A"],
            &["visual", "show", "--title", "T", "--html", "x", "--question", "Q", "--option", "a"],
            &["visual", "show", "--title", "T", "--html-file", "missing.html"],
        ] {
            assert!(p(bad).is_err(), "{bad:?}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn preview_cli_parses_core_subcommands_and_defaults() {
        assert_eq!(
            parse(&s(&["preview", "list"]), Path::new("/b")).unwrap(),
            Command::Preview(alas_client::PreviewCommand::List)
        );
        assert_eq!(
            parse(
                &s(&["preview", "open", "--script-key", "web"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Open {
                url: None,
                script_key: Some("web".into())
            })
        );
        assert_eq!(
            parse(
                &s(&[
                    "preview",
                    "inspect",
                    "p1",
                    "--selector",
                    "button",
                    "--limit",
                    "10",
                ]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Inspect {
                preview_id: "p1".into(),
                selector: Some("button".into()),
                limit: 10
            })
        );
        assert_eq!(
            parse(&s(&["preview", "console", "p1"]), Path::new("/b")).unwrap(),
            Command::Preview(alas_client::PreviewCommand::Console {
                preview_id: "p1".into(),
                clear: false
            })
        );
    }

    #[test]
    fn preview_cli_validates_contract_bounds_and_exclusions() {
        assert!(
            parse(
                &s(&[
                    "preview",
                    "open",
                    "--url",
                    "http://localhost",
                    "--script-key",
                    "web",
                ]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&["preview", "inspect", "p1", "--limit", "0"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&["preview", "inspect", "p1", "--limit", "101"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&["preview", "type", "p1", "e1", &"x".repeat(10_001)]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(
            parse(
                &s(&["preview", "scroll", "p1", "100001", "0"]),
                Path::new("/b")
            )
            .is_err()
        );
        assert!(parse(&s(&["preview", "wait", "p1", "visible"]), Path::new("/b")).is_err());
        assert!(
            parse(
                &s(&["preview", "wait", "p1", "loaded", "--selector", "main"]),
                Path::new("/b")
            )
            .is_err()
        );
    }

    #[test]
    fn preview_cli_parses_capture_region_click_type_scroll_wait_and_cancel() {
        assert_eq!(
            parse(
                &s(&[
                    "preview", "capture", "p1", "--region", "1", "2", "300", "200",
                ]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Capture {
                preview_id: "p1".into(),
                target: alas_client::PreviewCaptureTarget::Region {
                    x: 1.0,
                    y: 2.0,
                    width: 300.0,
                    height: 200.0
                }
            })
        );
        assert_eq!(
            parse(
                &s(&["preview", "type", "p1", "e1", "hello", "--append"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Type {
                preview_id: "p1".into(),
                element_id: "e1".into(),
                text: "hello".into(),
                append: true
            })
        );
        assert_eq!(
            parse(
                &s(&[
                    "preview",
                    "wait",
                    "p1",
                    "visible",
                    "main",
                    "--timeout-ms",
                    "20000",
                ]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Wait {
                preview_id: "p1".into(),
                condition: alas_client::PreviewWaitCondition::Visible,
                selector: Some("main".into()),
                timeout_ms: 20_000
            })
        );
        assert!(matches!(
            parse(&s(&["preview", "click", "p1", "e1"]), Path::new("/b")).unwrap(),
            Command::Preview(alas_client::PreviewCommand::Click { .. })
        ));
        assert!(matches!(
            parse(
                &s(&["preview", "scroll", "p1", "-5", "10"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Scroll { .. })
        ));
        assert_eq!(
            parse(
                &s(&["preview", "resize", "p1", "390", "844"]),
                Path::new("/b")
            )
            .unwrap(),
            Command::Preview(alas_client::PreviewCommand::Resize {
                preview_id: "p1".into(),
                size: Some((390, 844)),
            })
        );
        assert_eq!(
            parse(&s(&["preview", "resize", "p1", "--fill"]), Path::new("/b")).unwrap(),
            Command::Preview(alas_client::PreviewCommand::Resize {
                preview_id: "p1".into(),
                size: None,
            })
        );
        for args in [
            vec!["preview", "resize", "p1"],
            vec!["preview", "resize", "p1", "390"],
            vec!["preview", "resize", "p1", "199", "844"],
            vec!["preview", "resize", "p1", "390", "4097"],
        ] {
            assert!(parse(&s(&args), Path::new("/b")).is_err());
        }
        assert!(matches!(
            parse(&s(&["preview", "cancel", "p1"]), Path::new("/b")).unwrap(),
            Command::Preview(alas_client::PreviewCommand::Cancel { .. })
        ));
    }

    #[test]
    fn ao_detected_from_argv0() {
        assert!(is_ao("/usr/local/bin/ao"));
        assert!(!is_ao("/usr/local/bin/alas"));
    }
}
