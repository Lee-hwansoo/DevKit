#!/bin/bash
# =============================================================================
# scripts/check_preflight.sh — host toolchain preflight for `make build`.
# Docker + Compose v2 + BuildKit are hard requirements; without this check a
# minimal or podman-only host dies deep inside compose ("'compose' is not a
# command"). Exit 0 = ok (warnings allowed), 1 = blocking. GPU checks live in
# `make check`.
# =============================================================================

set -uo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../config/util_paths.sh" 2>/dev/null || { echo "  [ERROR] Cannot load config/util_paths.sh (broken checkout?)" >&2; exit 1; }  # host-only: never fall back to world-writable /tmp
devkit_require "util_logging.sh"
LOG_PREFIX="[Preflight]"

check_wsl() {
    local LOG_PREFIX="[WSL Check]" WSLCONFIG_CACHE WSLCONFIG WIN_HOME_RAW WIN_HOME
    if ! grep -qi microsoft /proc/version 2>/dev/null; then
        log_info "WSL2 not detected."
        return 0
    fi

    log_ok "WSL2 environment detected."

    # 1. Check systemd & Mirrored Networking
    if [ -f "/etc/wsl.conf" ] && grep -qi "systemd[[:space:]]*=[[:space:]]*true" /etc/wsl.conf; then
        log_ok "WSL2 systemd enabled (/etc/wsl.conf)."
    else
        log_warn "WSL2 systemd not enabled in /etc/wsl.conf. (Recommended for Docker service management)"
    fi

    # 2. Check GPU & GUI Acceleration
    if [ -e "/dev/dxg" ]; then
        log_ok "DirectX / D3D12 GPU device node (/dev/dxg) present."
    else
        log_warn "DirectX device node (/dev/dxg) not found. WSL2 GPU acceleration may be disabled."
    fi

    if [ -d "/mnt/wslg" ]; then
        log_ok "WSLg GUI subsystem available (/mnt/wslg)."
    fi

    # 3. Mirrored networking — required for ROS 2 DDS multicast to cross the
    # WSL2/Windows boundary; its absence is a classic silent discovery failure.
    # Cache successful Windows home lookups to avoid starting PowerShell every time.
    WSLCONFIG_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/devkit_wslconfig"
    if [ -s "$WSLCONFIG_CACHE" ]; then
        WSLCONFIG="$(cat "$WSLCONFIG_CACHE")"
    else
        WIN_HOME_RAW="$(devkit_timeout 10 powershell.exe -NoProfile -Command '$env:USERPROFILE' 2>/dev/null | tr -d '\r' || true)"
        WSLCONFIG=""
        if [ -n "$WIN_HOME_RAW" ]; then
            WIN_HOME="$(wslpath "$WIN_HOME_RAW" 2>/dev/null || true)"
            [ -n "$WIN_HOME" ] && WSLCONFIG="${WIN_HOME}/.wslconfig"
        fi
        if [ -n "$WSLCONFIG" ]; then
            mkdir -p "$(dirname "$WSLCONFIG_CACHE")" 2>/dev/null || true
            printf '%s' "$WSLCONFIG" > "$WSLCONFIG_CACHE" 2>/dev/null || true
        fi
    fi
    if [ -n "$WSLCONFIG" ] && [ -f "$WSLCONFIG" ] && grep -qi 'networkingMode[[:space:]]*=[[:space:]]*mirrored' "$WSLCONFIG"; then
        log_ok "Mirrored networking enabled (.wslconfig) — DDS multicast reaches the Windows host."
    elif [ -n "$WSLCONFIG" ]; then
        log_warn "networkingMode=mirrored not set in ${WSLCONFIG} — ROS 2 nodes on the Windows side will not be discovered."
        log_warn "Fix (Windows 11 22H2+): add '[wsl2]' + 'networkingMode=mirrored' there, then 'wsl --shutdown'."
        log_warn "On Windows 10 use ROS_LOCALHOST_ONLY=1 or a DDS discovery server instead."
    else
        log_info "Could not locate Windows .wslconfig — skipping networking audit."
    fi
}

# check [cli-convention]: --help answers, a typo is refused. This once ran the
# full audit and reported success for `check_preflight.sh --fix`.
case "${1:-}" in
    ""|--check|--wsl) ;;
    -h|--help)
        echo "Usage: check_preflight.sh [--check|--wsl]   (audit Docker prerequisites, optionally with WSL; --wsl runs only WSL diagnostics)"
        exit 0 ;;
    *) log_error "Unknown option: $1"; exit 2 ;;
esac

# Strip colour when piped/redirected or NO_COLOR is set (see util_logging.sh).
declare -F devkit_auto_color >/dev/null 2>&1 && devkit_auto_color

if [ "${1:-}" = --wsl ]; then
    check_wsl
    exit 0
fi

errors=0
warnings=0
# The host tools every workflow reaches for. Kept as a table so check
# [host-prereqs] can hold it and docs/DEPENDENCIES.md to the same list.
# name|blocking|why
HOST_REQUIRED='python3|yes|repository verification and host detection
git|yes|make adopt, the git_commit in a baked artifact, safe.directory
curl|no|make update-gpg fetches the archive signing keys
gpg|no|make update-gpg verifies those keys
xauth|no|GUI forwarding writes the X cookie the container reads
gh|no|make ci switches GitHub Actions on and off'
# The one prerequisite that is not a tool: every host-detection cache and
# placeholder is written into the workspace, and a read-only checkout (an NFS
# mount, a ':ro' bind in CI) otherwise produced ~20 contract failures that each
# accused the code of a defect it does not have.
if [ ! -w . ]; then
    log_error "The workspace is not writable: $(pwd)"
    log_info  "Host detection caches and placeholder mount sources are written here." >&2
    errors=$((errors + 1))
fi

while IFS='|' read -r tool blocking why; do
    [ -n "$tool" ] || continue
    command -v "$tool" >/dev/null 2>&1 && continue
    if [ "$blocking" = yes ]; then
        log_error "${tool} is required on the host: ${why}."
        errors=$((errors + 1))
    else
        log_warn "${tool} not found: ${why}."
        warnings=$((warnings + 1))
    fi
done <<< "$HOST_REQUIRED"

docker_runtimes=""
if ! command -v docker >/dev/null 2>&1; then
    log_error "Docker CLI not found in PATH."
    log_detail  "Install Docker Engine (native Linux) or Docker Desktop with WSL2 integration." >&2
    errors=$((errors + 1))
else
    # Query only the runtime names and reuse the result for the GPU check.
    if ! docker_runtimes="$(devkit_docker_runtimes)"; then
        docker_runtimes=""
        log_error "Docker daemon is not reachable."
        log_detail  "Native Linux: 'sudo systemctl start docker' and add your user to the 'docker' group ('sudo usermod -aG docker \$USER', then re-login)." >&2
        log_detail  "WSL2: start Docker Desktop and enable integration for this distro." >&2
        errors=$((errors + 1))
    fi

    # 3. Compose v2 plugin (the Makefile invokes 'docker compose', not 'docker-compose')
    compose_version="$(docker compose version --short 2>/dev/null || true)"
    if [ -z "$compose_version" ]; then
        log_error "'docker compose' (Compose v2 plugin) is not available — this project requires it."
        if command -v docker-compose >/dev/null 2>&1; then
            log_detail "Found legacy 'docker-compose' (v1), which is NOT used. Install the Compose v2 plugin (package 'docker-compose-plugin')." >&2
        else
            log_detail "Install the Docker Compose v2 plugin (package 'docker-compose-plugin')." >&2
        fi
        errors=$((errors + 1))
    elif ! awk -F. '{gsub(/^v/, ""); exit !($1 > 2 || ($1 == 2 && $2 >= 24))}' <<< "$compose_version"; then
        log_error 'Docker Compose 2.24+ is required for service-scoped teardown.'
        errors=$((errors + 1))
    fi

    # 4. BuildKit (the Dockerfile uses --mount=type=cache/bind, which require BuildKit)
    if ! docker buildx version >/dev/null 2>&1 || [ "${DOCKER_BUILDKIT:-1}" = 0 ]; then
        log_error "BuildKit/buildx is required and must be enabled."
        log_detail "The Dockerfile requires BuildKit. Export DOCKER_BUILDKIT=1 or install the buildx plugin ('docker-buildx-plugin')." >&2
        errors=$((errors + 1))
    fi
fi

if [ -n "${docker_runtimes// /}" ] && ! grep -qw nvidia <<< "$docker_runtimes"; then
    if [ "${GPU_MODE:-auto}" = nvidia ]; then
        log_error "GPU_MODE=nvidia, but Docker has no NVIDIA runtime (nvidia-container-toolkit)."
        log_detail  "Fix: sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker" >&2
        errors=$((errors + 1))
    elif [ "${HAS_NVIDIA:-false}" = true ]; then
        log_warn "NVIDIA GPU detected, but Docker has no NVIDIA runtime configured."
        log_detail "Fix: sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker" >&2
        log_detail "Until then DevKit falls back to the iGPU/CPU profile." >&2
        warnings=$((warnings + 1))
    fi
fi

if [ "$errors" -gt 0 ]; then
    log_error "Preflight failed: ${errors} blocking issue(s), ${warnings} warning(s). Resolve the above before 'make build'."
    exit 1
fi

if [ "$warnings" -gt 0 ]; then
    log_warn "Preflight passed with ${warnings} warning(s)."
else
    log_ok "Host prerequisites present (docker, compose v2, BuildKit, python3, git)."
fi
if [ "${1:-}" = --check ] && [ "${IS_WSL:-false}" = true ]; then
    check_wsl
fi
exit 0
