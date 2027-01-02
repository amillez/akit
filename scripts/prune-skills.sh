#!/usr/bin/env bash
# Move skills that akit or its upstream packs once installed, and that are now excluded or renamed, out of the user skill dirs.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: ./scripts/prune-skills.sh [--pending [--ready]] [--manifest /path/to/manifest.json]

Reads the `prune` list in manifest.json. Each entry names skill folders and
the user skill dirs (~/.claude/skills, ~/.agents/skills, ~/.codex/skills) to
remove them from. Only listed names are touched; skills akit never installed
stay where they are.

Each match is moved, not deleted, to
  ~/.agent-work-skill-prune-backup/<YYYY-MM-DD>/<dir under HOME>/<name>
(<name>-1, <name>-2, ... if that exists) and logged to stdout and
~/.agent-work-skill-prune-backup/prune.log.
When an entry sets lockSource, its names are also dropped from
~/.agents/.skill-lock.json (backed up first) if their source matches, so
`npx skills update -g` does not bring them back. A folder whose lock entry
names another source is left alone, and a folder that stays keeps its lock
entry. Lock names match in any letter case.
When an entry sets requires, its names leave a root only once that root holds
every skill in requires, and its lock entries go only once every root does.

Only real folders move. Every symlink in an entry's roots is left as it is and
reported on stderr, also when it has a listed name. A folder that one of those
symlinks leads to or through stays too, so the symlink keeps working. That
includes a path through other symlinks, wherever they are stored. If a symlink
can't be traced (a loop, or more than 40 hops), all the entry's folders stay.

Skipped: a name this akit checkout still installs into a root that resolves
to ~/.claude/skills or ~/.agents/skills (so a ~/.codex/skills symlink to
~/.agents/skills is guarded too), anything that resolves outside HOME, and
anything under synced/ or .system/ in any letter case.

To undo, move the folder back from the backup dir.

  --pending   Print the paths to move, change nothing. While an entry with
              requires still has names left, also print the required skills
              a root lacks, since a full install brings them. Exits 0 if it
              printed any path, 1 if none.
  --ready     With --pending, leave out the required skills a root lacks.

Exits 2 on any error (bad argument, missing python3, malformed manifest or
lock, a backup dir that resolves outside HOME or can't be created, or a
prune.log that is a symlink, has a second hard link, or is not a file), in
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
import datetime, errno, json, os, shutil, stat, sys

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
MAX_HOPS = 40  # Linux gives up after 40 symlinks, macOS after 32.

def expand(p):
    return os.path.join(home, p[2:]) if p.startswith("~/") else p

def protected(real):
    # casefold, because a case-insensitive disk opens .SYSTEM as .system.
    return bool(PROTECTED & {p.casefold() for p in os.path.relpath(real, real_home).split(os.sep)})

def file_id(path):
    st = os.stat(path)
    return st.st_dev, st.st_ino

def ids_along(path):
    """Ids of everything an absolute path goes through. Ids, because realpath keeps the letter case it is given."""
    parts = path.split(os.sep)
    steps = (os.sep.join(parts[:i]) for i in range(2, len(parts) + 1))
    return {file_id(p) for p in steps if os.path.exists(p)}

def in_home(real):
    return file_id(home) in ids_along(real)

def trace(path):
    """Ids of everything the OS goes through to open an absolute path, one component and one symlink at a time.
    Stops where the path dangles. Raises OSError if it can't be followed."""
    ids, at, hops, parts = set(), os.sep, 0, path.split(os.sep)[::-1]
    while parts:
        part = parts.pop()
        if part in ("", "."):
            continue
        if part == "..":
            at = os.path.dirname(at)
            continue
        step = os.path.join(at, part)
        try:
            st = os.lstat(step)
        except (FileNotFoundError, NotADirectoryError):
            break
        if stat.S_ISLNK(st.st_mode):
            hops += 1
            if hops > MAX_HOPS:
                raise OSError(errno.ELOOP, os.strerror(errno.ELOOP), path)
            target = os.readlink(step)
            at = os.sep if os.path.isabs(target) else at
            parts += target.split(os.sep)[::-1]
        else:
            ids.add((st.st_dev, st.st_ino))
            at = step
    return ids

def skip(message):
    print(f"skip: {message}", file=sys.stderr)

# Names this checkout installs into ~/.claude/skills and ~/.agents/skills.
installed = {s for u in manifest.get("upstream", []) for s in u.get("skills", [])}
skills_dir = os.path.join(root, "skills")
if os.path.isdir(skills_dir):
    installed |= set(os.listdir(skills_dir))
installed = {n.casefold() for n in installed}
install_root_ids = {file_id(expand(r)) for r in AKIT_ROOTS if os.path.isdir(expand(r))}

lock_path = os.path.join(home, ".agents", ".skill-lock.json")

def read_lock():
    if not os.path.isfile(lock_path):
        return None, None
    with open(lock_path, "rb") as f:
        raw = f.read()
    return raw, json.loads(raw)

def lock_sources(lock, name):
    """Lock key -> source for every spelling of name."""
    return {k: v.get("source") for k, v in (lock or {}).get("skills", {}).items() if k.casefold() == name.casefold()}

def keys_to_drop(lock):
    return [k for want, n in lock_drops for k, source in lock_sources(lock, n).items() if source == want]

_, lock = read_lock()

moves, lock_drops, missing, seen, reported = [], [], [], set(), set()
for entry in manifest.get("prune", []):
    want, names = entry.get("lockSource"), entry["names"]
    roots = [expand(r) for r in entry["roots"]]
    lacking = {r: [os.path.join(r, n) for n in entry.get("requires", []) if not os.path.isfile(os.path.join(r, n, "SKILL.md"))] for r in roots}

    led_to, untraced = {}, None  # id -> a symlink in the roots that leads to or through it
    for link in [os.path.join(r, n) for r in roots if os.path.isdir(r) for n in sorted(os.listdir(r))]:
        if not os.path.islink(link):
            continue
        if link not in reported:
            reported.add(link)
            skip(f"{link} is a symlink to {os.readlink(link)}, left in place")
        try:
            for i in trace(link):
                led_to.setdefault(i, link)
        except OSError as err:
            untraced = f"{link} can't be traced: {err.strerror}"

    left, kept = False, set()
    for r in roots:
        real_root = os.path.realpath(r)
        for name in names:
            src, real_src = os.path.join(r, name), os.path.join(real_root, name)
            if not os.path.lexists(src):
                continue
            left = True
            if os.path.islink(src) or file_id(src) in seen:
                continue
            seen.add(file_id(src))
            foreign = set(lock_sources(lock, name).values()) - {None, want} if want else set()
            if not in_home(real_src) or protected(real_src):
                skip(f"{src} resolves to {real_src}, outside HOME or protected")
            elif name.casefold() in installed and install_root_ids & ids_along(real_root):
                skip(f"{src} is still installed by akit")
            elif foreign:
                skip(f"{src} is locked to {', '.join(sorted(foreign))}, not {want}")
            elif not os.path.isdir(src):
                skip(f"{src} is not a folder")
            elif file_id(src) in led_to:
                skip(f"{src} stays, because the symlink {led_to[file_id(src)]} leads to it")
            elif untraced:
                skip(f"{src} stays, because the symlink {untraced}")
            else:
                if not lacking[r]:
                    moves.append((entry["id"], src))
                continue
            kept.add(name)
    drops = [(want, n) for n in names if want and n not in kept]
    if not any(lacking.values()):
        lock_drops += drops
    elif left or any(want in lock_sources(lock, n).values() for want, n in drops):
        missing += [p for r in roots for p in lacking[r]]

lock_keys = keys_to_drop(lock)
if lock_keys and not in_home(os.path.realpath(os.path.dirname(lock_path))):
    skip(f"{lock_path} resolves outside HOME, lock left as is")
    lock_drops, lock_keys = [], []
if ready_only or not pending:
    missing = []

now = datetime.datetime.now()
backup_root = os.path.join(home, ".agent-work-skill-prune-backup")
day_dir = os.path.join(backup_root, now.strftime("%Y-%m-%d"))
log_path = os.path.join(backup_root, "prune.log")

def backup_dir(src):
    return os.path.join(day_dir, os.path.relpath(os.path.dirname(src), home))

def backup_problem(d):
    real = os.path.realpath(d)
    if not in_home(real):
        return f"resolves to {real}, outside HOME"
    while not os.path.lexists(real):
        real = os.path.dirname(real)
    if not os.path.isdir(real) or not os.access(real, os.W_OK | os.X_OK):
        return f"can't be created: {real} is not a writable directory"

def open_log(create=0):
    # Checked on the descriptor, so the file that passes is the file the log lines go to.
    fd = os.open(log_path, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK | create, 0o644)
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
        raise OSError(f"{log_path} must be a regular file with a single hard link")
    return os.fdopen(fd, "a", buffering=1)

# Checked before --pending answers, so it never reports work the real run can't do.
if moves or lock_keys or missing:
    for d in dict.fromkeys([backup_root, day_dir] + [backup_dir(src) for _, src in moves]):
        problem = backup_problem(d)
        if problem:
            print(f"error: backup dir {d} {problem}", file=sys.stderr)
            sys.exit(2)
    if os.path.lexists(log_path):
        open_log().close()

if pending:
    for path in [src for _, src in moves] + [f"{lock_path}#{k}" for k in lock_keys] + missing:
        print(path)
    sys.exit(0 if (moves or lock_keys or missing) else 1)

if not moves and not lock_keys:
    print("prune: nothing to move")
    sys.exit(0)

os.makedirs(backup_root, exist_ok=True)
log = open_log(os.O_CREAT)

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
    drop = list(dict.fromkeys(keys_to_drop(lock)))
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
