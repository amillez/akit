# akit

Allowlisted engineering skills for **Claude Code and Codex**.

Policy on when to use what lives in [`amillez/ai-eng-practices`](https://github.com/amillez/ai-eng-practices). This repo holds the skill bodies, the model rules template, and the install scripts, so no device keeps hand-copied skill folders.

## Install model

| Pack | Where it lives | How |
| --- | --- | --- |
| **Amillez plugin** (amillez skills, model rules, allowlisted upstream packs) | **Device user root** | `./scripts/install.sh` → `~/.claude/skills`, `~/.agents/skills`; rules → `~/.claude/rules/amillez-models.md`, `~/.agents/rules/amillez-models.md`; proof Read allow rule → `~/.claude/settings.json`; stamp → `~/.amillez-plugin.json` |
| **Project skills** (e.g. `verify-*`) | **The project repo** | `.claude/skills/<name>/` and `.agents/skills/<name>/`, committed with the project |

The install scripts never write into project trees. A project may also commit copies of selected stack skills under `.claude/skills/` and `.agents/skills/` as a mirror for teammates.

## Install

### 1. Clone this repo (or pull latest)

```bash
git clone git@github.com:amillez/akit.git ~/agent-work/akit
# or, if already cloned:
cd ~/agent-work/akit && git pull
```

### 2. Install at user root

```bash
cd ~/agent-work/akit
./scripts/install.sh                 # default: core + mobile
# ./scripts/install.sh --groups core           # core only
# ./scripts/install.sh --groups mobile         # core still included + mobile
# ./scripts/install.sh --groups core,mobile    # same as default
```

`install.sh` adds the allowlisted upstream packs with `npx skills add`, copies the amillez skills under `skills/` for the chosen groups into `~/.agents/skills` and `~/.claude/skills`, copies `templates/models.md` to the user rules dirs, merges the allow rules in `templates/claude-settings.json` into `~/.claude/settings.json`, and writes `~/.amillez-plugin.json` (and `~/.agents/amillez-plugin.json`). The only allow rule is `Read(~/agent-work/proof/**)`. It lets an auto-mode Claude Code session read proof screenshots without stopping on the first-read-outside-the-working-directories prompt. The merge adds missing entries and leaves every other key alone.

**Groups** (see `manifest.json` `groups` and the per-entry `group` tags):

| Group | Always? | Contents |
| --- | --- | --- |
| `core` | **yes** (even with `--groups mobile`) | `amillez-mode`, `grill-me`, `grilling`, `orchestrate-agents`, `create-verification-skill`, `maintain-verification-skill`, `setup-amillez-models`, `typescript-best-practices`, `correct`, `blast-radius`, `reflect`, `show-me-your-work`, `figure-it-out`, `unslop`, `draft-upstream`, `sharpen`, `reframe`, `create-formal-verification-skill`, `maintain-formal-verification-skill`, `statechart`, `review-guide` |
| `mobile` | no | Argent, `animate-expo`, `apple-design`, `review-animations`, `expo-dev-client`, `expo-upgrade`, `react-native-best-practices`, `uniwind`, Margelo Nitro modules, `simfleet` |

Default is **core+mobile**. `--groups core` skips mobile.

Mobile work also needs the **Argent CLI** on the device (skills alone are not enough):

```bash
npm install -g @swmansion/argent@0.39.0
argent init -y --no-telemetry --global
```

The `simfleet` skill needs the **simfleet CLI** and its device tools. Skip this block on a host that does not run simfleet. The skill falls back to the Argent setup skills when `simfleet serve` is not up.

```bash
brew install bun
bun add -g simfleet@0.1.1
brew install mobai-app/tap/simslim baguette watchman
brew tap kdbhalala/avdslim https://github.com/kdbhalala/avdslim.git && brew install avdslim scrcpy
```

### 3. Ensure the install before coding

Run this before every coding session. Bots and agents run it automatically per the [`ai-eng-practices`](https://github.com/amillez/ai-eng-practices) policy.

```bash
cd ~/agent-work/akit
./scripts/ensure-install.sh
```

- The pack counts as installed when the stamp exists and every amillez skill the chosen groups install (`install.sh --list-skills`) is in both `~/.claude/skills` and `~/.agents/skills`, every allow rule in `templates/claude-settings.json` is in `~/.claude/settings.json`, and no skill that is due for a prune (`prune-skills.sh --pending`) is left in `~/.claude/skills`, `~/.agents/skills`, or `~/.codex/skills`.
- If the stamp is missing, it runs `update-install.sh` and prints `amillez plugin: installed`. If a amillez skill or an allow rule is missing, or a prune is pending, it refreshes and prints `amillez plugin: updated`. Otherwise it prints `amillez plugin: already present`.
- `--force` refreshes even when the pack is present. `--groups` works as in `install.sh`.

### Scripts

- **`ensure-install.sh`**. The required entry point before coding. It is idempotent. It detects the pack and installs or refreshes it at user root.
- **`update-install.sh`**. Refreshes user-root skills, copies `templates/models.md` to `~/.claude/rules/amillez-models.md` and `~/.agents/rules/amillez-models.md`, and rewrites the stamp. `--skip-upstream` skips the npx packs. `--skip-skills` refreshes only the rules and the stamp.
- **`install.sh`**. Full install: upstream packs, amillez skills, the prune, user rules, the Claude settings allow rules, and the stamp. `--skip-upstream` skips the npx packs.
- **`prune-skills.sh`**. Moves each skill on the `manifest.json` `prune` list (excluded or renamed skills an older akit or its upstream packs installed) from the dirs that entry names to `~/.agent-work-skill-prune-backup/<date>/`, and logs each move there in `prune.log`. A skill matches only under its exact listed name. Entries with `lockSource` also leave `~/.agents/.skill-lock.json`, so `npx skills update -g` does not restore them. Entries with `requires` wait until the dir holds every skill named there. A listed name in `~/.claude/skills` that is a symlink to the real folder of the same name in `~/.agents/skills`, or the other way round, spelled `$HOME/<dir>/<name>` or `../../<dir>/<name>`, moves with that folder, the link first, once both dirs are ready. Every other symlink stays where it is and is reported on stderr. That covers chains, other letter cases, other spellings of the path, and your own links such as `my-qa`. A folder one of them leads into stays too, so no symlink is left dangling. Nothing else moves, so your own skills stay. A name akit still installs is never pruned, and nothing under `synced/` or `.system/` moves, in any letter case. To undo, move the folder back. `--pending` lists what to move, waiting skills included, so a default `ensure-install.sh` installs what they wait for. `--pending --ready` leaves the waiting ones out, and `ensure-install.sh --groups core` uses it. `install.sh` runs it.
- **`claude-settings.sh`**. Merges `templates/claude-settings.json` allow rules into `~/.claude/settings.json`. `--check` exits 1 when one is missing.
- **`test-install.sh`**. Runs the three install scripts against a temporary `HOME` with a stub `npx`. Run it after changing any install script.
- **`test-statechart.sh`**. Runs the `statechart` launcher on real TLC to check the bug fixes our copy adds to upstream. Run it after changing `skills/statechart/scripts/`.
- **`check-links.sh`**. Checks relative Markdown links and their anchors.
- **`update-upstream.sh`**. See [Keeping skills up to date](#keeping-skills-up-to-date).

## Allowlist

Grouped as **core** and **mobile** in `manifest.json`, selectable with `--groups` on `install.sh`, `ensure-install.sh`, and `update-install.sh`.

| Skill | Group | Source | When |
| --- | --- | --- | --- |
| All Argent `argent-*` | mobile | `software-mansion/argent` (pinned tag in `manifest.json`) | Skill description |
| `animate-expo` | mobile | `emilkowalski/skills` | Building animations |
| `apple-design` | mobile | `emilkowalski/skills` | Building UIs |
| `review-animations` | mobile | `emilkowalski/skills` | Reviewing or critiquing animation and motion (Emil craft bar). Upstream sets `disable-model-invocation: true`, so the model never invokes it on its own. Launch prompts name it for critique passes. |
| `grill-me` | core | `mattpocock/skills` | Stress-test a plan before build |
| `grilling` | core | `mattpocock/skills` | Holds the `grill-me` content. Upstream `grill-me` only forwards to it. |
| `expo-dev-client` | mobile | `expo/skills` | Build and distribute Expo development clients locally or via TestFlight for internal testing. For production TestFlight releases and store submission, use `eas-app-stores`. |
| `expo-upgrade` | mobile | `expo/skills` | Skill description (Expo SDK upgrades, dependency conflicts, deprecated packages, cache cleanup) |
| `react-native-best-practices` | mobile | `software-mansion-labs/skills` | Skill description, when writing, reviewing, or debugging any React Native or Expo code |
| `uniwind` | mobile | `uni-stack/uniwind` | Skill description, when building or debugging Uniwind className styling in RN |
| `amillez-mode` | core | **amillez** (pstack `poteto-mode` port, MIT; see `skills/amillez-mode/UPSTREAM.md`) | **Required** working mode for every coding agent (single agent or Orca worker). Launch prompts name it explicitly. |
| `orchestrate-agents` | core | **amillez** (brief template and retry rules adapted from pstack, MIT; see `skills/orchestrate-agents/UPSTREAM.md`) | Size gate, then Orca with an Opus 5.5 xHigh coordinator for large work. Worker briefs name `amillez-mode`, which every invoked coding agent loads. |
| `create-verification-skill` | core | **amillez** (pstack port, MIT; see `skills/create-verification-skill/UPSTREAM.md`) | Generate a project-local `verify-<app>` skill: Launch, Doctor, Drive, Evidence, Cleanup, an agent-friendly app CLI (dev setup, seeding, test users, reset, open a feature), and a feature map |
| `maintain-verification-skill` | core | **amillez** (pstack port, MIT; see `skills/maintain-verification-skill/UPSTREAM.md`) | Keep a project `verify-<app>` skill, its feature map, and its app CLI honest |
| `setup-amillez-models` | core | **amillez** | Pick the session's model lane from the policy and install or update the user-level model rules (`templates/models.md`) |
| `typescript-best-practices` | core | **amillez** (pstack port, MIT; see `skills/typescript-best-practices/UPSTREAM.md`) | Skill description, when reading, writing, or reviewing any `.ts` or `.tsx` file. Claude Code also scopes it with `paths`. |
| `correct` | core | **amillez** (pstack port, MIT; see `skills/correct/UPSTREAM.md`) | `/correct`, a standalone skill that holds the whole procedure for making each mistake agents repeat in a repo impossible. Sets `disable-model-invocation: true`, so the model never invokes it on its own. amillez-mode's repeated-correction trigger names it. |
| `blast-radius` | core | **amillez** (pstack port, MIT; see `skills/blast-radius/UPSTREAM.md`) | `/blast-radius`, a standalone skill that holds the whole procedure for finding what a change could break beyond the diff and proving the one fact it is safe because of. Sets `disable-model-invocation: true`, so the model never invokes it on its own. amillez-mode's untrusted-diff trigger names it. |
| `reflect` | core | **amillez** (pstack port, MIT; see `skills/reflect/UPSTREAM.md`) | `/reflect`, a standalone skill that holds the whole procedure for mining a finished Claude Code or Codex session log with three reviewers on different model lanes and routing the learnings to concrete skill or ai-eng-practices edits, as one small PR for review or a hand-off to the weekly garden. Sets `disable-model-invocation: true`, so the model never invokes it on its own. amillez-mode's reflect trigger names it. |
| `show-me-your-work` | core | **amillez** (pstack port, MIT; see `skills/show-me-your-work/UPSTREAM.md`) | `/show-me-your-work`, a standalone skill that holds the whole format for a reviewable TSV decision trail on long, autonomous, or multi-phase work, its audit against the run's own Claude Code or Codex session log, and a cross-model review before handing back. Sets `disable-model-invocation: true`, so the model never invokes it on its own. amillez-mode's long-work trigger and its playbooks name it. |
| `figure-it-out` | core | **amillez** (pstack port, MIT; see `skills/figure-it-out/UPSTREAM.md`) | `/figure-it-out`, a standalone skill that holds the whole procedure for designing and running a bespoke, auditable workflow when no narrower playbook fits or one agent owns a long migration, an ambitious multi-part change, or work reviewed after stepping away. It frames a falsifiable done predicate, scales rigor to the task, runs a hypothesis loop, and keeps a decision trail via `show-me-your-work`. Work that needs parallel workers goes to Orca instead. Sets `disable-model-invocation: true`, so the model never invokes it on its own. amillez-mode's no-fitting-playbook and size-gate triggers name it. |
| `unslop` | core | **amillez** (pstack port, MIT; see `skills/unslop/UPSTREAM.md`) | `/unslop`, a standalone skill that holds the whole slop-pattern catalog for cutting AI tells from any writing, byte-for-byte upstream. Sets `disable-model-invocation: true`, so the model never invokes it on its own. amillez-mode's prose trigger, its playbooks and technical-writing reference, and the `show-me-your-work` and `blast-radius` skills link it. |
| `draft-upstream` | core | **amillez** | Draft an issue or PR for a third-party open-source repo. It searches upstream for duplicates first, builds a minimal public repro with a scrub checklist, runs `unslop` on the text, and opens the draft only in the `amillez/<repo>` fork. It never writes to the upstream repo and ends with the fork draft URL and the exact text for Agustín to file. Omits `disable-model-invocation`, so the model loads it whenever a task is about to file upstream. Works without amillez-mode. |
| `sharpen` | core | **amillez** (pstack port, MIT; see `skills/sharpen/UPSTREAM.md`) | `/sharpen`, a standalone skill that answers four questions about a task: what a top professional would add, the rawest material they would start from, the methods and tools they would use, and what outside check would show the result is right. It then returns only a rewritten prompt and does not do the task. Byte-for-byte upstream. Sets `disable-model-invocation: true`, so the model never invokes it on its own. |
| `reframe` | core | **amillez** (pstack port, MIT; see `skills/reframe/UPSTREAM.md`) | `/reframe`, a standalone skill that teaches the expert words for what the operator is building. It ranks 8 to 12 terms by how much each would change what gets built, each with a checked citation, borrows words from neighboring fields that solved the same problem, and names what the operator missed. It then rewrites their description with the new words. When the description could name more than one problem, it lists those problems first. Byte-for-byte upstream. Sets `disable-model-invocation: true`, so the model never invokes it on its own. |
| `create-formal-verification-skill` | core | **amillez** (pstack port, MIT; see `skills/create-formal-verification-skill/UPSTREAM.md`) | `/create-formal-verification-skill`, a standalone skill that picks the code where a bug costs the most and tests reach the least, formally verifies one property of it with whichever tool fits, and leaves a project-local verify skill that records what it covers and the commit it was last confirmed at. Sets `disable-model-invocation: true`, so the model never invokes it on its own. Its hand-off names `maintain-formal-verification-skill`. |
| `maintain-formal-verification-skill` | core | **amillez** (pstack port, MIT; see `skills/maintain-formal-verification-skill/UPSTREAM.md`) | `/maintain-formal-verification-skill`, a standalone skill that brings a formal verify skill back in line after code changes that skipped it, and reports each check as in sync, updated, bug, or blocked. Byte-for-byte upstream. Sets `disable-model-invocation: true`, so the model never invokes it on its own. |
| `statechart` | core | **amillez** (pstack copy, MIT; see `skills/statechart/UPSTREAM.md`) | `/statechart`, a standalone skill that checks a small TLA+ model with TLC, draws it as a Mermaid statechart, and reports the shortest path to each state that breaks a rule. Upstream's files without its tests and fixtures, plus two bug fixes listed in `UPSTREAM.md`. Needs Node 22.18+, Bun, or Deno, and TLC with Java through mise or `TLA2TOOLS` and `JAVA`. Sets `disable-model-invocation: true`, so the model never invokes it on its own. `create-formal-verification-skill` reads TLA+ results with it. |
| `review-guide` | core | **amillez** | Write the PR description as the review guide for a non-trivial PR, from the material the run already produced. Eight sections, Mermaid diagrams in the light theme, and screenshots or video attached inline with `gh pr create\|edit --attach`. It updates the body in place on each push. Nothing goes into git. Omits `disable-model-invocation`, so the model loads it at the PR-open step. amillez-mode's Opening a PR playbook names it. Skips docs-only PRs. |
| Nitro modules set (`api-design`, `build-nitro-modules`, `cpp`, `kotlin`, `swift`, `react-native-mmkv`, `nitro-fetch`, `react-native-vision-camera`) | mobile | `margelo/react-native-skills` (pinned commit in `manifest.json`) | Building native or Nitro modules |
| `simfleet` | mobile | **amillez** (`entropyconquers/simfleet` port, MIT; see `skills/simfleet/UPSTREAM.md`) | Boot, slim, restore, claim, and shut down simulators and emulators through simfleet, and run worktree lanes with leased Metro ports. Argent still drives proof. Needs the simfleet CLI (see [Install](#2-install-at-user-root)). |

Not in the pack: `autoreview`, the Superset pack, other design and planning skills, and `expo-native-ui`. Orca's own skills (`orca-cli`, `orchestration`) come from `orca skills install` on the coordinator device (see `orchestrate-agents`).

## Model rule template

| Template | Destination |
| --- | --- |
| `templates/models.md` | `~/.claude/rules/amillez-models.md` and `~/.agents/rules/amillez-models.md` (user level) |

Defaults: super defined → **Claude Haiku 5.5 Max** (Claude Code). General code, UI, and docs → **Opus 5.5 High** (Claude Code), or **Grok 4.7 xHigh** on the Grok CLI when Claude Code usage is above 70%. Orca starts it with `--agent grok`, with no model or effort flags, so `~/.grok/config.toml` sets xhigh. A direct call adds `-m grok-4.7 --reasoning-effort xhigh`. Review → **GPT 6.2 Sol High** (Codex, read-only) when the [Review row](https://github.com/amillez/ai-eng-practices/blob/main/policies/agent-use-policy.md#1-coding-host-routing) requires one. **Opus 5.5 High** (Claude Code, read-only) reviews Codex work. The brief is [code review](skills/amillez-mode/references/code-review.md). Codex writes only raster image edits that need its image tooling, per [`templates/models.md`](templates/models.md). Orca coordinator → **Opus 5.5 xHigh**. Large non-orchestration reasoning → **Fable 5.2 Medium**, then High or xHigh. Workers pick per task from the policy. Every session, review included, starts through Orca with `orca agent launch`, and a review runs inside the main agent's Orca worktree session. [Orca launches](skills/amillez-mode/references/orca-launch.md) has the verified commands. `/setup-amillez-models`, `update-install.sh`, and `install.sh` refresh the user rules. Nothing writes project `.claude/rules/` or `.agents/rules/`.

## Keeping skills up to date

The [`skills`](https://www.npmjs.com/package/skills) CLI (the tool behind `npx skills add`) manages the upstream packs (Argent, Emil, Matt, Expo, Software Mansion Labs, Uniwind, Margelo).

1. **Routine refresh.** Pull the latest for globally installed skills that the CLI tracks:

   ```bash
   npx skills update -g -y
   ```

   Or: `./scripts/update-upstream.sh`

   Packs installed at a pinned ref (Argent, Margelo) stay at that ref.

2. **Argent version bumps.** Pin the CLI and the skills tag together. Update the ref in `manifest.json` (`upstream[argent].ref`) and in `scripts/install.sh`, and the version in this README's `npm install -g @swmansion/argent` command. Then upgrade `@swmansion/argent` and re-run `./scripts/install.sh`.

   **Margelo bumps.** `margelo/react-native-skills` has no tags, so `manifest.json` pins a commit (`upstream[margelo-react-native-skills].ref`). Use the full 40-character SHA, since the `skills` CLI rejects a short one. Update the ref there and in `scripts/install.sh`, then re-run `./scripts/install.sh`.

3. **Amillez** (every directory under `skills/`). Edit under `skills/` and commit. On each device, `git pull` and run `./scripts/update-install.sh --skip-upstream`. `ensure-install.sh` only adds missing skills, so it does not pick up edits to installed ones.

4. **Lockfile.** After installs, `~/.agents/.skill-lock.json` records source URLs and hashes for the upstream packs. Prefer it and this repo's `manifest.json` over ad hoc copies.

## Layout

```
amillez-plugin.json          # pack metadata
skills/                      # amillez skills, one directory each
templates/models.md          # Claude Code and Codex model rules → user rules dirs
templates/claude-settings.json # Claude Code allow rules merged into ~/.claude/settings.json
manifest.json                # allowlist, groups, and upstream pins
scripts/install.sh           # user-root install: skills, user rules, stamp
scripts/ensure-install.sh    # required before coding: detect, then install or refresh
scripts/update-install.sh    # refresh user-root skills, rules, and stamp
scripts/claude-settings.sh   # merge or --check the Claude settings allow rules
scripts/prune-skills.sh      # move manifest-listed excluded or renamed skills to a backup dir
scripts/test-install.sh      # sandboxed test of the three install scripts
scripts/test-statechart.sh   # statechart launcher runs on real TLC
scripts/check-links.sh       # relative Markdown link and anchor check
scripts/update-upstream.sh   # npx skills update for upstream packs
```
