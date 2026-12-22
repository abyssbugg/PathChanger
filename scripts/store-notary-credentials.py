#!/usr/bin/env python3
"""Store Apple notarytool credentials into a keychain profile without passing the password on argv.

Reads the app-specific password either from stdin (`--password-stdin`, preferred so
the secret is never present in this helper's process environment) or from
`APPLE_APP_SPECIFIC_PASSWORD` (popped immediately from `os.environ`), and feeds it to
`/usr/bin/xcrun notarytool store-credentials` over a private controlling PTY (new
session via `os.setsid()` + `TIOCSCTTY`, echo disabled) so macOS `getpass(3)` reads
from our PTY rather than any parent `/dev/tty`, and the credential never appears in
process listings (`ps`) or CI logs.
"""

from __future__ import annotations

import argparse
import errno
import fcntl
import os
import pty
import re
import select
# Invokes hardcoded /usr/bin/xcrun with shell=False.
import subprocess  # nosec B404
import sys
import termios
import time
from typing import Callable, TextIO

ENV_VAR = "APPLE_APP_SPECIFIC_PASSWORD"
PROMPT_RE = re.compile(r"password[^:\r\n]*:\s*$", re.IGNORECASE)
MAX_PROMPT_WINDOW = 4096


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Store notarytool credentials via PTY without argv secret exposure.")
    parser.add_argument("--profile", required=True, help="Keychain profile name")
    parser.add_argument("--apple-id", required=True, help="Apple ID email")
    parser.add_argument("--team-id", required=True, help="Apple Developer Team ID")
    parser.add_argument("--keychain", required=True, help="Path to unlocked temporary keychain")
    parser.add_argument("--timeout", type=float, default=120.0, help="Seconds to wait before failing closed")
    parser.add_argument(
        "--password-stdin",
        action="store_true",
        help="Read the single-line app-specific password from stdin instead of the environment",
    )
    return parser.parse_args(argv)


def _disable_pty_echo(fd: int) -> None:
    attrs = termios.tcgetattr(fd)
    attrs[3] &= ~termios.ECHO
    termios.tcsetattr(fd, termios.TCSANOW, attrs)


def _attach_controlling_tty() -> None:
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def _flush_sanitized(pending: str, secret: str, final: bool = False) -> str:
    """Emit output while redacting `secret` even if split across chunk boundaries."""
    sanitized = pending.replace(secret, "[REDACTED]") if secret else pending
    if final or not secret:
        if sanitized:
            sys.stdout.write(sanitized)
            sys.stdout.flush()
        return ""
    keep = max(len(secret) - 1, 0)
    if len(sanitized) > keep:
        emit = sanitized[:-keep] if keep else sanitized
        sys.stdout.write(emit)
        sys.stdout.flush()
        return sanitized[-keep:] if keep else ""
    return sanitized


def _read_password(password_stdin: bool, stdin_stream: TextIO | None) -> str:
    # Always pop the environment secret immediately so it does not linger in this process's env.
    env_secret = os.environ.pop(ENV_VAR, "")
    if password_stdin:
        stream = sys.stdin if stdin_stream is None else stdin_stream
        raw = stream.read()
        if raw.endswith("\r\n"):
            return raw[:-2]
        if raw.endswith("\n"):
            return raw[:-1]
        return raw
    return env_secret


def run_store_credentials(
    args: argparse.Namespace,
    *,
    stdin_stream: TextIO | None = None,
    _popen: Callable[..., subprocess.Popen] | None = None,
) -> int:
    password = _read_password(args.password_stdin, stdin_stream)
    if not password or "\n" in password or "\r" in password:
        source = "stdin (--password-stdin)" if args.password_stdin else ENV_VAR
        print(f"ERROR: {source} must provide a single-line non-empty value", file=sys.stderr)
        return 1

    child_env = {k: v for k, v in os.environ.items() if k != ENV_VAR}
    master_fd, slave_fd = pty.openpty()
    try:
        _disable_pty_echo(slave_fd)
        if _popen is None:
            # Hardcoded /usr/bin/xcrun executable, shell=False.
            proc = subprocess.Popen(  # nosec B603
                [
                    "/usr/bin/xcrun",
                    "notarytool",
                    "store-credentials",
                    args.profile,
                    "--apple-id",
                    args.apple_id,
                    "--team-id",
                    args.team_id,
                    "--keychain",
                    args.keychain,
                ],
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                env=child_env,
                preexec_fn=_attach_controlling_tty,
                close_fds=True,
            )
        else:
            proc = _popen(
                [
                    "/usr/bin/xcrun",
                    "notarytool",
                    "store-credentials",
                    args.profile,
                    "--apple-id",
                    args.apple_id,
                    "--team-id",
                    args.team_id,
                    "--keychain",
                    args.keychain,
                ],
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                env=child_env,
                preexec_fn=_attach_controlling_tty,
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
    out_buffer = ""
    try:
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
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
                out_buffer = _flush_sanitized(out_buffer + text, password, final=False)
                if not sent_password:
                    collected = (collected + text)[-MAX_PROMPT_WINDOW:]
                    if PROMPT_RE.search(collected):
                        os.write(master_fd, (password + "\n").encode("utf-8"))
                        sent_password = True
                        collected = ""
            elif proc.poll() is not None:
                break
        return proc.wait(timeout=5)
    finally:
        _flush_sanitized(out_buffer, password, final=True)
        os.close(master_fd)
        if proc.poll() is None:
            proc.kill()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass


def main(argv: list[str] | None = None) -> int:
    return run_store_credentials(parse_args(sys.argv[1:] if argv is None else argv))


if __name__ == "__main__":
    raise SystemExit(main())
