# amillez model defaults (Claude Code / Codex)

Session defaults for **bots and orchestrators**. Every session, review included, starts through Orca with `orca agent launch` and the flags below, on the host picked per [Pick a host](https://github.com/amillez/akit/blob/main/skills/amillez-mode/references/orca-launch.md#pick-a-host). Bots default to `agent-m1` and move to the M4 with `--environment m4` when `agent-m1` is blocked. The full commands are in [Orca launches](https://github.com/amillez/akit/blob/main/skills/amillez-mode/references/orca-launch.md). Orca flag syntax verified with Orca 1.4.237 on `agent-m1` as of 2026-10-23. `gpt-6.2-sol` (Codex 0.171.0, high) and `claude-fable-5-2` (Claude Code 2.1.329, medium) were launched through Orca on `agent-m1` on 2026-11-20. The Fable banner read "Fable 5.2 with medium effort", and the agent replied "claude-fable-5-2".

| Situation | Pick | `orca agent launch` flags |
| --- | --- | --- |
| Very direct / super defined | **Claude Haiku 5.5** · **Max** | `--agent claude --model claude-haiku-5-5 --effort max` |
| General code / some reasoning | **Opus 5.6** · **High** | `--agent claude --model claude-opus-5-6 --effort high` |
| UI work | **Opus 5.6** · **High** | `--agent claude --model claude-opus-5-6 --effort high` |
| Docs, knowledge, playbook, or policy PRs | **Opus 5.6** · **High**. Haiku is not for docs. | `--agent claude --model claude-opus-5-6 --effort high` |
| Large-work orchestration (Orca coordinator) | **Opus 5.6** · **xHigh** | `--agent claude --model claude-opus-5-6 --effort xhigh` |
| Large reasoning (non-orch) | **Fable 5.2** · **Medium** → High → xHigh | `--agent claude --model claude-fable-5-2 --effort medium` |
| Review (PR review, cross-model review of a diff, the review step in babysit or proof) | **GPT 6.2 Sol** · **High** on Codex, read-only, for Claude Code work, when the [Review row](https://github.com/amillez/ai-eng-practices/blob/main/policies/agent-use-policy.md#1-coding-host-routing) requires one. **Opus 5.6** · **High** on Claude Code, read-only, reviews Codex work. The brief is [code review](https://github.com/amillez/akit/blob/main/skills/amillez-mode/references/code-review.md) | `--agent codex --model gpt-6.2-sol --effort high`, with `--worktree path:<main worktree>` so it runs inside the main agent's Orca worktree session, never a new child worktree · for Codex work `--agent claude --model claude-opus-5-6 --effort high` |

**Workers** do **not** inherit these defaults blindly. Pick model + effort **per slice** from the policy chooser.

## Hard notes

- Leave **Fast** off unless the human explicitly asks.
- The coding agent is **Claude Code**. **Codex** runs review only, with one exception. Codex may write raster image edits, such as icons or screenshots, that need its image tooling. Scripted edits with ImageMagick or Python stay in the general-code lane (Opus 5.6 High). Source is the [Codex raster image exception](https://github.com/amillez/ai-eng-practices/blob/main/policies/agent-use-policy.md#codex-raster-image-exception).
- Never use GPT 5.6 or Opus 5.
- Never start a session with a direct `claude`, `claude -p`, or `codex exec` call. Orca runs each CLI in a tab that the user and every bot can reach.
- Permissions bypass on `agent-m1`, and on the M4 for Orca-launched bot sessions only, with the flag passed per launch per [Run on the M4](https://github.com/amillez/akit/blob/main/skills/amillez-mode/references/orca-launch.md#run-on-the-m4). Never change global settings on the M4.
- Orca tabs run without a sandbox, so a read-only role, such as a reviewer, states read-only in its prompt.
- On `agent-m1`, [amillez-mode](https://github.com/amillez/akit/blob/main/skills/amillez-mode/SKILL.md) and simfleet rules win over Argent's installer rules: respect simfleet device claims, run only the named `xcrun simctl` and `adb -s <serial>` operations, and keep Argent results out of project memory.

## Role labels → harness

| Policy label | Model id | Harness |
| --- | --- | --- |
| Haiku | `claude-haiku-5-5` (Max) | Claude Code. Super defined, mechanical |
| Opus | `claude-opus-5-6` (High; xHigh for Orca coordinator) | Claude Code. General code, UI, plans, orchestration |
| Fable | Fable 5.2 (Medium → High/xHigh) | Claude Code. Large reasoning, non-orch |
| Review | `gpt-6.2-sol` (High), read-only | Codex. Reviews Claude Code work when the Review row requires one. Opus 5.6 High on Claude Code reviews Codex work. The brief is [code review](https://github.com/amillez/akit/blob/main/skills/amillez-mode/references/code-review.md). Writes only under the raster image exception in Hard notes |

Claude Code (Opus 5.6) is the default. Codex runs review only, apart from the raster image exception in Hard notes.

## Install paths

The **amillez plugin** installs this file at **user root** (via `install.sh`, `update-install.sh`, or `/setup-amillez-models`):

- `~/.claude/rules/amillez-models.md` (Claude Code)
- `~/.agents/rules/amillez-models.md` (Codex and shared agents)

Never copy it into project `.claude/rules/` or `.agents/rules/`. Project trees hold project-specific skills (e.g. `verify-*`) and optional teammate mirrors of stack skills, under `.claude/skills/` and `.agents/skills/`.
