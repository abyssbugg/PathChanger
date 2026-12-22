#!/usr/bin/env python3
"""Store Apple notarytool credentials into a keychain profile without passing the password on argv.

Reads APPLE_APP_SPECIFIC_PASSWORD from the environment and feeds it to
`xcrun notarytool store-credentials` over a private PTY (echo disabled) so the
credential never appears in process listings (`ps`) or CI logs.
"""

from __future__ import annotations

import argparse
import errno
import os
import pty
import select
import subprocess
import sys
import termios
import time

ENV_VAR = "APPLE_APP_SPECIFIC_PASSWORD"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Store notarytool credentials via PTY without argv secret exposure.")
    parser.add_argument("--profile", required=True, help="Keychain profile name")
    parser.add_argument("--apple-id", required=True, help="Apple ID email")
    parser.add_argument("--team-id", required=True, help="Apple Developer Team ID")
    parser.add_argument("--keychain", required=True, help="Path to unlocked temporary keychain")
    parser.add_argument("--timeout", type=float, default=120.0, help="Seconds to wait before failing closed")
    # Test seam: override the executable and optional leading args (default: xcrun notarytool store-credentials).
    parser.add_argument("--command", default="xcrun", help=argparse.SUPPRESS)
    parser.add_argument("--command-arg", action="append", default=None, help=argparse.SUPPRESS)
    return parser.parse_args(argv)


def _disable_pty_echo(fd: int) -> None:
    attrs = termios.tcgetattr(fd)
    attrs[3] &= ~termios.ECHO
    termios.tcsetattr(fd, termios.TCSANOW, attrs)


def _sanitized_output(text: str, secret: str) -> str:
    return text.replace(secret, "[REDACTED]") if secret else text


def run_store_credentials(args: argparse.Namespace) -> int:
    password = os.environ.get(ENV_VAR, "")
    if not password or "\n" in password or "\r" in password:
        print(f"ERROR: {ENV_VAR} must be set to a single-line non-empty value", file=sys.stderr)
        return 1

    if args.command_arg is not None:
        cmd = [args.command, *args.command_arg]
    else:
        cmd = [args.command, "notarytool", "store-credentials"]
    cmd.extend([
        args.profile,
        "--apple-id", args.apple_id,
        "--team-id", args.team_id,
        "--keychain", args.keychain,
    ])

    child_env = {k: v for k, v in os.environ.items() if k != ENV_VAR}
    master_fd, slave_fd = pty.openpty()
    try:
        _disable_pty_echo(slave_fd)
        proc = subprocess.Popen(
            cmd,
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            env=child_env,
            close_fds=True,
        )
    except Exception:
        os.close(master_fd)
        os.close(slave_fd)
        raise
    os.close(slave_fd)

    deadline = time.monotonic() + args.timeout
    sent_password = False
    collected = ""
    try:
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                proc.kill()
                proc.wait(timeout=5)
                print("ERROR: timed out waiting for notarytool store-credentials", file=sys.stderr)
                return 124
            ready, _, _ = select.select([master_fd], [], [], min(0.5, remaining))
            if ready:
                try:
                    chunk = os.read(master_fd, 4096)
                except OSError as exc:
                    if exc.errno == errno.EIO:
                        chunk = b""
                    else:
                        raise
                if not chunk:
                    break
                text = chunk.decode("utf-8", errors="replace")
                collected += text
                sys.stdout.write(_sanitized_output(text, password))
                sys.stdout.flush()
                if not sent_password and "password" in collected.lower() and ":" in collected:
                    os.write(master_fd, (password + "\n").encode("utf-8"))
                    sent_password = True
            elif proc.poll() is not None:
                break
        return proc.wait(timeout=5)
    finally:
        os.close(master_fd)


def main(argv: list[str] | None = None) -> int:
    return run_store_credentials(parse_args(sys.argv[1:] if argv is None else argv))


if __name__ == "__main__":
    raise SystemExit(main())
