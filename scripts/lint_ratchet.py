#!/usr/bin/env python3
"""Size-rule ratchet for SwiftLint (P1-3).

SwiftLint's baseline matches violations on their reason text. The size rules
embed the measured value in that text ("currently contains 4314"), so one added
line to a recorded file looks like a brand-new violation and an unchanged-size
edit looks fine only by accident. Those rules are therefore kept OUT of
`.swiftlint-baseline.json` and judged here against `.swiftlint-size-ratchet.json`,
where each entry records its rule, file, symbol (the stripped declaration line;
null for file_length) and the maximum value allowed.

Policy (owner, 2026-11-30):
  * a recorded value may never grow, and a new size violation fails;
  * when a recorded file or function really must grow, its value is raised in a
    SEPARATE commit that touches only the ratchet file and whose message names
    the new number (and the reason);
  * every increase against the base branch is printed;
  * `tighten` lowers recorded values to what the code measures now.

Everything fails closed: unreadable input, an unknown base ref, a size rule in
the baseline, or a malformed ratchet entry is an error, not a pass.

Exit status: 0 pass, 1 policy failure, 2 usage/input error.
"""
import argparse
import json
import os
import re
import subprocess
import sys

SIZE_RULES = (
    "file_length",
    "type_body_length",
    "function_body_length",
    "cyclomatic_complexity",
    "function_parameter_count",
)
RATCHET_PATH = ".swiftlint-size-ratchet.json"
BASELINE_PATH = ".swiftlint-baseline.json"


class InputError(Exception):
    pass


def fail_input(message):
    raise InputError(message)


# --------------------------------------------------------------------------
# Loading


def load_json_file(path, what):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as error:
        fail_input("cannot read %s %s: %s" % (what, path, error))


def parse_ratchet(data, origin):
    if not isinstance(data, dict) or data.get("version") != 1 or not isinstance(data.get("entries"), list):
        fail_input("%s is not a version-1 ratchet with an entries list" % origin)
    entries = []
    for index, entry in enumerate(data["entries"]):
        if not isinstance(entry, dict):
            fail_input("%s entry %d is not an object" % (origin, index))
        rule = entry.get("rule")
        path = entry.get("file")
        symbol = entry.get("symbol")
        maximum = entry.get("max")
        if rule not in SIZE_RULES:
            fail_input("%s entry %d has rule %r, which is not a size rule" % (origin, index, rule))
        if not isinstance(path, str) or not path or os.path.isabs(path):
            fail_input("%s entry %d needs a repository-relative file" % (origin, index))
        if rule == "file_length":
            if symbol is not None:
                fail_input("%s entry %d: file_length entries have a null symbol" % (origin, index))
        elif not isinstance(symbol, str):
            fail_input("%s entry %d: %s entries need a symbol string" % (origin, index, rule))
        if isinstance(maximum, bool) or not isinstance(maximum, int) or maximum < 0:
            fail_input("%s entry %d needs a non-negative integer max" % (origin, index))
        entries.append((rule, path, symbol, maximum))
    return group(entries)


def group(entries):
    grouped = {}
    for rule, path, symbol, value in entries:
        grouped.setdefault((rule, path, symbol), []).append(value)
    for key in grouped:
        grouped[key].sort(reverse=True)
    return grouped


def measured_value(reason):
    numbers = re.findall(r"\d+", reason or "")
    if not numbers:
        fail_input("cannot read a measured value from reason %r" % reason)
    return int(numbers[-1])


def relative_path(repo, path):
    real_repo = os.path.realpath(repo)
    real_path = os.path.realpath(path if os.path.isabs(path) else os.path.join(repo, path))
    relative = os.path.relpath(real_path, real_repo)
    if relative.startswith(".."):
        fail_input("violation file %s is outside the repository" % path)
    return relative


def symbol_at(repo, relative, line):
    try:
        with open(os.path.join(repo, relative), "r", encoding="utf-8", errors="replace") as handle:
            lines = handle.read().split("\n")
    except OSError as error:
        fail_input("cannot read %s for its symbol: %s" % (relative, error))
    if not isinstance(line, int) or line < 1 or line > len(lines):
        fail_input("violation line %r is outside %s" % (line, relative))
    return lines[line - 1].strip()


def load_violations(repo, path):
    data = load_json_file(path, "SwiftLint JSON report")
    if not isinstance(data, list):
        fail_input("SwiftLint JSON report %s is not a list" % path)
    size, ordinary = [], []
    for item in data:
        if not isinstance(item, dict) or not isinstance(item.get("rule_id"), str) or not isinstance(item.get("file"), str):
            fail_input("SwiftLint JSON report %s has a malformed violation: %r" % (path, item))
        relative = relative_path(repo, item["file"])
        rule = item["rule_id"]
        if rule in SIZE_RULES:
            symbol = None if rule == "file_length" else symbol_at(repo, relative, item.get("line"))
            size.append((rule, relative, symbol, measured_value(item.get("reason"))))
        else:
            ordinary.append((relative, item.get("line"), rule, item.get("reason")))
    return group(size), ordinary


def check_baseline_has_no_size_rules(path):
    data = load_json_file(path, "baseline")
    if not isinstance(data, list):
        fail_input("baseline %s is not a list" % path)
    hidden = 0
    for entry in data:
        try:
            rule = entry["violation"]["ruleIdentifier"]
        except (TypeError, KeyError):
            fail_input("baseline %s has a malformed entry" % path)
        if rule in SIZE_RULES:
            hidden += 1
    if hidden:
        fail_input("baseline %s holds %d size-rule entries; size rules belong in %s" % (path, hidden, RATCHET_PATH))


# --------------------------------------------------------------------------
# Git


def git(repo, *args, check=True):
    result = subprocess.run(["git", "-C", repo] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if check and result.returncode != 0:
        fail_input("git %s failed: %s" % (" ".join(args), result.stderr.decode("utf-8", "replace").strip()))
    return result


def ratchet_at(repo, rev, label):
    """The ratchet recorded at `rev`, or None if that revision has no ratchet file."""
    listed = git(repo, "ls-tree", "--name-only", rev, "--", RATCHET_PATH).stdout.decode("utf-8").strip()
    if not listed:
        return None
    blob = git(repo, "show", "%s:%s" % (rev, RATCHET_PATH)).stdout
    try:
        data = json.loads(blob.decode("utf-8"))
    except ValueError as error:
        fail_input("ratchet at %s is not JSON: %s" % (label, error))
    return parse_ratchet(data, "ratchet at %s" % label)


def raises(old, new):
    """Entries whose recorded values went up from `old` to `new` (both grouped)."""
    found = []
    for key in sorted(new, key=sort_key):
        before = (old or {}).get(key, [])
        after = new[key]
        for position, value in enumerate(after):
            previous = before[position] if position < len(before) else None
            if previous is None or value > previous:
                found.append((key, previous, value))
    return found


def sort_key(key):
    rule, path, symbol = key
    return (path, rule, symbol or "")


def describe(key):
    rule, path, symbol = key
    return "%s %s%s" % (rule, path, "" if symbol is None else " [%s]" % symbol)


# --------------------------------------------------------------------------
# Commands


def compare(current, recorded):
    """Return (failures, notes) comparing measured values with recorded maxima."""
    failures, notes = [], []
    for key in sorted(current, key=sort_key):
        measured = current[key]
        limits = recorded.get(key, [])
        for position, value in enumerate(measured):
            if position >= len(limits):
                failures.append("NEW size violation: %s measures %d with no ratchet entry (move new code into a new file, or record it in its own commit)" % (describe(key), value))
            elif value > limits[position]:
                failures.append("GREW: %s measures %d, recorded max %d" % (describe(key), value, limits[position]))
            elif value < limits[position]:
                notes.append("can tighten: %s measures %d, recorded max %d (run scripts/lint.sh --tighten)" % (describe(key), value, limits[position]))
    for key in sorted(recorded, key=sort_key):
        spare = len(recorded[key]) - len(current.get(key, []))
        if spare > 0:
            notes.append("can tighten: %s has %d recorded entr%s with no current violation" % (describe(key), spare, "y" if spare == 1 else "ies"))
    return failures, notes


def commit_policy(repo, base, ratchet_now):
    """Raised limits must be committed alone, with the new number in the message."""
    failures = []
    head_ratchet = ratchet_at(repo, "HEAD", "HEAD")
    pending = raises(head_ratchet, ratchet_now)
    for key, previous, value in pending:
        failures.append("UNCOMMITTED raise: %s %s -> %d is not in a commit of its own" % (describe(key), "new" if previous is None else previous, value))
    revisions = git(repo, "rev-list", "--reverse", "%s..HEAD" % base).stdout.decode("utf-8").split()
    for revision in revisions:
        parents = git(repo, "rev-list", "--parents", "-n", "1", revision).stdout.decode("utf-8").split()[1:]
        if len(parents) > 1:
            # A merge may carry any parent's values, but nothing above all of them:
            # a raise made while resolving a merge is not in a commit of its own.
            combined = {}
            for each in parents:
                for key, values in (ratchet_at(repo, each, each[:12]) or {}).items():
                    merged = combined.get(key, [])
                    width = max(len(merged), len(values))
                    padded = [merged[i] if i < len(merged) else -1 for i in range(width)]
                    combined[key] = [max(padded[i], values[i]) if i < len(values) else padded[i] for i in range(width)]
            merged_raise = raises(combined, ratchet_at(repo, revision, revision[:12]) or {})
            if merged_raise:
                failures.append("MERGE commit %s raises ratchet limits above every parent (%s); raise limits in a separate commit" % (revision[:12], "; ".join("%s -> %d" % (describe(key), value) for key, _, value in merged_raise)))
            continue
        parent = parents[0] if parents else None
        if parent is None:
            changed = git(repo, "show", "--name-only", "--format=", revision).stdout.decode("utf-8").split("\n")
        else:
            changed = git(repo, "diff", "--name-only", parent, revision).stdout.decode("utf-8").split("\n")
        changed = [name for name in changed if name]
        if RATCHET_PATH not in changed:
            continue
        before = ratchet_at(repo, parent, parent[:12]) if parent else None
        after = ratchet_at(repo, revision, revision[:12])
        raised = raises(before, after or {})
        if not raised:
            continue
        short = revision[:12]
        others = [name for name in changed if name != RATCHET_PATH]
        if others:
            failures.append("MIXED commit %s raises ratchet limits and also changes %s; raise limits in a separate commit" % (short, ", ".join(sorted(others))))
        if before is None:
            continue  # the commit that creates the ratchet records the starting values
        message = git(repo, "log", "-1", "--format=%B", revision).stdout.decode("utf-8")
        for key, previous, value in raised:
            if not re.search(r"(?<!\d)%d(?!\d)" % value, message):
                failures.append("UNNAMED raise in %s: the message must name the new value %d for %s" % (short, value, describe(key)))
    return failures


def command_check(args):
    check_baseline_has_no_size_rules(os.path.join(args.repo, BASELINE_PATH))
    recorded = parse_ratchet(load_json_file(os.path.join(args.repo, RATCHET_PATH), "ratchet"), RATCHET_PATH)
    current, ordinary = load_violations(args.repo, args.violations)
    failures = []
    for path, line, rule, reason in ordinary:
        failures.append("NEW violation (not in %s): %s:%s %s: %s" % (BASELINE_PATH, path, line, rule, reason))
    grown, notes = compare(current, recorded)
    failures.extend(grown)
    if args.no_base:
        print("lint: base comparison skipped (--no-base); increases and commit policy NOT checked")
    else:
        base = git(args.repo, "rev-parse", "--verify", "--quiet", "%s^{commit}" % args.base_ref, check=False)
        if base.returncode != 0:
            fail_input("base ref %r does not resolve to a commit (fetch it, or pass --no-base explicitly)" % args.base_ref)
        base_sha = base.stdout.decode("utf-8").strip()
        base_ratchet = ratchet_at(args.repo, base_sha, args.base_ref)
        if base_ratchet is None:
            print("lint: %s has no %s; every entry counts as an increase" % (args.base_ref, RATCHET_PATH))
        increases = raises(base_ratchet, recorded)
        for key, previous, value in increases:
            print("INCREASE vs %s: %s %s -> %d" % (args.base_ref, describe(key), "new" if previous is None else previous, value))
        if not increases:
            print("lint: no ratchet increases vs %s" % args.base_ref)
        failures.extend(commit_policy(args.repo, base_sha, recorded))
    for note in notes:
        print(note)
    for failure in failures:
        print(failure)
    if failures:
        print("lint: FAILED (%d problem%s)" % (len(failures), "" if len(failures) == 1 else "s"))
        return 1
    print("lint: passed (%d ratchet entries, %d ordinary violations outside the baseline)" % (sum(len(v) for v in recorded.values()), len(ordinary)))
    return 0


def write_ratchet(path, grouped):
    entries = []
    for key in sorted(grouped, key=sort_key):
        rule, file_path, symbol = key
        for value in grouped[key]:
            entries.append({"rule": rule, "file": file_path, "symbol": symbol, "max": value})
    with open(path, "w", encoding="utf-8") as handle:
        json.dump({"version": 1, "entries": entries}, handle, indent=2, ensure_ascii=False)
        handle.write("\n")


def command_tighten(args):
    path = os.path.join(args.repo, RATCHET_PATH)
    recorded = parse_ratchet(load_json_file(path, "ratchet"), RATCHET_PATH)
    current, _ = load_violations(args.repo, args.violations)
    tightened, changes = {}, []
    for key in sorted(recorded, key=sort_key):
        limits = recorded[key]
        measured = current.get(key, [])
        kept = [min(limit, value) for limit, value in zip(limits, measured)]
        for position, limit in enumerate(limits):
            if position >= len(kept):
                changes.append("removed: %s (max %d, no current violation)" % (describe(key), limit))
            elif kept[position] < limit:
                changes.append("lowered: %s %d -> %d" % (describe(key), limit, kept[position]))
        if kept:
            tightened[key] = kept
    for change in changes:
        print(change)
    if changes:
        write_ratchet(path, tightened)
        print("lint: tightened %d entr%s in %s" % (len(changes), "y" if len(changes) == 1 else "ies", RATCHET_PATH))
    else:
        print("lint: nothing to tighten")
    return 0


def command_init(args):
    path = os.path.join(args.repo, RATCHET_PATH)
    if os.path.exists(path):
        fail_input("%s already exists; init only creates it" % RATCHET_PATH)
    current, _ = load_violations(args.repo, args.violations)
    write_ratchet(path, current)
    print("lint: recorded %d entries in %s" % (sum(len(v) for v in current.values()), RATCHET_PATH))
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("command", choices=("check", "tighten", "init"))
    parser.add_argument("--repo", required=True)
    parser.add_argument("--violations", required=True, help="SwiftLint --reporter json output")
    parser.add_argument("--base-ref", default="origin/main")
    parser.add_argument("--no-base", action="store_true")
    args = parser.parse_args(argv)
    try:
        if args.command == "check":
            return command_check(args)
        if args.command == "tighten":
            return command_tighten(args)
        return command_init(args)
    except InputError as error:
        print("lint: ERROR: %s" % error)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
