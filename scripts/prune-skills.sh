#!/usr/bin/env bash
# Move skills that akit or its upstream packs once installed, and that are now excluded or renamed, out of the user skill dirs.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: ./scripts/prune-skills.sh [--pending [--ready]] [--manifest /path/to/manifest.json]

Reads the `prune` list in manifest.json. Each entry names skill folders and
the user skill dirs (~/.claude/skills, ~/.agents/skills, ~/.codex/skills) to
remove them from. Only listed names are touched, plus the symlinks to them
described under requires; other skills akit never installed stay where they are.

Each match is moved, not deleted, to
  ~/.agent-work-skill-prune-backup/<YYYY-MM-DD>/<dir under HOME>/<name>
(<name>-1, <name>-2, ... if that exists) and logged to stdout and
~/.agent-work-skill-prune-backup/prune.log. Before each move, moves.jsonl next
to it records the path, its backup path, and, for a symlink, where it pointed.
A later run reads that to find symlinks that led to a retired skill through a
symlink that already moved.
When an entry sets lockSource, its names are also dropped from
~/.agents/.skill-lock.json (backed up first) if their source matches, so
`npx skills update -g` does not bring them back. A folder whose lock entry
names another source is left alone.
When an entry sets requires, its names leave a root only once that root holds
every skill in requires, and its lock entries go only once every root does.
A folder that symlinks in the entry's roots lead to moves together with those
symlinks, whatever their names, once every root involved is ready. Until then
both stay. The symlinks move first, so a prune that stops halfway leaves none
dangling, and the next run finishes it.

Skipped: a name this akit checkout still installs into a root that resolves
to ~/.claude/skills or ~/.agents/skills (so a ~/.codex/skills symlink to
~/.agents/skills is guarded too), anything that resolves outside HOME, and
anything under synced/ or .system/.

To undo, move the folder back from the backup dir.

  --pending   Print the paths to move, change nothing. Includes names that
              still wait for requires, since a full install brings those
              skills. Exits 0 if any are pending, 1 if none.
  --ready     With --pending, leave out the names that still wait.

Exits 2 on any error (bad argument, missing python3, malformed manifest or
lock, or a backup dir that resolves outside HOME or can't be created), in
--pending too.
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

def expand(p):
    return os.path.join(home, p[2:]) if p.startswith("~/") else p

def inside(path, base):
    return path == base or path.startswith(base.rstrip(os.sep) + os.sep)

# Names this checkout installs into ~/.claude/skills and ~/.agents/skills.
installed = {s for u in manifest.get("upstream", []) for s in u.get("skills", [])}
skills_dir = os.path.join(root, "skills")
if os.path.isdir(skills_dir):
    installed |= set(os.listdir(skills_dir))
install_roots = [os.path.realpath(expand(r)) for r in ("~/.claude/skills", "~/.agents/skills")]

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

backup_root = os.path.join(home, ".agent-work-skill-prune-backup")

def folds_case(folder):
    """Whether the folder finds its entries in any letter case."""
    try:
        names = os.listdir(folder)
    except OSError:
        return False
    return any(n.swapcase() not in names and os.path.lexists(os.path.join(folder, n.swapcase())) for n in names)

def file_id(path):
    """One id for every spelling of a path (letter case, macOS firmlinks). A missing path is its parent's id and its name."""
    try:
        st = os.lstat(path)
        return st.st_dev, st.st_ino
    except OSError:
        parent, name = os.path.split(path)
        return file_id(parent), name.casefold() if folds_case(parent) else name

def names_entry(name, path):
    """Whether name is the name of the entry at path, in any letter case the disk accepts."""
    folder, own = os.path.split(path)
    return name == own or (name.casefold() == own.casefold() and file_id(os.path.join(folder, name)) == file_id(path))

moves_path = os.path.join(backup_root, "moves.jsonl")

def read_moved_links():
    """Where each symlink that a prune moved pointed, by the id of the path it left. Only symlinks still in the backup count."""
    by_backup = {}
    if os.path.isfile(moves_path):
        with open(moves_path) as f:
            for line in f:
                try:
                    move = json.loads(line)
                except ValueError:  # A blank line, or one cut off when a prune was killed.
                    continue
                if move["target"] and os.path.islink(move["to"]):
                    # A prune killed before its move leaves a record for a path that a later move can take, so the last one wins.
                    by_backup[file_id(move["to"])] = move
    moved = {}
    for move in by_backup.values():
        moved.setdefault(file_id(move["from"]), set()).add(move["target"])
    return moved

moved_links = read_moved_links()

def link_targets(path):
    """Where the symlink at path points. For a missing path, where the symlinks that a prune moved from there pointed."""
    if os.path.islink(path):
        return {os.readlink(path)}
    if os.path.lexists(path):
        return set()
    return moved_links.get(file_id(path), set())

def passes_through(path):
    """Ids of every file, directory, and symlink that opening path goes through, path included."""
    found, tried = set(), set()
    todo = [(os.path.dirname(path), (os.path.basename(path),), 0)]
    while todo:
        at, parts, hops = todo.pop()
        if (at, parts) in tried or hops > 40:  # 40 is past the kernel's own symlink limit on macOS, so it is a loop.
            continue
        tried.add((at, parts))
        for i, part in enumerate(parts):
            at = os.path.normpath(os.path.join(at, part))
            found.add(file_id(at))
            targets = link_targets(at)
            if targets:
                todo += [(os.sep if os.path.isabs(t) else os.path.dirname(at), (*t.split(os.sep), *parts[i + 1:]), hops + 1) for t in targets]
                break
    return found

moves, lock_drops, seen = [], [], set()
for entry in manifest.get("prune", []):
    want, requires = entry.get("lockSource"), entry.get("requires", [])
    real_roots = {r: os.path.realpath(expand(r)) for r in entry["roots"]}
    waiting = {r for r in entry["roots"] if not all(os.path.isfile(os.path.join(expand(r), n, "SKILL.md")) for n in requires)}
    if pending and not ready_only:
        waiting = set()
    listed = {file_id(os.path.join(real_root, n)) for real_root in real_roots.values() for n in entry["names"]}
    # Paths that move together or not at all: listed folders and, when the entry sets requires, the symlinks that go through them.
    groups = []
    for r, real_root in real_roots.items():
        # The names on disk, not the listed spellings, so each entry comes up once.
        for name in sorted(os.listdir(real_root)) if os.path.isdir(real_root) else []:
            src = os.path.join(expand(r), name)
            # The folder itself may be a symlink; it moves as a link, so resolve only its parent.
            real_src = os.path.join(real_root, name)
            if not any(names_entry(n, real_src) for n in entry["names"]) and not (requires and os.path.islink(real_src)):
                continue
            entry_key = file_id(real_root), name
            if entry_key in seen:
                continue
            through = passes_through(real_src) if requires else {file_id(real_src)}
            group = {"folders": through & listed, "moves": [], "held": r in waiting}
            if not group["folders"]:
                continue
            for g in [g for g in groups if g["folders"] & group["folders"]]:
                groups.remove(g)
                group = {"folders": g["folders"] | group["folders"], "moves": g["moves"] + group["moves"], "held": g["held"] or group["held"]}
            groups.append(group)
            if not inside(real_src, real_home) or PROTECTED & set(os.path.relpath(real_src, real_home).split(os.sep)):
                print(f"skip: {src} resolves to {real_src}, outside HOME or protected", file=sys.stderr)
                group["held"] = True
                continue
            if any(names_entry(n, real_src) for n in installed) and any(inside(real_root, i) for i in install_roots):
                print(f"skip: {src} is still installed by akit", file=sys.stderr)
                group["held"] = True
                continue
            found = {lock_source(lock, n) for n in (lock or {}).get("skills", {}) if names_entry(n, real_src)} - {None, want}
            if want and found:
                print(f"skip: {src} is locked to {', '.join(sorted(found))}, not {want}", file=sys.stderr)
                group["held"] = True
                continue
            seen.add(entry_key)
            group["moves"].append((len(through), (entry["id"], r, src)))
    # A symlink goes through everything its target goes through, plus itself. So the longest way goes first,
    # and a prune that stops between two moves leaves no symlink to something it already moved.
    moves += [m for g in groups if not g["held"] for _, m in sorted(g["moves"], key=lambda m: -m[0])]
    if want and not waiting:
        lock_drops += [(want, n) for n in entry["names"]]

lock_keys = [n for src, n in lock_drops if lock_source(lock, n) == src]

now = datetime.datetime.now()
day_dir = os.path.join(backup_root, now.strftime("%Y-%m-%d"))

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
    for d in dict.fromkeys([backup_root, day_dir] + [os.path.join(day_dir, os.path.relpath(expand(r), home)) for _, r, _ in moves]):
        problem = backup_problem(d)
        if problem:
            print(f"error: backup dir {d} {problem}", file=sys.stderr)
            sys.exit(2)

if pending:
    for _, _, src in moves:
        print(src)
    for n in lock_keys:
        print(f"{lock_path}#{n}")
    sys.exit(0 if (moves or lock_keys) else 1)

if not moves and not lock_keys:
    print("prune: nothing to move")
    sys.exit(0)

os.makedirs(backup_root, exist_ok=True)
log = open(os.path.join(backup_root, "prune.log"), "a", buffering=1)
moves_log = open(moves_path, "a", buffering=1)
moves_log.write("\n")  # Ends a line that a killed prune cut off.

def record(line):
    print(line)
    log.write(f"{now.isoformat(timespec='seconds')} {line}\n")

def free_path(base, ext=""):
    path, n = base + ext, 0
    while os.path.lexists(path):
        n += 1
        path = f"{base}-{n}{ext}"
    return path

for entry_id, r, src in moves:
    rel = os.path.relpath(expand(r), home)
    dest = free_path(os.path.join(day_dir, rel, os.path.basename(src)))
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    real_src = os.path.join(os.path.realpath(expand(r)), os.path.basename(src))
    target = os.readlink(src) if os.path.islink(src) else None
    # Recorded before the move, so a prune killed right after it still leaves the record.
    moves_log.write(json.dumps({"from": real_src, "to": dest, "target": target}) + "\n")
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
            with open(tmp, "w") as f:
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
