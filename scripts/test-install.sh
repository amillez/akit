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
check "prune: --pending reports a listed symlink into a folder outside the akit roots" '"$REPO/scripts/prune-skills.sh" --pending 2>&1 >/dev/null | grep -qF "skip: $HOME/.claude/skills/expo-native-ui is a symlink to $HOME/elsewhere/expo-native-ui"'
check "prune: --pending moves nothing" '[[ -d "$HOME/.claude/skills/expo-ui" && ! -e "$BASE/prune/.agent-work-skill-prune-backup" ]]'
check "prune: ensure prints updated when a prune is pending" '[[ "$(ensure)" == "amillez plugin: updated" ]]'
for p in .claude/skills/expo-ui .agents/skills/expo-ui .agents/skills/expo-native-ui .codex/skills/react-native-nitro-fetch .codex/skills/orchestrate-agents .codex/skills/api-design; do
  check "prune: $p moved out" '[[ ! -e "$HOME/$p" && ! -L "$HOME/$p" ]]'
  check "prune: $p in the dated backup" '[[ -e "$BACKUP/$p" || -L "$BACKUP/$p" ]]'
  check "prune: $p logged" 'grep -qF "$HOME/$p -> $BACKUP/$p" "$HOME/.agent-work-skill-prune-backup/prune.log"'
done
check "prune: a listed symlink into a folder outside the akit roots stays, and so does its folder" '[[ "$(readlink "$HOME/.claude/skills/expo-native-ui")" == "$HOME/elsewhere/expo-native-ui" && -d "$HOME/elsewhere/expo-native-ui" ]]'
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
    "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
    label="argent links, ~/$linked into ~/$real, only ~/$first ready"
    [[ "$first" == .claude ]] && other=.agents || other=.claude
    check "$label: no dangling symlink" '[[ -z "$(dangling)" ]]'
    check "$label: the 15 linked skills stay readable in both roots" '[[ "$(retired_left "$first")" == "${ARGENT_RETIRED[*]:0:15}" && "$(retired_left "$other")" == "$ALL_RETIRED" ]]'
    for s in argent-targets argent-ui-testing argent-profiler; do seed "$other/skills/$s"; done
    "$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
    B="$HOME/.agent-work-skill-prune-backup/$(date +%F)"
    check "$label, then both: the plain links and their folders are gone, no dangling symlink" '[[ "$(argent_in .claude)" == "$(sorted "${ARGENT_CURRENT[@]}" argent-qa-e2e)" && "$(argent_in .agents)" == "$(sorted "${ARGENT_CURRENT[@]}" argent-qa-e2e)" && -z "$(dangling)" ]]'
    check "$label, then both: a plain link and its folder are in the backup" '[[ -f "$B/$real/skills/argent-test-ui-flow/SKILL.md" && "$(readlink "$B/$linked/skills/argent-test-ui-flow")" == "../../$real/skills/argent-test-ui-flow" ]]'
    check "$label, then both: your own my-qa, the folder it leads to, and that folder's plain link stay" '[[ -L "$HOME/$linked/skills/my-qa" && -L "$HOME/$linked/skills/argent-qa-e2e" && -d "$HOME/$real/skills/argent-qa-e2e" && ! -L "$HOME/$real/skills/argent-qa-e2e" ]]'
    check "$label, then both: my-qa is reported" 'grep -qF "skip: $HOME/$real/skills/argent-qa-e2e is the target of $HOME/$linked/skills/my-qa" "$HOME/prune.err"'
    check "$label, then both: a link to a current skill is kept" '[[ -f "$HOME/$linked/skills/my-lens/SKILL.md" ]]'
    rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
    check "$label, then both: nothing stays pending" '[[ $rc == 1 ]]'
  done
done

export HOME="$BASE/argent-foreign-link"
mkdir -p "$HOME/.agents"
seed_argent "${ARGENT_CURRENT[@]}" argent-qa-e2e
mv "$HOME/.claude/skills/argent-qa-e2e" "$HOME/claude-copy" && ln -s "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/mine"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["mine"]={"source":"me/skills"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "argent link locked to another source: link and folder kept" '[[ -f "$HOME/.claude/skills/mine/SKILL.md" && -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" ]]'
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "argent link locked to another source: nothing stays pending" '[[ $rc == 1 ]]'

skill_plan() { "$REPO/scripts/prune-skills.sh" --pending 2>/dev/null | grep -v '#' || true; }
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
# The 6 current skills in both roots, the retired argent-qa-e2e folder in ~/.agents only, and its lock entry.
retired_qa_home() {
  export HOME="$1"
  mkdir -p "$HOME/.agents"
  seed_argent "${ARGENT_CURRENT[@]}" argent-qa-e2e
  mv "$HOME/.claude/skills/argent-qa-e2e" "$HOME/claude-copy"
}
for stop in 0 1 2; do
  retired_qa_home "$BASE/argent-stop-$stop"
  ln -s "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/argent-qa-e2e"
  check "prune stopped after move $stop of 2: the absolute plain link is planned before its folder" '[[ "$(skill_plan)" == "$HOME/.claude/skills/argent-qa-e2e"$'"'\n'"'"$HOME/.agents/skills/argent-qa-e2e" ]]'
  rc=0; stop_after "$stop" || rc=$?
  check "prune stopped after move $stop of 2: no dangling symlink" '[[ $rc == 99 && -z "$(dangling)" ]]'
  check "prune stopped after move $stop of 2: --pending lists the $((2 - stop)) left and the lock entry" '[[ "$(skill_plan | grep -c .)" == $((2 - stop)) ]] && "$REPO/scripts/prune-skills.sh" --pending | grep -q "#argent-qa-e2e"'
  "$REPO/scripts/prune-skills.sh" >/dev/null
  rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
  check "prune stopped after move $stop of 2: the retry finishes and nothing stays pending" '[[ $rc == 1 && -z "$(dangling)" && "$(sorted $(ls "$HOME/.claude/skills"))" == "${ARGENT_CURRENT[*]}" && "$(sorted $(ls "$HOME/.agents/skills"))" == "${ARGENT_CURRENT[*]}" ]]'
done

# Each case is a symlink this prune does not handle. It keeps its text, and the folder it leads into stays.
unusual_check() {
  local link="$HOME/$2" text
  text="$(readlink "$link")"
  "$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
  check "unusual link, $1: the link keeps its text and the retired folder stays" '[[ "$(readlink "$link")" == "$text" && -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" && ! -L "$HOME/.agents/skills/argent-qa-e2e" && -z "$(dangling)" ]]'
  check "unusual link, $1: reported on stderr" 'grep -qF "skip: " "$HOME/prune.err" && grep -qF "$link" "$HOME/prune.err"'
  rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
  check "unusual link, $1: nothing stays pending" '[[ $rc == 1 ]]'
}
retired_qa_home "$BASE/argent-unusual-slash" && ln -s "$HOME/.agents/skills/argent-qa-e2e/" "$HOME/.claude/skills/argent-qa-e2e"
unusual_check "trailing slash" .claude/skills/argent-qa-e2e
retired_qa_home "$BASE/argent-unusual-dot" && ln -s "$HOME/.agents/skills/argent-qa-e2e/." "$HOME/.claude/skills/argent-qa-e2e"
unusual_check "/. on the end" .claude/skills/argent-qa-e2e
retired_qa_home "$BASE/argent-unusual-dotdot" && ln -s "../../.agents/skills/argent-lens/../argent-qa-e2e" "$HOME/.claude/skills/argent-qa-e2e"
unusual_check "a .. in the path" .claude/skills/argent-qa-e2e
retired_qa_home "$BASE/argent-unusual-via" && ln -s "$HOME/.agents/skills" "$HOME/via" && ln -s "$HOME/via/argent-qa-e2e" "$HOME/.claude/skills/argent-qa-e2e"
unusual_check "through a symlinked dir" .claude/skills/argent-qa-e2e
retired_qa_home "$BASE/argent-unusual-chain" && ln -s "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/my-qa" && ln -s my-qa "$HOME/.claude/skills/argent-qa-e2e"
unusual_check "a chain through my-qa" .claude/skills/argent-qa-e2e
retired_qa_home "$BASE/argent-unusual-alias" && ln -s "../../.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/argent-qa-e2e" && ln -s "../../.claude/skills/argent-qa-e2e" "$HOME/.agents/skills/my-qa"
unusual_check "my-qa through the plain link" .agents/skills/my-qa
retired_qa_home "$BASE/argent-unusual-nested" && ln -s "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" "$HOME/.claude/skills/my-file"
unusual_check "into a file inside the folder" .claude/skills/my-file

# Finding 1 on 2b91242: two directory entries for one symlink inode.
retired_qa_home "$BASE/argent-unusual-hardlink" && ln -s "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.claude/skills/my-qa"
python3 -c 'import os,sys; os.link(sys.argv[1], sys.argv[2], follow_symlinks=False)' "$HOME/.claude/skills/my-qa" "$HOME/.claude/skills/other-qa"
ln -s "$HOME/.claude/skills/my-qa" "$HOME/.agents/skills/my-alias" && ln -s "$HOME/.claude/skills/other-qa" "$HOME/.agents/skills/other-alias"
check "hardlinked symlink: my-qa and other-qa are one inode" 'python3 -c "import os,sys; sys.exit(os.lstat(sys.argv[1]).st_ino != os.lstat(sys.argv[2]).st_ino)" "$HOME/.claude/skills/my-qa" "$HOME/.claude/skills/other-qa"'
unusual_check "my-qa hardlinked as other-qa" .claude/skills/other-qa
"$REPO/scripts/prune-skills.sh" >/dev/null 2>&1
check "hardlinked symlink: both entries and both aliases stay after a second run, and no move journal exists" '[[ -L "$HOME/.claude/skills/my-qa" && -L "$HOME/.claude/skills/other-qa" && -f "$HOME/.agents/skills/my-alias/SKILL.md" && -f "$HOME/.agents/skills/other-alias/SKILL.md" && ! -e "$HOME/.agent-work-skill-prune-backup/moves.jsonl" ]]'

export HOME="$BASE/argent-case"
mkdir -p "$HOME/.agents" "$HOME/shared/qa"
echo body > "$HOME/shared/qa/SKILL.md"
seed_argent "${ARGENT_CURRENT[@]}"
ln -s "$HOME/shared/qa" "$HOME/.claude/skills/Argent-QA-e2e"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["skills"]["argent-qa-e2e"]={"source":"software-mansion/argent"}; json.dump(d,open(p,"w"))' "$HOME/.agents/.skill-lock.json"
check "Argent-QA-e2e: --pending lists only the lock entry" '[[ "$("$REPO/scripts/prune-skills.sh" --pending 2>/dev/null)" == "$HOME/.agents/.skill-lock.json#argent-qa-e2e" ]]'
rc=0; "$REPO/scripts/install.sh" --skip-upstream >/dev/null 2>"$HOME/install.err" || rc=$?
check "Argent-QA-e2e: install.sh leaves the link, drops the lock entry, reports it, and reaches the stamp" '[[ $rc == 0 && "$(readlink "$HOME/.claude/skills/Argent-QA-e2e")" == "$HOME/shared/qa" && "$(argent_lock)" == "${ARGENT_CURRENT[*]}" && -f "$HOME/.amillez-plugin.json" ]] && grep -qF "skip: $HOME/.claude/skills/Argent-QA-e2e differs in letter case" "$HOME/install.err"'
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["prune"]=[{"id":"t","names":["orchestrate-agents"],"roots":["~/.agents/skills"]}]; json.dump(m,open(sys.argv[2],"w"))' "$REPO/manifest.json" "$HOME/guard-manifest.json"
mkdir -p "$HOME/.agents/skills/Orchestrate-Agents"
"$REPO/scripts/prune-skills.sh" --manifest "$HOME/guard-manifest.json" >/dev/null 2>&1
check "Orchestrate-Agents: a folder in another letter case than the listed name is kept" '[[ -d "$HOME/.agents/skills/Orchestrate-Agents" ]]'
if [[ -d "$HOME/.AGENTS" ]]; then
  retired_qa_home "$BASE/argent-unusual-case-target" && ln -s "$HOME/.AGENTS/Skills/Argent-QA-e2e" "$HOME/.claude/skills/argent-qa-e2e"
  unusual_check "letter case in the target" .claude/skills/argent-qa-e2e
  retired_qa_home "$BASE/argent-unusual-case-folder" && mv "$HOME/.agents/skills/argent-qa-e2e" "$HOME/.agents/skills/ARGENT-QA-E2E" && ln -s ../../.agents/skills/argent-qa-e2e "$HOME/.claude/skills/argent-qa-e2e"
  "$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
  check "ARGENT-QA-E2E folder behind a plainly spelled link: both stay and both are reported" '[[ -L "$HOME/.claude/skills/argent-qa-e2e" && -f "$HOME/.agents/skills/ARGENT-QA-E2E/SKILL.md" && -z "$(dangling)" ]] && grep -qF "$HOME/.agents/skills/ARGENT-QA-E2E differs in letter case" "$HOME/prune.err" && grep -qF "skip: $HOME/.claude/skills/argent-qa-e2e is a symlink" "$HOME/prune.err"'
else
  echo "skip: letter-case target checks need a case-insensitive disk"
fi

# Finding 3 on 2b91242: nothing in the backup dir may lead a write outside HOME.
outside_home() {
  retired_qa_home "$BASE/argent-outside-$1"
  mkdir -p "$HOME/.agent-work-skill-prune-backup"
  printf 'external file\n' > "$BASE/external-$1"
  cp "$BASE/external-$1" "$BASE/external-$1.before"
}
outside_home journal && ln -s "$BASE/external-journal" "$HOME/.agent-work-skill-prune-backup/moves.jsonl"
"$REPO/scripts/prune-skills.sh" >/dev/null
check "moves.jsonl symlinked outside HOME: the prune moves the folder, leaves the link, and the file outside stays byte-identical" '[[ ! -e "$HOME/.agents/skills/argent-qa-e2e" && -L "$HOME/.agent-work-skill-prune-backup/moves.jsonl" ]] && cmp -s "$BASE/external-journal" "$BASE/external-journal.before"'
outside_home log && ln -s "$BASE/external-log" "$HOME/.agent-work-skill-prune-backup/prune.log"
rc=0; "$REPO/scripts/prune-skills.sh" --pending >/dev/null 2>&1 || rc=$?
check "prune.log symlinked outside HOME: --pending exits 2" '[[ $rc == 2 ]]'
rc=0; "$REPO/scripts/prune-skills.sh" >/dev/null 2>&1 || rc=$?
check "prune.log symlinked outside HOME: the prune exits 2, moves nothing, and the file outside stays byte-identical" '[[ $rc == 2 && -f "$HOME/.agents/skills/argent-qa-e2e/SKILL.md" ]] && cmp -s "$BASE/external-log" "$BASE/external-log.before"'
outside_home lock && mv "$HOME/claude-copy" "$HOME/.claude/skills/argent-qa-e2e" && mv "$HOME/.agents" "$BASE/outside-agents" && ln -s "$BASE/outside-agents" "$HOME/.agents"
cp "$BASE/outside-agents/.skill-lock.json" "$BASE/outside-lock.before"
"$REPO/scripts/prune-skills.sh" >/dev/null 2>"$HOME/prune.err"
check "~/.agents outside HOME: the ~/.claude copy moves, the lock outside stays byte-identical, and that is reported" '[[ ! -e "$HOME/.claude/skills/argent-qa-e2e" && -f "$BASE/outside-agents/skills/argent-qa-e2e/SKILL.md" ]] && cmp -s "$BASE/outside-agents/.skill-lock.json" "$BASE/outside-lock.before" && grep -qF "skip: $HOME/.agents/.skill-lock.json resolves outside HOME" "$HOME/prune.err"'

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
