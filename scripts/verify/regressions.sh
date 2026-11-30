#!/bin/bash
# Sourced by scripts/verify_repo.sh.
# =============================================================================
# [legacy-bash] The support matrix claims bash 3.2 (macOS, and the RHEL 7/8
#      SLURM login nodes): RUN the shared helpers and the host CLIs there, not
#      just `bash -n` them. Syntax passes on constructs whose behaviour differs,
#      and the macOS runner answers with whatever bash is first on its PATH.
# =============================================================================
# The class, checked statically first: five of these reached the macOS runner
# before anything noticed, each because a probe asked the HOST for a tool only
# GNU userland has. One table, over every file that runs on a host — this suite
# included, since its own probes are what kept breaking. The rule lines carry a
# tab, which is how they exclude themselves from their own scan.
# Container helpers use Linux userland and are outside the host checks.
legacy_host_files="Makefile $(ls scripts/*.sh config/*.sh \
    | grep -vE 'check_hardware\.sh|util_aliases\.sh|util_setup_links\.sh' | tr '\n' ' ')"
while IFS="$(printf '\t')" read -r legacy_pat legacy_why; do
    [ -n "$legacy_pat" ] || continue
    legacy_hits="$(grep -nE "^[^#]*${legacy_pat}" $legacy_host_files 2>/dev/null | grep -v "$(printf '\t')" || true)"
    [ -z "$legacy_hits" ] \
        || log_err "host-side code uses ${legacy_why}: $(cut -d: -f1,2 <<< "$legacy_hits" | tr '\n' ' ')"
done <<'LEGACY_RULES'
sed.*\\[|+?]	GNU-only BRE in a sed expression; BSD sed reads the escape as a literal and matches nothing
make --eval	make --eval, which is GNU make 3.82+ (macOS ships 3.81)
grep -[a-zA-Z]*P 	grep -P, a GNU extension
(^|[^-_[:alnum:]])timeout +[0-9]	a bare timeout; macOS has neither it nor gtimeout, so use devkit_timeout
\$\(python3 -c[^)]*yaml	a value read out of PyYAML, which the macOS interpreter does not have (a guarded capability test is fine)
readlink -f	readlink -f, which macOS does not support (use devkit_resolve_path)
grep -[a-zA-Z]*E.*(\(\||\|\))	an empty branch in an ERE alternation; BSD grep answers "empty (sub)expression" and exits 2
LEGACY_RULES
if docker_live; then
    legacy_out="$(docker run --rm -v "${ROOT_DIR}:/w:ro" -w /w -e SOURCED_ONLY="$sourced_only" bash:3.2 bash -c '
        [ "${BASH_VERSINFO[0]}" = 3 ] || { echo "WRONG-BASH ${BASH_VERSION}"; exit 1; }
        for s in scripts/*.sh; do
            case " $SOURCED_ONLY " in *" ${s##*/} "*) continue ;; esac
            bash "$s" --help >/dev/null 2>&1 || echo "HELP-FAILED $s"
        done
        source config/util_paths.sh >/dev/null 2>&1 || { echo "SOURCE-FAILED util_paths"; exit 1; }
        source scripts/util_logging.sh >/dev/null 2>&1 || { echo "SOURCE-FAILED util_logging"; exit 1; }
        printf "K=one\nK=two\n" > /tmp/legacy.env
        [ "$(devkit_env_value K /tmp/legacy.env)" = two ] || echo "BROKEN devkit_env_value"
        [ "$(devkit_resolve_path scripts/../config)" = /w/config ] || echo "BROKEN devkit_resolve_path"
        devkit_is_true yes || echo "BROKEN devkit_is_true"
        devkit_timeout 2 true || echo "BROKEN devkit_timeout"
        devkit_env_entries config >/dev/null 2>&1 || true
        VIRTUAL_ENV_PROMPT="(name) "; devkit_venv_prompt
        [ "$VIRTUAL_ENV_PROMPT" = name ] || echo "BROKEN devkit_venv_prompt"
        # The recipe in `make gpus` probes device nodes with compgen -G.
        compgen -G "/dev/null" >/dev/null 2>&1 || echo "BROKEN compgen-G"
        echo LEGACY-OK' 2>&1 | grep -vE '^\s*$' || true)"
    # Any diagnostic on the way counts, not just a failed test: bash 3.2 prints
    # "bad substitution" for a bash-4 expansion and CARRIES ON, so a probe that
    # only watched exit codes reported a helper working that had already failed.
    legacy_bad="$(grep -E 'WRONG-BASH|HELP-FAILED|SOURCE-FAILED|BROKEN|bad substitution|syntax error|unexpected|command not found' <<< "$legacy_out" | tr '\n' ' ' || true)"
    { grep -q '^LEGACY-OK$' <<< "$legacy_out" && [ -z "$legacy_bad" ]; } \
        || log_err "the shared helpers or a host CLI do not run under bash 3.2, which the support matrix claims: ${legacy_bad:-no LEGACY-OK marker}"
    { grep -q '^LEGACY-OK$' <<< "$legacy_out" && [ -z "$legacy_bad" ]; } \
        && log_ok "The helpers and every host CLI run under real bash 3.2 (macOS / RHEL SLURM nodes)."
else
    log_warn "bash 3.2 execution skipped (no docker): here the macOS/SLURM-node claim rests on CI alone."
fi

# =============================================================================
# [doc-references] Every check slug cited in docs or comments must resolve.
#      Numbered ids drifted silently — two checks were both cited as [22].
# =============================================================================
cited="$( { grep -rhoE '(check|verify|verify`) \[[a-z][a-z-]+\]' README.md docs/*.md docker/Dockerfile \
             config/*.sh scripts/*.sh 2>/dev/null || true; } | grep -oE '\[[a-z][a-z-]+\]' | tr -d '[]' | sort -u)"
# Anti-vacuous: the citations exist (docs reference the suite in several places).
[ "$(wc -w <<< "$cited")" -ge 5 ] \
    || log_err "check-citation scan collapsed ($(wc -w <<< "$cited") found) — did the reference style change?"
dangling=()
for slug in $cited; do
    grep -q "^# \[${slug}\]" "$VERIFY_DIR"/*.sh || dangling+=("$slug")
done
if [ "${#dangling[@]}" -eq 0 ]; then
    log_ok "Every documented check citation resolves ($(wc -w <<< "$cited") slugs cited)."
else
    log_err "Docs/comments cite check(s) that do not exist: ${dangling[*]}"
fi

# The two upstream-merge recipes must not contradict each other: a path the
# selective one takes from upstream cannot be one the whole-tree one puts back,
# or the same file changes hands depending on which recipe you read. VERSION is
# the case that bites — restored, it pins `make status` and the release
# manifest to a revision this checkout no longer is.
if upstream_checks && [ -f docs/DEVELOPMENT.md ]; then
    merge_paths() {   # merge_paths <command prefix> — its arguments, continuations joined, code fences only
        awk -v pat="$1" '
            /^```/ { code = !code; next }
            code && index($0, pat) {
                joined = $0
                while (joined ~ /\\$/) { sub(/\\$/, "", joined); getline nxt; joined = joined nxt }
                sub(/#.*/, "", joined); print joined }' docs/DEVELOPMENT.md \
        | tr ' ' '\n' | grep -vE '^(git|checkout|upstream/main|HEAD|--)$' | grep -v '^$' | sort -u
    }
    merge_take="$(merge_paths 'git checkout upstream/main -- ')"
    merge_keep="$(merge_paths 'git checkout HEAD -- ')"
    { [ "$(grep -c . <<< "$merge_take")" -ge 5 ] && [ "$(grep -c . <<< "$merge_keep")" -ge 5 ]; } \
        || log_err "the upstream-merge recipes could not be read out of docs/DEVELOPMENT.md (${merge_take:+take ok}${merge_keep:+, keep ok}); the consistency check went blind."
    merge_both="$(comm -12 <(printf '%s\n' "$merge_take") <(printf '%s\n' "$merge_keep") | tr '\n' ' ')"
    [ -z "${merge_both// /}" ] \
        || log_err "the upstream-merge recipes disagree about: ${merge_both}— one takes these from upstream, the other puts them back."
    grep -qx 'VERSION' <<< "$merge_take" && ! grep -qx 'VERSION' <<< "$merge_keep" \
        || log_err "the upstream-merge recipe does not take VERSION from upstream (or restores it); 'make status' and the release manifest would report a revision this checkout is not."
fi
# README advertises how many contracts this suite enforces, and the number went
# stale twice (24 while 32 groups existed). Derived from the slug headers, which
# are also what the docs cite.
readme_contracts="$(grep -oE '[0-9]+개 계약' README.md | grep -oE '[0-9]+' | head -1 || true)"
slug_groups="$(grep -cE '^# \[[a-z][a-z-]+\]' "$VERIFY_DIR"/*.sh | awk -F: '{n+=$NF} END {print n}')"
# A budget, so "the suite is getting big" is a check and not an opinion. A
# template's verification has to stay readable by whoever forked it: a new group
# either replaces one or moves this ceiling on purpose.
suite_lines="$(cat scripts/verify_repo.sh "$VERIFY_DIR"/*.sh | wc -l)"
{ [ "$suite_lines" -le 5200 ] && [ "$slug_groups" -le 70 ]; } \
    || log_err "the contract suite is ${suite_lines} lines in ${slug_groups} groups, past the 5200/70 budget; replace a group or move the ceiling on purpose."
# Every group opens with `group` and closes with `ok`: without the open, a
# group inherits the previous verdict and its line goes silently missing —
# the one failure mode the per-group flags could not have had.
[ "$(grep -h '^group$' "$VERIFY_DIR"/*.sh | wc -l)" = "$(grep -h '^ok "' "$VERIFY_DIR"/*.sh | wc -l)" ] \
    || log_err "the suite has $(grep -h '^group$' "$VERIFY_DIR"/*.sh | wc -l) 'group' openers for $(grep -h '^ok "' "$VERIFY_DIR"/*.sh | wc -l) 'ok' lines; a group without its opener reports the previous group's verdict."
upstream_checks || readme_contracts="$slug_groups"   # a fork's README describes the fork
[ "${readme_contracts:-0}" = "$slug_groups" ] \
    && log_ok "README's contract count matches the suite (${slug_groups} groups)." \
    || log_err "README advertises ${readme_contracts:-no} contracts; the suite has ${slug_groups} check groups."

# Every relative link in the docs must resolve — file AND anchor. Splitting this
# guide left a link to docs/LICENSE, which never existed. python3 is already a
# dependency of this suite (util_release_metadata.sh), and one call costs ~40 ms.
# One python3 call for both: a link that resolves and a command that exists.
# `make release` outlived its target in the docs once, so the second half reads
# only code spans and fences — prose like "make them pass" is not a claim.
# Keep the heredoc outside a command substitution: Apple's Bash 3.2 scans its
# contents for a closing ')' and starts reading Python strings as shell code.
doc_upstream=0
upstream_checks && doc_upstream=1
doc_probe="$(probe_dir)"
if ! DEVKIT_UPSTREAM_CHECKS="$doc_upstream" DEVKIT_PHONY="$phony_targets" \
    python3 - > "$doc_probe/problems" <<'PYCHECK'
import os, pathlib, re

def slug(h):
    h = re.sub(r'[^\w\s-]', '', h.lstrip('#').strip().lower(), flags=re.UNICODE)
    return re.sub(r'\s', '-', h)

def code_only(text):
    """Fenced blocks and inline `spans` — the parts that claim to be runnable."""
    fenced = re.findall(r'```[^\n]*\n(.*?)```', text, re.S)
    return "\n".join(fenced + re.findall(r'`([^`\n]+)`', text))

targets = set(os.environ.get('DEVKIT_PHONY', '').split())
bad = []
# README is the fork's: its links and headings are checked upstream only.
upstream = os.environ.get('DEVKIT_UPSTREAM_CHECKS') == '1'
files = sorted(pathlib.Path('.github').glob('*.md')) + sorted(pathlib.Path('docs').glob('*.md'))
if upstream:
    files.insert(0, pathlib.Path('README.md'))
elif not pathlib.Path('docs').is_dir():
    # A fork may delete docs/ wholesale (the ownership table says so); the kit's
    # remaining guides then link into a directory that is gone by its choice.
    files = []
for f in files:
    text = f.read_text()
    for m in re.finditer(r'\[[^\]]*\]\(([^)]+)\)', text):
        target = m.group(1)
        if target.startswith(('http://', 'https://', '#')):
            continue
        path, _, frag = target.partition('#')
        p = (f.parent / path) if path else f
        if not p.exists():
            bad.append(f'{f} -> {target} (no such file)')
        check_fragment = upstream or p.name != 'README.md'
        if p.exists() and frag and check_fragment \
                and frag not in [slug(l) for l in p.read_text().splitlines() if l.startswith('#')]:
            bad.append(f'{f} -> {target} (no such heading)')
    # [ \t], not \s: two adjacent inline spans must not join into a phantom
    # "make" + "source …" across the newline between them.
    for m in re.finditer(r'\bmake[ \t]+([a-z][a-z0-9-]*)', code_only(text)):
        if m.group(1) not in targets:
            bad.append(f'{f} -> make {m.group(1)} (no such target)')
print(" | ".join(bad))
PYCHECK
then
    log_err "documentation validator could not run."
fi
doc_problems="$(cat "$doc_probe/problems" 2>/dev/null || true)"
rm -rf "$doc_probe"
[ -z "$doc_problems" ] \
    || log_err "documentation is out of date: ${doc_problems}"
# …and no guide may sit unreferenced, wherever it lives: GEMINI.md was reachable
# from nothing, and moving a file between docs/ and .github/ must not drop it
# out of this check the way scoping the loop to docs/*.md once did.
doc_all="$(ls docs/*.md .github/*.md 2>/dev/null || true)"
upstream_checks || doc_all=""   # a fork's README need not map the kit's guides
for doc_file in $doc_all; do
    case "$doc_file" in .github/PULL_REQUEST_TEMPLATE.md) continue ;; esac  # GitHub loads it by name
    grep -rqF "$(basename "$doc_file")" README.md $(grep -v "^${doc_file}$" <<< "$doc_all") \
        || log_err "${doc_file} is referenced by no other document."
done

# =============================================================================
# [venv-identity] The venv is named after the project and the prompt shows it.
#      Both were lost once: mkenv dropped --prompt (every project read
#      "(.venv)"), and PS1 is assigned after activation.
# =============================================================================
group
# Continuations joined first: the flag sits on the next physical line, and a
# per-line grep would report a false regression (it did).
# Comment lines stripped: a usage note naming `uv venv` is not a creation path.
venv_cmds="$(sed -e :a -e '/\\$/N; s/\\\n//; ta' config/util_aliases.sh | grep -v '^[[:space:]]*#')"
# EVERY creation path, not just one: mkenv has two (uv, and the python3 -m venv
# fallback) and naming only one of them would hide the other.
venv_creates="$(grep -cE '(uv venv|python3 -m venv) ' <<< "$venv_cmds" || true)"
venv_named="$(grep -cE '(uv venv|python3 -m venv) [^|]*--prompt' <<< "$venv_cmds" || true)"
{ [ "$venv_creates" -ge 2 ] && [ "$venv_creates" -eq "$venv_named" ]; } \
    || log_err "${venv_named}/${venv_creates} venv creation paths pass --prompt: an unnamed one renders as the generic '(.venv)'."
grep -qE '^[^#]*COMPOSE_PROJECT_NAME' config/util_aliases.sh \
    || log_err "the venv prompt is no longer derived from COMPOSE_PROJECT_NAME."
# One source for the path: a stray ${WS_ROOT}/install/.venv outside the
# ${WS_VENV:-…} fallback drifts the moment WS_VENV changes.
stray_venv="$(grep -nE '\$\{WS_ROOT\}/install/\.venv' config/util_aliases.sh | grep -v 'WS_VENV:-' || true)"
[ -z "$stray_venv" ] \
    || log_err "venv path hardcoded outside \${WS_VENV}: $(cut -d: -f1,2 <<< "$stray_venv" | tr '\n' ' ')"
# The interpreter path is composed once too (${WS_VENV_PY}): the five sites
# that spelled it themselves used three different fallbacks. docker/ and
# .devcontainer/ are exempt — an image ENV cannot source the path SSOT.
stray_venv_py="$(grep -rn --exclude-dir=verify '\.venv/bin/python' config scripts | grep -vE '^(config/util_paths\.sh|scripts/verify_repo\.sh):' || true)"
[ -z "$stray_venv_py" ] \
    || log_err "the venv interpreter path is re-composed outside \${WS_VENV_PY}: $(cut -d: -f1,2 <<< "$stray_venv_py" | tr '\n' ' ')"
# Rendered, not grepped: PS1 is re-expanded at every prompt, so an active venv
# must surface there regardless of the order activation and PS1 happen in.
if [ "${BASH_VERSINFO[0]}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
    log_info "PS1 rendering needs \${var@P} (bash 4.4+); this shell is ${BASH_VERSION%%(*} — probe skipped."
else
ps1_probe="$(bash --norc -ic "VIRTUAL_ENV_PROMPT=__probe__
    WORKSPACE_PATH='${ROOT_DIR}' source config/init_bash.sh >/dev/null 2>&1
    printf %s \"\${PS1@P}\"" 2>/dev/null || true)"
grep -q '(__probe__)' <<< "$ps1_probe" \
    || log_err "the interactive prompt does not show the active virtualenv (PS1 lost \${VIRTUAL_ENV_PROMPT})."
fi
grep -q 'VIRTUAL_ENV_DISABLE_PROMPT' config/init_bash.sh \
    || log_err "VIRTUAL_ENV_DISABLE_PROMPT is unset — running 'activate' would stack a second venv marker."
# `uv sync` must pin the venv's own interpreter: against UV_PYTHON uv REPLACES
# a mismatching environment, turning `mksync --share` pure and losing rospy.
# And activation must not be skipped just because the image pre-set VIRTUAL_ENV.
act_probe="$(probe_dir)"
mkdir -p "$act_probe/config" "$act_probe/install/.venv/bin"
cp config/init_bash.sh config/util_paths.sh "$act_probe/config/"
printf 'VIRTUAL_ENV_PROMPT=probe-name\n' > "$act_probe/install/.venv/bin/activate"
act_seen="$(VIRTUAL_ENV="$act_probe/install/.venv" WORKSPACE_PATH="$act_probe" \
    bash --norc -c "source '$act_probe/config/init_bash.sh' >/dev/null 2>&1; printf %s \"\${VIRTUAL_ENV_PROMPT:-}\"" 2>/dev/null || true)"
[ "$act_seen" = "probe-name" ] \
    || log_err "config/init_bash.sh skips activation when VIRTUAL_ENV is pre-set by the image — no deactivate, no prompt (got: '${act_seen}')."
rm -rf "$act_probe"
grep -qE 'uv sync [^|]*--python' <<< "$venv_cmds" \
    || log_err "uvs no longer pins 'uv sync --python <venv>': uv would replace a shared venv and drop rospy."
ok "Virtualenv identity: project-named, single path source, shown in the prompt, interpreter pinned."

# =============================================================================
# [build-flags] The MOTD advertises --debug/--release/--pkg/--meta, and a
#      rewrite once dropped all four while the advertisement stayed. Assert both
#      directions against a stub colcon: parsed, and present in the argv.
# =============================================================================
group
flag_probe="$(probe_dir)"
mkdir -p "$flag_probe/bin" "$flag_probe/config"
cp config/util_aliases.sh config/util_paths.sh "$flag_probe/config/"
printf '#!/bin/sh\necho "$*"\n' > "$flag_probe/bin/colcon"; chmod +x "$flag_probe/bin/colcon"
flag_run() { env -i PATH="$flag_probe/bin:$probe_min_path" HOME=/tmp WORKSPACE_PATH="$flag_probe" \
    ROS_VERSION=2 bash -lc "source $flag_probe/config/util_aliases.sh 2>/dev/null; cbuild $1" 2>/dev/null; }
# Three places advertise these flags — the MOTD, .vscode/tasks.json and tab
# completion — and each is checked by RUNNING the flag, not by looking for a
# case branch: a parser can carry the branch and still forward the flag to
# colcon verbatim, which is what "silently broken" looked like.
adv_flags="$(sed -n 's/^ *"cbuild|[^(]*(\([^)]*\)).*/\1/p' scripts/show_welcome.sh | tr -d ' ' | tr ',' ' ')"
[ "$(wc -w <<< "$adv_flags")" -ge 4 ] \
    || log_err "the MOTD build-flag advertisement could not be parsed ($adv_flags) — did the row change shape?"
ide_flags="$(grep -oE 'cbuild [^"'"'"']*' .vscode/tasks.json | grep -oE '\-\-[a-z-]+' | sort -u | tr '\n' ' ')"
cbuild_completion="$(sed -n 's/^complete -W "\([^"]*\)" cbuild.*/\1/p' config/util_aliases.sh)"
for flag in $(printf '%s %s\n' "$adv_flags" "$ide_flags" | tr ' ' '\n' | sort -u); do
    [ -n "$flag" ] || continue
    # Consumed by the parser, not passed through: the flag must not reach colcon.
    case " $(flag_run "$flag $( [ "$flag" = --pkg ] && echo a )") " in
        *" $flag "*) log_err "'cbuild ${flag}' is advertised but reaches colcon unchanged; the parser does not handle it." ;;
    esac
    case " $adv_flags " in
        *" $flag "*) grep -qE "(^| )${flag}( |$)" <<< "$cbuild_completion" \
            || log_err "tab completion for cbuild does not offer '${flag}' (offers: ${cbuild_completion:-nothing})." ;;
    esac
done
# --share belongs to a different parser (mksync/mkenv): run it the same way.
flag_share="$(env -i PATH="$flag_probe/bin:$probe_min_path" HOME=/tmp WORKSPACE_PATH="$flag_probe" \
    bash -lc "source $flag_probe/config/util_aliases.sh 2>/dev/null; __parse_share_flag --share; printf %s \"\$DEVKIT_SHARE_MODE\"" 2>/dev/null || true)"
[ "$flag_share" = true ] \
    || log_err "the help table advertises 'mksync [--share]' but the flag no longer sets DEVKIT_SHARE_MODE (got: '${flag_share:-nothing}')."
# Default: an unoptimised build is a silent performance regression.
case "$(flag_run '')"        in *-DCMAKE_BUILD_TYPE=RelWithDebInfo*) ;; *) log_err "cbuild lost its default -DCMAKE_BUILD_TYPE=RelWithDebInfo." ;; esac
case "$(flag_run --debug)"   in *-DCMAKE_BUILD_TYPE=Debug*)          ;; *) log_err "cbuild --debug no longer selects a Debug build." ;; esac
case "$(flag_run --release)" in *-DCMAKE_BUILD_TYPE=Release*)        ;; *) log_err "cbuild --release no longer selects a Release build." ;; esac
case "$(flag_run '--pkg a b')" in *"--packages-select a b"*)         ;; *) log_err "cbuild --pkg no longer maps to --packages-select." ;; esac
case "$(flag_run --meta)"    in *--metas*colcon.meta*)               ;; *) log_err "cbuild --meta no longer passes config/colcon.meta to colcon (the file would be inert)." ;; esac
rm -rf "$flag_probe"
ok "Advertised build flags work (default RelWithDebInfo, --debug/--release/--pkg/--meta)."

# =============================================================================
# [project-layout] What the workspace is reported to BE and what a build can
#      actually configure must be the same answer. The detector searched under
#      src/ (thirdparty included) while mbuild looked at the repository root, so
#      a root-level CMake project reported PYTHON and a thirdparty-only tree
#      reported CPP and then failed with "No CMakeLists.txt".
# =============================================================================
group
# layout_case <label> <relative CMakeLists path or ''> <expected type> <expected entry|->
layout_case() {
    local label="$1" place="$2" want_type="$3" want_entry="$4"
    local probe; probe="$(probe_dir config scripts)"
    mkdir -p "$probe/src"
    [ -z "$place" ] || { mkdir -p "$(dirname "$probe/$place")"; : > "$probe/$place"; }
    local got
    got="$( WORKSPACE_PATH="$probe" bash -c 'source config/util_aliases.sh >/dev/null 2>&1
        entry="$(__cmake_entry 2>/dev/null)"
        case "$entry" in "") entry=- ;; "$WS_ROOT") entry=root ;; *) entry="${entry##*/}" ;; esac
        printf "%s %s" "$(__detect_project_type)" "$entry"' 2>/dev/null || true )"
    rm -rf "$probe"
    [ "$got" = "$want_type $want_entry" ] \
        || log_err "layout '${label}': reported '${got}', expected '${want_type} ${want_entry}' — the detector and mbuild disagree."
}
layout_case "CMakeLists at the repository root" CMakeLists.txt          CPP    root
layout_case "CMakeLists in src/"                src/CMakeLists.txt      CPP    src
layout_case "only a nested package"             src/pkg/CMakeLists.txt  PYTHON -
layout_case "only thirdparty"                   src/thirdparty/lib/CMakeLists.txt PYTHON -
layout_case "no CMake at all"                   ""                      PYTHON -
# …and mbuild must CONFIGURE that entry, not resolve one of its own. Probed
# with a stub cmake, because a second resolution is exactly what drifted.
layout_probe="$(probe_dir config scripts)"
mkdir -p "$layout_probe/src" "$layout_probe/bin"
: > "$layout_probe/CMakeLists.txt"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" >> "%s/cmake.log"\nexit 1\n' "$layout_probe" > "$layout_probe/bin/cmake"
chmod +x "$layout_probe/bin/cmake"
( PATH="$layout_probe/bin:$PATH" WORKSPACE_PATH="$layout_probe" bash -c \
    'source config/util_aliases.sh >/dev/null 2>&1; mbuild' ) >/dev/null 2>&1 || true
layout_src="$(awk '/^-S$/{getline; print; exit}' "$layout_probe/cmake.log" 2>/dev/null || true)"
[ "$layout_src" = "$layout_probe" ] \
    || log_err "mbuild configures '${layout_src:-nothing}' for a root-level CMake project, not the entry point the detector reports."
rm -rf "$layout_probe"
ok "The project type and the CMake entry point are one answer, and mbuild configures it (5 layouts)."

# =============================================================================
# [workspace-overlay] Which setup.bash a shell picks up. ROS 1's catkin_make
#      writes devel/ and only fills install/ when asked, so a dev build's
#      packages were invisible to every shell — all three sites looked at
#      install/ alone. Production keeps its install-only entrypoint on purpose.
# =============================================================================
group
overlay_probe="$(probe_dir config scripts)"
mkdir -p "$overlay_probe/devel" "$overlay_probe/install"
printf 'export DEVKIT_OVERLAY=devel\n'   > "$overlay_probe/devel/setup.bash"
printf 'export DEVKIT_OVERLAY=install\n' > "$overlay_probe/install/setup.bash"
overlay_pick() {   # overlay_pick <distro>
    ( WORKSPACE_PATH="$overlay_probe" ROS_DISTRO="$1" \
      bash -c 'source config/util_paths.sh >/dev/null 2>&1; devkit_overlay_setup' 2>/dev/null || true )
}
[ "$(overlay_pick noetic)" = "$overlay_probe/devel/setup.bash" ] \
    || log_err "a ROS 1 workspace picks '$(overlay_pick noetic)', not devel/setup.bash; a catkin_make build stays invisible."
[ "$(overlay_pick humble)" = "$overlay_probe/install/setup.bash" ] \
    || log_err "a ROS 2 workspace no longer picks install/setup.bash."
# A setup.bash that fails must not be reported as sourced.
printf 'return 17\n' > "$overlay_probe/install/setup.bash"
overlay_rc="$( WORKSPACE_PATH="$overlay_probe" ROS_DISTRO=humble bash -c \
    'source config/util_aliases.sh >/dev/null 2>&1; __smart_source >/dev/null 2>&1; printf %s $?' 2>/dev/null || true )"
[ "$overlay_rc" = "17" ] \
    || log_err "__smart_source returns ${overlay_rc:-0} for a setup.bash that failed; the shell is missing the packages the log claims."
rm -rf "$overlay_probe"
# Every shell that loads an overlay must go through the one rule.
for overlay_site in config/init_bash.sh docker/entrypoint.sh config/util_aliases.sh; do
    grep -qE '^[^#]*devkit_overlay_setup' "$overlay_site" \
        || log_err "${overlay_site} resolves the workspace overlay itself instead of through devkit_overlay_setup."
done
# …but the shipped artifact does not: it carries install/ and nothing else.
grep -qE '^[^#]*devkit_overlay_setup' docker/prod_entrypoint.sh \
    && log_err "docker/prod_entrypoint.sh looks for a devel/ overlay; the production image copies install/ only."
ok "ROS 1 loads devel/, ROS 2 loads install/, a failed setup.bash propagates, and prod stays install-only."

# =============================================================================
# [in-container-clean] `mclean` must empty what a build produced, with the same
#      scope the host's `make clean` uses. Naming install/bin and install/lib
#      alone left colcon's per-package trees, install/share and a ROS 1 devel/
#      in place — and still reported success.
# =============================================================================
group
mclean_tree() {   # rebuild a workspace with every layout a build can leave
    local probe="$1"
    mkdir -p "$probe/build/x" "$probe/devel/old" "$probe/log/y" \
             "$probe/install/.venv/bin" "$probe/install/bin" \
             "$probe/install/pkg/lib/node" "$probe/install/share/x"
    : > "$probe/install/.venv/bin/python3"; : > "$probe/install/pkg/lib/node/n"
    : > "$probe/install/share/x/f"; : > "$probe/devel/old/f"; : > "$probe/build/x/o"
}
mclean_left() {   # what survived, workspace-relative
    ( cd "$1" && find build devel log install -mindepth 1 2>/dev/null | sort | tr '\n' ' ' )
}
mclean_probe="$(probe_dir config scripts)"; mclean_tree "$mclean_probe"
( WORKSPACE_PATH="$mclean_probe" bash -c 'source config/util_aliases.sh >/dev/null 2>&1; mclean' ) >/dev/null 2>&1 || true
[ "$(mclean_left "$mclean_probe")" = "install/.venv install/.venv/bin install/.venv/bin/python3 " ] \
    || log_err "mclean left '$(mclean_left "$mclean_probe")'; the default scope must empty build/, devel/, log/ and install/ except the venv."
rm -rf "$mclean_probe"

mclean_probe="$(probe_dir config scripts)"; mclean_tree "$mclean_probe"
( WORKSPACE_PATH="$mclean_probe" bash -c 'source config/util_aliases.sh >/dev/null 2>&1; mclean --all' ) >/dev/null 2>&1 || true
[ -z "$(mclean_left "$mclean_probe")" ] \
    || log_err "mclean --all left '$(mclean_left "$mclean_probe")'; it must remove the venv too."
rm -rf "$mclean_probe"

# A leftover the command could not remove must fail, not be reported as clean.
mclean_probe="$(probe_dir config scripts)"; mclean_tree "$mclean_probe"
chmod -w "$mclean_probe/install/share" 2>/dev/null
mclean_rc=0
( WORKSPACE_PATH="$mclean_probe" bash -c 'source config/util_aliases.sh >/dev/null 2>&1; mclean' ) >/dev/null 2>&1 || mclean_rc=$?
chmod +w "$mclean_probe/install/share" 2>/dev/null
if [ "$(id -u)" -ne 0 ]; then
    [ "$mclean_rc" -ne 0 ] \
        || log_err "mclean reports success while an entry it could not delete is still there."
fi
rm -rf "$mclean_probe"
ok "mclean empties build/, devel/, log/ and install/ (keeping the venv), and fails on what it could not remove."

# =============================================================================
# [prod-build-inputs] The production builder COPYs an explicit input set; the
#      project-type detector (`__cmake_entry`) must see the same tree as a dev
#      build. A repository-root CMake project resolved to PYTHON inside the
#      builder — the root CMakeLists.txt was never copied — and shipped no
#      binary. The COPY sources are parsed from the Dockerfile and applied to a
#      fixture tree the way BuildKit applies them (bracket globs, optional).
# =============================================================================
group
pbi_probe="$(probe_dir)"
mkdir -p "$pbi_probe/ctx/src" "$pbi_probe/ctx/cmake" "$pbi_probe/ctx/dependencies" "$pbi_probe/img"
ln -s "${ROOT_DIR}/config" "$pbi_probe/ctx/config"; ln -s "${ROOT_DIR}/scripts" "$pbi_probe/ctx/scripts"
: > "$pbi_probe/ctx/CMakeLists.txt"; : > "$pbi_probe/ctx/cmake/Deps.cmake"; : > "$pbi_probe/ctx/src/main.py"; : > "$pbi_probe/ctx/VERSION"
# COPY <src…> <dst> lines of the prod-builder stage (no --from: those are stage copies).
pbi_copies="$(awk '/AS prod-builder$/{inside=1; next} inside && /^FROM /{inside=0}
                   inside && /^COPY / && !/--from/ {sub(/^COPY /, ""); print}' docker/Dockerfile)"
[ -n "$pbi_copies" ] || log_err "prod-builder has no COPY lines to parse."
while read -r pbi_line; do
    [ -n "$pbi_line" ] || continue
    set -- $pbi_line
    pbi_dst="${!#}"; pbi_dst="${pbi_dst//\$\{WORKSPACE_PATH\}/$pbi_probe/img}"
    while [ $# -gt 1 ]; do
        for pbi_src in $pbi_probe/ctx/$1; do   # unquoted: the bracket glob expands, or stays literal (absent)
            [ -e "$pbi_src" ] || continue
            # COPY semantics: a directory source contributes its CONTENTS.
            if [ -d "$pbi_src" ] && [ ! -L "$pbi_src" ]; then mkdir -p "$pbi_dst" && cp -R "$pbi_src/." "$pbi_dst"
            else case "$pbi_dst" in */) mkdir -p "$pbi_dst" ;; *) mkdir -p "$(dirname "$pbi_dst")" ;; esac; cp -R "$pbi_src" "$pbi_dst"; fi
        done
        shift
    done
done <<< "$pbi_copies"
pbi_type() { ( WORKSPACE_PATH="$1" bash -c 'source config/util_aliases.sh >/dev/null 2>&1; __detect_project_type; __cmake_entry' 2>/dev/null || true ) | tr '\n' ' ' | sed 's/ $//'; }
pbi_ctx="$(pbi_type "$pbi_probe/ctx")"; pbi_img="$(pbi_type "$pbi_probe/img")"
[ "$pbi_ctx" = "CPP $pbi_probe/ctx" ] \
    || log_err "the detector does not see a root CMake project as CPP at the root (got: ${pbi_ctx})."
[ "$pbi_img" = "CPP $pbi_probe/img" ] \
    || log_err "inside the production builder the same tree resolves to '${pbi_img}' — the COPY set drops a build input (root CMakeLists.txt / cmake/)."
[ -f "$pbi_probe/img/cmake/Deps.cmake" ] \
    || log_err "the production builder does not receive cmake/ modules a root CMakeLists.txt includes."
rm -rf "$pbi_probe"
ok "Production builder inputs: a root CMake project resolves to CPP inside the builder as it does in a dev build."

# =============================================================================
# [dependency-presence] "Are there external repositories?" must have ONE answer.
#      A regex anchored to a line starting with url: saw nothing in flow-style
#      YAML, so a populated .repos reported "nothing to import" and exited 0
#      with vcstool absent; the first-run check counted the shipped .gitkeep as
#      content and skipped the sync entirely.
# =============================================================================
group
deps_probe="$(probe_dir config scripts)"
mkdir -p "$deps_probe/dependencies" "$deps_probe/src/thirdparty" "$deps_probe/bin"
deps_hash="0123456789abcdef0123456789abcdef01234567"
deps_repos() { printf '%s\n' "$1" > "$deps_probe/dependencies/dependencies.repos"; }
# Without vcstool a declared repository must FAIL, in either YAML style.
deps_missing_tool() {
    ( PATH="$probe_min_path" WORKSPACE_PATH="$deps_probe" \
      bash scripts/setup_sync_deps.sh 2>&1 || true )
}
deps_repos "repositories:
  a: {type: git, url: https://example.invalid/a.git, version: ${deps_hash}}"
grep -qi 'vcstool is missing' <<< "$(deps_missing_tool)" \
    || log_err "a flow-style .repos reads as empty; a populated file would report 'nothing to import' and exit 0."
deps_repos "repositories:
  a:
    type: git
    url: https://example.invalid/a.git
    version: ${deps_hash}"
grep -qi 'vcstool is missing' <<< "$(deps_missing_tool)" \
    || log_err "a block-style .repos no longer counts as declaring a repository."
deps_repos "repositories:"
grep -qi 'No external repositories' <<< "$(deps_missing_tool)" \
    || log_err "an empty .repos no longer reads as empty; every container start would fail on a missing vcstool."
# The shipped template, verbatim: its example is commented out, so a stock
# workspace declares nothing. Counting those lines made every `make exec` demand
# python3-vcstool and fired the first-run sync on every container start.
cp dependencies/dependencies.repos "$deps_probe/dependencies/dependencies.repos"
grep -qi 'No external repositories' <<< "$(deps_missing_tool)" \
    || log_err "the shipped dependencies.repos reads as populated; a stock workspace would fail on a missing vcstool."

# The entrypoint's first-run condition, extracted and evaluated: the shipped
# .gitkeep must not count as "already synced", and SYNC_TARGET_DIR must be used.
# The whole block, not just the `if`: the paths it tests are computed on the
# lines above it, and evaluating the condition alone tested empty variables.
deps_cond="$(awk '/^SYNC_DEPS=/,/then$/' docker/entrypoint.sh \
    | sed -e 's/^if /DEVKIT_FIRSTRUN=; if /' -e 's/; *then$/; then DEVKIT_FIRSTRUN=1; fi/' \
    | grep -v '^#')"
[ -n "$deps_cond" ] \
    || log_err "verify_repo.sh can no longer find the first-run sync condition in docker/entrypoint.sh."
deps_firstrun() {   # deps_firstrun [SYNC_TARGET_DIR]
    ( WS_ROOT="$deps_probe"; SYNC_TARGET_DIR="${1:-}"
      eval "$deps_cond"
      [ -n "${DEVKIT_FIRSTRUN:-}" ] ) >/dev/null 2>&1
}
: > "$deps_probe/src/thirdparty/.gitkeep"
cp dependencies/dependencies.repos "$deps_probe/dependencies/dependencies.repos"
deps_firstrun \
    && log_err "the first-run sync fires on the shipped .repos, whose only example is commented out."
deps_repos "repositories:
  a: {type: git, url: https://example.invalid/a.git, version: ${deps_hash}}"
deps_firstrun \
    || log_err "the first-run sync is skipped when only the shipped .gitkeep is present; a filled .repos would never import."
mkdir -p "$deps_probe/src/thirdparty/already"
deps_firstrun \
    && log_err "the first-run sync fires on a populated target; every container start would pay for a network import."
# …and it must look at the configured target, not a hardcoded src/thirdparty.
mkdir -p "$deps_probe/elsewhere"
deps_firstrun "$deps_probe/elsewhere" \
    || log_err "the first-run check ignores SYNC_TARGET_DIR and inspects src/thirdparty instead."
# The first-run sync runs BEFORE the privilege drop, as root, into the bind
# mount. The clone must be handed to the container user or nobody — not the
# container user, not the host — can modify or remove it afterwards.
# Recursively, and without the "already owned" shortcut: the target itself is
# tracked (.gitkeep) so the bind mount hands it over user-owned already, and the
# shortcut then skipped every repository cloned inside it. [env-bridge] proves
# the result in a container; this keeps the call where the sync leaves it.
awk '/bash "\$SYNC_DEPS"/ {seen=1} seen && /chown -R .*THIRD_PARTY/ {ok=1} END {exit ok ? 0 : 1}' docker/entrypoint.sh \
    || log_err "docker/entrypoint.sh does not chown -R the first-run sync target; the clone stays root-owned."
rm -rf "$deps_probe"
ok "One answer for 'are there external repositories': both YAML styles, an empty file, .gitkeep and a custom target; the first-run clone is handed to the user."

# =============================================================================
# [query-side-effects] A read-only view must leave the caller's shell as it
#      found it. `gpu` sources setup_gpu.sh, and the colour stripping there
#      rewires stdout with `exec > >(sed …)` — after `gpu status` returned, the
#      user's shell was still writing through that filter.
# =============================================================================
group
# The verdict leaves on fd 9: a redirection on the CALL would scope the exec
# under test and hide exactly the effect being measured, so the command runs
# with the shell's own stdout.
query_fd() {   # query_fd <command…> → same | changed | unsupported
    local out; out="$(mktemp "${DEVKIT_PROBE_ROOT}/fd.XXXXXX")"
    # No display: the question is the file descriptor, and with one set the
    # three status calls ran glxinfo/eglinfo/vulkaninfo for real — 6.6 s, 44 %
    # of the whole suite on a WSLg host.
    ( cd "$ROOT_DIR" && env -u DISPLAY -u WAYLAND_DISPLAY WORKSPACE_PATH="$ROOT_DIR" bash -c '
        exec 9>"'"$out"'"
        source config/util_aliases.sh >/dev/null 2>&1
        before="$(readlink /proc/$$/fd/1 2>/dev/null || true)"
        # An empty read is not evidence of "unchanged": without /proc (macOS)
        # both reads came back empty and every rewire passed as same.
        [ -n "$before" ] || { echo unsupported >&9; exit 0; }
        '"$1"'
        after="$(readlink /proc/$$/fd/1 2>/dev/null || true)"
        [ "$before" = "$after" ] && echo same >&9 || echo changed >&9' ) >/dev/null 2>&1 || true
    cat "$out" 2>/dev/null; rm -f "$out"
}
# Three calls, not one: a rewire that reinstalls itself each time stacks filter
# processes on the caller's stdout, and one call cannot tell that apart.
query_verdict="$(query_fd 'NO_COLOR=1 gpu status; NO_COLOR=1 gpu status; NO_COLOR=1 gpu status')"
case "$query_verdict" in
    same) ;;
    unsupported) log_warn "fd check skipped: this host has no /proc/<pid>/fd (the Linux runners cover it)." ;;
    *) log_err "'gpu status' leaves the caller's stdout rewired (${query_verdict:-no verdict}); every later line goes through a filter it never asked for." ;;
esac
# …while a mode change must still reach the caller: that is why it is sourced.
query_mode="$( WORKSPACE_PATH="$ROOT_DIR" bash -c '
    source config/util_aliases.sh >/dev/null 2>&1
    gpu cpu >/dev/null 2>&1
    printf %s "${LIBGL_ALWAYS_SOFTWARE:-unset}"' 2>/dev/null || true )"
[ "$query_mode" = "1" ] \
    || log_err "'gpu cpu' no longer reaches the caller's environment (LIBGL_ALWAYS_SOFTWARE=${query_mode})."
ok "A GPU status query leaves the caller's shell untouched; a mode change still reaches it."

# =============================================================================
# [compile-db] The IDE reads build/compile_commands.json, and only a build can
#      produce it. Every automatic caller passed --skip-compile-commands, so the
#      aggregation ran on a manual invocation and nowhere else — while shell
#      startup, which must stay fast, is the one place that should skip it.
# =============================================================================
group
ccdb_probe="$(probe_dir config scripts)"
mkdir -p "$ccdb_probe/build/pkg_a" "$ccdb_probe/build/pkg_b" "$ccdb_probe/bin" "$ccdb_probe/src"
printf '[{"directory":"/x","command":"cc a.c","file":"a.c"}]' > "$ccdb_probe/build/pkg_a/compile_commands.json"
printf '[{"directory":"/x","command":"cc b.c","file":"b.c"}]' > "$ccdb_probe/build/pkg_b/compile_commands.json"
printf '#!/bin/sh\nexit 0\n' > "$ccdb_probe/bin/colcon"; chmod +x "$ccdb_probe/bin/colcon"
( PATH="$ccdb_probe/bin:$probe_min_path" WORKSPACE_PATH="$ccdb_probe" ROS_DISTRO=humble \
  bash -c 'source config/util_aliases.sh >/dev/null 2>&1; cbuild' ) >/dev/null 2>&1 || true
ccdb_count="$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' \
    "$ccdb_probe/build/compile_commands.json" 2>/dev/null || echo 0)"
[ "$ccdb_count" = "2" ] \
    || log_err "a build leaves ${ccdb_count} entries in build/compile_commands.json; the per-package files were never merged and the IDE reads nothing."
[ -e "$ccdb_probe/compile_commands.json" ] \
    || log_err "no compile_commands.json link at the workspace root; .vscode points at a path that does not exist."
# A deleted package must drop out rather than linger.
rm -rf "$ccdb_probe/build/pkg_b"
( PATH="$ccdb_probe/bin:$probe_min_path" WORKSPACE_PATH="$ccdb_probe" ROS_DISTRO=humble \
  bash -c 'source config/util_aliases.sh >/dev/null 2>&1; cbuild' ) >/dev/null 2>&1 || true
[ "$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' \
    "$ccdb_probe/build/compile_commands.json" 2>/dev/null || echo 0)" = "1" ] \
    || log_err "a removed package still appears in the aggregated compile database."
rm -rf "$ccdb_probe"
# …and the interactive shell must not pay for the whole search on every start.
grep -qE '^[^#]*util_setup_links\.sh.*--skip-compile-commands' config/init_bash.sh \
    || log_err "config/init_bash.sh aggregates the compile database at shell startup; every new terminal would scan build/."
ok "A build refreshes the aggregated compile database (and drops removed packages); shell startup does not."

# =============================================================================
# [library-loader] devkit_require must report what actually happened. It ran
#      `source` and returned 0 regardless, then recorded the library as loaded —
#      so a partly-initialised shell looked healthy and the next call skipped
#      the retry.
# =============================================================================
group
loader_probe="$(probe_dir)"
mkdir -p "$loader_probe/config" "$loader_probe/scripts"
cp "${ROOT_DIR}/config/util_paths.sh" "$loader_probe/config/"
printf 'return 17\n'   > "$loader_probe/scripts/util_devkit_broken.sh"
printf 'DEVKIT_OK=1\n' > "$loader_probe/scripts/util_devkit_fine.sh"
loader_out="$( WORKSPACE_PATH="$loader_probe" bash -c '
    cd "$WORKSPACE_PATH" && source config/util_paths.sh
    devkit_require util_devkit_broken.sh 2>/dev/null; printf "first=%s " $?
    devkit_require util_devkit_broken.sh 2>/dev/null; printf "again=%s " $?
    devkit_require util_devkit_fine.sh;               printf "good=%s ok=%s " $? "${DEVKIT_OK:-unset}"
    devkit_require util_devkit_fine.sh;               printf "cached=%s" $?' 2>/dev/null || true )"
rm -rf "$loader_probe"
case "$loader_out" in
    *"first=17"*) ;;
    *) log_err "devkit_require returns 0 for a library that failed to load: ${loader_out}" ;;
esac
case "$loader_out" in
    *"again=17"*) ;;
    *) log_err "devkit_require remembers a FAILED library as loaded and skips the retry: ${loader_out}" ;;
esac
case "$loader_out" in
    *"good=0 ok=1"*) ;;
    *) log_err "devkit_require no longer loads a working library: ${loader_out}" ;;
esac
case "$loader_out" in
    *"cached=0"*) ;;
    *) log_err "devkit_require re-sources a library it already loaded: ${loader_out}" ;;
esac
ok "devkit_require propagates a failed load, retries it, and caches only what succeeded."

# =============================================================================
# [build-boundary] A setting the host advertises has to arrive INSIDE the image
#      build. OPENCV_CUDA reached the dev runtime but no builder stage, so a
#      release compiled with the default; APT_SNAPSHOT_FALLBACK had a consumer
#      and no route to it; and a GPU_MODE build arg was passed to stages that
#      declare no such ARG. A name existing in both files proves none of this.
# =============================================================================
group
boundary_probe="$(probe_dir)"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/argv"\nexit 1\n' "$boundary_probe" > "$boundary_probe/docker"
printf '#!/bin/sh\nexit 0\n' > "$boundary_probe/apptainer"
chmod +x "$boundary_probe/docker" "$boundary_probe/apptainer"
# Values that differ from every default, so a hardcoded fallback cannot pass.
( PATH="$boundary_probe:$probe_min_path" OPENCV_CUDA=off APT_SNAPSHOT_FALLBACK=false \
  bash scripts/apptainer_bake.sh --mode prod --env ros ) >/dev/null 2>&1 || true
for boundary_arg in "OPENCV_CUDA=off" "APT_SNAPSHOT_FALLBACK=false"; do
    grep -qxF -- "$boundary_arg" "$boundary_probe/argv" 2>/dev/null \
        || log_err "'${boundary_arg%%=*}' never reaches the image build; the host value is read only outside it."
done
# …and nothing may be passed that no stage declares: BuildKit drops it silently.
while IFS= read -r boundary_passed; do
    [ -n "$boundary_passed" ] || continue
    grep -qE "^ARG ${boundary_passed}(=|$)" docker/Dockerfile \
        || log_err "the bake passes --build-arg ${boundary_passed}, which no Dockerfile stage declares; BuildKit discards it."
done <<< "$(awk '/^--build-arg$/{getline; sub(/=.*/, ""); print}' "$boundary_probe/argv" 2>/dev/null || true)"
rm -rf "$boundary_probe"
# The stage that RUNS the consumer must declare the ARG, or the value stops at
# the stage boundary instead of the build boundary.
awk '/^FROM /{stage=$NF} /^ARG OPENCV_CUDA/{declared[stage]=1}
     /mksync/ && $0 !~ /^#/ {uses[stage]=1}
     END { for (s in uses) if (!declared[s]) { print s; rc=1 } exit rc }' docker/Dockerfile >/dev/null \
    || log_err "a stage runs mksync without declaring ARG OPENCV_CUDA; the builder compiles against the default."
# …and the two places a default is spelled must agree: an ARG default that
# drifts from .env.example makes a direct `docker build` produce a different
# image than `make build` (uv 0.10.10 vs whatever the ARG still said). Every
# shared key at once, so a new pin is covered the day it is added. Upstream
# only: a fork is told to edit .env.example (ROS_DISTRO, UV_EXTRA) and has no
# reason to touch the Dockerfile's default.
if upstream_checks; then
    pin_count=0
    while IFS= read -r pin_line; do
        pin_key="${pin_line%%=*}"; pin_val="${pin_line#*=}"
        # The image bakes a fallback LABEL here; the project name lives in .env.
        [ "$pin_key" = COMPOSE_PROJECT_NAME ] && continue
        pin_arg="$(sed -n "s/^ARG ${pin_key}=//p" docker/Dockerfile | head -n 1)"
        [ -n "$pin_arg" ] || continue
        pin_count=$((pin_count + 1))
        # Both sides unquoted: the Dockerfile writes ARG X="" where .env.example
        # writes X= for the same "no value".
        pin_arg="${pin_arg%\"}"; pin_arg="${pin_arg#\"}"
        pin_val="${pin_val%\"}"; pin_val="${pin_val#\"}"
        [ "$pin_arg" = "$pin_val" ] \
            || log_err "${pin_key} is '${pin_arg}' in docker/Dockerfile but '${pin_val}' in .env.example; a direct docker build differs from 'make build'."
    done < <(grep -E '^[A-Z0-9_]+=' .env.example)
    [ "$pin_count" -ge 10 ] \
        || log_err "the ARG/.env.example pin comparison found only ${pin_count} shared keys; the extraction broke."
fi
ok "Advertised build settings arrive inside the image, and nothing is passed that no stage declares."
