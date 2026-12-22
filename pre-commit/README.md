# Skarn + pre-commit

Add Skarn to a [pre-commit](https://pre-commit.com) chain so a batch AI-session scan runs at commit time, next to the secret scanners a team already runs, and add `skarn-vet` to vet the repository's assistant config files. Both hooks are defined in `.pre-commit-hooks.yaml` at the repo root.

## Honest scope

The `skarn` hook runs `skarn check` over the AI coding-assistant session logs on your machine (`~/.claude`, `~/.codex`, and more); it does not scan the staged diff. Skarn's surface is what the AI assistant saw, wrote, and ran, not your source tree, so `pass_filenames` is off and the staged file list is not passed to it. This is the batch path. The real-time, pre-execution path is `skarn guard` (a hook that vets each agent tool call before it runs); `integrations/FLEET.md` is the table of which delivery options exist per guard host: the plugin a developer installs, the payload an administrator pushes, and the container image.

Because the `skarn` hook scans all in-window sessions rather than staged files, keep the window small and the gate explicit via `args`.

## Use it

In your `.pre-commit-config.yaml`, list both ids under one repository entry, with `rev` set to a skarn-action release that carries the `skarn-vet` id:

```yaml
repos:
  - repo: https://github.com/skarn-security/skarn-action
    rev: v1.1.0
    hooks:
      - id: skarn
        args: [--hours, "24", --fail-on-severity, high]
      - id: skarn-vet
```

Both hooks need `skarn` on `PATH` (`language: system`). Install it first (`brew install skarn-security/tap/skarn` or the release binary). The `skarn` hook fails the commit when a finding is at or above the `--fail-on-severity` you set; with no gating flag it reports findings without blocking on them. Gating flags govern findings only - a setup failure such as a missing license still fails the commit regardless (see below).

`skarn check` needs a license. The free one is issued at https://getskarn.com/free?utm_source=precommit-readme&utm_medium=referral&utm_campaign=free&utm_content=license after a quick email confirmation; install it once with `skarn license <file>` and every local run reads it from `~/.config/skarn/license`. The `skarn` hook needs no change and no secret: it runs on your own machine, where your personal license is already installed. Without a license `skarn check` exits 7 and prints how to register, so the commit fails with that message rather than a bare exit code.

Useful `args` for the `skarn` hook:

- `--hours <n>` - scan window; `0` means no limit.
- `--cli <name>` - restrict to one assistant (`claude`, `gemini`, `codex`, `cursor`, `copilot`, `kimi`, `grok`, `grokbot`, `antigravity`, `opencode`, `cline`, `copilot-code`, `kiro`).
- `--fail-on-severity <level>` / `--fail-on-risk <n>` - CI-style gating.
- `--baseline <file>` - suppress accepted findings and fail only on new ones; without it, `~/.config/skarn/baseline.json` applies automatically when present.

## Vet assistant config with `skarn-vet`

The `skarn-vet` hook runs `skarn vet --project-only`. You need skarn 0.37.0 or later on your `PATH`. The hook needs no license. An older binary fails the commit with `skarn: unknown argument` and the vet usage message, before it reads any config file.

The hook reads your repository's assistant config files. Examples include `.claude/settings.json`, `.claude/settings.local.json`, `.mcp.json`, `.cursor/mcp.json`, `.gemini/settings.json`, `.codex/config.toml`, `.cursor/rules/*.mdc`, `.vscode/settings.json`, and `.vscode/tasks.json`. The files depend on your installed skarn release. See `skarn vet --help` and the vet manual (`man skarn-vet`). The hook never scans the staged diff, the source tree, or git history, and it reads no home config file on its own; a project config file that is a symlink is read through to its target, wherever that is. Vet also reads the size of the project file that a hook in `.claude/settings.json`, `.claude/settings.local.json` or `.gemini/settings.json` runs, never its content. A link under `.cursor/rules`, or on the way to a file a hook runs, is reported as a coverage gap and is not followed.

During a normal commit, pre-commit hides unstaged edits to tracked files, so the hook reads the staged version of each tracked config file. It reads untracked and ignored config files directly from disk. Because `.claude/settings.local.json` is usually untracked, the manifest sets `always_run: true` so the hook runs even when you stage no config changes. Pre-commit runs the hook serially without passing filenames. In a linked git worktree, the hook also reads the main checkout's config files. A finding there that meets your threshold fails the commit.

By default, `--fail-on-severity high` fails the commit on high or critical findings. If you set `args` for `skarn-vet`, pre-commit replaces the manifest's arguments. Include `--fail-on-severity` and your threshold to keep a severity gate. The manifest sets `--project-only` in `entry`, so your `args` cannot remove it.

## Distribution

The `skarn` and `skarn-vet` hooks are hosted from the same distribution repo as the GitHub Action; the `repo:`/`rev:` above track that repo and the release tag. The `.pre-commit-hooks.yaml` manifest is maintained at the root of the skarn repository and copied into the distribution repo at each release, where it is never hand-edited.
