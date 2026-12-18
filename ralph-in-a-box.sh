#!/bin/bash

# Run ralph loop inside Docker container with host-side tmux/Rex monitoring
# Usage: ./ralph-in-a-box.sh /path/to/workspace [do_task_file]
#
#   do_task_file  Path to the DO_TASK prompt file to use.
#                 Relative paths are resolved from the ralph-loop directory.
#                 Defaults to the prompt matching RALPH_IMAGE:
#                   *rust* -> rust/DO_TASK_RUST.md
#                   otherwise -> python/DO_TASK_PYTHON.md
#                 Example: ./ralph-in-a-box.sh /path/to/project DO_TASK_AGENTS.md
#
#   RALPH_IMAGE   Docker image to use (env var). Defaults to ralph-python:latest.
#                 Example: RALPH_IMAGE=ralph-rust:latest ./ralph-in-a-box.sh ...

set -e

WORKSPACE="${1:?Usage: $0 /path/to/workspace [do_task_file]}"
WORKSPACE=$(cd "$WORKSPACE" && pwd)
PROJECT_NAME=$(basename "$WORKSPACE")

if [ ! -d "$WORKSPACE" ]; then
    echo "Error: Workspace directory does not exist: $WORKSPACE"
    exit 1
fi

# Resolve DO_TASK file path (absolute or relative to this script).
#
# The prompt is bind-mounted over /opt/ralph/DO_TASK.md, shadowing whatever the
# image COPYied in. So a wrong default is not merely unused — it silently
# replaces the image's own prompt. Derive the default from RALPH_IMAGE to keep
# the toolchain in the image and the toolchain in the prompt in agreement
# (running ralph-rust with the Python prompt would have the agent reach for
# ruff/pytest in a Cargo project). An explicit argument 2 always wins.
RALPH_DIR="$(cd "$(dirname "$0")" && pwd)"
case "${RALPH_IMAGE:-ralph-python:latest}" in
*rust*) DEFAULT_DO_TASK="rust/DO_TASK_RUST.md" ;;
*) DEFAULT_DO_TASK="python/DO_TASK_PYTHON.md" ;;
esac
DO_TASK_ARG="${2:-$DEFAULT_DO_TASK}"
if [[ "$DO_TASK_ARG" == /* ]]; then
    DO_TASK_SOURCE="$DO_TASK_ARG"
else
    DO_TASK_SOURCE="$RALPH_DIR/$DO_TASK_ARG"
fi

if [ ! -f "$DO_TASK_SOURCE" ]; then
    echo "Error: DO_TASK file not found: $DO_TASK_SOURCE"
    exit 1
fi

# Agent selection
RALPH_AGENT="${RALPH_AGENT:-claude}"

# Shared log directory between host and container
LOG_DIR="/tmp/ralph_logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/${RALPH_AGENT}_live_${PROJECT_NAME}.log"

# Build the writable agent config tmpdir used at runtime.
#
# Strategy: copy agent-settings/<agent>/ (versionable, repo-managed config)
# into a tmpdir that the container can write to freely. Auth credentials that
# cannot live in the repo are injected on top of that copy.
#
# cp -rL resolves symlinks, so agent-settings/claude/specs -> ~/.claude/specs
# is expanded into real files — no dangling symlinks inside the container.
AGENT_CONFIG_TMP=$(mktemp -d "/tmp/ralph-${RALPH_AGENT}-XXXXXX")

case "$RALPH_AGENT" in
claude|ollama)
    # Repo config first (CLAUDE.md + specs symlink resolved), then auth credentials on top
    AGENT_SETTINGS_SRC="$RALPH_DIR/agent-settings/claude"
    [ -d "$AGENT_SETTINGS_SRC" ] && cp -rL "$AGENT_SETTINGS_SRC/." "$AGENT_CONFIG_TMP/" 2>/dev/null || true
    # OAuth subscription credentials live in ~/.claude only — not in the repo
    [ -f "$HOME/.claude/.credentials.json" ] && cp -L "$HOME/.claude/.credentials.json" "$AGENT_CONFIG_TMP/" 2>/dev/null || true
    [ -f "$HOME/.claude.json" ] && cp "$HOME/.claude.json" "$AGENT_CONFIG_TMP/.claude.json" 2>/dev/null || true
    AGENT_CONFIG_DST="/root/.claude"
    ;;
cursor)
    # Host rules first, then repo overrides on top (repo wins on conflict)
    [ -d "$HOME/.cursor" ] && cp -rL "$HOME/.cursor/." "$AGENT_CONFIG_TMP/" 2>/dev/null || true
    AGENT_SETTINGS_SRC="$RALPH_DIR/agent-settings/cursor"
    [ -d "$AGENT_SETTINGS_SRC" ] && cp -rL "$AGENT_SETTINGS_SRC/." "$AGENT_CONFIG_TMP/" 2>/dev/null || true
    AGENT_CONFIG_DST="/root/.cursor"
    ;;
codex)
    AGENT_SETTINGS_SRC="$RALPH_DIR/agent-settings/codex"
    [ -d "$AGENT_SETTINGS_SRC" ] && cp -rL "$AGENT_SETTINGS_SRC/." "$AGENT_CONFIG_TMP/" 2>/dev/null || true
    AGENT_CONFIG_DST="/root/.codex"
    ;;
esac

# Cleanup on exit
MONITOR_PANE=""
cleanup() {
    if [ -n "$MONITOR_PANE" ]; then
        case "$MUX" in
        rex) rex block close "$MONITOR_PANE" >/dev/null 2>&1 || true ;;
        tmux) tmux kill-pane -t "$MONITOR_PANE" 2>/dev/null || true ;;
        esac
    fi
    rm -rf "$AGENT_CONFIG_TMP"
}
trap cleanup EXIT

# Setup monitor pane (Rex or tmux) when running interactively.
# Rex takes priority: its env vars only exist inside a Rex terminal.
MUX=""
if [ -n "$REX_BLOCK" ] && command -v rex >/dev/null 2>&1; then
    MUX="rex"
elif [ -n "$TMUX" ]; then
    MUX="tmux"
fi

MONITOR_CMD="tail -f $LOG_FILE | jq -R --unbuffered 'fromjson? // .'"
if [ -n "$MUX" ] && [ -t 1 ]; then
    >"$LOG_FILE"
    case "$MUX" in
    rex)
        MONITOR_PANE=$(rex split -b "$REX_BLOCK" --split=right --focus=false --json \
            -- sh -c "$MONITOR_CMD" | jq -r '.block_ids[0]')
        ;;
    tmux)
        MONITOR_PANE=$(tmux split-window -h -P -F "#{pane_id}" "$MONITOR_CMD")
        tmux select-pane -L
        ;;
    esac
    echo "Monitor pane created ($MUX): $MONITOR_PANE"
else
    echo "Warning: Not running in Rex or tmux, no live monitor available"
    echo "You can monitor logs manually with: tail -f $LOG_FILE"
fi

# Build auth arguments based on agent and environment
RALPH_AUTH_ARGS=()
case "$RALPH_AGENT" in
ollama)
    RALPH_OLLAMA_MODEL="${RALPH_OLLAMA_MODEL:-qwen2.5-coder:14b}"
    RALPH_AUTH_ARGS+=(
        -e "ANTHROPIC_BASE_URL=${RALPH_ANTHROPIC_BASE_URL:-http://host.docker.internal:11434}"
        -e "ANTHROPIC_API_KEY=${RALPH_ANTHROPIC_API_KEY:-ollama}"
        -e "RALPH_OLLAMA_MODEL=$RALPH_OLLAMA_MODEL"
    )
    # Linux: host.docker.internal is not automatically available
    if [ "$(uname -s)" = "Linux" ]; then
        RALPH_AUTH_ARGS+=(--add-host=host.docker.internal:host-gateway)
    fi
    AUTH_MODE="Ollama (local) — model: $RALPH_OLLAMA_MODEL"
    ;;
claude)
    if [ "${CLAUDE_CODE_USE_BEDROCK}" = "1" ]; then
        RALPH_AUTH_ARGS+=(-v "$HOME/.aws:/root/.aws:ro")
        RALPH_AUTH_ARGS+=(
            -e "AWS_REGION=${AWS_REGION}"
            -e "AWS_DEFAULT_REGION=${AWS_DEFAULT_REGION}"
            -e "AWS_PROFILE=${AWS_PROFILE}"
            -e "CLAUDE_CODE_USE_BEDROCK=1"
        )
        AUTH_MODE="Bedrock"
    elif [ -n "$ANTHROPIC_API_KEY" ]; then
        RALPH_AUTH_ARGS+=(-e "ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY")
        AUTH_MODE="API key"
    else
        AUTH_MODE="Subscription (OAuth)"
    fi
    [ -n "$ANTHROPIC_MODEL" ] && RALPH_AUTH_ARGS+=(-e "ANTHROPIC_MODEL=$ANTHROPIC_MODEL")
    [ -n "$ANTHROPIC_SMALL_FAST_MODEL" ] && RALPH_AUTH_ARGS+=(-e "ANTHROPIC_SMALL_FAST_MODEL=$ANTHROPIC_SMALL_FAST_MODEL")
    ;;
cursor)
    RALPH_CURSOR_MODEL="${RALPH_CURSOR_MODEL:-composer-2.5}"
    RALPH_AUTH_ARGS+=(
        -e "CURSOR_API_KEY=$CURSOR_API_KEY"
        -e "RALPH_CURSOR_MODEL=$RALPH_CURSOR_MODEL"
    )
    AUTH_MODE="Cursor API key — model: $RALPH_CURSOR_MODEL"
    ;;
codex)
    RALPH_AUTH_ARGS+=(-e "OPENAI_API_KEY=$OPENAI_API_KEY")
    AUTH_MODE="OpenAI API key"
    ;;
esac

# Optional SSH config mount. The whole ~/.ssh is mounted below, but if the
# host's ~/.ssh/config is a symlink (e.g. into a dotfiles repo) it dangles
# inside the container, so ssh can't learn per-host IdentityFile mappings and
# pushes fail when keys have non-default names. Set RALPH_SSH_CONFIG to a
# config file on the host and it is mounted (symlink resolved) at
# /root/.ssh/config. Unset → nothing changes, behaviour is unchanged.
RALPH_SSH_ARGS=()
if [ -n "$RALPH_SSH_CONFIG" ]; then
    _ssh_cfg=$(cd "$(dirname "$RALPH_SSH_CONFIG")" 2>/dev/null && echo "$(pwd)/$(basename "$RALPH_SSH_CONFIG")")
    # Resolve a symlink to its real target so the mount has actual content.
    [ -L "$_ssh_cfg" ] && _ssh_cfg=$(readlink -f "$_ssh_cfg" 2>/dev/null || python3 -c "import os,sys;print(os.path.realpath(sys.argv[1]))" "$_ssh_cfg")
    if [ -f "$_ssh_cfg" ]; then
        RALPH_SSH_ARGS+=(-v "$_ssh_cfg:/root/.ssh/config:ro")
    else
        echo "Warning: RALPH_SSH_CONFIG set but not a readable file: $RALPH_SSH_CONFIG" >&2
    fi
fi

# Gate settings given in the environment (typically by a project's ralph_*.sh wrapper) win over the profile and AGENTS.md:
# forward them to the container.
for _k in RALPH_GATES TEST_GATE_TIMEOUT RALPH_TEST_CMD RALPH_TEST_ROOT RALPH_TEST_FAIL_PATTERN RALPH_REQUIRE_BRANCH \
    RALPH_STATIC_GATE RALPH_EVIDENCE_DIR RALPH_NO_COMMIT RALPH_ENV_ERROR_PATTERN RALPH_FEATURE_TAG_RE; do
    [ -n "${!_k}" ] && RALPH_AUTH_ARGS+=(-e "$_k=${!_k}")
done

echo "=== Ralph Container Launch ==="
echo "Agent:      $RALPH_AGENT"
echo "Workspace:  $WORKSPACE"
echo "DO_TASK:    $DO_TASK_SOURCE"
echo "Auth:       $AUTH_MODE"
echo "Log dir:    $LOG_DIR"
echo ""

# Set Docker TTY flags based on terminal availability
DOCKER_TTY_FLAGS="-i"
[ -t 0 ] && DOCKER_TTY_FLAGS="-it"

docker run $DOCKER_TTY_FLAGS --rm \
    -w "$WORKSPACE" \
    \
    `# Workspace - same-path mount (so directory name is preserved for beads prefix)` \
    -v "$WORKSPACE:$WORKSPACE" \
    \
    `# Agent config directory (writable tmpdir — host config is never modified)` \
    -v "$AGENT_CONFIG_TMP:$AGENT_CONFIG_DST" \
    \
    `# Git config and SSH keys for push (read-only)` \
    -v "$HOME/.gitconfig:/root/.gitconfig:ro" \
    -v "$HOME/.ssh:/root/.ssh:ro" \
    `# Optional: real SSH config when the host's is a symlink (RALPH_SSH_CONFIG)` \
    "${RALPH_SSH_ARGS[@]}" \
    \
    `# Shared log directory for host monitoring` \
    -v "$LOG_DIR:$LOG_DIR" \
    \
    `# Auth config (built dynamically based on environment)` \
    "${RALPH_AUTH_ARGS[@]}" \
    \
    `# Ralph script config paths (inside container)` \
    -e "RALPH_AGENT=$RALPH_AGENT" \
    -e "AGENT_CONFIG_DIR=$AGENT_CONFIG_DST" \
    -e "DO_TASK_FILE=/opt/ralph/DO_TASK.md" \
    -e "BOOTSTRAP_FILE=/opt/ralph/BOOTSTRAP.md" \
    -e "VERIFY_FILE=/opt/ralph/VERIFY.md" \
    -e "IS_SANDBOX=1" \
    -e "RALPH_LOG_DIR=$LOG_DIR" \
    -e "RALPH_PROJECT_NAME=$PROJECT_NAME" \
    -e "OTX_KEY_CI=$OTX_KEY_CI" \
    ${MAX_ITERATIONS:+-e "MAX_ITERATIONS=$MAX_ITERATIONS"} \
    ${MAX_COST:+-e "MAX_COST=$MAX_COST"} \
    ${AGENT_TIMEOUT:+-e "AGENT_TIMEOUT=$AGENT_TIMEOUT"} \
    \
    `# Script and task definition - read-only` \
    -v "$RALPH_DIR/ralph-loop.sh:/opt/ralph/ralph-loop.sh:ro" \
    -v "$RALPH_DIR/gates:/opt/ralph/gates:ro" \
    -v "$DO_TASK_SOURCE:/opt/ralph/DO_TASK.md:ro" \
    -v "$RALPH_DIR/BOOTSTRAP.md:/opt/ralph/BOOTSTRAP.md:ro" \
    -v "$RALPH_DIR/VERIFY.md:/opt/ralph/VERIFY.md:ro" \
    \
    "${RALPH_IMAGE:-ralph-python:latest}"
