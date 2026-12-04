require "yaml"

workflow_path = File.expand_path("../../../.github/workflows/build.yml", __dir__)
workflow = YAML.safe_load(File.read(workflow_path), aliases: true)
jobs = workflow.fetch("jobs")

# Path filters: pushes and PRs that only touch documentation or agent config
# skip the workflow. Both events must agree, and everything CI actually
# builds, tests, or reads must still trigger a run.
triggers = workflow.fetch(true) # YAML parses the bare `on` key as a boolean.
push_paths = triggers.fetch("push").fetch("paths")
pr_paths = triggers.fetch("pull_request").fetch("paths")
raise "push and pull_request must use the same path filter" unless push_paths == pr_paths
raise "path filter must start by including everything" unless push_paths.first == "**"
raise "path filter must not combine paths with paths-ignore" if
  triggers.fetch("push").key?("paths-ignore") || triggers.fetch("pull_request").key?("paths-ignore")

# GitHub evaluates patterns in order; the last match decides.
triggers_run = lambda do |file|
  push_paths.reduce(false) do |matched, pattern|
    negated = pattern.start_with?("!")
    glob = negated ? pattern[1..] : pattern
    File.fnmatch(glob, file, File::FNM_DOTMATCH) ? !negated : matched
  end
end

[
  ".github/workflows/build.yml",
  "project.yml",
  "Alas/Resources/Info.plist",
  "AlasTests/GitServiceTests.swift",
  "AlasCLI/Cargo.lock",
  "ThirdParty/treesitter-pack/src/lib.rs",
  "scripts/ci_swift_tests.py",
  "scripts/tests/alas-build/run.sh",
  ".alas/scripts/build.sh",
  ".alas/hooks/worktree-create.sh",
  ".alas/vm/linux.yml",
  ".swiftformat",
  ".gitmodules"
].each do |file|
  raise "#{file} must trigger CI" unless triggers_run.call(file)
end

[
  "README.md",
  "CHANGELOG.md",
  "AGENTS.md",
  "docs/swift-ci.md",
  "docs/plans/2026-09-17-repo-local-config-design.md",
  "LICENSE",
  "art/alas-acp.png",
  "assets/scout-icon.svg",
  "renovate.json",
  ".agents/skills/lassie/SKILL.md",
  ".claude/skills/lassie/SKILL.md",
  ".alas/icon.png",
  ".github/workflows/release.yml",
  ".github/workflows/ios-release.yml",
  ".github/workflows/nightly.yml",
  ".github/workflows/update-cask.py"
].each do |file|
  raise "#{file} must not trigger CI" if triggers_run.call(file)
end

swift_job = jobs.fetch("build-test")
bounded_step_minutes = swift_job.fetch("steps").sum { |step| step.fetch("timeout-minutes", 0) }
# Reserve time for checkout, tools, caches, and other preparation steps.
raise "build-test timeout must cover its sequential steps plus 30 minutes of preparation" unless
  swift_job.fetch("timeout-minutes") >= bounded_step_minutes + 30

workers = jobs.fetch("swift-tests")
raise "workers must queue only after the builder finishes" unless workers["needs"] == "build-test"
raise "shard failures must not cancel sibling diagnostics" unless workers.dig("strategy", "fail-fast") == false
raise "three balanced test workers are required" unless workers.dig("strategy", "matrix", "shard") == [1, 2, 3]
builder_steps = swift_job.fetch("steps")
all_steps = jobs.values.flat_map { |job| job.fetch("steps", []) }

# Work that needs nothing from the app build runs beside it, never before it.
off_critical_path = %w[alas-core-tests ios-and-harnesses]
off_critical_path.each do |name|
  job = jobs.fetch(name) { raise "missing #{name} job" }
  raise "#{name} must not wait for another job: it would lengthen the critical path" if job.key?("needs")
  raise "#{name} must run on the Xcode runner" unless job["runs-on"] == "xcode-27"
  raise "#{name} must bound its own runtime" unless job.fetch("timeout-minutes", 0).between?(1, 60)
  raise "#{name} must not prompt for git credentials" unless
    job.dig("env", "GIT_TERMINAL_PROMPT") == "0" && job.dig("env", "GIT_ASKPASS") == "/usr/bin/true"
end
raise "build-test must not wait for jobs that do not feed its build" if swift_job.key?("needs")

core_steps = jobs.fetch("alas-core-tests").fetch("steps")
core_git = core_steps.find { |step| step["name"] == "Configure git for tests" }&.fetch("run", "").to_s
[
  'git config --global user.email "ci@alas.invalid"',
  'git config --global credential.helper ""',
  "git config --global maintenance.auto false",
  "git config --global gc.auto 0"
].each do |line|
  raise "AlasCore git tests need `#{line}`" unless core_git.lines.map(&:strip).include?(line)
end
core_resolve = core_steps.find { |step| step["name"] == "Resolve AlasCore dependencies" }
raise "AlasCore dependency resolution must use the bounded acquisition retry helper" unless
  core_resolve&.fetch("run", "") ==
    "scripts/retry-ci-acquisition.sh swift package resolve --package-path Packages/AlasCore --disable-automatic-resolution --skip-update"
core_test = core_steps.find { |step| step["name"] == "Test AlasCore" }
raise "AlasCore tests must run once, under the stall watchdog, without implicit dependency resolution" unless
  core_test&.fetch("id", "") == "alas-core-tests" &&
  core_test&.fetch("run", "") ==
    "scripts/run-with-stall-watchdog.sh 600 --buffer-output --log-file \"$RUNNER_TEMP/alas-core-tests.log\" swift test --package-path Packages/AlasCore --disable-automatic-resolution --skip-update" &&
  jobs.reject { |name, _| name == "alas-host-linux" }.values.flat_map { |job| job.fetch("steps", []) }
    .count { |step| step.fetch("run", "").include?("swift test --package-path Packages/AlasCore") } == 1 &&
  core_steps.index(core_resolve) < core_steps.index(core_test)
core_log_upload = core_steps.find { |step| step["name"] == "Upload AlasCore failure log" }
raise "AlasCore failures must retain their complete buffered log" unless
  core_log_upload&.fetch("if", "") == "${{ failure() && steps.alas-core-tests.outcome == 'failure' }}" &&
  core_log_upload&.fetch("uses", "") == "actions/upload-artifact@v7" &&
  core_log_upload&.dig("with", "name") == "alas-core-test-log-${{ github.run_attempt }}" &&
  core_log_upload&.dig("with", "path") == "${{ runner.temp }}/alas-core-tests.log" &&
  core_log_upload&.dig("with", "if-no-files-found") == "error"
harness_steps = jobs.fetch("ios-and-harnesses").fetch("steps")
ios_build = harness_steps.find { |step| step["name"] == "Build the iOS app" }
raise "CI must build the iOS app once" unless
  ios_build&.fetch("run", "")&.include?("xcodebuild -project AlasMobile.xcodeproj -scheme AlasMobile") &&
  all_steps.count { |step| step.fetch("run", "").include?("AlasMobile.xcodeproj") } == 1
raise "test plan must assign three shards" unless builder_steps.any? do |step|
  step["run"] == "python3 scripts/ci_swift_tests.py plan --shard-count 3"
end
publish = builder_steps.index { |step| step["name"] == "Upload compiled Swift test products" }
raise "builder must publish compiled products" unless publish
raise "builder must not execute test batches" if builder_steps.any? { |step| step.fetch("run", "").match?(/--lane|run-shard/) }
worker_steps = workers.fetch("steps")
raise "workers must not reserve runners waiting for products" if worker_steps.any? { |step| step.fetch("run", "").include?("wait-products") }
raise "builder must expose the attempt that published its artifacts" unless
  swift_job.dig("outputs", "artifact-attempt") == "${{ github.run_attempt }}"
raise "workers must download the products of the builder's attempt, even on a partial re-run" unless worker_steps.any? do |step|
  step.fetch("uses", "").start_with?("actions/download-artifact@") &&
    step.dig("with", "name") == "swift-test-products-${{ needs.build-test.outputs.artifact-attempt }}"
end
raise "workers must execute both lanes assigned to their shard" unless worker_steps.any? do |step|
  step["run"] == "python3 scripts/ci_swift_tests.py run-shard --shard ${{ matrix.shard }}"
end
package_products = builder_steps.find { |step| step["name"] == "Package compiled Swift test products" }
validate_products = worker_steps.find { |step| step["name"] == "Restore and validate compiled test products" }
package_run = package_products&.fetch("run", "").to_s
validate_run = validate_products&.fetch("run", "").to_s
builder_fingerprint = package_run.match(/\{\n(?<body>.*?)\n\} > \.build\/xcode\/test-artifact\/toolchain\.txt/m)
worker_fingerprint = validate_run.match(/\{\n(?<body>.*?)\n\} > \.build\/xcode\/test-artifact\/current-toolchain\.txt/m)
[builder_fingerprint, worker_fingerprint].each do |fingerprint|
  lines = fingerprint&.named_captures&.fetch("body", "").to_s.lines.map(&:strip).reject(&:empty?)
  raise "compiled-product compatibility fingerprints must contain only exact Xcode and architecture" unless
    lines == ["xcodebuild -version", "uname -m"]
end
raise "compiled products must archive the builder macOS version separately from the compatibility fingerprint" unless
  package_run.match?(/tar -czf \.build\/xcode\/swift-test-products\.tgz \\\n\s+-C \.build\/xcode \\\n\s+DerivedData\/Build\/Products \\\n\s+test-artifact\/toolchain\.txt \\\n\s+test-artifact\/os-version\.txt(?:\n|\z)/)
package_os_version_sources = package_run.lines.map(&:strip).select do |line|
  line.include?("os-version.txt") || line.include?("sw_vers")
end
raise "the builder macOS version must come from sw_vers -productVersion exactly once" unless package_os_version_sources == [
  'sw_vers -productVersion > .build/xcode/test-artifact/os-version.txt',
  'test-artifact/os-version.txt'
]
strict_diff = "diff -u .build/xcode/test-artifact/toolchain.txt .build/xcode/test-artifact/current-toolchain.txt"
raise "Xcode or architecture mismatches must remain fatal under errexit" unless
  validate_run.lines.map(&:strip).each_cons(2).include?(["set -e", strict_diff])
os_warning = validate_run.match(/if \[\[ "\$builder_os_version" != "\$runner_os_version" \]\]; then\n(?<body>.*?)\nfi/m)
raise "workers must warn, not fail, when only the macOS runner image version changes" unless
  os_warning&.named_captures&.fetch("body", "").to_s.lines.map(&:strip) == [
    'echo "::warning title=macOS runner image mismatch::Compiled on macOS $builder_os_version; running on macOS $runner_os_version. Xcode and architecture match, continuing."'
  ]
os_version_lines = validate_run.lines.map(&:strip).select do |line|
  line.include?("builder_os_version") || line.include?("runner_os_version")
end
raise "macOS runner image differences must only be read, compared, and warned about" unless os_version_lines == [
  'builder_os_version="$(cat .build/xcode/test-artifact/os-version.txt)"',
  'runner_os_version="$(sw_vers -productVersion)"',
  'if [[ "$builder_os_version" != "$runner_os_version" ]]; then',
  'echo "::warning title=macOS runner image mismatch::Compiled on macOS $builder_os_version; running on macOS $runner_os_version. Xcode and architecture match, continuing."'
]
os_version_sources = validate_run.lines.map(&:strip).select do |line|
  line.include?("os-version.txt") || line.include?("sw_vers")
end
raise "workers must not use the macOS version sources for another fatal check" unless os_version_sources == [
  'builder_os_version="$(cat .build/xcode/test-artifact/os-version.txt)"',
  'runner_os_version="$(sw_vers -productVersion)"'
]
build_commands = jobs.values.flat_map { |job| job.fetch("steps", []) }.count do |step|
  step.fetch("run", "").lines.any? { |line| line.strip == "build-for-testing" }
end
raise "compile the application only once" unless build_commands == 1
restore = builder_steps.find { |step| step["id"] == "compilation-cache" }
save = builder_steps.find { |step| step["name"] == "Save compilation cache" }
build = builder_steps.find { |step| step["name"] == "Build for testing" }
raise "compilation cache must not restore DerivedData or test products" unless
  restore&.dig("with", "path") == ".build/xcode/CompilationCache.noindex"
raise "save and restore must use the same compilation cache" unless
  save&.dig("with", "path") == restore.dig("with", "path") &&
  save.dig("with", "key") == "${{ steps.compilation-cache.outputs.cache-primary-key }}"
key = restore.fetch("with").fetch("key")
prefixes = restore.fetch("with").fetch("restore-keys").lines.map(&:strip)
raise "cache fallback must retain all compatibility inputs" unless
  prefixes == [key.delete_suffix("${{ github.sha }}"), "swift-cas-v1-${{ runner.os }}-${{ runner.arch }}-"] &&
  ["runner.os", "runner.arch", ".xcode-compilation-cache-toolchain", "project.yml",
   "Package.resolved"].all? { |input| key.include?(input) } &&
  !key.include?(".github/workflows/build.yml")
raise "compiler must use the restored CAS and emit reuse evidence" unless
  build.fetch("run").include?('COMPILATION_CACHE_CAS_PATH="$GITHUB_WORKSPACE/.build/xcode/CompilationCache.noindex"') &&
  build.fetch("run").include?("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES")
raise "retain build evidence even after compiler failure" unless builder_steps.any? do |step|
  step["if"] == "always()" && step.dig("with", "path") == ".build/xcode/build-metrics"
end
%w[Upload\ Swift\ build\ measurements Upload\ compact\ Swift\ build\ summary].each do |name|
  step = builder_steps.find { |candidate| candidate["name"] == name }
  raise "#{name} must not fail the build when optional telemetry upload fails" unless
    step && step["continue-on-error"] == true
end
%w[Upload\ Swift\ test\ plan Upload\ compiled\ Swift\ test\ products].each do |name|
  uploads = builder_steps.select { |candidate| candidate["name"] == name }
  raise "#{name} must remain a required artifact upload" unless
    !uploads.empty? && uploads.all? { |step| step.dig("with", "if-no-files-found") == "error" }
end
plan_uploads = builder_steps.select { |step| step["name"]&.start_with?("Upload Swift test plan") }
plan_upload = plan_uploads[0]
plan_fallback = plan_uploads[1]
raise "the test plan must have one fatal fallback upload after an initial failure" unless
  plan_uploads.length == 2 &&
  plan_upload["id"] == "upload-swift-test-plan" && plan_upload["continue-on-error"] == true &&
  plan_fallback["if"] == "${{ steps.upload-swift-test-plan.outcome == 'failure' }}" &&
  plan_fallback["continue-on-error"] != true && plan_fallback.dig("with", "overwrite") == true &&
  plan_upload["uses"] == "actions/upload-artifact@v7" &&
  plan_fallback["uses"] == plan_upload["uses"] &&
  plan_fallback.dig("with", "name") == plan_upload.dig("with", "name") &&
  plan_fallback.dig("with", "path") == plan_upload.dig("with", "path") &&
  plan_fallback.dig("with", "retention-days") == plan_upload.dig("with", "retention-days") &&
  plan_fallback.dig("with", "if-no-files-found") == "error" &&
  builder_steps.index(plan_fallback) > builder_steps.index(plan_upload)
product_upload = builder_steps.find { |step| step["name"] == "Upload compiled Swift test products" }
raise "compiled test products must remain a fatal required upload" unless
  product_upload && product_upload["continue-on-error"] != true &&
  product_upload.dig("with", "if-no-files-found") == "error"
audit = jobs.fetch("swift-coverage")
audit_download = audit.fetch("steps").find { |step| step.dig("with", "pattern") }
raise "coverage audit must download compact reports, not diagnostic bundles" unless
  audit_download&.dig("with", "pattern") == "swift-test-reports-*"
raise "coverage report download must remain fatal" if audit_download["continue-on-error"] == true
audit_reconcile = audit.fetch("steps").find { |step| step["name"] == "Reconcile Swift coverage and publish timings" }
audit_require = audit.fetch("steps").find { |step| step["name"] == "Require every Swift job to succeed" }
raise "coverage reconciliation and upstream-result checks must remain fatal" unless
  audit_reconcile && audit_reconcile["continue-on-error"] != true &&
  audit_require && audit_require["if"] == "always()" && audit_require["continue-on-error"] != true
[workers].each do |job|
  reports = job.fetch("steps").find { |step| step.dig("with", "name")&.start_with?("swift-test-reports-") }
  raise "each lane must publish reports even after failure" unless
    reports && reports["if"] == "always()" && reports["continue-on-error"] != true &&
      reports.dig("with", "path") == ".build/xcode/results/*.report.json"
  raise "a re-run shard must replace its earlier report so the audit sees every shard once" unless
    reports.dig("with", "name") == "swift-test-reports-${{ matrix.shard }}" && reports.dig("with", "overwrite") == true
  raise "keep full result bundles for diagnosis" unless job.fetch("steps").any? do |step|
    step["if"] == "always()" && step.dig("with", "name")&.start_with?("swift-test-results-")
  end
end
raise "run timing inspection requires read-only Actions access" unless audit.dig("permissions", "actions") == "read"
gated_jobs = ["build-test", "swift-tests", *off_critical_path].sort
raise "audit must run even if any Swift lane fails" unless audit["if"] == "always()" && audit["needs"].sort == gated_jobs
# main has no required checks, so the audit is the gate: every gated job's result must fail it.
gated_results = audit_require.fetch("env", {}).select { |_, value| value.match?(/\A\$\{\{ needs\.[\w-]+\.result \}\}\z/) }
raise "audit must fail when any gated job does not succeed" unless
  gated_results.values.map { |value| value[/needs\.([\w-]+)\.result/, 1] }.sort == gated_jobs &&
  gated_results.keys.all? { |variable| audit_require.fetch("run").lines.map(&:strip).include?("test \"$#{variable}\" = success") }

expected_runners = {
  "ci-workflow-contract" => "ubuntu-26.04",
  "rust-tests" => "${{ matrix.os || 'ubuntu-26.04' }}",
  "remote-web-tests" => "ubuntu-26.04",
  "alas-host-linux" => "${{ matrix.runner }}"
}

expected_runners.each do |name, runner|
  job = jobs.fetch(name) { raise "missing #{name} job" }
  raise "#{name} must run on #{runner}" unless job["runs-on"] == runner
end

rust_job = jobs.fetch("rust-tests")
matrix = rust_job.dig("strategy", "matrix")
projects = matrix.fetch("include").map { |entry| [entry.fetch("project"), entry.fetch("toolchain"), entry.fetch("os", "ubuntu-26.04")] }
# The helper also runs on macOS SSH hosts, where it supervises plugin processes differently.
raise "rust-tests must cover every first-party Rust project with its declared toolchain, the helper on macOS too" unless projects == [
  ["AlasCLI", "1.98.1", "ubuntu-26.04"],
  ["AlasHelper", "1.98.1", "ubuntu-26.04"],
  ["AlasHelper", "1.98.1", "xcode-27"],
  ["ThirdParty/treesitter-pack", "1.97.1", "ubuntu-26.04"]
]

rust_command = rust_job.fetch("steps").find { |step| step["name"] == "Run locked Rust tests" }
raise "rust-tests must run cargo test --locked" unless rust_command&.fetch("run", "")&.include?("rustup run ${{ matrix.toolchain }} cargo test --locked")

linux_job = jobs.fetch("alas-host-linux")
linux_runners = linux_job.dig("strategy", "matrix", "include").map { |entry| [entry.fetch("arch"), entry.fetch("runner")] }
raise "alas-host-linux must build on both Linux architectures" unless linux_runners == [
  ["x86_64", "ubuntu-26.04"],
  ["aarch64", "ubuntu-26.04-arm"]
]
raise "alas-host-linux must build in the Swift Linux image" unless linux_job["container"].to_s.start_with?("swift:")
linux_core_tests = linux_job.fetch("steps").find { |step| step["name"] == "Test AlasCore" }
raise "alas-host-linux must buffer AlasCore test output with the stall watchdog" unless
  linux_core_tests&.fetch("run", "")&.include?("scripts/run-with-stall-watchdog.sh 600 --buffer-output")

remote_steps = jobs.fetch("remote-web-tests").fetch("steps").map { |step| step["run"] }
[
  "bash scripts/tests/remote-web-changes/run.sh",
  "bash scripts/tests/remote-web-file-browser/run.sh",
  "bash scripts/tests/remote-web-session-ordering/run.sh",
  "bash scripts/tests/remote-web-worktree-creation/run.sh"
].each do |command|
  raise "remote-web-tests must run #{command}" unless remote_steps.include?(command)
end

# The harnesses share one runner with the iOS build to limit macOS runner occupancy.
raise "shell harnesses must not take a runner of their own" if jobs.key?("shell-harness-tests")
shell_steps = harness_steps.map { |step| step["run"] }
[
  "bash scripts/tests/swift-test-inventory/run.sh",
  "bash scripts/tests/ci-acquisition-retry/run.sh",
  "bash scripts/tests/stall-watchdog/run.sh",
  "bash scripts/tests/build-zmx/run.sh",
  "bash scripts/tests/build-fff/run.sh",
  "bash scripts/tests/build-treesitter-pack/run.sh",
  "bash scripts/tests/embed-ghostty-resources/run.sh",
  "bash scripts/tests/xcode-state/run.sh",
  "bash scripts/tests/alas-build/run.sh",
  "bash scripts/tests/worktree-create/run.sh",
  "bash scripts/tests/vm-playbook/run.sh",
  "bash scripts/tests/prepare-release-project/run.sh",
  "bash scripts/tests/verify-release-architecture/run.sh",
  "bash scripts/tests/serve-sim-native-release/run.sh"
].each do |command|
  raise "ios-and-harnesses must run #{command}" unless shell_steps.include?(command)
end
raise "a harness failure must not hide the others" unless
  harness_steps.select { |step| step.fetch("run", "").start_with?("bash scripts/tests/") }.all? { |step| step["if"] == "${{ !cancelled() }}" }

# JavaScriptCore's watchdog never fires under the hardened runtime with the JIT on, so this entitlement
# would silently remove the time limit on plugins. See docs/plugins/concepts.md.
entitlements = File.read(File.expand_path("../../../Alas/Resources/Alas.entitlements", __dir__))
raise "Alas.entitlements must not allow JIT: it disables the plugin time limit" if entitlements.include?("allow-jit")

release_path = File.expand_path("../../../.github/workflows/release.yml", __dir__)
release_workflow = YAML.safe_load(File.read(release_path), aliases: true)
release_steps = release_workflow.fetch("jobs").fetch("macos-app").fetch("steps")
release_checkout = release_steps.find { |step| step["name"] == "Checkout (with submodules)" }
raise "manual releases must fetch the workflow commit as well as the immutable release tag" unless
  release_checkout&.dig("with", "fetch-depth") == 0
materialize_verifier = release_steps.find { |step| step["name"] == "Materialize release architecture verifier" }
raise "manual releases must load the verifier from the workflow commit, not the older release tag" unless
  materialize_verifier&.dig("env", "WORKFLOW_SHA") == "${{ github.sha }}" &&
    materialize_verifier.fetch("run", "").include?('git show "${WORKFLOW_SHA}:scripts/verify-release-architecture.sh"') &&
    materialize_verifier.fetch("run", "").include?('git show "${WORKFLOW_SHA}:scripts/prepare-release-project.rb"')
prepare_release_project = release_steps.find { |step| step["name"] == "Prepare release project architecture" }
raise "manual releases must apply the target-scoped architecture mapping to historical tags" unless
  prepare_release_project&.fetch("run", "") ==
    'ruby "$RUNNER_TEMP/prepare-release-project.rb" project.yml'
release_build = release_steps.find { |step| step["name"] == "Build release app (${{ matrix.arch }})" }
raise "release workflow must build each matrix destination" unless
  release_build&.fetch("run", "")&.include?("-destination 'platform=macOS,arch=${{ matrix.arch }}'")
raise "release build must select the Alas target architecture without overriding host build tools" unless
  release_build.fetch("run").include?("ALAS_APP_ARCHS=${{ matrix.arch }}")
raise "release build must not force ARCHS globally because host macro targets need the runner architecture" if
  release_build.fetch("run").lines.any? { |line| line.strip.start_with?("ARCHS=") }
raise "release build must not force ONLY_ACTIVE_ARCH globally because it also affects host build tools" if
  release_build.fetch("run").lines.any? { |line| line.strip.start_with?("ONLY_ACTIVE_ARCH=") }
release_architecture = release_steps.find { |step| step["name"] == "Verify release architecture (${{ matrix.arch }})" }
raise "release workflow must use the materialized tested architecture verifier" unless
  release_architecture&.fetch("run", "") ==
    '"$RUNNER_TEMP/verify-release-architecture.sh" build/Build/Products/Release/Alas.app "$EXPECTED_ARCH"'

ios_path = File.expand_path("../../../.github/workflows/ios-release.yml", __dir__)
ios_workflow = YAML.safe_load(File.read(ios_path), aliases: true)
ios_triggers = ios_workflow.fetch(true)
raise "manual iOS uploads must default to the nightly version bump so internal testers receive a build on an open version" unless
  ios_triggers.dig("workflow_dispatch", "inputs", "nightly", "type") == "boolean" &&
    ios_triggers.dig("workflow_dispatch", "inputs", "nightly", "default") == true &&
    ios_triggers.dig("workflow_dispatch", "inputs", "external", "type") == "boolean" &&
    ios_triggers.dig("workflow_dispatch", "inputs", "external", "default") == false
raise "iOS release classification must be an explicit boolean input for both manual and reusable calls" unless
  ios_triggers.dig("workflow_dispatch", "inputs", "release", "type") == "boolean" &&
    ios_triggers.dig("workflow_dispatch", "inputs", "release", "default") == false &&
    ios_triggers.dig("workflow_call", "inputs", "release", "type") == "boolean" &&
    ios_triggers.dig("workflow_call", "inputs", "release", "default") == false
release_ios_call = release_workflow.fetch("jobs").fetch("ios-app")
raise "the tag release workflow must explicitly enable canonical release notes" unless
  release_ios_call.dig("with", "release") == true
ios_steps = ios_workflow.fetch("jobs").fetch("ios").fetch("steps")
archive_testflight = ios_steps.find { |step| step["name"] == "Archive and export" }
raise "manual iOS nightly selection must reach the archive script" unless
  archive_testflight&.fetch("run", "").include?("inputs.nightly") &&
    archive_testflight.fetch("run", "").include?("--nightly")
prepare_testflight_notes = ios_steps.find { |step| step["name"] == "Prepare TestFlight What to Test" }
raise "iOS releases must derive immutable release-specific TestFlight notes from the checked-out ref" unless
  prepare_testflight_notes&.fetch("if", "") == "inputs.submit_build == ''" &&
    prepare_testflight_notes.dig("env", "RELEASE_REF") == "${{ inputs.ref }}" &&
    prepare_testflight_notes.dig("env", "RELEASE") == "${{ inputs.release }}" &&
    prepare_testflight_notes.fetch("run", "").include?('if [[ "$RELEASE" == "true" ]]; then') &&
    prepare_testflight_notes.fetch("run", "").include?('release_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/releases/tag/$RELEASE_REF"') &&
    prepare_testflight_notes.fetch("run", "").include?('version="manual"; release_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/tree/$RELEASE_REF"') &&
    !prepare_testflight_notes.fetch("run", "").include?("v[0-9]*") &&
    prepare_testflight_notes.fetch("run", "").include?('ruby scripts/testflight-notes.rb') &&
    prepare_testflight_notes.fetch("run", "").include?('--version "$version"') &&
    prepare_testflight_notes.fetch("run", "").include?('--release-url "$release_url"') &&
    prepare_testflight_notes.fetch("run", "").include?('> "$RUNNER_TEMP/testflight-notes.txt"')
upload_testflight = ios_steps.find { |step| step["name"] == "Upload to TestFlight" }
raise "TestFlight upload must pass the generated notes file to Fastlane without shell newline normalization" unless
  upload_testflight&.dig("env", "CHANGELOG_FILE") == "${{ runner.temp }}/testflight-notes.txt" &&
    upload_testflight.fetch("run", "").include?('changelog_file:"$CHANGELOG_FILE"') &&
    !upload_testflight.fetch("run", "").include?("$(cat") &&
    !upload_testflight.fetch("env", {}).key?("CHANGELOG")
fastfile = File.read(File.expand_path("../../../Mobile/fastlane/Fastfile", __dir__))
raise "Fastlane must read the generated notes file byte-for-byte" unless
  fastfile.include?('require_relative "testflight_changelog"') &&
    fastfile.include?("changelog: TestflightChangelog.read(options)")
ci_contract_steps = jobs.fetch("ci-workflow-contract").fetch("steps")
raise "CI must exercise the TestFlight notes generator" unless ci_contract_steps.any? do |step|
  step["name"] == "Test TestFlight notes generator" && step["run"] == "bash scripts/tests/testflight-notes/run.sh"
end

project_path = File.expand_path("../../../project.yml", __dir__)
project = YAML.safe_load(File.read(project_path), aliases: true)
alas_settings = project.fetch("targets").fetch("Alas").fetch("settings").fetch("base")
raise "Alas target must expose a release-only architecture selector" unless
  alas_settings["ARCHS"] == "$(ALAS_APP_ARCHS)" &&
    alas_settings["ALAS_APP_ARCHS"] == "$(ARCHS_STANDARD)"

puts "ci workflow contract: ok"
