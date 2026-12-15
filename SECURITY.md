# Security Policy

## Supported Versions

| Version | Supported          |
| ------- | ------------------ |
| 1.0.x   | :white_check_mark: |

---

## Security Model & Design Principles

**Runner Monitor** is designed with a strict local-first, least-privilege security posture:

1. **Explicit GitHub Management Authentication**:
   - Local monitoring reads runner state independently of GitHub authentication. Account and registration management uses authenticated GitHub API requests through GitHub CLI when the management view is opened or refreshed.
   - Operators choose an account explicitly. Each request resolves that account's existing credential in memory, validates the returned identity, and supplies the credential only to the child request environment. Inherited credential overrides are removed before account lookup.
   - Connect Account runs the official GitHub CLI browser/device flow in an isolated temporary configuration directory, imports the credential into the app’s macOS Keychain store, and removes temporary sign-in files. Existing GitHub CLI identities are accepted only when their credentials use secure storage. Plaintext fallback credentials are not adopted.
   - Account credentials are stored only in secure credential storage. Short-lived registration or removal credentials are excluded from persisted management state. Output is redacted, and raw tokens are never part of account or target values.
2. **Read-Only Monitoring Boundary**:
   - Normal monitoring reads only local runner metadata (`.runner`, `.service`, `svc.sh`), `launchd` status (`/bin/launchctl`), and local runner log files (`_diag/Runner_*.log`, `~/Library/Logs/<service>/stdout.log`, `stderr.log`).
   - `.credentials` and `.credentials_rsaparams` are never parsed, logged, or displayed; the app only checks whether `.credentials` exists on disk.
3. **No Arbitrary Script Execution**:
   - Runner Monitor never executes arbitrary scripts from runner directories during monitoring and never invokes commands through `bash -c` or `sh -c`.
   - Subprocesses use `Foundation.Process` and structured argument arrays. Explicit registration operations invoke the official runner configuration script; credentials are supplied in the child environment, rather than command arguments. Downloaded runner packages are checksum verified before extraction. Management mutations require reviewed actions and use activity, identity, path-containment, backup, and recovery checks.
4. **Symlink Containment**:
   - `RunnerDiscovery` resolves symlinks canonically (`resolvingSymlinksInPath()`) and verifies that every discovered runner directory and metadata file remains inside the configured discovery root.
5. **Best-Effort Log Redaction**:
   - `SecretRedactor` masks recognizable GitHub tokens (`ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `github_pat_`), `Authorization: Bearer` headers, pipeline token URLs, and `--token` parameters before displaying or copying log lines, and local macOS notifications never include raw log snippets.

---

## Reporting a Vulnerability

Please **do not** report security vulnerabilities through public GitHub issues.

Instead, please report suspected vulnerabilities privately via [GitHub Security Advisories](https://github.com/vergent-studio/macos-github-actions-runner-monitor/security/advisories/new) on this repository.

When reporting, please include:
- A description of the issue and its potential impact
- Steps to reproduce or a proof-of-concept
- The macOS version and Runner Monitor version/commit tested

We will acknowledge receipt within 72 hours and work with you on verification and remediation before public disclosure.
