#!/bin/bash
# Sourced by scripts/verify_repo.sh.
# =============================================================================
# [adopt] `make adopt` hands a fork the identity it owns. It edits tracked files,
#      so it must be surgical: a bare `sed s/^name = /` also renamed the
#      [[tool.uv.index]] entries and left [tool.uv.sources] pointing at indexes
#      that no longer existed.
# =============================================================================
group
# The lock names the project too, and `uv sync --locked` refuses one that names
# another: adopt must rename its virtual entry, or the first production build
# after an adoption dies at the sync.
adopt_lock_probe="$(cd "$(probe_dir)" && pwd -P)"
cp Makefile "$adopt_lock_probe/"; mkdir -p "$adopt_lock_probe/src" "$adopt_lock_probe/.devcontainer"
cp src/pyproject.toml src/uv.lock "$adopt_lock_probe/src/"
for adopt_link in config scripts docker dependencies; do ln -s "${ROOT_DIR}/${adopt_link}" "$adopt_lock_probe/${adopt_link}"; done
cp "${ROOT_DIR}/.env.example" "${ROOT_DIR}/.gitignore" "$adopt_lock_probe/"
sed -i.bak 's/^COMPOSE_PROJECT_NAME=.*/COMPOSE_PROJECT_NAME=devkit-probe-lock/' "$adopt_lock_probe/.env.example"
rm -f "$adopt_lock_probe/.env.example.bak"
printf '{}\n' > "$adopt_lock_probe/.devcontainer/devcontainer.json"
( cd "$adopt_lock_probe" && git init -q . && git add -A \
  && git -c user.email=probe@devkit -c user.name=probe commit -qm probe \
  && printf '{"service":"ros-cpu"}\n' > .devcontainer/devcontainer.json \
  && make adopt NAME=lockprobe DESC=probe ) >/dev/null 2>&1 || true
adopt_lock_name="$(awk '/^\[\[package\]\]$/{n=""} /^name = /{n=$0} /^source = \{ virtual/{print n; exit}' "$adopt_lock_probe/src/uv.lock" 2>/dev/null || true)"
[ "$adopt_lock_name" = 'name = "lockprobe"' ] \
    || log_err "'make adopt' leaves src/uv.lock naming the old project (${adopt_lock_name:-nothing}); 'uv sync --locked' in the production build refuses it."
# A refusal must leave the entire project identity intact.
(
    cd "$adopt_lock_probe"
    git add -A
    git -c user.email=probe@devkit -c user.name=probe commit -qm adopted
    cp .env.example .env
    mkdir -p .docker_cache/bin
    printf '#!/bin/sh\nprintf "%%s\\n" existing-object\n' > .docker_cache/bin/docker
    chmod +x .docker_cache/bin/docker
    if PATH="$PWD/.docker_cache/bin:$PATH" FORCE=0 make adopt NAME=blocked; then
        exit 1
    fi
    git diff --exit-code -- src/pyproject.toml src/uv.lock .env.example &&
        cmp -s .env .env.example
) >/dev/null 2>&1 || log_err "A refused adoption changed some project identity files."
rm -rf "$adopt_lock_probe"
grep -q 'origin NAME' Makefile \
    || log_err "'make adopt' trusts an inherited NAME; the environment carries one (WSL exports NAME=<hostname>)."
# By message, not by code: make turns EVERY recipe failure into exit 2, so an
# exit-code assertion here passed whatever the recipe did.
adopt_usage="$(make adopt 2>&1 || true)"
grep -q 'Usage: make adopt NAME=' <<< "$adopt_usage" \
    || log_err "'make adopt' without NAME does not print its usage line (got: ${adopt_usage%%$'\n'*})."
# Every index [tool.uv.sources] names must exist — this is what a sloppy rename
# breaks, and uv fails only later, at sync time.
# …and the shipped default must already satisfy the rule adopt enforces: a fork
# that never runs adopt still has to `uv sync`.
if has_tomllib; then
uv_index_ok="$(DEVKIT_UPSTREAM_CHECKS="$(upstream_checks && echo 1 || echo 0)" python3 - <<'PYINDEX' 2>/dev/null || true
import os, re, tomllib, pathlib
upstream = os.environ.get('DEVKIT_UPSTREAM_CHECKS') == '1'
d = tomllib.loads(pathlib.Path('src/pyproject.toml').read_text())
uv = d.get('tool', {}).get('uv', {})
index = {i['name'] for i in uv.get('index', [])}
refs = {e['index'] for v in uv.get('sources', {}).values() for e in v if 'index' in e}
name = d.get('project', {}).get('name', '')
if refs - index:
    print(f"[tool.uv.sources] names a missing index: {sorted(refs - index)}")
elif not re.fullmatch(r'[a-z0-9][a-z0-9_-]*', name):
    print(f"[project] name '{name}' fails the rule 'make adopt' enforces")
elif 'build-system' in d:
    print("a [build-system] makes `uv sync` build src/ as a wheel; there is no package there to build")
elif uv.get('package') is not False:
    print("[tool.uv] package is not declared false; whether src/ is installed as a package is left to inference")
elif upstream and (d.get('project', {}).get('optional-dependencies') or uv.get('index') or uv.get('sources')):
    print("the template declares optional-dependencies / uv indexes for real; the torch split is a commented example so no fork pays for a resolution it did not ask for")
elif upstream and not re.search(r'(?m)^# \[project\.optional-dependencies\]', pathlib.Path('src/pyproject.toml').read_text()):
    print("the commented optional-dependencies example is gone; docs/DEPENDENCIES.md still points at it")
else:
    # The example, uncommented the way the docs say, must be one valid TOML
    # document: a second [tool.uv] header in the example once broke the parse.
    text = pathlib.Path('src/pyproject.toml').read_text()
    inside = False; lines = []
    for line in text.splitlines():
        if line.startswith('# --- opt-in example: begin'): inside = True; continue
        if line.startswith('# --- opt-in example: end'):   inside = False; continue
        if inside or line.startswith('# conflicts = '):
            lines.append(line[2:] if line.startswith('# ') else ('' if line == '#' else line))
        else:
            lines.append(line)
    try:
        ex = tomllib.loads("\n".join(lines))
    except tomllib.TOMLDecodeError as e:
        print(f"the opt-in example does not parse once uncommented: {e}"); raise SystemExit
    exuv = ex.get('tool', {}).get('uv', {})
    exidx = {i['name'] for i in exuv.get('index', [])}
    exrefs = {e['index'] for v in exuv.get('sources', {}).values() for e in v if 'index' in e}
    if not ex.get('project', {}).get('optional-dependencies'):
        print("the uncommented example declares no optional-dependencies")
    elif exrefs - exidx or not exuv.get('conflicts'):
        print(f"the uncommented example is inconsistent (indexes {sorted(exrefs - exidx)} missing, conflicts {'present' if exuv.get('conflicts') else 'absent'})")
    else:
        print('ok')
PYINDEX
)"
[ "$uv_index_ok" = "ok" ] \
    || log_err "src/pyproject.toml: ${uv_index_ok}."
fi
grep -q 'name = "torch"' src/uv.lock 2>/dev/null \
    && log_err "src/uv.lock still resolves torch; the lock was not regenerated after the extras became an example."
# The description is user text. Spliced straight into a TOML basic string, a
# quote produced description = "Robot "A"" — and adopt reported success.
adopt_probe="$(make_probe)"
mkdir -p "$adopt_probe/src"

cp "${ROOT_DIR}/src/pyproject.toml" "$adopt_probe/src/"
# .env comes from make_probe: the probe's own identity, not this repository's.
adopt_desc_case() {   # adopt_desc_case <description>
    cp "${ROOT_DIR}/src/pyproject.toml" "$adopt_probe/src/pyproject.toml"
    ( cd "$adopt_probe" && make adopt NAME=robot DESC="$1" ) >/dev/null 2>&1 || true
    has_tomllib || return 0   # the round-trip needs a TOML parser; 3.10 has none
    python3 - "$adopt_probe/src/pyproject.toml" "$1" <<'PYADOPT' 2>/dev/null
import sys, tomllib
want = sys.argv[2]
got = tomllib.load(open(sys.argv[1], "rb"))["project"]["description"]
raise SystemExit(0 if got == want else 1)
PYADOPT
}
for adopt_desc in 'Robot "A"' "It's a robot" 'back\slash' '한글 설명' 'literal $(command) and $USER'; do
    adopt_desc_case "$adopt_desc" \
        || log_err "'make adopt DESC=${adopt_desc}' does not survive a TOML round-trip; the identity file is corrupt."
done
# The committed default follows EVERY adopt, not only the first: matching the
# literal 'myproject' left .env.example naming the previous adoption.
( cd "$adopt_probe" && make adopt NAME=robot2 DESC=second ) >/dev/null 2>&1 || true
adopt_names="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$adopt_probe/.env" "$adopt_probe/.env.example" | sort -u | tr '\n' ' ')"
[ "$adopt_names" = "robot2 " ] \
    || log_err "a second 'make adopt' leaves a stale COMPOSE_PROJECT_NAME behind (.env and .env.example say: ${adopt_names}); the committed default names the previous adoption."
ok "Adoption preserves uv indexes, explicit NAME, and literal descriptions."

# =============================================================================
# [adopt-transaction] Validation and publication failures preserve identity.
# =============================================================================
group
if ! PYTHONDONTWRITEBYTECODE=1 python3 - "$adopt_probe" <<'PYTRANSACTION'
import signal
import sys
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, "scripts")
import host_workspace

root = Path(sys.argv[1])
files = [root / path for path in ("src/pyproject.toml", ".env.example", ".env")]
before = {path: path.read_bytes() for path in files}
updates = {path: "candidate\n" for path in files}
replace = host_workspace.os.replace

def fail_second(source, dest):
    if dest == files[1] and Path(source).name == "candidate":
        raise OSError("simulated second replacement failure")
    replace(source, dest)

def interrupt_second(source, dest):
    replace(source, dest)
    if dest == files[1] and Path(source).name == "candidate":
        signal.raise_signal(signal.SIGINT)

for replace_probe, expected_error in ((fail_second, OSError), (interrupt_second, KeyboardInterrupt)):
    with patch.object(host_workspace.os, "replace", side_effect=replace_probe):
        try:
            host_workspace.publish(updates)
        except expected_error:
            pass
        else:
            raise AssertionError("Expected publication to fail")
    assert {path: path.read_bytes() for path in files} == before
assert not any(path.is_dir() for path in root.glob("**/.devkit-workspace.*"))
PYTRANSACTION
then
    log_err "A publication failure leaves some project identity files changed."
fi
# …and nothing unparsable may be published. Fed a pyproject that is already
# broken, adopt must refuse and leave the file it was given untouched.
# Broken where adopt does NOT rewrite, so the damage survives into the output.
# Only where adopt CAN parse: without tomllib it deliberately skips validation
# (the guard that keeps python 3.10 from reporting "not valid TOML"), so asking
# it to refuse there would be asking for a check it documents as absent.
if has_tomllib; then
    printf '[project]\nname = "x"\ndescription = "d"\nthis line is not toml\n' > "$adopt_probe/src/pyproject.toml"
    adopt_before="$(cat "$adopt_probe/src/pyproject.toml")"
    ( cd "$adopt_probe" && make adopt NAME=robot DESC=fine ) >/dev/null 2>&1 || true
    [ "$(cat "$adopt_probe/src/pyproject.toml")" = "$adopt_before" ] \
        || log_err "adopt published a pyproject.toml that does not parse; a half-written identity file is worse than none."
fi
[ ! -f "$adopt_probe/src/pyproject.toml.tmp" ] \
    || log_err "adopt leaves src/pyproject.toml.tmp behind when it refuses."
rm -rf "$adopt_probe"
ok "Adoption validates staged identity files and rolls back after a write failure."

# =============================================================================
# [style-config] One declared style. Neither ruff nor clang-format reads
#      .editorconfig, so format-on-save wrapped Python at 88 and C++ at 80
#      against the rulers in the same window. Assert the three agree.
# =============================================================================
group
ec_section_value() {   # ec_section_value <section-prefix> <key>
    awk -v sec="$1" -v key="$2" '
        index($0, sec) == 1 { inside = 1; next }
        /^\[/              { inside = 0 }
        inside && $1 == key { print $3; exit }' .editorconfig
}
ec_py="$(ec_section_value '[*.{py' max_line_length)"
ec_cpp="$(ec_section_value '[*.{c,cpp' max_line_length)"
ec_cpp_indent="$(ec_section_value '[*.{c,cpp' indent_size)"
# Anti-vacuous: an empty parse would make every comparison below pass.
{ [ -n "$ec_py" ] && [ -n "$ec_cpp" ] && [ -n "$ec_cpp_indent" ]; } \
    || log_err ".editorconfig parse yielded no widths (py='${ec_py}' cpp='${ec_cpp}' indent='${ec_cpp_indent}')."
# The WIDTHS are the fork's to choose; what must hold is that the two files
# agree, so format-on-save and the linter cannot fight.
ruff_cols="$(grep -oE '^line-length[[:space:]]*=[[:space:]]*[0-9]+' src/pyproject.toml | grep -oE '[0-9]+' || true)"
[ "${ruff_cols:-}" = "$ec_py" ] \
    || log_err "ruff line-length is '${ruff_cols:-unset}' but .editorconfig says ${ec_py} — format-on-save fights the declared style."
clang_cols="$(grep -oE '^ColumnLimit:[[:space:]]*[0-9]+' .clang-format 2>/dev/null | grep -oE '[0-9]+' || true)"
[ "${clang_cols:-}" = "$ec_cpp" ] \
    || log_err ".clang-format ColumnLimit is '${clang_cols:-unset/missing}' but .editorconfig says ${ec_cpp}."
clang_indent="$(grep -oE '^IndentWidth:[[:space:]]*[0-9]+' .clang-format 2>/dev/null | grep -oE '[0-9]+' || true)"
[ "${clang_indent:-}" = "$ec_cpp_indent" ] \
    || log_err ".clang-format IndentWidth is '${clang_indent:-unset/missing}' but .editorconfig says ${ec_cpp_indent}."
# The rulers a developer sees must be exactly those two limits.
for style_col in "$ec_py" "$ec_cpp"; do
    grep -qE "\"editor.rulers\": \[[^]]*\b${style_col}\b" .vscode/settings.json \
        || log_err "editor.rulers does not include ${style_col}, the width .editorconfig declares."
done
ok "Style config agrees across .editorconfig, ruff, clang-format and the editor rulers (py ${ec_py}, c++ ${ec_cpp})."

# =============================================================================
# [dockerfile-policy] Dockerfile package policy (no libboost-all-dev / software-properties-common)
# =============================================================================
if grep -qE '(^|[[:space:]])libboost-all-dev([[:space:]\\]|$)' docker/Dockerfile; then
    log_err "Dockerfile must not install libboost-all-dev; use specific boost components."
elif grep -qE '(^|[[:space:]])software-properties-common([[:space:]\\]|$)' docker/Dockerfile; then
    log_err "Dockerfile must not install software-properties-common."
else
    log_ok "Dockerfile package policy checks passed (no bloated packages)."
fi

# =============================================================================
# [sif-contract] SIF pipeline: build args forwarded, inputs rejected loudly.
# =============================================================================
# Pins real failures: bake dropping CUDA_VERSION, bake swallowing a typo'd flag,
# the CUDA repo helper degrading to a stub.
group
# What a prod bake hands docker, captured from a stub: CUDA_VERSION must ride
# along (a SIF baked on a GPU host once shipped without CUDA), and the flavour
# must select the single parameterised chain (prod-runtime + PROD_ENV).
sif_argv="$(bake_argv prod ros CUDA_VERSION=12.4)"
grep -qxF 'CUDA_VERSION=12.4' <<< "$sif_argv" \
    || log_err "apptainer_bake.sh no longer forwards CUDA_VERSION — baked SIFs would silently ship without CUDA."
grep -qxF 'PROD_ENV=ros' <<< "$sif_argv" && grep -qxF 'prod-runtime' <<< "$sif_argv" \
    || log_err "a prod bake for ENV=ros does not build '--target prod-runtime --build-arg PROD_ENV=ros'."
# The SIF's CUDA footprint follows PROD_FULL_CUDA alone: FULL_CUDA is the dev
# image's knob and make exports it, so it used to shadow the SIF's own answer.
grep -qxF 'FULL_CUDA=false' <<< "$(bake_argv prod dev FULL_CUDA=true PROD_FULL_CUDA=false)" \
    || log_err "a bake lets the dev image's FULL_CUDA override PROD_FULL_CUDA=false."
grep -qxF 'FULL_CUDA=true' <<< "$(bake_argv prod dev FULL_CUDA=false PROD_FULL_CUDA=1)" \
    || log_err "PROD_FULL_CUDA=1 does not reach the bake as FULL_CUDA=true."
grep -qxF 'FULL_CUDA=false' <<< "$(bake_argv prod dev FULL_CUDA=true)" \
    || log_err "with PROD_FULL_CUDA unset a bake inherits FULL_CUDA=true instead of the documented default false."
# The dev snapshot is `COPY .`: what the kit itself generates beside the tree
# (catkin's devel/, the bake's own *.oci.tar) must not ride into the next
# snapshot. Statically, and against a real build context where docker runs.
for ctx_pat in '**/devel/' '**/build/' '**/.docker_cache/' '**/.devkit-workspace.*' '.claude/' '.serena/' '*.oci.tar' '*.oci.tar.sha256' '!dependencies/*.tar.gz'; do
    grep -qxF "$ctx_pat" .dockerignore \
        || log_err ".dockerignore lacks '${ctx_pat}': a dev snapshot would carry (or drop) it."
done
if docker_live; then
    ctx_probe="$(probe_dir)"; mkdir -p "$ctx_probe/devel" "$ctx_probe/dependencies" "$ctx_probe/src"
    cp .dockerignore "$ctx_probe/"; : > "$ctx_probe/devel/setup.bash"; : > "$ctx_probe/old.oci.tar"; : > "$ctx_probe/dependencies/dep.tar.gz"; : > "$ctx_probe/src/main.py"
    # NESTED copies of what the file claims to exclude: docker matches a bare
    # pattern against the context ROOT only, so a fork's src/app/.env and every
    # src/**/.venv and __pycache__ rode into the context and into the snapshot.
    mkdir -p "$ctx_probe/src/app/.venv/lib" "$ctx_probe/src/pkg/__pycache__" "$ctx_probe/src/app/build" \
             "$ctx_probe/src/.docker_cache" "$ctx_probe/.claude" "$ctx_probe/.serena" \
             "$ctx_probe/.devkit-workspace.probe" "$ctx_probe/src/.devkit-workspace.probe"
    : > "$ctx_probe/.devkit-workspace.lock"
    : > "$ctx_probe/.devkit-workspace.probe/original"
    : > "$ctx_probe/src/.devkit-workspace.probe/candidate"
    : > "$ctx_probe/src/app/.env"; : > "$ctx_probe/src/app/.venv/lib/big.so"; : > "$ctx_probe/src/pkg/__pycache__/m.pyc"
    : > "$ctx_probe/src/pkg/n.swp"; : > "$ctx_probe/src/app/build/o.o"
    # A nested build output and per-user agent state (which can hold tokens):
    # `make bake-dev` is `COPY .`, and its artifact is handed to a cluster.
    : > "$ctx_probe/src/.docker_cache/x"; : > "$ctx_probe/.claude/settings.local.json"; : > "$ctx_probe/.serena/state"; : > "$ctx_probe/old.oci.tar.sha256"
    printf 'FROM busybox\nCOPY . /ctx\nCMD find /ctx -type f\n' > "$ctx_probe/Dockerfile"
    ctx_files="$( (docker build -q -t devkit-verify-ctx-$$ "$ctx_probe" >/dev/null 2>&1 && docker run --rm devkit-verify-ctx-$$ 2>/dev/null; docker rmi -f devkit-verify-ctx-$$ >/dev/null 2>&1) | grep -vE '^/ctx/(Dockerfile|\.dockerignore)$' | sort | tr '\n' ' ')"
    [ "$ctx_files" = "/ctx/dependencies/dep.tar.gz /ctx/src/main.py " ] \
        || log_err "a real build context with this .dockerignore holds '${ctx_files}' (expected only dependencies/dep.tar.gz and src/main.py)."
    rm -rf "$ctx_probe"
fi
# A DIRECT script call must read the same two layers make renders: every knob
# below was silently dropped, so a CUDA_VERSION or ROS_SNAPSHOT_DATE set in
# .env produced an artifact without it and the host's own LANG/TZ leaked in.
bake_env_probe="$(cd "$(probe_dir config scripts docker dependencies src)" && pwd -P)"
cp "${ROOT_DIR}/.env.example" "$bake_env_probe/"
printf 'CUDA_VERSION=12.8.0\nROS_SNAPSHOT_DATE=2026-01-01\nIMAGE_TAG=rel1\n' > "$bake_env_probe/.env"
mkdir -p "$bake_env_probe/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/argv"\nexit 1\n' "$bake_env_probe" > "$bake_env_probe/bin/docker"
printf '#!/bin/sh\nexit 0\n' > "$bake_env_probe/bin/apptainer"
chmod +x "$bake_env_probe/bin/docker" "$bake_env_probe/bin/apptainer"
( cd "$bake_env_probe" && env -u CUDA_VERSION -u ROS_SNAPSHOT_DATE -u IMAGE_TAG -u LANG -u TZ \
  PATH="$bake_env_probe/bin:$probe_min_path" WORKSPACE_PATH="$bake_env_probe" \
  bash scripts/apptainer_bake.sh --mode prod --env ros ) >/dev/null 2>&1 || true
bake_env_argv="$(tr '\n' ' ' < "$bake_env_probe/argv" 2>/dev/null || echo '<docker never called>')"
for bake_env_want in CUDA_VERSION=12.8.0 ROS_SNAPSHOT_DATE=2026-01-01 IMAGE_TAG=rel1 LANG=C.UTF-8 TZ=UTC; do
    case " $bake_env_argv " in
        *" $bake_env_want "*) ;;
        *) log_err "a direct apptainer_bake.sh call drops '${bake_env_want}' (argv: ${bake_env_argv})." ;;
    esac
done
rm -rf "$bake_env_probe"
# The two long steps run through sif_run_and_record, which forwards TERM/INT/HUP
# and waits: a signal to the bake alone left apptainer building into a temp file
# the EXIT trap had already deleted, and it reappeared minutes later.
grep -qE '^[^#]*sif_run_and_record "\$RUNTIME" build' scripts/apptainer_bake.sh \
    || log_err "apptainer_bake.sh runs the SIF conversion outside sif_run_and_record; a TERM orphans the build."
# Publication writes a matching checksum and replaces archive-specific identity
# fields while retaining the original build provenance.
publish_probe="$(probe_dir)"
printf 'payload' > "$publish_probe/staged"
printf 'oci_image_id=fixture\nartifact_bytes=1\nartifact_sha256=old\n' > "$publish_probe/build.provenance"
(
    source config/util_paths.sh && devkit_require util_logging.sh && devkit_require util_sif_common.sh
    sif_publish_artifact "$publish_probe/staged" "$publish_probe/artifact.oci.tar" "$publish_probe/build.provenance"
    DEVKIT_VERIFY_SIF_HASH=1 sif_resolve_identity "$publish_probe/artifact.oci.tar"
    [ "$SIF_PROVENANCE_MATCHES" = true ]
) || log_err "Publication left an artifact that cannot be verified with its sidecars."
publish_mode="$(stat -c '%a' "$publish_probe/artifact.oci.tar" 2>/dev/null || stat -f '%Lp' "$publish_probe/artifact.oci.tar")"
[ "$publish_mode" = 644 ] \
    || log_err "The transport archive is not readable by its recipient."
grep -qxF 'PROD_ENV=dev' <<< "$(bake_argv prod dev)" \
    || log_err "a prod bake for ENV=dev does not pass PROD_ENV=dev; the ROS builder base would be used."
# …and every ENV the bake accepts needs its builder base, or `FROM
# builder-base-${PROD_ENV}` fails to resolve inside docker build.
for sif_env in $(sed -n 's/^sif_require_choice --env "\$ENV_NAME" \(.*\) || exit 2$/\1/p' scripts/apptainer_bake.sh); do
    grep -qE "^FROM .* AS builder-base-${sif_env}$" docker/Dockerfile \
        || log_err "docker/Dockerfile has no 'builder-base-${sif_env}' stage; 'make bake-prod ENV=${sif_env}' cannot resolve its FROM."
done
grep -qE '^FROM builder-base-\$\{PROD_ENV\} AS prod-builder$' docker/Dockerfile \
    || log_err "docker/Dockerfile: prod-builder no longer derives its base from PROD_ENV; the flavours would drift into two copies again."
# setup-cuda-repo needs the network and root; the images.yml apt job runs it.
grep -Eq '^[^#]*sources\.list\.d/cuda\.list' scripts/util_apt_helper.sh \
    || log_err "util_apt_helper.sh setup-cuda-repo no longer configures the NVIDIA repository."
# The managed interpreter must sit where ANY uid can traverse: a baked venv
# symlinks into it and Apptainer runs as the invoking user. Under /root (0700)
# PATH fell through to /usr/bin/python3 and the venv's packages vanished.
uv_python_dir="$(grep -oE '^ENV UV_PYTHON_INSTALL_DIR=[^[:space:]]+' docker/Dockerfile | head -1 | cut -d= -f2)"
case "${uv_python_dir:-}" in
    "")       log_err "docker/Dockerfile does not set UV_PYTHON_INSTALL_DIR; uv installs into the calling user's home, which no other uid can read." ;;
    /root/*)  log_err "UV_PYTHON_INSTALL_DIR is under /root (${uv_python_dir}); an Apptainer run as your own uid cannot traverse it." ;;
esac
grep -qE '^[^#]*/root/\.local/share/uv' docker/Dockerfile \
    && log_err "a Dockerfile stage still references /root/.local/share/uv — that path is unreachable for a non-root uid."
# Ownership is taken in the layer that INSTALLS the interpreter. A chown -R in
# a later stage rewrites the whole tree into a second ~90 MB layer (measured
# with docker history). Continuations joined, so one RUN is one line.
# Comment LINES dropped rather than '^[^#]*': the dev-core RUN carries a '#'
# inside a printf, which hid exactly the chown this looks for.
uv_chown_stray="$(sed -e :a -e '/\\$/N; s/\\\n//; ta' docker/Dockerfile | grep -v '^[[:space:]]*#' \
    | grep -nE 'chown[^&]*/opt/uv' | grep -v 'uv python install' || true)"
[ -z "$uv_chown_stray" ] \
    || log_err "docker/Dockerfile chowns /opt/uv outside the layer that installs it, duplicating the interpreter layer: $(cut -d: -f1 <<< "$uv_chown_stray" | tr '\n' ' ')"
# …and the runtime stages must actually copy it from there, or the venv symlink
# in the shipped image points at nothing.
# Only where a venv resolves into it: the pure (dev) venv does; the ROS venv
# shares the system interpreter (mkenv forces --share under /opt/ros, verified
# in the image: install/.venv/bin/python3 -> /usr/bin/python3.10), so copying
# the tree into the ROS runtime shipped 90 MB nothing referenced.
uv_stage_copies() {   # uv_stage_copies <stage> — 0 when the stage COPYs the managed interpreter
    awk -v stage="$1" -v dir="${uv_python_dir:-/dev/null}" '
        $0 ~ "AS " stage        {inside=1}
        inside && /^FROM / && $0 !~ "AS " stage {inside=0}
        inside && /^COPY / && index($0, dir) {found=1}
        END {exit found ? 0 : 1}' docker/Dockerfile
}
uv_stage_copies prod-runtime \
    || log_err "docker/Dockerfile: prod-runtime does not copy ${uv_python_dir:-the managed interpreter}; the pure venv would symlink to a missing interpreter."
# …while the ROS flavour empties it in the builder before that COPY: a ROS venv
# shares the system interpreter (verified in the image), so shipping the tree
# was 90 MB nothing referenced.
awk '/AS prod-builder$/{inside=1} inside && /^FROM / && !/AS prod-builder$/{inside=0}
     inside && /PROD_ENV" = ros/ && /\/opt\/uv\/python/ && /-delete/ {found=1} END {exit found ? 0 : 1}' docker/Dockerfile \
    || log_err "docker/Dockerfile: prod-builder does not empty ${uv_python_dir} for PROD_ENV=ros; the ROS artifact would carry an interpreter its venv never uses."
# The runtime stage must END as a non-root uid: a root artifact is rejected by
# k8s runAsNonRoot, and the stage's last USER wins.
last_user="$(awk '/AS prod-runtime$/{inside=1} inside && /^FROM / && !/AS prod-runtime$/{inside=0}
                  inside && /^USER /{u=$2} END {print u}' docker/Dockerfile)"
case "$last_user" in
    ""|root|0) log_err "docker/Dockerfile: prod-runtime runs as ${last_user:-root} (no USER); k8s runAsNonRoot rejects it." ;;
esac
rc=0; bash scripts/apptainer_bake.sh --bogus-flag >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || log_err "apptainer_bake.sh must reject unknown flags with exit 2, not silently ignore them."
grep -Eq '^[^#]*source "/opt/ros/.*setup\.bash' scripts/check_deps.sh \
    || log_err "check_deps.sh no longer sources the ROS environment — prod ROS 1 builds would fail their binding check."
# Execution-based: a typo'd ENV must die in make's read phase, before any
# recipe — probed on `down`, the target where a wrong profile deletes volumes
# (and detector-exempt, so this probe has no host-detection side effect).
rc=0; env_probe="$(make -n down ENV=__bogus__ 2>&1)" || rc=$?
{ [ "$rc" -ne 0 ] && grep -q "ENV must be" <<< "$env_probe"; } \
    || log_err "Makefile no longer rejects an invalid ENV on teardown — 'make down ENV=ros2' would remove the wrong profile's volumes."
# The CUDA pin's escape hatch: base stage must re-declare ARG STRICT_GPG_CHECK
# or the documented STRICT_GPG_CHECK=false override never reaches setup-cuda-repo.
awk '/^FROM .* AS base$/,/^FROM [^ ]* AS build-core$/' docker/Dockerfile | grep -q '^ARG STRICT_GPG_CHECK' \
    || log_err "Dockerfile base stage lost 'ARG STRICT_GPG_CHECK' — the documented escape hatch cannot reach setup-cuda-repo."
# A multi-word job command must reach the container as separate argv words (a
# "$*" join + bash -c re-parse would re-interpret metacharacters inside them).
# Against a stub runtime that records what it was handed.
argv_probe="$(probe_dir config scripts)"
mkdir -p "$argv_probe/bin"; : > "$argv_probe/a.sif"
printf '#!/bin/sh\ncase "$*" in *"test -x /entrypoint.sh"*) exit 0 ;; *grep*) exit 1 ;; esac\nprintf "%%s\\n" "$@" > "%s/argv"\nexit 0\n' \
    "$argv_probe" > "$argv_probe/bin/apptainer"; chmod +x "$argv_probe/bin/apptainer"
( PATH="$argv_probe/bin:$probe_min_path" WORKSPACE_PATH="$argv_probe" SLURM_RUN_ROOT="$argv_probe/runs" \
  bash scripts/slurm_run.sh "$argv_probe/a.sif" python3 'a b' c ) >/dev/null 2>&1 || true
{ grep -qxF 'a b' "$argv_probe/argv" 2>/dev/null && grep -qxF 'c' "$argv_probe/argv"; } \
    || log_err "slurm_run.sh no longer hands a multi-word command to the runtime word for word (got: $(tr '\n' '|' < "$argv_probe/argv" 2>/dev/null))."
rm -rf "$argv_probe"
# Host/container path confusion: the Makefile exports WORKSPACE_PATH=/workspace
# to EVERY recipe, host-side ones included, so a script that trusts it resolves
# /workspace/scripts/... and dies — invisibly to every flag assertion above.
[ "$(WORKSPACE_PATH=/nonexistent-devkit bash -c 'source config/util_paths.sh; printf %s "$WS_ROOT"')" = "$ROOT_DIR" ] \
    || log_err "config/util_paths.sh trusts WORKSPACE_PATH even when it is not a DevKit tree here — host scripts resolve /workspace/..."
# `apptainer exec` skips the image ENTRYPOINT, so both run paths must route
# through it or the job starts with no ROS/venv (`import rclpy` failed).
# By EXECUTION against a stub runtime: the prefix differs per image, and a
# grep cannot tell whether that distinction survived.
sif_probe="$(probe_dir)"
cat > "${sif_probe}/rt" <<'STUB'
#!/bin/sh
# Stands in for `apptainer exec <sif> …`: the image has an entrypoint, and it
# accepts --env only when DEVKIT_PROBE_DEV=1.
case "$*" in
    *"test -x /entrypoint.sh") exit 0 ;;
    *grep*) [ "${DEVKIT_PROBE_DEV:-0}" = 1 ] && exit 0 || exit 1 ;;
esac
exit 1
STUB
chmod +x "${sif_probe}/rt"
entry_probe() {
    DEVKIT_PROBE_DEV="$1" bash -c "source scripts/util_sif_common.sh
        sif_entry_args '${sif_probe}/rt' img.sif" 2>/dev/null
}
[ "$(entry_probe 1)" = "/entrypoint.sh --env" ] \
    || log_err "sif_entry_args drops the dev entrypoint's --env wrapper; a SIF command loses the ROS environment."
[ "$(entry_probe 0)" = "/entrypoint.sh" ] \
    || log_err "sif_entry_args passes --env to a production entrypoint that does not accept it."
rm -rf "$sif_probe"
for sif_runner in scripts/apptainer_run.sh scripts/slurm_run.sh; do
    grep -qE '^[^#]*sif_entry_args' "$sif_runner" \
        || log_err "${sif_runner} no longer routes the command through /entrypoint.sh; a SIF run loses the ROS environment."
done
# One runtime resolution for bake, run and the job script: the copies drifted
# and run/slurm died with a bare "singularity: command not found".
for sif_caller in scripts/apptainer_bake.sh scripts/apptainer_run.sh scripts/slurm_run.sh; do
    grep -qE '^[^#]*sif_runtime' "$sif_caller" \
        || log_err "${sif_caller} resolves the apptainer/singularity binary itself instead of via sif_runtime."
done
# Same rule for the architecture tag: bake writes it into the filename and run
# probes for it, so a second uname translation would make run miss the artifact
# bake just produced. Asserted by EXECUTION against both spellings.
for sif_arch_probe in x86_64:amd64 aarch64:arm64 arm64:arm64; do
    [ "$(TARGETARCH="${sif_arch_probe%%:*}" bash -c 'source scripts/util_sif_common.sh; sif_arch')" \
      = "${sif_arch_probe##*:}" ] \
        || log_err "sif_arch does not normalise ${sif_arch_probe%%:*} to ${sif_arch_probe##*:}."
done
for sif_arch_caller in scripts/apptainer_bake.sh scripts/apptainer_run.sh; do
    grep -qE '^[^#]*sif_arch' "$sif_arch_caller" \
        || log_err "${sif_arch_caller} spells the architecture tag itself instead of using sif_arch; bake and run would disagree."
done
# slurm submits the PRODUCTION artifact (there is no bake --mode slurm): with
# no SIF_FILE, the default probe must find <project>-<env>-prod-<arch>.sif.
# Physical path: apptainer_run.sh canonicalises the artifact with `pwd`, and on
# macOS $TMPDIR is /var/… -> /private/var/…, so an unresolved probe path never
# matched what sbatch was handed.
slurm_art="$(cd "$(probe_dir config scripts)" && pwd -P)"
mkdir -p "$slurm_art/bin"; : > "$slurm_art/probe-dev-prod-amd64.sif"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/argv"\n' "$slurm_art" > "$slurm_art/bin/sbatch"; chmod +x "$slurm_art/bin/sbatch"
( PATH="$slurm_art/bin:$probe_min_path" WORKSPACE_PATH="$slurm_art" COMPOSE_PROJECT_NAME=probe TARGETARCH=amd64 \
  env -u SIF_FILE bash scripts/apptainer_run.sh --mode slurm --env dev 'true' ) >/dev/null 2>&1 || true
grep -qxF "$slurm_art/probe-dev-prod-amd64.sif" "$slurm_art/argv" 2>/dev/null \
    || log_err "SIF_MODE=slurm does not resolve the default artifact to the prod SIF (sbatch got: $(tr '\n' ' ' < "$slurm_art/argv" 2>/dev/null))."
rm -rf "$slurm_art"
# RUN_ARGS must survive make without a second round of shell parsing: the
# documented RUN_ARGS='python3 -c "print(1)"' produced an unbalanced-quote
# syntax error when it was passed as an argument instead of via the environment.
bash -n <<< "$(make -n run-sif RUN_ARGS='python3 -c "print(1)"' 2>/dev/null)" 2>/dev/null \
    || log_err "'make run-sif RUN_ARGS=...' emits invalid shell when RUN_ARGS contains quotes (pass it through the environment)."
sif_root_probe="$(SIF_FILE=/nonexistent.sif WORKSPACE_PATH=/nonexistent-devkit \
    bash scripts/apptainer_run.sh --mode prod --env ros 2>&1 || true)"
grep -q 'SIF artifact not found' <<< "$sif_root_probe" \
    || log_err "apptainer_run.sh cannot resolve the repository root when WORKSPACE_PATH points at the container: ${sif_root_probe%%$'\n'*}"
ok "SIF pipeline contract: build args forwarded, bad inputs rejected, CUDA repo wired."

# =============================================================================
# [security-defaults] Fail-closed GPG, unprivileged containers, TLS snapshot.
# =============================================================================
group
grep -Eq '^[^#]*STRICT_GPG_CHECK: \$\{STRICT_GPG_CHECK:-true\}' compose.yaml \
    || log_err "STRICT_GPG_CHECK compose default regressed to fail-open."
grep -Eq '^[^#]*privileged: \$\{PRIVILEGED:-false\}' compose.yaml \
    || log_err "PRIVILEGED compose default regressed to true (container escape is trivial when privileged)."
# Universal, not existential: ANY http:// snapshot mirror line is a regression
# (a single reverted sed line still passed the old at-least-one-https check).
grep -Eq '^[^#]*http://snapshot\.ubuntu\.com' scripts/util_apt_helper.sh \
    && log_err "A snapshot mirror regressed to http:// (Check-Valid-Until is off — TLS is the only anti-rollback control)."
grep -Eq '^[^#]*NVIDIA_GPG_FINGERPRINT="[A-F0-9]{40}"' scripts/util_apt_helper.sh \
    || log_err "NVIDIA CUDA key fingerprint pin removed (TOFU regression)."
# Every stage that SHIPS must undo init-apt's cache retention: keep-cache only
# serves BuildKit cache mounts, and left in place a runtime `apt install` in the
# deployed image hoards .debs forever. One verb, asserted per stage.
grep -q '^    restore-docker-clean)' scripts/util_apt_helper.sh \
    || log_err "util_apt_helper.sh no longer offers restore-docker-clean; the shipped stages have nothing to call."
# …and must drop the bootstrap tools `base` installed (init-apt: curl, gnupg,
# lsb-release) — through purge-bootstrap, which spares what an installed
# package still depends on. A bare `purge -y curl … lsb-release` took
# ros-*-libcurl-vendor and python3-rospkg with it; the ROS runtime once purged
# 'gnupg2', a name never installed, and the dev runtime purged nothing.
awk '/AS prod-runtime$/{inside=1} inside && /^FROM / && !/AS prod-runtime$/{inside=0}
     inside && /purge-bootstrap/{found=1} END {exit found ? 0 : 1}' docker/Dockerfile \
    || log_err "docker/Dockerfile: prod-runtime does not call 'util_apt_helper.sh purge-bootstrap'; curl and gnupg would ship."
grep -qE '^[^#]*apt-get purge[^#]*(curl|gnupg|lsb-release)' docker/Dockerfile \
    && log_err "docker/Dockerfile purges the bootstrap tools by name; purge-bootstrap must decide, or a dependent package goes with them."
# The decision itself, against stubs: curl has an installed dependent, the
# rest do not — so apt-get must be asked for gnupg/dirmngr/lsb-release only.
purge_probe="$(probe_dir)"
printf '#!/bin/sh\necho ii\n' > "$purge_probe/dpkg-query"
printf '#!/bin/sh\nfor a; do :; done\nprintf "%%s\\nReverse Depends:\\n" "$a"\n[ "$a" != curl ] || echo "  ros-humble-libcurl-vendor"\n' > "$purge_probe/apt-cache"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/argv"\n' "$purge_probe" > "$purge_probe/apt-get"
chmod +x "$purge_probe/dpkg-query" "$purge_probe/apt-cache" "$purge_probe/apt-get"
# …and what the runtime manifest requested by name (`gnupg # runtime` here —
# an app's own call to it is a dependency apt cannot see) is kept even with no
# reverse dependency. The ROS distro selects apt_ros.txt as it does for install.
mkdir -p "$purge_probe/deps"
printf 'gnupg # runtime\nlsb-release # dev\n' > "$purge_probe/deps/apt.txt"
printf 'dirmngr=1.0 # runtime ros2\n' > "$purge_probe/deps/apt_ros.txt"
( PATH="$purge_probe:$probe_min_path" DEVKIT_DEPS_DIR="$purge_probe/deps" \
  bash scripts/util_apt_helper.sh purge-bootstrap humble ) >/dev/null 2>&1 || true
purge_argv="$(tr '\n' ' ' < "$purge_probe/argv" 2>/dev/null || echo '<apt-get never called>')"
for purge_keep in curl gnupg dirmngr; do
    case " $purge_argv " in
        *" $purge_keep "*) log_err "purge-bootstrap purges '${purge_keep}' although an installed package depends on it or the runtime manifest requested it (argv: ${purge_argv})." ;;
    esac
done
case " $purge_argv " in
    *" lsb-release "*) ;;
    *) log_err "purge-bootstrap keeps 'lsb-release' although nothing depends on it and only '# dev' asked for it (argv: ${purge_argv})." ;;
esac
awk '/AS prod-runtime$/{inside=1} inside && /^FROM / && !/AS prod-runtime$/{inside=0}
     inside && /purge-bootstrap \$\{ROS_DISTRO\}/{found=1} END {exit found ? 0 : 1}' docker/Dockerfile \
    || log_err "docker/Dockerfile: the ROS prod-runtime does not pass ROS_DISTRO to purge-bootstrap; a '# runtime' entry in apt_ros.txt would not be spared."
rm -rf "$purge_probe"
# `make term` must probe with a binary the image actually ships: xset lives in
# x11-xserver-utils (not installed) and made the target report "no display" on a
# working X11 host. xdpyinfo comes from x11-utils, which the image does install.
grep -q 'xset q' Makefile \
    && log_err "'make term' probes X11 with xset, absent from the image (x11-xserver-utils); use xdpyinfo."
# …and it must open the window as the container user with the flag terminator
# has. It ran as root with `-u <config>` — -u is --no-dbus, the path became a
# positional argument and terminator exited before drawing; `docker exec -d`
# reports 0 for a detached process, so nothing ever said so.
term_dry_run="$(make -n term 2>/dev/null || true)"
term_recipe="$(grep -E 'docker exec -d' <<< "$term_dry_run" || true)"
[ -n "$term_recipe" ] && ! grep -qvE 'USER_FLAG' <<< "$term_recipe" \
    || log_err "'make term' launches a terminal without the EXEC_USER_FLAG the other attach targets use; every pane would be a root shell."
grep -qE 'terminator -g ' <<< "$term_recipe" && ! grep -qE 'terminator -u' <<< "$term_recipe" \
    || log_err "'make term' passes the terminator layout with a flag other than -g (-u is --no-dbus; a positional path aborts the launch)."
# terminator and its font are OPT-IN: offered in dependencies/apt.txt as a
# commented '# gui' line, absent from the Dockerfile, nothing fetched from
# GitHub into every image — and `make term` must probe for the binary and say
# how to opt in, since a detached exec cannot report a missing program.
grep -v '^[[:space:]]*#' docker/Dockerfile | grep -qE '(^|[[:space:]])terminator([[:space:]\\]|$)' \
    && log_err "docker/Dockerfile installs terminator into every dev image; it is opt-in through dependencies/apt.txt."
# Upstream only: DEPENDENCIES.md tells a fork to uncomment this very line.
! upstream_checks || grep -qE '^#? ?terminator # gui' dependencies/apt.txt \
    || log_err "dependencies/apt.txt no longer offers the 'terminator # gui' line; there is no way left to opt in."
grep -qE '^[^#]*curl [^#]*github\.com' docker/Dockerfile \
    && log_err "docker/Dockerfile downloads from GitHub into the image (the D2Coding font once did); fonts are opt-in via dependencies/."
# The probe must run INSIDE a shell: `command` is a builtin, and `docker exec
# <c> command -v x` exec'd it as a program — "not found" (127) in every image,
# so `make term` refused even with terminator installed. The exact probe the
# recipe uses is lifted from the dry run and executed in a real minimal
# container where one is available.
term_probe="$(sed -n "s/.*docker exec \$CONTAINER \(sh -c '[^']*' _\) \"\$TERM_BIN\".*/\1/p" <<< "$term_dry_run")"
[ -n "$term_probe" ] && grep -q 'dependencies/apt.txt' <<< "$term_dry_run" \
    || log_err "'make term' does not probe for the terminal binary through 'sh -c' and point at dependencies/apt.txt (found: '${term_probe:-no sh -c probe}')."
if [ -n "$term_probe" ] && docker_live; then
    eval "docker run --rm ubuntu:22.04 $term_probe bash" >/dev/null 2>&1 \
        || log_err "the 'make term' binary probe reports an installed program (bash) as missing in a real container."
    eval "docker run --rm ubuntu:22.04 $term_probe devkit-no-such-binary" >/dev/null 2>&1 \
        && log_err "the 'make term' binary probe reports a missing program as installed in a real container."
fi
grep -qE '(^|[[:space:]])x11-utils([[:space:]\\]|$)' docker/Dockerfile \
    || log_err "x11-utils dropped from the image; 'make term' has no way left to probe the display."
grep -Eq '^[^#]*for E in.*"local:' Makefile \
    && log_err "xhost 'local:' grant reintroduced — it admits EVERY local user, not just root."
# make setup writes the username into COMPOSE_PROJECT_NAME: without the tr
# sanitize, LDAP/AD names (John.Doe, LAB\user) break every compose invocation.
# The account name reaches COMPOSE_PROJECT_NAME, and compose accepts only
# [a-z0-9_-]: an LDAP/AD login (John.Doe, LAB\user) broke every invocation.
# Run setup as such an account rather than pinning the sed/tr expression.
sec_user="$(make_probe)"; mkdir -p "$sec_user/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "LAB\\John.Doe"\n' > "$sec_user/bin/whoami"; chmod +x "$sec_user/bin/whoami"
rm -f "$sec_user/.env"
( cd "$sec_user" && PATH="$sec_user/bin:$probe_min_path" make setup ) >/dev/null 2>&1 || true
sec_user_name="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$sec_user/.env" 2>/dev/null | tail -n 1)"
case "$sec_user_name" in
    myproject-*[!a-z0-9_-]*|'') log_err "'make setup' wrote COMPOSE_PROJECT_NAME='${sec_user_name:-nothing}' for the account 'LAB\John.Doe'; compose accepts only [a-z0-9_-]." ;;
esac
rm -rf "$sec_user"
# No script may fall back to sourcing a world-writable path: two did, with a
# /tmp/util_paths.sh that no image ever holds.
tmp_source="$(grep -nE '^[^#]*source +"?/tmp/' scripts/*.sh config/*.sh docker/*.sh 2>/dev/null | grep -v verify_repo.sh || true)"
[ -z "$tmp_source" ] \
    || log_err "a script sources a file under /tmp (world-writable, and absent from every image): $(cut -d: -f1,2 <<< "$tmp_source" | tr '\n' ' ')"
# mclean with no WS_ROOT (util_paths sourced '|| true' and failed) must stop
# before its first find/rm: a plain ${WS_ROOT} once turned it into rm -rf /build.
mclean_root="$(probe_dir)"
printf '#!/bin/sh\necho "$0 $*" >> "%s/calls"\n' "$mclean_root" > "$mclean_root/rm"
cp "$mclean_root/rm" "$mclean_root/find"; chmod +x "$mclean_root/rm" "$mclean_root/find"
mclean_root_rc=0
mclean_root_out="$(PATH="$mclean_root:$probe_min_path" bash --norc -c "WORKSPACE_PATH='${ROOT_DIR}' source config/util_aliases.sh >/dev/null 2>&1; unset WS_ROOT; mclean" 2>&1)" || mclean_root_rc=$?
{ [ "$mclean_root_rc" -ne 0 ] && grep -q 'WS_ROOT' <<< "$mclean_root_out" && [ ! -s "$mclean_root/calls" ]; } \
    || log_err "mclean with an empty WS_ROOT ran on (rc ${mclean_root_rc}, calls: $(tr '\n' ';' < "$mclean_root/calls" 2>/dev/null)); it would delete /build and /install."
rm -rf "$mclean_root"
# Empty-array "${arr[@]}" is fatal under set -u on bash < 4.4 — the RHEL 7/8
# bash SLURM nodes run. Guarded form is ${arr[@]+"${arr[@]}"}.
grep -nE '"\$\{(GPU_FLAGS|BIND_OPTS|SBATCH_OPTS)\[@\]\}"' scripts/slurm_run.sh scripts/apptainer_run.sh \
    | grep -qFv '[@]+' \
    && log_err "Unguarded empty-array expansion in the SLURM path — fatal under set -u on bash<4.4."
# Functional probe: --makefile emit must stay one 'KEY := value' line per key
# even when a host value carries a newline (else detected-env.mk is injectable).
nl_bad="$(WORKSPACE_PATH=$'x\ninjected' bash scripts/check_env.sh --makefile 2>/dev/null | grep -cvE '^[A-Z0-9_]+ := ' || true)"
[ "${nl_bad:-1}" -eq 0 ] \
    || log_err "check_env.sh --makefile emitted a non 'KEY := value' line — newline in a host value injects make code into the cache."
# Execution, not grep: the pin only protects a build if a mismatch actually
# aborts, and the documented STRICT_GPG_CHECK=false escape hatch must still let
# it through. Probed with the distro keyring, so this stays offline and instant.
gpg_probe_key=/usr/share/keyrings/ubuntu-archive-keyring.gpg
if [ -f "$gpg_probe_key" ] && command -v gpg >/dev/null 2>&1; then
    gpg_probe() { STRICT_GPG_CHECK="$1" bash -c 'source scripts/util_apt_helper.sh >/dev/null 2>&1
        verify_key_fingerprint "'"$gpg_probe_key"'" 0000000000000000000000000000000000000000 probe hint' 2>&1; }
    # Capture, then inspect: under `set -o pipefail` the (correct) non-zero exit
    # of a mismatch would fail `| grep` and read as a missing message.
    gpg_strict_rc=0; gpg_strict_out="$(gpg_probe "")" || gpg_strict_rc=$?
    if [ "$gpg_strict_rc" -eq 0 ]; then
        log_err "a GPG fingerprint mismatch does NOT abort by default — the pin is decorative."
    elif ! grep -q FATAL <<< "$gpg_strict_out"; then
        log_err "a GPG fingerprint mismatch aborts without saying so (no FATAL line to diagnose)."
    fi
    gpg_probe false >/dev/null 2>&1 \
        || log_err "STRICT_GPG_CHECK=false no longer continues past a mismatch (documented escape hatch broken)."
fi
ok "Security defaults: fail-closed GPG pins, unprivileged containers, TLS snapshot, scoped xhost, guarded rm/arrays."

# =============================================================================
# [cli-convention] Every executed script answers --help with 0 and refuses an
#      unknown flag. `check_deps --help` once died with "Target directory
#      '--help' does not exist"; check_env.sh took a typo'd mode as its
#      default and cached a detected-env.mk make cannot parse.
# =============================================================================
group
cli_count=0
# Derived from the directory, not a hand-kept list: a new script that skips the
# convention has to be exempted here on purpose. Exempt are the sourced-only
# libraries (they define functions and never look at argv) and this script,
# which is checked below with a recursion guard.
for cli_path in scripts/*.sh; do
    case " $sourced_only " in *" ${cli_path##*/} "*) continue ;; esac
    cli_count=$((cli_count + 1))
    bash "$cli_path" --help >/dev/null 2>&1 \
        || log_err "${cli_path} does not answer --help with exit 0."
    # …and again with the CONTAINER path exported, because that is how `make`
    # runs every host-side script (WORKSPACE_PATH=/workspace is exported to all
    # recipes). A script that anchors itself on it instead of asking
    # config/util_paths.sh dies here with 127 or 1 — as two of them did.
    WORKSPACE_PATH=/nonexistent-devkit bash "$cli_path" --help >/dev/null 2>&1 \
        || log_err "${cli_path} --help fails when WORKSPACE_PATH points at the container; resolve the root through config/util_paths.sh."
    rc=0; bash "$cli_path" --devkit-bogus-flag >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] \
        || log_err "${cli_path} accepts an unknown flag silently — a typo would run the wrong mode."
done
# This script too, but only one level deep: DEVKIT_VERIFY_NESTED stops the child
# from spawning its own copy. Without the guard a regression in the flag check
# below would fork the whole suite recursively.
if [ -z "${DEVKIT_VERIFY_NESTED:-}" ]; then
    cli_count=$((cli_count + 1))
    rc=0; DEVKIT_VERIFY_NESTED=1 bash scripts/verify_repo.sh --devkit-bogus-flag >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] \
        || log_err "scripts/verify_repo.sh accepts an unknown flag silently — 'verify_repo.sh --fix' would report success for a request it ignored."
    bash scripts/verify_repo.sh --help >/dev/null 2>&1 \
        || log_err "scripts/verify_repo.sh does not answer --help with exit 0."
fi
# setup_gpu.sh is SOURCED by the `gpu` helper, so a rejected mode must leave the
# caller's shell untouched — validation has to precede the variable reset.
gpu_typo="$(bash --norc -c "WORKSPACE_PATH='${ROOT_DIR}' source config/util_aliases.sh >/dev/null 2>&1
    export LIBGL_ALWAYS_SOFTWARE=probe
    gpu devkit-bogus-mode >/dev/null 2>&1; printf '%s %s' \"\$?\" \"\${LIBGL_ALWAYS_SOFTWARE:-unset}\"" 2>/dev/null || true)"
[ "$gpu_typo" = "2 probe" ] \
    || log_err "'gpu <typo>' must exit 2 without resetting the shell's GPU variables (got: ${gpu_typo})."
ok "CLI convention holds (${cli_count} scripts: --help exits 0, unknown flags rejected)."
