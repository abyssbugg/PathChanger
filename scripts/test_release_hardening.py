#!/usr/bin/env python3
"""Static and behavioral tests for release packaging & workflow hardening (BL-001 / AUDIT-06, BL-010 / AUDIT-05).

Run: python3 scripts/test_release_hardening.py
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PASS_COUNT = 0
FAIL_COUNT = 0


def report(ok: bool, name: str, detail: str = "") -> None:
    global PASS_COUNT, FAIL_COUNT
    if ok:
        PASS_COUNT += 1
        print(f"PASS {name}")
    else:
        FAIL_COUNT += 1
        print(f"FAIL {name}{': ' + detail if detail else ''}")


def strip_comments(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def join_continuations(text: str) -> list[str]:
    """Join backslash-continued shell lines into logical commands."""
    commands: list[str] = []
    buf = ""
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            if buf:
                commands.append(buf)
                buf = ""
            continue
        if line.endswith("\\"):
            buf += line[:-1].rstrip() + " "
        else:
            buf += line
            commands.append(buf)
            buf = ""
    if buf:
        commands.append(buf)
    return commands


def check_build_app_bundle() -> None:
    script_path = ROOT / "build-app-bundle.sh"
    raw = script_path.read_text(encoding="utf-8")
    code = strip_comments(raw)
    cmds = join_continuations(raw)

    syntax = subprocess.run(["bash", "-n", str(script_path)], capture_output=True, text=True)
    report(syntax.returncode == 0, "build-app-bundle.sh passes bash -n", syntax.stderr.strip())

    # 1. Never pass --deep to codesign when signing (verification --verify --deep is allowed).
    sign_cmds = [c for c in cmds if "codesign " in c and "--sign" in c]
    deep_sign_cmds = [c for c in sign_cmds if "--deep" in c]
    report(len(sign_cmds) >= 5, "build-app-bundle.sh signs nested components individually", f"found {len(sign_cmds)} sign commands")
    report(not deep_sign_cmds, "build-app-bundle.sh never uses deprecated --deep for codesign --sign", "; ".join(deep_sign_cmds))

    # 2. Production signing signs inside-out with --options runtime and --timestamp on every component.
    prod_sign_cmds = [c for c in sign_cmds if '"$SIGNING_IDENTITY"' in c]
    report(len(prod_sign_cmds) >= 5, "production signing covers XPCs, Autoupdate, Updater.app, Sparkle.framework, and app", f"found {len(prod_sign_cmds)}")
    missing_hardened = [c for c in prod_sign_cmds if "--options runtime" not in c or "--timestamp" not in c]
    report(not missing_hardened, "every production codesign invocation passes --options runtime and --timestamp", "; ".join(missing_hardened))

    # Inside-out ordering in production signing commands: XPCs -> Autoupdate -> Updater.app -> Sparkle.framework -> APP_DIR
    def first_idx(needle: str) -> int:
        for i, cmd in enumerate(prod_sign_cmds):
            if needle in cmd:
                return i
        return -1

    xpc_i = first_idx('"$xpc"')
    autoupdate_i = first_idx("Autoupdate")
    updater_i = first_idx("Updater.app")
    framework_i = first_idx('"$FRAMEWORKS_DIR/Sparkle.framework"')
    app_i = first_idx('"$APP_DIR"')
    order_ok = 0 <= xpc_i < autoupdate_i < updater_i < framework_i < app_i
    report(
        order_ok,
        "production codesign order is inside-out (XPCs -> Autoupdate -> Updater.app -> Sparkle.framework -> app)",
        f"indices={(xpc_i, autoupdate_i, updater_i, framework_i, app_i)}",
    )

    # 3. Missing scripts/location_bridge.py fails closed.
    bridge_block = re.search(r'if \[ -f "scripts/location_bridge\.py" \]; then(.*?)^fi', code, re.M | re.S)
    report(
        bool(bridge_block) and "exit 1" in bridge_block.group(1),
        "build-app-bundle.sh fails closed when scripts/location_bridge.py is missing",
    )

    # 4. Missing entitlements under REQUIRE_PRODUCTION_SIGNING=1 fails closed.
    ent_guard = re.search(
        r'if \[ ! -f "\$ENTITLEMENTS_FILE" \][^\n]*REQUIRE_PRODUCTION_SIGNING[^\n]*then(.*?)^fi',
        code,
        re.M | re.S,
    )
    report(
        bool(ent_guard) and "exit 1" in ent_guard.group(1),
        "build-app-bundle.sh fails closed when entitlements file is missing under REQUIRE_PRODUCTION_SIGNING=1",
    )

    # 5. Deterministic Sparkle.framework resolution prefers $BUILD_BIN_PATH and avoids blind `find .build -name "Sparkle.framework"`.
    report(
        '"$BUILD_BIN_PATH/Sparkle.framework"' in code,
        "build-app-bundle.sh checks $BUILD_BIN_PATH/Sparkle.framework first",
    )
    report(
        'find .build -name "Sparkle.framework"' not in code,
        "build-app-bundle.sh does not blindly grab the first Sparkle.framework anywhere under .build",
    )


def check_release_workflows() -> None:
    for wf_name in ("release.yml", "release-validation.yml"):
        text = (ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8")
        code = strip_comments(text)

        # 1. umask 077 before .p12 base64 decode
        cert_section = re.search(r"Import Developer ID Certificate(.*?)Setup Sparkle", code, re.S)
        umask_ok = False
        if cert_section:
            body = cert_section.group(1)
            umask_pos = body.find("umask 077")
            decode_pos = body.find("base64 --decode")
            umask_ok = 0 <= umask_pos < decode_pos
        report(umask_ok, f"{wf_name} sets umask 077 before decoding .p12 certificate")

        # 2. No --password on notarytool argv
        notary_section = re.search(r"Notarize and Staple DMG(.*?)Validate Gatekeeper", code, re.S)
        notary_body = notary_section.group(1) if notary_section else ""
        report(bool(notary_body), f"{wf_name} has Notarize and Staple DMG step")
        report(
            "--password" not in notary_body,
            f"{wf_name} never passes --password on notarytool argv",
        )
        report(
            "scripts/store-notary-credentials.py" in notary_body
            and "--keychain-profile" in notary_body
            and '--keychain "$SIGNING_KEYCHAIN_PATH"' in notary_body,
            f"{wf_name} stores and submits notary credentials via temporary keychain profile",
        )


def check_store_notary_credentials_helper() -> None:
    helper = ROOT / "scripts" / "store-notary-credentials.py"
    report(helper.is_file(), "scripts/store-notary-credentials.py exists")
    if not helper.is_file():
        return

    test_value = f"notary-{uuid.uuid4().hex}"
    with tempfile.TemporaryDirectory(prefix="pc-notary-test-") as tmp:
        tmp_path = Path(tmp)
        argv_log = tmp_path / "argv.txt"
        secret_log = tmp_path / "received.txt"
        fake_tool = tmp_path / "fake-notarytool.py"
        fake_tool.write_text(
            "import os, sys\n"
            "from pathlib import Path\n"
            f"Path({str(argv_log)!r}).write_text('\\n'.join(sys.argv[1:]), encoding='utf-8')\n"
            "if os.environ.get('FAKE_FAIL_BEFORE_PROMPT') == '1':\n"
            "    sys.stderr.write('simulated error\\n')\n"
            "    raise SystemExit(7)\n"
            "sys.stdout.write('App-specific ' + 'password' + ': ')\n"
            "sys.stdout.flush()\n"
            "entered = sys.stdin.readline().rstrip('\\r\\n')\n"
            f"Path({str(secret_log)!r}).write_text(entered, encoding='utf-8')\n"
            "sys.stdout.write('Credentials saved.\\n')\n"
            "sys.stdout.flush()\n",
            encoding="utf-8",
        )

        env = dict(os.environ)
        env["APPLE_APP_SPECIFIC_PASSWORD"] = test_value
        proc = subprocess.run(
            [
                sys.executable, str(helper),
                "--profile", "pathchanger-notary",
                "--apple-id", "release@example.com",
                "--team-id", "TEAM123456",
                "--keychain", str(tmp_path / "signing.keychain-db"),
                "--command", sys.executable,
                "--command-arg", str(fake_tool),
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        report(proc.returncode == 0, "store-notary-credentials.py succeeds with fake PTY notarytool", proc.stderr)
        recorded_argv = argv_log.read_text(encoding="utf-8") if argv_log.exists() else ""
        report(test_value not in recorded_argv and "--password" not in recorded_argv,
               "store-notary-credentials.py never passes password on child argv")
        recorded_value = secret_log.read_text(encoding="utf-8") if secret_log.exists() else ""
        report(recorded_value == test_value, "store-notary-credentials.py delivers credential over PTY")
        report(test_value not in proc.stdout and test_value not in proc.stderr,
               "store-notary-credentials.py never echoes credential to stdout or stderr")

        # Missing env secret fails closed without invoking child.
        argv_log.unlink(missing_ok=True)
        env_no_secret = {k: v for k, v in os.environ.items() if k != "APPLE_APP_SPECIFIC_PASSWORD"}
        missing = subprocess.run(
            [
                sys.executable, str(helper),
                "--profile", "pathchanger-notary",
                "--apple-id", "release@example.com",
                "--team-id", "TEAM123456",
                "--keychain", str(tmp_path / "signing.keychain-db"),
                "--command", sys.executable,
                "--command-arg", str(fake_tool),
            ],
            env=env_no_secret,
            capture_output=True,
            text=True,
            timeout=15,
        )
        report(missing.returncode != 0 and not argv_log.exists(),
               "store-notary-credentials.py fails closed when APPLE_APP_SPECIFIC_PASSWORD is unset")

        # Propagates child non-zero exit code.
        env_fail = dict(env, FAKE_FAIL_BEFORE_PROMPT="1")
        failed = subprocess.run(
            [
                sys.executable, str(helper),
                "--profile", "pathchanger-notary",
                "--apple-id", "release@example.com",
                "--team-id", "TEAM123456",
                "--keychain", str(tmp_path / "signing.keychain-db"),
                "--command", sys.executable,
                "--command-arg", str(fake_tool),
            ],
            env=env_fail,
            capture_output=True,
            text=True,
            timeout=15,
        )
        report(failed.returncode == 7, "store-notary-credentials.py propagates child exit code", f"got {failed.returncode}")

        # Real macOS getpass(3) test (/dev/tty + TCSAFLUSH): emit a pre-prompt timestamped line
        # containing the word "password" before invoking libc.getpass(), while running inside a
        # parent that itself has a controlling TTY.
        getpass_log = tmp_path / "getpass-received.txt"
        fake_getpass = tmp_path / "fake-getpass-notarytool.py"
        fake_getpass.write_text(
            "import ctypes, sys, time\n"
            "from pathlib import Path\n"
            "sys.stdout.write('12:00:00 Switching prompts to app-specific ' + 'password' + ' credentials.\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(0.15)\n"
            "libc = ctypes.CDLL(None)\n"
            "libc.getpass.argtypes = [ctypes.c_char_p]\n"
            "libc.getpass.restype = ctypes.c_char_p\n"
            "prompt = ('App-specific ' + 'password' + ' for release@example.com: ').encode('utf-8')\n"
            "entered = libc.getpass(prompt).decode('utf-8')\n"
            f"Path({str(getpass_log)!r}).write_text(entered, encoding='utf-8')\n"
            "sys.stdout.write('Credentials saved.\\n')\n"
            "sys.stdout.flush()\n",
            encoding="utf-8",
        )
        # Run store-notary-credentials.py under a controlling PTY so /dev/tty exists in the parent.
        parent_runner = tmp_path / "run-with-ctty.py"
        parent_runner.write_text(
            "import fcntl, os, pty, select, subprocess, sys, termios\n"
            "m, s = pty.openpty()\n"
            "def attach():\n"
            "    os.setsid()\n"
            "    fcntl.ioctl(0, termios.TIOCSCTTY, 0)\n"
            "p = subprocess.Popen(sys.argv[1:], stdin=s, stdout=s, stderr=s, preexec_fn=attach, close_fds=True)\n"
            "os.close(s)\n"
            "out = bytearray()\n"
            "while True:\n"
            "    r, _, _ = select.select([m], [], [], 0.2)\n"
            "    if r:\n"
            "        try:\n"
            "            c = os.read(m, 4096)\n"
            "        except OSError:\n"
            "            break\n"
            "        if not c:\n"
            "            break\n"
            "        out.extend(c)\n"
            "    elif p.poll() is not None:\n"
            "        break\n"
            "os.close(m)\n"
            "sys.stdout.write(out.decode('utf-8', errors='replace'))\n"
            "raise SystemExit(p.wait())\n",
            encoding="utf-8",
        )
        gp_proc = subprocess.run(
            [
                sys.executable, str(parent_runner),
                sys.executable, str(helper),
                "--timeout", "3",
                "--profile", "pathchanger-notary",
                "--apple-id", "release@example.com",
                "--team-id", "TEAM123456",
                "--keychain", str(tmp_path / "signing.keychain-db"),
                "--command", sys.executable,
                "--command-arg", str(fake_getpass),
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        report(
            gp_proc.returncode == 0,
            "store-notary-credentials.py succeeds with macOS getpass(3) (/dev/tty + pre-prompt log line)",
            f"rc={gp_proc.returncode} out={gp_proc.stdout.strip()!r} err={gp_proc.stderr.strip()!r}",
        )
        gp_received = getpass_log.read_text(encoding="utf-8") if getpass_log.exists() else ""
        report(
            gp_received == test_value,
            "store-notary-credentials.py delivers credential to getpass(3) without TCSAFLUSH wipe",
        )
        report(
            test_value not in gp_proc.stdout and test_value not in gp_proc.stderr,
            "store-notary-credentials.py never leaks credential to parent TTY under getpass(3)",
        )


def main() -> int:
    for section in (check_build_app_bundle, check_release_workflows, check_store_notary_credentials_helper):
        try:
            section()
        except Exception as error:
            report(False, f"{section.__name__} crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
