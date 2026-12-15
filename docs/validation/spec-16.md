# Runner management acceptance (#16 / #26)

Production operations use real GitHub, official runner configuration, filesystem, and user LaunchAgent providers. Automated race and failure checks use controlled adapters at those boundaries through observable app state.

## Reproduction

The opt-in `Spec16LiveAcceptance` test is disabled by default. Its execution requires explicit operator authorization for disposable organization and repository runners, and these environment values:

```text
RUN_SPEC16_LIVE_ACCEPTANCE=authorized
SPEC16_LIVE_OWNER=<authorized organization>
SPEC16_LIVE_REPOSITORY=<authorized repository name>
SPEC16_LIVE_LOGIN=<connected GitHub login>
```

Run only that suite with Swift Package Manager. The test creates a unique `codex-spec16-validation-<suffix>` runner with a unique custom label and standard workflow labels disabled. It exercises installation, readiness, label edits, name and work-directory changes, organization-to-repository registration migration, installation relocation, and explicit registration/service/file removal. It checks remote inventory and LaunchAgent cleanup afterward. Credentials are transient; the test prints stage summaries rather than raw configuration output.

## Native layout verification

Xcode's native RenderPreview rendered the constrained 760 × 480 management window and the larger 1040 × 760 settings window. Review sheets use visible-screen bounds and scrolling. Configuration shows one form at a time; filled name, work-directory, and label fields retain visible captions. Native build checks cover the actual production SwiftUI views.

Interactive desktop automation was unavailable because its app-selection call hung. Preview rendering checks the native layout; it does not establish interactive keyboard or window-focus behavior. Escape cancellation is wired in the configuration review sheets.

## Evidence and limits

The repository download endpoint returned no runner packages during validation; the organization offered the matching macOS package. Live validation therefore installs at the organization and migrates the configured installation to the repository.

Live runs found canonical path-alias handling and asynchronous LaunchAgent unload gaps. Focused regression tests reproduce those conditions before their fixes. Unknown service state, replacement identities, and new activity retain resources and stop the operation.

No workflows were added or dispatched. Busy-job arrival, idle deferral, cancellation, stale plans, expired credentials, permission denial, partial recovery, and concurrent operations are covered by controlled automated checks. Group and standard-label mismatches are covered by deterministic registration postcondition checks; live validation uses custom labels and the existing default group.

Final live outcome and complete-suite results will be recorded after the final run.
