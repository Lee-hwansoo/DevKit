#!/bin/bash
# Sourced by scripts/verify_repo.sh.
# =============================================================================
# [reproducibility] The pinning mechanism must be wired. What a given build
#      still has to pin itself is listed in docs/DEVELOPMENT.md.
# =============================================================================
group
# The APT snapshot switch, by execution — every branch below returns before it
# writes under /etc: a malformed date is refused (2), an unreachable
# snapshot.ubuntu.com fails CLOSED (1) unless APT_SNAPSHOT_FALLBACK opts into
# the rolling mirrors, and 'latest' is a no-op.
snap_probe="$(probe_dir)"
printf '#!/bin/sh\nexit 6\n' > "$snap_probe/curl"; chmod +x "$snap_probe/curl"
snap_rc() { local rc=0; ( PATH="$snap_probe:$probe_min_path" env "$@" bash scripts/util_apt_helper.sh configure-snapshot "${SNAP_DATE}" ) >/dev/null 2>&1 || rc=$?; printf '%s' "$rc"; }
[ "$(SNAP_DATE=2026-01-01 snap_rc)" = 2 ] \
    || log_err "configure-snapshot accepts a date that is not YYYYMMDDTHHMMSSZ; apt would be pointed at a mirror path that does not exist."
[ "$(SNAP_DATE=20260101T000000Z snap_rc)" = 1 ] \
    || log_err "configure-snapshot proceeds while snapshot.ubuntu.com is unreachable; the build would silently fall back to rolling mirrors."
[ "$(SNAP_DATE=20260101T000000Z snap_rc APT_SNAPSHOT_FALLBACK=1 DEVKIT_APT_STATE_DIR="$snap_probe/state")" = 0 ] \
    || log_err "APT_SNAPSHOT_FALLBACK=1 no longer lets a build past an unreachable snapshot server."
[ "$(SNAP_DATE=latest snap_rc)" = 0 ] \
    || log_err "configure-snapshot latest is not a no-op."
# The opt-out is not the default anywhere the build arg is declared or passed…
grep -qxF 'ARG APT_SNAPSHOT_FALLBACK=false' docker/Dockerfile \
    || log_err "the Dockerfile defaults APT_SNAPSHOT_FALLBACK on; a pinned build whose snapshot server is down would silently use rolling mirrors."
grep -qE '^\s+APT_SNAPSHOT_FALLBACK: \$\{APT_SNAPSHOT_FALLBACK:-false\}' compose.yaml \
    || log_err "compose does not pass APT_SNAPSHOT_FALLBACK (default false) as a build arg; the .env knob would be dead for 'make build'."
# …and a fallback that WAS taken is written into the artifact: the helper leaves
# a marker and the release manifest reports apt_snapshot_applied=false.
[ "$(cat "$snap_probe/state/apt-snapshot-fallback" 2>/dev/null)" = 20260101T000000Z ] \
    || log_err "a snapshot fallback leaves no marker behind; the manifest could not tell a pinned build from a fallen-back one."
snap_manifest() { local name="$1"; shift; ( cd "$snap_probe" && env "$@" APT_SNAPSHOT_DATE=20260101T000000Z WS_ROOT="$snap_probe" \
    bash "${ROOT_DIR}/scripts/util_release_metadata.sh" "$snap_probe/$name.json" >/dev/null 2>&1; cat "$snap_probe/$name.json" 2>/dev/null ) ; }
grep -q '"apt_snapshot_applied":false' <<< "$(snap_manifest fallen DEVKIT_APT_STATE_DIR="$snap_probe/state")" \
    || log_err "the release manifest does not report apt_snapshot_applied=false after a fallback."
grep -q '"apt_snapshot_applied":true' <<< "$(snap_manifest pinned DEVKIT_APT_STATE_DIR="$snap_probe/nostate")" \
    || log_err "the release manifest does not report apt_snapshot_applied=true for a pinned build that held."
rm -rf "$snap_probe"
# The timestamp reaches the image build as a build arg (the manifest's build_date).
grep -qxF 'SOURCE_DATE_EPOCH=1700000000' <<< "$(bake_argv prod dev SOURCE_DATE_EPOCH=1700000000)" \
    || log_err "a bake does not forward SOURCE_DATE_EPOCH to docker build; the release manifest's build_date would float."
# The .repos pin, by EXECUTION on a real branch ref: warn by default (a branch
# is a legitimate choice mid-development) but REFUSE under DEVKIT_REQUIRE_PINNED,
# which prod bakes set — a release must not be built from a branch that moved.
# A probe tree, not the real dependencies/: WS_ROOT honours WORKSPACE_PATH when
# it holds config/util_paths.sh, so the committed .repos file is never touched.
pin_probe="$(probe_dir)"
mkdir -p "$pin_probe/dependencies"; ln -s "${ROOT_DIR}/config" "$pin_probe/config"
printf 'repositories:\n  loose:\n    type: git\n    url: https://example.invalid/x.git\n    version: main\n' \
    > "$pin_probe/dependencies/dependencies.repos"
pin_out="$(DEVKIT_DRY_RUN=1 WORKSPACE_PATH="$pin_probe" bash scripts/setup_sync_deps.sh 2>&1 || true)"
grep -qi 'unpinned' <<< "$pin_out" \
    || log_err "sync_deps does not lint .repos for unpinned branch refs; a release could float."
# Match the REFUSAL, not just a non-zero exit: this script also exits non-zero
# when vcstool is absent, which would satisfy an exit-code-only assertion.
pin_strict="$(DEVKIT_DRY_RUN=1 DEVKIT_REQUIRE_PINNED=1 WORKSPACE_PATH="$pin_probe" \
    bash scripts/setup_sync_deps.sh 2>&1 || true)"
grep -qi 'DEVKIT_REQUIRE_PINNED' <<< "$pin_strict" \
    || log_err "DEVKIT_REQUIRE_PINNED=1 accepts a branch ref; prod bakes would ship a floating dependency."
grep -qi 'DEVKIT_REQUIRE_PINNED' <<< "$pin_out" \
    && log_err "sync_deps refuses an unpinned ref without DEVKIT_REQUIRE_PINNED; a branch is a legitimate choice mid-development."

# Shape must not decide whether a pin is enforced. Flow style and a deeper
# indent are ordinary YAML; a lint that cannot read them used to let
# `version: main` through the release gate while only printing a warning.
pin_hash="0123456789abcdef0123456789abcdef01234567"
pin_case() {   # pin_case <label> <expect-blocked yes|no> <repos body>
    printf '%s\n' "$3" > "$pin_probe/dependencies/dependencies.repos"
    local out
    out="$(DEVKIT_DRY_RUN=1 DEVKIT_REQUIRE_PINNED=1 WORKSPACE_PATH="$pin_probe" \
        bash scripts/setup_sync_deps.sh 2>&1 || true)"
    local blocked=no
    grep -qE 'DEVKIT_REQUIRE_PINNED=1' <<< "$out" && blocked=yes
    [ "$blocked" = "$2" ] \
        || log_err "release gate on ${1}: blocked=${blocked}, expected ${2}."
}
pin_case "flow-style unpinned"   yes "repositories:
  a: {type: git, url: https://example.invalid/a.git, version: main}"
pin_case "deeper-indent unpinned" yes "repositories:
    a:
      type: git
      url: https://example.invalid/a.git
      version: main"
# A version field is a STRING. YAML's implicit typing turns an all-digit hash
# into a number — safe_load reads 40 zeros as int 0 — and the release then
# reads as unpinned. BaseLoader is what keeps every scalar a string.
pin_case "pinned, numeric-looking hash" no "repositories:
  a:
    type: git
    url: https://example.invalid/a.git
    version: 0000000000000000000000000000000000000000"
pin_case "pinned with an extra field" no "repositories:
  a:
    type: git
    url: https://example.invalid/a.git
    version: ${pin_hash}
    remote: origin"
# …and with no YAML parser the lint must FAIL CLOSED: unread is not pinned.
mkdir -p "$pin_probe/bin"
printf '#!/bin/sh\ncase "$*" in *"import yaml"*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v python3)" \
    > "$pin_probe/bin/python3"
chmod +x "$pin_probe/bin/python3"
pin_closed="$(PATH="$pin_probe/bin:$PATH" DEVKIT_DRY_RUN=1 DEVKIT_REQUIRE_PINNED=1 \
    WORKSPACE_PATH="$pin_probe" bash scripts/setup_sync_deps.sh 2>&1 || true)"
grep -qE 'DEVKIT_REQUIRE_PINNED=1' <<< "$pin_closed" \
    && log_err "without a YAML parser the lint blocks a pinned .repos it can read; only unreadable input may fail closed."
printf 'repositories:\n  a: {type: git, url: https://example.invalid/a.git, version: main}\n' \
    > "$pin_probe/dependencies/dependencies.repos"
pin_closed="$(PATH="$pin_probe/bin:$PATH" DEVKIT_DRY_RUN=1 DEVKIT_REQUIRE_PINNED=1 \
    WORKSPACE_PATH="$pin_probe" bash scripts/setup_sync_deps.sh 2>&1 || true)"
grep -qE 'DEVKIT_REQUIRE_PINNED=1' <<< "$pin_closed" \
    || log_err "without a YAML parser an unreadable .repos passes the release gate; unread is not proof of a pin."
rm -rf "$pin_probe"
# Production artifact self-containment. Asserted by EXECUTION, not by grepping
# for a variable name: the shipped image copies install/ and never src/ or
# build/, so `--symlink-install` would leave dangling links and a CMake build
# that never installs would ship nothing at all.
prod_probe="$(probe_dir)"
mkdir -p "$prod_probe/bin" "$prod_probe/config" "$prod_probe/src"
cp config/util_aliases.sh config/util_paths.sh "$prod_probe/config/" 2>/dev/null || true
printf '#!/bin/sh\necho "$*"\n' > "$prod_probe/bin/colcon"
printf '#!/bin/sh\necho "$*"\n' > "$prod_probe/bin/catkin_make"
chmod +x "$prod_probe/bin/colcon" "$prod_probe/bin/catkin_make"
mkdir -p "$prod_probe/install/share/p"; : > "$prod_probe/install/share/p/f"
# $2 selects the ROS generation: 2 = colcon (default), 1 = catkin_make
build_flags() {
    env -i PATH="$prod_probe/bin:$probe_min_path" HOME=/tmp WORKSPACE_PATH="$prod_probe" \
        ROS_DISTRO=humble ROS_VERSION="${2:-2}" ${1:+DEVKIT_BUILD_TYPE=$1} \
        bash -lc "source $prod_probe/config/util_aliases.sh 2>/dev/null; cbuild" 2>/dev/null
}
case "$(build_flags prod)" in
    *--symlink-install*) log_err "prod cbuild still passes --symlink-install (shipped install/ would contain dangling links into src/)." ;;
esac
case "$(build_flags '')" in
    *--symlink-install*) ;;
    *) log_err "dev cbuild lost --symlink-install (edit-without-rebuild workflow broken)." ;;
esac
# ROS 1: catkin_make writes to devel/, so prod must invoke the install target.
# Match the catkin_make SUBCOMMAND (first word), not any occurrence of the
# word: -DCMAKE_INSTALL_PREFIX=<path>/install would satisfy a loose *install*.
case "$(build_flags prod 1)" in
    install\ *|install) ;;
    *) log_err "ROS 1 prod cbuild does not run 'catkin_make install'; the runtime image copies install/ only." ;;
esac
# The shipped runtime must not carry tools it only needed at build time. Each
# of these was measured in a real prod image: `file` + libmagic-mgc 7.4 MB for
# an ELF test four bytes can do, pip/setuptools/wheel 18 MB of a package manager
# the runtime never calls (and the entire content of its pip manifest).
grep -qE '^[^#]*(^|[[:space:]])file([[:space:]\\]|$)' <<< "$(awk '/AS prod-base$/{p=1} p && /^FROM / && !/AS prod-base$/{p=0} p' docker/Dockerfile)" \
    && log_err "prod-base installs 'file' (plus libmagic-mgc, 7.4 MB) for check_deps' ELF probe; four magic bytes settle it."
grep -qE '^[^#]*file "\$binary"' scripts/check_deps.sh \
    && log_err "check_deps.sh calls file(1) again, which the shipped runtime would have to install."
elf_probe="$(probe_dir)"; printf '\177ELF\002\001\001' > "$elf_probe/real.so"; printf 'text\n' > "$elf_probe/plain.txt"
elf_seen="$( bash -c 'source scripts/check_deps.sh --help >/dev/null 2>&1; true'; \
    bash -c "$(awk '/^is_elf\(\)/{print; exit}' scripts/check_deps.sh); is_elf '$elf_probe/real.so' && echo yes; is_elf '$elf_probe/plain.txt' && echo WRONG; true" 2>/dev/null || true )"
[ "$elf_seen" = yes ] \
    || log_err "check_deps.sh's ELF test misreads a binary or a text file (got: '${elf_seen}')."
rm -rf "$elf_probe"
# …and the venv the production image carries has no package manager in it.
# Run mkenv against a uv that records its argv, in both build types, instead of
# pinning the branch that decides it.
repro_seed="$(probe_dir config scripts)"; mkdir -p "$repro_seed/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" >> "%s/uv.argv"\nexit 0\n' "$repro_seed" > "$repro_seed/bin/uv"
chmod +x "$repro_seed/bin/uv"
repro_seed_run() {   # repro_seed_run <build type> → the argv uv received
    : > "$repro_seed/uv.argv"
    ( cd "$repro_seed" && PATH="$repro_seed/bin:$probe_min_path" WORKSPACE_PATH="$repro_seed" \
      bash -c "source config/util_paths.sh >/dev/null 2>&1; source config/util_aliases.sh >/dev/null 2>&1
               DEVKIT_BUILD_TYPE=$1 mkenv" ) >/dev/null 2>&1 || true
    tr '\n' ' ' < "$repro_seed/uv.argv"
}
grep -q -- '--seed' <<< "$(repro_seed_run dev)" \
    || log_err "mkenv no longer seeds a development venv; pip/setuptools would be missing where the workflow expects them."
grep -q -- '--seed' <<< "$(repro_seed_run prod)" \
    && log_err "mkenv seeds pip/setuptools/wheel into a production venv too (18 MB the runtime never calls)."
rm -rf "$repro_seed"
# …and the CUDA environment must not advertise a directory the image lacks.
grep -qE '^[^#]*LD_LIBRARY_PATH=/usr/local/cuda' docker/Dockerfile \
    && log_err "the Dockerfile exports LD_LIBRARY_PATH=/usr/local/cuda/lib64 into every image; the CUDA packages install their own ld.so.conf.d entry."
# A non-ROS artifact must not claim a ROS distro: base exported ROS_DISTRO into
# every image and the dev-flavour manifest read 'humble' for a distro it does
# not contain. The ROS stages set it; the manifest is told explicitly.
awk '/AS base$/{p=1} p && /^FROM / && !/AS base$/{p=0} p && /^[[:space:]]*ROS_DISTRO=/{found=1} END{exit found ? 1 : 0}' docker/Dockerfile \
    || log_err "the 'base' stage exports ROS_DISTRO, so a non-ROS image and its release manifest name a distro they do not contain."
grep -qE 'ROS_DISTRO="\$\(\[ "\$PROD_ENV" = ros \]' docker/Dockerfile \
    || log_err "the release manifest is not told which flavour it describes; a PROD_ENV=dev artifact records the ROS distro of the build arg."
grep -qE '^ARG TARGETARCH$' docker/Dockerfile \
    || log_err "ARG TARGETARCH carries a default, which beats the value BuildKit sets from --platform."

# Deployment goal: the shipped tree must not carry plaintext project source.
src_probe="$(probe_dir)"; mkdir -p "$src_probe/pkg/lib/python3/site-packages/pkg" "$src_probe/pkg/share/pkg/launch"
printf 'SECRET=1\n' > "$src_probe/pkg/lib/python3/site-packages/pkg/core.py"
printf 'x\n'        > "$src_probe/pkg/share/pkg/launch/a.launch.py"
# Entry points are called by NAME: an executable node (ROS install(PROGRAMS))
# and a shebang script without the bit. The strip deleted both and exited 0,
# leaving a .pyc nothing invokes.
mkdir -p "$src_probe/pkg/lib/pkg"
printf '#!/usr/bin/env python3\nprint(1)\n' > "$src_probe/pkg/lib/pkg/node.py"; chmod 755 "$src_probe/pkg/lib/pkg/node.py"
printf '#!/usr/bin/env python3\nprint(2)\n' > "$src_probe/pkg/lib/pkg/tool.py"
DEVKIT_STRIP_SOURCE=1 bash scripts/check_deps.sh "$src_probe" >/dev/null 2>&1 || true
if [ -f "$src_probe/pkg/lib/python3/site-packages/pkg/core.py" ]; then
    log_err "DEVKIT_STRIP_SOURCE=1 did not remove plaintext source from the install tree."
elif [ ! -f "$src_probe/pkg/share/pkg/launch/a.launch.py" ]; then
    log_err "Source strip removed a launch file; 'ros2 launch' reads those as source."
elif [ ! -x "$src_probe/pkg/lib/pkg/node.py" ] || [ ! -f "$src_probe/pkg/lib/pkg/tool.py" ]; then
    log_err "Source strip deleted an executable/shebang entry point; the .pyc it leaves is never invoked by name."
fi
# With the no-source policy on top, the conflict must FAIL, naming the file.
src_rc=0; src_out="$(DEVKIT_STRIP_SOURCE=1 DEVKIT_FAIL_ON_SOURCE=1 bash scripts/check_deps.sh "$src_probe" 2>&1)" || src_rc=$?
{ [ "$src_rc" -ne 0 ] && grep -q 'lib/pkg/node.py' <<< "$src_out"; } \
    || log_err "DEVKIT_FAIL_ON_SOURCE=1 with an unstrippable entry point exits ${src_rc} (must fail and name the file)."
rm -rf "$src_probe"
grep -q 'cmake --install' config/util_aliases.sh \
    || log_err "mbuild must install into install/ for prod builds; the runtime image never copies build/."
# The quality-loop tools must not ship. uv installs the `dev` dependency-group
# by DEFAULT, so a production venv would carry ruff and pytest unless uvs opts
# out — asserted against a fake `uv` that echoes the argv it was handed.
printf '#!/bin/sh\necho "$*"\n' > "$prod_probe/bin/uv"; chmod +x "$prod_probe/bin/uv"
mkdir -p "$prod_probe/install/.venv/bin"; printf '#!/bin/sh\n' > "$prod_probe/install/.venv/bin/python3"
chmod +x "$prod_probe/install/.venv/bin/python3"
printf '[project]\nname = "p"\nversion = "0"\n' > "$prod_probe/src/pyproject.toml"
: > "$prod_probe/src/uv.lock"
sync_flags() {
    env -i PATH="$prod_probe/bin:$probe_min_path" HOME=/tmp WORKSPACE_PATH="$prod_probe" \
        ${1:+DEVKIT_BUILD_TYPE=$1} \
        bash -c "source $prod_probe/config/util_aliases.sh 2>/dev/null; uvs"
}
case "$(sync_flags prod)" in
    *--no-default-groups*) ;;
    *) log_err "prod uvs does not pass --no-default-groups; the shipped venv would carry the dev group (ruff, pytest)." ;;
esac
case "$(sync_flags '')" in
    *--no-default-groups*) log_err "dev uvs excludes the dev dependency-group, so mtest/mlint have no runner." ;;
esac
# The flag only helps if the Dockerfile actually sets it on the builder stages.
awk '
    /AS prod-builder$/  {inside=1}
    inside && /^FROM / && !/AS prod-builder$/ {inside=0}
    inside && /mksync/  {found=1}
    inside && /mksync/ && /DEVKIT_BUILD_TYPE=prod/ {ok=1}
    END {exit (found && !ok) ? 1 : 0}' docker/Dockerfile \
    || log_err "docker/Dockerfile: prod-builder runs mksync without DEVKIT_BUILD_TYPE=prod."
# A production build resolves nothing: `uvs` passes --locked, so a missing or
# stale lock must stop the build rather than silently resolve a fresh set.
[ ! -f src/pyproject.toml ] || [ -f src/uv.lock ] \
    || log_err "src/pyproject.toml has no src/uv.lock; 'make bake-prod' passes --locked and would fail."
# Use the same resolver as the production build. A partial TOML comparison
# misses changes to environment markers, sources, and workspace members.
if [ -f src/pyproject.toml ] && [ -f src/uv.lock ]; then
    if command -v uv >/dev/null; then
        lock_check="$(uv lock --project src --check --offline 2>&1)" \
            || log_err "src/uv.lock failed uv lock --check. Run mksync and commit the lock: ${lock_check}"
    else
        log_warn "uv is unavailable: lock freshness is checked in CI."
    fi
fi
# The legacy tier's test runner has a ceiling, and the lock must land under it:
# pytest 8.1 made `consider_namespace_packages` a REQUIRED keyword of
# import_path(), and the launch_testing plugin ROS foxy bundles calls the older
# signature. The plugin loads itself in a ROS shell, so `make test` died during
# collection with a TypeError naming neither pytest nor ROS. (Humble's copy has
# the try/except fallback; foxy's, frozen at EOL, does not.) Upstream only —
# src/pyproject.toml belongs to the fork.
if upstream_checks; then
    # Read with grep, not a TOML parser: this check has to work on the hosts the
    # ceiling protects, and 20.04/22.04 ship a python without tomllib.
    lock_pytest_spec="$(sed -n 's/^[[:space:]]*"\(pytest[^;"]*\);[^"]*python_version < .3\.9.*/\1/p' src/pyproject.toml | head -n 1)"
    lock_pytest_ver="$(sed -n "s/.*name = \"pytest\", version = \"\([^\"]*\)\".*python_full_version < '3\.9.*/\1/p" src/uv.lock | head -n 1)"
    case "$lock_pytest_spec" in
        *"<8.1"*|*"<8.0"*|*"<8"[,\ ]*|*"<8") ;;
        *) log_err "the legacy tier pins '${lock_pytest_spec:-nothing}': pytest 8.1+ breaks ROS foxy's launch_testing (import_path gained a required keyword), and 'make test' dies at collection." ;;
    esac
    case "$lock_pytest_ver" in
        7.*|8.0.*) ;;
        *) log_err "src/uv.lock resolves pytest ${lock_pytest_ver:-nothing} for python < 3.9; foxy's launch_testing needs < 8.1." ;;
    esac
fi
rm -f "$prod_probe/src/uv.lock"
missing_lock_rc=0
missing_lock_out="$(sync_flags prod 2>&1)" || missing_lock_rc=$?
if [ "$missing_lock_rc" -eq 0 ] || ! grep -q 'Production requires src/uv.lock' <<< "$missing_lock_out"; then
    log_err "prod uvs must reject a missing lockfile with an actionable error."
fi
rm -rf "$prod_probe"
ok "Reproducibility inputs wired (APT snapshot, SOURCE_DATE_EPOCH, GPG pin)."

# =============================================================================
# [prod-entrypoint] Production entrypoint contract
# =============================================================================
# Both refusals, by exit code as well as message: this is PID 1 of the shipped
# artifact, so a supervisor reads the code, and the house convention is 1 for a
# failure and 2 for a usage error (not the sysexits values it once returned).
group
prod_rc=0
prod_out="$(WORKSPACE_PATH="/workspace/nonexistent_path_test" docker/prod_entrypoint.sh true 2>&1)" || prod_rc=$?
{ [ "$prod_rc" -eq 1 ] && grep -q "Workspace path does not exist" <<< "$prod_out"; } \
    || log_err "prod_entrypoint.sh must exit 1 and say so on a missing workspace (got ${prod_rc}: ${prod_out%%$'\n'*})."
prod_rc=0
prod_out="$(env -u APP_COMMAND -u ROS_LAUNCH_COMMAND WORKSPACE_PATH="$ROOT_DIR" \
    docker/prod_entrypoint.sh 2>&1)" || prod_rc=$?
{ [ "$prod_rc" -eq 2 ] && grep -q "No production command configured" <<< "$prod_out"; } \
    || log_err "prod_entrypoint.sh must exit 2 when no command is configured (got ${prod_rc}: ${prod_out%%$'\n'*})."
ok "Production entrypoint refuses a missing workspace (1) and a missing command (2)."

# =============================================================================
# [tab-completion] Tab completion: targets derived from Makefile .PHONY, no dead knobs
# =============================================================================
completion_targets="$(bash -c '
    source config/devkit_make_completion.bash
    COMP_WORDS=(make ""); COMP_CWORD=1; COMPREPLY=()
    _devkit_make_completion; echo "${COMPREPLY[*]}"' 2>/dev/null)"
if [ "$(echo "$completion_targets" | wc -w)" -eq "$(echo "$phony_targets" | wc -w)" ]; then
    log_ok "Tab completion resolves all $(echo "$phony_targets" | wc -w) targets from Makefile .PHONY."
else
    log_err "Tab completion target list drifted from Makefile .PHONY (got: ${completion_targets})"
fi
# Every KEY= the completion offers must be consumed somewhere. An advertised
# switch that does nothing is worse than no completion at all: it reads as a
# documented feature. Extracted from the opts= strings only, so the script's own
# local variables do not count as knobs.
dead_knobs=""
for knob in $(grep -oE 'opts="[^"]*"' config/devkit_make_completion.bash \
              | grep -oE '[A-Z][A-Z0-9_]+=' | tr -d '=' | sort -u); do
    # Anchored to CODE, and neither .env.example nor this very completion
    # script counts: a knob named only in a comment there vouched for itself.
    grep -rqE "^[^#]*(^|[^A-Za-z0-9_])${knob}([^A-Za-z0-9_]|$)" \
        --exclude=devkit_make_completion.bash --exclude=verify_repo.sh --exclude-dir=verify \
        Makefile scripts/ config/ compose.yaml docker/Dockerfile \
        || dead_knobs="${dead_knobs} ${knob}"
done
# The other direction, and the VALUES: completion offered GPU_MODE without
# intel/amd (which the Makefile accepts) and a SLURM time of 01:00:00 where the
# script and .env.example both say 02:00:00 — tab-accepting halved the job's
# documented wall clock.
comp_opts="$(grep -oE 'opts="[^"]*"' config/devkit_make_completion.bash | tr ' ' '\n')"
for comp_mode in auto nvidia igpu intel amd cpu; do
    grep -qF "GPU_MODE=${comp_mode}" <<< "$comp_opts" \
        || { log_err "tab completion does not offer GPU_MODE=${comp_mode}, which the Makefile accepts."; dead_knobs="${dead_knobs} GPU_MODE=${comp_mode}"; }
done
comp_time="$(grep -oE 'DEVKIT_SLURM_TIME=[0-9:]+' config/devkit_make_completion.bash | head -n 1 | cut -d= -f2)"
comp_sbatch="$(sed -n 's/^#SBATCH --time=//p' scripts/slurm_run.sh | head -n 1)"
[ "$comp_time" = "$comp_sbatch" ] \
    || { log_err "tab completion offers DEVKIT_SLURM_TIME=${comp_time} while the script default is ${comp_sbatch}."; dead_knobs="${dead_knobs} DEVKIT_SLURM_TIME"; }
# Every knob a SCRIPT reads must be declared in .env.example, or `make check`
# (which diffs .env against it) cannot see it and `make setup` never offers it.
for comp_knob in DEVKIT_SLURM_EXTRA_ARGS DEVKIT_VERIFY_SIF_HASH DEVKIT_REPO_ROOT \
                 APT_SNAPSHOT_FALLBACK DEVKIT_REQUIRE_PINNED DEVKIT_ALLOW_EXTERNAL_SYNC_TARGET; do
    grep -qE "^#? ?${comp_knob}=" .env.example \
        || { log_err "${comp_knob} is read by a script but not declared in .env.example; 'make check' cannot see it."; dead_knobs="${dead_knobs} ${comp_knob}"; }
done
# Registration is per CHECKOUT: matching the bare filename made a second clone
# report "already registered" while the entry pointed at the first tree, so
# completion was silently dead there.
# pwd -P: the script records the checkout it was run from physically, and on a
# host whose TMPDIR is a symlink (macOS: /var → /private/var) the unresolved
# probe path never matched what .bashrc then held.
comp_home="$(cd "$(probe_dir)" && pwd -P)"; mkdir -p "$comp_home/ck1/config" "$comp_home/ck2/config" "$comp_home/home"
cp config/devkit_make_completion.bash "$comp_home/ck1/config/"; cp config/devkit_make_completion.bash "$comp_home/ck2/config/"
: > "$comp_home/home/.bashrc"
( HOME="$comp_home/home" bash "$comp_home/ck1/config/devkit_make_completion.bash" --install ) >/dev/null 2>&1 || true
comp_second="$( HOME="$comp_home/home" bash "$comp_home/ck2/config/devkit_make_completion.bash" --install 2>&1 || true )"
grep -q 'Registered' <<< "$comp_second" \
    || { log_err "a second checkout reports completion already registered while the entry points at the first tree (got: ${comp_second##*$'\n'})."; dead_knobs="${dead_knobs} completion-path"; }
[ "$(grep -cF "$comp_home/ck2" "$comp_home/home/.bashrc")" = 1 ] \
    || { log_err "registering from a second checkout did not add its own path to .bashrc."; dead_knobs="${dead_knobs} completion-entry"; }
rm -rf "$comp_home"
[ -z "$dead_knobs" ] \
    && log_ok "Tab completion advertises no dead knobs, offers every accepted value, and every script knob is declared." \
    || log_err "tab completion offers knobs nothing consumes:${dead_knobs}"

# =============================================================================
# [vscode-json] VS Code JSON: no shell default expansion ${VAR:-default}
# =============================================================================
group
if grep -rqE '\$\{[A-Za-z_][A-Za-z0-9_]*:-' .vscode .devcontainer 2>/dev/null; then
    log_err "VS Code JSON files must not use \${VAR:-default} shell expansion (VS Code treats it as substitution):"
    grep -rE '\$\{[A-Za-z_][A-Za-z0-9_]*:-' .vscode .devcontainer 2>/dev/null | sed 's/^/    /' >&2
fi
# ${env:WS_*} resolves to NOTHING in the IDE: util_paths.sh exports those into a
# *sourced shell*, which the VS Code server process is not — so every such
# reference became a path rooted at "/" ("/compile_commands.json", "/bin/python",
# a sourceFileMap key of "/src"). ${workspaceFolder} is always defined; only the
# REMOTE→local mappings use ${env:WORKSPACE_PATH}, which compose exports.
# JSONC comment lines are excluded — the note above is written in one.
stray_ide_env="$(grep -rn '\${env:WS_' .vscode .devcontainer 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true)"
[ -z "$stray_ide_env" ] \
    || log_err "IDE config reads \${env:WS_*}, which is never set in the IDE process: $(cut -d: -f1,2 <<< "$stray_ide_env" | tr '\n' ' ')"
# Every shell symbol and script the IDE config invokes must exist: a task
# calling a helper that was removed prints only "command not found", and no
# static JSON check notices.
ide_syms="$(grep -ohE '&& *[A-Za-z_][A-Za-z0-9_]*' .vscode/*.json .devcontainer/*.json 2>/dev/null \
            | sed 's/&& *//' | sort -u | tr '\n' ' ')"
# One bash for the whole group, and by DEFINITION lookup rather than grep: the
# build entry points live inside a ROS_VERSION branch, where a per-line grep
# reported a false miss.
ide_missing="$(bash --norc -c "WORKSPACE_PATH='${ROOT_DIR}' source config/util_aliases.sh >/dev/null 2>&1
    for s in ${ide_syms}; do
        declare -F \"\$s\" >/dev/null 2>&1 || alias \"\$s\" >/dev/null 2>&1 || printf ' %s' \"\$s\"
    done" 2>/dev/null || true)"
[ -z "$ide_missing" ] \
    || log_err "IDE tasks invoke shell symbols that no longer exist:${ide_missing}"
# A setting must live in ONE file. devcontainer customizations are injected as
# remote settings, which .vscode/settings.json then overrides — so a key present
# in both is a copy that can only ever go stale.
for ide_key in $(sed -n '/"settings": {/,/}/p' .devcontainer/devcontainer.json 2>/dev/null \
                 | grep -oE '"[A-Za-z_][A-Za-z0-9_.]*":' | tr -d '":'); do
    grep -q "\"${ide_key}\"" .vscode/settings.json \
        && log_err "'${ide_key}' is set in both .devcontainer/devcontainer.json and .vscode/settings.json."
done
# Each IntelliSense profile must be documented: docs/DEBUGGING.md tells the user
# which one to pick, and it still named a "Host (Bind Mount)" profile that had
# been renamed twice.
while IFS= read -r ide_profile; do
    [ -f docs/DEBUGGING.md ] || continue
    grep -qF "$ide_profile" docs/DEBUGGING.md \
        || log_err "IntelliSense profile '${ide_profile}' is not documented in docs/DEBUGGING.md."
done < <(grep -oE '"name": "[^"]+"' .vscode/c_cpp_properties.json | sed 's/"name": "//; s/"$//')
# Same rule for every F5 entry: a debug configuration nobody documents is a
# feature nobody finds. The compounds in particular had no mention anywhere.
# Parsed, not grepped: an `environment` entry also carries a "name" key.
ide_launch_names="$(python3 - <<'PYLAUNCH' 2>/dev/null || true
import json, re, pathlib
d = json.loads(re.sub(r'(?m)^\s*//.*$', '', pathlib.Path('.vscode/launch.json').read_text()))
for entry in d.get('configurations', []) + d.get('compounds', []):
    print(entry['name'])
PYLAUNCH
)"
[ "$(grep -c . <<< "$ide_launch_names")" -ge 10 ] \
    || log_err "launch.json name extraction collapsed ($(grep -c . <<< "$ide_launch_names") found)."
while IFS= read -r ide_launch; do
    [ -f docs/DEBUGGING.md ] || continue
    grep -qF "$ide_launch" docs/DEBUGGING.md \
        || log_err "debug configuration '${ide_launch}' is not documented in docs/DEBUGGING.md."
done <<< "$ide_launch_names"
# The debuggers' environment is the SOURCED workspace, not a copy: every launch
# reads .vscode/.debug.env (envFile) and carries no static env/environment
# block (colcon's per-package prefixes, ROS 1's devel/ and the GPU library
# path all drifted from the copies); every pre-launch task ends in mdebugenv,
# which writes that file; and no ${input:…} is defined without a reader or
# read without a definition (three dead inputs sat in these files).
ide_env_report="$(python3 - <<'PYIDE' 2>/dev/null || echo 'parse failed'
import json, re, pathlib
def load(p): return json.loads(re.sub(r'(?m)^\s*//.*$', '', pathlib.Path(p).read_text()))
launch, tasks = load('.vscode/launch.json'), load('.vscode/tasks.json')
task_by_label = {t['label']: t for t in tasks['tasks']}
bad = []
for c in launch['configurations']:
    if c.get('request') != 'launch': continue
    if c.get('envFile') != '${workspaceFolder}/.vscode/.debug.env': bad.append(f"{c['name']}: no envFile")
    if 'env' in c or 'environment' in c: bad.append(f"{c['name']}: static env block")
    pre = c.get('preLaunchTask')
    if not pre: bad.append(f"{c['name']}: no preLaunchTask (nothing writes .debug.env)")
    elif pre not in task_by_label: bad.append(f"{c['name']}: preLaunchTask '{pre}' is not a task")
    elif not task_by_label[pre]['command'].rstrip("'\" ").endswith('mdebugenv'): bad.append(f"task '{pre}' does not end in mdebugenv")
for name, doc in (('launch.json', launch), ('tasks.json', tasks)):
    defined = {i['id'] for i in doc.get('inputs', [])}
    used = set(re.findall(r'\$\{input:([A-Za-z]+)\}', pathlib.Path('.vscode/' + name).read_text()))
    for i in sorted(defined - used): bad.append(f"{name}: input '{i}' is defined but never read")
    for i in sorted(used - defined): bad.append(f"{name}: input '{i}' is read but not defined")
print('\n'.join(bad) if bad else 'ok')
PYIDE
)"
[ "$ide_env_report" = ok ] || log_err "IDE debug configuration: ${ide_env_report//$'\n'/; }"
# mdebugenv, executed: the file it writes is what envFile can read.
ide_env_probe="$(probe_dir config scripts)"; mkdir -p "$ide_env_probe/.vscode"
( cd "$ide_env_probe" && WORKSPACE_PATH="$ide_env_probe" bash -c 'source config/util_aliases.sh >/dev/null 2>&1; mdebugenv' ) >/dev/null 2>&1 || true
{ grep -qE '^PATH=' "$ide_env_probe/.vscode/.debug.env" && ! grep -qvE '^[A-Za-z_][A-Za-z0-9_]*=' "$ide_env_probe/.vscode/.debug.env"; } \
    || log_err "mdebugenv did not write a KEY=VALUE .vscode/.debug.env with PATH in it."
rm -rf "$ide_env_probe"
grep -qE '^[[:space:]]+mkbuild$' config/util_aliases.sh \
    || log_err "mksync no longer builds through mkbuild; the IDE pre-launch and mksync would dispatch differently."
# The paths in the IDE contract must be the ones colcon's ISOLATED layout
# writes (cbuild passes no --merge-install): install/include and
# install/lib/python3/dist-packages never exist, so IntelliSense and the
# interpreter resolved nothing.
grep -q 'install/include' .vscode/c_cpp_properties.json \
    && log_err ".vscode/c_cpp_properties.json points at install/include, which the isolated colcon layout never creates (install/<pkg>/include)."
grep -q 'install/lib/python3/dist-packages' .vscode/settings.json \
    && log_err ".vscode/settings.json points at install/lib/python3/dist-packages, which neither ROS 2 isolated nor ROS 1 devel/ creates."
# The rendered file Dev Containers reads must have its service ENABLED: compose
# `config` keeps the profiles key (with 'abstract' from the base anchor), and
# the client then failed with "no service selected".
grep -q 'pop("profiles"' Makefile \
    || log_err "ide-config does not strip the profiles key; the generated compose file enables no service and Dev Containers cannot start it."
if docker_live && [ -f .docker_cache/ide.compose.json ]; then
    ide_svc="$(docker compose -f .docker_cache/ide.compose.json config --services 2>/dev/null | head -n 1 || true)"
    [ -n "$ide_svc" ] \
        || log_err ".docker_cache/ide.compose.json enables no service; 'Reopen in Container' fails with 'no service selected'."
fi
# The editor's own formatter must agree with the files it will reformat.
ide_json_indent="$(awk '/^\[\*\.\{json,json5\}\]/{f=1;next} f && /^indent_size/{print $3; exit}' .editorconfig)"
ide_real_indent="$(awk '/^ *"/{match($0,/^ */); print RLENGTH; exit}' .vscode/settings.json)"
[ "$ide_json_indent" = "$ide_real_indent" ] \
    || log_err ".editorconfig declares indent_size ${ide_json_indent} for json while the tracked .vscode files use ${ide_real_indent}; format-on-save rewrites the shared IDE contract."
for ide_script in $(grep -ohE '(WS_SCRIPTS\}?|scripts)/[A-Za-z0-9_]+\.sh' .vscode/*.json .devcontainer/*.json 2>/dev/null \
                    | sed 's|.*/||' | sort -u); do
    [ -f "scripts/${ide_script}" ] \
        || log_err "IDE tasks reference scripts/${ide_script}, which does not exist."
done
ok "VS Code / devcontainer JSON: no shell expansion, every invoked symbol and script resolves."

# =============================================================================
# [template-version] A fork must be able to tell where it started: VERSION
#      travels with the files (the template button copies no git history) and a
#      baked artifact's manifest names it. What CHANGED is the git history —
#      the annotated tags and the log between them — not a hand-synced copy.
# =============================================================================
group
devkit_version="$(tr -d '[:space:]' < VERSION 2>/dev/null || true)"
printf '%s' "$devkit_version" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' \
    || log_err "VERSION must hold a single semantic version (got: '${devkit_version:-empty/missing}')."
# VERSION is the ONLY place the template version is written: everything else
# derives it (make from the file, the manifest from the environment), so the
# pieces cannot disagree by construction. src/ is exempt — a fork's
# src/pyproject.toml carries its OWN application version.
# README and docs/ are the fork's to rewrite, and its own release number may
# well coincide, so the scan covers the kit's files and, upstream, its prose.
# Only with a version to look for: an absent or empty VERSION turns this into a
# grep for "", which matched every line of every scanned file.
[ -n "$devkit_version" ] || devkit_version="__devkit_version_unset__"
hardcoded_version="$(grep -rn --fixed-strings "$devkit_version" \
    Makefile config scripts docker compose.yaml .env.example .github \
    $(upstream_checks && echo README.md docs) 2>/dev/null || true)"
[ -z "$hardcoded_version" ] \
    || log_err "the template version is hardcoded outside VERSION: $(cut -d: -f1,2 <<< "$hardcoded_version" | tr '\n' ' ')"
# Asserted by EXECUTION: the manifest is what a deployed artifact carries, and
# the value reaches it through a file the builder stages must actually copy.
version_probe="$(probe_dir)"
if bash scripts/util_release_metadata.sh "$version_probe/r.json" >/dev/null 2>&1; then
    # Separator-agnostic: the generator emits compact JSON.
    grep -qE "\"devkit_version\": ?\"${devkit_version}\"" "$version_probe/r.json" \
        || log_err "the release manifest does not record devkit_version=${devkit_version} (a baked artifact cannot name its template)."
    # The unpinnable layers are made auditable by recording what landed: on a
    # host with dpkg the apt manifest must exist, be non-empty and be counted.
    if command -v dpkg-query >/dev/null 2>&1; then
        { [ -s "$version_probe/devkit-apt-manifest.txt" ] && grep -qE '"apt_packages":[1-9]' "$version_probe/r.json"; } \
            || log_err "the release manifest records no APT package list; an unpinnable rosdep layer could not be audited after the fact."
    fi
else
    log_err "scripts/util_release_metadata.sh failed; a baked artifact would ship without a manifest."
fi
rm -rf "$version_probe"
# …and the builder stages must put VERSION where that script looks, or every
# shipped manifest says "unknown".
awk '
    /AS prod-builder$/        {inside=1}
    inside && /^FROM / && !/AS prod-builder$/ {inside=0}
    inside && /^COPY VERSION/ {found=1}
    END {exit found ? 0 : 1}' docker/Dockerfile \
    || log_err "docker/Dockerfile: prod-builder does not COPY VERSION; the release manifest would say devkit_version=unknown."
ok "Template revision ${devkit_version} is recorded in VERSION and in the release manifest."
