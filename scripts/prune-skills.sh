#!/usr/bin/env bash
# Move skills that akit or its upstream packs once installed, and that are now excluded or renamed, out of the user skill dirs.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: ./scripts/prune-skills.sh [--pending [--ready]] [--manifest /path/to/manifest.json]

Reads the `prune` list in manifest.json. Each entry names skill folders and
the user skill dirs (~/.claude/skills, ~/.agents/skills, ~/.codex/skills) to
remove them from. Only listed names are touched, spelled exactly as listed;
skills akit never installed stay where they are.

Each match is moved, not deleted, to
  ~/.agent-work-skill-prune-backup/<YYYY-MM-DD>/<dir under HOME>/<name>
(<name>-1, <name>-2, ... if that exists) and logged to stdout and
~/.agent-work-skill-prune-backup/prune.log.
When an entry sets lockSource, its names are also dropped from
~/.agents/.skill-lock.json (backed up first) if their source matches, so
`npx skills update -g` does not bring them back. A folder whose lock entry
names another source is left alone.
When an entry sets requires, its names leave a root only once that root holds
every skill in requires, and its lock entries go only once every root does.

Symlinks. A listed name in ~/.claude/skills that is a symlink to the folder of
the same name in ~/.agents/skills, or the other way round, moves together with
that folder, the symlink first, once both roots are ready. The symlink must
read exactly $HOME/<other root>/<name> or ../../<other root>/<name>, and the
folder must be a real folder. Every other symlink is left in place and
reported on stderr: a listed name pointing anywhere else, a chain, a name in
another letter case, an unusual spelling of the path, and your own links under
other names. A folder that any of them leads into is left in place too, so the
prune leaves no symlink dangling.

Skipped: a name this akit checkout still installs into a root that resolves
to ~/.claude/skills or ~/.agents/skills (so a ~/.codex/skills symlink to
~/.agents/skills is guarded too), anything that resolves outside HOME, and
anything under synced/ or .system/ in any letter case.

To undo, move the folder back from the backup dir.

  --pending   Print the paths to move, change nothing. Includes names that
              still wait for requires, since a full install brings those
              skills. Exits 0 if any are pending, 1 if none.
  --ready     With --pending, leave out the names that still wait.

Exits 2 on any error (bad argument, missing python3, malformed manifest or
lock, a backup dir that resolves outside HOME or can't be created, or a
prune.log that is a symlink), in --pending too.
USAGE
}

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MANIFEST="$ROOT/manifest.json"
PENDING=0
READY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --pending) PENDING=1; shift ;;
    --ready) READY=1; shift ;;
    --manifest)
      MANIFEST="${2:-}"
      [[ -n "$MANIFEST" ]] || { echo "error: --manifest requires a path" >&2; exit 2; }
      shift 2
      ;;
    *) echo "error: unexpected argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

command -v python3 >/dev/null || { echo "error: python3 not found" >&2; exit 2; }
exec python3 - "$MANIFEST" "$ROOT" "$PENDING" "$READY" <<'PY'
import datetime, json, os, shutil, sys

def fail(kind, err, tb):
    sys.stdout.flush()
    print(f"error: {kind.__name__}: {err}", file=sys.stderr)
    os._exit(2)
# Any error exits 2, so --pending's exit 1 always means nothing is pending.
sys.excepthook = fail

manifest_path, root, pending, ready_only = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4] == "1"
home = os.environ["HOME"]
real_home = os.path.realpath(home)
manifest = json.load(open(manifest_path))
PROTECTED = {"synced", ".system"}
AKIT_ROOTS = ("~/.claude/skills", "~/.agents/skills")

def expand(p):
    return os.path.join(home, p[2:]) if p.startswith("~/") else p

def inside(path, base):
    return path == base or path.startswith(base.rstrip(os.sep) + os.sep)

def protected(real):
    # casefold, because a case-insensitive disk opens .SYSTEM as .system.
    return bool(PROTECTED & {p.casefold() for p in os.path.relpath(real, real_home).split(os.sep)})

def listing(r):
    d = expand(r)
    return set(os.listdir(d)) if os.path.isdir(d) else set()

def file_id(path):
    st = os.stat(path)
    return st.st_dev, st.st_ino

def landing_ids(link):
    """Ids of what the symlink resolves to and of every folder above it."""
    ids, at = set(), os.path.realpath(link)
    while True:
        try:
            ids.add(file_id(at))
        except OSError:
            pass
        if at == os.path.dirname(at):
            return ids
        at = os.path.dirname(at)

# Names this checkout installs into ~/.claude/skills and ~/.agents/skills.
installed = {s for u in manifest.get("upstream", []) for s in u.get("skills", [])}
skills_dir = os.path.join(root, "skills")
if os.path.isdir(skills_dir):
    installed |= set(os.listdir(skills_dir))
install_roots = [os.path.realpath(expand(r)) for r in AKIT_ROOTS]

lock_path = os.path.join(home, ".agents", ".skill-lock.json")

def read_lock():
    if not os.path.isfile(lock_path):
        return None, None
    with open(lock_path, "rb") as f:
        raw = f.read()
    return raw, json.loads(raw)

def lock_source(lock, name):
    return (lock or {}).get("skills", {}).get(name, {}).get("source")

_, lock = read_lock()

def plain_partner(r, roots, name):
    """The other akit root when <r>/<name> is a symlink to the real folder <other>/<name>, spelled plainly."""
    if r not in AKIT_ROOTS:
        return None
    text = os.readlink(os.path.join(expand(r), name))
    for o in AKIT_ROOTS:
        target = os.path.join(expand(o), name)
        if o != r and o in roots and text in (target, os.path.join("..", "..", o[2:], name)) \
                and name in listing(o) and os.path.isdir(target) and not os.path.islink(target):
            return o
    return None

moves, lock_drops, seen = [], [], set()
for entry in manifest.get("prune", []):
    want, requires, roots, names = entry.get("lockSource"), entry.get("requires", []), entry["roots"], entry["names"]
    waiting = {r for r in roots if not all(os.path.isfile(os.path.join(expand(r), n, "SKILL.md")) for n in requires)}
    if pending and not ready_only:
        waiting = set()
    folded = {n.casefold() for n in names}
    # (root, name) -> {"src", "held", "folder"}, where "folder" is the (root, name) a plain link points to.
    items, handled = {}, set()
    for r in roots:
        real_root = os.path.realpath(expand(r))
        on_disk = listing(r)
        for other in sorted(n for n in on_disk if n not in names and n.casefold() in folded):
            print(f"skip: {os.path.join(expand(r), other)} differs in letter case from a listed name, left in place", file=sys.stderr)
        for name in names:
            if name not in on_disk:
                continue
            src = os.path.join(expand(r), name)
            # The entry itself may be a symlink; it moves as a link, so resolve only its parent.
            real_src = os.path.join(real_root, name)
            if real_src in seen:
                continue
            seen.add(real_src)
            item = items[(r, name)] = {"src": src, "held": r in waiting, "folder": None}
            if not inside(real_src, real_home) or protected(real_src):
                print(f"skip: {src} resolves to {real_src}, outside HOME or protected", file=sys.stderr)
                item["held"] = True
            elif name in installed and any(inside(real_root, i) for i in install_roots):
                print(f"skip: {src} is still installed by akit", file=sys.stderr)
                item["held"] = True
            elif want and lock_source(lock, name) not in (None, want):
                print(f"skip: {src} is locked to {lock_source(lock, name)}, not {want}", file=sys.stderr)
                item["held"] = True
            if os.path.islink(src):
                partner = plain_partner(r, roots, name)
                if partner is None:
                    print(f"skip: {src} is a symlink to {os.readlink(src)}, not a plain link to the other akit root, left in place", file=sys.stderr)
                    item["held"] = True
                else:
                    item["folder"] = (partner, name)
                    handled.add(src)
    # A plain link and its folder move together, the link first, or not at all.
    groups = {}
    for key, item in items.items():
        groups.setdefault(item["folder"] or key, []).append(item)
    for folder, group in groups.items():
        group.sort(key=lambda i: i["folder"] is None)
        if folder not in items:  # An earlier entry or root already planned the folder.
            for i in group:
                i["held"] = True
    folders = {file_id(items[f]["src"]): f for f in groups if f in items and not os.path.islink(items[f]["src"])}
    for r in roots:
        for name in sorted(listing(r)):
            link = os.path.join(expand(r), name)
            if not os.path.islink(link) or link in handled:
                continue
            for fid in landing_ids(link) & folders.keys():
                print(f"skip: {items[folders[fid]]['src']} is the target of {link}, which this prune leaves alone, so both stay", file=sys.stderr)
                for i in groups[folders[fid]]:
                    i["held"] = True
    for group in groups.values():
        if not any(i["held"] for i in group):
            moves += [(entry["id"], i["src"]) for i in group]
    if want and not waiting:
        lock_drops += [(want, n) for n in names]

lock_keys = [n for src, n in lock_drops if lock_source(lock, n) == src]
if lock_keys and not inside(os.path.realpath(os.path.dirname(lock_path)), real_home):
    print(f"skip: {lock_path} resolves outside HOME, lock left as is", file=sys.stderr)
    lock_drops, lock_keys = [], []

now = datetime.datetime.now()
backup_root = os.path.join(home, ".agent-work-skill-prune-backup")
day_dir = os.path.join(backup_root, now.strftime("%Y-%m-%d"))
log_path = os.path.join(backup_root, "prune.log")

def backup_dir(src):
    return os.path.join(day_dir, os.path.relpath(os.path.dirname(src), home))

def backup_problem(d):
    real = os.path.realpath(d)
    if not inside(real, real_home):
        return f"resolves to {real}, outside HOME"
    while not os.path.lexists(real):
        real = os.path.dirname(real)
    if not os.path.isdir(real) or not os.access(real, os.W_OK | os.X_OK):
        return f"can't be created: {real} is not a writable directory"

# Checked before --pending answers, so it never reports work the real run can't do.
if moves or lock_keys:
    for d in dict.fromkeys([backup_root, day_dir] + [backup_dir(src) for _, src in moves]):
        problem = backup_problem(d)
        if problem:
            print(f"error: backup dir {d} {problem}", file=sys.stderr)
            sys.exit(2)
    if os.path.islink(log_path):
        print(f"error: {log_path} is a symlink", file=sys.stderr)
        sys.exit(2)

if pending:
    for _, src in moves:
        print(src)
    for n in lock_keys:
        print(f"{lock_path}#{n}")
    sys.exit(0 if (moves or lock_keys) else 1)

if not moves and not lock_keys:
    print("prune: nothing to move")
    sys.exit(0)

os.makedirs(backup_root, exist_ok=True)
log = os.fdopen(os.open(log_path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o644), "a", buffering=1)

def record(line):
    print(line)
    log.write(f"{now.isoformat(timespec='seconds')} {line}\n")

def free_path(base, ext=""):
    path, n = base + ext, 0
    while os.path.lexists(path):
        n += 1
        path = f"{base}-{n}{ext}"
    return path

for entry_id, src in moves:
    dest = free_path(os.path.join(backup_dir(src), os.path.basename(src)))
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    shutil.move(src, dest)
    record(f"pruned ({entry_id}): {src} -> {dest}")

if lock_keys:
    # Re-read so entries npx skills wrote during the moves survive. Not a mutex: a write between this read and os.replace is lost.
    raw, lock = read_lock()
    drop = list(dict.fromkeys(n for src, n in lock_drops if lock_source(lock, n) == src))
    if drop:
        os.makedirs(day_dir, exist_ok=True)
        lock_backup = free_path(os.path.join(day_dir, "skill-lock"), ".json")
        with open(lock_backup, "xb") as f:
            f.write(raw)
        for n in drop:
            del lock["skills"][n]
        tmp = f"{lock_path}.prune-{os.getpid()}"
        try:
            with open(tmp, "x") as f:
                json.dump(lock, f, indent=2)
                f.write("\n")
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, lock_path)
        finally:
            if os.path.lexists(tmp):
                os.unlink(tmp)
        record(f"pruned lock entries {', '.join(drop)} from {lock_path} (backup {lock_backup})")
log.close()
PY
