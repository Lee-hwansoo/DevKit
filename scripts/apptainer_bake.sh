#!/bin/bash
# =============================================================================
# scripts/apptainer_bake.sh — bake a development snapshot or a production
# runtime into an Apptainer SIF artifact.
# Usage: apptainer_bake.sh [--mode dev|prod] [--env ros|dev] [--share]
# =============================================================================
set -euo pipefail

# WS_ROOT comes from util_paths.sh, which ignores a WORKSPACE_PATH that is not a
# DevKit tree on THIS machine — the Makefile exports the container path.
source "$(dirname "${BASH_SOURCE[0]}")/../config/util_paths.sh" 2>/dev/null || { echo "  [ERROR] Cannot load config/util_paths.sh (broken checkout?)" >&2; exit 1; }
devkit_require "util_logging.sh"
devkit_require "util_sif_common.sh"
LOG_PREFIX="[Bake]"

if [ "${1:-}" = --import-oci ]; then
    if [ $# -ne 2 ] || [[ "$2" != *.oci.tar ]]; then
        log_error 'Usage: apptainer_bake.sh --import-oci <archive.oci.tar>'
        exit 2
    fi
    archive="$(cd "$(dirname "$2")" && pwd -P)/${2##*/}"
    sif="${SIF_FILE:-${archive%.oci.tar}.sif}"
    DEVKIT_VERIFY_SIF_HASH=1 sif_resolve_identity "$archive"
    [ "$SIF_PROVENANCE_MATCHES" = true ] || { log_error "Build provenance does not match $archive."; exit 1; }
    runtime="$(sif_runtime)"
    stage="$(mktemp -d "$(dirname "$sif")/.devkit-bake.XXXXXX")"
    trap 'rm -rf "$stage"' EXIT
    staged="$stage/${sif##*/}"
    sif_run_and_record "$runtime" build --force "$staged" "docker-archive://$archive"
    sif_publish_artifact "$staged" "$sif" "${archive}.provenance"
    log_ok "SIF artifact baked successfully: $sif"
    exit 0
fi

MODE="dev"
ENV_NAME="${ENV:-ros}"
SHARE_MODE="false"

while [ $# -gt 0 ]; do
    case "$1" in
        --mode) [ $# -ge 2 ] || { log_error "--mode needs a value (dev|prod)"; exit 2; }
                MODE="$2"; shift 2 ;;
        --env)  [ $# -ge 2 ] || { log_error "--env needs a value (ros|dev)"; exit 2; }
                ENV_NAME="$2"; shift 2 ;;
        --share) SHARE_MODE="true"; shift ;;
        -h|--help)
            echo "Usage: apptainer_bake.sh [--mode dev|prod] [--env ros|dev] [--share]"
            echo "       apptainer_bake.sh --import-oci <archive.oci.tar>"
            exit 0 ;;
        *) log_error "Unknown option: $1"; exit 2 ;;
    esac
done

sif_require_choice --mode "$MODE" dev prod || exit 2
sif_require_choice --env "$ENV_NAME" ros dev || exit 2
if [ "$SHARE_MODE" = "true" ] && [ "$MODE" = "prod" ]; then
    log_error "--share is a dev-snapshot option; prod builds always install a self-contained venv."
    exit 2
fi

BAKE_FORMAT="${BAKE_FORMAT:-sif}"
sif_require_choice BAKE_FORMAT "$BAKE_FORMAT" sif oci || exit 2
RUNTIME=""
if [ "$BAKE_FORMAT" = sif ]; then
    RUNTIME="$(sif_runtime)" || {
        # Apptainer has no macOS build, so there the format is the answer; on
        # Linux it is simply not installed and the hint read as nonsense.
        if [ "$(uname -s)" = Darwin ]; then
            log_detail 'macOS has no Apptainer: use BAKE_FORMAT=oci here and convert the archive on Linux.' >&2
        else
            log_detail 'Install apptainer (or singularity), or use BAKE_FORMAT=oci and convert the archive elsewhere.' >&2
        fi
        exit 1; }
fi
# Direct script calls need the same .env/default pairing and host IDs as make.
detected_env="$(bash "${WS_ROOT}/scripts/check_env.sh")" || exit 1
eval "$detected_env"
TARGETARCH="$(sif_arch)"
sif_require_choice TARGETARCH "$TARGETARCH" amd64 arm64 || exit 2
COMPOSE_PROJECT="$(sif_project_name)"
# --share bakes a different artifact (system-site-packages venv): give it its
# own filename so the two dev variants stop overwriting each other.
SHARE_SUFFIX=""
[ "$SHARE_MODE" = "true" ] && SHARE_SUFFIX="-share"
SIF_FILE="${SIF_FILE:-${WS_ROOT}/${COMPOSE_PROJECT}-${ENV_NAME}-${MODE}${SHARE_SUFFIX}-${TARGETARCH}.sif}"
IMAGE_TAG="${IMAGE_TAG:-$(devkit_env_setting IMAGE_TAG)}"
GIT_COMMIT="$(git -C "${WS_ROOT}" rev-parse --short HEAD 2>/dev/null || echo unknown)"
# PROD_FULL_CUDA is the SIF's own knob for the FULL_CUDA build arg. FULL_CUDA
# belongs to the compose dev image and make exports it, so reading it here
# let a dev setting silently decide the artifact.
FULL_CUDA="${PROD_FULL_CUDA:-false}"
[ "$FULL_CUDA" = "1" ] && FULL_CUDA="true"

# Pass the release pin policy into every stage that imports dependencies.
[ "$MODE" = "prod" ] && DEVKIT_REQUIRE_PINNED="${DEVKIT_REQUIRE_PINNED:-1}"

BUILD_ARGS=(
    --build-arg "BASE_IMAGE=${BASE_IMAGE:-ubuntu:22.04}"
    --build-arg "WORKSPACE_PATH=${WORKSPACE_PATH:-/workspace}"
    --build-arg "CONTAINER_USER=${CONTAINER_USER:-user}"
    --build-arg "USER_UID=${HOST_UID:-1000}"
    --build-arg "USER_GID=${HOST_GID:-1000}"
    --build-arg "ROS_DISTRO=${ROS_DISTRO:-humble}"
    --build-arg "FULL_CUDA=${FULL_CUDA}"
    --build-arg "IMAGE_TAG=${IMAGE_TAG:-latest}"
    --build-arg "SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-}"
    --build-arg "DEVKIT_STRIP_SOURCE=${DEVKIT_STRIP_SOURCE:-}"
    --build-arg "DEVKIT_FAIL_ON_SOURCE=${DEVKIT_FAIL_ON_SOURCE:-}"
    --build-arg "GIT_COMMIT=${GIT_COMMIT}"
    --build-arg "DEVKIT_REQUIRE_PINNED=${DEVKIT_REQUIRE_PINNED:-0}"
    --build-arg "COMPOSE_PROJECT_NAME=${COMPOSE_PROJECT}"
)

# Forward the remaining Dockerfile knobs only when set, so unset ones keep
# their Dockerfile defaults (--build-arg KEY= would override with empty).
# Without CUDA_VERSION in particular, a SIF baked on a GPU host silently
# ships with no CUDA while the equivalent compose build installs it.
# Read through the SAME two layers make renders (.env, then .env.example), or a
# direct script call silently ignored every one of them: a CUDA_VERSION or a
# ROS_SNAPSHOT_DATE set in .env produced an image without it, and the host's own
# LANG/TZ leaked in where make had substituted the committed defaults.
for arg in APT_SNAPSHOT_DATE APT_SNAPSHOT_FALLBACK ROS_SNAPSHOT_DATE STRICT_GPG_CHECK OPENCV_CUDA \
           UV_VERSION UV_PYTHON UV_EXTRA TARGETARCH \
           SYS_PYTHON_EXE UV_SYNC_FLAGS CMAKE_EXTRA_ARGS COLCON_EXTRA_FLAGS \
           CMAKE_C_STANDARD CMAKE_CXX_STANDARD CUDA_VERSION CUDNN_VERSION LANG TZ; do
    value="${!arg:-$(devkit_env_setting "$arg")}"
    [ -n "$value" ] && BUILD_ARGS+=(--build-arg "${arg}=${value}")
done

TEMP_ARCHIVE="$(mktemp "${TMPDIR:-/tmp}/devkit-bake.XXXXXX")"
trap 'rm -f "$TEMP_ARCHIVE"' EXIT

if [ "$MODE" = "dev" ]; then
    BASE_TARGET="$ENV_NAME"
    DOCKER_IMG="${COMPOSE_PROJECT}_${ENV_NAME}_snapshot:latest"
    SYNC_FLAG=""
    [ "$SHARE_MODE" = "true" ] && SYNC_FLAG="--share"

    log_info "Building dev snapshot image (target=${BASE_TARGET})..."
    docker build --platform "linux/${TARGETARCH}" \
        -f "${WS_ROOT}/docker/Dockerfile" \
        --target "$BASE_TARGET" \
        "${BUILD_ARGS[@]}" \
        -t "${COMPOSE_PROJECT}_${ENV_NAME}_base:latest" "${WS_ROOT}"

    docker build --platform "linux/${TARGETARCH}" -t "$DOCKER_IMG" -f - "${WS_ROOT}" <<EOF
FROM ${COMPOSE_PROJECT}_${ENV_NAME}_base:latest
COPY . ${WORKSPACE_PATH:-/workspace}
RUN DEVKIT_BUILD_TYPE=${DEVKIT_BUILD_TYPE:-dev} bash -lc "source ${WORKSPACE_PATH:-/workspace}/config/util_aliases.sh && mksync ${SYNC_FLAG}"
WORKDIR ${WORKSPACE_PATH:-/workspace}
EOF
else
    DOCKER_IMG="${COMPOSE_PROJECT}_${ENV_NAME}_prod:latest"

    log_info "Building production runtime image (PROD_ENV=${ENV_NAME})..."
    docker build --platform "linux/${TARGETARCH}" \
        -f "${WS_ROOT}/docker/Dockerfile" \
        --target prod-runtime --build-arg "PROD_ENV=${ENV_NAME}" \
        "${BUILD_ARGS[@]}" \
        -t "$DOCKER_IMG" "${WS_ROOT}"
fi

actual_arch="$(docker image inspect --format '{{.Architecture}}' "$DOCKER_IMG")"
[ "$actual_arch" = "$TARGETARCH" ] || { log_error "Image architecture mismatch: $actual_arch != $TARGETARCH"; exit 1; }

# Record the OCI identity and declared base. A local tag may refer to a
# different image from BuildKit's base, so only an explicit digest is recorded.
write_provenance() {
    local base="${BASE_IMAGE:-ubuntu:22.04}" digest=""
    case "$base" in *@sha256:*) digest="${base##*@}" ;; esac
    {
        printf 'oci_image_id=%s\n' "$(docker image inspect --format '{{.Id}}' "$DOCKER_IMG")"
        printf 'base_image=%s\n'   "$base"
        printf 'base_digest=%s\n' "$digest"
        printf 'git_commit=%s\narch=%s\ndevkit_version=%s\n' \
            "$GIT_COMMIT" "$TARGETARCH" "$(cat "${WS_ROOT}/VERSION" 2>/dev/null || echo unknown)"
    }
}
docker save -o "$TEMP_ARCHIVE" "$DOCKER_IMG"
artifact="$SIF_FILE"
if [ "$BAKE_FORMAT" = oci ]; then
    artifact="${SIF_FILE%.sif}.oci.tar"
fi
stage="$(mktemp -d "$(dirname "$artifact")/.devkit-bake.XXXXXX")"
staged="$stage/${artifact##*/}"
trap 'rm -rf "$stage"; rm -f "$TEMP_ARCHIVE"' EXIT
if [ "$BAKE_FORMAT" = oci ]; then
    mv "$TEMP_ARCHIVE" "$staged"
else
    log_info "Converting Docker image to SIF artifact: $artifact..."
    sif_run_and_record "$RUNTIME" build --force "$staged" "docker-archive://${TEMP_ARCHIVE}"
fi
write_provenance > "$stage/build.provenance"
sif_publish_artifact "$staged" "$artifact" "$stage/build.provenance"
if [ "$BAKE_FORMAT" = oci ]; then
    log_ok "Docker/OCI transport archive: $artifact"
    log_detail "On Linux: bash scripts/apptainer_bake.sh --import-oci '${artifact##*/}'"
else
    log_ok "SIF artifact baked successfully: $artifact"
fi
