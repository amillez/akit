#!/usr/bin/env bash
# Run install.sh, update-install.sh, ensure-install.sh, and prune-skills.sh against a throwaway HOME with a stub npx.
set -uo pipefail

usage() {
  cat <<'USAGE'
Usage: ./scripts/test-install.sh [--keep]

Runs the install scripts in a temporary HOME with a stub npx that only logs
its arguments, so nothing touches your real ~/.claude, ~/.agents, or the network.
Prints PASS or FAIL per check and exits 1 on any failure.

  --keep   Keep the temporary directory and print its path
USAGE
}

KEEP=0
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --keep) KEEP=1 ;;
  "") ;;
  *) echo "error: unexpected argument: $1" >&2; usage >&2; exit 1 ;;
esac

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BASE="$(mktemp -d)"
if [[ "$KEEP" -eq 1 ]]; then
  echo "sandbox: $BASE"
else
  trap 'rm -rf "$BASE"' EXIT
fi

mkdir -p "$BASE/bin"
cat > "$BASE/bin/npx" <<'NPX'
#!/usr/bin/env bash
echo "npx $*" >> "$HOME/npx.log"
NPX
chmod +x "$BASE/bin/npx"
export PATH="$BASE/bin:$PATH"
unset AMILLEZ_SKILLS_ROOT

failures=0
check() {
  if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi
}
has_skill() { [[ -f "$HOME/.claude/skills/$1/SKILL.md" && -f "$HOME/.agents/skills/$1/SKILL.md" ]]; }
ensure() { "$REPO/scripts/ensure-install.sh" --skills-root "$REPO" 2>&1 | tail -1; }
settings() { python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' "$HOME/.claude/settings.json"; }

AMILLEZ_SKILLS=()
for d in "$REPO"/skills/*/; do AMILLEZ_SKILLS+=("$(basename "$d")"); done

export HOME="$BASE/fresh"
mkdir -p "$HOME"
check "fresh HOME: ensure prints installed" '[[ "$(ensure)" == "amillez plugin: installed" ]]'
for s in "${AMILLEZ_SKILLS[@]}"; do
  check "fresh HOME: $s installed" 'has_skill "$s"'
done
check "fresh HOME: rules installed" '[[ -f "$HOME/.claude/rules/amillez-models.md" && -f "$HOME/.agents/rules/amillez-models.md" ]]'
check "fresh HOME: stamp written" '[[ -f "$HOME/.amillez-plugin.json" && -f "$HOME/.agents/amillez-plugin.json" ]]'
check "fresh HOME: Claude settings allow Read on the proof dir only" '[[ "$(settings)" == '"'"'{"permissions": {"allow": ["Read(~/agent-work/proof/**)"]}}'"'"' ]] || { echo "  got: $(settings 2>&1)"; false; }'

: > "$HOME/npx.log"
check "installed HOME: ensure prints already present" '[[ "$(ensure)" == "amillez plugin: already present" ]]'
check "installed HOME: ensure runs no npx" '[[ ! -s "$HOME/npx.log" ]]'

python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["permissions"]["allow"]=[]; json.dump(d, open(p, "w"))' "$HOME/.claude/settings.json"
check "missing proof Read rule: ensure prints updated" '[[ "$(ensure)" == "amillez plugin: updated" ]]'
check "missing proof Read rule: restored" '[[ "$(settings)" == '"'"'{"permissions": {"allow": ["Read(~/agent-work/proof/**)"]}}'"'"' ]]'

for s in "${AMILLEZ_SKILLS[@]}"; do
  rm -rf "$HOME/.claude/skills/$s"
  check "missing $s: ensure prints updated" '[[ "$(ensure)" == "amillez plugin: updated" ]]'
  check "missing $s: reinstalled" 'has_skill "$s"'
done

export HOME="$BASE/existing-settings"
mkdir -p "$HOME/.claude"
cat > "$HOME/.claude/settings.json" <<'JSON'
{
  "theme": "dark",
  "hooks": {"SessionStart": []},
  "permissions": {"allow": ["mcp__argent"], "deny": ["Read(./.env)"]}
}
JSON
"$REPO/scripts/update-install.sh" --skip-upstream >/dev/null 2>&1
EXPECTED='{"hooks": {"SessionStart": []}, "permissions": {"allow": ["mcp__argent", "Read(~/agent-work/proof/**)"], "deny": ["Read(./.env)"]}, "theme": "dark"}'
check "existing settings: proof Read rule appended, other keys kept" '[[ "$(settings)" == "$EXPECTED" ]] || { echo "  got: $(settings 2>&1)"; false; }'
cp "$HOME/.claude/settings.json" "$HOME/settings.before"
"$REPO/scripts/update-install.sh" --skip-upstream >/dev/null 2>&1
check "existing settings: second install leaves settings.json byte-identical" 'cmp -s "$HOME/settings.before" "$HOME/.claude/settings.json"'

export HOME="$BASE/core"
mkdir -p "$HOME"
"$REPO/scripts/install.sh" --groups core >/dev/null 2>&1
check "install --groups core: adds grill-me" 'grep -q "mattpocock/skills --skill grill-me" "$HOME/npx.log"'
check "install --groups core: adds grilling, which grill-me forwards to" 'grep -q "mattpocock/skills .*--skill grilling" "$HOME/npx.log"'
check "install --groups core: skips Argent" '! grep -q argent "$HOME/npx.log"'
check "install --groups core: skips Margelo Nitro" '! grep -q margelo/react-native-skills "$HOME/npx.log"'
MOBILE_AMILLEZ=$(python3 -c 'import json,sys; print(" ".join(sorted(e["id"] for e in json.load(open(sys.argv[1]))["amillez"] if e["group"] == "mobile")))' "$REPO/manifest.json")
CORE_ONLY=$("$REPO/scripts/install.sh" --list-skills --groups core | tr '\n' ' ')
check "install --groups core: skips manifest mobile amillez skills ($MOBILE_AMILLEZ)" '[[ "$(comm -23 <(printf "%s\n" "${AMILLEZ_SKILLS[@]}") <(printf "%s\n" $CORE_ONLY) | tr "\n" " ")" == "$MOBILE_AMILLEZ " ]]'
for s in $MOBILE_AMILLEZ; do
  check "install --groups core: $s not installed" '! has_skill "$s"'
done
check "installed --groups core: ensure --groups core prints already present" '[[ "$("$REPO/scripts/ensure-install.sh" --skills-root "$REPO" --groups core 2>&1 | tail -1)" == "amillez plugin: already present" ]]'

export HOME="$BASE/mobile"
mkdir -p "$HOME"
"$REPO/scripts/install.sh" >/dev/null 2>&1
PINS=$(python3 -c '
import json, sys
for u in json.load(open(sys.argv[1]))["upstream"]:
    if "ref" not in u: continue
    if not isinstance(u["ref"], str) or not u["ref"]: sys.exit("upstream %s: ref is not a nonempty string" % u["id"])
    print(u["id"], u["package"] + "#" + u["ref"])
' "$REPO/manifest.json") || { echo "FAIL install: read the manifest pin list"; failures=$((failures + 1)); }
check "install: manifest pins argent and margelo-react-native-skills" 'grep -q "^argent " <<<"$PINS" && grep -q "^margelo-react-native-skills " <<<"$PINS"'
while read -r id pin; do
  check "install: $id uses the manifest ref ($pin)" 'grep -qF "skills add $pin " "$HOME/npx.log" || { echo "  install.sh ran: $(grep -F "${pin%%#*}" "$HOME/npx.log")"; false; }'
done <<<"$PINS"

export HOME="$BASE/skip-upstream"
mkdir -p "$HOME"
"$REPO/scripts/update-install.sh" --skip-upstream >/dev/null 2>&1
check "update-install --skip-upstream: runs no npx" '[[ ! -s "$HOME/npx.log" ]]'
for s in "${AMILLEZ_SKILLS[@]}"; do
  check "update-install --skip-upstream: $s installed" 'has_skill "$s"'
done
check "update-install --skip-upstream: stamp written" '[[ -f "$HOME/.amillez-plugin.json" ]]'

check "fresh HOME: no prune backup dir when nothing is listed" '[[ ! -e "$BASE/fresh/.agent-work-skill-prune-backup" ]]'

export HOME="$BASE/prune"
mkdir -p "$HOME"
"$REPO/scripts/update-install.sh" --skip-upstream >/dev/null 2>&1
seed() { mkdir -p "$HOME/$1" && echo "---" > "$HOME/$1/SKILL.md"; }
seed .claude/skills/expo-ui
seed .agents/skills/expo-ui
seed .agents/skills/expo-native-ui
mkdir -p "$HOME/elsewhere/expo-native-ui" && ln -s "$HOME/elsewhere/expo-native-ui" "$HOME/.claude/skills/expo-native-ui"
seed .codex/skills/react-native-nitro-fetch
seed .claude/skills/my-own-skill
seed .codex/skills/orchestrate-agents
seed .codex/skills/api-design
seed .codex/skills/my-codex-skill
seed .codex/skills/.system/imagegen
cat > "$HOME/.agents/.skill-lock.json" <<'JSON'
{"version": 3, "skills": {"expo-ui": {"source": "expo/skills"}, "expo-native-ui": {"source": "expo/skills"}, "expo-dev-client": {"source": "expo/skills"}, "mine": {"source": "me/skills"}}}
JSON
BACKUP="$HOME/.agent-work-skill-prune-backup/$(date +%F)"
check "prune: --pending lists the strays" '[[ "$("$REPO/scripts/prune-skills.sh" --pending | wc -l | tr -d " ")" == 9 ]]'
check "prune: --pending moves nothing" '[[ -d "$HOME/.claude/skills/expo-ui" && ! -e "$BASE/prune/.agent-work-skill-prune-backup" ]]'
check "prune: ensure prints updated when a prune is pending" '[[ "$(ensure)" == "amillez plugin: updated" ]]'
for p in .claude/skills/expo-ui .agents/skills/expo-ui .agents/skills/expo-native-ui .claude/skills/expo-native-ui .codex/skills/react-native-nitro-fetch .codex/skills/orchestrate-agents .codex/skills/api-design; do
  check "prune: $p moved out" '[[ ! -e "$HOME/$p" && ! -L "$HOME/$p" ]]'
  check "prune: $p in the dated backup" '[[ -e "$BACKUP/$p" || -L "$BACKUP/$p" ]]'
  check "prune: $p logged" 'grep -qF "$HOME/$p -> $BACKUP/$p" "$HOME/.agent-work-skill-prune-backup/prune.log"'
done
check "prune: symlinked stray moved as a link, target kept" '[[ -L "$BACKUP/.claude/skills/expo-native-ui" && -d "$HOME/elsewhere/expo-native-ui" ]]'
for p in .claude/skills/my-own-skill .codex/skills/my-codex-skill .codex/skills/.system/imagegen; do
  check "prune: unlisted $p left alone" '[[ -f "$HOME/$p/SKILL.md" ]]'
done
check "prune: current orchestrate-agents in ~/.claude and ~/.agents kept" 'has_skill orchestrate-agents'
check "prune: lock drops expo-ui and expo-native-ui only" '[[ "$(python3 -c "import json,sys; print(\" \".join(sorted(json.load(open(sys.argv[1]))[\"skills\"])))" "$HOME/.agents/.skill-lock.json")" == "expo-dev-client mine" ]]'
check "prune: lock backed up first" 'grep -q expo-native-ui "$BACKUP/skill-lock.json"'
check "prune: ensure prints already present once pruned" '[[ "$(ensure)" == "amillez plugin: already present" ]]'
lock_expo_ui() { python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["expo-ui"]={"source":"expo/skills"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"; }
seed .claude/skills/expo-ui && echo run2 > "$HOME/.claude/skills/expo-ui/SKILL.md" && lock_expo_ui
"$REPO/scripts/prune-skills.sh" >/dev/null
ln -s "$HOME/gone" "$HOME/.claude/skills/expo-ui" && lock_expo_ui
"$REPO/scripts/prune-skills.sh" >/dev/null
check "prune: three prunes the same day keep every folder backup" '[[ "$(cat "$BACKUP/.claude/skills/expo-ui/SKILL.md")" == "---" && "$(cat "$BACKUP/.claude/skills/expo-ui-1/SKILL.md")" == run2 && -L "$BACKUP/.claude/skills/expo-ui-2" ]]'
check "prune: three prunes the same day keep every lock backup" '[[ -f "$BACKUP/skill-lock.json" && -f "$BACKUP/skill-lock-1.json" && -f "$BACKUP/skill-lock-2.json" ]]'
check "prune: lock rewrite leaves no temp file" '[[ -z "$(ls -A "$HOME/.agents" | grep prune)" ]]'

python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["prune"]=[{"id":"t","names":["orchestrate-agents","expo-dev-client"],"roots":["~/.claude/skills"]}]; json.dump(m,open(sys.argv[2],"w"))' "$REPO/manifest.json" "$HOME/guard-manifest.json"
seed .claude/skills/expo-dev-client
"$REPO/scripts/prune-skills.sh" --manifest "$HOME/guard-manifest.json" >/dev/null 2>&1
check "prune: a listed name akit still installs is kept" 'has_skill orchestrate-agents && [[ -f "$HOME/.claude/skills/expo-dev-client/SKILL.md" ]]'

python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["prune"]=[{"id":"t","names":["synced",".system"],"roots":["~/.claude/skills","~/.codex/skills"]}]; json.dump(m,open(sys.argv[2],"w"))' "$REPO/manifest.json" "$HOME/protected-manifest.json"
seed .claude/skills/synced
"$REPO/scripts/prune-skills.sh" --manifest "$HOME/protected-manifest.json" >/dev/null 2>&1
check "prune: synced/ and .system/ never moved" '[[ -f "$HOME/.claude/skills/synced/SKILL.md" && -f "$HOME/.codex/skills/.system/imagegen/SKILL.md" ]]'

seed .claude/skills/expo-ui
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["expo-ui"]={"source":"my/skills"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"
check "prune: a folder locked to another source is not pending" '! "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1'
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "prune: a folder locked to another source is kept with its lock entry" '[[ -f "$HOME/.claude/skills/expo-ui/SKILL.md" ]] && grep -q my/skills "$HOME/.agents/.skill-lock.json"'

echo '{' > "$HOME/.agents/.skill-lock.json"
seed .codex/skills/api-design
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "prune: malformed lock makes --pending exit 2" '[[ $rc == 2 ]]'
check "prune: malformed lock makes ensure fail, not report already present" '! "$REPO/scripts/ensure-install.sh" --skills-root "$REPO" >"$HOME/ensure.out" 2>&1 && ! grep -q "already present" "$HOME/ensure.out" && grep -q JSONDecodeError "$HOME/ensure.out"'
check "prune: malformed lock moves nothing" '[[ -f "$HOME/.codex/skills/api-design/SKILL.md" ]]'
mkdir -p "$BASE/nopy" && ln -sf "$(command -v bash)" "$(command -v dirname)" "$BASE/nopy/"
rc=0; PATH="$BASE/nopy" "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "prune: missing python3 makes --pending exit 2" '[[ $rc == 2 ]]'

export HOME="$BASE/prune-argent"
mkdir -p "$HOME"
"$REPO/scripts/update-install.sh" --skip-upstream >/dev/null 2>&1
ARGENT_CURRENT=(argent-create-e2e argent-lens argent-metro-debugger argent-profiler argent-targets argent-ui-testing)
ARGENT_RETIRED=(
  argent-android-emulator-setup
  argent-device-interact
  argent-ios-device-interact
  argent-ios-device-setup
  argent-ios-simulator-setup
  argent-macos-app-interact
  argent-native-profiler
  argent-qa-e2e
  argent-react-native-app-workflow
  argent-react-native-optimization
  argent-react-native-profiler
  argent-screen-recording
  argent-screenshot-diff
  argent-settings-permissions
  argent-test-ui-flow
  argent-tv-interact
)
seed_argent() {
  local s
  for s in "$@"; do seed ".claude/skills/$s"; seed ".agents/skills/$s"; done
  python3 -c 'import json,sys; json.dump({"version": 3, "skills": {n: {"source": "software-mansion/argent"} for n in sys.argv[2:]}}, open(sys.argv[1], "w"))' "$HOME/.agents/.skill-lock.json" "$@"
}
seed_argent "${ARGENT_CURRENT[@]}" "${ARGENT_RETIRED[@]}"
check "argent upgrade from v0.34.0: ensure prints updated" '[[ "$(ensure)" == "amillez plugin: updated" ]]'
for s in "${ARGENT_RETIRED[@]}"; do
  check "argent upgrade: retired $s gone from both roots" '[[ ! -e "$HOME/.claude/skills/$s" && ! -e "$HOME/.agents/skills/$s" ]]'
done
for s in "${ARGENT_CURRENT[@]}"; do
  check "argent upgrade: current $s kept in both roots" 'has_skill "$s"'
done
check "argent upgrade: lock keeps the 6 current skills only" '[[ "$(python3 -c "import json,sys; print(\" \".join(sorted(json.load(open(sys.argv[1]))[\"skills\"])))" "$HOME/.agents/.skill-lock.json")" == "${ARGENT_CURRENT[*]}" ]]'
check "argent upgrade: ensure prints already present once pruned" '[[ "$(ensure)" == "amillez plugin: already present" ]]'

ARGENT_V034=(argent-create-e2e argent-lens argent-metro-debugger "${ARGENT_RETIRED[@]}")
sorted() { printf '%s\n' "$@" | sort | xargs; }
argent_in() { sorted $(ls "$HOME/$1/skills" | grep '^argent-'); }
argent_lock() { sorted $(python3 -c 'import json,sys; print(*json.load(open(sys.argv[1]))["skills"])' "$HOME/.agents/.skill-lock.json"); }
retired_left() { local s; for s in "${ARGENT_RETIRED[@]}"; do [[ -f "$HOME/$1/skills/$s/SKILL.md" ]] && echo "$s"; done | xargs; }
ensure_core() { "$REPO/scripts/ensure-install.sh" --skills-root "$REPO" --groups core 2>&1 | tail -1; }
dangling() { find "$HOME/.claude/skills" "$HOME/.agents/skills" -maxdepth 1 -type l ! -exec test -e {} \; -print; }
ALL_V034="$(sorted "${ARGENT_V034[@]}")"
ALL_RETIRED="${ARGENT_RETIRED[*]}"

mkdir -p "$BASE/bin-argent"
cat > "$BASE/bin-argent/npx" <<NPX
#!/usr/bin/env bash
echo "npx \$*" >> "\$HOME/npx.log"
[[ "\$*" == *"skills add $(sed -n 's/^argent //p' <<<"$PINS") --skill * --agent * "* ]] || exit 0
for s in ${ARGENT_CURRENT[*]}; do
  for r in .claude .agents; do mkdir -p "\$HOME/\$r/skills/\$s" && echo "---" > "\$HOME/\$r/skills/\$s/SKILL.md"; done
done
NPX
chmod +x "$BASE/bin-argent/npx"
PLAIN_PATH="$PATH"
export PATH="$BASE/bin-argent:$PATH"
for cmd in "update-install.sh --skip-upstream" "install.sh --groups core"; do
  export HOME="$BASE/argent-old-${cmd%%.*}"
  mkdir -p "$HOME/.agents"
  seed_argent "${ARGENT_V034[@]}"
  "$REPO"/scripts/$cmd >/dev/null 2>&1
  check "argent v0.34.0 only, $cmd: all 19 kept in both roots" '[[ "$(argent_in .claude)" == "$ALL_V034" && "$(argent_in .agents)" == "$ALL_V034" ]]'
  check "argent v0.34.0 only, $cmd: all 19 lock entries kept" '[[ "$(argent_lock)" == "$ALL_V034" ]]'
  : > "$HOME/npx.log"
  check "argent v0.34.0 only, $cmd: two ensure --groups core runs print already present and run no npx" '[[ "$(ensure_core)$(ensure_core)" == "amillez plugin: already presentamillez plugin: already present" && ! -s "$HOME/npx.log" ]]'
  check "argent v0.34.0 only, $cmd: a default ensure then prints updated" '[[ "$(ensure)" == "amillez plugin: updated" ]]'
  check "argent v0.34.0 only, $cmd: that ensure leaves the 6 current skills in both roots" '[[ "$(argent_in .claude)" == "${ARGENT_CURRENT[*]}" && "$(argent_in .agents)" == "${ARGENT_CURRENT[*]}" ]]'
  check "argent v0.34.0 only, $cmd: that ensure drops the 16 lock entries" '[[ "$(argent_lock)" == "argent-create-e2e argent-lens argent-metro-debugger" ]]'
  : > "$HOME/npx.log"
  check "argent v0.34.0 only, $cmd: the next default ensure prints already present and runs no npx" '[[ "$(ensure)" == "amillez plugin: already present" && ! -s "$HOME/npx.log" ]]'
done
export PATH="$PLAIN_PATH"

export HOME="$BASE/argent-copies"
mkdir -p "$HOME/.agents"
seed_argent "${ARGENT_V034[@]}"
seed .claude/skills/argent-targets && seed .claude/skills/argent-ui-testing
"$REPO/scripts/prune-skills.sh" >/dev/null
check "argent copies: 2 of 3 replacements in a root prune nothing there" '[[ "$(retired_left .claude)" == "$ALL_RETIRED" ]]'
seed .claude/skills/argent-profiler
"$REPO/scripts/prune-skills.sh" >/dev/null
check "argent copies: all 3 in ~/.claude only prune the 16 there" '[[ "$(argent_in .claude)" == "${ARGENT_CURRENT[*]}" ]]'
check "argent copies: ~/.agents without them keeps its 19 and the lock" '[[ "$(argent_in .agents)" == "$ALL_V034" && "$(argent_lock)" == "$ALL_V034" ]]'
check "argent copies: --pending lists the 16 waiting folders and lock entries" '[[ "$("$REPO/scripts/prune-skills.sh" --pending | wc -l | tr -d " ")" == 32 ]]'
rc=0; "$REPO/scripts/prune-skills.sh" --pending --ready >/dev/null 2>&1 || rc=$?
check "argent copies: --pending --ready exits 1" '[[ $rc == 1 ]]'
for s in argent-targets argent-ui-testing argent-profiler; do seed ".agents/skills/$s"; done
"$REPO/scripts/prune-skills.sh" >/dev/null
check "argent copies: all 3 in both roots prune the 16 and their lock entries" '[[ "$(argent_in .claude)" == "${ARGENT_CURRENT[*]}" && "$(argent_in .agents)" == "${ARGENT_CURRENT[*]}" && "$(argent_lock)" == "argent-create-e2e argent-lens argent-metro-debugger" ]]'

for linked in .claude .agents; do
  [[ "$linked" == .claude ]] && real=.agents || real=.claude
  for first in "$real" "$linked"; do
    export HOME="$BASE/argent-links-$linked-$first"
    mkdir -p "$HOME/.agents"
    seed_argent "${ARGENT_V034[@]}"
    for s in "${ARGENT_V034[@]}"; do
      [[ "$s" == argent-tv-interact ]] && continue
      rm -r "$HOME/$linked/skills/$s" && ln -s "../../$real/skills/$s" "$HOME/$linked/skills/$s"
    done
    ln -s "$HOME/$linked/skills/argent-qa-e2e" "$HOME/$linked/skills/my-qa"
    ln -s argent-lens "$HOME/$linked/skills/my-lens"
    for s in argent-targets argent-ui-testing argent-profiler; do seed "$first/skills/$s"; done
    "$REPO/scripts/prune-skills.sh" >/dev/null
    label="argent links, ~/$linked into ~/$real, only ~/$first ready"
    [[ "$first" == .claude ]] && other=.agents || other=.claude
    check "$label: no dangling symlink" '[[ -z "$(dangling)" ]]'
    check "$label: the 15 linked skills stay readable in both roots" '[[ "$(retired_left "$first")" == "${ARGENT_RETIRED[*]:0:15}" && "$(retired_left "$other")" == "$ALL_RETIRED" ]]'
    for s in argent-targets argent-ui-testing argent-profiler; do seed "$other/skills/$s"; done
    "$REPO/scripts/prune-skills.sh" >/dev/null
    B="$HOME/.agent-work-skill-prune-backup/$(date +%F)"
    check "$label, then both: folders and links gone, no dangling symlink" '[[ "$(argent_in .claude)" == "${ARGENT_CURRENT[*]}" && "$(argent_in .agents)" == "${ARGENT_CURRENT[*]}" && ! -L "$HOME/$linked/skills/my-qa" && -z "$(dangling)" ]]'
    check "$label, then both: folder and links are in the backup" '[[ -f "$B/$real/skills/argent-qa-e2e/SKILL.md" && -L "$B/$linked/skills/argent-qa-e2e" && -L "$B/$linked/skills/my-qa" ]]'
    check "$label, then both: a link to a current skill is kept" '[[ -f "$HOME/$linked/skills/my-lens/SKILL.md" ]]'
  done
done

export HOME="$BASE/argent-foreign-link"
mkdir -p "$HOME/.agents"
seed_argent "${ARGENT_CURRENT[@]}" argent-qa-e2e
rm -r "$HOME/.claude/skills/argent-qa-e2e" && ln -s "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/mine"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["mine"]={"source":"me/skills"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "argent link locked to another source: link and folder kept" '[[ -f "$HOME/.claude/skills/mine/SKILL.md" && -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" ]]'
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "argent link locked to another source: nothing stays pending" '[[ $rc == 1 ]]'

# `/.`, a trailing slash, and `sub/..` are the same folder. A foreign lock keeps it.
export HOME="$BASE/argent-dot-foreign"
mkdir -p "$HOME/shared/argent-qa-e2e" "$HOME/.agents"
echo body > "$HOME/shared/argent-qa-e2e/SKILL.md"
seed_argent "${ARGENT_CURRENT[@]}"
ln -s "$HOME/shared/argent-qa-e2e" "$HOME/.claude/skills/argent-qa-e2e"
ln -s "$HOME/.claude/skills/argent-qa-e2e/." "$HOME/.agents/skills/my-qa"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["argent-qa-e2e"]={"source":"software-mansion/argent"}; d["skills"]["my-qa"]={"source":"me/skills"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "dot target locked to another source: my-qa stays readable and the retired symlink stays" '[[ -f "$HOME/.agents/skills/my-qa/SKILL.md" && -L "$HOME/.claude/skills/argent-qa-e2e" && -f "$HOME/shared/argent-qa-e2e/SKILL.md" && -z "$(dangling)" ]]'
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "dot target locked to another source: nothing stays pending" '[[ $rc == 1 ]]'

export HOME="$BASE/argent-dot-alias"
mkdir -p "$HOME/shared/argent-qa-e2e/sub" "$HOME/.agents"
echo body > "$HOME/shared/argent-qa-e2e/SKILL.md"
seed_argent "${ARGENT_CURRENT[@]}"
ln -s "$HOME/shared/argent-qa-e2e" "$HOME/.claude/skills/argent-qa-e2e"
ln -s "$HOME/.claude/skills/argent-qa-e2e/." "$HOME/.agents/skills/my-qa"
ln -s "$HOME/.claude/skills/argent-qa-e2e/" "$HOME/.agents/skills/my-slash"
ln -s "$HOME/.claude/skills/argent-qa-e2e/sub/.." "$HOME/.claude/skills/my-dotdot"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["argent-qa-e2e"]={"source":"software-mansion/argent"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"
"$REPO/scripts/prune-skills.sh" >/dev/null
B="$HOME/.agent-work-skill-prune-backup/$(date +%F)"
check "dot aliases: my-qa, my-slash, and my-dotdot move with the retired symlink" '[[ ! -e "$HOME/.agents/skills/my-qa" && ! -L "$HOME/.agents/skills/my-qa" && ! -e "$HOME/.agents/skills/my-slash" && ! -L "$HOME/.agents/skills/my-slash" && ! -e "$HOME/.claude/skills/my-dotdot" && ! -L "$HOME/.claude/skills/my-dotdot" && ! -e "$HOME/.claude/skills/argent-qa-e2e" && ! -L "$HOME/.claude/skills/argent-qa-e2e" && -z "$(dangling)" ]]'
check "dot aliases: the links are in the backup and the shared directory stays" '[[ -L "$B/.agents/skills/my-qa" && -L "$B/.agents/skills/my-slash" && -L "$B/.claude/skills/my-dotdot" && -L "$B/.claude/skills/argent-qa-e2e" && -f "$HOME/shared/argent-qa-e2e/SKILL.md" ]]'
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "dot aliases: nothing stays pending" '[[ $rc == 1 ]]'

# agents/my-qa -> claude/my-qa -> the retired directory. A stop between moves must stay listed.
skill_plan() { "$REPO/scripts/prune-skills.sh" --pending 2>/dev/null | grep -v '#' || true; }
backup_move() {
  local src="$1" rel dir base path n
  rel="${src#"$HOME"/}"
  dir="$HOME/.agent-work-skill-prune-backup/$(date +%F)/$(dirname "$rel")"
  mkdir -p "$dir"
  base="$(basename "$src")"
  path="$dir/$base"
  n=0
  while [[ -e "$path" || -L "$path" ]]; do
    n=$((n + 1))
    path="$dir/$base-$n"
  done
  mv "$src" "$path"
}
chain_home() {
  export HOME="$1"
  mkdir -p "$HOME/.agents"
  seed_argent "${ARGENT_CURRENT[@]}"
  rm -rf "$HOME/.claude/skills/argent-qa-e2e" "$HOME/.agents/skills/argent-qa-e2e"
  mkdir -p "$HOME/.agents/skills/argent-qa-e2e"
  echo retired > "$HOME/.agents/skills/argent-qa-e2e/SKILL.md"
  ln -s "../../.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/my-qa"
  ln -s "../../.claude/skills/my-qa" "$HOME/.agents/skills/my-qa"
  python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["argent-qa-e2e"]={"source":"software-mansion/argent"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"
}
for stop in 1 2 3; do
  chain_home "$BASE/argent-interrupt-$stop"
  plan="$(skill_plan)"
  check "interrupt after $stop: the chain plans three moves" '[[ "$(printf "%s\n" "$plan" | grep -c .)" == 3 ]]'
  n=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    n=$((n + 1))
    [[ "$n" -le "$stop" ]] && backup_move "$line"
  done <<<"$plan"
  rest="$(skill_plan)"
  expect="$(printf "%s\n" "$plan" | tail -n +"$((stop + 1))" | grep -v '^$' || true)"
  check "interrupt after $stop: --pending lists the unfinished moves" '[[ "$(printf "%s\n" "$rest" | sort)" == "$(printf "%s\n" "$expect" | sort)" ]]'
  check "interrupt after $stop: --pending still lists the lock entry" 'grep -q "#argent-qa-e2e" <<<"$("$REPO/scripts/prune-skills.sh" --pending 2>/dev/null)"'
  "$REPO/scripts/prune-skills.sh" >/dev/null
  check "interrupt after $stop: retry finishes the chain and leaves no dangling symlink" '[[ -z "$(dangling)" && ! -e "$HOME/.claude/skills/my-qa" && ! -L "$HOME/.claude/skills/my-qa" && ! -e "$HOME/.agents/skills/my-qa" && ! -L "$HOME/.agents/skills/my-qa" && ! -e "$HOME/.agents/skills/argent-qa-e2e" ]]'
  rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
  check "interrupt after $stop: nothing stays pending" '[[ $rc == 1 ]]'
done

# Exit the real prune right after its Nth move, or just before the first one for 0.
mkdir -p "$BASE/stop"
cat > "$BASE/stop/sitecustomize.py" <<'PY'
import os, shutil
move, left = shutil.move, int(os.environ["PRUNE_STOP_AFTER"])
def stopping_move(src, dst):
    global left
    if left:
        move(src, dst)
        left -= 1
    if not left:
        os._exit(99)
shutil.move = stopping_move
PY
stop_after() { PYTHONPATH="$BASE/stop" PRUNE_STOP_AFTER="$1" "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1; }

chain_home "$BASE/argent-strand"
rm "$HOME/.agents/skills/my-qa"
mkdir -p "$HOME/.agent-work-skill-prune-backup/$(date +%F)/.claude/skills"
ln -s /tmp/not-a-retired-skill "$HOME/.agent-work-skill-prune-backup/$(date +%F)/.claude/skills/my-qa"
stop_after 1
ln -s "../../.claude/skills/my-qa" "$HOME/.agents/skills/my-qa"
pending="$("$REPO/scripts/prune-skills.sh" --pending 2>/dev/null || true)"
check "stranded chain: --pending lists the dangling alias, the folder, and the lock" 'grep -q "$HOME/.agents/skills/my-qa" <<<"$pending" && grep -q "$HOME/.agents/skills/argent-qa-e2e" <<<"$pending" && grep -q "#argent-qa-e2e" <<<"$pending"'
"$REPO/scripts/prune-skills.sh" >/dev/null
check "stranded chain: retry removes the dangling alias and the folder" '[[ -z "$(dangling)" && ! -L "$HOME/.agents/skills/my-qa" && ! -e "$HOME/.agents/skills/my-qa" && ! -e "$HOME/.agents/skills/argent-qa-e2e" ]]'
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "stranded chain: nothing stays pending" '[[ $rc == 1 ]]'

export HOME="$BASE/argent-finished-strand"
mkdir -p "$HOME/.agents"
seed_argent "${ARGENT_CURRENT[@]}"
ln -s "../../.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/my-qa"
"$REPO/scripts/prune-skills.sh" >/dev/null
ln -s "../../.claude/skills/my-qa" "$HOME/.agents/skills/my-qa"
ln -s "$HOME/gone" "$HOME/.agents/skills/my-gone"
check "finished strand, folder and lock entry already gone: --pending lists only the dangling alias" '[[ "$(skill_plan)" == "$HOME/.agents/skills/my-qa" ]]'
"$REPO/scripts/prune-skills.sh" >/dev/null
check "finished strand: the alias is gone, and a dangling link that never led to a retired skill stays" '[[ "$(dangling)" == "$HOME/.agents/skills/my-gone" ]]'
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "finished strand: nothing stays pending" '[[ $rc == 1 ]]'

for stop in 0 1 2 3 4; do
  chain_home "$BASE/argent-stop-$stop"
  ln -s "$HOME/.agents/skills/my-qa/." "$HOME/.claude/skills/a-qa"
  rc=0; stop_after "$stop" || rc=$?
  check "prune stopped after move $stop of 4: no dangling symlink" '[[ $rc == 99 && -z "$(dangling)" ]]'
  check "prune stopped after move $stop of 4: --pending lists the $((4 - stop)) left and the lock entry" '[[ "$(skill_plan | grep -c .)" == $((4 - stop)) ]] && "$REPO/scripts/prune-skills.sh" --pending | grep -q "#argent-qa-e2e"'
  "$REPO/scripts/prune-skills.sh" >/dev/null
  rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
  check "prune stopped after move $stop of 4: the retry finishes and nothing stays pending" '[[ $rc == 1 && -z "$(dangling)" && "$(sorted $(ls "$HOME/.claude/skills"))" == "${ARGENT_CURRENT[*]}" && "$(sorted $(ls "$HOME/.agents/skills"))" == "${ARGENT_CURRENT[*]}" ]]'
done

export HOME="$BASE/argent-suffix"
mkdir -p "$HOME/.agents"
seed_argent "${ARGENT_CURRENT[@]}"
seed .agents/skills/argent-qa-e2e
ln -s "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/my-qa-1"
"$REPO/scripts/prune-skills.sh" >/dev/null
B="$HOME/.agent-work-skill-prune-backup/$(date +%F)"
ln -s "$HOME/.claude/skills/my-qa" "$HOME/.agents/skills/my-gone"
rc=0; pending="$("$REPO/scripts/prune-skills.sh" --pending 2>/dev/null)" || rc=$?
check "backup suffix: a link to my-qa, which never existed, is not pending after my-qa-1 moved" '[[ -L "$B/.claude/skills/my-qa-1" && $rc == 1 && -z "$pending" ]]'
"$REPO/scripts/prune-skills.sh" >/dev/null
check "backup suffix: that link stays" '[[ -L "$HOME/.agents/skills/my-gone" ]]'
ln -s "$HOME/.claude/skills/my-qa-1" "$HOME/.agents/skills/my-alias"
check "backup suffix: a link to the moved my-qa-1 is pending" '[[ "$(skill_plan)" == "$HOME/.agents/skills/my-alias" ]]'
printf '{"from": "cut off' >> "$HOME/.agent-work-skill-prune-backup/moves.jsonl"
ln -s "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/my-late"
"$REPO/scripts/prune-skills.sh" >/dev/null
ln -s "$HOME/.claude/skills/my-late" "$HOME/.agents/skills/my-later"
check "cut-off move record: the moves recorded after it still count" '[[ "$(skill_plan)" == "$HOME/.agents/skills/my-later" ]]'

mkdir -p "$BASE/case" && if [[ -d "$BASE/CASE" ]]; then
  locked_to() { python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["argent-qa-e2e"]={"source":sys.argv[2]}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json" "$1"; }
  case_home() {
    export HOME="$1"
    mkdir -p "$HOME/.agents" "$HOME/shared/qa"
    echo body > "$HOME/shared/qa/SKILL.md"
    seed_argent "${ARGENT_CURRENT[@]}"
    ln -s "$HOME/shared/qa" "$HOME/.claude/skills/Argent-QA-e2e"
    locked_to software-mansion/argent
  }
  case_home "$BASE/argent-case-entry"
  check "Argent-QA-e2e: --pending lists the link once, then the lock entry" '[[ "$("$REPO/scripts/prune-skills.sh" --pending)" == "$HOME/.claude/skills/Argent-QA-e2e"$'"'\n'"'"$HOME/.agents/.skill-lock.json#argent-qa-e2e" ]]'
  rc=0; "$REPO/scripts/install.sh" --skip-upstream >/dev/null 2>&1 || rc=$?
  check "Argent-QA-e2e: install.sh moves the link once, drops the lock entry, and reaches the stamp" '[[ $rc == 0 && ! -L "$HOME/.claude/skills/Argent-QA-e2e" && "$(argent_lock)" == "${ARGENT_CURRENT[*]}" && -f "$HOME/.amillez-plugin.json" && "$(grep -c "^.* pruned (argent-consolidated): " "$HOME/.agent-work-skill-prune-backup/prune.log")" == 1 ]]'
  case_home "$BASE/argent-case-foreign"
  locked_to me/skills
  rc=0; "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1 || rc=$?
  check "Argent-QA-e2e: a lock entry from another source still keeps it" '[[ $rc == 0 && -f "$HOME/.claude/skills/Argent-QA-e2e/SKILL.md" ]] && grep -q me/skills "$HOME/.agents/.skill-lock.json"'
  case_home "$BASE/argent-case-root"
  mv "$HOME/.claude/skills/Argent-QA-e2e" "$HOME/.agents/skills/" && rm -r "$HOME/.claude/skills" && ln -s "$HOME/.AGENTS/Skills" "$HOME/.claude/skills"
  rc=0; "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1 || rc=$?
  check "~/.claude/skills -> ~/.AGENTS/Skills: the shared entry moves once" '[[ $rc == 0 && ! -L "$HOME/.agents/skills/Argent-QA-e2e" && "$(argent_lock)" == "${ARGENT_CURRENT[*]}" ]]'
  python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["prune"]=[{"id":"t","names":["orchestrate-agents"],"roots":["~/.claude/skills"]}]; json.dump(m,open(sys.argv[2],"w"))' "$REPO/manifest.json" "$HOME/guard-manifest.json"
  mkdir -p "$HOME/.agents/skills/Orchestrate-Agents"
  "$REPO/scripts/prune-skills.sh" --manifest "$HOME/guard-manifest.json" >/dev/null 2>&1
  check "Orchestrate-Agents: a name akit still installs is kept in any letter case" '[[ -d "$HOME/.agents/skills/Orchestrate-Agents" ]]'

  chain_home "$BASE/argent-case-strand"
  rm "$HOME/.agents/skills/my-qa"
  rc=0; stop_after 1 || rc=$?
  ln -s "$HOME/.claude/skills/MY-QA" "$HOME/.agents/skills/my-alias"
  ln -s "$HOME/.claude/skills/MY-GONE" "$HOME/.agents/skills/my-gone"
  check "stranded MY-QA: --pending lists the alias and the folder" '[[ $rc == 99 && "$(skill_plan | sort)" == "$HOME/.agents/skills/argent-qa-e2e"$'"'\n'"'"$HOME/.agents/skills/my-alias" ]]'
  "$REPO/scripts/prune-skills.sh" >/dev/null
  check "stranded MY-QA: the retry moves the alias and keeps a link that never led to a retired skill" '[[ "$(dangling)" == "$HOME/.agents/skills/my-gone" && ! -e "$HOME/.agents/skills/argent-qa-e2e" ]]'
  ln -s "$HOME/.agents/skills/ARGENT-QA-E2E" "$HOME/.claude/skills/my-upper"
  "$REPO/scripts/prune-skills.sh" >/dev/null
  check "stranded ARGENT-QA-E2E: a link to the retired folder that already left moves too" '[[ "$(dangling)" == "$HOME/.agents/skills/my-gone" ]]'
else
  echo "skip: letter-case checks need a case-insensitive disk"
fi

export HOME="$BASE/argent-spellings"
mkdir -p "$HOME/.agents"
seed_argent "${ARGENT_CURRENT[@]}" argent-qa-e2e
ln -s "$HOME/.agents/skills" "$HOME/via"
ln -s "$HOME/via//argent-lens/.././argent-qa-e2e//" "$HOME/.claude/skills/my-mixed"
ln -s "../../.agents/skills/argent-qa-e2e/../argent-lens" "$HOME/.claude/skills/my-through"
ln -s "$HOME/.agents/skills/argent-lens/." "$HOME/.claude/skills/my-lens"
ln -s "$HOME/.agents/.skill-lock.json/x" "$HOME/.claude/skills/my-file"
ln -s my-loop "$HOME/.claude/skills/my-loop"
[[ -d "$HOME/.AGENTS" ]] && ln -s "$HOME/.AGENTS/Skills/Argent-QA-e2e" "$HOME/.claude/skills/my-case"
"$REPO/scripts/prune-skills.sh" >/dev/null
check "link spellings: every link that goes through the retired folder moves with it, in any letter case the disk accepts" '[[ ! -e "$HOME/.agents/skills/argent-qa-e2e" && ! -L "$HOME/.claude/skills/my-mixed" && ! -L "$HOME/.claude/skills/my-through" && ! -L "$HOME/.claude/skills/my-case" ]]'
check "link spellings: a dot link to a current skill, a broken link, and a loop stay" '[[ -f "$HOME/.claude/skills/my-lens/SKILL.md" && -L "$HOME/.claude/skills/my-file" && -L "$HOME/.claude/skills/my-loop" ]]'

export HOME="$BASE/prune-alias"
mkdir -p "$HOME/.codex"
"$REPO/scripts/update-install.sh" --skip-upstream >/dev/null 2>&1
seed .agents/skills/api-design
ln -s "$HOME/.agents/skills" "$HOME/.codex/skills"
check "alias: ~/.codex/skills -> ~/.agents/skills has nothing pending" '! "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1'
check "alias: ensure prints already present" '[[ "$(ensure)" == "amillez plugin: already present" ]]'
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "alias: installed skills behind the alias kept" 'has_skill orchestrate-agents && [[ -f "$HOME/.agents/skills/api-design/SKILL.md" ]]'
check "alias: no backup made" '[[ ! -e "$HOME/.agent-work-skill-prune-backup" ]]'
rm "$HOME/.codex/skills"
mkdir -p "$BASE/outside/api-design" && ln -s "$BASE/outside" "$HOME/.codex/skills"
check "outside HOME: a root resolving outside HOME is not pending" '! "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1'
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "outside HOME: nothing moved" '[[ -d "$BASE/outside/api-design" ]]'
rm "$HOME/.codex/skills" && seed .codex/skills/api-design
mkdir -p "$BASE/outside-backup" && ln -s "$BASE/outside-backup" "$HOME/.agent-work-skill-prune-backup"
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "backup outside HOME: --pending exits 2" '[[ $rc == 2 ]]'
check "backup outside HOME: ensure fails, not report updated or already present" '! "$REPO/scripts/ensure-install.sh" --skills-root "$REPO" >"$HOME/ensure.out" 2>&1 && ! grep -q "amillez plugin:" "$HOME/ensure.out" && grep -q "outside HOME" "$HOME/ensure.out"'
check "backup outside HOME: nothing moved" '[[ -f "$HOME/.codex/skills/api-design/SKILL.md" && -z "$(ls -A "$BASE/outside-backup")" ]]'

if [[ "$failures" -gt 0 ]]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
