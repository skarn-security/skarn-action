# Skarn GitHub Action

Scan what your CI's AI agent did. When an AI coding agent runs inside a GitHub Action or devcontainer, it leaves session transcripts under `$HOME` (`~/.claude`, `~/.codex`, and more). This Action runs `skarn check` over those transcripts before the job ends, surfaces leaked credentials and attack patterns, writes a SARIF report for the code-scanning Security tab, and can fail the job on a severity or risk threshold.

This is not a repo or git-history secret scanner. Skarn reads AI-session logs and agent activity, not your source tree or commit history - use a dedicated secret scanner for those. Skarn covers the surface they do not: what the assistant saw, wrote, and ran in the session. The optional vet step adds one more surface, the repository's assistant config files in the workspace, and reads no other file in the source tree.

## What it does

- Runs `skarn check --format sarif` scoped to the AI session logs present on the runner.
- Writes a redacted SARIF 2.1.0 report (secrets are masked in every output; the raw value never appears).
- Developer feedback is on by default: a job summary table and per-finding workflow annotations, both without any extra token or permission.
- Honors `fail-on-severity` (exit 1) and `fail-on-risk` (exit 2) for CI gating; report-only until you set one.
- Emits `risk-score`, `findings-count`, `exit-code`, `skipped`, and `sarif-file` as outputs.
- With `vet: true`, also runs `skarn vet --project-only` over the repository's assistant config files, writes a second SARIF report, and emits `vet-sarif-file`, `vet-exit-code`, and `vet-findings-count`.

## Usage

```yaml
- name: Skarn AI-session scan
  uses: skarn-security/skarn-action@v1
  with:
    version: "1.1.0"
    license: ${{ secrets.SKARN_LICENSE }}
    fail-on-severity: high
```

Send the findings to the GitHub code-scanning Security tab by uploading the SARIF (needs `security-events: write` on the job):

```yaml
- name: Skarn AI-session scan
  id: skarn
  uses: skarn-security/skarn-action@v1
  with:
    version: "1.1.0"
    license: ${{ secrets.SKARN_LICENSE }}
    sarif-file: skarn-results.sarif
- name: Upload SARIF to code scanning
  if: always() && steps.skarn.outputs.sarif-file != ''
  uses: github/codeql-action/upload-sarif@v3
  with:
    sarif_file: ${{ steps.skarn.outputs.sarif-file }}
    category: skarn
```

A full agent-then-scan workflow is in [`examples/agentic-ci.yml`](examples/agentic-ci.yml).

## Skarn license

`skarn check` needs a license. The free one is issued at https://getskarn.com/free?utm_source=action-readme&utm_medium=referral&utm_campaign=free&utm_content=license-section after a quick email confirmation: register, download the license file, and store its contents as a repository secret (for example `SKARN_LICENSE`). Pass it with `license: ${{ secrets.SKARN_LICENSE }}`. The binary still verifies the license offline against a key embedded in it - there is no network call at scan time.

Skarn is licensed under the [Skarn End User License Agreement](https://getskarn.com/terms/?utm_source=action-readme&utm_medium=referral&utm_campaign=terms&utm_content=eula); running it constitutes acceptance. CI has no terminal to ask on, so Skarn prints a one-line stderr notice on each run instead (registering for the license already accepted the agreement on the form); set `SKARN_EULA_ACCEPTED: "1"` in the job's `env` to silence the notice on ephemeral runners.

A pull request from a fork cannot read repository secrets, so the license is empty there - on exactly the pull requests an open-source project most wants scanned. The check step does not fail that build: it emits a `::warning::`, writes a job-summary note explaining why, sets the `skipped` output to `true`, writes no SARIF into the workspace, and exits 0. The same scan runs on the base branch, where the secret is readable. Dependabot pull requests are treated the same way, because they run against Dependabot's own secrets store rather than the repository's Actions secrets. The vet step needs no secret, so it runs on those pull requests too and can fail them.

Everywhere else, a missing license fails the job (exit 7) with a message that points at the free registration, never a bare exit code. Set `on-missing-license: warn` (or `soft-fail: true`) to downgrade that to a warning while a pipeline is still being wired up; fork and Dependabot pull requests are always skipped regardless of that input.

Guard the SARIF upload with the `sarif-file` output, which check sets only after it ran and wrote a report it could parse, so no run that did not scan tries to upload a SARIF that was never written - this covers the fork/Dependabot skip, the `warn` / `soft-fail` paths and a refused report path alike, and it stops an empty run from telling GitHub code scanning that every alert is fixed:

```yaml
- name: Upload SARIF to code scanning
  if: always() && steps.skarn.outputs.sarif-file != ''
  uses: github/codeql-action/upload-sarif@v3
  with:
    sarif_file: ${{ steps.skarn.outputs.sarif-file }}
    category: skarn
```

## Vet the repository's assistant config

Run `actions/checkout` before the Action and set `vet: true` to run `skarn vet --project-only`. You need skarn 0.37.0 or later. The vet step needs no license. It checks `skarn vet --help` before scanning. If the help omits `--project-only`, the step refuses the binary and names skarn 0.37.0 as the minimum release.

Vet reads the workspace as it exists when the step runs, including config changes an earlier agent step makes. Examples include `.claude/settings.json`, `.claude/settings.local.json`, `.mcp.json`, `.cursor/mcp.json`, `.gemini/settings.json`, `.codex/config.toml`, `.cursor/rules/*.mdc`, `.vscode/settings.json`, and `.vscode/tasks.json`. The files depend on your installed skarn release. See `skarn vet --help` and the vet manual (`man skarn-vet`). Vet never scans the staged diff, the source tree, or git history. A project config file that is a symlink is read through to its target, so on a self-hosted runner a fork's symlink can point vet at a file outside the checkout, and vet reports that file's masked findings like any other. Vet also reads the size of the project file that a hook in `.claude/settings.json`, `.claude/settings.local.json` or `.gemini/settings.json` runs, never its content. A link under `.cursor/rules`, or on the way to a file a hook runs, is reported as a coverage gap and is not followed.

When you enable vet, it runs after the check step even if check fails. Cancelling the job skips the pending vet step. Vet also runs on fork and Dependabot pull requests and can fail them even when check skips for lack of a license. The check step still runs first and still needs a license; turning on vet does not change that.

| Vet exit code | Meaning | Report upload |
| --- | --- | --- |
| 0 | Clean for the configured gate. In report-only mode, the report can contain findings. | The step sets `vet-sarif-file` for a valid report. |
| 1 with a threshold | At least one finding meets or exceeds `vet-fail-on-severity`. | The step sets `vet-sarif-file` for a valid report, even if the scan is incomplete. Vet names any unread file in the step log. |
| 6 | Vetting is incomplete. Vet cannot read or fully scan an existing config file. | The step leaves `vet-sarif-file` empty even if it writes a report. |

The `soft-fail`, `job-summary`, and `annotations` inputs apply to vet as well as check. With `soft-fail: true`, vet reports a threshold finding or incomplete scan without failing the job. Any other exit code, including exit 1 without a threshold, fails the step regardless of `soft-fail`.

Use the vet report path to guard its upload. GitHub accepts code-scanning uploads from `pull_request` runs, so you do not need a fork guard. Both reports use the tool name `skarn`. Upload the vet report with category `skarn-vet` because two uploads with the same tool and category in one workflow run fail.

```yaml
- name: Upload vet SARIF to code scanning
  if: always() && steps.skarn.outputs.vet-sarif-file != ''
  uses: github/codeql-action/upload-sarif@v3
  with:
    sarif_file: ${{ steps.skarn.outputs.vet-sarif-file }}
    category: skarn-vet
```

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `skarn-path` | (empty) | Path to a pre-installed `skarn` binary. If set, or if `skarn` is already on `PATH`, the download step is skipped. |
| `version` | `latest` | Skarn version to download when no binary is on `PATH`. Pin a concrete version as `X.Y.Z` or `vX.Y.Z` (for example `0.15.0` or `v0.15.0`); anything else is refused, because the version is interpolated into the download URL and into the signer-identity pattern. The default `latest` works only when `skarn` is already on `PATH` or `skarn-path` is set; a download must name the version it is verifying, so `latest` is refused rather than resolved over the network. |
| `download-base-url` | skarn-dist releases | Base URL the binary is fetched from: `<base>/v<version>/skarn-<arch>-<os>`. Checksums are always fetched from the canonical `skarn-dist` release, never from this URL; a fetch that fails against a custom base falls back to the canonical GitHub URL once. |
| `verify-provenance` | `auto` | Check the Sigstore keyless signature over `SHA256SUMS`, which proves the Skarn release workflow produced it. `auto` verifies when `cosign` is on `PATH` and emits a warning naming what went unverified when it is not; `require` fails the job when `cosign` is missing or the release publishes no signature; `off` skips the check and logs that it did. An invalid signature always fails the job, in every mode except `off`. Only applies when the Action downloads the binary. |
| `hours` | (Skarn default 720) | Scan window in hours; `0` means no limit. |
| `cli` | (all) | Restrict to one assistant: `claude`, `gemini`, `codex`, `cursor`, `copilot`, `kimi`, `grok`, `grokbot`, `antigravity`, `opencode`, `cline`, `copilot-code`, `kiro`. |
| `project` | (all) | Restrict to sessions under this project path. |
| `severity` | (Skarn default medium) | Report only findings at or above this severity. |
| `fail-on-severity` | (empty, report-only) | Fail the job (exit 1) if any check finding is at or above this severity. The vet step has its own `vet-fail-on-severity`. |
| `fail-on-risk` | (empty, report-only) | Fail the job (exit 2) if the session risk score exceeds this 0-100 threshold. |
| `sarif-file` | `skarn-results.sarif` | Path the check SARIF report is written to. A path that is a symlink is refused, so the report is never written through a link into another file. |
| `soft-fail` | `false` | Never fail the job on findings; still report. Applies to the check step and the vet step. |
| `job-summary` | `true` | Write a findings summary to the GitHub job summary. |
| `annotations` | `true` | Emit per-finding workflow annotations. |
| `license` | (empty) | Skarn license token, exported as `SKARN_LICENSE`. `skarn check` needs one; the free license is issued at https://getskarn.com/free?utm_source=action-readme&utm_medium=referral&utm_campaign=free&utm_content=license-input after a quick email confirmation. Pass it from a repository secret. |
| `on-missing-license` | `fail` | When `check` finds no license (exit 7) outside a fork or Dependabot pull request: `fail` the job, or `warn` and pass. Fork and Dependabot pull requests are always warned and skipped regardless. |
| `extra-args` | (empty) | Additional arguments appended to the `skarn check` invocation, split on whitespace (quoted values with spaces are not preserved). |
| `vet` | `false` | Run `skarn vet --project-only` after check. |
| `vet-fail-on-severity` | `high` | Fail vet on findings at or above `low`, `medium`, `high`, or `critical`. Set an empty string for report-only mode. |
| `vet-sarif-file` | `skarn-vet-results.sarif` | Choose a new path in an existing directory. The path must end in `.sarif`, differ from `sarif-file`, and contain no line breaks. The file must not exist yet. |

## Outputs

| Output | Description |
| --- | --- |
| `sarif-file` | Path to the written check SARIF report. Empty on a missing-license skip and when check refused its report path. |
| `exit-code` | The `skarn check` exit code (0 clean, 1 fail-on-severity, 2 fail-on-risk, 3 canary, 5 paid feature not covered, 6 scan error, 7 no license installed). |
| `risk-score` | Session risk score (0-100) parsed from the SARIF report. |
| `findings-count` | Number of findings in the check SARIF report. |
| `skipped` | `true` whenever `check` found no license and did not scan, so no SARIF was written (a fork/Dependabot PR, or `on-missing-license: warn` / `soft-fail`, or a hard failure); `false` on any run that scanned. It reports the missing-license skip, not whether a SARIF exists to upload or whether the job passed. To guard a SARIF upload, test `sarif-file`, which is empty on a missing-license skip and when check refused its report path before scanning. |
| `vet-sarif-file` | Path to a valid vet report after exit 0 or exit 1 with a threshold. Empty otherwise. |
| `vet-exit-code` | Exit code from `skarn vet`, even when `soft-fail` lets the job pass. Empty if vet does not run. |
| `vet-findings-count` | Number of findings in the vet SARIF report. Empty if the step has no valid report to count. |

## Binary acquisition

The Action ships only this config and a thin wrapper; it never embeds the binary or any non-public rules. It resolves `skarn` in order: an explicit `skarn-path`, then `skarn` on `PATH`, then a download of the pinned `version` from `download-base-url`. Point `skarn-path` at a binary you install in an earlier step, or pin `version`. `skarn check` needs a license (see [Skarn license](#skarn-license)); the free one is issued after a quick email confirmation, and fork pull requests where the secret is unreadable are skipped rather than failed. The vet step runs the same binary and needs no license.

The download branch verifies every binary it fetches. It downloads the pinned `skarn-<arch>-<os>` asset, then fetches `SHA256SUMS` from the canonical `skarn-dist` release for that version and checks the asset's sha256 against it, failing closed with a clear error on any mismatch, missing checksum line, or missing `SHA256SUMS` asset - the downloaded file is deleted before a later step could run it. The checksums always come from the canonical release, never from `download-base-url`, so a custom mirror can never vouch for its own bytes; if a fetch from a custom `download-base-url` fails, the Action logs a notice and retries the canonical GitHub URL once. This defeats a compromised `download-base-url` mirror and transit corruption. Compromise of the canonical release assets themselves is what `verify-provenance` addresses: anything with write access to the `skarn-dist` release can replace both the binary and its `SHA256SUMS`, and a checksum comparison alone cannot tell that apart from a genuine publish, because the substituted sums file is internally consistent. So the Action also checks that `SHA256SUMS` carries a Sigstore keyless signature whose certificate identity is the Skarn release workflow at the tag being installed (`release.yml` or `publish-npm.yml` in `skarn-security/skarn`, at `refs/tags/v<version>`), which a release-write credential cannot forge because it cannot make Fulcio issue a certificate for that workflow identity. An invalid signature deletes the download and fails the job. With `verify-provenance: auto` a runner without `cosign` still gets the checksum check and a warning stating that the signature went unchecked; use `require` on a supply chain-sensitive pipeline, after a `sigstore/cosign-installer` step. `SHA256SUMS` ships from v0.19.0 onward: pinning an earlier `version` fails closed because those releases predate it, so pin v0.19.0 or newer - or, for a supply chain-sensitive pipeline, install `skarn` in an earlier step with your own verification (the OCI image is cosign-signed with an SBOM) and pass `skarn-path`.

## What appears where

Findings live in AI-session files under `$HOME`, not in your repository tree, so the SARIF result locations point at session file paths rather than repo lines. GitHub code scanning ingests the SARIF and lists the findings in the Security tab, but it cannot anchor them to a pull-request diff line (there is no matching source line). The always-on job summary and workflow annotations are therefore the primary developer-facing surface; the SARIF upload is the durable Security-tab record and cross-run dedupe (via `partialFingerprints`). Vet results point at the repository's config files instead (`./.claude/settings.json`); each one anchors to the file as a whole, not to a line, and carries no `partialFingerprints`.

## SARIF against GitHub's ingestion limits

GitHub rejects or truncates a SARIF file that exceeds published limits, and truncation is the dangerous half because the upload still succeeds. Skarn's SARIF was measured against those limits on a real scan of 875 findings across 113 distinct rules, which is a larger corpus than a CI runner's own session artifacts normally produce:

| Limit | GitHub's value | Measured on that run |
| --- | --- | --- |
| SARIF file size, gzip-compressed | 10 MB | 60,896 bytes (779,640 uncompressed) |
| Runs per file | 20 | 1 |
| Results per run | 25,000, of which the top 5,000 by severity are kept | 875 |
| Rules per run | 25,000 | 113 |
| Tool extensions per run | 100 | 0 |
| Locations per result | 1,000, truncated to 100 | 1 |
| Tags per rule | 20, truncated to 10 | 3 |

Skarn emits one run per file and one location per result by construction, and its `rule.properties.tags` mirror carries the finding's OWASP LLM, MITRE ATLAS, and CWE ids, which is where the tags count comes from. So the only limit a real fleet can approach is results per run, and only past 5,000 findings in one report. Scope the scan rather than let GitHub choose which findings to drop: `hours` narrows the window, `severity` raises the reporting floor, and `cli` restricts the scan to one assistant.

Every check result carries `partialFingerprints`, which is what lets code scanning track an alert across runs instead of reopening it each time.

## The `category` input, and why it is not optional here

<!-- vale Google.Will = NO -->
The upload examples above pass `category: skarn` for check and `category: skarn-vet` for vet, and that is load-bearing rather than decorative. GitHub's rule: "if you upload a second SARIF file for a commit with the same category and from the same tool, the earlier results are overwritten. However, if you try to upload multiple SARIF files for the same tool and category in a single GitHub Actions workflow run, the misconfiguration is detected and the run will fail."
<!-- vale Google.Will = YES -->

Note what that rule turns on: the same tool AND the same category. Two different tools uploading with the same category do not overwrite each other, because the tool differs, so `category` is not what isolates Skarn from your other scanners. What it is for is distinguishing several Skarn analyses of one commit from each other. If a workflow run scans more than once with Skarn (a matrix over assistants, say), each leg needs its own category, or the run fails outright on the detected misconfiguration; and across runs, two legs sharing a category would overwrite each other's results.

## Azure DevOps

The Azure DevOps equivalent, using GitHub Advanced Security for Azure DevOps and the `AdvancedSecurity-Publish@1` task, is in [`../azure-devops/`](../azure-devops/).

## Runner support

The wrapper is a Bash composite step: Linux and macOS runners are supported. Windows runners are not (`skarn.exe` and `skarn guard` still work directly; only this Action's wrapper is Bash-only).

## Real-time alternative

This Action is the batch, after-the-fact path. For real-time, pre-execution blocking inside an agent, use `skarn guard` (a hook that vets each tool call before it runs). `integrations/FLEET.md` is the table of which delivery options exist per guard host: the plugin a developer installs, the payload an administrator pushes, and the container image. For the GitHub Copilot cloud agent specifically, `integrations/copilot-cloud-agent/` gates each tool call server-side before it runs, in the same CI this Action scans after the fact.

## License

This Action - the `action.yml` manifest, the wrapper scripts, and these docs - is released under the MIT License (see `LICENSE`). It ships configuration and a thin wrapper only. The `skarn` binary it downloads and runs is proprietary software, licensed separately; see https://getskarn.com/?utm_source=action-readme&utm_medium=referral&utm_campaign=home&utm_content=license-footer and the license distributed with the binary.
