#!/bin/bash
# Sourced by scripts/verify_repo.sh.
# =============================================================================
# [run-record] A batch job nobody watched must still be answerable later: which
#      image, on what the scheduler granted, against which data, and how it
#      ended. An unterminated record cannot tell "still running" from "died".
# =============================================================================
group
record_probe="$(probe_dir)"
mkdir -p "$record_probe/data"; echo "dataset-v7" > "$record_probe/data/VERSION"
: > "$record_probe/fake.sif"
(
    source config/util_paths.sh && devkit_require util_logging.sh && devkit_require util_sif_common.sh
    export SLURM_RUN_ROOT="$record_probe/runs" SLURM_DATA_ROOT="$record_probe/data"
    export SLURM_JOB_ID=4242 SLURM_JOB_PARTITION=gpu SLURM_JOB_NODELIST='node[01-02]' \
           SLURM_NTASKS=4 SLURM_CPUS_PER_TASK=8 SLURM_GPUS=4
    sif_record_run "$record_probe/fake.sif" && sif_record_exit 3
) >/dev/null 2>&1 || true
record_file="$(find "$record_probe/runs" -name 'devkit-4242-*.txt' -print -quit 2>/dev/null || true)"
if [ -z "$record_file" ]; then
    log_err "sif_record_run wrote no record under SLURM_RUN_ROOT."
else
    # The image identity, what was granted, the data, and how it ended — the four
    # questions a finished job cannot answer from its stdout alone.
    for record_key in image= job= started= partition= nodelist= ntasks= cpus_per_task= \
                      gpus= data_root= data_version=dataset-v7 finished= exit_status=3; do
        grep -q "^${record_key}" "$record_file" \
            || log_err "the run record omits '${record_key%%=*}'; a finished job cannot be traced back to it."
    done
    # The image PATH is not an identity, and the hash must say where it came
    # from: a sidecar copied blind describes the artifact that USED to be there.
    grep -qE '^sha256_(verified|at_bake)=[0-9a-f]{64}$' "$record_file" \
        || log_err "the run record carries no labelled image hash; the path alone does not identify the artifact."
    # With no sidecar the run had to hash what was actually on disk.
    grep -q '^sha256_verified=' "$record_file" \
        || log_err "the run record reports a bake-time hash for an artifact that has no sidecar."
fi

# A sidecar is trusted only while the artifact still matches the size recorded
# at bake; a replaced SIF must be hashed rather than described by the old value.
record_stale="$(probe_dir)"
printf 'original' > "$record_stale/a.sif"
(cd "$record_stale" && if command -v sha256sum >/dev/null; then sha256sum a.sif; else shasum -a 256 a.sif; fi) \
    > "$record_stale/a.sif.sha256"
printf 'artifact_bytes=%s\n' "$(wc -c < "$record_stale/a.sif" | tr -d ' ')" > "$record_stale/a.sif.provenance"
record_hash_line() {
    ( source config/util_paths.sh && devkit_require util_logging.sh && devkit_require util_sif_common.sh
      SLURM_RUN_ROOT="$record_stale/runs" sif_record_run "$record_stale/a.sif" ) >/dev/null 2>&1 || true
    sed -n 's/^\(sha256_[a-z_]*\)=.*/\1/p' "$record_stale/runs"/*.txt 2>/dev/null | head -1
    rm -rf "$record_stale/runs"
}
[ "$(record_hash_line)" = "sha256_at_bake" ] \
    || log_err "an untouched artifact does not reuse its bake-time hash; every launch would re-read the whole SIF."
printf 'replaced' > "$record_stale/a.sif"
if (
    source config/util_paths.sh && devkit_require util_logging.sh && devkit_require util_sif_common.sh
    export DEVKIT_VERIFY_SIF_HASH=1
    sif_resolve_identity "$record_stale/a.sif"
) >/dev/null 2>&1; then
    log_err "A same-size replacement passed strict SIF verification."
fi
printf 'REPLACED-and-longer' > "$record_stale/a.sif"
[ "$(record_hash_line)" = "sha256_verified" ] \
    || log_err "a REPLACED artifact still reports the bake-time hash; the record would name a SIF that is no longer there."
mkdir -p "$record_stale/stage" "$record_stale/published.sif.sha256"
printf 'old' > "$record_stale/published.sif"
printf 'new' > "$record_stale/stage/published.sif"
if (
    source config/util_paths.sh && devkit_require util_logging.sh && devkit_require util_sif_common.sh
    sif_publish_artifact "$record_stale/stage/published.sif" "$record_stale/published.sif" "$record_stale/a.sif.provenance"
) >/dev/null 2>&1 || [ "$(cat "$record_stale/published.sif")" != old ]; then
    log_err "Publishing over a directory at a sidecar path must fail before replacing the artifact."
fi
rm -rf "$record_stale"
if [ -n "$record_file" ]; then
    [ "$(stat -c '%a' "$record_file" 2>/dev/null || stat -f '%Lp' "$record_file")" = "600" ] \
        || log_err "the run record is not written 0600; run roots are shared on HPC."
fi
# Every path that OPENS a record must close it: a record with no exit status
# cannot be told apart from a job that is still running.
# Run the LOCAL SIF path for real, against a stub runtime: it opened a record
# above and used to exec the job away, so the record never gained an ending.
record_local="$(probe_dir config scripts)"
mkdir -p "$record_local/bin"
: > "$record_local/a.sif"
printf '#!/bin/sh\ncase "$*" in *"test -x /entrypoint.sh"*) exit 0 ;; *grep*) exit 1 ;; *WORKSPACE_PATH*) printf /workspace; exit 0 ;; esac\nexit 5\n' \
    > "$record_local/bin/apptainer"
chmod +x "$record_local/bin/apptainer"
record_local_rc=0
( PATH="$record_local/bin:$probe_min_path" WORKSPACE_PATH="$record_local" \
  SLURM_RUN_ROOT="$record_local/runs" SIF_FILE="$record_local/a.sif" \
  bash scripts/apptainer_run.sh --mode prod --env dev 'true' ) >/dev/null 2>&1 || record_local_rc=$?
record_local_file="$(find "$record_local/runs" -name 'devkit-local-*.txt' -print -quit 2>/dev/null || true)"
if [ -z "$record_local_file" ]; then
    log_err "a local SIF run writes no record under SLURM_RUN_ROOT."
else
    grep -q '^exit_status=5' "$record_local_file" \
        || log_err "a local SIF run leaves its record open (no exit status); it cannot be told apart from a job still running."
fi
[ "$record_local_rc" = "5" ] \
    || log_err "apptainer_run.sh returns ${record_local_rc}, not the job's 5; a wrapper that swallows the status breaks every caller's error handling."
rm -rf "$record_local"

# …and it must close on the JOB's status, not on the signal that interrupted
# `wait`. A single wait returned 143 and this shell exited while the job ran on.
record_sig="$(probe_dir)"
# Long enough to still be running when the signal lands, no longer.
printf 'trap "" TERM\nsleep 0.5\nexit 9\n' > "$record_sig/child.sh"
{
    printf 'source config/util_paths.sh && devkit_require util_logging.sh && devkit_require util_sif_common.sh\n'
    printf 'DEVKIT_RUN_RECORD=%s/rec; : > "$DEVKIT_RUN_RECORD"\n' "$record_sig"
    printf 'sif_run_and_record bash %s/child.sh || true\n' "$record_sig"
} > "$record_sig/parent.sh"
( bash "$record_sig/parent.sh" ) >/dev/null 2>&1 &
record_sig_pid=$!
sleep 0.15; kill -TERM "$record_sig_pid" 2>/dev/null || true
wait "$record_sig_pid" 2>/dev/null || true
record_sig_rc="$(sed -n 's/^exit_status=//p' "$record_sig/rec" 2>/dev/null || true)"
rm -rf "$record_sig"
[ "$record_sig_rc" = "9" ] \
    || log_err "a signalled run records exit_status='${record_sig_rc:-<none>}' instead of the job's 9; the record closes while the job is still running."
rm -rf "$record_probe"
ok "Run records carry image hash, granted resources, data version and exit status (0600)."

# =============================================================================
# [gpu-dispatch] Which run gets --nv. A GPU cannot be probed here, but the
#      DECISION can: inside an allocation the submitting node's hardware says
#      nothing about the compute node's, so only an explicit request counts.
# =============================================================================
group
gpu_probe="$(probe_dir)"
mkdir -p "$gpu_probe/with" "$gpu_probe/without"
printf '#!/bin/sh\nexit 0\n' > "$gpu_probe/with/nvidia-smi"; chmod +x "$gpu_probe/with/nvidia-smi"
# gpu_flags_for <bin-dir> <env assignments> — the flags sif_gpu_flags builds.
gpu_flags_for() {
    ( export PATH="$1:$probe_min_path"; shift; eval "export $*" 2>/dev/null
      source config/util_paths.sh && devkit_require util_logging.sh && devkit_require util_sif_common.sh
      sif_gpu_flags; printf '%s' "${GPU_FLAGS[*]-}" ) 2>/dev/null || true
}
# <label>|<bin-dir>|<env>|<expected>
while IFS='|' read -r gpu_label gpu_bin gpu_env gpu_want; do
    [ -n "$gpu_label" ] || continue
    gpu_got="$(gpu_flags_for "$gpu_probe/$gpu_bin" "$gpu_env")"
    [ "$gpu_got" = "$gpu_want" ] \
        || log_err "sif_gpu_flags: ${gpu_label} builds '${gpu_got}', expected '${gpu_want}'."
done <<'CASES'
GPU_MODE=cpu never asks for a GPU|with|GPU_MODE=cpu|
an explicit GPU_MODE=nvidia asks|without|GPU_MODE=nvidia|--nv
CUDA_VISIBLE_DEVICES is an explicit request|without|GPU_MODE=auto CUDA_VISIBLE_DEVICES=0|--nv
a GPU on THIS host counts outside an allocation|with|GPU_MODE=auto|--nv
no GPU on this host, no request|without|GPU_MODE=auto|
inside an allocation the local GPU means nothing|with|GPU_MODE=auto SLURM_JOB_ID=4242|
CASES
# …and WHICH devices reach the container. SLURM assigns them per task, so a
# value forwarded before srun hands every task the job-wide list and two tasks
# then fight over device 0.
gpu_task="$(probe_dir config scripts)"
mkdir -p "$gpu_task/bin"
: > "$gpu_task/a.sif"
# This task was given device 1; the job as a whole holds 0,1.
printf '#!/bin/sh\nshift\nCUDA_VISIBLE_DEVICES=1 exec "$@"\n' > "$gpu_task/bin/srun"
printf '#!/bin/sh\ncase "$*" in *"test -x /entrypoint.sh"*) exit 0 ;; *grep*) exit 1 ;; esac\nprintf "%%s" "${APPTAINERENV_CUDA_VISIBLE_DEVICES-<unset>}" > "%s/seen"\nexit 0\n' \
    "$gpu_task" > "$gpu_task/bin/apptainer"
chmod +x "$gpu_task/bin/srun" "$gpu_task/bin/apptainer"
( PATH="$gpu_task/bin:$probe_min_path" WORKSPACE_PATH="$gpu_task" \
  SLURM_JOB_ID=99 CUDA_VISIBLE_DEVICES=0,1 \
  bash scripts/slurm_run.sh "$gpu_task/a.sif" 'true' ) >/dev/null 2>&1 || true
gpu_seen="$(cat "$gpu_task/seen" 2>/dev/null || echo '<nothing>')"
[ "$gpu_seen" = "1" ] \
    || log_err "a srun task whose devices are '1' gives its container '${gpu_seen}'; every task would target the job-wide list."
# An EMPTY task list means this task was granted nothing, and must CLEAR the
# job-wide value — leaving it hands a CPU task GPUs another task is using.
printf '#!/bin/sh\nshift\nCUDA_VISIBLE_DEVICES= exec "$@"\n' > "$gpu_task/bin/srun"
rm -f "$gpu_task/seen"
( PATH="$gpu_task/bin:$probe_min_path" WORKSPACE_PATH="$gpu_task" \
  SLURM_JOB_ID=99 CUDA_VISIBLE_DEVICES=0,1 \
  bash scripts/slurm_run.sh "$gpu_task/a.sif" 'true' ) >/dev/null 2>&1 || true
gpu_empty="$(cat "$gpu_task/seen" 2>/dev/null || echo '<nothing>')"
# EMPTY, not absent: under --cleanenv an unset list lets CUDA enumerate every
# device the container can see, which is the opposite of "granted none".
[ "$gpu_empty" = "" ] \
    || log_err "a srun task granted NO devices gives its container '${gpu_empty}' (want an empty list); it would reach GPUs another task holds."
# Thread counts must follow the ALLOCATION. OpenMP and MKL size themselves from
# the cores visible on the NODE, so an 8-cpu grant on a 128-core node became 128
# threads over 8 cores — a silent collapse that also hurts the neighbours.
gpu_threads() {   # gpu_threads <env assignments>
    ( eval "export $1" 2>/dev/null
      source config/util_paths.sh && devkit_require util_logging.sh && devkit_require util_sif_common.sh
      sif_forward_env
      printf '%s' "${APPTAINERENV_OMP_NUM_THREADS-<unset>}" ) 2>/dev/null || true
}
[ "$(gpu_threads 'SLURM_CPUS_PER_TASK=8')" = "8" ] \
    || log_err "an 8-cpu allocation does not set OMP_NUM_THREADS; the container would size its thread pools from the whole node."
[ "$(gpu_threads 'SLURM_CPUS_PER_TASK=8 OMP_NUM_THREADS=2')" = "2" ] \
    || log_err "an explicit OMP_NUM_THREADS is overwritten by the allocation size; the knob would be unusable."
rm -rf "$gpu_probe" "$gpu_task"
ok "--nv follows an explicit request, never a login node; each srun task forwards only its own devices and its own core count."

# =============================================================================
# [slurm-submit] What reaches sbatch. No cluster here, but a stub sbatch shows
#      the argv exactly: the knobs must arrive, and a MISSING sbatch must stop
#      the job rather than run it — a "fallback to local execution" on a login
#      node is what gets an HPC account suspended.
# =============================================================================
group
submit_probe="$(probe_dir config scripts)"
mkdir -p "$submit_probe/bin"
: > "$submit_probe/artifact.sif"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/argv"\n' "$submit_probe" > "$submit_probe/bin/sbatch"
chmod +x "$submit_probe/bin/sbatch"

submit_run() {   # submit_run <extra PATH dir or empty>
    ( export PATH="${1:+$1:}$probe_min_path" WORKSPACE_PATH="$submit_probe" \
             SIF_FILE="$submit_probe/artifact.sif" \
             DEVKIT_SLURM_PARTITION=gpu DEVKIT_SLURM_GRES=gpu:2 \
             DEVKIT_SLURM_ARRAY=1-4 DEVKIT_SLURM_ACCOUNT=lab \
             DEVKIT_SLURM_NODES=2 DEVKIT_SLURM_NTASKS=8
      bash scripts/apptainer_run.sh --mode slurm --env dev 'python3 -c "pass"' ) 2>&1 || true
}

submit_out="$(submit_run "$submit_probe/bin")"
if [ ! -f "$submit_probe/argv" ]; then
    log_err "SIF_MODE=slurm never reached sbatch (output: ${submit_out})."
else
    # --chdir pins the cwd so the relative #SBATCH log paths land in the
    # workspace; --export=ALL survives sites that default to NONE and would
    # otherwise strip the forwarded ROS/DDS environment.
    for submit_flag in "--chdir=" "--export=ALL" "--partition=gpu" "--gres=gpu:2" \
                       "--array=1-4" "--account=lab" "--nodes=2" "--ntasks=8" "artifact.sif" "--sha256"; do
        grep -qF -- "$submit_flag" "$submit_probe/argv" \
            || log_err "sbatch never receives '${submit_flag}'; the knob is advertised but does not reach the scheduler."
    done
    # The command must arrive as ONE argument, or quoting is lost to word-splitting.
    grep -qxF 'python3 -c "pass"' "$submit_probe/argv" \
        || log_err "the job command reaches sbatch split across arguments; inner quoting is lost."
fi
submit_alias="$(probe_dir)/workspace-link"
ln -s "$submit_probe" "$submit_alias"
(
    export PATH="$submit_probe/bin:$probe_min_path" WORKSPACE_PATH="$submit_alias"
    export SIF_FILE="$submit_alias/artifact.sif" DEVKIT_REPO_ROOT=/compute/shared/devkit
    bash scripts/apptainer_run.sh --mode slurm --env dev -- 'command with spaces'
) >/dev/null 2>&1 || log_err "Submission failed with an explicit compute-node path."
for submit_arg in '--chdir=/compute/shared/devkit' '/compute/shared/devkit/artifact.sif' '--' 'command with spaces'; do
    grep -qxF -- "$submit_arg" "$submit_probe/argv" \
        || log_err "Submission lost compute-node path or argv: $submit_arg."
done
submitted_hash="$(grep -A1 -x -- '--sha256' "$submit_probe/argv" | tail -1 || true)"

# RUN_ARGS (what `make run-sif RUN_ARGS=…` exports) must beat the .env pair.
# The precedence was split across two files once, and a ROS_LAUNCH_COMMAND kept
# in .env silently replaced every RUN_ARGS a user typed.
rm -f "$submit_probe/argv"
( export PATH="$submit_probe/bin:$probe_min_path" WORKSPACE_PATH="$submit_probe" \
         SIF_FILE="$submit_probe/artifact.sif" \
         RUN_ARGS='from-run-args' ROS_LAUNCH_COMMAND='from-dotenv' APP_COMMAND='from-dotenv-too'
  bash scripts/apptainer_run.sh --mode slurm --env dev ) >/dev/null 2>&1 || true
grep -qxF 'from-run-args' "$submit_probe/argv" 2>/dev/null \
    || log_err "RUN_ARGS loses to the .env launch command (sbatch got: $(grep -E 'from-' "$submit_probe/argv" 2>/dev/null | tr '\n' ' '))."

# GPU_MODE reaches the runtime as the flag it names: amd asks for --rocm (which
# SLURM.md advertises), and the modes with no apptainer flag ask for nothing —
# igpu/intel used to fall through to --nv and request hardware nobody asked for.
for submit_gpu in "nvidia --nv" "amd --rocm" "igpu -" "intel -" "cpu -"; do
    set -- $submit_gpu
    submit_gpu_out="$( GPU_MODE="$1" bash -c 'source scripts/util_sif_common.sh >/dev/null 2>&1; sif_gpu_flags; printf %s "${GPU_FLAGS[*]:--}"' 2>/dev/null || true )"
    [ "$submit_gpu_out" = "$2" ] \
        || log_err "GPU_MODE=$1 gives apptainer '${submit_gpu_out}', expected '$2'."
done
# …and every knob a script consumes is documented, this one included.
{ [ ! -f docs/SLURM.md ] || grep -qF 'DEVKIT_VERIFY_SIF_HASH' docs/SLURM.md; } \
    || log_err "DEVKIT_VERIFY_SIF_HASH has a consumer in util_sif_common.sh but no documentation."

# The "not found" message must name the artifact the mode WRITES: -share is a
# dev-bake variant (mkenv --share) and prod never produces one, yet the probe
# fell through to it and told the user to look for a file that cannot exist.
submit_name="$(probe_dir)"
submit_name_out="$( WORKSPACE_PATH="$submit_name" COMPOSE_PROJECT_NAME=probe \
    bash scripts/apptainer_run.sh --mode prod --env dev 'true' 2>&1 || true )"
grep -qE 'probe-dev-prod-[a-z0-9]+\.sif' <<< "$submit_name_out" && ! grep -q 'share' <<< "$submit_name_out" \
    || log_err "a missing prod artifact is reported as a name prod never writes: ${submit_name_out%%$'\n'*}"
rm -rf "$submit_name"

# The dangerous one: no sbatch must NOT mean "run it here".
rm -f "$submit_probe/argv"
submit_norc=0
# apptainer present and RECORDING, sbatch absent: without the runtime any
# failure satisfied a bare "exits non-zero", so a local fallback would have
# passed. The proof is that the runtime was never invoked.
mkdir -p "$submit_probe/norun"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/ran"\n' "$submit_probe/norun" > "$submit_probe/norun/apptainer"
chmod +x "$submit_probe/norun/apptainer"
rm -f "$submit_probe/norun/ran"
( export PATH="$submit_probe/norun:$probe_min_path" WORKSPACE_PATH="$submit_probe" \
         SIF_FILE="$submit_probe/artifact.sif"
  bash scripts/apptainer_run.sh --mode slurm --env dev 'python3 -c "pass"' ) >/dev/null 2>&1 || submit_norc=$?
[ "$submit_norc" -ne 0 ] \
    || log_err "SIF_MODE=slurm without sbatch exits 0; a job you believed was queued ran on the login node."
[ ! -f "$submit_probe/norun/ran" ] \
    || log_err "SIF_MODE=slurm without sbatch ran the container locally (apptainer argv: $(tr '\n' ' ' < "$submit_probe/norun/ran"))."
grep -qE '^[^#]*Falling back to local execution' scripts/apptainer_run.sh \
    && log_err "apptainer_run.sh still falls back to local execution when sbatch is missing."

# `--` must hand the command through as ARGV: a command whose name starts with
# a dash can never run through `bash -c` (bash reads it as its own flag), and
# the %q-joined form landed as [-c] [echo\ hi].
submit_dash="$(probe_dir)"; mkdir -p "$submit_dash/bin"; : > "$submit_dash/art.sif"
printf '#!/bin/sh\nprintf "[%%s]" "$@" > "%s/argv"\n' "$submit_dash" > "$submit_dash/bin/apptainer"
chmod +x "$submit_dash/bin/apptainer"
( PATH="$submit_dash/bin:$probe_min_path" WORKSPACE_PATH="$submit_dash" SIF_FILE="$submit_dash/art.sif" \
  bash scripts/apptainer_run.sh --mode prod --env dev -- -c 'echo hi' ) >/dev/null 2>&1 || true
submit_dash_argv="$(cat "$submit_dash/argv" 2>/dev/null || echo '<apptainer never ran>')"
case "$submit_dash_argv" in
    *'[-c][echo hi]') ;;
    *) log_err "'-- -c <cmd>' does not reach the runtime as argv (got: ${submit_dash_argv##*.sif})." ;;
esac
# …and a prod artifact with no command says what is missing instead of starting
# a shell it does not have (--cleanenv strips APP_COMMAND; its entrypoint then
# exits 2 and the run record said "interactive").
rm -f "$submit_dash/argv"
submit_bare_rc=0
submit_bare_out="$( PATH="$submit_dash/bin:$probe_min_path" WORKSPACE_PATH="$submit_dash" SIF_FILE="$submit_dash/art.sif" \
    bash scripts/apptainer_run.sh --mode prod --env dev 2>&1 )" || submit_bare_rc=$?
{ [ "$submit_bare_rc" -eq 2 ] && grep -q 'No command to run' <<< "$submit_bare_out" && [ ! -f "$submit_dash/argv" ]; } \
    || log_err "'run-sif SIF_MODE=prod' with no command exits ${submit_bare_rc} and starts the artifact anyway."
rm -rf "$submit_dash"

# Inside an allocation the job must go through srun, or a --nodes=2 --ntasks=8
# allocation silently runs ONE process on ONE node and the other 7 shares idle.
# (srun spawns the processes; MPI transport is the application's business —
# DevKit wires no --mpi/PMI, which is why the README calls MPI unsupported.)
printf '#!/bin/sh\necho srun > "%s/launcher"\nshift\nexec "$@"\n' "$submit_probe" > "$submit_probe/bin/srun"
printf '#!/bin/sh\ncase "$*" in *"test -x /entrypoint.sh"*) exit 0 ;; *grep*) exit 1 ;; esac\nexit 0\n' \
    > "$submit_probe/bin/apptainer"
chmod +x "$submit_probe/bin/srun" "$submit_probe/bin/apptainer"
submit_launcher_for() {   # submit_launcher_for [job-id]
    rm -f "$submit_probe/launcher"
    ( export PATH="$submit_probe/bin:$probe_min_path" WORKSPACE_PATH="$submit_probe"
      [ -z "${1:-}" ] || export SLURM_JOB_ID="$1"
      bash scripts/slurm_run.sh "$submit_probe/artifact.sif" 'true' ) >/dev/null 2>&1 || true
    cat "$submit_probe/launcher" 2>/dev/null || echo none
}
[ "$(submit_launcher_for 4242)" = srun ] \
    || log_err "inside a SLURM allocation slurm_run.sh does not launch through srun; a --nodes=2 --ntasks=8 job would run one process on one node."
[ "$(submit_launcher_for)" = none ] \
    || log_err "outside an allocation slurm_run.sh still calls srun, which fails on a plain login shell."

printf 'new artifact' > "$submit_probe/artifact.sif"
submit_changed_rc=0
submit_changed_out="$(PATH="$submit_probe/bin:$probe_min_path" WORKSPACE_PATH="$submit_probe" SLURM_JOB_ID=4242 \
    bash scripts/slurm_run.sh "$submit_probe/artifact.sif" --sha256 "$submitted_hash" -- true 2>&1)" || submit_changed_rc=$?
{ [ "$submit_changed_rc" -eq 1 ] && grep -q 'SIF SHA-256 mismatch' <<< "$submit_changed_out" && [ ! -f "$submit_probe/launcher" ]; } \
    || log_err "The batch job didn't reject the replacement of its submitted SIF before srun."

# The boundary the README draws must stay drawn: no --mpi/PMI is wired anywhere.
# The property, not a phrasing: the README must say MPI is unsupported. srun
# spreads the tasks across nodes — that part is verified — but nothing wires a
# transport between them.
! upstream_checks || grep -qiE 'MPI.*(미지원|unsupported)' README.md \
    || log_err "README does not state that MPI is unsupported; srun spawns the tasks but no transport is wired between them."
rm -rf "$submit_probe"
ok "Every SLURM knob reaches sbatch as one argv, and a missing sbatch stops the job instead of running it locally."

# =============================================================================
# [slurm-defaults] The job defaults are spelled twice and cannot share code:
#      SLURM parses #SBATCH before any shell can expand a variable, so a bare
#      `sbatch` sees only the header, while `make run-sif` sends DEVKIT_SLURM_*
#      as flags that override it. They must still agree, or the same job asks
#      for different resources depending on how it was launched.
# =============================================================================
group
# <sbatch flag>:<DEVKIT_SLURM_ suffix>
for slurmdef_pair in job-name:JOB_NAME nodes:NODES ntasks:NTASKS \
                     cpus-per-task:CPUS_PER_TASK mem:MEM time:TIME \
                     output:OUTPUT error:ERROR signal:SIGNAL; do
    slurmdef_flag="${slurmdef_pair%%:*}"; slurmdef_knob="${slurmdef_pair##*:}"
    slurmdef_hdr="$(sed -n "s/^#SBATCH --${slurmdef_flag}=//p" scripts/slurm_run.sh | head -1)"
    slurmdef_env="$(sed -n "s/^# DEVKIT_SLURM_${slurmdef_knob}=//p" .env.example | head -1)"
    [ -n "$slurmdef_hdr" ] \
        || { log_err "scripts/slurm_run.sh has no '#SBATCH --${slurmdef_flag}'; a bare sbatch would fall back to the site default."; continue; }
    [ -n "$slurmdef_env" ] \
        || { log_err ".env.example does not advertise DEVKIT_SLURM_${slurmdef_knob}; the header default cannot be overridden without editing a tracked script."; continue; }
    [ "$slurmdef_hdr" = "$slurmdef_env" ] \
        || log_err "SLURM default '${slurmdef_flag}' drifted: #SBATCH says '${slurmdef_hdr}', .env.example says '${slurmdef_env}'."
    # …and each knob must actually become that flag, or .env is decoration.
    grep -qE "^[^#]*--${slurmdef_flag}=\\\$\\{DEVKIT_SLURM_${slurmdef_knob}\\}" scripts/apptainer_run.sh \
        || log_err "DEVKIT_SLURM_${slurmdef_knob} never becomes --${slurmdef_flag}; setting it in .env would do nothing."
done
# The batch shell only gets ADVANCE warning with the B: prefix; without it the
# trap in slurm_run.sh has KillWait (30 s by default) before SIGKILL.
case "$(sed -n 's/^#SBATCH --signal=//p' scripts/slurm_run.sh | head -1)" in
    B:*) ;;
    *)   log_err "#SBATCH --signal has no 'B:' prefix; the signal goes to the job steps and the batch shell's trap never runs early." ;;
esac
# SLURM opens --output BEFORE the batch script runs and does not create the
# directory, so the SUBMITTER has to. A mkdir inside slurm_run.sh is too late.
slurmdef_out="$(sed -n 's/^#SBATCH --output=//p' scripts/slurm_run.sh | head -1)"
awk -v dir="${slurmdef_out%%/*}" '
    /MODE" = "slurm"/         { inside = 1 }
    inside && /^fi$/          { inside = 0 }
    inside && /mkdir -p/ && index($0, dir) { found = 1 }
    inside && /exec sbatch/ && !found { exit 1 }
    END { exit found ? 0 : 1 }' scripts/apptainer_run.sh \
    || log_err "the slurm branch submits without creating '${slurmdef_out%%/*}/'; SLURM cannot open ${slurmdef_out} and the job fails before the script runs."
# The compute node reads the helpers from the SUBMIT-side path, so a workspace
# it cannot see must say exactly that — the failure used to be a bare
# "No such file or directory" naming neither the cause nor the fix.
slurmdef_far_rc=0
slurmdef_far="$( DEVKIT_REPO_ROOT=/devkit-nonexistent-node-local \
    bash scripts/slurm_run.sh /dev/null 'true' 2>&1 )" || slurmdef_far_rc=$?
grep -qi 'compute node' <<< "$slurmdef_far" \
    || log_err "a workspace the compute node cannot read fails without naming the cause; the raw message points at neither the filesystem nor DEVKIT_REPO_ROOT."
grep -q 'DEVKIT_REPO_ROOT' <<< "$slurmdef_far" \
    || log_err "the unreadable-workspace error does not mention DEVKIT_REPO_ROOT, which is the way out when the compute nodes see another path."
[ "$slurmdef_far_rc" -ne 0 ] \
    || log_err "a job whose workspace is unreachable exits 0; SLURM would record it as successful."
# …and the prerequisite must be written down, not only discovered at 3am.
[ ! -f docs/SLURM.md ] || grep -qE '(컴퓨트 노드|compute node).*(마운트|mount)' docs/SLURM.md \
    || log_err "docs/SLURM.md does not state that the workspace must sit on a filesystem the compute nodes mount."
ok "SLURM job defaults agree between #SBATCH and .env.example, every knob becomes its flag, and the submitter creates the log directory."
