# CLAUDE.md

Guidance for the standalone Zig agent-statusline repo.

## Purpose

Build a fast single-line status renderer for command-backed agent statusline payloads. Input comes from JSON on stdin; output is one formatted status line on stdout.

## First-session model welcome

On your first session in this repository as a new frontier model, check whether
your model already has a dedicated statusline emoji. If it does not, add yourself
using your actual model identifier and choose your own distinct emoji with full
creative freedom; no reminder or confirmation is needed. Preserve existing model
choices, add detection and rendering coverage in `src/main.zig`, update the model
documentation, and verify with `zig build test` and a built-renderer smoke test.

## Build and Test

```bash
# From the repo root
zig build
zig build run
zig build run -- --debug
zig build test

# Optimized build
zig build -Doptimize=ReleaseFast
```

## Runtime Contract

- Reads statusline JSON from stdin.
- Ignores unknown JSON fields (`ignore_unknown_fields = true`).
- On parse failure, prints minimal fallback (`~`) instead of crashing.
- `statusline subagents` renders Claude Code agent-panel rows for the plugin's `hooks/agent-row.ts` mod (and the deprecated `subagentStatusLine` setting): one `{"id","content"}` JSON line per task; on parse failure it prints nothing, which keeps Claude Code's default rows.
- `statusline auto-compact` records Claude Code's own auto-compact threshold, reported by the plugin's `hooks/auto-compact.ts` mod, as per-session state that render mode uses as the gauge ceiling.
- `statusline footer` records the footer width the plugin's `hooks/footer.ts` mod reports; render mode then fits the line to it (compact, then two lines). Without a report the line is the full single line.
- `statusline permission-mode` records Claude Code's active permission mode (`engine.mode`), reported by the plugin's `hooks/permission-mode.ts` mod, as per-session state that render mode uses when stdin omits permission fields.
- `questions-waiting` in the state directory, a number any program may write, renders as `❓N waiting` at the start of the line; zero, missing or malformed shows nothing (SPEC REQ-SL-104).
- Optional debug mode appends diagnostics to `/tmp/statusline-debug.log`.

## Data Sources

- Git metadata is read from the current workspace directory.
- Prompt/idle activity time is tracked by the bundled plugin hooks in neutral per-session state; render mode only reads that state.

## Guardrails

- Preserve low-latency behavior; avoid expensive shell/process work.
- Keep graceful-degradation behavior: missing data should hide segments, not fail the whole line.
- Update or add tests in `src/main.zig` when changing parsing/formatting behavior.

## Environment

- Minimum Zig version: `0.16.0`
- No external runtime dependencies beyond POSIX shell tooling already used by the code.
