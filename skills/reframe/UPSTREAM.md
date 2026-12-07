# reframe upstream

`reframe` is our port of poteto's `reframe` skill from pstack. It is a separate core skill that holds the whole vocabulary lesson, so it applies without loading any other skill.

## Source

| Field | Value |
| --- | --- |
| Repo | https://github.com/cursor/plugins |
| Path | `pstack/skills/reframe/` (`SKILL.md`) |
| Compared against | `aa9d1dfec8a1e0a24e6cd71fb4f85d8ce66e75cb` (pstack `0.15.51`). The directory was added in `2dd5c0ccc5b207dc23a69759871a35954082cbf7` (#1324, 2026-11-23). It last changed in `9e278fe4d4ecd8bfe98b1b79bf4be662efb338cc` (#1326, 2026-11-23), which makes the skill list the two or three problems a vague description could be before it teaches any terms. Ours is byte-for-byte the current text. |
| License | MIT, Copyright (c) 2026 Lauren Tan. Full text in [`LICENSE-pstack`](LICENSE-pstack), copied byte-for-byte from `pstack/LICENSE`. |

The pstack pin is tracked in [`../amillez-mode/UPSTREAM.md`](../amillez-mode/UPSTREAM.md). Revisit together.

Attribution: the vocabulary lesson (ranked expert terms with checked citations, neighboring fields, what the operator missed, the rewritten description) is poteto's (Lauren Tan) work under MIT. Keep `LICENSE-pstack` next to it.

## Local changes

1. **Verbatim.** `SKILL.md` is byte-for-byte upstream, frontmatter included. It keeps `disable-model-invocation: true`, so the model never invokes it on its own and `/reframe` loads it.
2. **Skill text only.** `SKILL.md` names no host and carries no attribution. Attribution lives here.
