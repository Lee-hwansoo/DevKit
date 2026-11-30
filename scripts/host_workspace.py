"""Own the local identity files written by make setup and make adopt."""

import fcntl
import json
import os
import pwd
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path

try:
    import tomllib
except ImportError:
    tomllib = None

PROJECT_KEY = re.compile(r"^[ \t]*(?:export[ \t]+)?COMPOSE_PROJECT_NAME=")
WORKSPACE_PREFIX = ".devkit-workspace."


def compose_name(file):
    return subprocess.check_output(
        [
            "bash",
            "-c",
            'source config/util_paths.sh; devkit_env_value COMPOSE_PROJECT_NAME "$1"',
            "_",
            str(file),
        ],
        text=True,
    )


def with_compose_name(text, name, stock_only=False):
    lines = text.splitlines(keepends=True)
    found = False
    for index, line in enumerate(lines):
        if PROJECT_KEY.match(line):
            found = True
            if not stock_only or line.rstrip("\r\n") == "COMPOSE_PROJECT_NAME=myproject":
                ending = line[len(line.rstrip("\r\n")) :]
                lines[index] = f"COMPOSE_PROJECT_NAME={name}{ending}"
    if not found and not stock_only:
        if lines and not lines[-1].endswith("\n"):
            lines.append("\n")
        lines.append(f"COMPOSE_PROJECT_NAME={name}\n")
    return "".join(lines)


def read_text(path):
    with path.open(encoding="utf-8", newline="") as source:
        return source.read()


def put_identity(project, name, description):
    body = re.search(r"(?ms)^\[project\][ \t]*\r?\n(.*?)(?=^\[|\Z)", project)
    if body is None:
        raise ValueError("Missing [project] in src/pyproject.toml.")
    original = re.search(r'(?m)^name\s*=\s*["\']([^"\']+)["\']', body[1])
    if original is None:
        raise ValueError("Set [project] name in src/pyproject.toml before adoption.")
    fields = re.sub(r"(?m)^name[ \t]*=[^\r\n]*", f'name = "{name}"', body[1], count=1)
    if description:
        value = json.dumps(description, ensure_ascii=False).replace("\x7f", r"\u007f")
        fields, matches = re.subn(
            r"(?m)^description[ \t]*=[^\r\n]*", lambda _: f"description = {value}", fields, count=1
        )
        if not matches:
            fields = f"description = {value}\n" + fields
    return project[: body.start(1)] + fields + project[body.end(1) :]


def put_lock_identity(lock, name):
    blocks = re.split(r"(?m)(?=^\[\[package\]\][ \t]*\r?$)", lock)
    for index, block in enumerate(blocks):
        if block.startswith("[[package]]") and re.search(
            r'(?m)^source = \{ virtual = "\." \}[ \t]*\r?$', block
        ):
            blocks[index] = re.sub(r'(?m)^name = "[^"]*"', f'name = "{name}"', block, count=1)
    return "".join(blocks)


def publish(updates):
    # Stage on the destination filesystem. Preserve the originals for rollback
    # if a later replacement is refused.
    with ExitStack() as stack:
        staged = {}
        for path, content in updates.items():
            if path.is_symlink() or not path.is_file():
                raise ValueError(f"Expected a regular file at {path}.")
            if read_text(path) == content:
                continue
            if not os.access(path, os.W_OK) or not os.access(path.parent, os.W_OK):
                raise PermissionError(f"{path} or its parent directory is read-only.")
            directory = Path(
                stack.enter_context(
                    tempfile.TemporaryDirectory(prefix=WORKSPACE_PREFIX, dir=path.parent)
                )
            )
            original, candidate = directory / "original", directory / "candidate"
            os.link(path, original)
            candidate.write_bytes(content.encode("utf-8"))
            shutil.copymode(path, candidate)
            staged[path] = original, candidate

        try:
            for path, (_, candidate) in staged.items():
                os.replace(candidate, path)
        except (OSError, KeyboardInterrupt):
            for path in reversed(staged):
                original, candidate = staged[path]
                if not candidate.exists():
                    os.replace(original, path)
            raise


def setup():
    env = Path(".env")
    if not env.is_file():
        defaults = Path(".env.example")
        try:
            username = pwd.getpwuid(os.geteuid()).pw_name
        except (KeyError, OSError):
            username = "user"
        user = re.sub(r"[^a-z0-9_-]", "-", username.lower()).rstrip("-") or "user"
        content = with_compose_name(read_text(defaults), f"myproject-{user}", stock_only=True)
        with tempfile.TemporaryDirectory(prefix=WORKSPACE_PREFIX, dir=".") as directory:
            candidate = Path(directory) / ".env"
            candidate.write_bytes(content.encode("utf-8"))
            candidate.chmod(stat.S_IRUSR | stat.S_IWUSR)
            os.link(candidate, env)
        print(f"  [OK] Created .env (project: {compose_name(env)})")


def adopt(name, description, force):
    # A generated IDE selection can differ after setup.
    status = subprocess.run(["git", "status", "--porcelain"], capture_output=True, text=True)
    if status.returncode and (Path(".git").exists() or "not a git repository" not in status.stderr):
        raise ValueError("Cannot determine Git working tree status.")
    if any(line[3:] != ".devcontainer/devcontainer.json" for line in status.stdout.splitlines()):
        raise ValueError("Working tree is not clean; commit or stash first.")

    local_env = Path(".env")
    defaults = Path(".env.example")
    old = compose_name(local_env) or compose_name(defaults)
    if old and old != name and shutil.which("docker"):
        label = f"label=com.docker.compose.project={old}"
        containers, volumes = (
            subprocess.run(["docker", *args, "--filter", label], capture_output=True, text=True)
            for args in (("ps", "-aq"), ("volume", "ls", "-q"))
        )
        count = len(containers.stdout.splitlines()), len(volumes.stdout.splitlines())
        if any(count):
            warning = f"'{old}' still owns {count[0]} container(s) and {count[1]} volume(s)."
            print(f"  [WARN] {warning}", file=sys.stderr)
            if not force:
                raise ValueError("Run 'make clean-all' first, or re-run with FORCE=1.")

    project = Path("src/pyproject.toml")
    lock = Path("src/uv.lock")
    updates = {project: put_identity(read_text(project), name, description)}
    if lock.is_file():
        updates[lock] = put_lock_identity(read_text(lock), name)
    for path in (defaults, local_env):
        if path == defaults or path.exists() or path.is_symlink():
            updates[path] = with_compose_name(read_text(path), name)

    if tomllib:
        for path in (project, lock):
            if path in updates:
                try:
                    tomllib.loads(updates[path])
                except ValueError as error:
                    raise ValueError(f"Generated {path} is not valid TOML: {error}") from error
    publish(updates)
    print(f"  [OK] Adopted as '{name}'. Review the changes with git diff.")
    print("  [INFO] Run mksync and see docs/GETTING_STARTED.md for the fork checklist.")


def main(command, force):
    name = os.environ.get("ADOPT_NAME", "")
    if command == "adopt":
        if not name:
            print("Usage: make adopt NAME=my-robot [DESC='One line about it']", file=sys.stderr)
            return 2
        if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", name):
            print(f"NAME must match [a-z0-9][a-z0-9_-]* (got: {name!r})", file=sys.stderr)
            return 2
    try:
        with open(f"{WORKSPACE_PREFIX}lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if command == "setup":
                setup()
            else:
                adopt(name, os.environ.get("ADOPT_DESC", ""), force == "yes")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"  [ERROR] {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] not in ("setup", "adopt"):
        sys.exit("Usage: host_workspace.py setup|adopt [yes]")
    sys.exit(main(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else ""))
