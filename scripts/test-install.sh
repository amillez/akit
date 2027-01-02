#!/usr/bin/env bash
# Run install.sh, update-install.sh, ensure-install.sh, and prune-skills.sh against a throwaway HOME with a stub npx.
set -uo pipefail

usage() {
  cat <<'USAGE'
Usage: ./scripts/test-install.sh [--keep]

Runs the install scripts in a temporary HOME with a stub npx that only logs
its arguments, so nothing touches your real ~/.claude, ~/.agents, or the network.
Prints PASS or FAIL per check and exits 1 on any failure.
Needs ruby with its yaml library, plus python3.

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

ruby -ryaml -e 'YAML.parse_stream("a: b")' >/dev/null 2>&1 ||
  { echo "error: test-install.sh needs ruby with its yaml library (check: ruby -ryaml -e 'YAML')" >&2; exit 1; }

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
# Codex ignores all of agents/openai.yaml, and so invokes the skill implicitly, when one field fails to deserialize.
# CODEX mirrors its structs: https://github.com/openai/codex/blob/rust-v0.179.0/codex-rs/skills/src/metadata.rs
# Psych also reads yes, no, on, and off as booleans, so BOOL reads the raw scalar and rejects anything but true or false.
INVOCATION_RB='
BOOL = ->(node) { !node.quoted && node.value.match?(/\A(true|True|TRUE|false|False|FALSE)\z/) }
PORT = ->(node) { !node.quoted && node.value.match?(/\A\d+\z/) && node.value.to_i <= 65535 }
PRODUCT = ->(node) { %w[chatgpt CHATGPT codex CODEX atlas ATLAS].include?(node.value) }
TEXT = ->(_) { true }
CODEX = {
  "interface" => %w[display_name short_description icon_small icon_large brand_color default_prompt].to_h { |key| [key, TEXT] },
  "dependencies" => { "tools" => [
    %w[type value description transport command url].to_h { |key| [key, TEXT] }
      .merge("oauth" => { "callbackPort" => PORT, "callback_port" => PORT })
  ] },
  "policy" => { "allow_implicit_invocation" => BOOL, "products" => [PRODUCT] }
}

def fields(node)
  node.children.each_slice(2).select { |key, _| key.scalar? }.to_h { |key, value| [key.value, value] }
end

def check_shape(node, shape, name)
  case shape
  when Hash
    node.mapping? or abort "#{name}: expected a mapping"
    fields(node).each { |key, value| check_shape(value, shape[key], "#{name}: #{key}") if shape[key] }
  when Array
    node.sequence? or abort "#{name}: expected a list"
    node.children.each { |item| check_shape(item, shape[0], name) }
  else
    node.scalar? && shape.call(node) or abort "#{name}: invalid value"
  end
end

agent, dir = ARGV
if agent == "claude"
  path = "#{dir}/SKILL.md"
  yaml = File.read(path, encoding: "UTF-8")[/\A---\s*\n(.*?)^---\s*$/m, 1] or abort "#{path}: no frontmatter"
else
  path = "#{dir}/agents/openai.yaml"
  yaml = File.exist?(path) ? File.read(path, encoding: "UTF-8") : ""
end
docs = YAML.parse_stream(yaml).children
docs.size > 1 and abort "#{path}: more than one YAML document"
(puts "implicit"; exit) if docs.empty?
docs[0].grep(Psych::Nodes::Mapping).each do |mapping|
  keys = mapping.children.each_slice(2).map(&:first).select(&:scalar?).map(&:value)
  keys.uniq.size == keys.size or abort "#{path}: duplicate key in #{keys.join(", ")}"
end
docs[0].root.mapping? or abort "#{path}: expected a mapping"
top = fields(docs[0].root)
if agent == "claude"
  value, explicit = top["disable-model-invocation"], "true"
  value.nil? || (value.scalar? && value.value.match?(/\A(true|True|TRUE|false|False|FALSE)\z/)) or abort "#{path}: disable-model-invocation is not true or false"
else
  policy = top["policy"]
  top.delete("policy") if policy && policy.scalar? && !policy.quoted && policy.value.match?(/\A(|~|null|Null|NULL)\z/)
  top.each { |key, node| check_shape(node, CODEX[key], "#{path}: #{key}") if CODEX[key] }
  value, explicit = top["policy"] && fields(top["policy"])["allow_implicit_invocation"], "false"
end
puts value && value.value.downcase == explicit ? "explicit-only" : "implicit"
'
invocation() { ruby -ryaml -e "$INVOCATION_RB" "$1" "$2"; }
SLASH_ONLY=""
for s in "${AMILLEZ_SKILLS[@]}"; do
  for root in .agents .claude; do
    mode=$(invocation claude "$HOME/$root/skills/$s")
    [[ "$mode" == explicit-only ]] && SLASH_ONLY="$SLASH_ONLY $s"
    check "fresh HOME: ~/$root/skills/$s is ${mode:-unreadable} in SKILL.md and for Codex" '[[ -n "$mode" && "$(invocation codex "$HOME/$root/skills/$s")" == "$mode" ]]'
  done
done
check "fresh HOME: frontmatter lists slash-only skills" '[[ -n "$SLASH_ONLY" ]]'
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
check "prune: --pending lists the strays" '[[ "$("$REPO/scripts/prune-skills.sh" --pending 2>/dev/null | wc -l | tr -d " ")" == 8 ]]'
check "prune: --pending reports a listed symlink" '"$REPO/scripts/prune-skills.sh" --pending 2>&1 >/dev/null | grep -qF "skip: $HOME/.claude/skills/expo-native-ui is a symlink to $HOME/elsewhere/expo-native-ui"'
check "prune: --pending moves nothing" '[[ -d "$HOME/.claude/skills/expo-ui" && ! -e "$BASE/prune/.agent-work-skill-prune-backup" ]]'
check "prune: ensure prints updated when a prune is pending" '[[ "$(ensure)" == "amillez plugin: updated" ]]'
for p in .claude/skills/expo-ui .agents/skills/expo-ui .agents/skills/expo-native-ui .codex/skills/react-native-nitro-fetch .codex/skills/orchestrate-agents .codex/skills/api-design; do
  check "prune: $p moved out" '[[ ! -e "$HOME/$p" && ! -L "$HOME/$p" ]]'
  check "prune: $p in the dated backup" '[[ -e "$BACKUP/$p" || -L "$BACKUP/$p" ]]'
  check "prune: $p logged" 'grep -qF "$HOME/$p -> $BACKUP/$p" "$HOME/.agent-work-skill-prune-backup/prune.log"'
done
check "prune: a listed symlink stays, and so does its folder" '[[ "$(readlink "$HOME/.claude/skills/expo-native-ui")" == "$HOME/elsewhere/expo-native-ui" && -d "$HOME/elsewhere/expo-native-ui" ]]'
for p in .claude/skills/my-own-skill .codex/skills/my-codex-skill .codex/skills/.system/imagegen; do
  check "prune: unlisted $p left alone" '[[ -f "$HOME/$p/SKILL.md" ]]'
done
check "prune: current orchestrate-agents in ~/.claude and ~/.agents kept" 'has_skill orchestrate-agents'
check "prune: lock drops expo-ui and expo-native-ui only" '[[ "$(python3 -c "import json,sys; print(\" \".join(sorted(json.load(open(sys.argv[1]))[\"skills\"])))" "$HOME/.agents/.skill-lock.json")" == "expo-dev-client mine" ]]'
check "prune: lock backed up first" 'grep -q expo-native-ui "$BACKUP/skill-lock.json"'
check "prune: ensure prints already present once pruned" '[[ "$(ensure)" == "amillez plugin: already present" ]]'
lock_expo_ui() { python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["expo-ui"]={"source":"expo/skills"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"; }
seed .claude/skills/expo-ui && echo run2 > "$HOME/.claude/skills/expo-ui/SKILL.md" && lock_expo_ui
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
seed .claude/skills/expo-ui && echo run3 > "$HOME/.claude/skills/expo-ui/SKILL.md" && lock_expo_ui
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "prune: three prunes the same day keep every folder backup" '[[ "$(cat "$BACKUP/.claude/skills/expo-ui/SKILL.md")" == "---" && "$(cat "$BACKUP/.claude/skills/expo-ui-1/SKILL.md")" == run2 && "$(cat "$BACKUP/.claude/skills/expo-ui-2/SKILL.md")" == run3 ]]'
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
HOME="$BASE/protected-case" bash -c '
  mkdir -p "$HOME/.codex/skills/.SYSTEM/imagegen" "$HOME/.claude/skills/Synced"
  echo --- > "$HOME/.codex/skills/.SYSTEM/imagegen/SKILL.md" && echo --- > "$HOME/.claude/skills/Synced/SKILL.md"'
for listed in '".system"' '".SYSTEM", "Synced"'; do
  python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["prune"]=[{"id":"t","names":json.loads("["+sys.argv[3]+"]"),"roots":["~/.claude/skills","~/.codex/skills"]}]; json.dump(m,open(sys.argv[2],"w"))' "$REPO/manifest.json" "$HOME/protected-case-manifest.json" "$listed"
  rc=0; HOME="$BASE/protected-case" "$REPO/scripts/prune-skills.sh" --manifest "$HOME/protected-case-manifest.json" --pending >/dev/null 2>&1 || rc=$?
  HOME="$BASE/protected-case" "$REPO/scripts/prune-skills.sh" --manifest "$HOME/protected-case-manifest.json" >/dev/null 2>&1
  check "prune: manifest lists $listed, .SYSTEM/ and Synced/ on disk are not pending and never moved" '[[ $rc == 1 && -f "$BASE/protected-case/.codex/skills/.SYSTEM/imagegen/SKILL.md" && -f "$BASE/protected-case/.claude/skills/Synced/SKILL.md" && ! -e "$BASE/protected-case/.agent-work-skill-prune-backup" ]]'
done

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
check "argent copies: --pending lists the 3 replacements ~/.agents lacks" '[[ "$(sorted $("$REPO/scripts/prune-skills.sh" --pending))" == "$(sorted "$HOME"/.agents/skills/argent-{targets,ui-testing,profiler})" ]]'
rc=0; "$REPO/scripts/prune-skills.sh" --pending --ready >/dev/null 2>&1 || rc=$?
check "argent copies: --pending --ready exits 1" '[[ $rc == 1 ]]'
for s in argent-targets argent-ui-testing argent-profiler; do seed ".agents/skills/$s"; done
"$REPO/scripts/prune-skills.sh" >/dev/null
check "argent copies: all 3 in both roots prune the 16 and their lock entries" '[[ "$(argent_in .claude)" == "${ARGENT_CURRENT[*]}" && "$(argent_in .agents)" == "${ARGENT_CURRENT[*]}" && "$(argent_lock)" == "argent-create-e2e argent-lens argent-metro-debugger" ]]'

# The 6 current skills in both roots, the retired argent-qa-e2e folder in ~/.agents only, and its lock entry.
retired_qa_home() {
  export HOME="$1"
  mkdir -p "$HOME/.agents"
  seed_argent "${ARGENT_CURRENT[@]}" argent-qa-e2e
  rm -r "$HOME/.claude/skills/argent-qa-e2e"
}
set_lock() { python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"][sys.argv[2]]={"source":sys.argv[3]}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json" "$1" "$2"; }
not_pending() { local rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?; [[ $rc == 1 ]]; }

# A symlink, given by its name in ~/.claude/skills and its text, leads to or through the retired folder.
while read -r name text; do
  retired_qa_home "$BASE/argent-link-$name"
  ln -s "${text/#\~/$HOME}" "$HOME/.claude/skills/$name"
  before="$(readlink "$HOME/.claude/skills/$name")"
  "$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
  check "symlink $name -> $text: link, retired folder, and lock entry stay" '[[ "$(readlink "$HOME/.claude/skills/$name")" == "$before" && -f "$HOME/.claude/skills/$name/SKILL.md" && -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" ]] && argent_lock | grep -qw argent-qa-e2e'
  check "symlink $name -> $text: link and folder reported, nothing pending" 'grep -qF "skip: $HOME/.claude/skills/$name is a symlink to $before" "$HOME/prune.err" && grep -qF "skip: $HOME/.agents/skills/argent-qa-e2e stays" "$HOME/prune.err" && not_pending'
done <<'LINKS'
argent-qa-e2e ../../.agents/skills/argent-qa-e2e
my-qa ~/.agents/skills/argent-qa-e2e
my-lens ../../.agents/skills/argent-qa-e2e/../argent-lens
LINKS

retired_qa_home "$BASE/argent-link-elsewhere"
ln -s "$HOME/gone" "$HOME/.claude/skills/argent-tv-interact" && ln -s ../../.agents/skills/argent-lens "$HOME/.claude/skills/my-lens"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
check "symlinks that lead elsewhere or nowhere: both stay and are reported, the retired folder moves" '[[ -L "$HOME/.claude/skills/argent-tv-interact" && -L "$HOME/.claude/skills/my-lens" && ! -e "$HOME/.agents/skills/argent-qa-e2e" ]] && grep -qF "skip: $HOME/.claude/skills/argent-tv-interact is a symlink" "$HOME/prune.err" && grep -qF "skip: $HOME/.claude/skills/my-lens is a symlink" "$HOME/prune.err"'

# The symlink in ~/.claude/skills points at ~/via, a symlink outside the roots.
retired_qa_home "$BASE/argent-link-indirect"
ln -s "$HOME/.agents/skills/argent-qa-e2e/../argent-lens" "$HOME/via" && ln -s "$HOME/via" "$HOME/.claude/skills/my-lens"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
check "symlink my-lens -> ~/via -> argent-qa-e2e/../argent-lens: both links, the retired folder, and its lock entry stay" '[[ "$(readlink "$HOME/.claude/skills/my-lens")" == "$HOME/via" && "$(readlink "$HOME/via")" == "$HOME/.agents/skills/argent-qa-e2e/../argent-lens" && -f "$HOME/.claude/skills/my-lens/SKILL.md" && -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" ]] && argent_lock | grep -qw argent-qa-e2e'
check "symlink my-lens -> ~/via -> argent-qa-e2e/../argent-lens: folder reported, nothing pending" 'grep -qF "skip: $HOME/.agents/skills/argent-qa-e2e stays, because the symlink $HOME/.claude/skills/my-lens" "$HOME/prune.err" && not_pending'

retired_qa_home "$BASE/argent-link-indirect-elsewhere"
ln -s "$HOME/.agents/skills/argent-lens" "$HOME/via" && ln -s "$HOME/via" "$HOME/.claude/skills/my-lens"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "symlink my-lens -> ~/via -> argent-lens: the link still works, the retired folder and its lock entry go" '[[ -f "$HOME/.claude/skills/my-lens/SKILL.md" && ! -e "$HOME/.agents/skills/argent-qa-e2e" && "$(argent_lock)" == "${ARGENT_CURRENT[*]}" ]]'

for kind in cycle 41-hops; do
  retired_qa_home "$BASE/argent-link-$kind"
  if [[ "$kind" == cycle ]]; then
    ln -s hop2 "$HOME/hop1" && ln -s hop1 "$HOME/hop2"
  else
    for i in {1..40}; do ln -s "hop$((i + 1))" "$HOME/hop$i"; done
    ln -s .agents/skills/argent-lens "$HOME/hop41"
  fi
  ln -s "$HOME/hop1" "$HOME/.claude/skills/my-hops"
  "$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
  check "symlink into a chain that can't be traced ($kind): link, retired folder, and lock entry stay and are reported, nothing pending" '[[ -L "$HOME/.claude/skills/my-hops" && -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" ]] && argent_lock | grep -qw argent-qa-e2e && grep -qF "skip: $HOME/.agents/skills/argent-qa-e2e stays, because the symlink $HOME/.claude/skills/my-hops" "$HOME/prune.err" && not_pending'
done

export PATH="$BASE/bin-argent:$PATH"
export HOME="$BASE/argent-held"
mkdir -p "$HOME/.agents"
seed_argent "${ARGENT_V034[@]}"
"$REPO/scripts/install.sh" --skip-upstream >/dev/null 2>&1
for s in "${ARGENT_RETIRED[@]}"; do
  for r in .claude .agents; do ln -s "$HOME/$r/skills/$s" "$HOME/$r/skills/my-$s"; done
done
rm "$HOME/.agents/.skill-lock.json"
check "v0.34.0 with a symlink to every retired folder and no lock: ensure --groups core prints already present" '[[ "$(ensure_core)" == "amillez plugin: already present" ]]'
check "v0.34.0 with a symlink to every retired folder and no lock: a default ensure prints updated" '[[ "$(ensure)" == "amillez plugin: updated" ]]'
check "v0.34.0 with a symlink to every retired folder and no lock: the 6 current skills are installed, the 16 folders stay" '[[ "$(argent_in .claude)" == "$(sorted "${ARGENT_CURRENT[@]}" "${ARGENT_RETIRED[@]}")" && "$(argent_in .agents)" == "$(argent_in .claude)" ]]'
check "v0.34.0 with a symlink to every retired folder and no lock: the next ensure prints already present" '[[ "$(ensure)" == "amillez plugin: already present" ]]'
export PATH="$PLAIN_PATH"

retired_qa_home "$BASE/argent-case-lock"
set_lock ARGENT-QA-E2E me/skills
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "lock key ARGENT-QA-E2E from another source: the folder and both lock entries stay, nothing pending" '[[ -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" && "$(argent_lock)" == "$(sorted "${ARGENT_CURRENT[@]}" argent-qa-e2e ARGENT-QA-E2E)" ]] && not_pending'

if [[ -d "$HOME/.AGENTS" ]]; then
  retired_qa_home "$BASE/argent-case-folder"
  mv "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.agents/skills/ARGENT-QA-E2E"
  "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
  check "folder ARGENT-QA-E2E: moved, and its lock entry dropped" '[[ ! -e "$HOME/.agents/skills/argent-qa-e2e" && "$(argent_lock)" == "${ARGENT_CURRENT[*]}" ]]'

  retired_qa_home "$BASE/argent-case-link"
  ln -s "$HOME/.AGENTS/Skills/Argent-QA-e2e" "$HOME/.claude/skills/my-qa"
  "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
  check "symlink to .AGENTS/Skills/Argent-QA-e2e: link and folder stay" '[[ -L "$HOME/.claude/skills/my-qa" && -f "$HOME/.claude/skills/my-qa/SKILL.md" ]]'

  retired_qa_home "$BASE/argent-case-root"
  rm -r "$HOME/.claude/skills" && ln -s "$HOME/.AGENTS/Skills" "$HOME/.claude/skills"
  check "~/.claude/skills -> ~/.AGENTS/Skills: the folder is pending once" '[[ "$("$REPO/scripts/prune-skills.sh" --pending | grep -c "/argent-qa-e2e$")" == 1 ]]'
  rc=0; "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1 || rc=$?
  check "~/.claude/skills -> ~/.AGENTS/Skills: the prune moves it once, drops its lock entry, and exits 0" '[[ $rc == 0 && ! -e "$HOME/.agents/skills/argent-qa-e2e" && "$(argent_lock)" == "${ARGENT_CURRENT[*]}" ]] && not_pending'

  retired_qa_home "$BASE/userhome"
  mv "$HOME/.agents" "$HOME/relocated" && ln -s "$BASE/USERHOME/relocated" "$HOME/.agents"
  "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
  check "~/.agents -> USERHOME/relocated with HOME userhome: the folder moves, its lock entry goes, nothing pending" '[[ ! -e "$HOME/relocated/skills/argent-qa-e2e" && "$(argent_lock)" == "${ARGENT_CURRENT[*]}" ]] && not_pending'

  retired_qa_home "$BASE/userhome-backup"
  mkdir "$HOME/backup" && ln -s "$BASE/USERHOME-BACKUP/backup" "$HOME/.agent-work-skill-prune-backup"
  rc=0; "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1 || rc=$?
  check "backup dir -> USERHOME-BACKUP/backup with HOME userhome-backup: the folder moves there" '[[ $rc == 0 && -f "$HOME/backup/$(date +%F)/.agents/skills/argent-qa-e2e/SKILL.md" ]]'

  export HOME="$BASE/case-installed"
  mkdir -p "$HOME/.codex"
  "$REPO/scripts/install.sh" --skip-upstream >/dev/null 2>&1
  ln -s "$HOME/.AGENTS/Skills" "$HOME/.codex/skills"
  python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["prune"]=[{"id":"t","names":["Orchestrate-Agents"],"roots":["~/.codex/skills","~/.claude/skills"]}]; json.dump(m,open(sys.argv[2],"w"))' "$REPO/manifest.json" "$HOME/guard-manifest.json"
  "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
  "$REPO/scripts/prune-skills.sh" --manifest "$HOME/guard-manifest.json" >/dev/null 2>&1
  check "installed orchestrate-agents: kept behind ~/.codex/skills -> ~/.AGENTS/Skills and when listed as Orchestrate-Agents" 'has_skill orchestrate-agents'
else
  echo "skip: 7 letter-case checks need a case-insensitive disk"
fi

# prune.log must be a file of its own, so no log line lands outside HOME.
for kind in symlink hardlink; do
  retired_qa_home "$BASE/argent-log-$kind"
  mkdir -p "$HOME/.agent-work-skill-prune-backup"
  echo "external file" > "$BASE/external-$kind"
  [[ "$kind" == symlink ]] && flag=-s || flag=
  ln $flag "$BASE/external-$kind" "$HOME/.agent-work-skill-prune-backup/prune.log"
  rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
  check "prune.log is a $kind to a file outside HOME: --pending exits 2" '[[ $rc == 2 ]]'
  rc=0; "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1 || rc=$?
  check "prune.log is a $kind to a file outside HOME: the prune exits 2, moves nothing, and leaves that file alone" '[[ $rc == 2 && -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" && "$(cat "$BASE/external-$kind")" == "external file" ]]'
done

retired_qa_home "$BASE/argent-agents-outside"
seed .claude/skills/argent-qa-e2e
mv "$HOME/.agents" "$BASE/outside-agents" && ln -s "$BASE/outside-agents" "$HOME/.agents"
cp "$BASE/outside-agents/.skill-lock.json" "$BASE/outside-lock.before"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "~/.agents outside HOME: the ~/.claude copy moves, the folder and lock outside stay as they were" '[[ ! -e "$HOME/.claude/skills/argent-qa-e2e" && -f "$BASE/outside-agents/skills/argent-qa-e2e/SKILL.md" ]] && cmp -s "$BASE/outside-agents/.skill-lock.json" "$BASE/outside-lock.before"'

seed .claude/skills/argent-qa-e2e && rm -r "$BASE/outside-agents/skills/argent-qa-e2e"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
check "~/.agents outside HOME with no retired folder left to hold the lock: the lock still stays as it was and is reported" '[[ ! -e "$HOME/.claude/skills/argent-qa-e2e" ]] && cmp -s "$BASE/outside-agents/.skill-lock.json" "$BASE/outside-lock.before" && grep -qF "resolves outside HOME, lock left as is" "$HOME/prune.err"'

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
