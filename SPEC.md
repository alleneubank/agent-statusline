# Statusline SPEC

Retroactive specification for the Zig agent statusline renderer in this repo. Authored 2026-04-12 from the existing implementation in `src/main.zig`.

## Problem

Agent runtimes such as Claude Code and Codex can spawn a command-backed statusline process with a JSON snapshot on stdin. The renderer must:

- Turn a single JSON blob on stdin into a single terminal-formatted line on stdout.
- Be fast enough to feel instantaneous on every agent turn (target: < 50 ms wall).
- Surface workspace location and Git changes, model and context usage, permission mode, native goal progress, cost, time, and hook-owned activity.
- Never crash the rendering pipeline. A bad input, a missing file, or a dead subprocess degrades to a safe fallback (`~`), not a broken prompt.

## Non-goals

- Not a general-purpose prompt engine. The segment set is fixed; configuration lives in code.
- Not a persistent daemon. One process per render; no background polling.
- Not authoritative for any data source. Every data read is best-effort and may return null / empty.
- No network I/O of any kind.
- No rl or missionctl integration, loop-state parsing, or replacement loop projection.

## Domain model

```
stdin (JSON StatuslineInput)
      │
      ▼
┌──────────────────────┐       ┌────────────────────────┐
│  parseFromSlice      │ fail  │ fallback: "~\n" to     │
│  (ignore_unknown…)   ├──────▶│ stdout, exit 0         │
└──────┬───────────────┘       └────────────────────────┘
       │ ok
       ▼
┌──────────────────────────────────────────────────────┐
│ Segment pipeline (writes into a 1 KiB output buffer) │
│                                                      │
│  questions waiting     (machine-wide state file)     │
│  host/session@ prefix  (gethostname + $ZMX_SESSION)  │
│  path + branch + git-status                          │
│  native goal + permission mode (stdin fields)         │
│  model + gauge + effort + cost + duration + lines    │
│  activity time         (hook-owned neutral state)            │
└──────┬───────────────────────────────────────────────┘
       │
       ▼
   stdout (one line; up to three when the footer is too narrow, REQ-SL-102, REQ-SL-104)
```

### Key types (source: `src/main.zig`)

- `StatuslineInput` — the stdin contract for supported producers. Fields are all optional. `ContextWindow` carries the producer's own accounting; its `context_window_size` is a raw model capacity with no auto-compact reserve removed, never the gauge's ceiling. `context_window.current_usage` token counts lead, `used_percentage` is the percentage-only fallback, and transcript parsing sits behind both (REQ-SL-052).
- `ContextCeiling` — `{ auto_compact_window, unconfigured, reported, output_reserve }`; `reported` is the client's own threshold (REQ-SL-101) and outranks the rest, resolved once per render so every usage path divides by the same number. `tokens(window_size)` returns the auto-compact threshold per REQ-SL-091.
- `ActivityState` — hook-owned per-session state containing `working` / `idle`, `last_prompt_at`, `idle_since`, and `updated_at`. It lets the renderer show prompt and idle transitions without requiring producer statusline payload changes.
- `ContextUsage` — `{ percentage, total_tokens }`. Renders a 5-char, 40-step eighth-block gauge with an RGB gradient (green → yellow → red).
- `ModelType` — `opus | sonnet | haiku | fable | mythos | gpt_astra | gpt_sol | gpt6_luna | gpt56_sol | gpt56_terra | gpt56_luna | gpt55 | gpt54 | gpt54_mini | gpt53_codex_spark | codex | kimi | grok | deepseek | deepseek_flash | deepseek_pro | glm | qwen | gemini_neon | gemini_carbon | unknown`. Drives the model glyph (`🎭📜🍃🦊🔱🌠🌞🌕☀️🌍🌙🧠🔧⚡✨⌘🌑🌌🐳🐬🔮🐉💡💎?`). `kimi` matches Kimi Code ids (`kimi-code/k3`) and bare Kimi version names on non-Kimi producers (`k3[1m]`, `Kimi K2`). `grok` matches xAI Grok display names and ids (`Grok 4.5`, `Grok Build`, `grok-4`, `grok-build`). DeepSeek tiers split inside the brand branch: a whole `Flash` token selects `deepseek_flash` and a whole `Pro` token selects `deepseek_pro`, so tier tokens never leak to another producer's name. `gemini_neon` matches Gemini 4 Neon display names and ids (`Gemini 4 Neon`, `Gemini 4 Neon (High)`, `gemini-4-neon`) and `gemini_carbon` matches Gemini 4 Carbon display names and ids (`Gemini 4 Carbon`, `Gemini 4 Carbon (High)`, `gemini-4-carbon`, `gemini-4-carbon-high`), while leaving other Gemini names unaffected.
- `EffortLevel` — `minimal | low | medium | high | xhigh | max | ultra`. Resolved from the structured Claude Code `effort.level` field first, then from a whole-token scan of the Codex model-with-reasoning `model.display_name`. Drives the `💭` badge.
- `ServiceTier` — `fast`. Resolved from a recognized Codex model's structured `service_tier` when present, with an exact, case-insensitive `fast` or `priority` token in `model.display_name` as the legacy fallback. Drives the `🚀` badge.
- `CodexGoal` — optional producer-provided goal snapshot containing `objective`, `status`, `token_budget`, `tokens_used`, and `time_used_seconds`. Only active goals render.
- `PermissionsInput` — optional Codex permission snapshot containing explicit `mode` / `label`, `approval_policy`, approval reviewer, active profile identity, filesystem/network labels, enforcement, `yolo`, and an optional `next_turn` snapshot. The renderer also accepts top-level Codex `approval_policy` / `sandbox_policy` fields and a best-effort `permission_mode` compatibility fallback for Claude-like producers.
- `SubagentTask` — one row of Claude Code's `subagentStatusLine` payload: required `id`, optional `name`, `agentType`, `description`, `label`, `model` (resolved model id, absent until resolved), `effort` (tier label or numeric budget), `contextWindowSize`, `tokenCount`. Each task parses on its own from `SubagentStatusInput.tasks`, so one unreadable task cannot blank the others.
- `GitStatus` — `{ added, modified, deleted, untracked }`. Parsed from `git status --porcelain`.

## Invariants

- **I-1 Single-line output.** Exactly one newline, at the end. No mid-line newlines, except where the line is fitted to a narrow footer (REQ-SL-102, REQ-SL-104). `subagents` mode (REQ-SL-004B) instead writes one JSON line per row, each ending in a newline, and no row body contains a newline.
- **I-2 Crash-free.** Any error in any segment must be swallowed into "skip that segment" or, at worst, into the `~\n` fallback. A return code of 0 is always produced (subject to OS limits).
- **I-3 Sub-process budget.** All `git` subprocess calls run against the workspace `current_dir`. No network. Statusline producers are expected to hide or kill slow renders.
- **I-4 State writes are scoped.** Render mode never writes to producer files or the repo. Hook mode writes only small per-session activity files under `STATUSLINE_STATE_DIR`, `XDG_STATE_HOME/agent-statusline`, or `~/.local/state/agent-statusline`. Debug/capture writes remain opt-in.
- **I-5 File reads are bounded.** Every direct file read caps the byte count (512 KiB tail for transcripts).
- **I-6 Unknown fields are ignored.** All JSON parses use `ignore_unknown_fields = true`. Schema additions upstream must not break the statusline.
- **I-7 Empty segments are hidden.** A segment that has nothing interesting to say emits zero bytes (not even a leading space).

## Requirements

### Input

- **REQ-SL-001**: The statusline reads one JSON statusline document from stdin. Fields are all optional. Unknown fields are ignored.
- **REQ-SL-002**: If stdin JSON fails to parse, emit `~\n` (cyan) to stdout and exit 0. Log the parse error to `/tmp/statusline-debug.log` when `--debug` is set.
- **REQ-SL-003**: `--debug` command-line flag or `STATUSLINE_DEBUG=1` enables writing the raw input, rendered output, and any diagnostics to `/tmp/statusline-debug.log` (append-only). `STATUSLINE_DEBUG_LOG=/absolute/path.log` overrides the debug log destination.
- **REQ-SL-004A**: `activity-hook [event]` is a hook subcommand. It reads one hook JSON document from stdin, updates neutral activity state when possible, prints `{}` plus one newline, and exits 0. Unknown hook fields are ignored.
- **REQ-SL-004B**: `subagents` renders Claude Code agent-panel rows. Its callers are the plugin's agent-row mod (REQ-SL-004C) and the `subagentStatusLine` setting, which Claude Code deprecated in favor of mods (Claude Code docs, "Subagent status lines": https://code.claude.com/docs/en/statusline.md). It reads one JSON object on stdin whose `tasks` array has one entry per agent-panel row, and writes one `{"id": "<task id>", "content": "<row body>"}` JSON line per task it renders. The row body follows the main line's model-segment order: context gauge (`tokenCount` against the REQ-SL-091 ceiling of `contextWindowSize`, shown only when both are present), the model glyph from `ModelType.fromName(model)` (REQ-SL-051; an unrecognized id is `?`), the effort dial (REQ-SL-090; tier labels only, a numeric budget hides it), then `name` (else `agentType`) and a gray `· label` (else `description`). Until `model` resolves the glyph slot shows a gray `⋯`, distinct from `?`. Task text is capped (48 bytes for the name, 160 for the label) and control bytes become spaces, so a row cannot break or inject terminal escapes. Rows are capped at 64 per tick. A task without a string `id` or with a mistyped known field is skipped, which keeps Claude Code's default row for it; a payload that does not parse writes nothing (every row keeps its default) and exits 0. Unknown fields, including the base hook fields and `columns`, are ignored. The ceiling resolves without a settings read (no configured window, `CLAUDE_CODE_MAX_OUTPUT_TOKENS` honored), because the command runs every refresh tick. With `STATUSLINE_CAPTURE_DIR` set, outputs are captured as `statusline-*.output.jsonl`.
- **REQ-SL-004C**: The plugin's `hooks/agent-row.ts` mod (Claude Code only, wired by `hooks/register.ts`, the module `hooks/hooks.json` `modules` names) answers each `ui.render` `AgentRow` by running `subagents` with a one-task payload mapped from the row's AgentInfo (`type` becomes `agentType`; `id`, `name`, `description`, `label`, `model`, `effort`, `contextWindowSize`, `tokenCount` pass through) and setting the row's `body` to the matching line's `content`. The binary is `AGENT_STATUSLINE_BIN`, else `statusline` on PATH. A missing binary, nonzero exit, timeout (2 s), or skipped task leaves the row to Claude Code. Bodies are cached by payload (at most 256 entries) so an unchanged row does not spawn a process. The activity hooks live in `hooks/activity-hooks.json`, named by both manifests' `hooks`, because Codex's hooks-file parser rejects the `modules` key.
- **REQ-SL-004**: `STATUSLINE_CAPTURE_DIR=/absolute/dir` enables live replay artifacts without changing visible output. For each render, the statusline writes `statusline-*.input.json` and `statusline-*.output.ansi` into the directory when possible. The directory must already exist; failures are swallowed per I-2.

### Workspace segment

- **REQ-SL-010**: When `workspace.current_dir` is missing, emit `~` and skip all workspace-dependent Git segments.
- **REQ-SL-011**: When `current_dir` is present, render the path via `formatPathShort` — home-relative, abbreviating intermediate segments on long paths, last segment full.
- **REQ-SL-012**: When `current_dir` is inside a git repo, detect this via `git rev-parse --is-inside-work-tree` and enable git-dependent segments.
- **REQ-SL-013**: When the git branch equals the last path segment, color the last path segment green and skip the `[branch]` display. Otherwise render `[branch]` (abbreviated via `abbreviateBranch`).
- **REQ-SL-014**: Abbreviation rules for branches: Linear-issue pattern (`PREFIX-NNNN[-suffix]`) truncates to `PREFIX-NNNN`. Other branches get the per-segment `abbreviateSegment` treatment (first letter per hyphen-separated token, `0x`-prefixed tokens keep three chars).
- **REQ-SL-015**: Git status indicators (`+N ~N -N ?N`) render inside the same bracket pair as the branch when any are non-zero.

### Retired integration requirements

The rl and missionctl renderer integrations are removed. Their identifiers remain
reserved for traceability; Git history contains the retired contracts.

- **REQ-SL-020**, **REQ-SL-021**, **REQ-SL-022**, **REQ-SL-023**, **REQ-SL-024**: RETIRED — direct loop/review state rendering.
- **REQ-SL-030**, **REQ-SL-031**, **REQ-SL-032**, **REQ-SL-033**, **REQ-SL-034**, **REQ-SL-035**, **REQ-SL-036**, **REQ-SL-037**, **REQ-SL-038**, **REQ-SL-039**: RETIRED — mirrored rl state rendering.
- **REQ-SL-061**, **REQ-SL-062**, **REQ-SL-063**, **REQ-SL-064**, **REQ-SL-065**, **REQ-SL-066**, **REQ-SL-067**, **REQ-SL-068**, **REQ-SL-069**, **REQ-SL-070**, **REQ-SL-071**: RETIRED — strategy, verdict, metric, age, and worker rendering. The historical loop-state use of REQ-SL-060 is also retired; its existing active permission-mode requirement below is preserved.
- **REQ-SL-080**, **REQ-SL-081**, **REQ-SL-082**, **REQ-SL-083**: RETIRED — delegated rl statusline integration and verification policy.
- **REQ-SL-096**, **REQ-SL-097**, **REQ-SL-098**: RETIRED — delegated missionctl statusline integration and smoke.

### Provider independence

- **REQ-SL-100**: Rendering never invokes `rl` or `missionctl`, reads their loop artifacts, or adds a replacement loop segment. This holds regardless of executable availability or the presence of `.rl/`, `LOOP.md`, or `.mission/` artifacts. Path/Git, model/context, permissions, activity, native goal fields, and unrelated output retain their existing contracts; Sox attention and the delegate wrapper remain outside this removal.

Verification: `python3 test/renderer-smoke.py zig-out/bin/statusline` exercises
REQ-SL-100's non-invocation contract through recording executables, plus retained
input, Git, model/context, goal, permission, and activity behavior. The CI fixture
step runs this harness; the Zig unit suite remains the parser/formatter oracle.

### Other segments (captured for traceability)

- **REQ-SL-050**: A shell-prompt-style location prefix `{host}/{session}@` renders in front of the path. The short hostname is cyan (so the machine is unmistakable); the `/{session}` and the `@` joiner are gray. The path follows in cyan. The prefix is omitted entirely only when there is neither a host nor a session.
- **REQ-SL-055**: The short hostname comes from the `gethostname(2)` syscall (no subprocess), truncated at the first dot (drops `.local` and DNS domains). On syscall failure the host token is skipped (prefix degrades to `{session}@`).
- **REQ-SL-056**: `{session}` is `ZMX_SESSION` (when non-empty) after `dedupeZmxSession` strips a leading/trailing worktree-leaf occurrence, capped at `max_zmx_display` (overflow truncates with `…`). When the session collapses to empty (it was just the leaf), the prefix is `{host}@` with no `/`. When the host is empty, the session renders without a leading `/`.
- **REQ-SL-051**: Model segment (`{gauge} {emoji}`) is emitted when `input.model.display_name` is present. Claude models render with their Claude glyphs (Mythos display names such as `Mythos 5.2` and ids such as `claude-mythos-5-2` render with 🔱); GPT model names use their Sol or Astra tier to select 🌞 or 🌠 across versions. The tier must immediately follow the numeric GPT version as a whole token, with either a hyphen or a space as the separator. Recognition is case-insensitive and preserves the effort and service-tier badges (REQ-SL-090, REQ-SL-099). The bare `gpt-6.1` alias also renders as 🌞. GPT-5.6 Sol retains ☀️, GPT-5.6 Terra retains 🌍, GPT-5.6 Luna retains 🌙, and GPT-6 Luna renders as 🌕. When `model.id` identifies a known model, it takes precedence over the display name. The `GPT Sol and Astra retain their glyphs across versions` test covers tier matching. Previous-generation Codex IDs retain their established glyphs (`gpt-5.5` 🧠, `gpt-5.4` 🔧, `gpt-5.4-mini` ⚡, `gpt-5.3-codex-spark` ✨); Kimi models (`kimi-code/*` ids, `Kimi K2`, bare version names such as `k3[1m]`) render with 🌑; Grok models (`Grok 4.5`, `Grok Build`, `grok-4`, `grok-build`) render with 🌌; DeepSeek models render with the whale brand mark, and the V4 tiers are distinguishable — the Flash tier (`deepseek-flash` ids, `DeepSeek-*Flash*` display names) renders with 🐬, while Pro (`deepseek-v4-pro`, `DeepSeek V4 Pro`) and untiered legacy ids (`deepseek-chat`, `deepseek-reasoner`) render with 🐳, the tier tokens matched as whole tokens inside the brand branch so a Gemini `Flash` display name is unaffected; GLM models (`glm-4.6`, `glm-4.5-air`, `zai/glm-4.6` producer paths, legacy `ChatGLM` names) render with 🔮; Qwen models (`Qwen3.8` display names, `qwen3.8` / `qwen-3.8-coder` ids) render with 🐉; Gemini 4 Neon (`Gemini 4 Neon`, `Gemini 4 Neon (High)`, `gemini-4-neon`) renders with 💡 and Gemini 4 Carbon (`Gemini 4 Carbon`, `Gemini 4 Carbon (High)`, `gemini-4-carbon`, `gemini-4-carbon-high`) renders with 💎 (each matched on both `gemini` and its whole tier token `neon` or `carbon` so other Gemini names remain unaffected); other Codex/GPT display names render with `⌘`; unknown models render `?`.
- **REQ-SL-052**: Context usage source is chosen by producer shape (REQ-SL-092), because the two producers do not share a reserve model. A **Claude Code** payload uses exact `context_window.current_usage` token counts divided by the auto-compact ceiling (REQ-SL-091); its `used_percentage` divides by the raw model window with none of the reserve removed, so it under-reads the true position (30% where the session is at 82.6%) and is rounded to whole percent besides — ±5000 tokens on a 1M window. A **Codex** payload uses its own `used_percentage` verbatim, which already encodes Codex's reserve. A percentage-only payload is likewise trusted verbatim (the **pi** adapter sends `used_percentage` alone since the payload-carried auto-compact window cut, so the gauge equals pi's own "how full am I" answer). With no usable field, fall back to parsing the transcript's last assistant message (max 100 lines / 512 KiB tail scan). Returns 0% when unavailable.
- **REQ-SL-092**: `context_window.current_usage.total_tokens` is the producer discriminator, and the two shapes are not interchangeable.
  - **Codex** (`total_tokens` present) reports OpenAI-shaped usage: `input_tokens` **includes** `cache_read_input_tokens`, and `cache_creation_input_tokens` is hard-coded `0`. Summing the fields double-counts every cached token (185000 for a 105000-token context). Its `total_tokens` is authoritative and is used as-is. Codex's own percentage withholds `BASELINE_TOKENS` (12000) from **both** the window and the used count — `remaining = (window - 12000 - max(total - 12000, 0)) / (window - 12000)` — a different model on a different denominator from REQ-SL-091, so Claude's auto-compact ceiling is never applied to it. Source: `codex-rs/tui/src/token_usage.rs`, `codex-rs/tui/src/chatwidget/{custom_status_line,status_controls}.rs`.
  - **Claude Code** (`total_tokens` absent) reports Anthropic-shaped usage whose components are disjoint — the client sums the same three itself (`_RS`/`Ahr`, 2.1.220) — so summing is correct and required.
- **REQ-SL-091**: The context gauge's ceiling is the token count at which the client auto-compacts:

  ```
  ceiling = min(model_window, configured_window)
          - min(max_output_tokens, 20000)      // output allowance
          - 13000                              // flat headroom
  ```

  Both reserves are flat token counts, not a share of the window, so a larger window yields a larger *usable* context rather than a larger buffer. Source: Claude Code 2.1.220, `toy` → `uFe` → `uMu` for the interactive path and `gJr` for the reactive/in-process paths; the client's own `/context` corroborates by reporting the two reserves added together as its "Autocompact buffer" line. The configured window resolves from the producer-declared `auto_compact.window` first (payload-driven producers such as pi have no autoCompactWindow concept and must not inherit Claude Code's numbers), then `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, then the generated settings file — a `modelSettings.<model>.autoCompactWindow` entry (what `/autocompact` saves; matched exactly first, then by canonical name across dated, `[1m]`, Bedrock and Vertex spellings) replaces the top-level `autoCompactWindow` — clamped to the model window, with values under 100000 rejected as the client rejects them (payload-declared windows accept any positive value — it is the producer's own arithmetic). `CLAUDE_CODE_MAX_OUTPUT_TOKENS` lowers the output allowance when set below its 20000 cap. When nothing is configured or the value is `"auto"`, a Claude Code payload on a model window of 1M tokens or more uses the client's built-in 400000 default (Claude Code 2.1.334, announced as "Autocompact now defaults to {size} tokens"); a server-served per-model default can differ and is not visible in the payload. Producers that declare `auto_compact` or own their accounting (Antigravity) keep the model window. A ceiling at or below zero reports 0% rather than dividing.
- **REQ-SL-053**: Cost (`${usd}`), duration (`Nh|Nm|<1m`), and lines-changed (`+N/-N` in green/red) render when their source fields are present and non-zero. Rounding rules: `<$1 .2f`, `<$10 .1f`, `≥$10 integer`.
- **REQ-SL-054**: Activity indicator is hook-owned. `UserPromptSubmit` writes `working` with `last_prompt_at` and renders as `💬{MM/DD HH:MM}`. `Stop` writes `idle` with `idle_since` and renders as `💤{MM/DD HH:MM}`. `SessionStart` clears state for that session. Render mode never infers activity from raw statusline payload changes and does not time out `working` state; long autonomous turns remain working until a lifecycle hook changes the state. `updated_at` is diagnostic metadata for state inspection.
- **REQ-SL-059**: Codex goal attention renders only when `input.goal.status == "active"` or `input.goal.active == true`. The segment is `🎯active` when no counters exist, `🎯{tokens_used}` when only `tokens_used` exists, and `🎯{tokens_used}/{token_budget}` when both counters exist. Counts use compact `k`/`M` suffixes. Non-active, absent, or null goal payloads hide the segment.
- **REQ-SL-060**: Permission mode renders when Codex permission fields are present. Codex nested `permissions.mode` is authoritative when present, with compact labels such as `auto`, `ask/work`, `ro`, or `full`; `permissions.label` is used only for unknown explicit modes. During an active Codex turn these root fields describe the immutable active-turn permissions. When `permissions.next_turn` differs, the badge appends the queued mode as `active→next next` (for example, `auto→full next`); equal or absent next-turn snapshots add nothing. Without an explicit nested mode, Codex top-level `approval_policy` plus `sandbox_policy` wins when present; otherwise legacy Codex nested `approval_policy` plus profile/filesystem data is derived. If neither Codex shape exists, the renderer accepts top-level `permission_mode` as an undocumented compatibility fallback for Claude-like producers and hook-shaped payloads. The segment is a shield badge. Read-only/default modes are green, auto/workspace-write/edit modes are yellow, and full-access/bypass modes are red. Missing permission data hides the segment.
- **REQ-SL-090**: Reasoning-effort badge. The effort tier resolves from the structured `effort.level` field first (Claude Code statusline schema; sent as lowercase `low`/`medium`/`high`/`xhigh`/`max`, absent when the model has no effort parameter, live-updated on mid-session `/effort` changes). When the structured field is absent or its label is unknown, the tier resolves from a case-insensitive whole-token scan of `model.display_name` (Codex custom statusline payloads embed the model-with-reasoning label, e.g. `gpt-5.6-sol xhigh`, optionally followed by a service-tier word). Recognized tiers: `minimal`/`low`/`medium`/`high`/`xhigh`/`max`/`ultra`. The badge renders as ` 💭{label}` immediately after the model glyph with compact labels (`min`/`low`/`med`/`high`/`xhigh`/`max`/`ultra`) and compute-burn color grading (minimal/low gray, medium light-gray, high yellow, xhigh orange, max/ultra red). Codex's unset-effort labels (`none`, `default`), unknown labels, and absent data hide the badge (I-7). Resolution adds no subprocesses and no file reads; both sources come from the stdin payload only.
- **REQ-SL-099**: Codex Fast service-tier badge. For a recognized Codex model, the optional structured `service_tier` is authoritative: case-insensitive `fast` or `priority` renders `🚀` directly after the reasoning-effort badge, or directly after the model glyph when effort is absent; `default` and unknown values hide it. When the field is absent, an exact `fast` or `priority` token in `model.display_name` remains the legacy fallback. The two labels represent the same Fast mode; served OpenAI responses normalize either request alias to `priority`. `ultrafast`, substring matches, absent tiers, and non-Codex models hide the badge. Resolution is payload-only and adds no subprocesses or file reads. Source: [OpenAI Responses API `service_tier`](https://developers.openai.com/api/reference/cli/resources/responses/methods/create).
- **REQ-SL-093**: Auto-compact mode marker and producer-declared ceiling. When `input.auto_compact.enabled == true`, the context gauge renders a `(auto)` tag (light gray) directly after the gauge bar — mirroring Claude Code's `39% (auto)` and pi's own footer tag. Absent, `null`, or `false` hide the tag, leaving Claude Code and Codex payloads unchanged. The sibling `input.auto_compact.window` (any positive value, never clamped to the 100000 client floor) feeds the gauge ceiling (REQ-SL-091) ahead of `CLAUDE_CODE_AUTO_COMPACT_WINDOW` and the settings file, so a payload-driven producer never inherits another client's numbers.
- **REQ-SL-101**: Client-reported auto-compact threshold. The statusline payload carries only the model's raw window, so the plugin's mod (`hooks/auto-compact.ts`, Claude Code only) reads the engine's own decision from `$.session.usage({ breakdown: "summary" })` — `breakdown.isAutoCompactEnabled` and `breakdown.autoCompactThreshold`, which fold in env, settings, `/autocompact`, served defaults, experiments, and agent windows — at `session.start` and after each `session.measure`, and sends `{"session_id", "auto_compact": {"enabled", "threshold"}}` to `statusline auto-compact` on stdin only when it differs from the last accepted report (2 s timeout; failures go to the debug log). The subcommand stores `{"enabled","threshold"}` atomically (temp file then rename) at `<state dir>/<session hash>.auto-compact.json`, separate from the activity file so neither writer can drop the other's fields; a malformed report leaves the stored state intact. Render mode reads it for a Claude Code payload (not for a producer-declared `auto_compact` or Antigravity): enabled with a threshold makes the threshold the gauge ceiling outright; disabled makes the ceiling the whole model window, matching the client's switch from a countdown to share of window used; enabled without a threshold, or no file, leaves the REQ-SL-091 resolution in force. A report lags a change by at most one turn, since `session.measure` fires after each main-thread turn.
- **REQ-SL-102**: Footer fit. The statusline payload carries no width, so the plugin's mod (`hooks/footer.ts`, Claude Code only) reads `columns` and `maxRows` from each `ui.render` `StatusLine` draw and sends `{"session_id", "footer": {"columns", "max_rows"}}` to `statusline footer` only when it differs from the last accepted report; a draw with `maxRows` 0 (no row to spare, a transient squeeze) is not reported. The subcommand stores the size like REQ-SL-101 (`<state dir>/<session hash>.footer.json`; both kinds share one typed `SessionReport` reader and writer). `columns` is the row's usable width, Claude Code's indent outside it: a line exactly that wide shows uncut. The line renders at two detail levels — `full` (today's line) and `compact` (path middles crushed even when shallow and capped at three segments, zmx session cut at its first `.` and capped at 8, activity time without its date) — measured in terminal columns (SGR escapes zero, East Asian Wide and VS16 emoji two). Arrangement: no footer report (Codex, pi, Kimi, Antigravity, or Claude Code without the plugin) writes the full single line unchanged; the full line when it fits; else the compact line when it fits or `max_rows` < 2; else the compact location, a newline, and the compact session segments and activity time with no leading space. A compact location wider than the row is still cut by the client. A resize shows at the next statusline refresh, since nothing can re-run the command from the mod. Git facts are read once per render and shared by both levels, so fitting adds no subprocesses.
- **REQ-SL-103**: Client-reported Claude Code permission mode. Claude Code omits `permission_mode` from its `statusLine` stdin payload, so the plugin's mod (`hooks/permission-mode.ts`, Claude Code only) reads `{ plugin: "engine", key: "mode" }` at `session.start` and subscribes to `state.set` on the same literal reference, sending `{"session_id", "permission_mode": {"mode"}}` to `statusline permission-mode` only when it differs from the last accepted report (2 s timeout; failures go to the debug log). The subcommand stores the mode atomically via `SessionReport` (`<state dir>/<session hash>.permission-mode.json`), validating that `mode` is non-empty, at most 32 bytes, and free of ASCII control characters; malformed reports leave prior state intact. Render mode reads it for Claude Code payloads (`auto_compact == null` and not Antigravity) as the fallback behind stdin permission fields, mapping it through the same badge table as `permission_mode` (`bypassPermissions` -> red `bypass`, `auto` -> yellow `auto`, `acceptEdits` -> yellow `edits`, `plan` -> green `plan`, `default` -> green `default`).
- **REQ-SL-104**: Questions waiting. The file `<state dir>/questions-waiting` (REQ-SL-057) holds how many questions wait for the person's answer, as one decimal number from 1 to 9999 with at most one trailing newline. It belongs to the machine, not to a session, so every status line shows the same count. Any program may write it: it replaces the file by rename whenever the number changes, and writes `0` or removes the file when nothing waits. The renderer only reads it, once per render, at most 6 bytes, and knows nothing about who wrote it. `0`, a missing, empty, unreadable or oversized file, a directory in its place, and any other content show nothing, and the line is then byte for byte the line without the count (I-7). Otherwise `❓N waiting` (number and word yellow) leads the line, where no cut at the right edge can reach it, and a gray ` · ` sets it apart from what follows on its row. Fitting a footer (REQ-SL-102) gives the word up last, because a bare number does not say what waits. The first of these that fits is used: `❓N waiting` before the full line; before the compact line; before the location of the wrapped line; on a row of its own, without the ` · `, above the line as REQ-SL-102 fits it to the remaining rows. A row of its own needs `max_rows` 3 or more, or 2 when the compact line fits one row. Only when none fits does `❓N` without the word go through the same steps, and if that does not fit either, it leads the compact line, wrapped when `max_rows` allows. The `~` fallback (REQ-SL-002) and `subagents` rows never carry it. A change shows at each session's next statusline refresh; a session that must follow it while idle needs Claude Code's `statusLine.refreshInterval`.
- **REQ-SL-057**: State location is neutral and overrideable. `STATUSLINE_STATE_DIR=/absolute/dir` wins when set. Otherwise `XDG_STATE_HOME/agent-statusline` is used when `XDG_STATE_HOME` is absolute. Otherwise the fallback is `~/.local/state/agent-statusline`. Missing or unwritable state directories fail open by hiding only the activity indicator.
- **REQ-SL-058**: The bundled `agent-statusline` plugin provides the activity hooks for both Claude Code and Codex CLI. The hook wrapper locates the renderer through `AGENT_STATUSLINE_BIN`, `statusline` on `PATH`, or the repo-local build path.
- **REQ-SL-094**: Kimi Code payloads are translated onto the normalized input before parsing. Kimi's schema is flat and its `model` is a bare string, so it cannot share `StatuslineInput`'s parser (a known field with the wrong type is a parse error even under `ignore_unknown_fields`). Detection is `KIMI_CODE_STATUS_LINE=1` in the environment (set by kimi's `status_line.command` spawner) or the `maxContextTokens` field in the raw JSON. The mapping: `model` → `model.{id,display_name}` (so `K3` renders 🌑 through the existing name match); `cwd` → `workspace.{current_dir,project_dir}`; `sessionId`/`version` → same-named fields; `planMode == true` overrides `permissionMode` into `permission_mode = "plan"` (plan is the more restrictive state, and the two are orthogonal upstream). Context maps to the Codex shape (REQ-SL-092): `contextTokens` → `current_usage.total_tokens`, `maxContextTokens` → `context_window_size`, and `used_percentage` computed as the ratio — kimi's own "how full am I" answer, trusted verbatim per REQ-SL-052 with no Claude reserve re-base. With no token pair, `contextUsage` is the percentage fallback (≤ 1.0 reads as a fraction, larger as an already-percent). A kimi payload that fails to parse degrades to the `~` fallback like any other (REQ-SL-002). Wire-up is `[status_line] command = "<path to statusline>"` in `~/.kimi-code/tui.toml`; kimi replaces its first footer line with the command's first stdout line.
- **REQ-SL-095**: `gitBranch` in a kimi payload is ignored. The renderer already resolves branch and porcelain status from the workspace directory itself, and a producer-carried branch would go stale between renders.

## Acceptance criteria

Provider independence (REQ-SL-100):

- [x] Neither removed provider is invoked with recording executables on PATH and loop artifacts in a real Git workspace, including a nested cwd.
- [x] Debug build, retained unit tests, and ReleaseFast build pass.
- [x] Built-renderer smoke preserves documented producer fixtures, native goals, permissions, context, Git changes, and activity; absent and malformed inputs remain graceful.
- [x] Fresh bounded contract review and task-based renderer exercise find no blocking preservation or removal defect.

Questions waiting (REQ-SL-104):

- [x] Unit tests cover accepted and refused file contents, and the arrangement at each width and row limit where it changes.
- [x] Built-renderer smoke covers the count wide and narrow, and zero, empty, oversized, malformed, directory and missing files leaving the line unchanged; `--baseline` against the previous release shows every fixture unchanged.

Harness-agnostic cutover (this change set — 2026-06-28):

- [x] Runtime contract does not require producer-provided activity timestamps.
- [x] Codex fixture mirrors the actual Codex payload shape with `context_window.used_percentage`.
- [x] Activity time is tracked in neutral hook-owned state for both Claude Code and Codex.
- [x] README, CLAUDE.md, SPEC.md, and source comments no longer present Claude Code as the only producer.

Hook-backed activity cutover (this change set — 2026-06-28):

- [x] Renderer no longer hashes raw statusline payloads to infer event time.
- [x] `activity-hook` supports `SessionStart`, `UserPromptSubmit`, and `Stop`.
- [x] Render mode displays prompt and idle timestamps from explicit activity state.
- [x] Bundled plugin contains Codex and Claude manifests, hook wiring, marketplace metadata, and setup skill.
- [x] `zig build test` passes.

Reasoning-effort badge (this change set — 2026-07-10):

- [x] `StatuslineInput` gains the optional `effort.level` field; unknown sibling fields (e.g. `thinking`) remain ignored.
- [x] `EffortLevel` enum with `fromLabel` (case-insensitive exact token) and `fromDisplayName` (whitespace-token scan) per REQ-SL-090.
- [x] Structured-field-over-display-name precedence covered by `resolveEffort` tests, including unknown-structured-label fall-through.
- [x] Badge renders after the model glyph; hidden for `none`/`default`/unknown/absent effort.
- [x] Tests observed red against stubbed scanners before implementation (5 failing/crashing), then `zig build test` green at 57/57.
- [x] Fixture smoke: `test/codex.json` renders orange `xhigh` from display name, `test/codex-goal.json` renders dim `med`, `test/opus.json` renders yellow `high` from the structured field.

Codex Fast service-tier badge (this change set — 2026-08-30):

- [x] `StatuslineInput.service_tier` consumes Codex's effective tier; the structured value is authoritative so live `/fast` changes do not depend on model-label decoration.
- [x] Exact, case-insensitive `fast` and `priority` display-name tokens normalize to one typed Fast tier for recognized Codex models.
- [x] `🚀` renders after the effort dial, or after the model glyph when effort is absent; default, unknown, `ultrafast`, substring matches, and non-Codex models remain unmarked.
- [x] Tests were observed red for the missing tier resolver and formatter before implementation, then `zig build test` passed.
- [x] `test/codex.json` carries structured `service_tier: "priority"` with an undecorated display name for replay smoke coverage; display-name parsing remains a compatibility fallback.

Auto-compact ceiling correction (this change set — 2026-07-31):

- [x] `auto_compact_arm_fraction` (0.775) and `effectiveContextSize` superseded by `ContextCeiling` and the two flat reserve constants (REQ-SL-091).
- [x] `rebaseProducerPercentage` deleted; `contextUsageFromPayload` owns source selection (REQ-SL-052).
- [x] `ContextWindow` extracted from the anonymous `StatuslineInput` field so source selection is unit-testable.
- [x] `percentageOfCeiling` centralizes the clamp and refuses a non-positive ceiling.
- [x] `CLAUDE_CODE_MAX_OUTPUT_TOKENS` honored via `resolveOutputReserve`; documented in `--help`.
- [x] Test observed red against the pre-fix tree — `actual 310000, not within absolute tolerance 0.001 of expected 367000` — then `zig build test` green at 75/75.
- [x] End-to-end on the payload that motivated the fix (1M model, `autoCompactWindow` 400000, 303100 tokens): released 0.3.2 renders `97.8%` at `38;2;255;11;0`, this build renders `82.6%` at `38;2;255;88;0`, matching the client's own `/context`.

Codex reserve model separated (this change set — 2026-07-31):

- [x] `CurrentUsage` gains `total_tokens`; `totalTokens()` prefers it over summing (REQ-SL-092).
- [x] `contextUsageFromPayload` branches on `isCodexShape()`; Claude's ceiling never reaches a Codex payload.
- [x] `test/codex.json` rebuilt from the fork's `token_usage_payload` — cached read as a subset of `input_tokens`, `cache_creation_input_tokens` 0, a real `total_tokens`, and a `used_percentage` that satisfies Codex's own arithmetic.
- [x] Tests observed red — `actual 30.97345132743363, not within absolute tolerance 0.001 of expected 26` — then `zig build test` green at 77/77.
- [x] End-to-end on `test/codex.json`: 0.3.3 renders 54.6%, this build renders 26.0%, matching what Codex reports for itself.

Payload-driven auto-compact state (this change set — 2026-08-11):

- [x] `StatuslineInput` gains `auto_compact { enabled, window }` (REQ-SL-093). The `(auto)` tag renders after the gauge when `enabled == true`; `null`/`false`/absent leave Claude Code and Codex payloads unchanged.
- [x] The auto-compact window resolves producer-declared first — payload `window` > `CLAUDE_CODE_AUTO_COMPACT_WINDOW` > settings file (REQ-SL-091) — so a pi host with Claude Code installed no longer inherits `~/.claude/settings.json`'s `autoCompactWindow` (400000 on this machine) as its gauge ceiling.
- [x] Tests observed red — `error: no field named 'auto_compact' in struct 'main.StatuslineInput'` — then `zig build test` green at 79/79 (two added tests: auto_compact parse, payload-window ceiling positioning at ~86.5% vs 78.1% raw).
- [x] End-to-end on `test/pi.json` (percentage-only context, `auto_compact.enabled: true`, `window: 495616`): renders `██▌  (auto) 🐳  <1m`; with `enabled: false` the tag disappears and the gauge is unchanged.
- [x] pi adapter (this repo, `pi/agent-statusline.ts`) now sends the percentage alone (gauge equals pi's own `%/contextWindow`, REQ-SL-052) plus `auto_compact` derived from `~/.pi/settings.json` `compaction.enabled` (default true) and pi's own `shouldCompact` window (`contextWindow − 16384`). Verified live in the pi TUI: footer reads `… [main] (auto) 🐳` at startup and adds `💬MM/DD HH:MM` while working.

DeepSeek model glyph (this change set — 2026-08-10):

- [x] `ModelType` gains `deepseek`; `fromName` matches `deepseek` case-insensitively before the Codex/GPT fallbacks (REQ-SL-051). Matches the producer name, not the `Flash` family token, so Gemini Flash display names are unaffected.
- [x] DeepSeek models render 🐳 (whale brand mark), distinct from kimi 🌑 and the Codex/GPT ⌘ fallback.
- [x] Detection tests and emoji test observed red against the pre-change tree — `error: enum 'main.ModelType' has no member named 'deepseek'` (`zig build test` exit 1) — then `zig build test` green with the variant in place.
- [x] pi adapter drives the renderer end-to-end in the pi TUI: `DeepSeek-V4-Flash-0731` shows 🐳 plus 💬/💤 activity and live context gauge.

GLM model glyph (this change set — 2026-08-18):

- [x] `ModelType` gains `glm`; `fromName` matches `glm` case-insensitively before the Codex/GPT fallbacks (REQ-SL-051). The `glm` token is unambiguous — no other producer embeds it — and also covers legacy `ChatGLM` display names and `zai/glm-4.6` producer paths.
- [x] GLM models render 🔮 (Zhipu 智谱 "wisdom spectrum"; prescient wisdom), distinct from kimi 🌑, grok 🌌, deepseek 🐳, and the Codex/GPT ⌘ fallback.
- [x] Detection tests and emoji test observed red against the pre-change tree — `error: enum 'main.ModelType' has no member named 'glm'` (`zig build test` exit 1) — then `zig build test` green with the variant in place.
- [x] Live smoke: piping a `GLM-4.6` / `zai/glm-4.6` payload through the renderer emits 🔮.

Qwen model glyph (this change set — 2026-08-19):

- [x] `ModelType` gains `qwen`; `fromName` matches `qwen` case-insensitively before the Codex/GPT fallbacks (REQ-SL-051). The `qwen` token is unambiguous — no other producer embeds it.
- [x] Qwen models render ❓ (Qwen is 通义千问 Tongyi Qianwen; 千问 literally means "thousand questions"), distinct from kimi 🌑, grok 🌌, deepseek 🐳, glm 🔮, and the Codex/GPT ⌘ fallback.
- [x] Detection tests and emoji test observed red against the pre-change tree — `error: enum 'main.ModelType' has no member named 'qwen'` (`zig build test` exit 1) — then `zig build test` green with the variant in place.
- [x] Live smoke: piping a `Qwen3.8` payload through the renderer emits ❓.
- [x] The `ModelType` architecture line backfilled with the `deepseek`, `glm`, and `qwen` variants and glyphs (it had drifted since the 2026-08-10 DeepSeek entry).

Qwen glyph swap: ❓ → 🐉 (this change set — 2026-08-20):

- [x] The ❓ shipped in 0.3.11 collided with the set's `?` `.unknown` glyph — in the live statusline it read as an unknown-model/identity bug. 🐉 (dragon, Alibaba/Chinese heritage) has no collision and encodes provenance, matching the kimi 🌑 / grok 🌌 / deepseek 🐳 / glm 🔮 pattern.
- [x] Emoji test observed red against the pre-change tree (expected 🐉, actual ❓) — then `zig build test` green after the swap.
- [x] Live smoke: piping a `Qwen3.8` payload through the renderer emits 🐉.

DeepSeek Flash/Pro glyph split (this change set — 2026-09-16):

- [x] `ModelType` gains `deepseek_flash` and `deepseek_pro`; `fromName` resolves the tier with a case-insensitive whole-token match only after the `deepseek` brand token matches (REQ-SL-051). Untiered legacy ids (`deepseek-chat`, `deepseek-reasoner`) stay `deepseek` and keep the 🐳 brand mark.
- [x] Flash renders 🐬 (the fast, light swimmer; a leaping silhouette that reads apart from the whale at one cell); Pro renders 🐳. Both pi ids (`deepseek-flash`, `deepseek-v4-pro`) and the `DeepSeek V4.1 Flash` / `DeepSeek V4 Pro` display names resolve to their tier.
- [x] Detection tests and emoji test observed red against the pre-change tree — `error: enum 'main.ModelType' has no member named 'deepseek_pro'` (`zig build test` exit 1) — then `zig build test` green. The `gemini-2.5-flash` case asserts the negative space: a non-DeepSeek Flash name stays `unknown`.
- [x] Fixture smoke adds `test/deepseek-pro.json` (🐳) and flips `test/pi.json` (`DeepSeek-V4-Flash-0731`) to 🐬; both pass in `test/renderer-smoke.py`.

Gemini 4 Carbon model glyph, Neon glyph swap: 💎 → 💡, and Antigravity CLI producer support (this change set — 2026-11-21):

- [x] `ModelType` gains `gemini_carbon`; `fromName` matches `gemini` plus whole token `carbon` case-insensitively before the Codex/GPT fallbacks (REQ-SL-051), covering display names (`Gemini 4 Carbon`, `Gemini 4 Carbon (High)`) and ids (`gemini-4-carbon`, `gemini-4-carbon-high`, `google/gemini-4-carbon`) while keeping `gemini-2.5-flash`, `Gemini 7 Sol`, and other Gemini names as `unknown`.
- [x] Gemini 4 Neon moves from 💎 to 💡 (gas-discharge lamp / neon sign glow) so Gemini 4 Carbon can take 💎 (diamond, pure crystalline carbon) without periodic-table identity confusion on the live statusline.
- [x] Antigravity CLI (`product: "antigravity"`) payloads trust `context_window.used_percentage` verbatim without inheriting `~/.claude/settings.json` or Claude Code's 33k reserve, resolve `model.effort` on the effort dial, render `cycle_mode` (`accept-edits`, `auto`, `plan`) on the permission shield, format `cost.total_usd`, and accept camelCase hook payloads (`conversationId`, `hookEventName`, `PreInvocation` preserving `last_prompt_at` across multi-step turns) via `.antigravity-plugin/plugin.json` + root `hooks.json`.
- [x] Detection, emoji, Antigravity payload/hook, and subagent rendering tests pass in `zig build test`.
- [x] Fixture smoke updates `test/gemini-neon.json` to 💡 (14.3%) and adds `test/gemini-carbon.json` (💎, 🟡, 🛡auto, $0.42, 18.6%) in `test/renderer-smoke.py`.

Gemini 4 Neon model glyph (this change set — 2026-11-21):

- [x] `ModelType` gains `gemini_neon`; `fromName` matches `gemini` plus whole token `neon` case-insensitively before the Codex/GPT fallbacks (REQ-SL-051), covering display names (`Gemini 4 Neon`, `Gemini 4 Neon (High)`) and ids (`gemini-4-neon`, `google/gemini-4-neon`) while keeping `gemini-2.5-flash` and `Gemini 7 Sol` as `unknown`.
- [x] Gemini 4 Neon renders 💎 (electric cyan gem — gem-bright Gemini name paired with Neon luminescence), distinct from every glyph in the set.
- [x] Detection and emoji tests pass in `zig build test`.
- [x] Fixture smoke adds `test/gemini-neon.json` (💎, 14.3%) to `test/renderer-smoke.py`.

Mythos model glyph (this change set — 2026-11-18):

- [x] `ModelType` gains `mythos`; `fromName` matches `Mythos` case-insensitively beside the other Claude families (REQ-SL-051), covering display names (`Mythos 5.2`) and ids (`claude-mythos-5-2`). Before this, Mythos fell through to `unknown` and rendered `?`.
- [x] Mythos renders 🔱 (Poseidon's trident, for the body of myth the name means), distinct from every glyph in the set.
- [x] Detection tests and emoji test observed red against the pre-change tree — `error: enum 'main.ModelType' has no member named 'mythos'` (`zig build test` exit 1) — then `zig build test` green with the variant in place.
- [x] Fixture smoke adds `test/mythos.json` (🔱) to `test/renderer-smoke.py`.

Agent-row mod (this change set — 2026-11-16):

- [x] Claude Code 2.1.326 warns that `subagentStatusLine` "is deprecated in favor of mods and will stop working in a future release". `hooks/agent-row.ts` draws the same rows through a `ui.render` `AgentRow` hook (REQ-SL-004C); `src/main.zig` is unchanged.
- [x] Activity hooks moved to `hooks/activity-hooks.json`, named by both manifests: Codex's `HooksFile` is `deny_unknown_fields`, so `modules` cannot share a file with them. Codex coverage is its own loader tests at the installed fork commit (`load_plugin_hooks_supports_manifest_hook_path`, `load_plugin_hooks_manifest_paths_replace_default_hooks_file`); a live Codex session on the released plugin is not yet observed.
- [x] `claude plugin validate` lists the module plus all three activity hooks; `tsc -p plugins/agent-statusline` green against the engine-laid types.
- [x] Live in Claude Code 2.1.326 with `--setting-sources project --plugin-dir plugins/agent-statusline` (no `subagentStatusLine` in effect): a haiku session's general-purpose subagent row rendered `🍃 general-purpose · <description>`; with `STATUSLINE_HOOK_DEBUG_LOG` set, SessionStart, UserPromptSubmit and Stop each ran `statusline activity-hook` with rc=0.

Subagent panel rows (this change set — 2026-11-11):

- [x] `subagents` subcommand renders `subagentStatusLine` rows (REQ-SL-004B), reusing `ModelType`, `EffortLevel`, `ContextUsage.formatGauge`, and `ContextCeiling`; no second model table.
- [x] Unit tests cover resolved models with gauge and effort, the pending marker, an unknown model id, numeric effort, unaddressable and mistyped tasks, empty and absent `tasks`, malformed payloads writing nothing, and control-byte sanitizing; `zig build test` green at 94/94.
- [x] Built-binary smoke: five-task payload yields five valid JSON lines; empty `tasks`, truncated JSON, non-JSON, empty stdin, and a non-array `tasks` yield no output and exit 0.
- [x] Live in Claude Code 2.1.322 with `--settings '{"subagentStatusLine":…}'`: a haiku session's sonnet and haiku subagents rendered `📜` and `🍃` rows in the agent panel; captured payloads matched the documented task fields. The pending (`model` absent) state was not observed live; the model had resolved by the first tick.

Kimi Code producer (this change set — 2026-08-13):

- [x] `KimiStatuslineInput` + `inputFromKimi` translate kimi's flat `status_line.command` payload onto the normalized input (REQ-SL-094); `gitBranch` is deliberately dropped (REQ-SL-095).
- [x] Detection by `KIMI_CODE_STATUS_LINE=1` env or the `maxContextTokens` payload tell (`isKimiPayload`); kimi's string `model` no longer risks a `StatuslineInput` parse error.
- [x] Unit tests cover the token-pair mapping (Codex shape, 25% verbatim), `planMode` over `permissionMode`, the `contextUsage` fraction fallback, and both detection paths; `zig build test` green at 83/83.
- [x] Fixture smoke: `test/kimi.json` renders the 🌑 glyph, `🛡auto` badge, and a 25% gauge; a live-shaped payload against a real repo renders path + `[main]` + gauge.
- [x] Verified live in the kimi 0.36.0 TUI (`[status_line] command` in `~/.kimi-code/tui.toml`): first footer line is the renderer's output.

## Risk tags

- **LOW — local state only.** No schema migration, no auth, no infra. Blast radius is the statusline renderer and its neutral per-session state directory.
- **LOW — reversible.** Dead code removal is recoverable via git.
- **HIGH — approved public contract removal.** REQ-SL-100 retires the rl and missionctl segments. A bounded fresh specialist checks completeness and unrelated-contract preservation after objective verification.

## Open items

- ~~Whether the REQ-SL-091 reserve applies to Codex is unverified.~~ **Settled 2026-07-31 from the Codex fork's source** (`rust-v0.144.4-fork.20260715.g36d685baf`): it does not. Codex owns a `BASELINE_TOKENS` model and ships an authoritative `total_tokens`; see REQ-SL-092. `test/codex.json` was rebuilt from `token_usage_payload` rather than guessed, and is now internally consistent.

## Decisions

- **Ratified 2026-09-09:** The operator approves outright removal of the rl and missionctl renderer integrations and their contracts, without toggles, stubs, or overlays. The rollout driver installs the renderer change before installing provider binaries that remove their statusline commands; this branch prepares local code and evidence only.
