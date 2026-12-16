# Runner Monitor for macOS

**Runner Monitor** is a native macOS menu bar application (Swift 6 / SwiftUI) that monitors local self-hosted GitHub Actions runners (`~/actions-runners/runner-*`), displays real-time status and job execution activity, and provides dashboard recovery actions, bounded log inspection, `launchd` LaunchAgent supervision, and native runner installation and management.

Licensed under the [Apache License 2.0](LICENSE).

---

## Features

- **Automatic Local Runner Discovery**: Scans `~/actions-runners/` (or any user-configured root directory) for `runner-*` installations and parses `.runner` (including UTF-8 BOM), `.service`, `svc.sh`, and `~/Library/LaunchAgents/<service>.plist`.
- **Evidence-Based 9-State Status Model**:
  - `Idle`, `Busy`, `Starting`, `Restarting`, `Stopped`, `Failed`, `Not installed`, `Not configured`, and `Unknown`.
  - Combines live `launchd` service state (`/bin/launchctl`), active runner diagnostic logs (`_diag/Runner_*.log`), and service wrapper logs (`~/Library/Logs/<service>/stdout.log` & `stderr.log`).
  - Protects against false positives (never reports `Idle` solely from a PID without `Listening for Jobs`; never reports `Busy` from a stale log of an older process; skips `configure`-only diagnostic logs).
- **Menu Bar Status Indicator**:
  - **Green** (`All Idle`): Every discovered runner is registered, running under `launchd`, and listening for jobs.
  - **Yellow** (`Busy`): At least one runner is actively executing a GitHub Actions workflow job (with live elapsed timer), and all others are healthy.
  - **Red** (`Degraded`): At least one runner is stopped, restarting, failed, or not installed.
  - **Gray** (`Unknown`): No runners discovered or status cannot be determined.
- **Dashboard Recovery**:
  - **Restart** starts a loaded, stopped runner or restarts an idle runner. **Restart All** applies the same operation across the dashboard and reports an outcome for each runner.
  - Rechecks activity before interrupting a service, skips busy or indeterminate runners, prevents overlapping service actions, and confirms recovery with fresh listener readiness.
- **Active Job Context**:
  - Displays the active repository and PR number when matching listener and Worker diagnostics provide them. Branch and tag jobs can show the repository alone.
  - Keeps the job name and elapsed timer available when context is incomplete, and clears repository attribution across job or listener session changes.
- **Bounded Log Viewer & Secret Redaction**:
  - Reads bounded log heads and tails with rotation and truncation tracking for job attribution and log inspection.
  - Supports text search, log level filtering (`INFO`, `WARN`, `ERR`), source filtering (`_diag`, `stdout`, `stderr`), clipboard copy, and quick reveal in Finder.
  - Automatically redacts recognizable GitHub tokens (`ghp_`, `ghs_`, `github_pat_`), `Bearer` credentials, and pipeline token URLs before displaying or copying logs.
- **Native macOS Supervision Setup (`launchd`)**:
  - Inspects and configures official GitHub Actions runner LaunchAgents (`~/Library/LaunchAgents/actions.runner.*.plist`) with `RunAtLoad = true`, `KeepAlive = true`, and `ThrottleInterval = 30` so runners start automatically on login and recover from unexpected crashes.
  - Applies the configuration to the live service, preserves unrelated LaunchAgent settings and backups, and reports setup and recovery results per runner.
- **Dashboard Tabs**: Switch between **Runners** for status and recovery controls and **Recent Activity** for the session’s job and service transitions. Both tabs share the same screen-bounded dashboard size.
- **Dashboard Comfort**: The menu-bar dashboard shows up to five fixed-height runner cards by default, bounded by available screen space, including the header, footer, resize grip, and native window chrome. **App Settings → Comfort** changes the preferred visible-runner count (1–10). Drag the bottom grip to grow or shrink the dashboard; **Reset dashboard size** returns to automatic sizing. Extra runners and activity remain scrollable, and bounded card text keeps status changes from moving the controls.
- **Resizable Management Window**: **Manage Runners** dismisses the menu-bar popup and focuses a separate window with a runner sidebar and focused Configuration, Registration, Maintenance, and Activity tabs. **App Settings** contains discovery, monitoring/log preferences, login startup, notifications, and diagnostics.
- **Runner Lifecycle Management**: Add runners to accessible organization or repository targets, edit names and work directories, update labels and groups, move registrations, relocate installations, and remove explicitly selected resources. Review changes before applying; disruptive changes can wait for an active job to finish while the app stays open.
- **Local Monitoring & GitHub Management**:
  - Monitoring and job attribution use local metadata and diagnostics. Service mutations run through explicit dashboard and setup actions. Optional GitHub management uses GitHub CLI accounts and authenticated API requests to inspect registration targets, runners, labels, and groups.

---

## System Requirements

- **macOS**: 14.6 (Sonoma) or newer (Apple Silicon or Intel)
- **Xcode**: 16.0+ with Swift 6 toolchain
- **GitHub Actions Runner**: Official macOS self-hosted runner installations under `~/actions-runners/runner-*` (or a custom directory)

---

## Project Structure

```text
RunnerMonitor.xcodeproj
Package.swift
RunnerMonitor/
  App/
    RunnerMonitorApp.swift      # MenuBarExtra entry point & status bar label
    AppState.swift              # Observable state, background polling & sleep/wake handling
  Models/
    RunnerStatus.swift          # 9-state runner status & 4-state aggregate status
    Runner.swift                # Runner registration, service config & job models
    RunnerEvent.swift           # Transition events & log entry models
  Services/
    RunnerDiscovery.swift       # Read-only filesystem & symlink-safe discovery
    LaunchdStatusReader.swift   # /bin/launchctl service inspection & controls
    RunnerLogReader.swift       # Bounded diagnostics, job context & log inspection
    RunnerServiceLifecycle.swift # Activity checks, recovery & fresh readiness verification
    RunnerStatusResolver.swift  # Evidence-based status & event resolution
    SecretRedactor.swift        # Best-effort token & credential redaction
    NotificationManager.swift   # Local macOS user notifications
  Views/
    MenuBarView.swift           # Main popover dashboard & recent activity feed
    RunnerRow.swift             # Job context, live timer & recovery controls
    RunnerDetailView.swift      # Detailed metadata, service health & Finder links
    LogViewer.swift             # Searchable, filterable bounded log viewer
    SettingsView.swift          # Discovery, monitoring, login, notification & diagnostics preferences
  Setup/
    ServiceSetupManager.swift   # Idempotent LaunchAgent supervision setup & rollback
  Resources/
    Info.plist                  # LSUIElement menu bar agent configuration
RunnerMonitorTests/
  RunnerMonitorTests.swift      # Discovery, diagnostics & simulated service lifecycle tests
```

---

## Building and Running

### Option 1: Build and Run in Xcode

1. Open `RunnerMonitor.xcodeproj` in Xcode:
   ```bash
   open RunnerMonitor.xcodeproj
   ```
2. Select the **RunnerMonitor** scheme and **My Mac** destination.
3. Press **Cmd+R** to build and run. The **Runner Monitor** icon appears in the macOS menu bar (`LSUIElement = true`, no Dock icon).

### Option 2: Build from the Command Line (`xcodebuild`)

```bash
xcodebuild \
  -project RunnerMonitor.xcodeproj \
  -scheme RunnerMonitor \
  -configuration Release \
  -destination 'platform=macOS' \
  build
```

To install the built app into `/Applications`:

```bash
cp -R ~/Library/Developer/Xcode/DerivedData/RunnerMonitor-*/Build/Products/Release/"Runner Monitor.app" /Applications/
open "/Applications/Runner Monitor.app"
```

### Running the Automated Test Suite

```bash
xcodebuild \
  -project RunnerMonitor.xcodeproj \
  -scheme RunnerMonitor \
  -destination 'platform=macOS' \
  test
```

---

## GitHub Accounts and Registration Inventory

Open **Manage Runners → Registration** and use **GitHub accounts and registration** to refresh connected GitHub CLI accounts, choose an identity, and inspect an organization or repository target. Existing local registrations match by target and runner ID. The matching registration shows system and custom labels and its available runner group.

Install [GitHub CLI](https://cli.github.com/) if it is unavailable. **Connect account…** starts its browser/device sign-in flow and displays the one-time instructions. Complete sign-in in your browser, or choose **Cancel sign-in**. New connections are saved in macOS Keychain; temporary sign-in files are removed. Organization administration requests the `admin:org` scope explicitly. Existing GitHub CLI accounts must use secure credential storage. Each subsequent API request uses the selected identity without switching the global GitHub CLI account. Organization membership can be listed even when runner-management access is denied, so the target inventory reports permission failures separately.

In **Configuration**, use **Runner labels, group, and management account** for a selected local runner to load its current registration, edit custom labels, choose an available organization group, or select the account used to manage that runner. Review and apply the changes, then inspect the verified outcome. System labels are preserved, and these GitHub metadata updates allow the service to continue running. The chosen account is saved per local registration after verification. If part of an update fails, the result identifies completed steps and explains how to reload and retry.

Local discovery, status, diagnostics, and existing recovery controls remain available independently of management authentication.

## Adding, Editing, Moving, and Removing Runners

Choose **Add Runner…** in the management sidebar. Select a connected account and an organization or repository you can administer. Review the runner name, a new `runner-*` directory directly under the discovery root, work directory, custom labels, optional organization group, and service policy. The app downloads the target’s macOS runner package, verifies its checksum, registers the runner, verifies its labels and selected group, and prepares its LaunchAgent. If a target offers no package for the host architecture, installation stops with an explanation before registration. Running services require fresh listener readiness before success is reported.

For an existing runner, use **Configuration → Name & Work**, **Labels & Group**, or **Supervision** to open one form at a time. **Installation details** expands the read-only paths and registration summary. Unsubmitted form values remain available when switching runners or sections during the app session; changed runner identities invalidate stale drafts. Registration changes use the official runner configuration commands and may create a new GitHub runner ID. Existing work data is retained; changing its configured location does not copy old work files. **Registration** moves a runner between accessible organization and repository targets while preserving its name, custom labels, and work-directory setting.

Use **Maintenance** to relocate the installation to another unused `runner-*` directory under the discovery root. Contained files move with it, and service paths are updated. Removal reviews the GitHub registration, local service, installation files, and work files separately. File deletion is opt-in. Keeping contained work while removing its installation requires a reviewed retention destination.

Disruptive operations recheck activity and configuration before applying changes. A busy runner can defer its reviewed operation until idle. Pending changes run only while the app is open; quitting cancels pending work. **Activity** retains completed stages, failures, and recovery guidance even after a runner disappears from the sidebar. Partial failures retain enough information to inspect and retry the applicable operation; review the reported state before choosing a different plan.

---

## Recovering Runners from the Dashboard

Choose **Restart** on a runner row to start its loaded, stopped LaunchAgent or restart its idle service. Choose **Restart All** to recover eligible runners across the dashboard. Each row shows progress and its result. The batch continues when an individual runner fails or is skipped.

Activity is checked again as each runner's turn arrives. Busy runners and runners whose activity cannot be established safely are skipped with a reason. A runner reserved by another service action is also skipped. **Refresh** updates the displayed status and logs.

A recovered result requires a live replacement service and readiness from its fresh listener session. A job can begin immediately after readiness. Failures and bounded readiness timeouts include an explanation. If GitHub rejects the runner registration, reconfigure that runner with GitHub before retrying. If the LaunchAgent requires installation, enabling, or repair, use **Manage Runners → Maintenance** to reach **Service Health & Recovery**.

Busy runner rows show the current repository and PR when their local listener and Worker job IDs match. The registration scope appears separately. Job names and elapsed time remain available when diagnostics omit repository or PR context.

---

## Automatic Recovery & `launchd` Supervision

Runner Monitor relies on macOS `launchd` (via the official GitHub Actions runner LaunchAgent in `~/Library/LaunchAgents/`) as the supervisor for runner processes. Once configured, automatic recovery works while Runner Monitor is closed.

Both the dashboard and management panel show the same live runner status. A configured supervision policy describes the saved LaunchAgent file; it does not mean that the listener is running.

While the app is open, a separate recovery coordinator checks stopped runners every 15 seconds. It can install missing supervision, repair a policy, load an unloaded LaunchAgent, or start a stopped service. Recovery skips running services and respects disabled LaunchAgents, per-runner pauses, and the global pause. Attempts back off for 60 then 120 seconds and stop after three failures with guidance in Maintenance. Starting a listener must produce fresh readiness evidence to count as recovered. Incomplete installations and registration failures still need user attention.

Select a runner and open **Maintenance → Service Health & Recovery** for runner-only checks and **Repair & Start This Runner…**. Choose **Fleet Maintenance** in the sidebar for **Check All Services**, **Repair & Start All…**, and the global automatic recovery switch. Each runner has its own recovery switch. Reviewed choices to keep a runner stopped—including installation, registration changes, relocation, and supervision edits—pause its automatic recovery across app restarts; resuming recovery or successfully repairing/starting it clears the pause.

Pause recovery before stopping a service outside Runner Monitor; the app cannot distinguish an external unload from a lost LaunchAgent.

A runner missing automatic supervision links directly to its Maintenance tab. Under **App Settings → Notifications**, **Notify when a runner service restarts** controls restart notifications. Automatic recovery is enabled by default; pause or resume it through **Service Health & Recovery**.

### Installing and Supervising a Runner Service

For each registered runner directory (e.g. `~/actions-runners/runner-1`):

1. Install the official LaunchAgent service:
   ```bash
   cd ~/actions-runners/runner-1
   ./svc.sh install
   ```
2. Open **Manage Runners**, select the runner, then choose **Maintenance → Service Health & Recovery**. **Check This Service** refreshes live status and the saved supervision policy with visible progress and a completion time.
3. Choose **Repair & Start This Runner…** and confirm. Setup backs up changed files, applies `RunAtLoad = true`, `KeepAlive = true`, and `ThrottleInterval = 30` where supervision is missing, and activates the configuration in launchd. Existing valid policies are preserved. It can recover loaded but stopped services. For all runners, use the separate **Fleet Maintenance** view.
4. Review the result for each runner. Reloads skip busy or indeterminate runners. Other targets continue after a skip or failure.

### Uninstalling / Rolling Back Supervision

To stop and remove a runner's LaunchAgent service without deleting its GitHub registration:

```bash
cd ~/actions-runners/runner-1
./svc.sh stop
./svc.sh uninstall
```

Backups created by Runner Monitor before modifying any LaunchAgent property list are stored in:
`~/Library/Application Support/RunnerMonitor/Backups/<service-name>/`

To uninstall **Runner Monitor** itself:
1. Quit **Runner Monitor** from the menu bar popover.
2. Remove `/Applications/Runner Monitor.app`.
3. Optionally remove saved preferences:
   ```bash
   defaults delete studio.vergent.runnermonitor
   ```

---

## Security & Privacy

- **Read-Only Monitoring**: Normal monitoring never modifies runner files, `.credentials`, or service state.
- **No Shell Interpolation**: System inspection uses Foundation `Process` with fixed executable paths (`/bin/launchctl`) and structured argument arrays.
- **Symlink Containment**: Candidate runner directories and files are canonically resolved to prevent symlink traversal outside the configured root directory.
- **Redaction**: Recognizable tokens and credentials are redacted in displayed and copied logs.

See [SECURITY.md](SECURITY.md) for full details and vulnerability reporting instructions.

---

## License

Copyright 2026 Vergent Studio. Licensed under the [Apache License 2.0](LICENSE).
