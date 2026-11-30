#!/bin/bash
# Sourced by scripts/verify_repo.sh.
# =============================================================================
# [required-files] Required files & executable permissions
# =============================================================================
for f in \
    Makefile compose.yaml scripts/host_workspace.py \
    docker/Dockerfile docker/entrypoint.sh docker/prod_entrypoint.sh \
    config/util_aliases.sh config/util_paths.sh config/devkit_make_completion.bash \
    config/cyclonedds.xml config/colcon.meta \
    scripts/check_env.sh scripts/setup_gpu.sh scripts/util_apt_helper.sh \
    scripts/apptainer_bake.sh scripts/apptainer_run.sh scripts/slurm_run.sh \
    scripts/util_sif_common.sh scripts/util_logging.sh \
    dependencies/apt.txt dependencies/apt_ros.txt \
    VERSION .clang-format .gitattributes \
    $(upstream_checks && echo docs/GETTING_STARTED.md docs/DEVELOPMENT.md docs/DEPENDENCIES.md docs/DEPLOY.md docs/DIAGNOSTICS.md) \
    $(upstream_checks && echo src/example/starter_node.cpp src/example/starter_node.py src/example/test_starter_node.py)
do
    [ -f "$f" ] || log_err "Missing required file: $f"
done

for f in docker/entrypoint.sh docker/prod_entrypoint.sh \
          scripts/apptainer_bake.sh scripts/apptainer_run.sh \
          scripts/slurm_run.sh scripts/verify_repo.sh; do
    [ -f "$f" ] && [ ! -x "$f" ] && log_err "Missing executable permission: $f"
done

# A UTF-8 BOM is invisible, and GNU grep silently ignores a leading one — so it
# breaks '^#' matching, hides a shebang from the kernel and makes an
# intentionally empty placeholder non-empty, with nothing to see in a diff.
bom_files="$(python3 - <<'PYBOM'
import os
bad = []
for root, dirs, files in os.walk('.'):
    dirs[:] = [d for d in dirs if not d.startswith('.')
               and d not in ('build', 'install', 'log', 'logs', 'thirdparty')]
    for f in files:
        p = os.path.join(root, f)
        # Skip links: a dangling one (a bind-mounted workspace collects them)
        # made this walk abort with a traceback instead of reporting anything.
        if os.path.islink(p):
            continue
        try:
            with open(p, 'rb') as fh:
                head = fh.read(3)
        except OSError:
            continue
        if head == b'\xef\xbb\xbf':
            bad.append(p[2:])
print(' '.join(sorted(bad)))
PYBOM
)"
[ -z "$bom_files" ] || log_err "file(s) start with a UTF-8 BOM: ${bom_files}"
# `* text=auto eol=lf` in .gitattributes is the only thing standing between a
# Windows clone and CRLF in every shebang; nothing referenced it before.
grep -qE '^\*[[:space:]]+text=auto[[:space:]]+eol=lf' .gitattributes 2>/dev/null \
    || log_err ".gitattributes does not force LF ('* text=auto eol=lf'); a core.autocrlf clone breaks every script."
# A tracked file must not be ignored: the bare 'colcon.meta' pattern also hid
# config/colcon.meta, so a tree bootstrapped from an export shipped without it
# and 'cbuild --meta' found nothing.
# --no-index: without it check-ignore stays silent for files already tracked,
# which is exactly the case being tested.
ignored_tracked="$(git ls-files 2>/dev/null | git check-ignore --no-index --stdin 2>/dev/null | tr '\n' ' ' || true)"
[ -z "$ignored_tracked" ] \
    || log_err "tracked file(s) are matched by .gitignore: ${ignored_tracked}"

# The workspace is BIND-MOUNTED, so a helper link written with an absolute
# container path is written into the host tree too, where it dangles. One
# `make start` then left a broken colcon.meta and this very scan aborted with a
# traceback instead of reporting anything.
link_probe="$(probe_dir)"
mkdir -p "$link_probe/config" "$link_probe/scripts"
cp scripts/util_setup_links.sh "$link_probe/scripts/"
ln -s "${ROOT_DIR}/config/util_paths.sh" "$link_probe/config/util_paths.sh"
ln -s "${ROOT_DIR}/config/util_logging.sh" "$link_probe/config/util_logging.sh" 2>/dev/null || true
: > "$link_probe/config/colcon.meta"
( WORKSPACE_PATH="$link_probe" bash "$link_probe/scripts/util_setup_links.sh" ) >/dev/null 2>&1 || true
link_target="$(readlink "$link_probe/colcon.meta" 2>/dev/null || echo '<none>')"
# The aggregated compile_commands.json follows its inputs: written from the
# per-package files, REMOVED with the last of them (the editor kept a deleted
# file's flags), and a plain-CMake build/ (CMakeCache.txt) keeps its own.
link_run() { ( WORKSPACE_PATH="$link_probe" bash "$link_probe/scripts/util_setup_links.sh" ) >/dev/null 2>&1 || true; }
mkdir -p "$link_probe/build/pkg"; printf '[{"file":"removed.cpp","command":"cc","directory":"/w"}]\n' > "$link_probe/build/pkg/compile_commands.json"
link_run
grep -q 'removed.cpp' "$link_probe/build/compile_commands.json" 2>/dev/null && [ -L "$link_probe/compile_commands.json" ] \
    || log_err "util_setup_links.sh did not aggregate a package's compile_commands.json (or link it at the root)."
rm -rf "$link_probe/build/pkg"; link_run
{ [ ! -e "$link_probe/build/compile_commands.json" ] && [ ! -L "$link_probe/compile_commands.json" ]; } \
    || log_err "after the last package is removed, the aggregated compile_commands.json (or its root link) is left behind with stale entries."
: > "$link_probe/build/CMakeCache.txt"; printf '[]\n' > "$link_probe/build/compile_commands.json"; link_run
[ -f "$link_probe/build/compile_commands.json" ] \
    || log_err "util_setup_links.sh deleted a compile_commands.json that plain CMake (CMakeCache.txt) wrote."
case "$link_target" in
    /*) log_err "util_setup_links.sh writes an ABSOLUTE link (${link_target}); across a bind mount it dangles on the other side." ;;
    '<none>') log_err "util_setup_links.sh created no colcon.meta link; cbuild --meta would find nothing." ;;
esac
# …and a dangling link must not stop the scan above from reporting. The REAL
# scanner, extracted and run against one: it used to abort with a traceback and
# the whole suite stopped there.
ln -sfn /devkit-nonexistent-target "$link_probe/broken.link"
awk "/<<.PYBOM.\$/{f=1;next} /^PYBOM\$/{f=0} f" scripts/verify/repository.sh > "$link_probe/bom.py"
bom_rc=0
( cd "$link_probe" && python3 bom.py ) >/dev/null 2>&1 || bom_rc=$?
[ "$bom_rc" -eq 0 ] \
    || log_err "the BOM scan aborts on a dangling symlink (exit ${bom_rc}); a bind-mounted workspace collects them and the suite stops before reporting anything."
rm -rf "$link_probe"

[ "$FAILED" -eq 0 ] && log_ok "All required repository files and permissions present."

# =============================================================================
# [shell-syntax] Shell script syntax check
# =============================================================================
group
while IFS= read -r -d '' script; do
    bash -n "$script" 2>/dev/null || log_err "Syntax error in $script"
done < <(find . \( -name "*.sh" -o -name "*.bash" \) -not -path "*/.*" -print0)
ok "All shell scripts passed syntax check (bash -n)."

# =============================================================================
# [ci-workflows] A workflow's `run: |` body is shell that no local check ever
#     runs: an unterminated quote there only fails on the runner, minutes in.
# =============================================================================
# The GitHub expression syntax ${{ … }} is not shell, so it is substituted out.
wf_probe="$(probe_dir)"
for wf in .github/workflows/*.yml .github/actions/*/action.yml; do
    awk -v out="$wf_probe" -v base="$(basename "$(dirname "$wf")")-$(basename "$wf" .yml)" '
        function esc(s) { gsub(/\$\{\{[^}]*\}\}/, "X", s); return s }
        /^[[:space:]]*(- )?run: \|/ { match($0,/[^ ]/); ind=RSTART; n++
            f=sprintf("%s/%s.%02d.sh", out, base, n); inblk=1; next }
        inblk {
            if ($0 ~ /^[[:space:]]*$/) { print "" > f; next }
            match($0,/[^ ]/)
            if (RSTART <= ind) { inblk=0 } else { print esc(substr($0, ind+1)) > f; next }
        }' "$wf"
done
wf_blocks="$(find "$wf_probe" -name '*.sh' | wc -l)"
# Anti-vacuous: an extraction that yields nothing would pass silently.
[ "$wf_blocks" -ge 8 ] \
    || log_err "workflow 'run:' extraction collapsed (${wf_blocks} blocks) — did the indentation style change?"
group
for wf_block in "$wf_probe"/*.sh; do
    bash -n "$wf_block" 2>/dev/null \
        || log_err "shell syntax error in a workflow run block: ${wf_block##*/}"
done
rm -rf "$wf_probe"
ok "Every workflow 'run:' block is valid shell (${wf_blocks} blocks)."
# Every image build runs the shared contracts gate or depends on its job.
wf_bad=()
for wf in .github/workflows/*.yml; do
    # The whole block, not just the presence of one line: `packages: write`
    # added underneath satisfied a two-line check while widening the token.
    wf_perms="$(awk '/^permissions:/{p=1; next} p && /^[^ ]/{p=0} p && NF' "$wf" | tr -d ' ' | sort | tr '\n' ',')"
    [ "$wf_perms" = "contents:read," ] || wf_bad+=("${wf##*/}: top-level permissions are '${wf_perms:-none}', not exactly 'contents: read'")
    grep -qE 'actions/checkout@v[0-4]([^0-9]|$)' "$wf" && wf_bad+=("${wf##*/}: actions/checkout older than v5")
    grep -qE '^[[:space:]]+run: (sudo )?rm -rf /usr/share/dotnet|^[[:space:]]+run: make verify$' "$wf" && [ "${wf##*/}" != verify.yml ] \
        && wf_bad+=("${wf##*/}: hand-written gate step; use ./.github/actions/gate")
    # The keys directly under `on:`, read where they are — the awk stops at the
    # next top-level key, so `push:` inside a job cannot pass for a trigger.
    # No YAML parser: PyYAML is absent from the macOS runner's interpreter, and
    # a parse that silently returns nothing read as "no triggers at all".
    wf_on="$(awk '/^on:/{o=1; next} o && /^[^ ]/{exit} o && /^  [a-z_]+:/{gsub(/[[:space:]:]/,""); print}' "$wf" | sort | tr '\n' ' ')"
    case "${wf##*/}" in
        images-deep.yml)
            [ "$wf_on" = "pull_request schedule workflow_dispatch " ] \
                || wf_bad+=("images-deep.yml must run on image-related PRs, schedule, and request") ;;
        *)  case "$wf_on" in
                *pull_request*) ;;
                *) wf_bad+=("${wf##*/} does not run on a pull request (triggers: '${wf_on:-nothing}')") ;;
            esac ;;
    esac
done
wf_ungated="$(awk '
    /^  [a-z0-9-]+:$/ { job=$1; gated=0 }
    /needs: contracts/ || /uses: .\/.github\/actions\/gate/ { gated=1 }
    /uses: docker\/build-push-action/ || /run: .*make build/ {
        if (!gated) print FILENAME, job
    }
' .github/workflows/images.yml .github/workflows/images-deep.yml)"
[ -z "$wf_ungated" ] || wf_bad+=("image jobs without the contracts gate: $wf_ungated")
# Every path an image COPIES must trigger the image tier: config/ and scripts/
# are copied into every stage and sourced by the builders, yet only the two apt
# helpers were listed, so a change there was covered by no image job at all.
for wf_path in "config/\*\*" "scripts/\*\*" "docker/\*\*"; do
    [ "$(grep -c "'${wf_path}'" .github/workflows/images.yml)" -ge 2 ] \
        || wf_bad+=("images.yml does not trigger on ${wf_path//\\/} for both push and pull_request, though every image copies it")
done
# A fork that did what GETTING_STARTED says — adopted a name, removed the
# starters, replaced README — must still pass: verify.yml runs the suite on such
# a copy (the suite cannot run itself here without recursing).
for wf_fork in 'make adopt NAME=' 'rm -rf src/example docs' 'terminator # gui' 'DEVKIT_SLURM_' 'BASE_IMAGE=ubuntu:22.04@sha256'; do
    grep -qF "$wf_fork" .github/workflows/verify.yml \
        || wf_bad+=("verify.yml's fork probe does not exercise '${wf_fork}'; a contract on a fork-owned file would go unnoticed")
done
[ ${#wf_bad[@]} -eq 0 ] && log_ok "Workflows: read-only token, checkout@v5+, image jobs gated by ./.github/actions/gate." \
    || { for b in "${wf_bad[@]}"; do log_err "$b"; done; }

# =============================================================================
# [phony-targets] Makefile dry-run: every .PHONY target must be resolvable
# =============================================================================
# A wrapped .PHONY would make this and check [tab-completion] under-count
# together and still pass, so refuse the wrap.
grep -q '^\.PHONY:.*\\$' Makefile \
    && log_err ".PHONY uses a line continuation — the parsers here and in tab completion assume one line."
bad_targets=()
# A rule may name several targets on one line (`ci-on ci-off:`).
for t in $phony_targets; do
    grep -qE "^([^:[:space:]]+ )*${t}( [^:[:space:]]+)*:" Makefile || bad_targets+=("$t")
done
if [ "${#bad_targets[@]}" -eq 0 ] && make -n help >/dev/null 2>&1; then
    log_ok "Makefile parses and every .PHONY target is defined ($(echo "$phony_targets" | wc -w) targets)."
else
    log_err "Makefile parse error or .PHONY entries without a rule: ${bad_targets[*]:-<none>}"
fi

# =============================================================================
# [find-quit] find(1) misuse: '-quit' without '-print' silently returns nothing
# =============================================================================
# (this file is excluded: it necessarily mentions the pattern it lints for)
quit_misuse="$(grep -rnE --include='*.sh' --include='*.bash' --exclude='verify_repo.sh' --exclude-dir=verify \
    -e '-quit' . | grep -v -- '-print -quit' || true)"
if [ -n "$quit_misuse" ]; then
    log_err "find ... -quit without -print (the implicit -print is suppressed, output is always empty):"
    sed 's/^/    /' <<< "$quit_misuse" >&2
else
    log_ok "No 'find -quit' misuse (every early-exit find keeps an explicit -print)."
fi

# =============================================================================
# [host-detect-contract] check_env.sh must emit every HOST_*/WSL_* key compose
#     consumes, or a mount degrades to its placeholder (no GPU/X11/ssh-agent).
# =============================================================================
# `|| true`: a broken detector must fail THIS check, not abort the suite.
emitted="$(bash scripts/check_env.sh --makefile 2>/dev/null | awk -F' :=' '{print $1}' || true)"
# Anti-vacuous: an empty emit list means the detector broke, not "nothing to check".
[ "$(wc -w <<< "$emitted")" -ge 20 ] \
    || log_err "check_env.sh emitted $(wc -w <<< "$emitted") keys (expected ≥20) — detector output collapsed."
missing_emits=()
for var in $(grep -ohE '\$\{(HOST_[A-Z0-9_]+|WSL_LIB_DIR_MOUNT)' compose.yaml | tr -d '${' | sort -u); do
    grep -qx "$var" <<< "$emitted" || missing_emits+=("$var")
done
if [ "${#missing_emits[@]}" -eq 0 ]; then
    log_ok "Host detection contract: all compose HOST_*/WSL_* variables are emitted by check_env.sh."
else
    log_err "check_env.sh does not emit compose variable(s): ${missing_emits[*]}"
fi

# =============================================================================
# [compose-env-split] Check the effective model for every public profile.
# =============================================================================
group
if docker compose version >/dev/null 2>&1; then
    compose_model="$(probe_dir)/compose.json"
    if ! HOST_WORKSPACE_PATH="$ROOT_DIR" WORKSPACE_PATH=/workspace \
        APP_COMMAND=false ROS_LAUNCH_COMMAND=false \
        docker compose --env-file .env.example -p devkit-contract --profile '*' \
        -f compose.yaml config --format json > "$compose_model"; then
        log_err "Compose could not render all DevKit profiles."
    elif ! python3 - "$compose_model" <<'PYCOMPOSE'
import json
import sys

with open(sys.argv[1]) as source:
    services = json.load(source)["services"]

host_mounts = {"/workspace", "/cache", "/tmp/.X11-unix", "/tmp/.container_xauth",
               "/tmp/.container_xdg", "/tmp/ssh-auth.sock", "/usr/lib/wsl"}
for prefix, target in (("basic", "dev"), ("ros", "ros")):
    for profile in ("cpu", "igpu", "nvidia"):
        name = f"{prefix}-{profile}"
        service = services[name]
        mounts = {volume["target"] for volume in service["volumes"]}
        assert set(service["profiles"]) == {"abstract", name}, name
        assert service["build"]["target"] == target, name
        assert service["command"] == ["bash"], name
        assert "/opt/ros/" in str(service["healthcheck"]["test"]) if target == "ros" else (
            "kill -0 1" in str(service["healthcheck"]["test"])
        ), name
        assert host_mounts | {"/workspace/build", "/workspace/install", "/workspace/log"} <= mounts, name
        assert any(path.endswith("/.gitconfig") for path in mounts), name
        assert (service.get("runtime") == "nvidia") == (profile == "nvidia"), name
PYCOMPOSE
    then
        log_err "Rendered Compose profiles changed their mounts, commands, build targets, or healthchecks."
    fi
else
    [ "$(grep -cE '^    <<: \*(dev|ros-dev)-shared$' compose.yaml)" -eq 6 ] \
        || log_err "Compose must declare six public services when the plugin is unavailable."
fi
ok "Compose profiles inherit common host wiring and select their own build target and healthcheck."

# =============================================================================
# [apt-tag-filter] APT tag-filter contract (dependencies/apt*.txt tag system)
#     - no ros_distro  → apt_ros.txt must be skipped entirely
#     - runtime        → '# dev' / '# gui' entries must never appear
# =============================================================================
apt_dry() { DEVKIT_DRY_RUN=1 DEVKIT_DEPS_DIR="${ROOT_DIR}/dependencies" \
            bash scripts/util_apt_helper.sh install-packages "$@" 2>/dev/null; }
group
# Each selection is resolved ONCE; the loop below must not re-invoke the helper.
apt_all_nodistro="$(apt_dry all || true)"
apt_runtime_humble="$(apt_dry runtime humble || true)"
# Anti-vacuous: empty selections would make every assertion below pass trivially.
{ [ -n "$apt_all_nodistro" ] && [ -n "$apt_runtime_humble" ]; } \
    || log_err "APT dry-run selection came back empty — util_apt_helper.sh or the manifests broke."
grep -q '^ros-' <<< "$apt_all_nodistro" && log_err "install-packages without a distro must not select ROS packages (non-ROS image stages have no ROS apt repo)."
for tagged in $(awk -F'#' '/#[^#]*(dev|gui)([[:space:],]|$)/ && !/^[[:space:]]*#/ {gsub(/[[:space:]]/,"",$1); print $1}' dependencies/apt_ros.txt); do
    if grep -qF "${tagged//\$\{ROS_DISTRO\}/humble}" <<< "$apt_runtime_humble"; then
        log_err "runtime filter leaked a dev/gui package: ${tagged}"
    fi
done
# '!<distro>' drops a line for that distro alone: tf2-ros-py exists from
# Galactic, and the manifest written against Humble broke every Foxy build.
apt_tag_probe="$(probe_dir)"
printf 'a-${ROS_DISTRO}-x # runtime,ros2,!foxy\nb-${ROS_DISTRO}-y # runtime,ros2\n' > "$apt_tag_probe/apt_ros.txt"; : > "$apt_tag_probe/apt.txt"
apt_tag_foxy="$(DEVKIT_DRY_RUN=1 DEVKIT_DEPS_DIR="$apt_tag_probe" bash scripts/util_apt_helper.sh install-packages runtime foxy 2>/dev/null | tr '\n' ' ')"
apt_tag_humble="$(DEVKIT_DRY_RUN=1 DEVKIT_DEPS_DIR="$apt_tag_probe" bash scripts/util_apt_helper.sh install-packages runtime humble 2>/dev/null | tr '\n' ' ')"
{ [ "$apt_tag_foxy" = "b-foxy-y " ] && [ "$apt_tag_humble" = "a-humble-x b-humble-y " ]; } \
    || log_err "the '!<distro>' tag does not exclude per distro (foxy: '${apt_tag_foxy}', humble: '${apt_tag_humble}')."
# With NO distro the stage has no ROS repository, so a ros1/ros2 line — or a
# ${ROS_DISTRO} name, which expands to nothing — must be dropped rather than
# requested from Ubuntu as 'pkg--x'.
printf 'plain-pkg # runtime\nros-${ROS_DISTRO}-thing # runtime\ntagged # runtime,ros2\n' > "$apt_tag_probe/apt.txt"
apt_tag_nodistro="$(DEVKIT_DRY_RUN=1 DEVKIT_DEPS_DIR="$apt_tag_probe" bash scripts/util_apt_helper.sh install-packages runtime 2>/dev/null | tr '\n' ' ' || true)"
[ "$apt_tag_nodistro" = "plain-pkg " ] \
    || log_err "a no-distro selection keeps ROS-only entries (got: '${apt_tag_nodistro}'); the stage has no ROS repository."
rm -rf "$apt_tag_probe"
grep -qE '^ros-\$\{ROS_DISTRO\}-tf2-ros-py #.*!foxy' dependencies/apt_ros.txt \
    || log_err "apt_ros.txt requests tf2-ros-py on foxy, where the package does not exist (Galactic+): tag it '!foxy'."
grep -qE '^[^#]*lsb_release' scripts/util_apt_helper.sh \
    && log_err "util_apt_helper.sh calls lsb_release again; it drags python3 into every 20.04/22.04 base for a string /etc/os-release carries."
# One blinking mirror must not be a red build: apt retries when told to, and the
# kit's apt owner sets that policy for every context it runs in. A fresh
# template repository's FIRST CI run went red on an unreachable
# archive.ubuntu.com — the worst possible first impression, and nothing to do
# with the project.
if docker_live; then
    apt_retry_live="$( docker run --rm -v "${ROOT_DIR}/scripts/util_apt_helper.sh:/h.sh:ro" ubuntu:22.04 \
        bash -c 'bash /h.sh --help >/dev/null 2>&1; cat /etc/apt/apt.conf.d/80-devkit-retries 2>/dev/null' 2>/dev/null || true )"
    { grep -q 'Acquire::Retries' <<< "$apt_retry_live" && grep -q 'Timeout' <<< "$apt_retry_live"; } \
        || log_err "util_apt_helper.sh sets no bounded apt retry policy where it runs (got: '$(tr '\n' ' ' <<< "$apt_retry_live")'); a mirror that blinks fails the build, and one that hangs holds it."
fi
# A failed or incomplete check must fail CI. apt normally accepts partial
# index downloads, so the CI probes explicitly treat update warnings as errors.
apt_ci_updates="$(grep -c 'update -qq' .github/workflows/images.yml || true)"
apt_ci_strict="$(grep -c 'APT::Update::Error-Mode=any update -qq' .github/workflows/images.yml || true)"
[ "$apt_ci_updates" -gt 0 ] && [ "$apt_ci_updates" = "$apt_ci_strict" ] \
    || log_err "APT CI can accept a partial index: ${apt_ci_strict}/${apt_ci_updates} updates use strict error handling."
grep -qE 'continue-on-error: true|UBUNTU_ARCHIVE' .github/workflows/images.yml \
    && log_err "Image CI can pass after an unverified build or package check."
# Every container case is bounded: an unbounded one held the whole 30-minute job
# budget and the checks behind it never ran.
apt_ci_bare="$(grep -c '^ *docker run --rm' .github/workflows/images.yml || true)"
[ "${apt_ci_bare:-0}" = 0 ] \
    || log_err "${apt_ci_bare} container runs in images.yml are unbounded (prefix them with timeout); one hung mirror spends the job budget."
if docker_live; then
    apt_codename_live="$( docker run --rm -v "${ROOT_DIR}/scripts/util_apt_helper.sh:/h.sh:ro" -e DEBIAN_FRONTEND=noninteractive \
        ubuntu:22.04 bash -c 'bash /h.sh setup-ros-repo jazzy 2>&1; echo "rc=$?"' 2>/dev/null | tail -n 3 | tr '\n' ' ' || true )"
    grep -q 'published for Ubuntu noble' <<< "$apt_codename_live" && ! grep -q 'rc=0' <<< "$apt_codename_live" \
        || log_err "on a jammy base, 'setup-ros-repo jazzy' does not refuse by name (got: ${apt_codename_live})."
fi
# …and CI resolves the whole selection against each distro's own index, foxy included.
grep -qw 'foxy:final' .github/workflows/images.yml \
    || log_err "images.yml no longer resolves the package selection against foxy's own index (snapshot final); a package missing from one distro is found four minutes into a build."
# `make lint` is the CI style gate, so "Lint clean" must mean a checker ran on
# every tree the build can reach: a root-level project (cbuild's first choice)
# was never linted, and C/C++ sources with no clang-format installed reported
# clean. Against a stubbed interpreter that records what ruff was pointed at,
# and a symlink farm for PATH: read from the host's own PATH this probe measures
# whichever branch the RUNNER happens to have (ubuntu-latest ships
# clang-format), so all four answers are pinned here instead.
lint_probe="$(probe_dir config scripts)"
mkdir -p "$lint_probe/src" "$lint_probe/bin" "$lint_probe/venv"
: > "$lint_probe/CMakeLists.txt"; : > "$lint_probe/root.py"; : > "$lint_probe/src/a.cpp"
printf '#!/bin/sh\ncase "$*" in *"ruff --version"*) echo 0.6.0; exit 0 ;; esac\nprintf "%%s\\n" "$@" >> "%s/ruff.log"\nexit 0\n' \
    "$lint_probe" > "$lint_probe/venv/python3"; chmod +x "$lint_probe/venv/python3"
probe_farm "$lint_probe/bin" >/dev/null
lint_run() {   # lint_run [VAR=value…] → "<rc> <output>"; PATH is the farm alone
    local rc=0 out
    out="$( cd "$lint_probe" && PATH="$lint_probe/bin" WORKSPACE_PATH="$lint_probe" env "$@" \
      bash -c 'source config/util_paths.sh >/dev/null 2>&1; source config/util_aliases.sh >/dev/null 2>&1
               WS_VENV_PY='"$lint_probe"'/venv/python3 mlint' 2>&1 )" || rc=$?
    printf '%s %s' "$rc" "$out"
}
lint_out="$(lint_run DEVKIT_UNUSED=1)"
{ [ "${lint_out%% *}" -ne 0 ] && grep -q 'clang-format is not installed' <<< "$lint_out"; } \
    || log_err "mlint reports success (rc ${lint_out%% *}) with C/C++ sources present and no clang-format; the CI style gate is decorative."
# The escape hatch that same message advertises has to work, or fail-closed is
# a wall for a project that accepts an unchecked C/C++ half.
lint_out="$(lint_run DEVKIT_SKIP_CLANG_FORMAT=1)"
[ "${lint_out%% *}" -eq 0 ] \
    || log_err "DEVKIT_SKIP_CLANG_FORMAT=1 does not let mlint through (rc ${lint_out%% *}); the message names an escape hatch that is not one."
# And with a formatter present its verdict is mlint's: a stub that reports a
# violation must fail the gate, a clean one must pass it.
printf '#!/bin/sh\nexit 1\n' > "$lint_probe/bin/clang-format"; chmod +x "$lint_probe/bin/clang-format"
lint_out="$(lint_run DEVKIT_UNUSED=1)"
[ "${lint_out%% *}" -ne 0 ] \
    || log_err "mlint reports success while clang-format reports a violation; the C/C++ half is decorative."
printf '#!/bin/sh\nexit 0\n' > "$lint_probe/bin/clang-format"
lint_out="$(lint_run DEVKIT_UNUSED=1)"
[ "${lint_out%% *}" -eq 0 ] \
    || log_err "mlint fails (rc ${lint_out%% *}) with a clang-format that reports clean: ${lint_out#* }"
rm -f "$lint_probe/bin/clang-format"
# The escape hatch has to cross the container boundary: `docker exec` forwards
# none of the caller's environment, so DEVKIT_SKIP_CLANG_FORMAT set on the HOST
# reached nothing and `make lint` stayed red while telling the user to set it.
lint_fwd="$(DEVKIT_SKIP_CLANG_FORMAT=1 make -n lint 2>/dev/null | sed -n "s/.*CMD='\(.*\)'.*/\1/p" | head -n 1)"
case "$lint_fwd" in
    *DEVKIT_SKIP_CLANG_FORMAT=*mlint*) ;;
    *) log_err "'make lint' does not carry DEVKIT_SKIP_CLANG_FORMAT into the container (runs: '${lint_fwd:-nothing}'); the escape hatch mlint advertises does nothing from the host." ;;
esac
grep -qF "$lint_probe" "$lint_probe/ruff.log" 2>/dev/null && grep -qxF "$lint_probe" "$lint_probe/ruff.log" 2>/dev/null \
    || log_err "mlint does not point ruff at the repository root, where a root CMake project's python lives (args: $(tr '\n' ' ' < "$lint_probe/ruff.log" 2>/dev/null))."
# …and a CMake project's python tests must still run: ctest alone dropped them
# while `make test` stayed green.
mkdir -p "$lint_probe/build"; : > "$lint_probe/src/test_thing.py"
printf '#!/bin/sh\necho "ctest $*" >> "%s/run.log"\n' "$lint_probe" > "$lint_probe/bin/ctest"; chmod +x "$lint_probe/bin/ctest"
printf '#!/bin/sh\ncase "$*" in *pytest*) echo "pytest $*" >> "%s/run.log" ;; esac\nexit 0\n' "$lint_probe" > "$lint_probe/venv/py2"; chmod +x "$lint_probe/venv/py2"
( cd "$lint_probe" && PATH="$lint_probe/bin:$probe_min_path" WORKSPACE_PATH="$lint_probe" \
  bash -c 'source config/util_paths.sh >/dev/null 2>&1; source config/util_aliases.sh >/dev/null 2>&1
           WS_VENV_PY='"$lint_probe"'/venv/py2 mtest' ) >/dev/null 2>&1 || true
{ grep -q '^ctest ' "$lint_probe/run.log" && grep -q 'pytest' "$lint_probe/run.log"; } \
    || log_err "mtest on a CMake project runs '$(tr '\n' ' ' < "$lint_probe/run.log" 2>/dev/null)' — the python tests beside it are dropped and 'make test' stays green."
rm -rf "$lint_probe"

# ROS 1 rewrites BOTH sides of the master pairing: compose always sets a
# non-empty ROS_MASTER_URI (localhost), so a ':-' default never fired and under
# NETWORK_MODE=bridge the node looked for roscore inside its own container.
for ros1_case in "http://localhost:11311 rewritten" "http://127.0.0.1:11311 rewritten" "http://robot1:11311 kept"; do
    set -- $ros1_case
    ros1_out="$( ROS_DISTRO=noetic ROS_MASTER_URI="$1" bash -c 'source config/util_paths.sh >/dev/null 2>&1
        source config/init_ros_env.sh >/dev/null 2>&1; printf %s "$ROS_MASTER_URI"' 2>/dev/null || true )"
    case "$2" in
        rewritten) [ "$ros1_out" != "$1" ] || log_err "ROS 1 keeps ROS_MASTER_URI=$1; under bridge networking roscore is looked for inside the container." ;;
        kept)      [ "$ros1_out" = "$1" ] || log_err "ROS 1 rewrites an explicit ROS_MASTER_URI=$1 to '${ros1_out}'." ;;
    esac
done
# A half-initialised venv must be recoverable: an empty root-created .venv made
# every later mksync fail with uv's raw error and no way out.
grep -qE '^[^#]*clear=\(--clear\)' config/util_aliases.sh \
    || log_err "mkenv does not pass --clear when the venv directory exists without an interpreter; mksync then fails forever."

# mtest's CMake branch must RUN from build/: --test-dir arrived in CMake 3.20 and
# 20.04 (noetic) ships 3.16, which ignores the flag and tests the CWD instead —
# a green mtest that ran none of the project's tests. Against a ctest stub that
# records the directory it was started in.
mtest_probe="$(probe_dir config scripts)"
mkdir -p "$mtest_probe/build" "$mtest_probe/bin"
: > "$mtest_probe/CMakeLists.txt"
printf '#!/bin/sh\nprintf "%%s|%%s\\n" "$(pwd -P)" "$*" > "%s/ctest.log"\n' "$mtest_probe" > "$mtest_probe/bin/ctest"
chmod +x "$mtest_probe/bin/ctest"
( cd "$mtest_probe" && PATH="$mtest_probe/bin:$probe_min_path" WORKSPACE_PATH="$mtest_probe" \
  bash -c 'source config/util_aliases.sh >/dev/null 2>&1; mtest' ) >/dev/null 2>&1 || true
mtest_seen="$(cat "$mtest_probe/ctest.log" 2>/dev/null || echo '<ctest never ran>')"
mtest_want="$(cd "$mtest_probe/build" && pwd -P)"
case "$mtest_seen" in
    "${mtest_want}|"*) case "$mtest_seen" in
            *--test-dir*) log_err "mtest passes --test-dir, which CMake 3.16 (noetic) ignores (${mtest_seen})." ;;
        esac ;;
    *) log_err "mtest started ctest in '${mtest_seen%%|*}', not the build directory; on CMake 3.16 that runs the caller's cwd tests (${mtest_seen})." ;;
esac
rm -rf "$mtest_probe"
ok "APT tag-filter contract holds (no-distro selection excludes ros-*, runtime excludes dev/gui, '!<distro>' excludes per distro)."

# The user's GPU_MODE reaches the CONTAINER as written: intel and amd share the
# iGPU compose profile but are distinct vocabulary for the in-container `gpu`
# helper (iris vs radeonsi), and mapping the variable itself to 'igpu' before
# the export replaced the user's answer with the generic mesa path.
gpumode_probe="$(make_probe)"
# Appended, not --eval: that option needs GNU make 3.82 and macOS ships 3.81.
printf '\n__svc: ; @$(RESOLVE_SVC_MODE); echo "$$TARGET_SVC"\n' >> "$gpumode_probe/Makefile"
for gpumode_case in "intel igpu" "amd igpu" "cpu cpu" "nvidia nvidia"; do
    set -- $gpumode_case
    gpumode_out="$( cd "$gpumode_probe" && GPU_MODE="$1" make -pn help 2>/dev/null | sed -n 's/^GPU_MODE = //p' | head -n 1 || true )"
    [ "$gpumode_out" = "$1" ] \
        || log_err "GPU_MODE=$1 reaches the container as '${gpumode_out}'; the in-container gpu helper would pick the wrong driver."
    gpumode_svc="$( cd "$gpumode_probe" && GPU_MODE="$1" make __svc 2>/dev/null | tail -n 1 || true )"
    [ "${gpumode_svc##*-}" = "$2" ] \
        || log_err "GPU_MODE=$1 selects the compose service '${gpumode_svc}' (expected the -$2 profile)."
done
gpumode_rc=0; ( cd "$gpumode_probe" && GPU_MODE=bogus make -n build ) >/dev/null 2>&1 || gpumode_rc=$?
[ "$gpumode_rc" -ne 0 ] \
    || log_err "GPU_MODE=bogus is accepted; compose would fall back to a profile nobody asked for."
rm -rf "$gpumode_probe"
