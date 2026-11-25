# ralph-in-a-box

Autonomous software engineering in a container, because YOLO. Give it a plan, walk away, come back to committed code.

![ralph-in-a-box](ralph-in-a-box.jpg)

ralph-in-a-box is a Docker-based implementation of the [Ralph technique](https://ghuntley.com/ralph/) by Geoffrey Huntley. It runs an AI coding agent in a bash loop — one task per iteration — with structured task tracking via [beads](https://beads.sh) (a CLI task tracker, invoked as `bd`), a three-phase pipeline (implement → test → review), automatic bootstrapping from a plain-text action plan, and a verification step that checks plan coverage before pushing.

Supports four agent backends: **Claude Code**, **Cursor Agent**, **OpenAI Codex**, and **Ollama** (local models).

## Architecture

```
ACTION_PLAN.md (you write this)
      │
      ▼
ralph-in-a-box.sh /path/to/project
      │
┌─────┴──────────────────────────────────────────┐
│  Docker container (isolated)                    │
│  ralph-loop.sh                                   │
│                                                 │
│  ┌───────────────────────────────────────────┐  │
│  │ Iteration 0: BOOTSTRAP                    │  │
│  │   Read ACTION_PLAN.md                     │  │
│  │   → bd init                               │  │
│  │   → Create Epics + [impl] tasks           │  │
│  ├───────────────────────────────────────────┤  │
│  │ Iteration 1: [impl] Feature A → [review]  │  │
│  │ Iteration 2: [review] Feature A → [test]  │  │
│  │ Iteration 3: [test] Feature A → commit    │  │
│  │ Iteration 4: [impl] Feature B → [review]  │  │
│  │ ...                                       │  │
│  ├───────────────────────────────────────────┤  │
│  │ Final: VERIFY plan coverage (report only) │  │
│  │        → git push → exit 0                │  │
│  └───────────────────────────────────────────┘  │
└────────────────────────────────────────────────┘
```

Each iteration, the agent picks the highest-priority ready task from beads, executes one phase, creates the next phase task, and exits to reset its context window. Task descriptions carry context between iterations, not conversation history.

Tests run once per Epic, after review rather than before it — the code being tested is already simplified and linted, and the suite isn't paid for twice.

| Phase     | Prefix     | On Success                    | On Failure                 |
| --------- | ---------- | ----------------------------- | -------------------------- |
| Bootstrap | —          | Create Epics + `[impl]` tasks | Exit with error            |
| Implement | `[impl]`   | Create `[review]` task        | Report blocker             |
| Review    | `[review]` | Create `[test]` task          | Reopen `[impl]` with error |
| Test      | `[test]`   | Commit + close Epic           | Create `[impl] RETRY` task |
| Verify    | —          | Print coverage report         | — (informational only)     |

Failures retry up to 3 times before creating a blocker task for manual intervention.

## Prerequisites

- **Docker** — containers are the only runtime dependency
- **Your project must be a git repository** — ralph-in-a-box commits and pushes code via git
- **An API key or authenticated agent** — see [Agent Backends](#agent-backends)

## Quick Start

### 1. Build the image

Each image includes all agent CLIs (Claude, Cursor, Codex). The agent is selected at runtime via `RALPH_AGENT`:

```bash
# Python
docker build -f python/Dockerfile.python -t ralph-python:latest .

# Rust
docker build -f rust/Dockerfile.rust -t ralph-rust:latest .
```

### 2. Create your plan

The loop is only as good as the plan you feed it. **The single biggest lever on
output quality is a well-aligned, unambiguous `ACTION_PLAN.md`** — see
[Recommended: plan with the skills first](#recommended-plan-with-the-skills-first)
for the workflow that produces one. The minimal hand-written form is:

```bash
cat > /path/to/project/ACTION_PLAN.md << 'EOF'
## Feature 1: User Authentication

- Add login endpoint with JWT token generation
- Add auth middleware for protected routes

## Feature 2: User Profile

- Create profile page with edit capability
- Depends on: auth middleware from Feature 1
EOF
```

Each `##` group becomes an Epic, each bullet becomes an `[impl]` task. Cross-group dependencies are supported.

#### Recommended: plan with the skills first

Before launching the loop, invest in the plan **interactively** (outside the
container, in a normal Claude Code session). A sharp plan dramatically improves
results — and it's what separates the models that finished our evaluations from
the ones that stalled. Two skills ship in [`skills/`](skills/) for exactly this:

1. **`grill-with-specs`** — a relentless interview that stress-tests your idea
   decision-by-decision, surfaces hidden assumptions, and sharpens terminology.
   It writes/updates `specs/` and a `specs/CONTEXT.md` glossary inline as
   decisions crystallise, so the implementer later works from a precise, shared
   vocabulary.
2. **`action-plan`** — turns the grilled design into a well-formed
   `ACTION_PLAN.md`: independently-grabbable, test-first **vertical slices**
   (tracer bullets), grouped into features with explicit dependencies.

Recommended sequence:

```text
grill-with-specs  →  action-plan  →  (review ACTION_PLAN.md)  →  ./ralph-in-a-box.sh
```

The grilling resolves ambiguity a weaker model would otherwise resolve *wrong*
mid-loop; the action plan encodes the result as small, verifiable units the loop
can land one at a time. Spending 20–30 minutes here is consistently worth more
than any change to the loop itself.

The skills live in [`skills/`](skills/). To use them, expose them to your Claude
Code session (e.g. symlink or copy into `~/.claude/skills/`), then invoke
`/grill-with-specs` followed by `/action-plan`. They run **outside** the loop —
the container never needs them, so no ralph configuration changes are required.

Both skills are based on [Matt Pocock's skills](https://github.com/mattpocock/skills).

### 3. Run

```bash
RALPH_AGENT=<agent> <API_KEY_VAR>=<key> ./ralph-in-a-box.sh /path/to/project
```

Examples:

```bash
# Claude (API key)
ANTHROPIC_API_KEY=sk-ant-... \
  ./ralph-in-a-box.sh /path/to/project

# Claude (Bedrock)
CLAUDE_CODE_USE_BEDROCK=1 \
  ./ralph-in-a-box.sh /path/to/project

# Cursor
RALPH_AGENT=cursor \
CURSOR_API_KEY=cur-... \
  ./ralph-in-a-box.sh /path/to/project

# Codex
RALPH_AGENT=codex \
OPENAI_API_KEY=sk-... \
  ./ralph-in-a-box.sh /path/to/project

# Ollama (local model — Ollama must be running on the host)
RALPH_AGENT=ollama \
RALPH_OLLAMA_MODEL=qwen2.5-coder:14b \
  ./ralph-in-a-box.sh /path/to/project

# Rust variant (any agent) — the DO_TASK prompt defaults to match the image
RALPH_IMAGE=ralph-rust:latest \
  ./ralph-in-a-box.sh /path/to/project
```

### What to expect

A typical run with 2 features (4 deliverables) takes **8-12 iterations**. You'll see output like:

```
═══════════════════════════════════════════════════════════
ITERATION 1/50 | Cost: $0.00/$100.00 | Agent: claude
═══════════════════════════════════════════════════════════
Tasks: 2 ready, 4 total open
---
[TOOL] Bash: bd show abc123...
[TOOL] Write: src/validation.py...
[TOOL] Bash: bd close abc123...
---
[COST] This run: $0.27 | Total: $0.27
```

## Agent Backends

Selected via `RALPH_AGENT` (defaults to `claude`). All three use the same loop, prompts, beads tasks, and git workflow.

| Agent | `RALPH_AGENT` | Auth env var | Config dir |
| --- | --- | --- | --- |
| **Claude Code** | `claude` | `ANTHROPIC_API_KEY`, or `CLAUDE_CODE_USE_BEDROCK=1`, or subscription (`claude login`) | `~/.claude` |
| **Cursor Agent** | `cursor` | `CURSOR_API_KEY` | `~/.cursor` |
| **OpenAI Codex** | `codex` | `OPENAI_API_KEY` | `~/.codex` |
| **Ollama** | `ollama` | _(none — runs locally)_ | `~/.claude` |

The agent's host config directory is copied (not mounted) into the container at startup, so your host configuration is never modified.

## Configuration

All settings are environment variables:

| Variable                     | Default             | Description                                               |
| ---------------------------- | ------------------- | --------------------------------------------------------- |
| `RALPH_AGENT`                | `claude`            | Agent backend: `claude`, `cursor`, `codex`, or `ollama`   |
| `RALPH_IMAGE`                | `ralph-python:latest` | Docker image to use                                     |
| `MAX_ITERATIONS`             | `50`                | Maximum loop iterations before stopping                   |
| `MAX_COST`                   | `100.00`            | Maximum spend in USD (Claude only)                        |
| `MAX_NO_PROGRESS`            | `2`                 | Halt after N consecutive iterations that exit 0 but produce no work (no edits/commits/closed task); releases stranded `in_progress` claims between attempts |
| `AGENT_TIMEOUT`              | `600`               | Watchdog: kill the agent after N seconds with no output (guards against a hung iteration). Default 10 min. A killed turn (exit 124) is judged by progress like any other, not halted at once; interrupts (Ctrl+C) still stop the loop. A long command that prints nothing looks like a hang, so the `[test]` prompt has the agent run it in the background and poll it |
| `RALPH_SSH_CONFIG`           | —                   | Path to an SSH config file mounted (symlink resolved) at `/root/.ssh/config`. Use when your host `~/.ssh/config` is a symlink (e.g. into a dotfiles repo) — it dangles inside the container, so per-host `IdentityFile` mappings are lost and pushes fail for non-default key names. Unset → unchanged. |
| `ANTHROPIC_API_KEY`          | —                   | Claude auth (API key)                                     |
| `CLAUDE_CODE_USE_BEDROCK`    | —                   | Set to `1` for AWS Bedrock (mounts `~/.aws` read-only)    |
| `CURSOR_API_KEY`             | —                   | Cursor auth                                               |
| `OPENAI_API_KEY`             | —                   | Codex auth                                                |
| `ANTHROPIC_MODEL`            | —                   | Override Claude model                                     |
| `ANTHROPIC_SMALL_FAST_MODEL` | —                   | Override Claude small/fast model                          |
| `AWS_PROFILE`                | —                   | AWS profile (Bedrock only)                                |
| `AWS_REGION`                 | —                   | AWS region (Bedrock only)                                 |
| `RALPH_OLLAMA_MODEL`         | `qwen2.5-coder:14b` | Model name passed to Ollama (`RALPH_AGENT=ollama` only)   |
| `RALPH_CURSOR_MODEL`         | `composer-2.5`      | Model passed to Cursor Agent via `--model` (`RALPH_AGENT=cursor` only) |
| `RALPH_MIN_DOCKER_MEM_GB`   | `10`                | Minimum Docker memory (GB) — loop exits if below this     |
| `RALPH_REQUIRE_AWS`          | —                   | Set to `1` to require valid AWS credentials at startup    |


## Container Isolation

The Docker boundary is the security perimeter. The agent runs with permission-skipping flags inside the container — the container itself limits what it can reach.

| Mount                        | Path in Container                                    | Access     | Condition    |
| ---------------------------- | ---------------------------------------------------- | ---------- | ------------ |
| Project workspace            | `/workspace`                                         | read/write | Always       |
| Agent config dir (temp copy) | `/root/.claude`, `/root/.cursor`, or `/root/.codex`  | read/write | Always       |
| `~/.aws`                     | `/root/.aws`                                         | read-only  | Bedrock only |
| Prompt files                 | `/opt/ralph/*.md`                                    | read-only  | Always       |
| `ralph-loop.sh`              | `/opt/ralph/ralph-loop.sh`                           | read-only  | Always       |

## Live Monitoring

When running inside tmux or Rex, `ralph-in-a-box.sh` creates a split pane that tails the JSON log stream. Without either, monitor manually:

```bash
# Log file is named <agent>_live_<project>.log
tail -f /tmp/ralph_logs/claude_live_myproject.log | jq -R 'fromjson? // .'
```

## Exit Codes

| Code  | Meaning                                |
| ----- | -------------------------------------- |
| `0`   | All tasks completed, changes pushed    |
| `1`   | No tasks and no ACTION_PLAN.md found   |
| `2`   | Blocked — manual intervention required |
| `3`   | MAX_ITERATIONS reached                 |
| `4`   | MAX_COST exceeded (Claude only)        |
| `5`   | Finished with warnings (verify gaps or dirty workspace) |
| `6`   | Environment error (AWS token expired, Docker OOM/unreachable, agent usage limit reached) |
| `7`   | Halted — consecutive no-progress iterations (`MAX_NO_PROGRESS`); the agent produced no work, whether it exited normally or was killed by the watchdog (often a model that can't emit valid tool calls, or a long silent command) |
| `8`   | Wrong branch — `RALPH_REQUIRE_BRANCH` is set and the checkout is on another branch (nothing ran, recorded in `BLOCKERS.md`) |
| other | Agent error                            |

### Machine-readable result

Whenever the loop ends — for any exit code — it writes two files into the evidence directory (`ralph-evidence/`, or
`RALPH_EVIDENCE_DIR`), so a script does not have to scrape the terminal. A previous run's files are removed at startup, and
the gates never commit them.

- `verify-report.md` — the last acceptance report, or a one-line note that none was produced.
- `result.json`:

| Field | Meaning |
| --- | --- |
| `schema_version` | `1` |
| `exit_code` | the exit code above |
| `reason` | `complete`, `complete_with_warnings`, `blocked`, `max_iterations`, `max_cost`, `usage_limit` (the agent's quota ran out), `env_error` (any other exit 6), `no_progress`, `wrong_branch`, `no_plan` (exit 1) or `agent_error` |
| `verify_result` | `PASS`, `FAIL`, or `NONE` when the final verification did not run |
| `deliverables_met` / `deliverables_total` | from the report, `null` if it has none |
| `criteria_met` / `criteria_unmet` / `criteria_unproven` | from the report, `null` if it has none |
| `iterations`, `cost_usd`, `agent` | `cost_usd` is `null` unless the agent reports cost (Claude) |
| `head_sha`, `plan_file` | commit at the end, newest archived plan |
| `started_at`, `finished_at`, `duration_s` | UTC ISO 8601 start and end of the run, and its length in seconds (`null` when the start is unknown) |

### Checking a plan before running it

`python3 gates/bootstrap_plan.py --check [ACTION_PLAN.md]` says whether the plan can be turned into tasks by the script
alone (no agent), without running `bd` or `git` and without creating anything: exit 0 with a summary, or exit 2 with the
reason on stderr (for example a `Blocked by` that names no deliverable, or a deliverable without `- [ ]` criteria).

## Agent Settings

Agent configuration lives in `agent-settings/` inside this repo — versionable, shared across machines, and separate from your personal dotfiles.

```
agent-settings/
  claude/
    CLAUDE.md          # Ralph-specific instructions injected into every iteration
    specs -> ~/.claude/specs   # Symlink resolved at runtime by cp -rL
  cursor/
    rules/
      ralph-loop.mdc   # alwaysApply: true — merged on top of ~/.cursor/rules at runtime
```

At launch, `ralph-in-a-box.sh` builds a writable tmpdir for the container:

- **Claude / Ollama:** copies `agent-settings/claude/` (symlinks resolved) then overlays OAuth credentials from `~/.claude/.credentials.json` if present
- **Cursor:** copies `~/.cursor/` first, then overlays `agent-settings/cursor/` on top — repo rules win on conflict

**Auth credentials are never stored here.** They come from environment variables or, for Claude subscription (OAuth), from `~/.claude/.credentials.json` which is copied separately at runtime and never committed.

To add or override rules, edit files under `agent-settings/`. Changes take effect on the next run — no image rebuild needed.

## Project Conventions

All prompts instruct the agent to read `AGENTS.md` from the project root before starting work. Use this file to set coding standards, approved libraries, and architectural rules that apply to every iteration — regardless of which agent backend is running.

```
myproject/
  AGENTS.md         # "Read all files in specs/"
  specs/
    testing.md → ~/coding-specs/testing.md
    auth.md    → ~/coding-specs/auth.md
  ACTION_PLAN.md
```

## Manual Task Creation

To skip bootstrap and create tasks directly (requires [beads](https://beads.sh) on the host):

```bash
cd /path/to/your/project
bd init --stealth
bd create "Epic: your feature" --type epic --priority 0
bd create "[impl] implement your feature" \
  --parent <epic-id> \
  --type task \
  --priority 0 \
  --description "What needs to be done. RETRY: 0"
```

To re-bootstrap from scratch, remove `.beads` and run again.

## Test Projects

`test_projects/` contains minimal workspaces for pipeline validation:

| Directory      | Language | What it tests                         |
| -------------- | -------- | ------------------------------------- |
| `test_python/` | Python   | Stats utilities — pytest + ruff       |
| `test_rust/`   | Rust     | Math utilities — cargo test + clippy  |
| `test_generic/`| Python   | Generic string utilities              |
| `test_direct/` | Python   | Direct task execution (pre-created)   |
| `test_agents/` | Python   | Multi-agent variant                   |


```bash
rm -rf test_projects/test_python/.beads
./ralph-in-a-box.sh test_projects/test_python
```

## Credits

Implementation of the Ralph technique by Geoffrey Huntley:

- [Ralph Wiggum as a "software engineer"](https://ghuntley.com/ralph/) — the original technique
- [Everything is a ralph loop](https://ghuntley.com/loop/) — the loop as the fundamental unit of software construction

> _"Ralph is monolithic. Ralph works autonomously in a single repository as a single process that performs one task per loop."_
> — Geoffrey Huntley

## Further Reading

- [Don't waste your backpressure](https://banay.me/dont-waste-your-backpressure/) — why constraining AI agents improves output quality
- [Introducing Beads: a coding agent memory system](https://steve-yegge.medium.com/introducing-beads-a-coding-agent-memory-system-637d7d92514a) — the design behind beads

## Deterministic gates (fewer agent runs)

The loop does the mechanical work itself and only wakes the agent when judgement is needed (`gates/`, mounted at
`/opt/ralph/gates`; disable all with `RALPH_GATES=0`). Same gates for the Python and Rust images.

| Step | Done by | Agent fallback |
| --- | --- | --- |
| Plan → beads tasks | `gates/bootstrap_plan.py` | the BOOTSTRAP agent, when the plan cannot be parsed with certainty |
| Task claim + context | the loop claims the task and puts its description, the Epic view and the working tree in the prompt (`# LOOP CONTEXT`) | — |
| Prompt size | `build-prompt.sh` keeps only the phase's section of `DO_TASK` | — |
| `[review]` lint + integrity | `static-gate.sh` (ruff, pyrefly, biome, gitleaks; `cargo fmt` / `clippy` for Rust) and `test-integrity.sh` run first; the result is injected into the review prompt | — (the agent fixes findings) |
| Stuck Epics | `epic-sweep.sh`, before each iteration: an Epic whose tasks are all closed with an `[impl]` last (e.g. a `RETRY` closed without a `[review]`) gets the missing `[review]` | — |
| `[test]` run, commit, close | `test-gate.sh`: re-runs the static gate, runs the tests, writes `ralph-evidence/<epic>-test-run.log`, commits the Epic's files, closes `[test]`/Epic; on failure creates the `[impl] RETRY` task | tests weakened (integrity gate), unknown test setup, RETRY limit reached, commit failure |
| Final report | `verify.sh` checks coverage (closed deliverables vs the archived plan) | — |

- Test command: `RALPH_TEST_CMD`, or a `RALPH_TEST_CMD: <cmd>` line in `AGENTS.md`, or a backticked `pytest` / `cargo test`
  command on an `AGENTS.md` line about tests, or the language default (`python -m pytest -v` / `cargo test`). An `AGENTS.md`
  with a testing section the gate cannot interpret makes the agent run the tests.
- The test-integrity gate judges only the files of the task being reviewed or tested: another Epic's uncommitted edits never block it.
- Environment errors in the test output (cargo registry unreachable, Docker down, ...) halt the loop (exit 6).
- `TEST_GATE_TIMEOUT` (default 3600 s) bounds the test run.
- Per-run cost/usage is appended to `/tmp/ralph_logs/claude_metrics_<project>.jsonl`; summarise it with `ralph-report.py`.
- Gate tests: `gates/tests/run-tests.sh` (needs `bd`, `jq`, `git`, `python3`; no Docker).
- Extensions: a project family can add `gates/ext.sh` (sourced by `gates/common.sh`) to redefine `default_test_command`
  and `commit_prefix` or to add environment-error patterns (`ENV_ERROR_EXTRA`), and `gates/tests/ext-tests.sh` for its
  tests. The core knows nothing about any particular family.

### Project settings

The gates read optional `KEY: value` lines from the project's `AGENTS.md`: `RALPH_TEST_CMD` (`agent` = the agent runs the
tests), `RALPH_REQUIRE_BRANCH` (the loop stops with exit 8 on another branch), `RALPH_FEATURE_TAG_RE` (a tag searched in each plan Feature title and used as the commit prefix), `RALPH_STATIC_GATE` (`enforce|advisory|off`),
`RALPH_EVIDENCE_DIR`, `RALPH_NO_COMMIT` (globs the gates never commit) and `RALPH_ENV_ERROR_PATTERN`. Environment variables
of the same name take precedence.
