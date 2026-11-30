#!/bin/bash
# Sourced by scripts/verify_repo.sh.
# =============================================================================
# [gpu-env-persist] GPU environment persistence: `docker exec` shells do not run the
#     entrypoint, so setup_gpu.sh must leave its env in GPU_ENV_FILE.
# =============================================================================
gpu_env_probe="$(probe_dir)"
# …and a NEW shell reads the image default (/etc/profile.d copy of the first
# mode) and then the user's file: a switch cpu → intel left the cpu-only
# variables (QT_XCB_FORCE_SOFTWARE_OPENGL, llvmpipe) standing, so the file must
# reset every owned variable before it exports the new mode's.
gpu_switch_ok=0
if ( GPU_ENV_FILE="${gpu_env_probe}/default.sh" HOME="$gpu_env_probe" bash -c 'source scripts/setup_gpu.sh cpu' >/dev/null 2>&1 ) \
   && ( GPU_ENV_FILE="${gpu_env_probe}/user.sh" HOME="$gpu_env_probe" bash -c 'source scripts/setup_gpu.sh intel' >/dev/null 2>&1 ); then
    gpu_after="$(bash -c "source '${gpu_env_probe}/default.sh'; source '${gpu_env_probe}/user.sh'; echo \"\${QT_XCB_FORCE_SOFTWARE_OPENGL:-unset} \${LIBGL_ALWAYS_SOFTWARE:-unset} \${DEVKIT_GPU_MODE_ACTIVE:-unset}\"" 2>/dev/null)"
    [ "$gpu_after" = "unset 0 intel" ] && gpu_switch_ok=1
fi
if ( GPU_ENV_FILE="${gpu_env_probe}/gpu_env.sh" HOME="$gpu_env_probe" \
     bash -c 'source scripts/setup_gpu.sh cpu' >/dev/null 2>&1 ) \
   && grep -q "LIBGL_ALWAYS_SOFTWARE" "${gpu_env_probe}/gpu_env.sh" 2>/dev/null && [ "$gpu_switch_ok" -eq 1 ]; then
    log_ok "setup_gpu.sh persists the GPU environment for non-entrypoint shells, and a mode switch clears the previous mode there too."
elif [ "$gpu_switch_ok" -eq 0 ]; then
    log_err "a persisted GPU file does not reset the previous mode: after cpu → intel a new shell saw '${gpu_after:-<no file>}' (expected 'unset 0 intel')."
else
    log_err "setup_gpu.sh did not write GPU_ENV_FILE; 'make shell' sessions would lose GPU settings."
fi
# The persisted file must PREPEND, never assign: it is generated during boot,
# before ROS is sourced, so a whole-path snapshot wipes /opt/ros/<distro>/lib in
# every shell that re-reads it — `import rclpy` then dies on a missing
# librcl_action.so.
gpu_ld_probe="$(probe_dir)"
( LD_LIBRARY_PATH=/probe/boot GPU_ENV_FILE="${gpu_ld_probe}/gpu_env.sh" HOME="$gpu_ld_probe" \
  bash -c 'source scripts/setup_gpu.sh igpu' ) >/dev/null 2>&1
if grep -qE '^export LD_LIBRARY_PATH=' "${gpu_ld_probe}/gpu_env.sh" 2>/dev/null; then
    log_err "setup_gpu.sh persists LD_LIBRARY_PATH as an assignment; re-sourcing it drops the ROS library path."
elif [ -s "${gpu_ld_probe}/gpu_env.sh" ]; then
    kept="$(LD_LIBRARY_PATH=/opt/ros/probe/lib bash -c "source '${gpu_ld_probe}/gpu_env.sh'; printf %s \"\$LD_LIBRARY_PATH\"" 2>/dev/null || true)"
    case "$kept" in
        *"/opt/ros/probe/lib"*) log_ok "Persisted GPU env prepends to LD_LIBRARY_PATH (the ROS path survives a re-source)." ;;
        *) log_err "sourcing the persisted GPU env lost the pre-existing LD_LIBRARY_PATH (got: ${kept:-empty})." ;;
    esac
fi
rm -rf "$gpu_ld_probe"
rm -rf "$gpu_env_probe"

# =============================================================================
# [build-entrypoints] Build entry points must be callable from non-interactive shells.
#     Aliases are not expanded inside functions during `docker build`.
# =============================================================================
# The quality loop counts too: `make test` reaches mtest through `make exec`,
# and mtest's ROS branch calls cbt/cbtr. As aliases those expanded only in an
# interactive shell, so `make test ENV=ros` died with "cbt: command not found"
# — invisible here because the starter carries no package.xml and the pure
# Python branch runs instead. Probed per ROS generation for that reason.
entry_probe() {
    bash -lc "WORKSPACE_PATH='${ROOT_DIR}' ROS_DISTRO='$1' ROS_VERSION='$2' \
        source config/util_aliases.sh 2>/dev/null
        for fn in cbuild mbuild mksync mkenv mtest mlint cbt cbtr; do
            printf '%s=%s ' \"\$fn\" \"\$(type -t \"\$fn\" 2>/dev/null || echo missing)\"
        done" 2>/dev/null
}
group
for entry_gen in "humble 2" "noetic 1"; do
    # shellcheck disable=SC2086  # deliberate split into distro + generation
    non_interactive_callables="$(entry_probe ${entry_gen})"
    for entry_fn in cbuild mbuild mksync mkenv mtest mlint cbt cbtr; do
        [[ "$non_interactive_callables" == *"${entry_fn}=function"* ]] \
            || log_err "${entry_fn} is not a function on ROS ${entry_gen%% *}; a non-interactive shell (docker build, make exec, make test) cannot call it."
    done
done
ok "Build and quality entry points are functions on both ROS generations — callable from docker build and 'make exec'."

# =============================================================================
# [config-precedence] One order for every public setting, whichever door it
#      comes through: command line > environment > .env > .env.example, with
#      LANG/TZ/DEBIAN_FRONTEND file-first. Included as make syntax, the files
#      beat the environment (`APT_SNAPSHOT_DATE=… make bake-prod` built
#      'latest'), a quoted UV_SYNC_FLAGS reached compose quoted, and an
#      explicit HOST_XAUTHORITY was replaced by the detector's placeholder.
#      Duplicate keys follow Compose too: the last assignment in a file wins.
# =============================================================================
group
prec_probe="$(probe_dir config scripts docker dependencies)"
cp Makefile "$prec_probe/"
printf 'IMAGE_TAG=fromexample\nAPT_SNAPSHOT_DATE=latest\nLANG=C.UTF-8\nUV_SYNC_FLAGS=\nDESC=plain\nDEFAULT_DUP=first\nDEFAULT_DUP=last\n' > "$prec_probe/.env.example"
printf 'IMAGE_TAG=shadowed\nIMAGE_TAG=fromenv\nUV_SYNC_FLAGS="--extra cpu"\nUV_SYNC_FLAGS="--extra gpu"\nDESC=a value # a comment\nSIF_FILE='"'"'/tmp/x y.sif'"'"'\n' > "$prec_probe/.env"
# prec_value <VAR> [env…] — the value make resolves for VAR in the probe tree.
prec_value() {
    local var="$1"; shift
    ( cd "$prec_probe" && env "$@" make -pn help 2>/dev/null | sed -n "s/^${var} = //p" | head -n 1 )
}
while IFS='|' read -r label want var envs; do
    # shellcheck disable=SC2086  # deliberate word split: the env assignments
    got="$(prec_value "$var" $envs)"
    [ "$got" = "$want" ] \
        || log_err "config precedence, ${label}: ${var}='${got}', expected '${want}'."
done <<'CASES'
.env beats .env.example|fromenv|IMAGE_TAG|DEVKIT_UNUSED=1
.env uses its last duplicate assignment|--extra gpu|UV_SYNC_FLAGS|DEVKIT_UNUSED=1
.env.example uses its last duplicate assignment|last|DEFAULT_DUP|DEVKIT_UNUSED=1
the environment beats .env|fromshell|IMAGE_TAG|IMAGE_TAG=fromshell
the environment beats .env.example|20260801T000000Z|APT_SNAPSHOT_DATE|APT_SNAPSHOT_DATE=20260801T000000Z
the file beats an ambient LANG|C.UTF-8|LANG|LANG=ko_KR.UTF-8
a quoted value loses its quotes|--extra gpu|UV_SYNC_FLAGS|DEVKIT_UNUSED=1
an unquoted ' # …' tail is a comment|a value|DESC|DEVKIT_UNUSED=1
a single-quoted value keeps its spaces|/tmp/x y.sif|SIF_FILE|DEVKIT_UNUSED=1
CASES
# A value is DATA. `make -pn` prints the definition, so these two read what a
# RECIPE resolves and what a child process inherits: '$' used to be expanded as
# a make variable ('log/$USER.log' reached compose as 'log/SER.log') and a
# trailing backslash continued the line, swallowing the key below it.
printf 'ESC_DOLLAR=log/$USER.log\nESC_TAIL=C:\\data\\\nESC_NEXT=/runs\n' >> "$prec_probe/.env"
# Appended to the copied Makefile rather than passed with --eval (see the
# GPU_MODE probe above: macOS ships GNU make 3.81, which has no --eval).
{ printf '\n__esc: ; @printf "%%s|%%s|%%s\\n" '"'"'$(ESC_DOLLAR)'"'"' '"'"'$(ESC_TAIL)'"'"' '"'"'$(ESC_NEXT)'"'"'\n'
  printf '__esc2: ; @env | sed -n "s/^ESC_DOLLAR=//p"\n'; } >> "$prec_probe/Makefile"
prec_expanded="$(cd "$prec_probe" && make __esc 2>/dev/null || true)"
[ "$prec_expanded" = 'log/$USER.log|C:\data\|/runs' ] \
    || log_err "config precedence: a value carrying '\$' or a trailing backslash is mangled — a recipe resolves '${prec_expanded}' (expected 'log/\$USER.log|C:\data\|/runs')."
prec_child="$(cd "$prec_probe" && make __esc2 2>/dev/null || true)"
[ "$prec_child" = 'log/$USER.log' ] \
    || log_err "config precedence: the value exported to a child process is '${prec_child}' (expected 'log/\$USER.log'); compose would build from the mangled string."
[ "$(cd "$prec_probe" && make -pn help IMAGE_TAG=fromcli 2>/dev/null | sed -n 's/^IMAGE_TAG = //p' | head -n 1)" = fromcli ] \
    || log_err "config precedence: the make command line does not beat .env."
# The one parser, read from a script too.
[ "$(bash -c 'source config/util_paths.sh; devkit_env_value UV_SYNC_FLAGS "$1"' _ "$prec_probe/.env")" = "--extra gpu" ] \
    || log_err "devkit_env_value reads a quoted value differently from make."
# HOST_XAUTHORITY: an explicit existing file is emitted verbatim, a missing one fails, unset detects.
: > "$prec_probe/my.xauth"
prec_xauth() { ( cd "$prec_probe" && env "$@" HOST_CACHE_DIR="$prec_probe/cache" bash scripts/check_env.sh --makefile 2>&1 ); }
grep -q "^HOST_XAUTHORITY := $prec_probe/my.xauth$" <<< "$(prec_xauth HOST_XAUTHORITY="$prec_probe/my.xauth")" \
    || log_err "an explicit HOST_XAUTHORITY is not the one the detector emits."
printf 'HOST_XAUTHORITY=%s\n' "$prec_probe/my.xauth" >> "$prec_probe/.env"
grep -q "^HOST_XAUTHORITY := $prec_probe/my.xauth$" <<< "$(prec_xauth DEVKIT_ENV_FILE="$prec_probe/.env")" \
    || log_err "a HOST_XAUTHORITY set in .env is not the one the detector emits."
prec_rc=0; prec_out="$(prec_xauth HOST_XAUTHORITY="$prec_probe/absent.xauth")" || prec_rc=$?
{ [ "$prec_rc" -ne 0 ] && grep -q 'HOST_XAUTHORITY.*not a file' <<< "$prec_out"; } \
    || log_err "a HOST_XAUTHORITY that names a missing file is downgraded to the placeholder instead of failing (rc=${prec_rc})."
rm -rf "$prec_probe"
ok "Config precedence: command line > environment > .env > .env.example (last duplicate wins; LANG/TZ file-first), quotes dropped, HOST_XAUTHORITY honoured."

# =============================================================================
# [device-groups] A GPU node exposed into the container carries the HOST's gid
#      (root:render 0660 on native Linux); the account setpriv --init-groups
#      switches to must be in a group with that gid or it sees the node and
#      cannot open it. The entrypoint's function, executed against stubs that
#      record what usermod/groupadd are handed.
# =============================================================================
group
devgrp_probe="$(probe_dir)"
mkdir -p "$devgrp_probe/bin" "$devgrp_probe/dev"
: > "$devgrp_probe/dev/renderD128"; : > "$devgrp_probe/dev/card0"; : > "$devgrp_probe/dev/dxg"; : > "$devgrp_probe/dev/video0"
# stat: renderD128 → 44 (a known group), card0 → 999 (no group yet), dxg → 0, video0 → 27 (already a member)
printf '#!/bin/sh\nfor a; do :; done\ncase "$a" in *renderD128) echo 44;; *card0) echo 999;; *video0) echo 27;; *) echo 0;; esac\n' > "$devgrp_probe/bin/stat"
printf '#!/bin/sh\ncase "$1" in -u) echo 0;; -G) echo "1000 27";; esac\n' > "$devgrp_probe/bin/id"
printf '#!/bin/sh\n[ "$2" = 44 ] && echo "render:x:44:"\n' > "$devgrp_probe/bin/getent"
printf '#!/bin/sh\necho "groupadd $*" >> "%s/calls"\n' "$devgrp_probe" > "$devgrp_probe/bin/groupadd"
printf '#!/bin/sh\necho "usermod $*" >> "%s/calls"\n' "$devgrp_probe" > "$devgrp_probe/bin/usermod"
chmod +x "$devgrp_probe/bin/"*
awk '/^grant_device_groups\(\)/{f=1} f{print} f && /^}/{exit}' docker/entrypoint.sh > "$devgrp_probe/fn.sh"
( cd "$devgrp_probe" && PATH="$devgrp_probe/bin:$probe_min_path" CONTAINER_USER=user \
  bash -c 'log_ok() { :; }; log_warn() { :; }; source ./fn.sh; grant_device_groups dev/renderD128 dev/card0 dev/dxg dev/video0 dev/absent' ) >/dev/null 2>&1 || true
devgrp_calls="$( { cat "$devgrp_probe/calls" 2>/dev/null || true; } | tr '\n' ';')"
[ "$devgrp_calls" = "usermod -aG render user;groupadd -g 999 devkit-dev-999;usermod -aG devkit-dev-999 user;" ] \
    || log_err "grant_device_groups handed '${devgrp_calls:-nothing}' to usermod/groupadd (expected: render for gid 44, a new devkit-dev-999 for gid 999, nothing for gid 0 or a group the user already has)."
grep -qE '^grant_device_groups$' docker/entrypoint.sh \
    || log_err "docker/entrypoint.sh defines grant_device_groups but never calls it before the privilege drop."
rm -rf "$devgrp_probe"
ok "Device groups: the container user joins the group of every exposed GPU node before privileges drop."

# =============================================================================
# [dds-config] config/cyclonedds.xml must change something and say what it
#      changes: AllowMulticast=default was a no-op under a comment describing
#      the opposite, and nothing told a multi-interface host how to pin the
#      LAN interface — CycloneDDS picks one arbitrarily and discovery then
#      fails silently.
# =============================================================================
group
dds_multicast="$(python3 - <<'PYDDS' 2>/dev/null || echo 'parse failed'
import xml.etree.ElementTree as ET
ns = {'c': 'https://cdds.io/config'}
root = ET.parse('config/cyclonedds.xml').getroot()
el = root.find('.//c:General/c:AllowMulticast', ns)
print(el.text.strip() if el is not None and el.text else 'missing')
PYDDS
)"
case "$dds_multicast" in
    spdp|false|true) ;;
    *) log_err "cyclonedds.xml AllowMulticast is '${dds_multicast}': 'default' changes nothing, and the file must parse." ;;
esac
grep -q '<NetworkInterfaceAddress>' config/cyclonedds.xml && grep -q 'NetworkInterface name=' config/cyclonedds.xml \
    || log_err "cyclonedds.xml must show interface pinning for CycloneDDS 0.7-0.8 and 0.9+."
grep -qiE 'bridge' config/cyclonedds.xml && grep -qiE 'host|mirrored' config/cyclonedds.xml \
    || log_err "cyclonedds.xml's Peers comment does not say which network modes share the loopback it relies on."
ok "DDS config: AllowMulticast=${dds_multicast} takes effect, interface pinning is offered, the Peers comment names its network modes."

# =============================================================================
# [detector-cache] The cache write must be atomic and a failed probe fatal: a
#     partial cache is reused forever and every mount degrades silently.
# =============================================================================
# Run, in a probe tree: a detector input the detector refuses (a relative cache
# dir) must stop make with the named error and leave NO cache file behind — not
# a partial one, not a mktemp leftover; a good run leaves exactly one.
group
cache_probe="$(make_probe)"
cache_rc=0
cache_out="$(cd "$cache_probe" && env -u DOCKER_DEV_CACHE_DIR make -n bake-prod DOCKER_DEV_CACHE_DIR=relative/cache 2>&1)" || cache_rc=$?
{ [ "$cache_rc" -ne 0 ] && grep -q 'Host environment detection failed' <<< "$cache_out"; } \
    || log_err "a failed host probe does not stop make with 'Host environment detection failed' (rc ${cache_rc})."
[ -z "$(find "$cache_probe/.docker_cache" -name 'detected-env*' 2>/dev/null)" ] \
    || log_err "a failed host probe left a cache file behind ($(cd "$cache_probe/.docker_cache" && ls detected-env* | tr '\n' ' ')); the freshness guard would reuse it forever."
(cd "$cache_probe" && env -u DOCKER_DEV_CACHE_DIR make -n bake-prod) >/dev/null 2>&1 || true
[ "$(find "$cache_probe/.docker_cache" -name 'detected-env*' 2>/dev/null | wc -l)" -eq 1 ] \
    || log_err "a successful host probe did not leave exactly one detected-env*.mk (found: $(cd "$cache_probe/.docker_cache" 2>/dev/null && ls detected-env* 2>/dev/null | tr '\n' ' '))."
# …and the cache must still DESCRIBE this host. A copy of the checkout kept
# mounting the ORIGINAL directory as /workspace, and session-scoped paths (the
# X cookie, the ssh-agent socket) survived a re-login, so compose created
# root-owned directories at the dead paths.
cache_moved="$(cd "$(probe_dir)" && pwd -P)"
cp -R "$cache_probe/.docker_cache" "$cache_moved/" 2>/dev/null || true
cp Makefile "${ROOT_DIR}/.env.example" "$cache_moved/"
for cache_link in scripts config docker dependencies; do ln -s "${ROOT_DIR}/${cache_link}" "$cache_moved/${cache_link}"; done
# The cache must look FRESH to the mtime guard, or this probe proves nothing.
touch "$cache_moved/.docker_cache/"detected-env*.mk 2>/dev/null || true
# Two -e, not '\?': that quantifier is GNU BRE, and BSD sed read it as a
# literal '?' — the value came back empty on macOS and the assertion below
# blamed the cache for the suite's own regex.
cache_ws="$(cd "$cache_moved" && env -u DOCKER_DEV_CACHE_DIR make -pn build 2>/dev/null \
    | sed -n -e 's/^HOST_WORKSPACE_PATH := //p' -e 's/^HOST_WORKSPACE_PATH = //p' | head -n 1 || true)"
[ "$cache_ws" = "$cache_moved" ] \
    || log_err "a cache copied from another checkout is reused: HOST_WORKSPACE_PATH is '${cache_ws}', not '${cache_moved}' — the container would mount the old tree."
# A cache naming a path that has since disappeared (the X cookie and the
# ssh-agent socket are new at every login) must be re-probed, not reused.
( cd "$cache_moved" && env -u DOCKER_DEV_CACHE_DIR make -pn build ) >/dev/null 2>&1 || true
cache_file="$(find "$cache_moved/.docker_cache" -name 'detected-env*.mk' 2>/dev/null | head -n 1)"
if [ -n "$cache_file" ]; then
    sed -i.bak "s|^HOST_XAUTHORITY := .*|HOST_XAUTHORITY := ${cache_moved}/gone.xauth|" "$cache_file" && rm -f "${cache_file}.bak"
    touch "$cache_file"
    cache_dead="$(cd "$cache_moved" && env -u DOCKER_DEV_CACHE_DIR make -pn build 2>/dev/null | sed -n 's/^HOST_XAUTHORITY := //p' | head -n 1 || true)"
    [ "$cache_dead" != "${cache_moved}/gone.xauth" ] \
        || log_err "a cache naming a HOST_XAUTHORITY that no longer exists is reused; compose would re-create the dead path as a root-owned directory and X auth would be silently gone."
    # …and the same answer where sed is BSD's. The gate read both session paths
    # with one GNU-only '\|' alternation, so on macOS the list came back EMPTY,
    # the loop had nothing to test, and every dead path passed as fresh. A sed
    # that refuses GNU-only BRE, exactly as /usr/bin/sed on a Mac does.
    cache_bsd="$cache_moved/bsdsed"; mkdir -p "$cache_bsd"
    cat > "$cache_bsd/sed" <<'BSDSED'
#!/bin/sh
# BSD sed has no GNU BRE extensions: '\|', '\+' and '\?' are literal
# characters there, so an expression written with them matches nothing and
# prints nothing — quietly, with exit 0. That silence is the failure mode.
for arg in "$@"; do
    case "$arg" in
        *'\|'*|*'\+'*|*'\?'*) exit 0 ;;
    esac
done
BSDSED
    printf 'exec %s "$@"\n' "$(command -v sed)" >> "$cache_bsd/sed"; chmod +x "$cache_bsd/sed"
    sed -i.bak "s|^HOST_XAUTHORITY := .*|HOST_XAUTHORITY := ${cache_moved}/gone.xauth|" "$cache_file" && rm -f "${cache_file}.bak"
    touch "$cache_file"
    cache_bsd_out="$(cd "$cache_moved" && PATH="$cache_bsd:$PATH" env -u DOCKER_DEV_CACHE_DIR make -pn build 2>/dev/null || true)"
    cache_bsd_ws="$(sed -n 's/^HOST_WORKSPACE_PATH := //p' <<< "$cache_bsd_out" | head -n 1)"
    cache_bsd_dead="$(sed -n 's/^HOST_XAUTHORITY := //p' <<< "$cache_bsd_out" | head -n 1)"
    # Anti-vacuous: the run itself must have resolved this host, or an aborted
    # make would read as "re-probed".
    { [ "$cache_bsd_ws" = "$cache_moved" ] && [ "$cache_bsd_dead" != "${cache_moved}/gone.xauth" ]; } \
        || log_err "under BSD sed the freshness gate reuses a cache naming a dead session path (workspace '${cache_bsd_ws}', xauthority '${cache_bsd_dead}'); on macOS the X cookie and the ssh-agent socket were never re-probed."
else
    log_err "the moved-checkout probe produced no detected-env*.mk to test."
fi
# A probe speaks for itself, never for the repository. The copied .env.example
# used to carry the real COMPOSE_PROJECT_NAME, so on an adopted fork a probe was
# the developer's project: `make clean` found their running container and
# `make adopt` their volumes, both refused — correctly — and `make verify` could
# not be run with the stack up, which is when a developer runs it.
cache_ident="$(make_probe)"
cache_ident_name="$(cd "$cache_ident" && env -u DOCKER_DEV_CACHE_DIR make -pn help 2>/dev/null | sed -n 's/^COMPOSE_PROJECT_NAME = //p' | head -n 1)"
case "$cache_ident_name" in
    devkit-probe-*) ;;
    *) log_err "a probe tree resolves COMPOSE_PROJECT_NAME='${cache_ident_name}' instead of one of its own; on an adopted fork the destructive-path guards see the developer's containers and refuse." ;;
esac
rm -rf "$cache_ident"
# A cache the detector itself marked incomplete (the daemon was down when it
# ran) must be re-probed too, or one bad moment pins the project to the CPU
# profile forever.
if [ -n "$cache_file" ]; then
    printf 'DEVKIT_DETECT_INCOMPLETE := docker\n' >> "$cache_file"; touch "$cache_file"
    ( cd "$cache_moved" && env -u DOCKER_DEV_CACHE_DIR make -pn build ) >/dev/null 2>&1 || true
    ! grep -q '^DEVKIT_DETECT_INCOMPLETE :=' "$cache_file" 2>/dev/null \
        || log_err "a cache carrying DEVKIT_DETECT_INCOMPLETE is reused instead of re-probed; a probe taken while docker was down would pin the GPU profile forever."
fi
rm -rf "$cache_moved"
# ONE cache per tree: `export` hands every sub-make the detector inputs in its
# environment, so each keyed a hashed file of its own — `make setup` probed the
# host twice and its ide-config child could resolve a different GPU profile
# than the parent's `make status` read.
cache_sub="$(make_probe "${ROOT_DIR}/compose.yaml")"
mkdir -p "$cache_sub/.devcontainer"; printf '{ "service": "ros-cpu", "remoteUser": "user" }\n' > "$cache_sub/.devcontainer/devcontainer.json"
( cd "$cache_sub" && make setup ) >/dev/null 2>&1 || true
cache_sub_files="$(find "$cache_sub/.docker_cache" -name 'detected-env*.mk' 2>/dev/null | wc -l)"
[ "$cache_sub_files" -le 1 ] \
    || log_err "'make setup' leaves ${cache_sub_files} detector caches (a sub-make keyed its own); the two can disagree on the GPU profile."
# …and the file setup writes must name the project setup just created: make
# read the env files before .env existed, and the bare export handed the child
# the stale name, so setup's compose file and a later `make ide-config`
# disagreed on the project namespace.
cache_sub_name="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("name",""))' \
    "$cache_sub/.docker_cache/ide.compose.json" 2>/dev/null || true)"
cache_sub_env="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$cache_sub/.env" 2>/dev/null | tail -n 1)"
{ [ -z "$cache_sub_name" ] || [ "$cache_sub_name" = "$cache_sub_env" ]; } \
    || log_err "'make setup' wrote an IDE compose file for project '${cache_sub_name}' while .env says '${cache_sub_env}'; the two namespaces hold different containers and volumes."
rm -rf "$cache_sub"
# The mechanism, read from make's own expansion (the file COUNT depends on which
# inputs a given host exports): an inherited DEVKIT_DETECT_FILE must win, and
# the same path must be exported onward, or every sub-make probes for itself.
cache_inherit="$(cd "$cache_probe" && DEVKIT_DETECT_FILE=.docker_cache/inherited.mk make -pn help 2>/dev/null \
    | sed -n -e 's/^DETECTED_ENV_FILE := //p' -e 's/^DEVKIT_DETECT_FILE := //p' | sort -u | tr '\n' ' ')"
[ "$cache_inherit" = ".docker_cache/inherited.mk " ] \
    || log_err "an inherited DEVKIT_DETECT_FILE does not become this make's cache and its export (got: '${cache_inherit}'); each sub-make keys its own file."
# …and a probe that could not finish must not pin the IDE to its guess.
grep -q 'DEVKIT_DETECT_INCOMPLETE' <<< "$(awk '/^ide-config:$/{i=1} i{print} i && /^$/{exit}' Makefile)" \
    || log_err "ide-config writes the attach service even when host detection was incomplete; setup with docker down pinned VS Code to the wrong profile permanently."

# The .env include is written atomically and its failure is fatal: writing in
# place, a concurrent make read it empty and acted on the wrong compose project;
# an unwritable .docker_cache dropped every .env setting silently.
grep -q 'mv "$$tmp" "$(ENV_MK)"' Makefile \
    || log_err "Makefile writes $(ENV_MK) in place; a concurrent make reads it empty (the failure path is probed below)."
cache_ro="$(make_probe)"; printf 'COMPOSE_PROJECT_NAME=realproj\n' > "$cache_ro/.env"
mkdir -p "$cache_ro/.docker_cache"; chmod 555 "$cache_ro/.docker_cache"
cache_ro_rc=0; cache_ro_out="$( cd "$cache_ro" && make -n help 2>&1 )" || cache_ro_rc=$?
{ [ "$cache_ro_rc" -ne 0 ] && grep -qi 'docker_cache' <<< "$cache_ro_out"; } \
    || log_err "an unwritable .docker_cache does not stop make (rc ${cache_ro_rc}); every .env setting would be ignored in silence."
chmod 755 "$cache_ro/.docker_cache"; rm -rf "$cache_ro"
rm -rf "$cache_probe"
# `make status` is the diagnostic: it must report the wiring even when the
# preflight gate fails, because a broken docker is exactly when it is run. The
# gate still stops build/start.
cache_status="$(make_probe "${ROOT_DIR}/compose.yaml")"
mkdir -p "$cache_status/bin"
printf '#!/bin/sh\ncase "$1 $2" in "info --format") exit 1 ;; "info ") printf "Client:\\n"; exit 1 ;; esac\ncase "$1" in compose) echo 2.30.0 ;; buildx) echo v0.20.0 ;; esac\nexit 0\n' > "$cache_status/bin/docker"
chmod +x "$cache_status/bin/docker"
cache_status_out="$( cd "$cache_status" && PATH="$cache_status/bin:$probe_min_path" make status 2>&1 || true )"
grep -q 'Detected Host Wiring' <<< "$cache_status_out" \
    || log_err "'make status' prints no wiring when the docker daemon is down; that is the run it exists for."
rm -rf "$cache_status"

# The template revision must come from THIS tree: an extracted copy inside
# another git repository reported the enclosing project's commit as the kit's.
cache_outer="$(cd "$(probe_dir)" && pwd -P)"
( cd "$cache_outer" && git init -q . && git -c user.email=p@d -c user.name=p commit -q --allow-empty -m outer ) >/dev/null 2>&1
mkdir -p "$cache_outer/kit"; cp Makefile "${ROOT_DIR}/.env.example" "${ROOT_DIR}/VERSION" "$cache_outer/kit/"
for cache_link in scripts config docker dependencies; do ln -s "${ROOT_DIR}/${cache_link}" "$cache_outer/kit/${cache_link}"; done
cache_commit="$( cd "$cache_outer/kit" && make -pn help 2>/dev/null | sed -n 's/^DEVKIT_COMMIT := //p' | head -n 1 || true)"
[ -z "$cache_commit" ] \
    || log_err "an extracted template inside another repository reports that repository's commit ('${cache_commit}') as the template revision."
rm -rf "$cache_outer"
# A placeholder that could not be created must never be emitted as a mount
# source: compose mounts it and Docker creates a root-owned directory there.
cache_ro2="$(cd "$(probe_dir config scripts)" && pwd -P)"
# HOST_CACHE_DIR is derived from the workspace, so the workspace's own cache
# directory is what has to be unwritable.
mkdir -p "$cache_ro2/.docker_cache"; chmod 555 "$cache_ro2/.docker_cache"
cache_ro2_rc=0
( PATH="$probe_min_path" HOST_WORKSPACE_PATH="$cache_ro2" XAUTHORITY="$cache_ro2/absent" \
    bash scripts/check_env.sh --makefile ) >/dev/null 2>&1 || cache_ro2_rc=$?
[ "$cache_ro2_rc" -ne 0 ] \
    || log_err "check_env.sh emits a placeholder path it could not create; Docker turns it into a root-owned directory and X auth is silently gone."
chmod 755 "$cache_ro2/.docker_cache"; rm -rf "$cache_ro2"

# The suite itself must leave nothing behind: every probe lives under one
# per-run directory removed by the EXIT trap, on a clean run and on Ctrl-C
# alike. 45 stale probe directories had accumulated in /tmp before this.
# The mechanism itself, extracted and run once: a probe directory created in a
# COMMAND SUBSTITUTION (several groups do that) must still be gone when the
# script exits. No signal is sent here — `kill -INT $$` in a harness reaches
# the whole foreground process group, including this suite, whose own trap then
# removes the tree it is still using.
cache_tmp="$(mktemp -d "${DEVKIT_PROBE_ROOT}/tmpprobe.XXXXXX")"
{ sed -n '/^DEVKIT_PROBE_ROOT=/,/^}/p' scripts/verify_repo.sh
  sed -n '/^trap probe_cleanup EXIT INT TERM$/p' scripts/verify_repo.sh
  sed -n '/^probe_dir() {/,/^}/p' scripts/verify_repo.sh
  printf 'ROOT_DIR=%s\n' "$(printf %q "$ROOT_DIR")"
  echo 'd="$(cd "$(probe_dir config)" && pwd -P)"; : > "$d/marker"'
  echo 'exit 0'
} > "$cache_tmp/mech.sh"
( TMPDIR="$cache_tmp" bash "$cache_tmp/mech.sh" ) >/dev/null 2>&1 || true
cache_left="$(find "$cache_tmp" -mindepth 1 -maxdepth 1 -name 'devkit-run.*' 2>/dev/null | wc -l)"
[ "$cache_left" -eq 0 ] \
    || log_err "a probe directory created in a command substitution survives the run (${cache_left} left); 45 had accumulated in /tmp before the trap."
rm -rf "$cache_tmp"
ok "Host detection cache: a failed probe stops make, a moved checkout and dead session paths are re-probed, .env's include is atomic and fatal, and the suite leaves no temp files."

# =============================================================================
# [advertised-shortcuts] Every shortcut the help screen or MOTD names must
#      resolve in an interactive shell.
# =============================================================================
# The NAME column only, and per source: if one extraction collapses, the
# other must not quietly cover for it.
adv_names() { tr '/' '\n' | sed 's/\[.*//; s/<.*//' | tr -d ' ' | grep -E '^[a-z_][a-z_0-9]*$'; }
adv_help="$(sed -n 's/.*%-20s.*\\n" *"\([^"]*\)".*/\1/p' config/util_aliases.sh | adv_names || true)"
adv_motd="$(sed -n 's/^ *"\([a-z_0-9 /]*\)|.*/\1/p' scripts/show_welcome.sh | adv_names || true)"
[ "$(wc -w <<< "$adv_help")" -ge 20 ] \
    || log_err "Help-text shortcut extraction collapsed ($(wc -w <<< "$adv_help") names, expected ≥20) — did the printf format change?"
[ "$(wc -w <<< "$adv_motd")" -ge 5 ] \
    || log_err "MOTD shortcut extraction collapsed ($(wc -w <<< "$adv_motd") names, expected ≥5)."
advertised="$(printf '%s\n%s\n' "$adv_help" "$adv_motd" | sort -u | sed '/^$/d')"
defined="$(WORKSPACE_PATH="$ROOT_DIR" bash --norc -ic 'source config/util_aliases.sh >/dev/null 2>&1
    compgen -a; compgen -A function' 2>/dev/null | sort -u || true)"
undefined="$(comm -23 <(echo "$advertised") <(echo "$defined") | grep -vE '^(help|noetic|share)$' || true)"
if [ -z "$undefined" ]; then
    log_ok "Every advertised in-container shortcut resolves to an alias or function."
else
    log_err "Advertised but undefined shortcut(s): $(echo "$undefined" | tr '\n' ' ')"
fi

# =============================================================================
# [env-bridge] Runtime env must reach non-login shells (`make shell` = docker exec bash,
#      which reads /etc/bash.bashrc but never /etc/profile.d).
# =============================================================================
group
grep -q '__DEVKIT_ENV_BRIDGE' docker/entrypoint.sh || log_err "entrypoint.sh must bridge /etc/profile.d into /etc/bash.bashrc (interactive shells)."
# Non-interactive bash reads only $BASH_ENV — and it must NOT point at ~/.bashrc,
# whose stock "return if not interactive" guard discards everything after it.
grep -qE '^[^#]*BASH_ENV=/etc/devkit/shell-env.sh' docker/Dockerfile \
    || log_err "Dockerfile BASH_ENV must point at the guard-free hook (/etc/devkit/shell-env.sh), not ~/.bashrc."
grep -q 'DEVKIT_SHELL_ENV' docker/entrypoint.sh \
    || log_err "entrypoint.sh must generate the BASH_ENV hook for non-interactive shells."
# The image stages the rosdep cache as root; without seeding it, every non-root
# shell fails `mksync` with "rosdep has not been initialized".
grep -qE '^seed_rosdep_cache$' docker/entrypoint.sh \
    || log_err "entrypoint.sh must seed /opt/ros_cache into the container user's HOME."
# init_ros_env.sh is reached only through ~/.bashrc: its DDS settings must be
# persisted too, or scripted runs silently use a different RMW configuration.
grep -q 'devkit-ros.sh' docker/entrypoint.sh \
    || log_err "entrypoint.sh must persist ROS/DDS env (CYCLONEDDS_URI, RMW) for non-interactive shells."
# Structural parity: one file defines the environment for every shell flavour.
# Match the sourcing construct, not the filename: a comment mentioning
# init_bash.sh would satisfy a bare grep for the path.
grep -qE '\. +"\$\{WORKSPACE_PATH:-/workspace\}/config/init_bash\.sh"' docker/entrypoint.sh \
    || log_err "The shared shell hook must source config/init_bash.sh, or non-interactive shells lose ROS/venv/paths."
grep -q 'cat .*config/init_bash.sh >>' docker/Dockerfile \
    && log_err "Dockerfile must not bake a COPY of init_bash.sh into ~/.bashrc; point at the live hook instead."
# Shell-independent path: rc hooks reach bash only, so the entrypoint must also
# offer an exec-wrapper mode for bare binaries, sh and compose/k8s commands.
grep -qF '"--env"' docker/entrypoint.sh \
    || log_err "entrypoint.sh must provide '--env <cmd>' so non-bash processes get the DevKit environment."
# Pattern-exact on purpose: `make exec` probes the running image for --env support
# before using it, and a mis-quoted pattern (it was '"'"'"--env"'"'"' once) never
# matches, silently degrading every `make exec` to a plain bash shell.
# The probe `make exec` runs before using --env mode, lifted from the recipe and
# executed against the real entrypoint and a copy without the flag. Pinning the
# literal text missed the case that mattered: a mis-quoted pattern that matches
# nothing, which silently degrades every `make exec` to a plain bash shell.
bridge_probe="$(sed -n "s/.*docker exec \$\$CONTAINER \(grep -q '[^']*'\) \/entrypoint\.sh.*/\1/p" \
    <<< "$(make -n exec CMD=true 2>/dev/null || true)" | head -n 1)"
[ -n "$bridge_probe" ] || bridge_probe="$(grep -oE "grep -q '[^']*' /entrypoint\.sh" Makefile | head -n 1 | sed 's| /entrypoint\.sh||')"
if [ -n "$bridge_probe" ]; then
    bridge_env="$(probe_dir)"
    cp docker/entrypoint.sh "$bridge_env/with.sh"
    grep -vF '"--env"' docker/entrypoint.sh > "$bridge_env/without.sh"
    eval "$bridge_probe \"$bridge_env/with.sh\"" >/dev/null 2>&1 \
        || log_err "the probe 'make exec' runs before using --env mode does not match the entrypoint that HAS it; every exec would degrade to a plain bash shell."
    eval "$bridge_probe \"$bridge_env/without.sh\"" >/dev/null 2>&1 \
        && log_err "that same probe also matches an entrypoint WITHOUT --env; the fallback would never trigger."
    rm -rf "$bridge_env"
else
    log_err "'make exec' no longer probes /entrypoint.sh before using --env mode."
fi
# Behavioural: sourcing it without a terminal must be SILENT (no banner
# polluting script stdout) and must still resolve the environment.
noninteractive_out="$(cd "$ROOT_DIR" && WORKSPACE_PATH="$ROOT_DIR" bash -c 'source config/init_bash.sh' 2>/dev/null || true)"
noninteractive_marker="$(cd "$ROOT_DIR" && WORKSPACE_PATH="$ROOT_DIR" bash -c 'source config/init_bash.sh >/dev/null 2>&1; printf %s "${__DEVKIT_ENV_READY:-}"' 2>/dev/null || true)"
[ -n "$noninteractive_out" ] && log_err "config/init_bash.sh writes to stdout in a non-interactive shell (would corrupt scripted output)."
# Interactive but with no terminal — `docker exec … bash -ic '<cmd>'` — must stay
# silent too: the MOTD used to be reprinted over every scripted call's output.
motd_leak="$(bash --norc -ic "WORKSPACE_PATH='${ROOT_DIR}' source config/init_bash.sh; :" </dev/null 2>/dev/null | head -3 || true)"
[ -z "$motd_leak" ] || log_err "the MOTD prints in an interactive shell with no terminal; scripted 'bash -ic' output gets a banner."
[ -z "$noninteractive_marker" ] && log_err "config/init_bash.sh does not resolve the environment in a non-interactive shell."
# Functions live PER PROCESS: a child shell inherits the environment but not the
# definitions. With the readiness marker already exported, `make exec CMD='mksync'`
# reached a shell where the guard short-circuited and nothing was defined.
child_fns="$(__DEVKIT_ENV_READY="$ROOT_DIR" WORKSPACE_PATH="$ROOT_DIR" bash -c \
    'source config/init_bash.sh >/dev/null 2>&1
     for f in mksync cbuild mbuild hwcheck check_deps; do declare -F "$f" >/dev/null || echo "$f"; done' \
    2>/dev/null || true)"
[ -z "$child_fns" ] \
    || log_err "shell functions missing in a child shell ($(tr '\n' ' ' <<< "$child_fns")): 'make exec CMD=mksync' would fail."
# …and the ALIAS-shaped shortcuts too: `make exec CMD='h'` runs `bash -c`, where
# bash expands no aliases unless asked, so every one of them answered "command
# not found" on the path the docs call the default for automation.
child_alias="$(printf 'source "%s/config/init_bash.sh"\n' "$ROOT_DIR" > "$ROOT_DIR/.devkit-bashenv.$$" \
    && WORKSPACE_PATH="$ROOT_DIR" BASH_ENV="$ROOT_DIR/.devkit-bashenv.$$" bash -c 'type -t h; type -t sync_deps' 2>/dev/null | tr '\n' ' ' || true)"
rm -f "$ROOT_DIR/.devkit-bashenv.$$"
case "$child_alias" in
    *alias*|*function*) ;;
    *) log_err "alias shortcuts do not resolve in a non-interactive shell (got: '${child_alias:-nothing}'); 'make exec CMD=h' would fail." ;;
esac
# The entrypoint itself, run as this user in a probe workspace: it must reach
# the command, keep its boot log, and its --env mode must hand the command a
# resolved environment. The root-only parts (profile.d, bashrc bridge, the
# privilege drop) are what runtime-smoke in images-deep.yml exercises.
ep_probe="$(probe_dir config scripts)"
ep_rc=0
ep_out="$(cd "$ep_probe" && env -i PATH="$probe_min_path" HOME="$ep_probe" WORKSPACE_PATH="$ep_probe" GPU_MODE=cpu \
    bash "${ROOT_DIR}/docker/entrypoint.sh" sh -c 'echo "reached:$WORKSPACE_PATH"' 2>&1)" || ep_rc=$?
{ [ "$ep_rc" -eq 0 ] && grep -qF "reached:$ep_probe" <<< "$ep_out"; } \
    || log_err "docker/entrypoint.sh does not reach its command as a non-root user (rc ${ep_rc}): ${ep_out##*$'\n'}"
grep -q '\[Entrypoint\]' "$ep_probe/log/entrypoint.log" 2>/dev/null \
    || log_err "the entrypoint keeps no boot log under log/entrypoint.log; a post-mortem has nothing once docker logs are gone."
[ -s "$ep_probe/.gpu_env.sh" ] \
    || log_err "a boot with GPU_MODE=cpu did not persist ~/.gpu_env.sh; docker exec shells would lose the GPU settings."
ep_env="$(cd "$ep_probe" && env -i PATH="$probe_min_path" HOME="$ep_probe" WORKSPACE_PATH="$ep_probe" \
    bash "${ROOT_DIR}/docker/entrypoint.sh" --env sh -c 'echo "$WS_ROOT"' 2>/dev/null || true)"
# LOG_FILE is the entrypoint's OWN boot log: compose passes the name through for
# every service, so it arrived already exported and every user shell then logged
# into root's file, printing "Permission denied" after each line.
ep_leak="$(cd "$ep_probe" && env -i PATH="$probe_min_path" HOME="$ep_probe" WORKSPACE_PATH="$ep_probe" LOG_FILE=log/entrypoint.log \
    bash "${ROOT_DIR}/docker/entrypoint.sh" sh -c 'echo "[${LOG_FILE-unset}]"' 2>/dev/null | tail -n 1)"
[ "$ep_leak" = '[unset]' ] \
    || log_err "the entrypoint hands LOG_FILE=${ep_leak} to the command; every user shell would append to root's boot log."
# …and the file half of the logger never speaks, whatever the path is worth.
ep_noise="$( LOG_FILE=/proc/devkit-nonexistent/x.log bash -c 'source scripts/util_logging.sh; log_info probe' 2>&1 >/dev/null )"
[ -z "$ep_noise" ] \
    || log_err "an unwritable LOG_FILE makes every log line print '${ep_noise}'."
[ "$ep_env" = "$ep_probe" ] \
    || log_err "'/entrypoint.sh --env <cmd>' hands the command no resolved environment (WS_ROOT='${ep_env}')."
# The first-run clone changes hands ENTIRELY. src/thirdparty is tracked, so the
# bind mount hands it over already user-owned and the ownership shortcut in
# sync_owner_if_root then skipped everything cloned beneath it.
if docker_live; then
    ep_own="$(probe_dir)"; mkdir -p "$ep_own/ws/src/thirdparty" "$ep_own/ws/dependencies" "$ep_own/ws/bin"
    for ep_copy in config scripts docker; do cp -R "${ROOT_DIR}/${ep_copy}" "$ep_own/ws/${ep_copy}"; done
    : > "$ep_own/ws/src/thirdparty/.gitkeep"
    printf 'repositories:\n  a: {type: git, url: https://example.invalid/a.git, version: %s}\n' \
        "0123456789abcdef0123456789abcdef01234567" > "$ep_own/ws/dependencies/dependencies.repos"
    # vcs is called as `vcs import <dir>`: the clone lands under $2.
    printf '#!/bin/sh\nmkdir -p "$2/cloned/.git"\n' > "$ep_own/ws/bin/vcs"; chmod +x "$ep_own/ws/bin/vcs"
    # …and the tree goes back to THIS user before the probe ends: the container
    # writes as root and hands files to uid 1000, so on a host whose uid is
    # anything else (the CI runner is 1001) the cleanup could not unlink them
    # and every run left a root-owned probe directory behind.
    ep_owner="$(docker run --rm -v "$ep_own/ws:/workspace" -w /workspace -e CONTAINER_USER=user -e WORKSPACE_PATH=/workspace \
        -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
        -e PATH=/workspace/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/sbin:/usr/bin:/bin --entrypoint bash ubuntu:22.04 \
        -c 'useradd -m -u 1000 user 2>/dev/null; bash docker/entrypoint.sh sh -c "echo OWNER=\$(stat -c %U /workspace/src/thirdparty/cloned)"
            chown -R "$HOST_UID:$HOST_GID" /workspace 2>/dev/null || true' 2>/dev/null \
        | sed -n 's/^OWNER=//p' | tail -n 1 || true)"
    [ "$ep_owner" = user ] \
        || log_err "after the first-run sync the cloned tree is owned by '${ep_owner:-nothing}' (expected user); neither the container user nor the host could write it."
    rm -rf "$ep_own"
fi
# The GPU settings reach a `docker exec` shell through /etc/profile.d, not
# through the caller's HOME: the probe above runs as this user, so it can only
# see its own file. Assert the real delivery path in a container.
if docker_live; then
    ep_gpu="$(docker run --rm -v "${ROOT_DIR}:/w:ro" --entrypoint bash ubuntu:22.04 -c '
        cp -R /w/config /w/scripts /w/docker /tmp/kit 2>/dev/null || { mkdir -p /tmp/kit; cp -R /w/config /w/scripts /w/docker /tmp/kit/; }
        cd /tmp/kit 2>/dev/null || cd /tmp
        useradd -m -u 1000 user 2>/dev/null
        WORKSPACE_PATH=/tmp/kit GPU_MODE=cpu CONTAINER_USER=user bash docker/entrypoint.sh \
            sh -c "test -f /etc/profile.d/devkit-gpu.sh && sh -lc \"echo DELIVERED=\\\$LIBGL_ALWAYS_SOFTWARE\""' 2>/dev/null \
        | sed -n 's/^DELIVERED=//p' | tail -n 1 || true)"
    [ "$ep_gpu" = 1 ] \
        || log_err "a login shell in the container does not receive the GPU settings through /etc/profile.d (got: '${ep_gpu:-nothing}'); 'docker exec' sessions would render in software without knowing."
fi
rm -rf "$ep_probe"
ok "Runtime env reaches login, interactive and non-interactive shells; the entrypoint boots, logs, hands the sync over and wraps a command as a user."

# =============================================================================
# [ros-distro-set] Ubuntu, Python and the repository family travel together.
# =============================================================================
group
while read -r distro expected; do
    actual="$(bash scripts/util_apt_helper.sh ros-platform "$distro")" || actual=""
    [ "$actual" = "$expected" ] \
        || log_err "$distro resolves to '${actual}', expected '${expected}'."
done <<'ROS_PLATFORMS'
noetic focal 20.04 3.8 ros
foxy focal 20.04 3.8 ros2
humble jammy 22.04 3.10 ros2
iron jammy 22.04 3.10 ros2
jazzy noble 24.04 3.12 ros2
kilted noble 24.04 3.12 ros2
lyrical resolute 26.04 3.14 ros2
rolling resolute 26.04 3.14 ros2
ROS_PLATFORMS
rc=0
bash scripts/util_apt_helper.sh ros-platform galactic >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || log_err "The ROS platform lookup accepts an unknown distro."

# Two inputs that used to pass and break much later: a relative WORKSPACE_PATH
# (compose renders working_dir: ws and only the container start complains) and
# an unknown distro with a pinned BASE_IMAGE, where the interpreter silently
# defaulted to 3.10 and the venv imported neither rclpy nor rospy.
distro_reject() {   # distro_reject <label> <env…>
    local label="$1"; shift
    local rc=0
    ( env "$@" DEVKIT_ENV_FILE=/dev/null DEVKIT_ENV_DEFAULTS=/dev/null \
        bash scripts/check_env.sh --makefile ) >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] \
        || log_err "check_env.sh accepts ${label}; the failure surfaces only when the container starts."
}
distro_reject "a relative WORKSPACE_PATH" WORKSPACE_PATH=relative/ws
# The pin warning compares RELEASES: 'ubuntu:jammy' IS 22.04 and warned falsely,
# while a same-number tag of another image passed on the digits alone.
for distro_pin in "ubuntu:22.04 0" "ubuntu:jammy 0" "ubuntu:22.04@sha256:aa 0" "ubuntu:jammy-20260101 0" "ubuntu:24.04 1" "ubuntu:20.04 1"; do
    set -- $distro_pin
    distro_warns="$( env ROS_DISTRO=humble BASE_IMAGE="$1" DEVKIT_ENV_FILE=/dev/null DEVKIT_ENV_DEFAULTS=/dev/null \
        bash scripts/check_env.sh --makefile 2>&1 >/dev/null | grep -c 'expects ubuntu' || true )"
    [ "$distro_warns" = "$2" ] \
        || log_err "BASE_IMAGE=$1 with humble warns ${distro_warns} time(s), expected $2."
done
distro_reject "an unknown distro with a pinned BASE_IMAGE and no UV_PYTHON" ROS_DISTRO=galactic BASE_IMAGE=ubuntu:22.04
( env ROS_DISTRO=galactic BASE_IMAGE=ubuntu:22.04 UV_PYTHON=3.10 DEVKIT_ENV_FILE=/dev/null DEVKIT_ENV_DEFAULTS=/dev/null \
    bash scripts/check_env.sh --makefile ) >/dev/null 2>&1 \
    || log_err "an unknown distro with BOTH BASE_IMAGE and UV_PYTHON given is refused; that is the documented escape hatch."

# The pairing must be DERIVED end to end: changing ROS_DISTRO alone has to move
# the Ubuntu release with it. Probed through the REAL .env.example, so a
# BASE_IMAGE pinned in the committed layer — which would silently override the
# derivation for every local override — fails here rather than at apt.
distro_probe="$(probe_dir)"
printf 'ROS_DISTRO=foxy\n' > "$distro_probe/.env"
# Upstream reads the shipped .env.example, where no BASE_IMAGE may be pinned; a
# fork pins one deliberately (DEPLOY.md), so there the derivation is probed on
# its own defaults file.
distro_defaults="${ROOT_DIR}/.env.example"
upstream_checks || { printf 'ROS_DISTRO=humble\n' > "$distro_probe/defaults"; distro_defaults="$distro_probe/defaults"; }
distro_base="$( unset ROS_DISTRO BASE_IMAGE
    DEVKIT_ENV_FILE="$distro_probe/.env" DEVKIT_ENV_DEFAULTS="$distro_defaults" \
    bash scripts/check_env.sh --makefile 2>/dev/null | sed -n 's/^BASE_IMAGE := //p' || true )"
rm -rf "$distro_probe"
[ "$distro_base" = "ubuntu:20.04" ] \
    || log_err "ROS_DISTRO alone does not decide the base image (foxy gave '${distro_base}', expected ubuntu:20.04) — is BASE_IMAGE pinned in .env.example?"

# …and the interpreter must move WITH it. apt puts rclpy/rospy in the system
# Python, so a venv on any other version imports neither — a failure that shows
# up only when the first ROS import runs, long after a green build.
for distro_pair in "noetic 3.8" "humble 3.10" "jazzy 3.12" "lyrical 3.14" "rolling 3.14"; do
    set -- $distro_pair
    distro_probe="$(probe_dir)"
    printf 'ROS_DISTRO=%s\n' "$1" > "$distro_probe/.env"
    distro_py="$( unset ROS_DISTRO BASE_IMAGE UV_PYTHON
        DEVKIT_ENV_FILE="$distro_probe/.env" DEVKIT_ENV_DEFAULTS="${ROOT_DIR}/.env.example" \
        bash scripts/check_env.sh --makefile 2>/dev/null | sed -n 's/^UV_PYTHON := //p' || true )"
    rm -rf "$distro_probe"
    [ "$distro_py" = "$2" ] \
        || log_err "ROS_DISTRO=$1 resolves UV_PYTHON to '${distro_py}', not $2; the venv could not import the apt-installed rclpy/rospy."
done
# …and a distro in neither list must be REFUSED, not handed a default base: a
# catch-all here builds foxy on 22.04 and only fails much later, at apt.
rc=0; distro_probe="$(probe_dir)"
printf 'ROS_DISTRO=devkit-bogus-distro\n' > "$distro_probe/.env"
( unset ROS_DISTRO BASE_IMAGE; DEVKIT_ENV_FILE="$distro_probe/.env" \
    bash scripts/check_env.sh --makefile >/dev/null 2>&1 ) || rc=$?
rm -rf "$distro_probe"
[ "$rc" -ne 0 ] \
    || log_err "check_env.sh accepts an unknown ROS_DISTRO and picks a base image for it; the image would build on the wrong Ubuntu."
grep -rqE 'melodic|kinetic' Makefile scripts config docker --exclude=verify_repo.sh --exclude-dir=verify \
    && log_err "a pre-20.04 ROS 1 name (melodic/kinetic) is back in the code; only noetic is ROS 1 here."
# Both places a reader looks: the badge and the support-matrix row.
! upstream_checks || { grep -qiE 'badge/ROS-.*noetic.*legacy' README.md && grep -qiE '^\|.*noetic.*레거시' README.md; } \
    || log_err "README does not mark ROS 1 noetic as the legacy tier in both the badge and the support matrix."
ok "Every supported ROS distro has a base image, an unknown one is refused, and ROS 1 is noetic only, marked legacy (8 distros)."

# =============================================================================
# [host-identity] The container account must survive a base image that already
#      uses the requested gid, group name or user name. macOS hosts (501:20)
#      and a CONTAINER_USER matching a base-image account both land here.
# =============================================================================
group
# The REAL Dockerfile block, run against stand-ins for shadow-utils. The bug was
# in the decision logic — getent matches a GID, groupadd ALSO matches a NAME, so
# a free gid with a taken name aborted the build with a raw groupadd error.
# images.yml runs this same block against the real tools in a real build.
identity_probe="$(probe_dir)"
# Join the continuations as docker build does; stripping the backslashes would
# leave a line starting with '||' and the probe would die of a syntax error.
sed -n '/^RUN test "\$USER_UID" -ge 500/,/^    else useradd/p' docker/Dockerfile \
    | sed -e '1s/^RUN //' -e :a -e '/\\$/N; s/\\\n//; ta' > "$identity_probe/block.sh"
grep -q 'useradd' "$identity_probe/block.sh" \
    || log_err "verify_repo.sh can no longer find the user/group block in docker/Dockerfile."

# Flat "id:name" files stand in for /etc/passwd and /etc/group.
cat > "$identity_probe/stub" <<'STUB'
#!/bin/sh
case "${0##*/}" in
    getent) grep -qE "^$2:|:$2\$" "$STUB_DB/$1" 2>/dev/null || exit 2
            grep -E "^$2:|:$2\$" "$STUB_DB/$1" | head -1 | awk -F: '{print $2":x:"$1}' ;;
    groupadd) grep -qE ":$3\$" "$STUB_DB/group" && exit 9   # real groupadd: name taken
              echo "$2:$3" >> "$STUB_DB/group" ;;
    useradd)  echo "$2:$8" >> "$STUB_DB/passwd" ;;
    usermod)  if [ "$1" = "--login" ]; then
                  sed "s/:$6\$/:$2/" "$STUB_DB/passwd" > "$STUB_DB/passwd.tmp" \
                      && mv "$STUB_DB/passwd.tmp" "$STUB_DB/passwd"
              fi ;;
    id) if [ "$1" = "-u" ]; then grep -E ":$2\$" "$STUB_DB/passwd" | cut -d: -f1
        else grep -qE ":$1\$" "$STUB_DB/passwd"; fi ;;
esac
STUB
chmod +x "$identity_probe/stub"
for tool in getent groupadd useradd usermod id; do ln -sf stub "$identity_probe/$tool"; done

# Each case: <label> <preseeded passwd> <preseeded group> <user> <uid> <gid> <expected rc>
run_identity_case() {
    printf '%s\n' "$2" > "$identity_probe/passwd"; printf '%s\n' "$3" > "$identity_probe/group"
    local rc=0
    ( PATH="$identity_probe:$PATH" STUB_DB="$identity_probe" \
      CONTAINER_USER="$4" USER_UID="$5" USER_GID="$6" sh "$identity_probe/block.sh" ) >/dev/null 2>&1 || rc=$?
    [ "$rc" = "$7" ] || log_err "docker/Dockerfile: ${1} exits ${rc}, expected ${7}."
}
# A group NAME taken at another gid is cosmetic — bind-mount ownership is
# numeric — so the build must fall back to another name, not abort.
run_identity_case "a group name taken at another gid" "" "1500:user" user 1001 1001 0
# A CONTAINER_USER taken at another uid cannot be honoured; renumbering a
# base-image account would orphan its files, so it must fail and say why.
run_identity_case "a user name taken at another uid" "1000:ubuntu" "1000:ubuntu" ubuntu 1001 1001 2
run_identity_case "both requested uid and name already taken" $'1000:ubuntu\n1001:user' "1000:ubuntu" user 1000 1000 2
# The everyday paths must still work: a fresh account, and macOS 501:20 where
# gid 20 already exists as dialout.
run_identity_case "a fresh account" "" "" user 1001 1001 0
run_identity_case "a macOS host (501:20)" "" "20:dialout" user 501 20 0
rm -rf "$identity_probe"
ok "The container account survives a taken gid, group name or user name (4 host shapes)."

# =============================================================================
# [ide-service] `make start` and the devcontainer must open the SAME service.
#      They agree only because both resolve through RESOLVE_SVC_MODE and
#      `make ide-config` writes the answer into devcontainer.json.
# =============================================================================
group
# Both entry points must keep resolving through the one macro; a hand-rolled
# copy in either is how the editor and the CLI drift onto different services.
for ide_target in start ide-config; do
    awk -v t="^${ide_target}:" '$0 ~ t {inside=1; next} /^[a-z]/ && inside {exit} inside && /RESOLVE_SVC_MODE/ {found=1} END {exit found ? 0 : 1}' Makefile \
        || log_err "Makefile: '${ide_target}' no longer resolves the service through RESOLVE_SVC_MODE; the editor and the CLI can now open different containers."
done

# The REAL rewrite from the recipe, run against the REAL devcontainer.json: a
# drifted key format or sed expression leaves the editor on a stale service and
# says nothing, because mv still succeeds.
# '|| true': an empty result is the finding here, and a bare substitution under
# 'set -e' would abort the suite instead of reporting it.
ide_sed="$(awk '/sed -E .*"service"/,/> "\$\$DC.tmp"/' Makefile \
    | awk '{ sub(/\\$/, ""); printf "%s", $0 } END { printf "\n" }' \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]][[:space:]]*/ /g' -e 's/ && *$//' -e 's/\$\$/$/g' || true)"
[ -n "$ide_sed" ] \
    || log_err "Makefile: the ide-config recipe no longer rewrites a \"service\" key; VS Code would keep attaching to the committed default."
ide_probe="$(probe_dir)"
cp .devcontainer/devcontainer.json "$ide_probe/dc.json"
ide_sed="${ide_sed//\$(CONTAINER_USER)/devkit-probe-user}"
( DC="$ide_probe/dc.json" TARGET_SVC="basic-nvidia"; eval "$ide_sed" ) >/dev/null 2>&1 || true
grep -q '"service"[[:space:]]*:[[:space:]]*"basic-nvidia"' "$ide_probe/dc.json.tmp" 2>/dev/null \
    || log_err "make ide-config no longer rewrites \"service\" in .devcontainer/devcontainer.json; VS Code would keep attaching to the committed default."
# …and the account too. compose creates CONTAINER_USER from .env, but
# remoteUser reads the EDITOR's environment — rename the user and VS Code
# attaches as someone the container does not have.
grep -q '"remoteUser"[[:space:]]*:[[:space:]]*"devkit-probe-user"' "$ide_probe/dc.json.tmp" 2>/dev/null \
    || log_err "make ide-config does not rewrite \"remoteUser\"; a CONTAINER_USER set in .env never reaches the editor."
rm -rf "$ide_probe"

# Every service the resolver can name must exist, and the committed default
# must be one of them — devcontainer.json is read before make ever runs.
ide_modes="$(grep -oE 'SVC_MODE=[a-z]+' Makefile | cut -d= -f2 | sort -u | tr '\n' ' ')"
[ "$(wc -w <<< "$ide_modes")" -ge 3 ] \
    || log_err "the GPU profiles could not be parsed out of RESOLVE_SVC_MODE (got '${ide_modes}')."
for ide_prefix in basic ros; do
    for ide_mode in $ide_modes; do
        grep -qE "^  ${ide_prefix}-${ide_mode}:" compose.yaml \
            || log_err "RESOLVE_SVC_MODE can select '${ide_prefix}-${ide_mode}', which compose.yaml does not define."
    done
done
# A host without compose (a SLURM submit node) has nothing to attach to:
# ide-config skips there, so `make setup` still finishes its other work.
ide_skip="$(make_probe)"; mkdir -p "$ide_skip/bin"
printf '#!/bin/sh\nexit 1\n' > "$ide_skip/bin/docker"; chmod +x "$ide_skip/bin/docker"
ide_skip_rc=0
ide_skip_out="$(cd "$ide_skip" && PATH="$ide_skip/bin:$probe_min_path" make ide-config 2>&1)" || ide_skip_rc=$?
{ [ "$ide_skip_rc" -eq 0 ] && grep -qi 'skipped' <<< "$ide_skip_out"; } \
    || log_err "make ide-config fails (rc ${ide_skip_rc}) where docker compose is unavailable, so 'make setup' dies on a submit node after doing its useful work."
rm -rf "$ide_skip"
ide_committed="$(sed -n 's/.*"service"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' .devcontainer/devcontainer.json)"
grep -qE "^  ${ide_committed}:" compose.yaml 2>/dev/null \
    || log_err ".devcontainer/devcontainer.json points at '${ide_committed}', which is not a service in compose.yaml."
ok "The editor and 'make start' resolve one service; ide-config rewrites it and every profile exists ($(wc -w <<< "$ide_modes") profiles)."
