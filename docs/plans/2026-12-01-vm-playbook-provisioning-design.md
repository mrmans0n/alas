# Worktree VM provisioning with Ansible playbooks: design

Date: 2026-12-01

Baseline: `nacho/linux-base` (2cd250cdd, "feat(vm): add project-specific Linux
VM bases") lands first. This design assumes its per-guest `ProjectVMBaseStore`,
`ProjectVMBaseWindow.Target(projectID:guest:)`, `vmSource(worktreeID:guest:)`
and `linux:project-draft:<uuid>` draft ids, and replaces only the guest setup
script parts that branch keeps.

## Problem

A project has one guest setup script: `.alas/vm-setup.sh`, or the per-user
`ProjectConfig.vmGuestSetupScript`. Alas sends the same text to every guest:
the macOS helper runs it with `/bin/zsh -lc` (`VMGuestService.swift`), the
Linux helper with `/bin/bash -lc` (`alas-vm-guest-linux/src/runner.rs`). A repo
with both guests, like Alas itself, has to write one script that parses in
both shells and branches on `uname` for everything else.

The run path also limits what the script can do:

- A run is capped at 600 seconds (`VMFirstBootSetup.scriptTimeoutSeconds`, and
  both helpers clamp to it). Installing Xcode or Homebrew takes longer.
- Output comes back once, at the end, as the last 256 KiB per stream. The VM
  tab can't show progress.
- PATH and cwd come from the helper process plus whatever the login shell
  sources.
- A project base draft has no worktree share, so the script can't read repo
  files there.

There is also no place for steps that need a person, such as signing in to
GitHub or an Apple Account, and those must not end up on a disk that later VMs
clone.

## Decisions

- Each guest OS gets its own Ansible playbook, run inside the guest against
  `localhost` with the local connection. Both are optional.
- The guest setup script is removed: `.alas/vm-setup.sh`, the per-user script
  field, and the project settings editor. Alas tells a user who had a per-user
  script once, and keeps its text until they dismiss the notice.
- Ansible reaches the guest through a pinned `uv`. The host downloads it,
  checks its SHA-256, and stages it; in the guest, `uv` installs a pinned Python
  and a hash-locked ansible-core. The golden images don't change.
- Sign-in steps are declared in `.alas/config.json`, run after the clean point
  in each worktree VM, and never in a project base draft. They are phase 2 of
  this work.

## Repo layout

```text
.alas/vm/
  macos.yml           # macOS entry playbook
  linux.yml           # Linux entry playbook
  macos.local.yml     # optional, per user, replaces macos.yml (gitignore it)
  linux.local.yml     # optional, per user, replaces linux.yml (gitignore it)
  requirements.yml    # optional Ansible Galaxy collections
  ansible.cfg         # optional
  roles/, files/, …   # anything the playbooks include
```

`*.local.yml` follows `.alas/shepherd.local.md`: the local file replaces the
committed one for that user alone. A guest with neither file has no playbook,
and its VMs go straight to the clean point as a VM without a script does today.

Alas reads the tree from the project's primary checkout, the same rule
`repoVMDefaults(for:)` applies today, so every worktree of a project gets the
same base. Remote projects read nothing.

### The playbook source for one guest

`VMPlaybookSource.resolve(checkout:guest:)` in AlasCore returns the files one
guest's run uses, or why it has none:

- The entry is `<os>.local.yml` if it exists, else `<os>.yml`, else none.
- Every other regular file under `.alas/vm/` is included, except the other
  guest's entry files and `.DS_Store`. A change to `linux.yml` therefore leaves
  the macOS fingerprint alone; a change to a shared role changes both.
- Files are confined to `.alas/vm/` with the rule
  `RepoConfigStore.confinedRegularFile` already applies: a symlink that
  resolves outside the directory, or anything that isn't a regular file, makes
  the source invalid rather than silently dropped.
- Limits: 2,000 files and 16 MiB in total. Over either limit the source is
  invalid.

The result is `.none`, `.invalid(reason)` or `.playbook(entry, files,
fingerprint)`. An invalid source blocks provisioning for that guest and is
shown in project settings and the VM tab. It never falls back to "no
playbook", which would publish a base that skipped the user's setup.

### Fingerprint

The fingerprint replaces `VMCleanPoint.scriptHash(_:)`. It is a lowercase hex
SHA-256 over:

1. a format tag (`alas-vm-playbook-v1`) and the guest OS,
2. the runner pins: uv version, Python version, and the SHA-256 of the bundled
   ansible-core requirements file,
3. each included file in byte order of its relative path: the path, a NUL, its
   byte length, its bytes. The entry file is recorded under its role name
   (`entry`) plus its real name, so moving the same content from `macos.yml`
   to `macos.local.yml` still changes the fingerprint.

Bumping a runner pin therefore invalidates every template and marks saved
bases as out of date, which is the point of including it.

## Runner

### Pins

One Swift source file in the app pins:

- `uv` release version and the SHA-256 of `uv-aarch64-apple-darwin.tar.gz` and
  `uv-aarch64-unknown-linux-musl.tar.gz`,
- the Python version `uv` installs,
- `Alas/Resources/VMProvision/requirements.txt`: ansible-core and its
  dependencies, with `--hash` lines, installed with `--require-hashes`.

Exact versions are chosen in the implementation plan. They change only
deliberately, in their own commit.

### Host cache

The host downloads each `uv` archive once into
`~/Library/Caches/Alas/VMProvision/uv-<version>/<target>/`, checks the
SHA-256 before extracting, and reuses it. A failed download or a hash mismatch
fails the run with that message; nothing unverified is staged.

### Staging

For each run, the host creates
`<transfer>/.alas-provision/<run-id>/` in the VM's transfer directory, which
both worktree VMs and project base drafts have (macOS guest path
`/Volumes/My Shared Files/transfer`, Linux `/mnt/alas/transfer`). It copies:

- the resolved files, laid out as under `.alas/vm/`,
- the `uv` binary for the guest,
- `requirements.txt`,
- `provision.sh`, a POSIX `sh` launcher owned by Alas,
- `inventory.ini` and `alas-vars.yml` (below).

The guest reads the playbooks from there, so the run never depends on the
worktree share. The transfer directory lives on the host, not on the guest
disk, so none of it ends up in a clean point, template or base.

A project base draft stages from a snapshot, not the live checkout: when the
draft is prepared, Alas copies the resolved files into the draft's slot and
records their fingerprint, the way the draft records `script` today. Retry
runs that snapshot, so a draft's result always matches its recorded
fingerprint.

### What the launcher runs

The host starts the run through the guest helper with one fixed command,
`/bin/sh '<guest run dir>/provision.sh' --start`. It parses the same way in
zsh and bash. `--start` detaches the real run under `nohup`, redirects all
output to `log`, writes the run's process group to `pgid`, and returns.

The detached run:

1. sets its own environment rather than sourcing a login shell: `HOME`, a
   fixed `PATH` per guest (macOS starts with `/opt/homebrew/bin` and
   `/opt/homebrew/sbin`), `LANG=C.UTF-8` on Linux and `en_US.UTF-8` on macOS
   (ansible-core refuses non-UTF-8 locales), `ANSIBLE_NOCOLOR=1`,
   `ANSIBLE_RETRY_FILES_ENABLED=0`, and `ANSIBLE_CONFIG` pointing at the staged
   `ansible.cfg` when there is one. Ansible ignores an `ansible.cfg` in a
   world-writable cwd, and the share may present as one, so the explicit path
   is required.
2. installs Python and ansible-core with `uv` into
   `~/.local/share/alas-provision/<runner pins hash>/` in the guest, unless that
   environment already exists. It lives on the guest disk, so a base built
   from this VM carries it and later runs skip the download.
3. installs `requirements.yml` collections, if any, with `ansible-galaxy
   collection install -r` into the same directory. Collection versions are
   whatever that file pins; Alas doesn't lock them.
4. runs `ansible-playbook -i inventory.ini -e @alas-vars.yml <entry>` from the
   staged directory.
5. writes the exit status to `exit.tmp` and renames it to `exit`.

`inventory.ini` holds one host, `localhost ansible_connection=local
ansible_python_interpreter=<venv python>`.

`alas-vars.yml` gives playbooks:

| Variable | Value |
|---|---|
| `alas_guest_os` | `macos` or `linux` |
| `alas_context` | `worktree` or `project_base` |
| `alas_transfer_dir` | guest path of the transfer share |
| `alas_worktree_dir` | guest path of the worktree share; undefined in a project base draft |
| `alas_project_name` | the project's display name |
| `ansible_become_password` | macOS only: the fixed `alas` account password from `VMGuestProvisioning` |

On Linux the `alas` user already has passwordless sudo, so `become` needs no
password. The macOS password isn't a secret: it is the documented password of
the golden's account.

### Watching the run

The transfer directory is a host directory, so the host reads `log` and `exit`
directly, once a second, without a helper protocol change. From `log` it shows
the last `TASK [...]` line as the current step and keeps the tail for the VM
tab; "Show log" opens the full file in Alas.

Outcomes map onto `VMFirstBootSetup.Outcome` as today:

- `exit` is `0`: succeeded; Alas takes the clean point and publishes the
  template with the fingerprint.
- `exit` is non-zero: `scriptFailed(exitCode:)`. The failure callout shows the
  last `fatal:` and `FAILED!` lines from the log.
- The VM stops, or the user takes it over: `interrupted`, as now. On takeover
  Alas first kills the run's process group through the helper, using `pgid`.
- Two hours without an `exit` file: Alas kills the process group and reports a
  timeout (`scriptFailed(exitCode: nil)`).

"Stop" in the VM tab kills the process group and reports `interrupted`.

## Lifecycle changes

The flow keeps its shape. What changes is the value it carries: today the
script text, after this change the playbook source for the VM's guest.

- `AppState.vmGuestSetupScript(recordID:)` and
  `effectiveVMGuestSetupScript(for:)` become
  `vmPlaybookSource(for: project, guest:)`, resolved for the VM's own guest. A
  macOS VM and a Linux VM of the same worktree resolve different sources.
- `VMFirstBootSetup.runScript` becomes a `runPlaybook` seam with the same
  outcome mapping. `scriptTimeoutSeconds` goes away.
- `vmSetupScriptSucceeded`, `VMCleanPoint.setupScriptHash`,
  `VMTemplate.setupScriptHash` and `ProjectVMBaseStore.Provenance.scriptHash`
  become `playbookFingerprint`. `projectVMOwner` returns the fingerprint for the
  guest being cloned, so `matchingTemplate` only matches that guest's playbook.
- `ProjectVMBaseStore.Draft.script` becomes a `playbook` snapshot (directory
  in the draft slot plus fingerprint). `prepareProjectDraft(projectID:guest:
  script:mode:)` takes the resolved source instead of a script.
- The VM tab's "The setup script changed" state compares fingerprints for that
  VM's guest only.

### Records written before this change

- Clean points and templates with a `setupScriptHash` key decode with no
  fingerprint. Existing VMs keep working; one in a project that now has a
  playbook shows the existing "setup changed" state. Old templates never match
  and are overwritten by the next publish.
- Saved bases decode with no fingerprint and stay usable. Project settings
  shows "prepared before this playbook" when the guest has one.
- A draft with a `script` and no snapshot that hasn't finished setup is marked
  failed with "Prepared with a guest setup script, which Alas no longer runs.
  Discard it and prepare a new draft." A ready draft can still be saved.

## Sign-in handoff (phase 2)

### Declaring steps

`.alas/config.json` gains `vmSignIn`, decoded tolerantly like `mcpServers`:

```json
{
  "version": 1,
  "vmSignIn": {
    "macos": [
      {
        "id": "github",
        "title": "GitHub CLI",
        "check": "gh auth status",
        "instructions": "Open Terminal and run gh auth login."
      },
      { "id": "xcode-account", "title": "Apple Account in Xcode", "instructions": "Xcode › Settings › Accounts." }
    ],
    "linux": [
      { "id": "github", "title": "GitHub CLI", "check": "gh auth status", "instructions": "Run gh auth login." }
    ]
  }
}
```

- `id` and `title` are required; an entry without them, or with an `id`
  repeated within its guest, is dropped.
- `check` is optional. Alas runs it through the helper in that guest's shell,
  with a 30 second timeout. It runs on one OS only, so the zsh and bash split
  doesn't matter here. Exit 0 means signed in.
- A step without `check` is done when the user clicks "Mark as done".

Sign-in steps are not part of the playbook fingerprint: they don't change the
base.

### When steps run

Sign-in starts after the clean point, in each worktree VM:

1. Provisioning succeeds, Alas takes the clean point (and publishes the
   template), and the VM starts again.
2. Alas runs every check. If all steps are done, the VM is ready.
3. Otherwise the VM is waiting for sign-in. Alas posts a notification, flags
   the worktree for attention, and the VM tab lists the pending steps with
   their instructions, "Check again" and, for steps without a check, "Mark as
   done". The user signs in on the VM screen.
4. Checks run again on every VM start, because tokens expire.

Project base drafts skip sign-in. The base window says that sign-in steps run
in each worktree VM, not in the base, so credentials never reach a disk other
VMs clone.

### State

- A pure reducer in AlasCore, `VMSignInStatus.evaluate(steps:checkResults:
  confirmed:)`, produces `ready`, `waiting([step])` or `checking`. Changes to
  steps in `config.json` take effect on the next evaluation.
- Manual confirmations persist per VM in `sign-in.json` in the VM bundle.
  Reset to the clean point and Reset from scratch delete it with the disk, so
  a reset VM asks again.
- Agents aren't blocked. `vm_status` reports `sign_in: { state, pending: [{ id,
  title }] }` so an agent can tell the user what is missing instead of failing
  in an unauthenticated tool.

## Removing the guest setup script

Removed:

- `RepoConfig.vmSetupScriptPath`, `RepoConfigStore.vmSetupScript(checkout:)`,
  `maxVMSetupScriptBytes`.
- The "Guest setup script" editor in `NewProjectDialog`, the
  `guestSetupScript` parameters of `ProjectsManager`, and
  `repoVMDefaults(for:).guestSetupScript`.

Notices, so nobody's setup disappears silently:

- `ProjectConfig.vmGuestSetupScript` stays decoded and encoded under the same
  key until the user dismisses it. Project settings shows "Alas no longer runs
  your guest setup script. Move it into `.alas/vm/macos.local.yml` or
  `linux.local.yml`" with "Copy script" and "Dismiss". Dismiss clears the field.
  Nothing runs it.
- A repo that still has `.alas/vm-setup.sh` gets a note in project settings
  that the file is ignored. Alas only checks whether the file exists.

## Project settings

The Worktree VMs section, already per guest on `nacho/linux-base`, shows per
guest:

- the playbook in use: `.alas/vm/macos.yml`, `macos.local.yml (only you)`, or
  "No playbook",
- an invalid source's reason,
- "Open" for the entry file,
- the existing "Customize … base…" button and base status, with the fingerprint
  comparison replacing the script hash comparison.

## Failure handling

| Failure | Result |
|---|---|
| Source invalid (escaping symlink, over limits) | No run. Project settings and VM tab show the reason. No clean point or template. |
| `uv` download fails or hash mismatch | Run fails before staging, with that message. "Run again" retries. |
| Guest has no network | `uv` or `ansible-galaxy` fails; the log says why; normal failure callout. |
| Playbook task fails | `scriptFailed(exitCode)` with the last fatal lines; "Run again" or "Skip and save clean point" as today. |
| Run passes two hours | Process group killed, reported as a timeout failure. |
| VM stops or is taken over | `interrupted`; the next start provisions again. |
| Sign-in check times out | That step stays pending; the tab says the check timed out. |

## Testing

Following the repo's testing policy:

- AlasCore, `VMPlaybookSource`: one parameterized test over edits (other
  guest's entry, shared role, local override added, entry renamed) asserting
  which fingerprints change; one for confinement and limits making the source
  invalid.
- AlasCore, run log parsing: current task and failure lines from captured
  ansible-core output, parameterized over success, task failure and a
  `uv` failure.
- AlasCore, `VMSignInStatus.evaluate`: parameterized over check results and
  confirmations, including a step removed from config.
- AlasCore, `RepoConfig`: extend the existing tolerant-decoding test with
  `vmSignIn` entries that should be dropped.
- App: update the existing `VMFirstBootSetup` and `ProjectVMBaseStore` tests
  for the playbook seam and snapshot; delete the script-text cases.
- No automated test runs Ansible in a VM. `docs/manual-test.md` gets a
  section: a test repo with a macOS playbook that installs a Homebrew package
  and a Linux one that installs an apt package. The section covers watching
  progress, stopping a run, a failing task, template reuse on the next
  worktree, a project base per guest, and the `gh auth status` sign-in flow.

## Docs

- README "Worktree VMs": replace the `.alas/vm-setup.sh` paragraph with the
  layout above, a minimal `macos.yml` and `linux.yml`, the variables table, and
  the `*.local.yml` gitignore advice. Add `vmSignIn`.
- CHANGELOG: one entry for playbooks and the script's removal, one for sign-in
  steps.

## Phases

1. Playbook provisioning: source and fingerprint, runner and staging, lifecycle
   and project base drafts, settings UI, script removal and notices, docs.
2. Sign-in handoff: `vmSignIn` decoding, reducer, checks after the clean
   point, VM tab checklist, notification, `vm_status`, docs.

## Risks to settle early in the implementation

- Both helpers put each run in its own process group. Before relying on
  `nohup`, confirm neither kills that group when the starting command exits
  normally (the Linux runner waits 500 ms for lingering pipes). If one does,
  the launcher has to start a new session: `setsid` on Linux, and on macOS,
  which has no `setsid` command, `/usr/bin/perl -MPOSIX -e 'POSIX::setsid()'`.
- Homebrew's installer asks for sudo. The README example has to show a
  playbook that installs it non-interactively with the known password, and the
  manual test must prove it on a fresh macOS golden.
- The first run in a project downloads Python and ansible-core in the guest.
  Templates and bases carry the environment, so later VMs skip it, but the
  first VM of each guest is slower than a short script was.
