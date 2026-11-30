#!/bin/bash
# =============================================================================
# scripts/verify_repo.sh — every check asserts a CONTRACT a past regression
# actually broke, not the presence of a string. Cheap-first and offline.
# Checks carry a STABLE SLUG ([env-bridge], …) because docs cite them.
# Every grep here is anchored to CODE ('^[^#]*' or an explicit --exclude): an
# unanchored one is satisfied by the comment that explains it.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"

# Strip colour when piped/redirected or NO_COLOR is set. Inlined rather than
# sourced: this script must not depend on the files it is validating.
if { [ -n "${NO_COLOR:-}" ] || [ ! -t 1 ]; } && command -v sed >/dev/null 2>&1; then
    _nocolor=$'s/\033\\[[0-9;]*m//g'   # $'\033': BSD sed has no \x1b
    exec 2> >(sed -E "$_nocolor" >&2)     # log_err writes here; strip it too
    exec > >(sed -E "$_nocolor")
fi

VERIFY_DIR="${SCRIPT_DIR}/verify"
verify_sections=(repository runtime hpc host release tooling regressions)
selected_sections=("${verify_sections[@]}")
case "${1:-}" in
    '') ;;
    -h|--help)
        echo 'Usage: verify_repo.sh [--list | --section <name>]'
        exit 0 ;;
    --list)
        printf '%s\n' "${verify_sections[@]}"
        exit 0 ;;
    --section)
        if [ $# -ne 2 ] || ! printf '%s\n' "${verify_sections[@]}" | grep -qxF -- "$2"; then
            echo 'verify_repo.sh: choose a section from --list.' >&2
            exit 2
        fi
        selected_sections=("$2") ;;
    *) echo "verify_repo.sh: unknown option: $1" >&2; exit 2 ;;
esac

# Hermetic under `make verify`: the Makefile's bare `export` (compose needs it)
# hands every make variable to this script — COMPOSE_PROJECT_NAME made the
# clean-cache probes abort on the developer's running container,
# HOST_WORKSPACE_PATH aimed their path guard at the real tree, IMAGE_TAG beat a
# probe's .env. Drop exactly what make defined (its own settings and every key
# the .env files carry), keep the ambient locale, and the two entry points agree.
if [ -n "${MAKELEVEL:-}" ]; then
    _keep_lang="${LANG-}" _keep_lc="${LC_ALL-}" _keep_tz="${TZ-}"
    # Listed from a CLEAN environment: with the exports present, make reports
    # every `?=` setting as origin "environment" and would list none of them.
    for _mk_var in $(env -i PATH="$PATH" HOME="${HOME:-/}" make -pn help 2>/dev/null \
                     | awk '/^# makefile/ { getline; sub(/[[:space:]]*[:?+]*=.*/, ""); if ($0 ~ /^[A-Za-z_][A-Za-z0-9_]*$/) print }'); do
        unset "$_mk_var" 2>/dev/null || true
    done
    unset MAKEFLAGS MFLAGS MAKELEVEL MAKE_TERMOUT MAKE_TERMERR
    [ -z "$_keep_lang" ] || export LANG="$_keep_lang"; [ -z "$_keep_lc" ] || export LC_ALL="$_keep_lc"; [ -z "$_keep_tz" ] || export TZ="$_keep_tz"
    unset _mk_var _keep_lang _keep_lc _keep_tz
fi

FAILED=0
log_ok()  { echo -e "  \033[0;32m[OK]\033[0m $*"; }
# log_err marks the GROUP it was called in, so no check has to remember a flag
# name: `group` opens one, `ok <line>` closes it and prints only if nothing in
# between failed. Fifty hand-named *_errors flags did this before, and a check
# that set the neighbouring group's flag reported the wrong group green.
log_err() { echo -e "  \033[0;31m[ERROR]\033[0m $*" >&2; FAILED=$((FAILED+1)); GROUP_FAILED=1; }
group()   { GROUP_FAILED=0; }
ok()      { [ "${GROUP_FAILED:-0}" -eq 0 ] && log_ok "$1"; return 0; }
# A skip is not a failure: it says what this host could not check.
log_warn() { echo -e "  \033[0;33m[WARN]\033[0m $*" >&2; }
log_info(){ echo -e "  \033[0;34m[INFO]\033[0m $*"; }

# A PATH for probes that must HIDE a tool: minimal, but still holding the shell
# and the core utilities wherever this host keeps them. Hardcoding /usr/bin:/bin
# broke every such probe on a host that keeps bash in /usr/local/bin.
probe_min_path="$(dirname "$(command -v bash)"):$(dirname "$(command -v sed)"):/usr/bin:/bin"

# upstream_checks — the template's OWN content: README wording, starter examples,
# the doc map. A fork replaces those (GETTING_STARTED's ownership table) and
# must still pass, so they run only where the project still carries the
# template's name, or on request (DEVKIT_UPSTREAM=1; =0 forces them off). Kit
# BEHAVIOUR is checked everywhere.
upstream_checks() {
    case "${DEVKIT_UPSTREAM:-}" in 1) return 0 ;; 0) return 1 ;; esac
    [ "$(sed -n 's/^name = "\(.*\)"/\1/p' src/pyproject.toml 2>/dev/null)" = devkit ]
}

# docker_live — a usable docker daemon on this host. The few probes that need a
# real container run only here (the macOS runner has none) and say so.
docker_live() {
    [ -n "${DOCKER_LIVE:-}" ] || { DOCKER_LIVE=no; command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && DOCKER_LIVE=yes; }
    [ "$DOCKER_LIVE" = yes ]
}

# tomllib is python 3.11+, and 22.04 — the kit's own default base — ships 3.10.
# A check that parses TOML there printed nothing (its stderr goes to /dev/null)
# and the contract read that silence as a finding: "src/uv.lock is stale" on a
# host where nothing was wrong. Gate them the way docker_live gates the
# container-backed ones, and say at the end what this host could not check.
has_tomllib() {
    [ -n "${DEVKIT_HAS_TOMLLIB:-}" ] || {
        DEVKIT_HAS_TOMLLIB=no
        python3 -c 'import tomllib' 2>/dev/null && DEVKIT_HAS_TOMLLIB=yes
    }
    [ "$DEVKIT_HAS_TOMLLIB" = yes ]
}

# ONE directory per run, removed however the run ends. Each group used to
# mktemp and rm its own, so an interrupted suite (Ctrl-C, or a probe failing
# under errexit) left them behind — 45 had accumulated here. An in-process
# list would not do: several probes call probe_dir inside a command
# substitution, whose array assignment dies with the subshell.
# NOT exported: a nested run (a probe that invokes this script) would inherit
# the parent's root and its own EXIT trap would delete the tree the parent is
# still using — which is exactly how a probe workspace vanished mid-run once.
DEVKIT_PROBE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devkit-run.XXXXXX")"
probe_cleanup() {
    # A probe may hold root-owned files (a container writing into a bind
    # mount), so a failure to remove them must not derail the exit.
    rm -rf "$DEVKIT_PROBE_ROOT" 2>/dev/null || true
}
trap probe_cleanup EXIT INT TERM

# probe_dir [name…] — a scratch tree for one check, with symlinks to the named
# top-level directories so a script under test resolves WS_ROOT there and never
# writes into the repo. Every check that needs a workspace of its own builds it
# here, so the cleanup rule lives in one place.
probe_dir() {
    local dir name
    dir="$(mktemp -d "${DEVKIT_PROBE_ROOT}/probe.XXXXXX")"
    for name in "$@"; do ln -s "${ROOT_DIR}/${name}" "${dir}/${name}"; done
    printf '%s' "$dir"
}

# The libraries that are SOURCED only: they define functions and never look at
# argv, so the CLI convention and the bash 3.2 run both skip them. One list.
sourced_only='util_logging.sh util_gpu_detect.sh util_sif_common.sh verify_repo.sh'

# probe_farm <dir> [extra tool…] — a PATH directory holding only the tools named
# (plus the shell basics every script needs), so a probe measures the code and
# not what the host happens to have installed. Three probes hand-rolled this
# loop; the mlint one then read the runner's own clang-format and inverted its
# answer on CI.
probe_farm() {
    local dir="$1" tool path; shift
    mkdir -p "$dir"
    for tool in sh bash sed awk grep find cut tr cat head tail env dirname basename \
                ls sort wc make mkdir mktemp mv rm "$@"; do
        path="$(command -v "$tool" 2>/dev/null || true)"
        [ -n "$path" ] && ln -sf "$path" "${dir}/${tool}"
    done
    printf '%s' "$dir"
}

# make_probe [extra file…] — a tree a `make` can run in: the four directories a
# recipe resolves, the Makefile and .env.example, and the path resolved
# PHYSICALLY. Fourteen checks built this by hand and five of them skipped the
# `pwd -P`, which is why a probe on a host with a symlinked TMPDIR (macOS:
# /var → /private/var) compared its own path against what the recipe recorded
# and disagreed.
make_probe() {
    local dir name
    dir="$(cd "$(probe_dir scripts config docker dependencies)" && pwd -P)"
    cp "${ROOT_DIR}/Makefile" "${ROOT_DIR}/.env.example" "$@" "${dir}/"
    # …under a project name of its own, written where a local name BELONGS: the
    # probe's own .env, which the kit already resolves over .env.example. No
    # second spelling of the rule `make adopt` owns, and it is what a real fork
    # looks like. The copied .env.example carries the REPOSITORY's name, so
    # without this a probe spoke for the developer's project: `make clean` saw
    # their running container and `make adopt` their volumes, both refused —
    # correctly — and `make verify` could not run on a fork with its stack up.
    name="devkit-probe-$(printf '%s' "${dir##*/}" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-')"
    printf 'COMPOSE_PROJECT_NAME=%s\n' "$name" > "${dir}/.env"
    printf '%s' "$dir"
}

# bake_argv <mode> <env> [VAR=value…] — the argv apptainer_bake.sh hands docker,
# captured from a stub. Several groups read a --build-arg out of it.
bake_argv() {
    local mode="$1" env_name="$2" dir; shift 2
    dir="$(mktemp -d "${DEVKIT_PROBE_ROOT}/bake.XXXXXX")"
    printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/argv"\nexit 1\n' "$dir" > "$dir/docker"
    printf '#!/bin/sh\nexit 0\n' > "$dir/apptainer"
    chmod +x "$dir/docker" "$dir/apptainer"
    ( PATH="$dir:$probe_min_path" env "$@" bash scripts/apptainer_bake.sh --mode "$mode" --env "$env_name" ) >/dev/null 2>&1 || true
    cat "$dir/argv" 2>/dev/null; rm -rf "$dir"
}

log_info "Verifying DevKit repository structure, shell syntax, and contracts..."

phony_targets="$(awk '/^\.PHONY:/ { sub(/^\.PHONY:[[:space:]]*/, ""); print }' Makefile)"
for verify_section in "${selected_sections[@]}"; do
    source "$VERIFY_DIR/$verify_section.sh"
done

# =============================================================================
# Result
# =============================================================================
echo ""
# Say what could NOT be checked here. Five groups need a live daemon (the ROS
# repo codename refusal, the entrypoint boot and ownership probes, the real
# build-context probe, the `make term` binary probe); without one the report
# used to be byte-identical to a full run and still read as complete coverage.
has_tomllib || log_warn "No tomllib (python < 3.11, as on Ubuntu 22.04): the uv index names and the adopt description round-trip were skipped."
docker_live || log_warn "No docker daemon: 6 container-backed groups were checked statically only (ROS repo codename, entrypoint boot, first-run ownership, build context, terminal probe, bash 3.2)."
if [ "$FAILED" -gt 0 ]; then
    echo -e "  \033[0;31m[FAIL]\033[0m ${FAILED} verification check(s) failed!" >&2
    exit 1
fi
log_ok "DevKit repository verification complete!"
