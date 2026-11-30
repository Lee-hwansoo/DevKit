#!/bin/bash
# Sourced by scripts/verify_repo.sh.
# =============================================================================
# [host-prereqs] The host tools a workflow reaches for must be BOTH checked
#      before the build and written down. A tool missing from preflight fails
#      minutes later inside docker; one missing from the docs is a support
#      question. The two lists are held to each other here.
# =============================================================================
group
# The table preflight iterates is the source; the guide must name every entry.
hostdep_table="$(awk "/^HOST_REQUIRED='/,/'\$/" scripts/check_preflight.sh \
    | sed -e "s/^HOST_REQUIRED='//" -e "s/'\$//" | grep -v '^$' || true)"
hostdep_tools="$(cut -d'|' -f1 <<< "$hostdep_table")"
[ "$(wc -l <<< "$hostdep_tools")" -ge 4 ] \
    || log_err "check_preflight.sh no longer carries a HOST_REQUIRED table; the host prerequisites are unchecked."
for hostdep in $hostdep_tools; do
    [ -f docs/DEPENDENCIES.md ] || continue   # a fork may keep only its own docs
    grep -qF "**${hostdep}**" docs/DEPENDENCIES.md \
        || log_err "preflight requires '${hostdep}' but docs/DEPENDENCIES.md does not list it; a fresh host hits it as a surprise."
done
# The reverse, so the table cannot quietly shrink or demote an entry: the guide
# is the independent anchor. Rows whose outcome column says the build is
# blocked must be blocking in preflight too.
hostdep_documented="$(awk -F'|' '/preflight 차단/ {
        n = split($2, cell, /\*\*/)
        for (i = 2; i <= n; i += 2) if (cell[i] ~ /^[a-z0-9-]+$/) print cell[i]
    }' docs/DEPENDENCIES.md 2>/dev/null || true)"
{ [ -n "$hostdep_documented" ] || [ ! -f docs/DEPENDENCIES.md ]; } \
    || log_err "docs/DEPENDENCIES.md lists no blocking host prerequisite; the table or its wording changed and the check went blind."
for hostdep in $hostdep_documented; do
    grep -qE "^${hostdep}\|yes\|" <<< "$hostdep_table" \
        || log_err "docs/DEPENDENCIES.md calls '${hostdep}' blocking, but check_preflight.sh does not enforce it as such."
done
# …and each blocking entry must actually block. A symlink farm holding only
# what the script itself needs, minus the tool under test: a table nobody
# iterates checks nothing.
hostdep_probe="$(probe_dir)"
probe_farm "$hostdep_probe/bin" $hostdep_tools docker >/dev/null
while IFS='|' read -r hostdep_tool hostdep_block _; do
    [ "$hostdep_block" = yes ] || continue
    [ -e "$hostdep_probe/bin/$hostdep_tool" ] || continue   # absent here anyway
    mv "$hostdep_probe/bin/$hostdep_tool" "$hostdep_probe/${hostdep_tool}.hidden"
    # One run, both answers: this script probes docker three ways and costs
    # ~290 ms, so paying for it twice per tool was the suite's largest waste.
    hostdep_rc=0
    hostdep_out="$( PATH="$hostdep_probe/bin" bash scripts/check_preflight.sh 2>&1 )" || hostdep_rc=$?
    mv "$hostdep_probe/${hostdep_tool}.hidden" "$hostdep_probe/bin/$hostdep_tool"
    grep -qF "$hostdep_tool" <<< "$hostdep_out" \
        || log_err "check_preflight.sh says nothing when '${hostdep_tool}' is missing; the build fails minutes later instead."
    [ "$hostdep_rc" -ne 0 ] \
        || log_err "check_preflight.sh exits 0 without '${hostdep_tool}', which it calls blocking."
done <<< "$hostdep_table"
# The one prerequisite that is not a tool: a read-only checkout produced ~20
# contract failures that each blamed the code instead of the mount.
hostdep_ro="$(cd "$(probe_dir config scripts)" && pwd -P)"
chmod 555 "$hostdep_ro"
hostdep_ro_out="$( cd "$hostdep_ro" && PATH="$probe_min_path" bash "${ROOT_DIR}/scripts/check_preflight.sh" 2>&1 || true )"
chmod 755 "$hostdep_ro"
grep -q 'not writable' <<< "$hostdep_ro_out" \
    || log_err "check_preflight.sh accepts a read-only workspace, where every detection cache and placeholder write fails."
rm -rf "$hostdep_ro"
# The GitHub Actions switch. Its truth lives on GitHub, so `make ci` reads it
# through gh and ci-on/ci-off write it — every workflow file, both directions,
# a refusal with the install hint when gh is missing, and the same one-line
# state in `make status`. Against a stub gh that records its argv; "no gh" is
# the farm above with gh taken out.
ci_probe="$(probe_dir .github scripts config docker dependencies)"
cp Makefile "${ROOT_DIR}/.env.example" "$ci_probe/"; mkdir -p "$ci_probe/bin"
# A gh that answers the way GitHub does: workflows are addressed by id or name,
# and enable/disable returns 403 when the state already holds. The old stub
# always succeeded, which is why nobody noticed that one 403 aborted the loop
# and left the rest of the workflows untouched.
cat > "$ci_probe/bin/gh" <<'CIGH'
#!/bin/sh
STATE="$(dirname "$0")/../state"
[ -f "$STATE" ] || printf 'verify\tactive\t1\nimages\tdisabled_manually\t2\nproject\tactive\t3\n' > "$STATE"
case "$1 $2" in
  "workflow list") cat "$STATE" ;;
  "workflow enable"|"workflow disable")
      echo "$2 $3" >> "$(dirname "$0")/../gh.log"
      want=$([ "$2" = enable ] && echo active || echo disabled_manually)
      row=$(awk -F'\t' -v k="${3%.yml}" '$1==k || $3==k {print; exit}' "$STATE")
      [ -n "$row" ] || { echo "could not find any workflow named \"$3\"" >&2; exit 1; }
      case "$(printf '%s' "$row" | cut -f2)" in
        "$want"*) echo "HTTP 403: Unable to $2 a workflow that is not $want." >&2; exit 1 ;;
      esac
      awk -F'\t' -v k="${3%.yml}" -v w="$want" 'BEGIN{OFS="\t"} {if($1==k || $3==k)$2=w; print}' "$STATE" > "$STATE.t" && mv "$STATE.t" "$STATE"
      ;;
esac
exit 0
CIGH
chmod +x "$ci_probe/bin/gh"
ci_run() {   # ci_run <target> → "<rc> <switch calls made>"
    local rc=0
    : > "$ci_probe/gh.log"
    ( cd "$ci_probe" && PATH="$ci_probe/bin:$probe_min_path" make "$1" ) >/dev/null 2>&1 || rc=$?
    printf '%s %s' "$rc" "$(sort "$ci_probe/gh.log" 2>/dev/null | tr '\n' ' ')"
}
# From a MIXED state only the workflows that differ are switched — one already
# disabled must not be asked again, and must not abort the ones behind it.
ci_seen="$(ci_run ci-off)"
[ "$ci_seen" = "0 disable 1 disable 3 " ] \
    || log_err "'make ci-off' from a mixed state should disable only the two active workflows and exit 0 (got: '${ci_seen}')."
# …and running it again is a no-op that still succeeds: this is the failure a
# fork reported — 'HTTP 403: Unable to disable a workflow that is not active'.
ci_seen="$(ci_run ci-off)"
[ "$ci_seen" = "0 " ] \
    || log_err "'make ci-off' on an already-off repository must make no call and exit 0 (got: '${ci_seen}')."
ci_seen="$(ci_run ci-on)"
[ "$ci_seen" = "0 enable 1 enable 2 enable 3 " ] \
    || log_err "'make ci-on' must enable every disabled workflow and exit 0 (got: '${ci_seen}')."
ci_seen="$(ci_run ci-on)"
[ "$ci_seen" = "0 " ] \
    || log_err "'make ci-on' on an already-on repository must make no call and exit 0 (got: '${ci_seen}')."
printf 'verify\tactive\t1\nimages\tdisabled_manually\t2\nproject\tactive\t3\n' > "$ci_probe/state"
ci_state="$(cd "$ci_probe" && PATH="$ci_probe/bin:$probe_min_path" make ci 2>/dev/null || true)"
grep -q 'mixed (2/3 active)' <<< "$ci_state" && grep -q 'images.*disabled_manually' <<< "$ci_state" \
    || log_err "'make ci' does not report the summary and the per-workflow table gh returned (got: ${ci_state%%$'\n'*})."
rm -f "$hostdep_probe/bin/gh"
ci_nogh_rc=0
ci_nogh_out="$(cd "$ci_probe" && PATH="$hostdep_probe/bin" make ci-off 2>&1)" || ci_nogh_rc=$?
{ [ "$ci_nogh_rc" -ne 0 ] && grep -q 'cli.github.com' <<< "$ci_nogh_out"; } \
    || log_err "'make ci-off' without gh exits ${ci_nogh_rc} without pointing at the GitHub CLI install."
grep -q 'cli.github.com' <<< "$(cd "$ci_probe" && PATH="$hostdep_probe/bin" make ci 2>&1 || true)" \
    || log_err "'make ci' without gh does not say the state is unknown for want of the GitHub CLI."
awk '/^status:/{inside=1; next} inside && /^[^\t]/{inside=0} inside && /CI_STATE/{found=1} END{exit found ? 0 : 1}' Makefile \
    || log_err "'make status' no longer shows the GitHub Actions state (CI_STATE)."
rm -rf "$ci_probe"
rm -rf "$hostdep_probe"
# The NVIDIA runtime notice, ONE place: an explicit GPU_MODE=nvidia without the
# runtime must block, a detected GPU under auto must only warn (auto falls back
# to iGPU/CPU). A stub docker with no nvidia runtime answers every probe.
hostdep_gpu="$(probe_dir)"
# The stub answers what the code asks: `docker info --format …` (the runtime
# NAMES) and, like the real client, prints its Client block even when the
# daemon is gone. A stub that ignored --format returned nothing, and an
# emptiness test then read "daemon down" where a live daemon had answered.
printf '#!/bin/sh\ncase "$1" in info) echo "io.containerd.runc.v2 runc " ;; compose) echo 2.30.0 ;; buildx) echo v0.20.0 ;; esac\nexit 0\n' \
    > "$hostdep_gpu/docker"; chmod +x "$hostdep_gpu/docker"
hostdep_gpu_run() {   # hostdep_gpu_run <env…> → "<rc> <output>"
    local rc=0 out
    out="$( PATH="$hostdep_gpu:$probe_min_path" env "$@" bash scripts/check_preflight.sh 2>&1 )" || rc=$?
    printf '%s %s' "$rc" "$out"
}
hostdep_gpu_out="$(hostdep_gpu_run GPU_MODE=nvidia HAS_NVIDIA=true)"
{ [ "${hostdep_gpu_out%% *}" -ne 0 ] && grep -q 'nvidia-ctk' <<< "$hostdep_gpu_out"; } \
    || log_err "check_preflight.sh lets GPU_MODE=nvidia through without an NVIDIA runtime (rc ${hostdep_gpu_out%% *}); docker fails later with 'could not select device driver'."
hostdep_gpu_out="$(hostdep_gpu_run GPU_MODE=auto HAS_NVIDIA=true)"
{ [ "${hostdep_gpu_out%% *}" -eq 0 ] && grep -q 'nvidia-ctk' <<< "$hostdep_gpu_out"; } \
    || log_err "check_preflight.sh does not warn (rc ${hostdep_gpu_out%% *}) when the detector saw a GPU but docker has no NVIDIA runtime; the CPU fallback would be silent."
# The positive path: a runtime list that DOES carry nvidia must be accepted.
printf '#!/bin/sh\ncase "$1" in info) echo "io.containerd.runc.v2 nvidia runc " ;; compose) echo 2.30.0 ;; buildx) echo v0.20.0 ;; esac\nexit 0\n' \
    > "$hostdep_gpu/docker"
hostdep_gpu_out="$(hostdep_gpu_run GPU_MODE=nvidia HAS_NVIDIA=true)"
{ [ "${hostdep_gpu_out%% *}" -eq 0 ] && ! grep -q 'nvidia-ctk' <<< "$hostdep_gpu_out"; } \
    || log_err "check_preflight.sh rejects GPU_MODE=nvidia on a host whose docker DOES list the nvidia runtime (rc ${hostdep_gpu_out%% *})."
printf '#!/bin/sh\ncase "$1" in info) echo "io.containerd.runc.v2 runc " ;; compose) echo 2.30.0 ;; buildx) echo v0.20.0 ;; esac\nexit 0\n' \
    > "$hostdep_gpu/docker"
hostdep_gpu_out="$(hostdep_gpu_run GPU_MODE=auto HAS_NVIDIA=false)"
{ [ "${hostdep_gpu_out%% *}" -eq 0 ] && ! grep -q 'nvidia-ctk' <<< "$hostdep_gpu_out"; } \
    || log_err "check_preflight.sh mentions the NVIDIA runtime on a host with no NVIDIA GPU."
# A host merely NAMED nvidia has no runtime: the check reads the Runtimes list,
# not the word anywhere in `docker info`.
printf '#!/bin/sh\ncase "$1" in info) echo "io.containerd.runc.v2 runc " ;; compose) echo 2.30.0 ;; buildx) echo v0.20.0 ;; esac\nexit 0\n' \
    > "$hostdep_gpu/docker"
hostdep_gpu_out="$(hostdep_gpu_run GPU_MODE=nvidia HAS_NVIDIA=true)"
[ "${hostdep_gpu_out%% *}" -ne 0 ] \
    || log_err "check_preflight.sh accepts GPU_MODE=nvidia because the word 'nvidia' appears in docker info (the host's name); 'docker compose up' would fail with unknown runtime."
# …and an unreachable daemon is reported as such, not as a missing toolkit.
# Daemon down, exactly as the real client behaves: rc 1 with the Client block
# still on stdout, which is why an emptiness test on `docker info` was no
# liveness proxy at all.
# Measured against the real client: with the daemon down a BARE `docker info`
# still prints its 354-byte Client block (rc 1), while the templated form
# prints nothing at all. Both shapes here, so the code cannot pass by reading
# the wrong one.
printf '#!/bin/sh\ncase "$1 $2" in "info --format") exit 1 ;; "info ") printf "Client:\\n Version: 29.0\\n"; exit 1 ;; esac\ncase "$1" in compose) echo 2.30.0 ;; buildx) echo v0.20.0 ;; esac\nexit 0\n' \
    > "$hostdep_gpu/docker"
hostdep_gpu_out="$(hostdep_gpu_run GPU_MODE=nvidia HAS_NVIDIA=true)"
{ grep -q 'daemon is not reachable' <<< "$hostdep_gpu_out" && ! grep -q 'nvidia-ctk' <<< "$hostdep_gpu_out"; } \
    || log_err "with the docker daemon down, preflight blames the NVIDIA runtime instead of the daemon."
# …and the same notice on a host with NO `timeout` (macOS ships neither it nor
# gtimeout): wrapped in a bare `timeout`, the runtime probe failed with
# "command not found" and every Mac read that as "nothing to complain about".
# A farm holding what the script needs, minus the wall clock.
printf '#!/bin/sh\ncase "$1" in info) echo "io.containerd.runc.v2 runc " ;; compose) echo 2.30.0 ;; buildx) echo v0.20.0 ;; esac\nexit 0\n' \
    > "$hostdep_gpu/docker"
probe_farm "$hostdep_gpu/nt" $hostdep_tools >/dev/null
ln -sf "$hostdep_gpu/docker" "$hostdep_gpu/nt/docker"
rm -f "$hostdep_gpu/nt/timeout" "$hostdep_gpu/nt/gtimeout"
hostdep_nt_rc=0
hostdep_nt_out="$( PATH="$hostdep_gpu/nt" env GPU_MODE=nvidia HAS_NVIDIA=true bash scripts/check_preflight.sh 2>&1 )" || hostdep_nt_rc=$?
{ [ "$hostdep_nt_rc" -ne 0 ] && grep -q 'nvidia-ctk' <<< "$hostdep_nt_out"; } \
    || log_err "on a host with no 'timeout' the NVIDIA runtime check goes silent (rc ${hostdep_nt_rc}); GPU_MODE=nvidia then fails inside docker."
# The class, not just this call site: a bare `timeout` in either script the
# Makefile's read phase runs is the same defect on the next host without it.
hostdep_bare="$(grep -nE '^[^#]*[^_[:alnum:]]timeout +[0-9]' scripts/check_env.sh scripts/check_preflight.sh || true)"
[ -z "$hostdep_bare" ] \
    || log_err "a host-side script calls 'timeout' directly instead of devkit_timeout: $(cut -d: -f1,2 <<< "$hostdep_bare" | tr '\n' ' ')"
rm -rf "$hostdep_gpu"
# The detector reads the same two facts the same way. A driverless nvidia-smi is
# not a GPU, and a daemon that cannot answer must not be cached as "no runtime":
# every later run would silently pick the iGPU/CPU profile.
hostdep_det="$(probe_dir config scripts)"
printf '#!/bin/sh\n[ "$1" = "-L" ] && { echo "NVIDIA-SMI has failed" >&2; exit 9; }\nexit 0\n' > "$hostdep_det/nvidia-smi"
printf '#!/bin/sh\n[ "$1" = info ] && exit 1\nexit 0\n' > "$hostdep_det/docker"
# uname says Linux: the GPU and runtime probes live in check_env.sh's non-macOS
# branch, so on a Mac runner these assertions measured an empty branch and
# reported the code broken. Every other query goes to the real uname.
printf '#!/bin/sh\n[ "$1" = "-s" ] && { echo Linux; exit 0; }\nexec %s "$@"\n' "$(command -v uname)" > "$hostdep_det/uname"
chmod +x "$hostdep_det/nvidia-smi" "$hostdep_det/docker" "$hostdep_det/uname"
# Both call shapes: apptainer_bake.sh runs it with NO arguments and eval's the
# result, so an unbound $1 there breaks every direct bake.
( PATH="$hostdep_det:$probe_min_path" HOST_CACHE_DIR="$hostdep_det/cache" bash scripts/check_env.sh ) >/dev/null 2>&1 \
    || log_err "check_env.sh fails when called with no arguments; a direct 'scripts/apptainer_bake.sh' cannot resolve the host at all."
hostdep_det_out="$( PATH="$hostdep_det:$probe_min_path" HOST_CACHE_DIR="$hostdep_det/cache" bash scripts/check_env.sh --makefile 2>/dev/null || true )"
grep -qx 'HAS_NVIDIA := false' <<< "$hostdep_det_out" \
    || log_err "an nvidia-smi that cannot talk to the driver still sets HAS_NVIDIA := true; 'auto' would pick the nvidia profile and the container would not start."
printf '#!/bin/sh\n[ "$1" = "-L" ] && { echo "GPU 0: NVIDIA"; exit 0; }\nexit 0\n' > "$hostdep_det/nvidia-smi"
# A GPU present and the daemon down: `make check`/`status`/`setup` are exactly
# what a user runs then, so detection must ANSWER — and mark the answer
# incomplete, because caching "no NVIDIA runtime" would pin the project to the
# iGPU/CPU profile in silence. The Makefile treats such a cache as stale.
hostdep_det_rc=0
hostdep_det_out="$( PATH="$hostdep_det:$probe_min_path" HOST_CACHE_DIR="$hostdep_det/cache" bash scripts/check_env.sh --makefile 2>/dev/null )" || hostdep_det_rc=$?
{ [ "$hostdep_det_rc" -eq 0 ] && grep -q '^DEVKIT_DETECT_INCOMPLETE := ' <<< "$hostdep_det_out"; } \
    || log_err "with a GPU present and the docker daemon unreachable, detection exits ${hostdep_det_rc} or emits no DEVKIT_DETECT_INCOMPLETE marker; either the diagnostics die or a wrong GPU profile gets cached."
printf '#!/bin/sh\n[ "$1" = info ] && { echo "Name: nvidia-box"; exit 0; }\nexit 0\n' > "$hostdep_det/docker"
hostdep_det_out="$( PATH="$hostdep_det:$probe_min_path" HOST_CACHE_DIR="$hostdep_det/cache" bash scripts/check_env.sh --makefile 2>/dev/null || true )"
grep -qx 'HAS_TOOLKIT := false' <<< "$hostdep_det_out" \
    || log_err "the detector reads 'nvidia' anywhere in docker info as the container runtime; a host merely named nvidia-box resolved to the nvidia profile."
rm -rf "$hostdep_det"
# vcstool lives in the IMAGE; claiming it as a host prerequisite sends people
# installing it in the wrong place.
grep -q 'python3-vcstool' dependencies/apt_ros.txt \
    || log_err "python3-vcstool is no longer installed in the image, but docs/DEPENDENCIES.md says sync_deps runs there."
grep -qE '^[^#]*vcstool' scripts/check_preflight.sh \
    && log_err "check_preflight.sh requires vcstool on the host; it runs inside the container."
# These three change what the container shares with the host, and they ship ON.
# The comment above each must NAME it — a neighbour's paragraph is not an
# explanation, which is how they sat undocumented next to PRIVILEGED's four
# lines.
for hostdep_knob in NETWORK_MODE IPC_MODE ULIMIT_NOFILE; do
    awk -v k="^${hostdep_knob}=" -v n="${hostdep_knob}" '
        /^#/ { block = block $0 "\n"; next }
        $0 ~ k { exit index(block, n) ? 0 : 1 }
        { block = "" }' .env.example \
        || log_err "${hostdep_knob} ships enabled but the comment above it in .env.example never names it."
done
ok "Every blocking host prerequisite is both enforced by preflight and documented ($(wc -w <<< "$hostdep_tools") tools)."

# =============================================================================
# [macos-fallback] macOS has no CUDA and no DRI passthrough — Docker Desktop
#      runs a Linux VM. Every macOS host must resolve to cpu even when the
#      machine has a GPU and nvidia-smi happens to be on PATH, or compose picks
#      a profile whose devices do not exist and the container fails to start.
# =============================================================================
group
macos_probe="$(probe_dir)"
# A host that looks like macOS AND advertises an NVIDIA GPU: detection must
# believe the platform, not the tool that happens to be installed.
printf '#!/bin/sh\n[ "$1" = -s ] && { echo Darwin; exit 0; }\nexec /usr/bin/uname "$@"\n' \
    > "$macos_probe/uname"; chmod +x "$macos_probe/uname"
printf '#!/bin/sh\nexit 0\n' > "$macos_probe/nvidia-smi"; chmod +x "$macos_probe/nvidia-smi"
macos_env="$( PATH="$macos_probe:$PATH" bash scripts/check_env.sh --makefile 2>/dev/null || true )"
for macos_expect in 'IS_MACOS := true' 'HAS_NVIDIA := false' 'HAS_TOOLKIT := false' 'HAS_DRI := false'; do
    grep -qF -- "$macos_expect" <<< "$macos_env" \
        || log_err "on a macOS host check_env.sh does not emit '${macos_expect}'; compose would select a profile whose devices do not exist."
done
rm -rf "$macos_probe"
# …and those three flags must actually land on the cpu profile. The REAL
# resolver from the Makefile, so a change to the branch order is caught here
# rather than by a Mac user whose container will not start.
macos_resolver="$(sed -n '/^define RESOLVE_SVC_MODE/,/^endef/p' Makefile \
    | sed -e '1d' -e '$d' \
          -e 's/\$(HAS_NVIDIA)/false/g; s/\$(HAS_TOOLKIT)/false/g; s/\$(HAS_DRI)/false/g' \
          -e 's/\$(SERVICE_PREFIX)/ros/g' -e 's/\$\$/$/g' -e 's/ \\$//' || true)"
macos_svc="$( unset GPU_MODE; eval "$macos_resolver" >/dev/null 2>&1; printf '%s' "${TARGET_SVC:-}" )"
[ "$macos_svc" = "ros-cpu" ] \
    || log_err "a macOS host resolves to '${macos_svc:-<nothing>}', not ros-cpu; the selected profile requests devices macOS cannot pass through."
# …and the support matrix must say so, rather than letting a reader assume
# Metal/MPS works because the GPU section does not mention macOS.
! upstream_checks || grep -qiE 'macOS GPU.*(미지원|unsupported)' README.md \
    || log_err "README does not state that macOS GPU acceleration is unsupported (CPU fallback only)."
ok "A macOS host resolves to cpu even with nvidia-smi on PATH, and the README says Metal/MPS is unsupported."

# =============================================================================
# [bake-inputs] What a bake actually passes to docker build. ROS_DISTRO decides
#      BASE_IMAGE and UV_PYTHON inside check_env.sh, and a host `export` never
#      crosses into a build — both were silently lost on the bake path.
# =============================================================================
group
# Probe cache generation in an isolated tree; never delete the user's cache.
bake_cli="$(probe_dir)"
cp Makefile "${ROOT_DIR}/.env.example" "$bake_cli/"
for bake_link in scripts config docker dependencies; do
    [ -e "${ROOT_DIR}/${bake_link}" ] && ln -s "${ROOT_DIR}/${bake_link}" "$bake_cli/${bake_link}"
done
bake_cache="$bake_cli/.docker_cache/detected-env.mk"
for bake_target in bake-prod bake-dev help; do
    rm -f "$bake_cache"
    (cd "$bake_cli" && env -u ROS_DISTRO -u BASE_IMAGE -u UV_PYTHON \
        -u WORKSPACE_PATH -u DOCKER_DEV_CACHE_DIR \
        make -n "$bake_target") >/dev/null 2>&1 || true
    if [ "$bake_target" = help ]; then
        [ ! -f "$bake_cache" ] || log_err "make help must skip detection."
    else
        [ -f "$bake_cache" ] || log_err "make $bake_target must resolve its build inputs."
    fi
done

# The pin policy must travel as a BUILD ARG. Captured from a stub docker, so a
# host-only export — which is what the first attempt was — fails here.
bake_probe="$(probe_dir)"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/argv"\nexit 1\n' "$bake_probe" > "$bake_probe/docker"
printf '#!/bin/sh\nexit 0\n' > "$bake_probe/apptainer"
chmod +x "$bake_probe/docker" "$bake_probe/apptainer"
bake_arg_for() {   # bake_arg_for <mode> <key>
    rm -f "$bake_probe/argv"
    ( PATH="$bake_probe:$probe_min_path" bash scripts/apptainer_bake.sh --mode "$1" --env dev ) >/dev/null 2>&1 || true
    sed -n "s/^$2=//p" "$bake_probe/argv" 2>/dev/null | head -1
}
[ "$(bake_arg_for prod DEVKIT_REQUIRE_PINNED)" = "1" ] \
    || log_err "a prod bake does not pass DEVKIT_REQUIRE_PINNED=1 as a build arg; the sync inside the image reads the default and a release can float."
[ "$(bake_arg_for dev DEVKIT_REQUIRE_PINNED)" = "0" ] \
    || log_err "a dev bake forces pinned repos; a branch is a legitimate choice mid-development."
rm -rf "$bake_probe"
# EVERY stage that runs the sync must declare it — DERIVED, not named: the first
# attempt declared it on 'ros' alone, which the production builders do not
# inherit, so the release path never saw the policy and the check still passed.
# mksync calls setup_sync_deps.sh too, so both spellings count.
bake_missing="$(awk '
    /^FROM /                       { stage = $NF; next }
    /^ARG DEVKIT_REQUIRE_PINNED/   { declared[stage] = 1; next }
    /setup_sync_deps|mksync/       { if ($0 !~ /^#/) syncs[stage] = 1 }
    END { for (s in syncs) if (!declared[s]) printf "%s ", s }' docker/Dockerfile || true)"
[ -z "$bake_missing" ] \
    || log_err "docker/Dockerfile: stage(s) ${bake_missing}run the dependency sync without declaring ARG DEVKIT_REQUIRE_PINNED; BuildKit drops the build arg and a release can float."

# A .env written before ROS_DISTRO changed keeps the OLD pairing and wins. The
# pin is honoured (DEPLOY.md asks for digests) but must not be silent.
bake_warn="$(probe_dir)"
printf 'ROS_DISTRO=noetic\nBASE_IMAGE=ubuntu:22.04\nUV_PYTHON=3.10\n' > "$bake_warn/.env"
bake_msg="$( unset ROS_DISTRO BASE_IMAGE UV_PYTHON
    DEVKIT_ENV_FILE="$bake_warn/.env" DEVKIT_ENV_DEFAULTS="${ROOT_DIR}/.env.example" \
    bash scripts/check_env.sh --makefile 2>&1 >/dev/null || true )"
rm -rf "$bake_warn"
grep -q 'ubuntu:20.04' <<< "$bake_msg" \
    || log_err "a .env pinning BASE_IMAGE against its ROS_DISTRO produces no warning; the mismatch surfaces only when apt fails."
grep -q 'rclpy' <<< "$bake_msg" \
    || log_err "a .env pinning UV_PYTHON against its ROS_DISTRO produces no warning; the venv silently cannot import ROS."
# A COMMAND-LINE override must reach the detector too. make passes neither
# command-line nor environment variables into $(shell …), so this arrived as
# nothing and the pairing silently stayed on whatever .env said.
# In a probe tree: this repo's own .env may pin BASE_IMAGE deliberately (see
# the warning above), and the question here is whether the OVERRIDE arrives.
for bake_pair in "noetic ubuntu:20.04 3.8" "jazzy ubuntu:24.04 3.12"; do
    set -- $bake_pair
    # env -u: the Makefile exports everything to its recipes, so this script
    # already carries the repo's own BASE_IMAGE/UV_PYTHON and the inner make
    # would read them as environment overrides — exactly what is under test.
    # Upstream only: DEPLOY.md tells a release branch to pin BASE_IMAGE by
    # digest in .env.example, which by design overrides the derivation.
    upstream_checks || continue
    bake_db="$( cd "$bake_cli" && env -u ROS_DISTRO -u BASE_IMAGE -u UV_PYTHON \
        -u WORKSPACE_PATH -u DOCKER_DEV_CACHE_DIR \
        make -np bake-prod ROS_DISTRO="$1" 2>/dev/null || true )"
    bake_base="$(sed -n 's/^BASE_IMAGE := //p' <<< "$bake_db" | tail -1)"
    bake_py="$(sed -n 's/^UV_PYTHON := //p' <<< "$bake_db" | tail -1)"
    { [ "$bake_base" = "$2" ] && [ "$bake_py" = "$3" ]; } \
        || log_err "'make bake-prod ROS_DISTRO=$1' resolves ${bake_base:-<none>}/${bake_py:-<none>}, not $2/$3; the override never reaches check_env.sh."
done
for bake_distro in noetic jazzy; do
    bake_env_db="$(cd "$bake_cli" && env -u BASE_IMAGE -u UV_PYTHON ROS_DISTRO="$bake_distro" \
        make -np bake-prod 2>/dev/null || true)"
    grep -qx "ROS_DISTRO := $bake_distro" <<< "$bake_env_db" \
        || log_err "Environment ROS_DISTRO=$bake_distro was lost or reused a stale cache."
done
rm -rf "$bake_cli"
ok "A bake derives its base image and interpreter from ROS_DISTRO (.env or command line), carries the pin policy into the build, and warns on a stale .env."

# =============================================================================
# [path-settings] The paths a user sets must survive host detection. The
#      detector emitted its own defaults for WORKSPACE_PATH and the cache dir,
#      and the include that follows overwrote the .env answer with them — so the
#      cache compose mounted stopped being the one `clean-cache` deletes.
# =============================================================================
group
pathset_probe="$(make_probe)"
printf 'COMPOSE_PROJECT_NAME=myproject\nWORKSPACE_PATH=/devkit-probe-ws\nDOCKER_DEV_CACHE_DIR=%s/relocated\n' \
    "$pathset_probe" > "$pathset_probe/.env"
# A detector-running target, so the include order is the one under test.
pathset_db="$( cd "$pathset_probe" && env -u WORKSPACE_PATH -u DOCKER_DEV_CACHE_DIR \
    make -np bake-prod 2>/dev/null || true )"
pathset_value() { sed -n "s/^$1 := //p" <<< "$pathset_db" | tail -1; }
[ "$(pathset_value WORKSPACE_PATH)" = "/devkit-probe-ws" ] \
    || log_err "a WORKSPACE_PATH set in .env resolves to '$(pathset_value WORKSPACE_PATH)'; the detector's default overwrote it."
[ "$(pathset_value HOST_CACHE_DIR)" = "${pathset_probe}/relocated" ] \
    || log_err "DOCKER_DEV_CACHE_DIR in .env does not reach HOST_CACHE_DIR (got '$(pathset_value HOST_CACHE_DIR)'); compose would mount one cache and 'make clean-cache' delete another."
# …and a command-line override must win over both, with its own cache key.
pathset_cli="$( cd "$pathset_probe" && env -u WORKSPACE_PATH \
    make -np bake-prod WORKSPACE_PATH=/devkit-cli-ws 2>/dev/null || true )"
[ "$(sed -n 's/^WORKSPACE_PATH :\{0,1\}= //p' <<< "$pathset_cli" | tail -1)" = "/devkit-cli-ws" ] \
    || log_err "'make WORKSPACE_PATH=…' does not reach the detector; the override is lost behind .env."
# A command-line override must also reach the values the DETECTOR derives.
# make's own precedence hides this: WORKSPACE_PATH would look right in the
# database while HOST_CACHE_DIR was still computed from the old workspace.
pathset_derived="$( cd "$pathset_probe" && env -u DOCKER_DEV_CACHE_DIR \
    make -np bake-prod "DOCKER_DEV_CACHE_DIR=$pathset_probe/cli-cache" 2>/dev/null || true )"
[ "$(sed -n 's/^HOST_CACHE_DIR := //p' <<< "$pathset_derived" | tail -1)" = "${pathset_probe}/cli-cache" ] \
    || log_err "'make DOCKER_DEV_CACHE_DIR=…' never reaches the detector, so HOST_CACHE_DIR keeps the old location while compose mounts the new one."
rm -rf "$pathset_probe"
ok "Workspace and cache paths set in .env or on the command line survive host detection."

# =============================================================================
# [confirm-guard] The gate on irreversible targets. Only an EXACT true value may
#      skip the question: `-z` on the two concatenated let FORCE=0 and CI=false
#      through, and a prefix glob then let FORCE=10 and "truegarbage" through.
# =============================================================================
group
# The REAL macro, on a harmless target — never by running a destructive one.
confirm_probe="$(probe_dir)"
{
    sed -n '/^define CONFIRM/,/^endef/p' Makefile
    printf 'YELLOW:=\nNC:=\nINFO:=\nERROR:=\nprobe:\n\t$(call CONFIRM,probe)\n\t@echo PROCEEDED\n'
} > "$confirm_probe/Makefile"
confirm_says() {   # confirm_says <VAR=value>…
    ( cd "$confirm_probe" && env -u FORCE -u CI "$@" make -s probe </dev/null 2>&1 || true )
}
# <label>|<env>|proceed|refuse
while IFS='|' read -r confirm_label confirm_env confirm_want; do
    [ -n "$confirm_label" ] || continue
    confirm_out="$(confirm_says $confirm_env)"
    case "$confirm_want" in
        proceed) grep -q PROCEEDED <<< "$confirm_out" \
            || log_err "CONFIRM: ${confirm_label} should skip the question but did not." ;;
        refuse)  grep -q PROCEEDED <<< "$confirm_out" \
            && log_err "CONFIRM: ${confirm_label} skipped the question; only an exact true value may." ;;
    esac
done <<'CASES'
FORCE=1|FORCE=1|proceed
CI=true|CI=true|proceed
FORCE=yes|FORCE=yes|proceed
FORCE=0|FORCE=0|refuse
CI=false|CI=false|refuse
FORCE=10|FORCE=10|refuse
FORCE=truegarbage|FORCE=truegarbage|refuse
FORCE=nottrue|FORCE=nottrue|refuse
neither set|DEVKIT_UNUSED=1|refuse
CASES
rm -rf "$confirm_probe"
ok "Only an exact true FORCE/CI skips the delete confirmation (9 spellings, off a TTY)."

# =============================================================================
# [delete-boundary] Destructive commands are aimed by configuration, so the
#      guard must run on the RESOLVED path. '<ws>/cache/../../<ws>' carries the
#      word 'cache' and reached `rm -rf` on the workspace; a SYNC_TARGET_DIR
#      spelled '<ws>/src/thirdparty/../../../outside' passed a "starts with the
#      workspace" test and `git clean -ffdx` ran in another tree.
# =============================================================================
group
# Canonical from the start: the guard deletes the RESOLVED path, and on macOS
# $TMPDIR is /var/… -> /private/var/…, so an unresolved probe path would
# never match the mock rm log and every allowed delete would read as refused.
rmguard_probe="$(cd "$(probe_dir)" && pwd -P)"
mkdir -p "$rmguard_probe/ws/cache" "$rmguard_probe/realcache" "$rmguard_probe/bin"
cp Makefile "$rmguard_probe/ws/"
for rmguard_link in scripts config docker dependencies; do
    ln -s "${ROOT_DIR}/${rmguard_link}" "$rmguard_probe/ws/${rmguard_link}"
done
printf '#!/bin/sh\necho "$*" >> "%s/rm.log"\n' "$rmguard_probe" > "$rmguard_probe/bin/rm"
chmod +x "$rmguard_probe/bin/rm"
# rmguard_case <label> <expect deleted|refused> <make args…>
rmguard_case() {
    local label="$1" want="$2"; shift 2
    : > "$rmguard_probe/rm.log"
    local out; out="$( cd "${rmguard_ws:-$rmguard_probe/ws}" && PATH="$rmguard_probe/bin:$PATH" make clean-cache "$@" 2>&1 || true )"
    # The recipe removes other things too, so only a call naming the guarded
    # path counts as "the guard let it through". ${*##…} strips per word and
    # would leave FORCE=1 glued to the front. And "refused" must be the GUARD's
    # verdict, in its own words: an earlier abort (a running container seen
    # through a leaked COMPOSE_PROJECT_NAME) also leaves the log empty.
    local got=aborted target="" arg
    for arg in "$@"; do case "$arg" in DOCKER_DEV_CACHE_DIR=*) target="${arg#*=}" ;; esac; done
    if grep -qF -- "$target" "$rmguard_probe/rm.log" 2>/dev/null; then got=deleted
    elif grep -qE 'refusing to delete|does not look like a cache|must be an absolute path' <<< "$out"; then got=refused
    fi
    [ "$got" = "$want" ] \
        || log_err "clean-cache on ${label}: ${got}, expected ${want}$( [ "$got" = aborted ] && printf ' (recipe stopped before the guard: %s)' "$(head -n 1 <<< "$out")" )."
}
rmguard_case "a path that resolves back to the workspace" refused \
    FORCE=1 "DOCKER_DEV_CACHE_DIR=$rmguard_probe/ws/cache/../../ws"
rmguard_case "FORCE=0 with a non-cache path" refused \
    FORCE=0 "DOCKER_DEV_CACHE_DIR=$rmguard_probe/elsewhere"
rmguard_case "a real cache directory" deleted \
    "DOCKER_DEV_CACHE_DIR=$rmguard_probe/realcache"
rmguard_case "a non-cache path the user forced" deleted \
    FORCE=1 "DOCKER_DEV_CACHE_DIR=$rmguard_probe/elsewhere"
# A parent of the workspace whose name carries 'cache' passed both guards and
# `rm -rf` would have taken the workspace with it. And the resolved paths went
# through `eval` of an unquoted assignment, so a space split a cache path in two.
mkdir -p "$rmguard_probe/cachedir/ws" "$rmguard_probe/real cache"
cp Makefile "$rmguard_probe/cachedir/ws/"
for rmguard_link in scripts config docker dependencies; do
    ln -s "${ROOT_DIR}/${rmguard_link}" "$rmguard_probe/cachedir/ws/${rmguard_link}"
done
rmguard_ws="$rmguard_probe/cachedir/ws" rmguard_case "a parent directory of the workspace" refused \
    FORCE=1 "DOCKER_DEV_CACHE_DIR=$rmguard_probe/cachedir"
rmguard_ws="$rmguard_probe/cachedir/ws" rmguard_case "the root directory" refused FORCE=1 "DOCKER_DEV_CACHE_DIR=/"
rmguard_case "a cache path containing a space" deleted "DOCKER_DEV_CACHE_DIR=$rmguard_probe/real cache"
# Both clean targets must refuse live mounts.
printf '#!/bin/sh\n[ "$1" != ps ] || echo active-container; exit 0\n' > "$rmguard_probe/bin/docker"
chmod +x "$rmguard_probe/bin/docker"
for clean_target in clean clean-cache; do
    clean_live="$(cd "$rmguard_probe/ws" && PATH="$rmguard_probe/bin:$PATH" make "$clean_target" 2>&1 || true)"
    grep -q 'container(s) still running' <<< "$clean_live" \
        || log_err "make $clean_target accepts a workspace with live mounts."
done
cat > "$rmguard_probe/bin/docker" <<'CACHE_MOUNT'
#!/bin/sh
case "$1" in
    ps) [ "$#" -ne 2 ] || echo other-container ;;
    inspect) printf '%s\n' "$DEVKIT_TEST_MOUNT" ;;
esac
CACHE_MOUNT
mkdir -p "$rmguard_probe/shared/relocated-cache/data"
for mounted in shared shared/relocated-cache shared/relocated-cache/data; do
    DEVKIT_TEST_MOUNT="$rmguard_probe/$mounted" rmguard_case "a shared cache mount ($mounted)" refused \
        FORCE=1 "DOCKER_DEV_CACHE_DIR=$rmguard_probe/shared/relocated-cache"
done
# `start` keeps ONE container per ENV: a sibling GPU variant left running made
# exec/shell/test/lint attach to whichever docker listed first, so an explicit
# GPU_MODE=cpu request ran on the GPU.
grep -q 'one container per ENV' <<< "$(awk '/^start: check$/{i=1} i{print} i && /^$/{exit}' Makefile)" \
    || log_err "'make start' does not remove the other GPU variants of this ENV; two containers of one ENV make exec pick arbitrarily."
# clean-all is not ENV-scoped for volumes; its confirmation must say so.
grep -q "EVERY ENV of" Makefile \
    || log_err "clean-all's confirmation does not say it removes every ENV's volumes and images."
# `clean-all` is documented as a full reset: the baked artifacts sit in the
# workspace root and a 100 MB *.oci.tar survived every one of them.
rmguard_all="$(make_probe "${ROOT_DIR}/compose.yaml")"
mkdir -p "$rmguard_all/bin"; printf '#!/bin/sh\nexit 0\n' > "$rmguard_all/bin/docker"; chmod +x "$rmguard_all/bin/docker"
: > "$rmguard_all/probe-dev-prod-amd64.oci.tar"; : > "$rmguard_all/probe-dev-prod-amd64.sif.sha256"
( cd "$rmguard_all" && PATH="$rmguard_all/bin:$probe_min_path" make clean-all FORCE=1 ) >/dev/null 2>&1 || true
rmguard_left="$(cd "$rmguard_all" && ls *.oci.tar *.sha256 2>/dev/null | tr '\n' ' ' || true)"
[ -z "$rmguard_left" ] \
    || log_err "'make clean-all' leaves the baked artifacts behind (${rmguard_left}); DEVELOPMENT.md calls it a full reset."
rm -rf "$rmguard_all"
# make resolves every recipe path relative to the CWD, so it must be told when
# that is not the Makefile's own directory: `make -f ../Makefile` from src/ died
# on the first `bash scripts/…` with a raw "No such file".
rmguard_sub="$( cd "$ROOT_DIR/src" 2>/dev/null && make -f ../Makefile help 2>&1 | head -n 1 || true )"
grep -q 'Run make from' <<< "$rmguard_sub" \
    || log_err "make -f from another directory is not refused (got: ${rmguard_sub:-nothing}); the first script path fails instead."
[ "$( cd "$ROOT_DIR" && make -C . help >/dev/null 2>&1; echo $? )" = 0 ] \
    || log_err "'make -C .' is refused by the working-directory guard; that is the supported form."
# …and a target that reads no detected value must not pay for the host probe
# (nvidia-smi + docker info): `make gpus` and `make shell` did.
for rmguard_exempt in gpus shell exec test lint h help stats top update-gpg; do
    grep -qE "^DETECTOR_EXEMPT :=.*(^| )${rmguard_exempt}( |$)" Makefile \
        || log_err "'${rmguard_exempt}' uses no detected variable but is not in DETECTOR_EXEMPT; it runs the host probe for nothing."
done

# One truthiness rule for every switch: FIX/NO_CACHE/SHARE took only 1|true
# while KEEP_VENV and the container's devkit_is_true also accept yes/on, so
# `make lint FIX=yes` quietly linted without fixing.
for rmguard_true in "lint FIX=yes:mlint --fix" "build NO_CACHE=on:--no-cache" "bake-dev SHARE=YES:--share"; do
    rmguard_goal="${rmguard_true%%:*}"; rmguard_want="${rmguard_true#*:}"
    # shellcheck disable=SC2086  # deliberate split into target + assignment
    grep -qF -- "$rmguard_want" <<< "$( cd "$ROOT_DIR" && make -n $rmguard_goal 2>/dev/null || true )" \
        || log_err "'make ${rmguard_goal}' does not act on it; the truthy spellings differ per knob."
done
# The suite itself must not carry make's exports into these probes: the scrub
# at the top, run against a leaked environment, and the live environment now.
rmguard_scrub="$(MAKELEVEL=1 COMPOSE_PROJECT_NAME=leaked HOST_WORKSPACE_PATH=/leaked IMAGE_TAG=leaked LANG="${LANG:-C.UTF-8}" \
    bash -c "$(sed -n '/^if \[ -n "\${MAKELEVEL:-}" \]; then$/,/^fi$/p' scripts/verify_repo.sh); echo \"\${COMPOSE_PROJECT_NAME:-clean} \${HOST_WORKSPACE_PATH:-clean} \${IMAGE_TAG:-clean} \${LANG:-lost}\"" 2>/dev/null)"
[ "$rmguard_scrub" = "clean clean clean ${LANG:-C.UTF-8}" ] \
    || log_err "the make-export scrub leaves '${rmguard_scrub}' (expected 'clean clean clean <LANG>'): 'make verify' and 'bash scripts/verify_repo.sh' would disagree."
[ -z "${COMPOSE_PROJECT_NAME:-}${HOST_WORKSPACE_PATH:-}${MAKELEVEL:-}" ] \
    || log_err "this run inherits make's exports (COMPOSE_PROJECT_NAME/HOST_WORKSPACE_PATH/MAKELEVEL); the probes above are not hermetic."

# …and the sync fence must refuse BEFORE anything writes into the directory it
# is protecting: it used to run after `vcs import` had already populated it.
mkdir -p "$rmguard_probe/sync/ws/config" "$rmguard_probe/sync/ws/dependencies" \
         "$rmguard_probe/sync/outside/repo/.git" "$rmguard_probe/sync/bin"
for rmguard_lib in util_paths.sh util_logging.sh; do
    ln -s "${ROOT_DIR}/config/${rmguard_lib}" "$rmguard_probe/sync/ws/config/${rmguard_lib}"
done
printf 'repositories:\n  a:\n    type: git\n    url: https://example.invalid/a.git\n    version: %s\n' \
    "0123456789abcdef0123456789abcdef01234567" > "$rmguard_probe/sync/ws/dependencies/dependencies.repos"
for rmguard_cmd in git vcs; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/sync/calls.log"\n' "$rmguard_cmd" "$rmguard_probe" \
        > "$rmguard_probe/sync/bin/$rmguard_cmd"
    chmod +x "$rmguard_probe/sync/bin/$rmguard_cmd"
done
rmguard_sync() {   # rmguard_sync <label> <expect refused|ran> [env…]
    local label="$1" want="$2"; shift 2
    : > "$rmguard_probe/sync/calls.log"
    local out; out="$( PATH="$rmguard_probe/sync/bin:$PATH" WORKSPACE_PATH="$rmguard_probe/sync/ws" \
        env "$@" bash scripts/setup_sync_deps.sh --force 2>&1 || true )"
    local got=ran
    { grep -qi 'would .git clean' <<< "$out" && [ ! -s "$rmguard_probe/sync/calls.log" ]; } && got=refused
    [ "$got" = "$want" ] \
        || log_err "sync --force on ${label}: ${got}, expected ${want} (a refusal must precede every command)."
}
rmguard_sync "a target that resolves outside the workspace" refused \
    SYNC_TARGET_DIR="src/thirdparty/../../../outside"
rmguard_sync "the same target, explicitly allowed" ran \
    SYNC_TARGET_DIR="src/thirdparty/../../../outside" DEVKIT_ALLOW_EXTERNAL_SYNC_TARGET=1
rmguard_sync "a target inside the workspace" ran SYNC_TARGET_DIR="src/thirdparty"
# --force resets the repositories the .repos file MANAGES, and nothing else: it
# used to `find` every .git under the target, so an external target (the
# documented opt-in) reached any repository beneath it — and a vanished target
# resolved to a parent, aiming `git reset --hard` + `clean -ffdx` at trees
# nobody named. Two repositories, one listed, one not.
rmguard_scope="$(cd "$(probe_dir)" && pwd -P)"
mkdir -p "$rmguard_scope/ws/config" "$rmguard_scope/ws/dependencies" "$rmguard_scope/ws/src/thirdparty" "$rmguard_scope/ws/bin"
for rmguard_lib in util_paths.sh util_logging.sh; do
    ln -s "${ROOT_DIR}/config/${rmguard_lib}" "$rmguard_scope/ws/config/${rmguard_lib}"
done
printf 'repositories:\n  managed:\n    type: git\n    url: https://example.invalid/a.git\n    version: %s\n' \
    "0123456789abcdef0123456789abcdef01234567" > "$rmguard_scope/ws/dependencies/dependencies.repos"
printf '#!/bin/sh\nexit 0\n' > "$rmguard_scope/ws/bin/vcs"; chmod +x "$rmguard_scope/ws/bin/vcs"
for rmguard_repo in managed stranger; do
    mkdir -p "$rmguard_scope/ws/src/thirdparty/$rmguard_repo"
    ( cd "$rmguard_scope/ws/src/thirdparty/$rmguard_repo" && git init -q . \
      && printf 'clean\n' > f.txt && git add -A \
      && git -c user.email=p@d -c user.name=p commit -qm init \
      && printf 'DIRTY\n' > f.txt && : > untracked.txt ) >/dev/null 2>&1
done
( cd "$rmguard_scope/ws" && PATH="$rmguard_scope/ws/bin:$probe_min_path" WORKSPACE_PATH="$rmguard_scope/ws" \
  bash "${ROOT_DIR}/scripts/setup_sync_deps.sh" --force ) >/dev/null 2>&1 || true
[ "$(cat "$rmguard_scope/ws/src/thirdparty/managed/f.txt" 2>/dev/null)" = clean ] \
    || log_err "sync --force did not reset the repository .repos manages."
{ [ "$(cat "$rmguard_scope/ws/src/thirdparty/stranger/f.txt" 2>/dev/null)" = DIRTY ] \
  && [ -f "$rmguard_scope/ws/src/thirdparty/stranger/untracked.txt" ]; } \
    || log_err "sync --force reset a repository the .repos file never names; a git clean reached a tree nobody asked about."
# The same two answers with no python3 on PATH: the names came from PyYAML
# alone, so a host without it (macOS ships python3 with no yaml) turned --force
# into a warning and reset nothing.
printf 'DIRTY\n' > "$rmguard_scope/ws/src/thirdparty/managed/f.txt"
printf '#!/bin/sh\nexit 127\n' > "$rmguard_scope/ws/bin/python3"; chmod +x "$rmguard_scope/ws/bin/python3"
( cd "$rmguard_scope/ws" && PATH="$rmguard_scope/ws/bin:$probe_min_path" WORKSPACE_PATH="$rmguard_scope/ws" \
  bash "${ROOT_DIR}/scripts/setup_sync_deps.sh" --force ) >/dev/null 2>&1 || true
[ "$(cat "$rmguard_scope/ws/src/thirdparty/managed/f.txt" 2>/dev/null)" = clean ] \
    || log_err "without PyYAML, sync --force resets nothing and only warns; the documented force mode is a no-op on that host."
{ [ "$(cat "$rmguard_scope/ws/src/thirdparty/stranger/f.txt" 2>/dev/null)" = DIRTY ] \
  && [ -f "$rmguard_scope/ws/src/thirdparty/stranger/untracked.txt" ]; } \
    || log_err "the awk fallback for .repos names reaches a repository the file never names."
rm -rf "$rmguard_scope"
# The workspace ITSELF passed the "inside the workspace" test ('<ws>/' matches
# '<ws>/*'), and the .git walk then reset this repository. Spelled four ways,
# and the external opt-in must not unlock it either.
mkdir -p "$rmguard_probe/sync/ws/.git" "$rmguard_probe/sync/ws/src"
ln -s "$rmguard_probe/sync/ws" "$rmguard_probe/sync/ws/src/rootlink"
rmguard_sync "the workspace itself (.)" refused SYNC_TARGET_DIR="."
rmguard_sync "the workspace itself (src/..)" refused SYNC_TARGET_DIR="src/.."
rmguard_sync "a symlink back to the workspace" refused SYNC_TARGET_DIR="src/rootlink"
rmguard_sync "an ancestor of the workspace, externally allowed" refused \
    SYNC_TARGET_DIR="$rmguard_probe/sync" DEVKIT_ALLOW_EXTERNAL_SYNC_TARGET=1
rmguard_sync "the workspace itself, externally allowed" refused \
    SYNC_TARGET_DIR="." DEVKIT_ALLOW_EXTERNAL_SYNC_TARGET=1
rm -rf "$rmguard_probe"
ok "Destructive guards resolve the path first: a workspace round-trip, a false FORCE and an external sync target are all refused."

# =============================================================================
# [gpg-anchor] The pinned fingerprint must exist and stay in sync with the
#      updater that maintains it (`make update-gpg`).
# =============================================================================
# Every dearmor needs --yes: it prompts on a /dev/tty `docker build` lacks,
# which silently broke every ROS 1 image build.
tty_bound="$(grep -nE '^[^#]*gpg([^|#]*)--dearmor' scripts/*.sh config/*.sh 2>/dev/null \
    | grep -v 'verify_repo.sh' | grep -v -- '--yes' || true)"
if [ -n "$tty_bound" ]; then
    log_err "a 'gpg --dearmor' call lacks --yes and will abort under 'docker build' (no /dev/tty):"
    sed 's/^/    /' <<< "$tty_bound" >&2
fi
# Both archives, not just the live one: snapshots.ros.org signs with its OWN
# key, so a ROS_SNAPSHOT_DATE build verified against the live pin fails with
# NO_PUBKEY — and every pin needs the one updater that maintains it.
group
for gpg_pin in ROS_GPG_FINGERPRINT ROS_SNAPSHOT_GPG_FINGERPRINT; do
    gpg_fp="$(awk -F'"' -v k="^${gpg_pin}=" '$0 ~ k {print $2; exit}' scripts/util_apt_helper.sh)"
    [[ "$gpg_fp" =~ ^[0-9A-F]{40}$ ]] \
        || { log_err "${gpg_pin} is '${gpg_fp:-<missing>}', not a 40-character fingerprint."; continue; }
    grep -v '^[[:space:]]*#' scripts/util_apt_helper.sh | grep -qF "\$${gpg_pin}" \
        || log_err "${gpg_pin} is declared but never used; the repository it guards is verified against another key."
    grep -q "\^${gpg_pin}=" scripts/setup_ros_gpg.sh \
        || log_err "'make update-gpg' does not maintain ${gpg_pin}; a rotation would have no path in."
done
# The two must DIFFER: copying the live key into the snapshot pin reintroduces
# exactly the NO_PUBKEY failure this separation exists to fix.
[ "$(awk -F'"' '/^ROS_GPG_FINGERPRINT=/{print $2; exit}' scripts/util_apt_helper.sh)" \
  != "$(awk -F'"' '/^ROS_SNAPSHOT_GPG_FINGERPRINT=/{print $2; exit}' scripts/util_apt_helper.sh)" ] \
    || log_err "the snapshot pin equals the live pin; snapshots.ros.org is signed by a different key and would fail with NO_PUBKEY."
# End to end on a throwaway key (0.05 s): sign, verify, then tamper. Reading a
# key id out of gpg's chatter reported a tampered document as a match, so the
# property under test is that gpg's VERDICT is what decides.
gpg_probe="$(probe_dir)"
gpg_home="$gpg_probe/home"; mkdir -p "$gpg_home" "$gpg_probe/keys"; chmod 700 "$gpg_home"
gpg_verify_fn="$(sed -n '/^verify_signed_by() {$/,/^}$/p' scripts/setup_ros_gpg.sh)"
gpg_made=0
gpg --homedir "$gpg_home" --batch --pinentry-mode loopback --passphrase '' \
    --quick-generate-key 'DevKit Probe <probe@invalid>' default default never >/dev/null 2>&1 && gpg_made=1
gpg_fp="$(gpg --homedir "$gpg_home" --batch --with-colons --fingerprint 2>/dev/null | awk -F: '/^fpr:/{print $10; exit}' || true)"
if [ -z "$gpg_verify_fn" ]; then
    log_err "setup_ros_gpg.sh no longer defines verify_signed_by; the snapshot pin is unchecked."
elif [ "$gpg_made" != 1 ] || [ -z "$gpg_fp" ]; then
    log_info "gpg could not create a probe key here; the snapshot signature check was not exercised."
else
    printf 'Origin: devkit-probe\n' > "$gpg_probe/doc"
    gpg --homedir "$gpg_home" --batch --pinentry-mode loopback --passphrase '' \
        --clearsign -o "$gpg_probe/signed" "$gpg_probe/doc" >/dev/null 2>&1
    gpg --homedir "$gpg_home" --batch --export -o "$gpg_probe/keys/$gpg_fp" "$gpg_fp" >/dev/null 2>&1
    sed 's/^Origin: devkit-probe/Origin: tampered-in-flight/' "$gpg_probe/signed" > "$gpg_probe/tampered"
    # A document that merely NAMES the pin, which the old parser accepted.
    printf 'gpg: using RSA key %s\n[GNUPG:] VALIDSIG %s 0 0 0 4 0 1 8 01 %s\n' \
        "$gpg_fp" "$gpg_fp" "$gpg_fp" > "$gpg_probe/forged"
    gpg_check() {   # gpg_check <document>
        local rc=0
        ( eval "$gpg_verify_fn"
          SNAPSHOT_KEY_URL="file://$gpg_probe/keys/"
          verify_signed_by "file://$gpg_probe/$1" "$gpg_fp" ) >/dev/null 2>&1 || rc=$?
        printf '%s' "$rc"
    }
    [ "$(gpg_check signed)" = "0" ] \
        || log_err "verify_signed_by rejects a genuinely signed document; every snapshot build would report a stale pin."
    [ "$(gpg_check tampered)" != "0" ] \
        || log_err "verify_signed_by accepts a TAMPERED document; gpg's exit status is being discarded."
    [ "$(gpg_check forged)" != "0" ] \
        || log_err "verify_signed_by accepts a document that only claims the pinned key."
fi
rm -rf "$gpg_probe"
grep -q "STRICT_GPG_CHECK" scripts/util_apt_helper.sh \
    || log_err "STRICT_GPG_CHECK is gone from util_apt_helper.sh; the pin has no documented escape hatch left."
# Every ROS image build fetches this key, and the key host rate-limits: a weekly
# cron run died here with HTTP 429 and a bare `curl: (22)` mid-build. Against a
# stubbed curl that fails the same way, in the container the code runs in (the
# helper reads the base image's codename and writes to /usr/share/keyrings, so
# the host is the wrong place to ask): the fetch must retry, and the run must
# end in a sentence that names the key host instead of an exit code.
if docker_live; then
    gpg_fetch="$(probe_dir)"
    printf '#!/bin/sh\necho "$@" >> /stub/curl.log\nexit 22\n' > "$gpg_fetch/curl"
    chmod +x "$gpg_fetch/curl"
    gpg_fetch_out="$( docker run --rm -v "${ROOT_DIR}/scripts/util_apt_helper.sh:/h.sh:ro" -v "$gpg_fetch:/stub" \
        -e PATH=/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/sbin:/usr/bin:/bin \
        ubuntu:22.04 bash -c 'bash /h.sh setup-ros-repo humble 2>&1; echo "rc=$?"' 2>/dev/null || true )"
    { ! grep -q 'rc=0' <<< "$gpg_fetch_out" && grep -qi 'could not fetch the ros archive key' <<< "$gpg_fetch_out"; } \
        || log_err "a failed ROS key fetch reports no cause: $(tr '\n' ' ' <<< "$gpg_fetch_out" | tail -c 160)"
    grep -q -- '--retry' "$gpg_fetch/curl.log" 2>/dev/null \
        || log_err "the ROS key fetch does not retry ($(tr '\n' ' ' < "$gpg_fetch/curl.log" 2>/dev/null)); one HTTP 429 from the key host fails the whole build."
    rm -rf "$gpg_fetch"
fi
ok "Both ROS pins are wired to their archive and to 'make update-gpg', the snapshot check refuses a document that only CLAIMS the key, and a rate-limited key fetch retries and says so."

# =============================================================================
# [knob-consumers] A documented knob needs a live consumer: log_debug with no
#       in-tree caller still implements DEBUG_MODE.
# =============================================================================
group
if grep -q '^DEBUG_MODE=' .env.example; then
    grep -q '^log_debug()' scripts/util_logging.sh \
        || log_err "DEBUG_MODE is documented in .env.example but log_debug() no longer exists."
    # 2>&1: debug is a diagnostic and goes to stderr, where it cannot corrupt
    # the stdout of a script that emits data (check_env.sh --makefile).
    ( set -euo pipefail; source scripts/util_logging.sh; DEBUG_MODE=true; log_debug probe ) 2>&1 | grep -q probe \
        || log_err "DEBUG_MODE=true does not produce log_debug output."
    ( set -euo pipefail; source scripts/util_logging.sh; DEBUG_MODE=true; log_debug probe ) 2>/dev/null | grep -q probe \
        && log_err "log_debug writes to stdout; a data-emitting script would ship debug lines as data."
fi
# The same rule for the GPU knob: OPENCV_CUDA is documented and `gpu
# opencv_args` is what consumes it.
[ "$(OPENCV_CUDA=off bash scripts/setup_gpu.sh opencv_args 2>/dev/null)" = "-DWITH_CUDA=OFF" ] \
    || log_err "OPENCV_CUDA=off no longer forces -DWITH_CUDA=OFF via 'gpu opencv_args'."
ok "Documented knobs still have a working consumer (DEBUG_MODE → log_debug, OPENCV_CUDA → gpu opencv_args)."

# =============================================================================
# [env-reaches-detector] make's `export` does not reach $(shell …), so the
#       detector reads .env itself and its cache must expire when .env changes.
#       Get either wrong and ROS_DISTRO=noetic builds a humble image.
# =============================================================================
probe_env="$(mktemp "${DEVKIT_PROBE_ROOT}/env.XXXXXX")"
printf 'ROS_DISTRO=noetic\n' > "$probe_env"
# Capture first: `grep -q` exits early and the SIGPIPE fails pipefail.
# Unset first: `make verify` exports ROS_DISTRO into the recipe, so the probe
# would test make's export instead of the .env reader.
probe_out="$( unset ROS_DISTRO BASE_IMAGE
    DEVKIT_ENV_FILE="$probe_env" bash scripts/check_env.sh --makefile 2>/dev/null || true )"
if grep -qx 'ROS_DISTRO := noetic' <<< "$probe_out"; then
    log_ok "check_env.sh honours ROS_DISTRO from .env (make's export never reaches \$(shell))."
else
    log_err "check_env.sh ignores .env: ROS_DISTRO/BASE_IMAGE fall back to the humble default and get cached."
fi
rm -f "$probe_env"
# …and .env.example is the layer BELOW it: the committed answer to "which ROS
# is this project". Both layers must be read HERE, by the detector: the cache it
# writes is included after them, so a setting this script cannot see is inert.
defaults_probe="$(probe_dir)"
printf 'ROS_DISTRO=noetic\n' > "$defaults_probe/.env.example"
: > "$defaults_probe/.env"
defaults_out="$( unset ROS_DISTRO BASE_IMAGE
    DEVKIT_ENV_FILE="$defaults_probe/.env" bash scripts/check_env.sh --makefile 2>/dev/null || true )"
grep -qx 'ROS_DISTRO := noetic' <<< "$defaults_out" \
    || log_err "check_env.sh ignores .env.example; a committed project setting cannot reach the build."
# The local file still wins over it.
printf 'ROS_DISTRO=humble\n' > "$defaults_probe/.env"
defaults_out="$( unset ROS_DISTRO BASE_IMAGE
    DEVKIT_ENV_FILE="$defaults_probe/.env" bash scripts/check_env.sh --makefile 2>/dev/null || true )"
grep -qx 'ROS_DISTRO := humble' <<< "$defaults_out" \
    || log_err ".env no longer overrides .env.example; the local layer must win."
rm -rf "$defaults_probe"
# The cache is keyed on both layers, or an edit to either is ignored until a
# manual clean-cache.
for settings_file in .env .env.example; do
    grep -qF "[ ! ${settings_file} -nt \"\$(DETECTED_ENV_FILE)\" ]" Makefile \
        || log_err "the detection cache is not invalidated when ${settings_file} changes."
done
grep -q '\.env -nt "\$(DETECTED_ENV_FILE)"' Makefile \
    || log_err "the detection cache must be regenerated when .env is newer; it is included after .env and would override it."

# =============================================================================
# [provided-api] util_logging.sh is provided API: a verb with no in-tree caller
#       still ships as a feature. Probed by CALLING it, so a rename, a syntax
#       slip or a "dead code" sweep fails here.
# =============================================================================
group
for fn in log_info log_ok log_warn log_error log_debug log_detail log_step_done \
          devkit_enable_error_trap devkit_auto_color print_banner print_section print_env_info; do
    grep -q "^${fn}()" scripts/util_logging.sh \
        || log_err "util_logging.sh no longer defines ${fn}() — it is provided API for project code."
done
# One bash per assertion group, not per symbol: the whole suite budget is ~1 s.
api_out="$(bash -c 'source scripts/util_logging.sh
    log_detail probe_detail; log_step_done probe_step; print_banner "Custom Label"' 2>/dev/null || true)"
for want in probe_detail probe_step 'DevKit | Custom Label'; do
    grep -qF -- "$want" <<< "$api_out" \
        || log_err "util_logging.sh API probe lost '${want}' (log_detail / log_step_done / print_banner <label>)."
done
# Each documented banner type must render its OWN wordmark. Dropping a case is
# silent otherwise: it falls through to the generic "DevKit | GUIDE" box, which
# is still 3 valid lines — so assert block-art (█) AND per-type uniqueness.
banner_probe="$(bash -c 'source scripts/util_logging.sh
    for t in WELCOME DIAG SETUP GUIDE; do printf "%s:" "$t"; print_banner "$t" | sed -n 2p; done' 2>/dev/null || true)"
{ [ "$(grep -c "█" <<< "$banner_probe")" -eq 4 ] \
  && [ "$(cut -d: -f2- <<< "$banner_probe" | sort -u | wc -l)" -eq 4 ]; } \
    || log_err "print_banner lost a wordmark — WELCOME/DIAG/SETUP/GUIDE must each render distinct block art, not the generic box."
# LOG_FILE must capture what a post-mortem needs — the hint under a finding and
# the step markers, not just the tagged verbs — and it must never contain the
# escapes the console got. Both were true only for _log_base before.
file_probe="$(probe_dir)"
bash -c "source scripts/util_logging.sh
    export LOG_FILE='$file_probe/run.log'; LOG_PREFIX='[T]'
    log_error finding; log_detail explanation; log_step_done step" >/dev/null 2>&1
for want in finding explanation step; do
    grep -qF "$want" "$file_probe/run.log" 2>/dev/null \
        || log_err "LOG_FILE lost the '${want}' line; a captured log must hold hints and steps too."
done
# The CONSOLE stamp too: it skipped the bash-3.2 guard the file stamp has, and
# macOS printed a bare '[]'. The date path is probed everywhere; the printf-%T
# path only where this bash has it (4.2+) — forcing it on 3.2 tests nothing.
stamp_modes="0"
{ [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; } && stamp_modes="1 0"
for stamp_mode in $stamp_modes; do
    bash -c "source scripts/util_logging.sh; __DEVKIT_PRINTF_TIME=$stamp_mode LOG_SHOW_TIME=true log_ok probe" 2>/dev/null \
        | grep -qE '\[[0-9]{2}:[0-9]{2}:[0-9]{2}\]' \
        || log_err "LOG_SHOW_TIME=true prints no HH:MM:SS console stamp when __DEVKIT_PRINTF_TIME=${stamp_mode} (the bash-3.2 path is broken)."
done
# Every file line carries a date and time whatever LOG_SHOW_TIME says: the file
# accumulates across container restarts, so an undated entry places nothing.
[ "$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} ' "$file_probe/run.log" 2>/dev/null)" -eq 3 ] \
    || log_err "LOG_FILE lines are not all timestamped (expected 3 dated lines)."
# …and it must be switchable off: compose defines LOG_FILE for every service, so
# an empty value cannot mean "off" for a caller that has its own default.
# WORKSPACE_PATH points at the probe, so an unhonoured sentinel WOULD leave a
# file there — without it the check passes for the wrong reason.
bash -c "source scripts/util_logging.sh
    export WORKSPACE_PATH='$file_probe' LOG_FILE=off; log_ok probe" >/dev/null 2>&1
[ ! -e "$file_probe/off" ] \
    || log_err "LOG_FILE=off is treated as a path; file logging cannot be switched off."
rm -rf "$file_probe"
# The file half must append the PLAIN argument. Not asserted by reading the
# file: this suite never runs on a terminal, so the console string carries no
# colour to leak there — only the structure can be checked.
grep -qE '\$3" >> "\$__DEVKIT_LOG_PATH"' scripts/util_logging.sh \
    || log_err "_log_write no longer appends its plain argument to LOG_FILE; a captured log would carry ANSI."

# Every executed script that logs says WHO is speaking: its lines land in
# `docker logs`, a make run or a boot log next to other components' output.
# The exemptions are structural, not oversights:
#   sourced-only libraries inherit the caller's prefix;
#   verify_repo.sh and util_apt_helper.sh carry private verbs (they cannot
#     depend on this file, or only one file is bind-mounted in their layer);
#   util_aliases.sh is sourced into the USER's shell, where a top-level
#     assignment would tag every later line and the commands are the user's own.
for prefix_file in scripts/*.sh docker/*.sh config/*.sh; do
    grep -qE '\blog_(ok|info|warn|error|debug) ' "$prefix_file" || continue
    case "$prefix_file" in
        scripts/util_logging.sh|scripts/util_gpu_detect.sh|scripts/util_sif_common.sh) continue ;;
        scripts/verify_repo.sh|scripts/util_apt_helper.sh) continue ;;
        config/util_paths.sh|config/util_aliases.sh) continue ;;
    esac
    grep -q 'LOG_PREFIX=' "$prefix_file" \
        || log_err "${prefix_file} logs without a LOG_PREFIX; its lines cannot be attributed."
done
# Values are bracketed Title Case, so a line reads as "[Component] [OK] …".
# --exclude this file: the pattern below is a check, not a prefix.
bad_prefix="$(grep -rhoE --exclude=verify_repo.sh --exclude-dir=verify 'LOG_PREFIX="[^"]*"' scripts/*.sh docker/*.sh \
              | grep -vE 'LOG_PREFIX="\[[A-Z][A-Za-z0-9]*( [A-Z$][A-Za-z0-9{}:_-]*)*\]"' || true)"
[ -z "$bad_prefix" ] \
    || log_err "LOG_PREFIX must be bracketed Title Case: ${bad_prefix}"

# One indentation rule across every screen: content at two columns, a heading at
# zero, a nested hint at four. log_ok printed at zero while log_step_done — in
# the same file — printed at two, so `make check` interleaved both.
indent_probe="$(bash -c 'source scripts/util_logging.sh
    LOG_PREFIX="[T]"; log_ok content; log_step_done step; log_detail hint
    print_section Heading' 2>/dev/null | grep -vE '^$' | sed -E 's/[^ ].*//' | awk '{print length}' | tr '\n' ' ')"
[ "$indent_probe" = "2 2 4 0 " ] \
    || log_err "output indentation drifted (content/step/hint/heading columns: ${indent_probe}expected 2 2 4 0)."

# The palette and status tags are exported so project scripts can build their own
# lines; a missing one splices an empty string into their output.
palette="$(bash -c 'source scripts/util_logging.sh
    for v in RED GREEN YELLOW BLUE CYAN PURPLE NC DIM TEAL INFO OK WARN ERROR DEBUG; do
        [ -n "${!v:-}" ] && printf "%s " "$v"
    done' 2>/dev/null || true)"
[ "$(wc -w <<< "$palette")" -eq 14 ] \
    || log_err "util_logging.sh exports $(wc -w <<< "$palette")/14 palette + status tags (\$INFO, \$DIM, … are provided API)."
# config/util_paths.sh is provided API too: a project's own scripts build on
# these names, and WS_BUILD/WS_DEPS/WS_LOGS have no in-tree caller by design.
path_api="$(bash -c 'source config/util_paths.sh >/dev/null 2>&1
    for v in WS_ROOT WS_SCRIPTS WS_CONFIG WS_DEPS WS_INSTALL WS_SRC WS_BUILD WS_LOGS WS_VENV WS_VENV_PY; do
        [ -n "${!v:-}" ] && printf "%s " "$v"
    done
    for fn in devkit_require devkit_env_value configure_git_safe_directory; do
        declare -F "$fn" >/dev/null && printf "%s " "$fn"
    done' 2>/dev/null || true)"
[ "$(wc -w <<< "$path_api")" -eq 13 ] \
    || log_err "config/util_paths.sh exports $(wc -w <<< "$path_api")/13 path-API names (got: ${path_api})."
# By EXECUTION, because the reader is what every pre-compose caller depends on.
env_probe="$(probe_dir)"
printf 'K="v1"\r\nK=v2\n' > "$env_probe/.env"
[ "$(bash -c "source config/util_paths.sh >/dev/null 2>&1; devkit_env_value K '$env_probe/.env'" 2>/dev/null)" = "v2" ] \
    || log_err "devkit_env_value must return the LAST assignment with quotes and CR stripped."
rm -rf "$env_probe"
ok "Provided API intact (util_logging verbs and banners, util_paths path set and .env reader)."

# The shared-library table in docs/DEVELOPMENT.md is the map a contributor uses
# to find the owner of a rule before writing a second copy of it. A library that
# is not listed there is one nobody will find.
undocumented_libs=""
for lib in config/util_paths.sh scripts/util_*.sh; do
    [ -f docs/DEVELOPMENT.md ] || continue   # a fork may keep only its own docs
    grep -qF "\`${lib}\`" docs/DEVELOPMENT.md || undocumented_libs="${undocumented_libs} ${lib}"
done
[ -z "$undocumented_libs" ] \
    && log_ok "Shared libraries are all listed in the docs/DEVELOPMENT.md SSOT table." \
    || log_err "shared libraries missing from the docs/DEVELOPMENT.md SSOT table:${undocumented_libs}"

# =============================================================================
# [clean-semantics] `make clean` must not destroy install/.venv — it costs a
#       full mksync to rebuild, and mclean already preserves it.
# =============================================================================
# `make clean` for real, in a probe workspace carrying every layout a build
# leaves: build/, devel/ (ROS 1), log/, install/ output, the venv, and the
# three convenience links (dangling, as they are on the host).
group
clean_probe="$(make_probe)"
clean_tree() {
    mkdir -p "$1/build/x" "$1/devel/x" "$1/log" "$1/install/.venv/bin" "$1/install/share/p"
    : > "$1/build/x/o"; : > "$1/devel/x/f"; : > "$1/log/l"; : > "$1/install/.venv/bin/python3"; : > "$1/install/share/p/f"
    ln -sfn /workspace/build/compile_commands.json "$1/compile_commands.json"
    ln -sfn install/.venv "$1/.venv"; ln -sfn config/colcon.meta "$1/colcon.meta"
}
clean_tree "$clean_probe"
(cd "$clean_probe" && make clean) >/dev/null 2>&1 \
    || log_err "'make clean' fails on an ordinary workspace."
clean_left="$(cd "$clean_probe" && ls -d build devel log install/share compile_commands.json .venv colcon.meta 2>/dev/null | tr '\n' ' ' || true)"
[ -z "$clean_left" ] \
    || log_err "'make clean' left: ${clean_left}— build/, devel/, log/, the install output and the three links must go."
[ -f "$clean_probe/install/.venv/bin/python3" ] \
    || log_err "'make clean' removed install/.venv; recreating it costs a full mksync (KEEP_VENV=0 opts in)."
(cd "$clean_probe" && make clean KEEP_VENV=0 FORCE=1) >/dev/null 2>&1 || true
[ ! -e "$clean_probe/install" ] \
    || log_err "'make clean KEEP_VENV=0' leaves install/ behind; the entrypoint recreates it as root and a later rm cannot remove it."
# Output Docker made root-owned cannot be removed from the host: `clean` must
# say how (the docker run hint) and go on, not die on a raw rm error.
clean_tree "$clean_probe"; mkdir -p "$clean_probe/build/locked"; : > "$clean_probe/build/locked/f"; chmod 555 "$clean_probe/build/locked"
clean_rc=0; clean_out="$(cd "$clean_probe" && make clean 2>&1)" || clean_rc=$?
chmod 755 "$clean_probe/build/locked" 2>/dev/null
if [ "$(id -u)" -ne 0 ]; then
    { [ "$clean_rc" -eq 0 ] && grep -q 'docker run --rm' <<< "$clean_out"; } \
        || log_err "'make clean' on an unremovable build/ exits ${clean_rc} without the docker-run remediation hint."
fi
rm -rf "$clean_probe"
# `clean-all` asks ONCE and must then finish. It runs `clean`, whose guard
# refuses while a container is running — so with the teardown after the clean
# the answered [y/N] dead-ended on a `make down` this very recipe was about to
# run. Against a docker that reports one container until compose tears it down.
clean_all="$(make_probe "${ROOT_DIR}/compose.yaml")"
mkdir -p "$clean_all/bin" "$clean_all/build/x" "$clean_all/install/share"
: > "$clean_all/build/x/o"; : > "$clean_all/install/share/f"
cat > "$clean_all/bin/docker" <<'CLEANDOCKER'
#!/bin/sh
STATE="$(dirname "$0")/../running"
[ -e "$STATE" ] || echo container-id > "$STATE"
echo "$*" >> "$(dirname "$0")/../calls.log"
case "$1 $2" in
  "ps -q")          [ -s "$STATE" ] && cat "$STATE" ;;
  "info --format")  echo "io.containerd.runc.v2 runc " ;;
  "compose version") echo 2.30.0 ;;
  "buildx version") echo v0.20.0 ;;
esac
case "$*" in *" down "*|*" down") : > "$STATE"; ;; esac
exit 0
CLEANDOCKER
chmod +x "$clean_all/bin/docker"
clean_all_rc=0
clean_all_out="$( cd "$clean_all" && PATH="$clean_all/bin:$probe_min_path" make clean-all FORCE=1 2>&1 )" || clean_all_rc=$?
{ [ "$clean_all_rc" -eq 0 ] && grep -q 'Full project reset complete' <<< "$clean_all_out"; } \
    || log_err "'make clean-all' cannot finish while a container runs (rc ${clean_all_rc}): $(tr '\n' ' ' <<< "$clean_all_out" | tail -c 120)"
# …and the teardown must come FIRST, which is what makes the above possible.
clean_all_order="$(grep -nE 'compose .*down|^[0-9]*:?ps -q' "$clean_all/calls.log" 2>/dev/null | head -n 1)"
grep -q 'down' <<< "$clean_all_order" \
    || log_err "'make clean-all' asks docker about running containers before it tears them down (first call: ${clean_all_order:-none})."
# The hint `clean` prints for a standalone run names clean-all; inside clean-all
# it told the user to run the thing they were already running.
grep -q "removed by 'make clean-all'" <<< "$clean_all_out" \
    && log_err "'make clean-all' repeats clean's standalone hint and tells the user to run 'make clean-all'."
rm -rf "$clean_all"
ok "'make clean' empties build/devel/log, the install output and the links, keeps the venv unless asked, and hints on root-owned output; 'make clean-all' finishes in one confirmation."
# Match the compose invocation, not the phrase: the explanatory comment above
# it would satisfy a bare grep for '--rmi local'.
grep -qE '\$\(COMPOSE\).*down .*--rmi local' Makefile \
    || log_err "'make clean-all' must remove the images compose built for this project ('--rmi local'), or a full reset leaves GBs behind."
# stop/down must stay scoped to the selected ENV, or `make stop ENV=ros` also
# takes down a colleague's basic-* containers in the same project.
# Check the recipe lines, not the variable definition: `ENV_SERVICES :=` alone
# would satisfy a bare grep even after every use of it was deleted.
[ "$(grep -cE '^[[:space:]]+\$\(COMPOSE\).*(stop|down).*\$\(ENV_SERVICES\)' Makefile)" -ge 2 ] \
    || log_err "'make stop'/'make down' must target \$(ENV_SERVICES), not every profile."
# Same scoping for the targets that ATTACH to a container: an unfiltered
# `docker ps | head -1` sent `make exec ENV=ros` into a running basic container.
stray_attach="$(grep -nE "docker ps --filter \"label=com\.docker\.compose\.project=[^\"]*\" --format '\{\{\.Names\}\}' \| head" Makefile || true)"
[ -z "$stray_attach" ] \
    || log_err "attach targets pick the first project container instead of the ENV's: $(cut -d: -f1,2 <<< "$stray_attach" | tr '\n' ' ')"
# Per-recipe, not a global count: a helper that stopped being called would keep
# the count up while the target it was meant to guard attached to anything.
for attach_target in shell exec term stats logs top; do
    awk -v t="$attach_target" '$0 ~ "^"t":" {inside=1; next} inside && /^[^\t]/ {inside=0} inside' Makefile \
        | grep -qE '\$\((FIND|REQUIRE)_CONTAINER\)' \
        || log_err "'make ${attach_target}' does not resolve the container through \$(FIND_CONTAINER)/\$(REQUIRE_CONTAINER) — it can attach to the other ENV's container."
done

# =============================================================================
# [knob-implementations] No advertised dead switches: every documented knob has
#      an implementation.
# =============================================================================
# One corpus, one pass (20 recursive greps cost ~75 ms). Implementation files
# only: the completion list advertises knobs and would vouch for itself.
knob_corpus="$(cat Makefile $(find scripts config -type f \( -name '*.sh' -o -name '*.bash' \) \
    ! -path 'scripts/verify/*' ! -name 'verify_repo.sh' ! -name 'devkit_make_completion.bash') 2>/dev/null || true)"
dead_knobs=()
for knob in DEVKIT_SLURM_PARTITION DEVKIT_SLURM_GRES DEVKIT_SLURM_CPUS_PER_TASK DEVKIT_SLURM_NODES \
            DEVKIT_SLURM_NTASKS DEVKIT_SLURM_MEM DEVKIT_SLURM_TIME DEVKIT_SLURM_JOB_NAME \
            DEVKIT_SLURM_OUTPUT DEVKIT_SLURM_ERROR DEVKIT_SLURM_COMMENT DEVKIT_SLURM_EXTRA_ARGS \
            CONTAINER_DATA_ROOT CONTAINER_RUN_ROOT SLURM_DATA_ROOT SLURM_RUN_ROOT \
            APT_SNAPSHOT_DATE APT_SNAPSHOT_FALLBACK ROS_SNAPSHOT_DATE STRICT_GPG_CHECK \
            DOCKER_DEV_CACHE_DIR BAKE_FORMAT UV_EXTRA DEVKIT_SLURM_ARRAY DEVKIT_SLURM_ACCOUNT \
            SYNC_TARGET_DIR CMAKE_EXTRA_ARGS CMAKE_C_STANDARD CMAKE_CXX_STANDARD OPENCV_CUDA \
            COLCON_EXTRA_FLAGS CUDA_VERSION KEEP_VENV TARGETARCH; do
    # Word-bounded and anchored to CODE: a substring match let KEEP_VENV pass
    # after every use became KEEP_VENVX, and a knob named only in a comment
    # would satisfy a plain grep just as well.
    grep -qE "^[^#]*(^|[^A-Za-z0-9_])${knob}([^A-Za-z0-9_]|$)" <<< "$knob_corpus" \
        || dead_knobs+=("$knob")
done
if [ "${#dead_knobs[@]}" -eq 0 ]; then
    log_ok "All documented environment knobs have an implementation."
else
    log_err "Documented but unimplemented knob(s): ${dead_knobs[*]}"
fi

# =============================================================================
# [render-probes] The probes must stay timeout-guarded and key=value: an
#      unreachable DISPLAY hangs hwcheck forever, a shape change blanks it.
# =============================================================================
group
for fn in probe_gl probe_egl probe_vulkan probe_gl_libs; do
    grep -q "^${fn}()" scripts/util_gpu_detect.sh || log_err "util_gpu_detect.sh is missing ${fn}()"
done
grep -q 'timeout "\$GPU_PROBE_TIMEOUT"' scripts/util_gpu_detect.sh \
    || log_err "Rendering probes must run under 'timeout' (a stale DISPLAY would hang hwcheck)."
# The probes must survive a tool that prints usable data and then exits non-zero.
# Run with no display: exercises the guard/early-return paths in ~1 ms instead
# of paying a real 500 ms glxinfo round-trip on a machine that has one.
if ! ( set -euo pipefail; unset DISPLAY WAYLAND_DISPLAY; source scripts/util_gpu_detect.sh
       probe_gl >/dev/null 2>&1 || true; probe_egl >/dev/null 2>&1 || true
       probe_vulkan >/dev/null 2>&1 || true; probe_gl_libs >/dev/null 2>&1 || true ); then
    log_err "Rendering probes abort under 'set -euo pipefail' (callers use it)."
fi
# Diagnostics must survive tools that exist but fail (timedatectl without a
# systemd bus, stub nvidia-smi, DISPLAY pointing nowhere): under `set -o
# pipefail` one unguarded assignment truncates the whole report.
unguarded="$(grep -nE '^[[:space:]]*[A-Z_]+=\$\((timedatectl|nvidia-smi|glxinfo|vulkaninfo|hostname|ip|df)' scripts/check_hardware.sh \
    | grep -v '|| true' || true)"
if [ -n "$unguarded" ]; then
    log_err "check_hardware.sh has an unguarded capture from a fallible tool (aborts the scan under pipefail):"
    sed 's/^/    /' <<< "$unguarded" >&2
fi
# Diagnostics must not claim a subsystem that is absent: compose passes
# ROS_DISTRO to every service, so the non-ROS image reported "ROS: humble".
# Probed on this host, which has no /opt/ros at all.
if [ ! -d "/opt/ros/${ROS_DISTRO:-humble}" ]; then
    ros_claim="$(ROS_DISTRO=humble COMPOSE_PROJECT_NAME=probe bash -c \
        'source scripts/util_logging.sh; print_env_info' 2>/dev/null | sed -E $'s/\033\\[[0-9;]*m//g')"
    case "$ros_claim" in
        *"ROS: humble"*) log_err "print_env_info claims ROS is present from ROS_DISTRO alone; the non-ROS image reports a distro it does not have." ;;
    esac
fi
grep -q 'd "/opt/ros/${ROS_DISTRO' scripts/check_hardware.sh \
    || log_err "check_hardware.sh reports ROS from ROS_DISTRO alone (compose sets it on every service)."
ok "Rendering-stack probes (GL/EGL/Vulkan/loader) are timeout-guarded and errexit-safe."

# =============================================================================
# [colour-discipline] Colour discipline: output must be plain when redirected or NO_COLOR is
#      set, otherwise CI logs and `> file` captures fill up with SGR escapes.
# =============================================================================
group
if ! grep -q 'devkit_auto_color' scripts/util_logging.sh; then
    log_err "util_logging.sh must provide devkit_auto_color (NO_COLOR / non-TTY handling)."
fi
for f in scripts/check_hardware.sh scripts/setup_gpu.sh \
         scripts/check_preflight.sh scripts/setup_sync_deps.sh scripts/check_deps.sh; do
    grep -q 'devkit_auto_color' "$f" || log_err "$f does not call devkit_auto_color."
done
# End-to-end on a real script: NO_COLOR must win even on a terminal.
NO_COLOR=1 bash scripts/check_preflight.sh --wsl 2>/dev/null | grep -q $'\033' \
    && log_err "NO_COLOR=1 still yields ANSI from check_preflight.sh --wsl (devkit_auto_color not reached)."
# bash's `echo` does not interpret \033 — the escape reaches the screen as
# literal text. `gpus` printed '\033[33m(/usr/lib/wsl/lib MISSING)' that way.
# `sed 's/#.*//'` first: this rule's own explanation names `echo` and \033.
raw_echo="$(grep -rn --exclude=verify_repo.sh --exclude-dir=verify -F '\033' Makefile scripts config docker \
             | sed 's/#.*//' | grep -E 'echo ([^-]|-[^e])' || true)"
[ -z "$raw_echo" ] \
    || log_err "'echo' without -e cannot emit an escape (use printf): $(cut -d: -f1,2 <<< "$raw_echo" | tr '\n' ' ')"
# End-to-end, because the guard only covers recipes that USE the colour
# variables: a recipe hardcoding \033 ignores it and pollutes `make help > log`.
make_help_out="$(make help 2>/dev/null || true)"
grep -q $'\033' <<< "$make_help_out" \
    && log_err "'make help' emits ANSI escapes into a pipe — a recipe hardcodes an escape instead of using \$(CYAN)/\$(NC)."
# End-to-end on the shared mechanism (cheap): piping must yield plain text.
if bash -c 'source scripts/util_logging.sh; devkit_auto_color; echo -e "\033[32mx\033[0m"' 2>/dev/null | grep -q $'\033'; then
    log_err "devkit_auto_color does not strip ANSI when stdout is not a terminal."
fi
# stderr too: warnings and errors are exactly what a user greps from a log.
if bash -c 'source scripts/util_logging.sh; devkit_auto_color; log_warn probe' 2>&1 >/dev/null | grep -q $'\033'; then
    log_err "devkit_auto_color leaves ANSI on stderr — log_warn/log_error pollute redirected logs."
fi
# The log verbs must be plain off-TTY on their OWN, without devkit_auto_color:
# the in-container shell functions (config/util_aliases.sh) cannot call it, so
# this is what keeps `mksync | tee build.log` free of escapes. stdout and stderr
# are asserted separately — each verb resolves colour against the stream it uses.
if bash -c 'source scripts/util_logging.sh; log_ok probe; log_detail probe; log_step_done probe' 2>/dev/null | grep -q $'\033'; then
    log_err "log_ok/log_detail/log_step_done emit ANSI into a pipe without devkit_auto_color."
fi
if bash -c 'source scripts/util_logging.sh; log_error probe' 2>&1 >/dev/null | grep -q $'\033'; then
    log_err "log_error emits ANSI into a redirected stderr without devkit_auto_color."
fi
# A destructive in-container command must refuse an unknown argument instead of
# falling through to its default: `mclean --help` used to delete the build tree.
mclean_probe="$(probe_dir)"
mkdir -p "$mclean_probe/config" "$mclean_probe/build/keep"
cp config/util_aliases.sh config/util_paths.sh "$mclean_probe/config/" 2>/dev/null || true
: > "$mclean_probe/build/keep/file"
rc=0
bash --norc -c "WORKSPACE_PATH='$mclean_probe' source '$mclean_probe/config/util_aliases.sh' >/dev/null 2>&1
    mclean --devkit-bogus" >/dev/null 2>&1 || rc=$?
{ [ "$rc" -eq 2 ] && [ -f "$mclean_probe/build/keep/file" ]; } \
    || log_err "mclean accepts an unknown flag (exit ${rc}) and deleted the build tree anyway."
rm -rf "$mclean_probe"
# …and the in-container commands must go through those verbs, not hand-rolled
# escapes, or the guarantee above stops covering the output a user actually pipes.
# __require_cmd, not a build entry point: it exercises log_error + log_detail
# together and touches no filesystem, so this stays safe in a real project tree.
alias_msg="$(bash --norc -c "WORKSPACE_PATH='${ROOT_DIR}' source config/util_aliases.sh >/dev/null 2>&1; __require_cmd devkit-no-such-tool" 2>&1 || true)"
{ grep -q '\[ERROR\]' <<< "$alias_msg" && grep -q '→' <<< "$alias_msg" \
  && ! grep -q $'\033' <<< "$alias_msg"; } \
    || log_err "config/util_aliases.sh prints raw escapes (or nothing) on failure — use log_error/log_warn/log_detail."
# The help screen runs in the user's shell, so it cannot call devkit_auto_color
# and must drop colour itself (`h | tee log`). The function, not the alias: an
# alias defined in the same command string does not expand at parse time.
help_piped="$(bash --norc -c "WORKSPACE_PATH='${ROOT_DIR}' source config/util_aliases.sh >/dev/null 2>&1; __print_container_help" 2>/dev/null || true)"
{ [ -n "$help_piped" ] && ! grep -q $'\033' <<< "$help_piped"; } \
    || log_err "in-container 'h' emits ANSI escapes into a pipe (or printed nothing) — it must drop colour off-TTY."
ok "Colour output is TTY/NO_COLOR aware (scripts, Makefile and in-container help)."
