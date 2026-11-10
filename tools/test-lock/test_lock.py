#!/usr/bin/env python3
"""Shared PathChanger test lock — revision 6 implementation.

Implements the test-lock component of the frozen design
~/.local/state/pathchanger/test-lock-safety-design-r6.md
(SHA-256 e2e72e26f816624d4f0bb2b25d2802f9c5002391b7db5f5d8b906c3ccdf7a3fe).

This is a superset of the previous single-PID lock: the CLI (`run`, `status`,
`--wait`, `--owner`, `-- <command ...>`) is preserved. Added per r6:

  - start_new_session=True; the record carries child_pgid (C3a).
  - A launch handshake: the child is passed a read-only pipe fd in
    TEST_LOCK_READY_FD and is armed with exactly one byte b"1" only AFTER the
    run record is durably written (C2). Parent death before arming => the child
    reads EOF (or its own read timeout) and aborts before any work.
  - Crash-safe record write with short-write detection (C1a/M1/M5).
  - Three-class record: WELLFORMED / LEGACY / UNKNOWN (C1b/M2).
  - The normative conservative `ps -g` predicate (C3c/M6), a total function whose
    only GONE signatures are Rule 5 and Rule 4's reuse branch.
  - An inherited-OFD liveness lock (descendants.lock) that a surviving child tree
    holds past parent death (C3b). Relied upon for GONE only after the mandatory
    inheritance/topology gate (ofd_gate.py, T17/G1-G6) has passed on this build;
    otherwise the PGID predicate + 2400 s window is the sole guarantee, and PGID
    protection is retained as defense-in-depth even after the gate passes.
  - fd=None sentinels; os.close(w) in the outer finally (C2 NB).
  - Three-outcome resolution for an UNKNOWN record: busy->wait, free->proceed,
    inconclusive->refuse (exit 76).

The transaction-side pieces of r6 (the fail-closed handshake prologue that reads
TEST_LOCK_READY_FD, and the outer/inner `timeout` step bounding) live in the D18b
transaction script, which is out of this implementation's authorized scope. This
tool provides their test-lock counterparts: it sets TEST_LOCK_READY_FD, passes the
read fd, arms with b"1", launches with start_new_session, and records child_pgid.

    test_lock.py run [--wait SECONDS] [--owner NAME] -- <command ...>
    test_lock.py status

Exit status: the command's own, or
    75 (EX_TEMPFAIL) when the lock could not be taken within --wait seconds,
    76 when a prior run's liveness is INCONCLUSIVE (fail closed; refuse),
    70 (EX_SOFTWARE) when the run record could not be durably written.
"""

import argparse
import datetime
import errno
import fcntl
import json
import os
import signal
import subprocess
import sys
import time

STATE_DIR = os.path.expanduser("~/.local/state/pathchanger")
LOCK_PATH = os.path.join(STATE_DIR, "test.lock")
DESCENDANTS_LOCK_PATH = os.path.join(STATE_DIR, "descendants.lock")
OFD_GATE_MARKER_PATH = os.path.join(STATE_DIR, "ofd-gate.json")

EX_SOFTWARE = 70
EX_TEMPFAIL = 75
EX_REFUSE_INCONCLUSIVE = 76

# C3a / C3c window. The transaction's agreed hard ceiling (outer `timeout` 1900 s
# + 120 s kill-after = 2020 s) must sit inside this window with margin. The
# assertion below fails closed if the window is ever shrunk below the ceiling.
OUTER_TOTAL_SECONDS = 1900
OUTER_KILL_AFTER_SECONDS = 120
REUSE_GUARD_WINDOW_SECONDS = 2400
assert REUSE_GUARD_WINDOW_SECONDS >= OUTER_TOTAL_SECONDS + OUTER_KILL_AFTER_SECONDS + 300, (
    "REUSE_GUARD_WINDOW_SECONDS must exceed the transaction ceiling by >=300 s "
    f"({REUSE_GUARD_WINDOW_SECONDS} < {OUTER_TOTAL_SECONDS + OUTER_KILL_AFTER_SECONDS + 300})"
)

# Handshake arm byte: exactly b"1". The child's prologue (D18b) accepts only this.
ARM_BYTE = b"1"
PS_TIMEOUT_SECONDS = 10.0

# Record classes
WELLFORMED = "WELLFORMED"
LEGACY = "LEGACY"
UNKNOWN = "UNKNOWN"
EMPTY = "EMPTY"

# Liveness verdicts
BUSY = "BUSY"
FREE = "FREE"
INCONCLUSIVE = "INCONCLUSIVE"

# `ps -g` predicate outcomes
GONE = "GONE"

_REQUIRED_KEYS = {
    "owner": (str,),
    "command": (str,),
    "acquired_at": (str,),
    "holder_pid": (int, type(None)),
    "holder_started": (str, type(None)),
    "child_pid": (int, type(None)),
    "child_started": (str, type(None)),
    "child_pgid": (int, type(None)),
}


class ShortRecordWrite(Exception):
    """os.write wrote fewer bytes than the record buffer (C1a/M1)."""

    def __init__(self, written, expected):
        super().__init__(f"short record write: {written} of {expected} bytes")
        self.written = written
        self.expected = expected


# --------------------------------------------------------------------------- #
# Process identity helpers
# --------------------------------------------------------------------------- #

def process_start(pid):
    """The process's start time as `ps` prints it, or None when not running."""
    if pid is None or pid <= 1:
        return None
    try:
        os.kill(pid, 0)
    except OSError as error:
        if error.errno != errno.EPERM:  # EPERM: alive but not ours
            return None
    try:
        out = subprocess.run(
            ["/bin/ps", "-o", "lstart=", "-p", str(pid)],
            capture_output=True, text=True, timeout=PS_TIMEOUT_SECONDS,
        ).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None
    return out or None


def pid_liveness(pid, started):
    """3-valued identity check: 'live' | 'gone' | 'error'.

    A PID-check error is NEVER 'gone' (r6 LEGACY rule): callers must not read an
    error as free.
    """
    if started is None:
        # No recorded start time: cannot identify the process -> not provably gone.
        return "error" if pid else "gone"
    try:
        os.kill(pid, 0)
    except OSError as error:
        if error.errno == errno.ESRCH:
            return "gone"
        if error.errno != errno.EPERM:
            return "error"
        # EPERM: alive but not ours; fall through to the start-time comparison.
    except Exception:
        return "error"
    now = process_start(pid)
    if now is None:
        # os.kill said alive (or EPERM) but ps found nothing: ambiguous, not gone.
        return "error"
    return "live" if now == started else "gone"


# --------------------------------------------------------------------------- #
# Record read / classify / write (C1a, C1b, M1, M2, M5)
# --------------------------------------------------------------------------- #

def read_raw(fd):
    """Return the leading JSON object in the lock file, or None if none parses.

    Uses raw_decode so trailing bytes (a killed-before-ftruncate write, or a
    short-write tail) are ignored. Returns ("EMPTY", {}) for an empty file.
    """
    os.lseek(fd, 0, os.SEEK_SET)
    data = b""
    while True:
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        data += chunk
    text = data.decode("utf-8", "replace").lstrip()
    if text == "":
        return EMPTY, {}
    try:
        obj, _end = json.JSONDecoder().raw_decode(text)
    except ValueError:
        return UNKNOWN, {}
    if not isinstance(obj, dict):
        return UNKNOWN, {}
    return None, obj


def classify_record(fd):
    """Classify the on-disk record: (WELLFORMED|LEGACY|UNKNOWN|EMPTY, record)."""
    pre, obj = read_raw(fd)
    if pre is not None:
        return pre, obj

    def valid(key):
        return key in obj and isinstance(obj[key], _REQUIRED_KEYS[key])

    non_pgid = [k for k in _REQUIRED_KEYS if k != "child_pgid"]
    if not all(valid(k) for k in non_pgid):
        return UNKNOWN, obj
    if "child_pgid" not in obj:
        return LEGACY, obj
    if not isinstance(obj["child_pgid"], _REQUIRED_KEYS["child_pgid"]):
        return UNKNOWN, obj
    return WELLFORMED, obj


def write_record(fd, record):
    """Crash-safe in-place record write (C1a/M1/M5).

    A single os.write cannot be torn by SIGKILL. ftruncate runs only after a full
    write; a short write raises ShortRecordWrite BEFORE the caller arms the child,
    so the child is never released on a failed durable write.
    """
    buf = (json.dumps(record, indent=2) + "\n").encode("utf-8")
    os.lseek(fd, 0, os.SEEK_SET)
    written = os.write(fd, buf)
    if written != len(buf):
        raise ShortRecordWrite(written, len(buf))
    os.ftruncate(fd, len(buf))
    os.fsync(fd)


# --------------------------------------------------------------------------- #
# C3c: the normative conservative `ps -g` predicate (M6)
# --------------------------------------------------------------------------- #

def _parse_lstart(text):
    """Parse a `ps` lstart string to epoch seconds; None on failure."""
    text = text.strip()
    if not text:
        return None
    for fmt in ("%a %b %d %H:%M:%S %Y", "%a %b  %d %H:%M:%S %Y"):
        try:
            return time.mktime(time.strptime(text, fmt))
        except ValueError:
            continue
    # Collapse repeated spaces (ps pads the day) and retry.
    collapsed = " ".join(text.split())
    try:
        return time.mktime(time.strptime(collapsed, "%a %b %d %H:%M:%S %Y"))
    except ValueError:
        return None


def group_predicate(child_pgid, leader_started_epoch, ps_runner=None):
    """Normative C3c predicate. Returns BUSY | GONE | INCONCLUSIVE.

    Rule 1 ps raises/errors/times out                      -> INCONCLUSIVE
    Rule 2 return code not in {0, 1}                        -> INCONCLUSIVE
    Rule 3 nonempty stderr (any diagnostic)                -> INCONCLUSIVE
    Rule 4 members present -> BUSY, unless EVERY member's lstart lies strictly
           outside [leader - 1 s, leader + REUSE_GUARD_WINDOW_SECONDS] -> GONE
           (lstart parse failure => in-window => BUSY; missing leader => BUSY)
    Rule 5 rc == 1 AND stderr empty AND zero member lines  -> GONE
    Rule 6 (catch-all/total) anything else incl. rc 0 + empty stderr + zero lines
           -> INCONCLUSIVE. No unspecified result falls through to GONE.
    """
    if child_pgid is None or child_pgid <= 1:
        return INCONCLUSIVE
    runner = ps_runner or _default_ps_runner
    try:
        rc, stdout, stderr = runner(child_pgid)
    except Exception:
        return INCONCLUSIVE  # Rule 1
    if rc not in (0, 1):
        return INCONCLUSIVE  # Rule 2
    if stderr.strip():
        return INCONCLUSIVE  # Rule 3
    members = [ln for ln in stdout.splitlines() if ln.strip()]
    if members:  # Rule 4
        if leader_started_epoch is None:
            return BUSY
        low = leader_started_epoch - 1
        high = leader_started_epoch + REUSE_GUARD_WINDOW_SECONDS
        for line in members:
            # format: "<pid> <lstart...>"
            parts = line.strip().split(None, 1)
            lstart = _parse_lstart(parts[1]) if len(parts) > 1 else None
            if lstart is None:
                return BUSY  # parse failure => in-window => BUSY
            if low <= lstart <= high:
                return BUSY  # a member within the window => our tree => BUSY
        return GONE  # every member strictly outside the window => reused PGID
    if rc == 1:  # Rule 5: zero members already established above
        return GONE
    return INCONCLUSIVE  # Rule 6 catch-all (e.g. rc 0 + empty stderr + zero lines)


def _default_ps_runner(child_pgid):
    done = subprocess.run(
        ["/bin/ps", "-g", str(child_pgid), "-o", "pid=,lstart="],
        capture_output=True, text=True, timeout=PS_TIMEOUT_SECONDS,
    )
    return done.returncode, done.stdout, done.stderr


# --------------------------------------------------------------------------- #
# C3b: inherited-OFD liveness lock
# --------------------------------------------------------------------------- #

def descendants_signal(path=DESCENDANTS_LOCK_PATH):
    """Probe the OFD liveness lock without holding it. 'HELD' | 'FREE' | 'ERROR'.

    HELD  => a prior run's child tree still holds the inherited OFD (busy).
    FREE  => no descendant holds it.
    ERROR => the probe itself failed (never read as free).
    """
    fd = None
    try:
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    except OSError:
        return "ERROR"
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return "HELD"
    except OSError:
        return "ERROR"
    else:
        fcntl.flock(fd, fcntl.LOCK_UN)
        return "FREE"
    finally:
        if fd is not None:
            os.close(fd)


def ofd_gate_passed():
    """True only if the mandatory OFD inheritance/topology gate (T17/G1-G6) has
    passed on the current `timeout`/coreutils build. Until then the PGID predicate
    is the sole GONE authority; the OFD lock is held and corroborative only."""
    try:
        with open(OFD_GATE_MARKER_PATH, "r") as handle:
            marker = json.load(handle)
    except (OSError, ValueError):
        return False
    if marker.get("result") != "pass":
        return False
    recorded = marker.get("toolchain")
    current = toolchain_identity()
    return bool(recorded) and recorded == current


def toolchain_identity():
    """Identity of the `timeout` build the gate must track (first version line)."""
    for path in ("/opt/homebrew/bin/timeout", "/usr/local/bin/timeout"):
        if os.path.exists(path):
            try:
                out = subprocess.run([path, "--version"], capture_output=True,
                                     text=True, timeout=PS_TIMEOUT_SECONDS).stdout
                first = out.splitlines()[0].strip() if out else ""
                return f"{path}: {first}"
            except (OSError, subprocess.SubprocessError, IndexError):
                return path
    return "no-timeout"


# --------------------------------------------------------------------------- #
# Combined liveness of a PRIOR run's record (three-outcome)
# --------------------------------------------------------------------------- #

def record_run_live(cls, record, ps_runner=None, descendants_probe=None,
                    ofd_adopted=None):
    """Resolve whether a PRIOR run is still live: BUSY | FREE | INCONCLUSIVE.

    OFD lock is primary when adopted (gate passed); the C3c PGID predicate is the
    sole GONE authority until then and is always retained as defense-in-depth. A
    PID-check or ps error is never read as free.
    """
    if ofd_adopted is None:
        ofd_adopted = ofd_gate_passed()
    probe = descendants_probe or (lambda: descendants_signal())

    if cls == EMPTY:
        return FREE

    # A cleanly-released record (holder, child pid, and child pgid all null) means the
    # run ended normally -> FREE. Applies to WELLFORMED and LEGACY only; an UNKNOWN
    # (torn/invalid) record is never read as free on the strength of its own fields.
    if cls in (WELLFORMED, LEGACY) and record.get("holder_pid") is None \
            and record.get("child_pid") is None and record.get("child_pgid") is None:
        return FREE

    if cls == LEGACY:
        holder_pid = record.get("holder_pid")
        child_pid = record.get("child_pid")
        if holder_pid is None and child_pid is None:
            return FREE                      # released record
        if child_pid is None:
            return FREE                      # nothing identifiable recorded
        state = pid_liveness(child_pid, record.get("child_started"))
        if state == "live":
            return BUSY
        if state == "gone":
            return FREE
        return INCONCLUSIVE                  # error: never free

    if cls == WELLFORMED:
        child_pgid = record.get("child_pgid")
        leader = _parse_lstart(record.get("child_started") or "")
        pgid = group_predicate(child_pgid, leader, ps_runner=ps_runner)
        if ofd_adopted:
            ofd = probe()
            busy = (ofd == "HELD") or (pgid == BUSY)
            free = (ofd == "FREE") and (pgid == GONE)
            if busy:
                return BUSY
            if free:
                return FREE
            return INCONCLUSIVE
        # OFD not adopted: the PGID predicate is the authority.
        if pgid == BUSY:
            return BUSY
        if pgid == GONE:
            return FREE
        return INCONCLUSIVE

    # UNKNOWN record: no trustworthy pgid. OFD (if adopted) is the only signal.
    if ofd_adopted:
        ofd = probe()
        if ofd == "HELD":
            return BUSY
        if ofd == "FREE":
            return FREE
        return INCONCLUSIVE
    return INCONCLUSIVE                        # fail closed


# --------------------------------------------------------------------------- #
# Lock file helpers
# --------------------------------------------------------------------------- #

def open_lock():
    os.makedirs(STATE_DIR, exist_ok=True)
    return os.open(LOCK_PATH, os.O_RDWR | os.O_CREAT, 0o644)


def describe(cls, record):
    if cls == EMPTY:
        return "free (no prior run)"
    if cls == UNKNOWN:
        return "unknown/torn record"
    who = record.get("owner", "?")
    hp = record.get("holder_pid")
    if hp is None and record.get("child_pid") is None:
        return f"released by {who}"
    return (f"recorded by {who} holder_pid={hp} child_pid={record.get('child_pid')} "
            f"child_pgid={record.get('child_pgid')} cls={cls}")


# --------------------------------------------------------------------------- #
# status / acquire / run
# --------------------------------------------------------------------------- #

def status():
    fd = open_lock()
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        cls, record = classify_record(fd)
        print(f"held (live holder): {describe(cls, record)}")
        return 1
    try:
        cls, record = classify_record(fd)
        verdict = record_run_live(cls, record)
        fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        pass
    if verdict == FREE:
        print("free")
        return 0
    if verdict == INCONCLUSIVE:
        print(f"inconclusive (fail-closed, refuse): {describe(cls, record)}")
        return 1
    print(f"orphan tree still live: {describe(cls, record)}")
    return 1


def _wait_until_free(fd, deadline, announce):
    """Return FREE, or EX_TEMPFAIL/EX_REFUSE code. Re-reads the record each poll."""
    told = False
    while True:
        cls, record = classify_record(fd)
        verdict = record_run_live(cls, record)
        if verdict == FREE:
            return FREE
        if verdict == INCONCLUSIVE:
            announce(f"prior run liveness inconclusive; refusing (exit "
                     f"{EX_REFUSE_INCONCLUSIVE}): {describe(cls, record)}")
            return EX_REFUSE_INCONCLUSIVE
        if not told:
            announce(f"orphan tree still live; waiting: {describe(cls, record)}")
            told = True
        if deadline is not None and time.monotonic() >= deadline:
            return EX_TEMPFAIL
        time.sleep(2)


def run(args):
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        print("test_lock.py run: no command given", file=sys.stderr)
        return 2

    def announce(message):
        print(f"[test-lock] {message}", file=sys.stderr, flush=True)

    fd = open_lock()
    deadline = None if args.wait is None else time.monotonic() + args.wait

    # 1) Main flock (bounded by --wait).
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            announce("a live holder holds the main lock; waiting")
            if deadline is not None and time.monotonic() >= deadline:
                announce(f"gave up after {args.wait} s")
                os.close(fd)
                return EX_TEMPFAIL
            time.sleep(2)

    # 2) Resolve any prior run's orphan tree (three-outcome, bounded by --wait).
    verdict = _wait_until_free(fd, deadline, announce)
    if verdict != FREE:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)
        if verdict == EX_TEMPFAIL:
            announce(f"gave up after {args.wait} s")
        return verdict

    # 3) Take the OFD liveness lock for OUR run, then launch.
    r = w = descendants_fd = None
    exit_code = None
    acquired_at = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
    try:
        while True:
            descendants_fd = os.open(DESCENDANTS_LOCK_PATH, os.O_RDWR | os.O_CREAT, 0o644)
            try:
                fcntl.flock(descendants_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                os.close(descendants_fd)
                descendants_fd = None
                announce("descendants lock held by a surviving tree; waiting")
                if deadline is not None and time.monotonic() >= deadline:
                    exit_code = EX_TEMPFAIL
                    break
                time.sleep(2)
        if exit_code == EX_TEMPFAIL:
            announce(f"gave up after {args.wait} s")
            # The finally releases the main lock and closes fds.
            return EX_TEMPFAIL
        os.set_inheritable(descendants_fd, True)

        rfd, w = os.pipe()
        r = rfd
        os.set_inheritable(r, True)

        child_env = dict(os.environ)
        child_env["TEST_LOCK_READY_FD"] = str(r)

        child = None
        try:
            child = subprocess.Popen(
                command,
                start_new_session=True,
                pass_fds=(r, descendants_fd),
                env=child_env,
            )
        except OSError as error:
            announce(f"failed to launch command: {error}")
            exit_code = 127
        if child is not None:
            os.close(r); r = None                       # parent no longer needs read end
            os.close(descendants_fd); descendants_fd = None  # the child tree holds the OFD

            try:
                child_pgid = os.getpgid(child.pid)
            except OSError:
                child_pgid = child.pid                  # session leader: pgid == pid

            # Forward signals to the WHOLE child group (C2).
            signalled = {"num": None}

            def forward(signum, _frame):
                signalled["num"] = signum
                try:
                    os.killpg(child.pid, signum)
                except ProcessLookupError:
                    pass

            for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(s, forward)

            record = {
                "owner": args.owner,
                "command": " ".join(command),
                "cwd": os.getcwd(),
                "acquired_at": acquired_at,
                "holder_pid": os.getpid(),
                "holder_started": process_start(os.getpid()),
                "child_pid": child.pid,
                "child_started": process_start(child.pid),
                "child_pgid": child_pgid,
            }
            armed = False
            try:
                write_record(fd, record)
                armed = True
            except ShortRecordWrite as error:
                announce(f"record write failed ({error}); NOT arming child "
                         f"(exit {EX_SOFTWARE})")
                exit_code = EX_SOFTWARE

            announce(f"acquired by {args.owner} holder_pid={os.getpid()} "
                     f"child_pid={child.pid} child_pgid={child_pgid} "
                     f"armed={armed} ofd_adopted={ofd_gate_passed()}")

            if armed:
                try:
                    os.write(w, ARM_BYTE)
                except BrokenPipeError:
                    pass

            code = child.wait()
            if exit_code is None:
                exit_code = code
    finally:
        # fd=None sentinels: close each descriptor we still own exactly once.
        if w is not None:
            os.close(w); w = None
        if r is not None:
            os.close(r); r = None
        if descendants_fd is not None:
            os.close(descendants_fd); descendants_fd = None
        released = {
            "owner": args.owner,
            "command": " ".join(command),
            "cwd": os.getcwd(),
            "acquired_at": acquired_at,
            "holder_pid": None,
            "holder_started": None,
            "child_pid": None,
            "child_started": None,
            "child_pgid": None,
            "released_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        }
        try:
            write_record(fd, released)
        except ShortRecordWrite:
            pass  # torn released record is UNKNOWN on next read; fail-closed, never free
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)
        announce("released")
    return exit_code if exit_code is not None else 0


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="action", required=True)
    run_parser = sub.add_parser("run", help="run a command holding the lock")
    run_parser.add_argument("--wait", type=float, default=None,
                            help="seconds to wait for the lock (default: wait forever)")
    run_parser.add_argument("--owner", default=os.environ.get("PATHCHANGER_AGENT", "unknown"),
                            help="who holds it, e.g. main-agent or mapkit-agent")
    run_parser.add_argument("command", nargs=argparse.REMAINDER)
    sub.add_parser("status", help="print the holder, or 'free'")
    args = parser.parse_args()
    sys.exit(status() if args.action == "status" else run(args))


if __name__ == "__main__":
    main()
