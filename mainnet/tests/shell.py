"""Helpers that run the network's Bash tools from the offline tests.

The operator tools are Bash scripts; the tests stay in Python. A script is
either run as a command or sourced, so a test can call one of its functions
and replace others (Docker, HTTP, sleeping) with Bash stubs.
"""
import os
from pathlib import Path
import shutil
import subprocess

NETWORK_DIR = Path(__file__).resolve().parents[1]
SCRIPTS = NETWORK_DIR / "scripts"


def gnu_path(bindir):
    """Put GNU variants of BSD tools first on PATH (for macOS developer runs)."""
    bindir = Path(bindir)
    bindir.mkdir(parents=True, exist_ok=True)
    for name in ("readlink", "realpath", "stat", "df", "tar", "sed", "date", "sha256sum", "timeout"):
        gnu = shutil.which("g" + name)
        if gnu and not (bindir / name).exists():
            (bindir / name).symlink_to(gnu)
    return str(bindir)


def environment(extra=None, bindir=None):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("SNAPSHOT_", "L2RETH_SNAPSHOT_", "DOGEOS_GROUP_"))}
    if bindir is not None:
        env["PATH"] = str(bindir) + os.pathsep + env["PATH"]
    # Run the toolbox tools (jq, curl, sqlite3, ...) directly, as inside the image.
    env["DOGEOS_IN_TOOLBOX"] = "1"
    env.update(extra or {})
    return env


def run_script(name, *args, env=None, cwd=None, stdin=None, timeout=120):
    """Run scripts/<name> with Bash."""
    return subprocess.run(["bash", str(SCRIPTS / name), *map(str, args)], env=env, cwd=cwd,
                          input=stdin, capture_output=True, text=True, timeout=timeout)


def call(name, body, *args, env=None, stdin=None, timeout=120, script_dir=None):
    """Source scripts/<name>, then run the Bash snippet `body` ("$@" = args)."""
    script = Path(script_dir or SCRIPTS) / name
    program = f'source "{script}"\n{body}'
    return subprocess.run(["bash", "-c", program, "bash", *map(str, args)], env=env, input=stdin,
                          capture_output=True, text=True, timeout=timeout)


def write_executable(path, content):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(0o755)
    return path


# A docker stand-in: prints the resolved configuration for `compose config`,
# records stop/down calls (failing them on request) and rejects anything else.
FAKE_DOCKER = """#!/usr/bin/env bash
args=" $* "
if [[ "$args" == *" config "* ]]; then
  cat "$TEST_CONFIG"
elif [[ "$args" == *" stop "* || "$args" == *" down "* ]]; then
  printf '%s\\n' "$*" > "$TEST_STOP"
  exit "${TEST_FAIL_STOP:-0}"
else
  echo "unexpected docker call: $*" >&2
  exit 99
fi
"""
