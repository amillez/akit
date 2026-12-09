#!/usr/bin/env bash
# Install allowlisted skills, user rules, the Claude settings allow rules, and the stamp at user root; prune skills the manifest lists.
# Never writes into project trees.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

usage() {
  cat <<'USAGE'
Usage: ./scripts/install.sh [--groups core|mobile|core,mobile] [--skip-upstream] [--list-skills]

Install allowlisted skills into ~/.claude/skills and ~/.agents/skills, the
model rules into ~/.claude/rules and ~/.agents/rules, the allow rules in
templates/claude-settings.json into ~/.claude/settings.json, and the stamp
~/.amillez-plugin.json. Never writes into project trees.

Then moves the skills in the manifest.json `prune` list (excluded or renamed
skills an older akit installed) to ~/.agent-work-skill-prune-backup/<date>/.
See scripts/prune-skills.sh.

Groups:
  core    Always installed: grill-me, grilling, and every amillez skill under skills/
          except the mobile ones (amillez-mode, orchestrate-agents,
          create-verification-skill, maintain-verification-skill,
          setup-amillez-models, typescript-best-practices, correct,
          blast-radius, reflect, show-me-your-work, figure-it-out, unslop,
          draft-upstream, sharpen, reframe, create-formal-verification-skill,
          maintain-formal-verification-skill, statechart, review-guide)
  mobile  RN/Expo/native: Argent, animate-expo, apple-design, review-animations,
          expo-dev-client, expo-upgrade, react-native-best-practices, uniwind,
          Margelo Nitro modules (margelo/react-native-skills), and the amillez
          simfleet, amillez-react-native-mode, and bootstrap-empty-app skills

Default: core,mobile
--groups mobile still includes core (core is always added).
--groups core skips mobile.

--skip-upstream  Skip the npx upstream packs. Installs amillez skills,
                 rules, and the stamp only.
--list-skills    Print the amillez skill names the chosen groups install, then exit.
USAGE
}

# amillez skills under skills/ tagged "group": "mobile" in the manifest.json `amillez` list.
MOBILE_AMILLEZ_SKILLS=(simfleet amillez-react-native-mode bootstrap-empty-app)

GROUPS_ARG=""
SKIP_UPSTREAM=0
LIST_SKILLS=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --groups)
      GROUPS_ARG="${2:-}"
      if [[ -z "$GROUPS_ARG" ]]; then
        echo "error: --groups requires a value (e.g. core, core,mobile, mobile)" >&2
        exit 1
      fi
      shift 2
      ;;
    --skip-upstream)
      SKIP_UPSTREAM=1
      shift
      ;;
    --list-skills)
      LIST_SKILLS=1
      shift
      ;;
    --*)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      echo "error: unexpected argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

# Resolve requested groups. Core is always included.
WANT_MOBILE=0
if [[ -z "$GROUPS_ARG" ]]; then
  WANT_MOBILE=1
else
  IFS=',' read -ra RAW_GROUPS <<< "$GROUPS_ARG"
  saw_any=0
  for g in "${RAW_GROUPS[@]}"; do
    # trim + lowercase
    g="${g#"${g%%[![:space:]]*}"}"
    g="${g%"${g##*[![:space:]]}"}"
    g="$(printf '%s' "$g" | tr '[:upper:]' '[:lower:]')"
    case "$g" in
      core)
        saw_any=1
        ;;
      mobile)
        WANT_MOBILE=1
        saw_any=1
        ;;
      "")
        ;;
      *)
        echo "error: unknown group '$g' (valid: core, mobile)" >&2
        exit 1
        ;;
    esac
  done
  if [[ "$saw_any" -eq 0 ]]; then
    echo "error: --groups produced no valid groups" >&2
    exit 1
  fi
fi

amillez_skills() {
  local dir s
  for dir in "$ROOT"/skills/*/; do
    s="$(basename "$dir")"
    if [[ "$WANT_MOBILE" -eq 0 && " ${MOBILE_AMILLEZ_SKILLS[*]} " == *" $s "* ]]; then
      continue
    fi
    echo "$s"
  done
}

if [[ "$LIST_SKILLS" -eq 1 ]]; then
  amillez_skills
  exit 0
fi

echo "Groups: core$([ "$WANT_MOBILE" -eq 1 ] && echo '+mobile' || true) (core always)"

if [[ "$SKIP_UPSTREAM" -eq 0 ]]; then
  if ! command -v npx >/dev/null 2>&1; then
    echo "npx required (or pass --skip-upstream)" >&2
    exit 1
  fi

  echo "== Upstream packs (npx skills add) =="

  # Explicit agents only, never --agent '*' (that writes into ~50 agent folders).
  # claude-code installs to ~/.claude/skills. codex installs to $CODEX_HOME/skills,
  # so point CODEX_HOME at ~/.agents for this call: Codex reads ~/.agents/skills
  # (its current user location; ~/.codex/skills is deprecated) and nothing lands
  # under ~/.codex. User root only (-g); there is no project install.
  UPSTREAM_AGENTS=(claude-code codex)
  skills_add() {
    CODEX_HOME="$HOME/.agents" npx -y skills add "$@" --agent "${UPSTREAM_AGENTS[@]}" -g -y --copy
  }

  if [[ "$WANT_MOBILE" -eq 1 ]]; then
    # Argent: all skills, pinned to the ref in manifest.json
    skills_add "software-mansion/argent/packages/skills/skills#v0.34.0" --skill '*'

    skills_add emilkowalski/skills --skill animate-expo --skill apple-design --skill review-animations
  fi

  skills_add mattpocock/skills --skill grill-me --skill grilling

  if [[ "$WANT_MOBILE" -eq 1 ]]; then
    skills_add expo/skills --skill expo-dev-client --skill expo-upgrade

    skills_add software-mansion-labs/skills --skill react-native-best-practices

    skills_add uni-stack/uniwind --skill uniwind

    # Margelo: pinned to the commit in manifest.json.
    # nitro-fetch is the skill name; its upstream folder is react-native-nitro-fetch.
    skills_add "margelo/react-native-skills#1e9e17be6f41c838db472d6a4b943fc26355a3be" \
      --skill api-design \
      --skill build-nitro-modules \
      --skill cpp \
      --skill kotlin \
      --skill swift \
      --skill react-native-mmkv \
      --skill nitro-fetch \
      --skill react-native-vision-camera
  fi
fi

mkdir -p "$HOME/.agents/skills" "$HOME/.claude/skills"
echo "== Amillez skills (skills/) =="
while read -r s; do
  rm -rf "$HOME/.agents/skills/$s" "$HOME/.claude/skills/$s"
  cp -R "$ROOT/skills/$s" "$HOME/.agents/skills/$s"
  cp -R "$ROOT/skills/$s" "$HOME/.claude/skills/$s"
done < <(amillez_skills)

echo "== Prune excluded or renamed skills (manifest.json prune) =="
"$ROOT/scripts/prune-skills.sh"

echo "== User-level Claude/Codex rules templates =="
TEMPLATE="$ROOT/templates/models.md"
if [[ -f "$TEMPLATE" ]]; then
  for dest_dir in "$HOME/.claude/rules" "$HOME/.agents/rules"; do
    mkdir -p "$dest_dir"
    cp "$TEMPLATE" "$dest_dir/amillez-models.md"
    echo "installed: $dest_dir/amillez-models.md"
  done
else
  echo "warning: templates/models.md missing; skip rules" >&2
fi

echo "== Claude settings (proof Read allow) =="
"$ROOT/scripts/claude-settings.sh"

echo "== Stamp =="
PLUGIN_JSON="$ROOT/amillez-plugin.json"
NAME="amillez"
VERSION="0.0.0"
if [[ -f "$PLUGIN_JSON" ]]; then
  if command -v python3 >/dev/null 2>&1; then
    NAME="$(AMILLEZ_PLUGIN_JSON="$PLUGIN_JSON" python3 -c 'import json,os; d=json.load(open(os.environ["AMILLEZ_PLUGIN_JSON"])); print(d.get("name","amillez"))')"
    VERSION="$(AMILLEZ_PLUGIN_JSON="$PLUGIN_JSON" python3 -c 'import json,os; d=json.load(open(os.environ["AMILLEZ_PLUGIN_JSON"])); print(d.get("version","0.0.0"))')"
  fi
fi
STAMP_BODY=$(cat <<STAMP
{
  "name": "$NAME",
  "version": "$VERSION",
  "installRoot": "user",
  "skillsRoot": "$ROOT"
}
STAMP
)
mkdir -p "$HOME/.agents"
printf '%s\n' "$STAMP_BODY" > "$HOME/.amillez-plugin.json"
printf '%s\n' "$STAMP_BODY" > "$HOME/.agents/amillez-plugin.json"
echo "stamp: $HOME/.amillez-plugin.json"

echo "Done. Verify with: npx skills list -g  (and ls ~/.agents/skills ~/.claude/skills)"
echo "Ensure before coding: ./scripts/ensure-install.sh"
echo "Refresh: ./scripts/update-install.sh"
