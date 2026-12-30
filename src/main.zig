// Credit: https://gist.github.com/steipete/8396e512171d31e934f0013e5651691e
// Compile with: zig build-exe statusline.zig -O ReleaseFast -fsingle-threaded
// For maximum performance, use ReleaseFast and single-threaded mode
// Alternative: -O ReleaseSmall for smaller binary size

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const c = @cImport({
    @cInclude("time.h");
});

fn asciiContainsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;

    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// ANSI color codes as a namespace
const colors = struct {
    const cyan = "\x1b[36m";
    const green = "\x1b[32m";
    const gray = "\x1b[90m";
    const red = "\x1b[31m";
    const orange = "\x1b[38;5;208m";
    const yellow = "\x1b[33m";
    const light_gray = "\x1b[38;5;245m";
    const reset = "\x1b[0m";
    // Background colors for gauge
    const bg_dark_gray = "\x1b[48;2;60;60;60m"; // Dark gray background for gauge empty space
    const bg_reset = "\x1b[49m"; // Reset background only
};

/// Current context usage token counts.
/// Provides accurate per-message token counts for context window calculation.
const CurrentUsage = struct {
    input_tokens: ?i64 = null,
    output_tokens: ?i64 = null,
    cache_creation_input_tokens: ?i64 = null,
    cache_read_input_tokens: ?i64 = null,
    /// Codex ships an authoritative context total; Claude Code ships none.
    /// Its presence is what tells the two shapes apart (REQ-SL-092).
    total_tokens: ?i64 = null,

    /// Tokens currently occupying the context window.
    ///
    /// Codex's total is authoritative and must not be recomputed: its
    /// `input_tokens` follows OpenAI semantics and already contains
    /// `cache_read_input_tokens`, so summing the fields counts every cached
    /// token twice.
    ///
    /// Claude Code ships no total and its components are disjoint — the client
    /// sums the same three itself — so summing is correct there.
    fn totalTokens(self: CurrentUsage) i64 {
        if (self.total_tokens) |total| return @max(0, total);
        return (self.input_tokens orelse 0) +
            (self.output_tokens orelse 0) +
            (self.cache_creation_input_tokens orelse 0) +
            (self.cache_read_input_tokens orelse 0);
    }

    /// Whether this payload came from Codex, which owns its own reserve model.
    fn isCodexShape(self: CurrentUsage) bool {
        return self.total_tokens != null;
    }
};

/// Snapshot emitted by Codex custom statusline payloads when a thread goal exists.
const CodexGoal = struct {
    objective: ?[]const u8 = null,
    status: ?[]const u8 = null,
    active: ?bool = null,
    token_budget: ?i64 = null,
    tokens_used: ?i64 = null,
    time_used_seconds: ?i64 = null,

    fn isActive(self: CodexGoal) bool {
        if (self.status) |status| {
            if (std.ascii.eqlIgnoreCase(status, "active")) return true;
        }
        return self.active orelse false;
    }
};

/// Permission snapshot emitted by Codex custom statusline payloads.
const NextTurnPermissionsInput = struct {
    mode: ?[]const u8 = null,
    label: ?[]const u8 = null,
    approval_policy: ?[]const u8 = null,
    approvals_reviewer: ?[]const u8 = null,
    active_profile_id: ?[]const u8 = null,
    active_profile_extends: ?[]const u8 = null,
    file_system: ?[]const u8 = null,
    network: ?[]const u8 = null,
    enforcement: ?[]const u8 = null,
    yolo: ?bool = null,
};

const PermissionsInput = struct {
    mode: ?[]const u8 = null,
    label: ?[]const u8 = null,
    approval_policy: ?[]const u8 = null,
    approvals_reviewer: ?[]const u8 = null,
    active_profile_id: ?[]const u8 = null,
    active_profile_extends: ?[]const u8 = null,
    file_system: ?[]const u8 = null,
    network: ?[]const u8 = null,
    enforcement: ?[]const u8 = null,
    yolo: ?bool = null,
    next_turn: ?NextTurnPermissionsInput = null,
};

/// Context accounting as a producer reports it. `context_window_size` is the
/// model's own window with no auto-compact reserve removed, so it is a raw
/// capacity, never the gauge's ceiling. Claude Code sends `used_percentage` and
/// `current_usage` together; Codex and pi send the percentage alone.
const ContextWindow = struct {
    total_input_tokens: ?i64 = null,
    total_output_tokens: ?i64 = null,
    context_window_size: ?i64 = null,
    used_percentage: ?f64 = null,
    /// Nested inside context_window, provides per-message token counts.
    current_usage: ?CurrentUsage = null,
};

/// Input structure from supported agent statusline producers.
const StatuslineInput = struct {
    workspace: ?struct {
        current_dir: ?[]const u8 = null,
        project_dir: ?[]const u8 = null,
    } = null,
    model: ?struct {
        id: ?[]const u8 = null,
        display_name: ?[]const u8 = null,
        // Antigravity CLI embeds the active reasoning tier inside `model`.
        effort: ?[]const u8 = null,
    } = null,
    // Claude Code statusline schema: absent when the model has no effort
    // parameter; reflects live mid-session /effort changes.
    effort: ?struct {
        level: ?[]const u8 = null,
    } = null,
    // Producer application identifier (e.g. `"antigravity"` from Antigravity CLI).
    product: ?[]const u8 = null,
    // Codex's effective service tier. When present this is authoritative over
    // the legacy model-display-name token because it reflects live /fast
    // changes without requiring the model label to encode the tier.
    service_tier: ?[]const u8 = null,
    // Producer-declared auto-compact state, so a payload-driven producer like
    // pi can show its own compaction mode and gauge ceiling without inheriting
    // Claude Code's config. Claude Code does not send this and resolves its
    // ceiling from env/settings instead.
    auto_compact: ?struct {
        enabled: ?bool = null,
        window: ?i64 = null,
    } = null,
    session_id: ?[]const u8 = null,
    transcript_path: ?[]const u8 = null,
    version: ?[]const u8 = null,
    context_window: ?ContextWindow = null,
    cost: ?struct {
        total_cost_usd: ?f64 = null,
        // Antigravity CLI reports estimated session spend under `total_usd`.
        total_usd: ?f64 = null,
        total_duration_ms: ?i64 = null,
        total_api_duration_ms: ?i64 = null,
        total_lines_added: ?i64 = null,
        total_lines_removed: ?i64 = null,
    } = null,
    goal: ?CodexGoal = null,
    // Claude Code does not currently document permission_mode in statusLine
    // stdin. Keep this as a compatibility fallback because Claude hook payloads
    // have carried it, and rendering it matches the Codex permission badge.
    permission_mode: ?[]const u8 = null,
    // Antigravity CLI Shift+Tab execution mode (`accept-edits`, `auto`, `plan`;
    // omitted in `default` mode).
    cycle_mode: ?[]const u8 = null,
    approval_policy: ?[]const u8 = null,
    sandbox_policy: ?json.Value = null,
    permissions: ?PermissionsInput = null,

    fn isAntigravity(self: StatuslineInput) bool {
        const prod = self.product orelse return false;
        return std.ascii.eqlIgnoreCase(prod, "antigravity");
    }
};

/// Kimi Code statusline payload, as spawned by `status_line.command` in
/// `~/.kimi-code/tui.toml`. Kimi's schema is flat and uses different names
/// (`model` is a bare string, not an object), so it cannot share
/// `StatuslineInput`'s parser: a known optional field with the wrong type is
/// a parse error even under `ignore_unknown_fields`.
const KimiStatuslineInput = struct {
    model: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    gitBranch: ?[]const u8 = null,
    permissionMode: ?[]const u8 = null,
    planMode: ?bool = null,
    /// Fraction of the window in use (0..1); redundant with the token pair.
    contextUsage: ?f64 = null,
    contextTokens: ?i64 = null,
    maxContextTokens: ?i64 = null,
    sessionId: ?[]const u8 = null,
    version: ?[]const u8 = null,
};

/// Kimi marks its statusline child with KIMI_CODE_STATUS_LINE=1; the
/// `maxContextTokens` field is the payload-side tell when the env is absent
/// (replay fixtures, captures, other producers forwarding a kimi snapshot).
fn isKimiPayload(environ_map: *const std.process.Environ.Map, input_json: []const u8) bool {
    if (envFlag(environ_map.get("KIMI_CODE_STATUS_LINE"))) return true;
    return std.mem.indexOf(u8, input_json, "\"maxContextTokens\"") != null;
}

/// Translate a kimi snapshot onto the normalized input. Context maps to the
/// Codex shape (authoritative total + producer percentage) so the gauge
/// trusts kimi's own "how full am I" answer verbatim per REQ-SL-052, with no
/// Claude reserve re-basing. `planMode` wins over `permissionMode` because the
/// two are orthogonal upstream and plan is the more restrictive state.
fn inputFromKimi(kimi: KimiStatuslineInput) StatuslineInput {
    var input = StatuslineInput{};
    if (kimi.cwd) |cwd| {
        input.workspace = .{ .current_dir = cwd, .project_dir = cwd };
    }
    if (kimi.model) |model| {
        input.model = .{ .id = model, .display_name = model };
    }
    input.session_id = kimi.sessionId;
    input.version = kimi.version;
    input.permission_mode = if (kimi.planMode orelse false) "plan" else kimi.permissionMode;

    if (kimi.contextTokens) |used| {
        if (kimi.maxContextTokens) |window| {
            if (window > 0 and used >= 0) {
                const pct = @as(f64, @floatFromInt(used)) * 100.0 / @as(f64, @floatFromInt(window));
                input.context_window = .{
                    .context_window_size = window,
                    .used_percentage = pct,
                    .current_usage = .{ .total_tokens = used },
                };
            }
        }
    }
    if (input.context_window == null) {
        if (kimi.contextUsage) |usage| {
            if (usage >= 0.0) {
                // 0..1 is a fraction; anything larger is already a percent.
                const pct = if (usage <= 1.0) usage * 100.0 else usage;
                input.context_window = .{ .used_percentage = pct };
            }
        }
    }
    return input;
}

/// Model type detection
const ModelType = enum {
    opus,
    sonnet,
    haiku,
    fable,
    mythos,
    gpt_astra,
    gpt_sol,
    gpt6_luna,
    gpt56_sol,
    gpt56_terra,
    gpt56_luna,
    gpt55,
    gpt54,
    gpt54_mini,
    gpt53_codex_spark,
    codex,
    kimi,
    // xAI Grok family (Grok Build / Claude Code / Codex display names and ids).
    grok,
    // DeepSeek V4 family. Untiered ids (`deepseek-chat`, `deepseek-reasoner`)
    // keep the brand mark; the Flash tier renders its own glyph so the two
    // V4 tiers are distinguishable in the rendered line.
    deepseek,
    deepseek_flash,
    deepseek_pro,
    // Zhipu/Z.ai GLM family (GLM-4.6 display names, glm-4.5 ids,
    // zai/glm-4.6 producer paths, ChatGLM legacy names).
    glm,
    // Alibaba Qwen family (Qwen 3.8 display names and ids).
    qwen,
    // Google Gemini 4 Neon and Carbon (display names and ids).
    gemini_neon,
    gemini_carbon,
    unknown,

    /// Case-insensitive whole-token match. Model ids hyphenate tier tokens
    /// ("deepseek-v4-pro") while display names space them ("DeepSeek V4
    /// Pro"), so the alphanumeric run is the boundary that matters.
    fn hasToken(name: []const u8, token: []const u8) bool {
        var tokens = std.mem.tokenizeAny(u8, name, " -_./:");
        while (tokens.next()) |candidate| {
            if (std.ascii.eqlIgnoreCase(candidate, token)) return true;
        }
        return false;
    }

    fn fromGptTier(name: []const u8) ?ModelType {
        const prefix = "gpt-";
        var words = std.mem.tokenizeAny(u8, name, " \t/:");
        while (words.next()) |word| {
            if (!std.ascii.startsWithIgnoreCase(word, prefix)) continue;

            var id = std.mem.splitScalar(u8, word[prefix.len..], '-');
            const version = id.first();
            if (version.len == 0 or !std.ascii.isDigit(version[0]) or
                std.mem.findNone(u8, version, "0123456789.") != null) return null;

            const tier = id.next() orelse words.next() orelse "";
            if (std.ascii.eqlIgnoreCase(tier, "sol")) {
                return if (std.mem.eql(u8, version, "5.6")) .gpt56_sol else .gpt_sol;
            }
            if (std.ascii.eqlIgnoreCase(tier, "astra")) return .gpt_astra;
            // Codex also reports GPT-6.1 Sol as the bare version.
            if (std.mem.eql(u8, version, "6.1")) return .gpt_sol;
            return null;
        }
        return null;
    }

    fn fromName(name: []const u8) ModelType {
        if (asciiContainsIgnoreCase(name, "Opus")) return .opus;
        if (asciiContainsIgnoreCase(name, "Sonnet")) return .sonnet;
        if (asciiContainsIgnoreCase(name, "Haiku")) return .haiku;
        if (asciiContainsIgnoreCase(name, "Fable")) return .fable;
        if (asciiContainsIgnoreCase(name, "Mythos")) return .mythos;
        if (fromGptTier(name)) |model| return model;
        if (asciiContainsIgnoreCase(name, "gpt-6-luna") or
            asciiContainsIgnoreCase(name, "gpt-6 luna")) return .gpt6_luna;
        if (asciiContainsIgnoreCase(name, "gpt-5.6-terra") or
            asciiContainsIgnoreCase(name, "gpt-5.6 terra")) return .gpt56_terra;
        if (asciiContainsIgnoreCase(name, "gpt-5.6-luna") or
            asciiContainsIgnoreCase(name, "gpt-5.6 luna")) return .gpt56_luna;
        if (asciiContainsIgnoreCase(name, "gpt-5.3-codex-spark")) return .gpt53_codex_spark;
        if (asciiContainsIgnoreCase(name, "gpt-5.4-mini")) return .gpt54_mini;
        if (asciiContainsIgnoreCase(name, "gpt-5.5")) return .gpt55;
        if (asciiContainsIgnoreCase(name, "gpt-5.4")) return .gpt54;
        // Kimi Code reports ids like "kimi-code/k3"; Claude Code on a Kimi
        // backend reports bare version names like "k3[1m]" with no "kimi"
        // substring. kN tokens are short, but display names are producer-
        // controlled and no Claude/GPT name contains one. Must precede the
        // Codex/GPT fallbacks below.
        if (asciiContainsIgnoreCase(name, "kimi")) return .kimi;
        if (asciiContainsIgnoreCase(name, "k3")) return .kimi;
        if (asciiContainsIgnoreCase(name, "k2")) return .kimi;
        // Grok Build sends display names like "Grok 4.5" / "Grok Build" and
        // ids like "grok-4", "grok-build". Must precede Codex/GPT fallbacks.
        if (asciiContainsIgnoreCase(name, "Grok")) return .grok;
        // DeepSeek reports ids like "deepseek-v4-pro" / "deepseek-flash"
        // (pi) and "DeepSeek-V4-Flash-0731" / "deepseek-chat" /
        // "deepseek-reasoner" (direct API). The brand token is unambiguous:
        // no other producer embeds it. Resolve the tier only inside this
        // branch, so a Gemini "Flash" display name never lands here.
        if (asciiContainsIgnoreCase(name, "deepseek")) {
            if (hasToken(name, "flash")) return .deepseek_flash;
            if (hasToken(name, "pro")) return .deepseek_pro;
            return .deepseek;
        }
        // Zhipu/Z.ai GLM reports ids like "glm-4.6", "glm-4.5-air" and
        // producer paths like "zai/glm-4.6"; legacy display names say
        // "ChatGLM". The "glm" token is unambiguous: no other producer
        // embeds it. Must precede the Codex/GPT fallbacks below.
        if (asciiContainsIgnoreCase(name, "glm")) return .glm;
        // Alibaba Qwen reports display names like "Qwen3.8" and ids like
        // "qwen3.8" / "qwen-3.8-coder". The "qwen" token is unambiguous:
        // no other producer embeds it. Must precede the Codex/GPT
        // fallbacks below.
        if (asciiContainsIgnoreCase(name, "qwen")) return .qwen;
        // Google Gemini 4 Neon and Carbon report display names like
        // "Gemini 4 Neon" / "Gemini 4 Carbon (High)" and ids like
        // "gemini-4-neon" / "gemini-4-carbon-high". Match both brand and
        // whole tier token so other Gemini names stay unknown.
        if (asciiContainsIgnoreCase(name, "gemini")) {
            if (hasToken(name, "neon")) return .gemini_neon;
            if (hasToken(name, "carbon")) return .gemini_carbon;
        }
        if (asciiContainsIgnoreCase(name, "Codex")) return .codex;
        if (asciiContainsIgnoreCase(name, "GPT")) return .codex;
        return .unknown;
    }

    /// Prefer pi's stable model id when it identifies a known model. Its
    /// human-readable name uses spaces (for example, "GPT-5.6 Luna"), while
    /// the id retains the canonical hyphenated form.
    fn fromIdentity(id: ?[]const u8, display_name: []const u8) ModelType {
        if (id) |model_id| {
            const identified = fromName(model_id);
            if (identified != .unknown) return identified;
        }
        return fromName(display_name);
    }

    fn isCodex(self: ModelType) bool {
        return switch (self) {
            .gpt_astra,
            .gpt_sol,
            .gpt6_luna,
            .gpt56_sol,
            .gpt56_terra,
            .gpt56_luna,
            .gpt55,
            .gpt54,
            .gpt54_mini,
            .gpt53_codex_spark,
            .codex,
            => true,
            .opus,
            .sonnet,
            .haiku,
            .fable,
            .mythos,
            .kimi,
            .grok,
            .deepseek,
            .deepseek_flash,
            .deepseek_pro,
            .glm,
            .qwen,
            .gemini_neon,
            .gemini_carbon,
            .unknown,
            => false,
        };
    }

    /// Emoji representation based on literal meaning
    /// Opus = grand musical work (theater), Sonnet = poem (scroll), Haiku = nature poem (leaf),
    /// Fable = animal moral tale (fox, Aesop's storyteller),
    /// Mythos = the body of myth (Poseidon's trident),
    /// Grok = cosmic truth-seeking (milky way; xAI space brand, distinct from luna/kimi moons)
    fn emoji(self: ModelType) []const u8 {
        return switch (self) {
            .opus => "🎭",
            .sonnet => "📜",
            .haiku => "🍃",
            .fable => "🦊",
            .mythos => "🔱",
            // Astra chose a shooting star for its celestial name.
            .gpt_astra => "🌠",
            .gpt_sol => "🌞",
            .gpt6_luna => "🌕",
            .gpt56_sol => "☀️",
            .gpt56_terra => "🌍",
            .gpt56_luna => "🌙",
            .gpt55 => "🧠",
            .gpt54 => "🔧",
            .gpt54_mini => "⚡",
            .gpt53_codex_spark => "✨",
            .codex => "⌘",
            // New moon: Moonshot AI (月之暗面, "dark side of the moon");
            // distinct from luna's full 🌙.
            .kimi => "🌑",
            // Milky Way: cosmic, xAI-aligned, not colliding with 🌙/🌑.
            .grok => "🌌",
            // Spouting whale: DeepSeek's whale brand mark; the name evokes
            // deep-sea discovery. The Pro tier and untiered legacy ids keep
            // the brand mark.
            .deepseek, .deepseek_pro => "🐳",
            // Dolphin: the Flash tier is the fast, light swimmer; a leaping
            // silhouette that reads apart from the whale at one cell.
            .deepseek_flash => "🐬",
            // Crystal ball: Zhipu (智谱) means "wisdom spectrum"; prescient
            // wisdom, distinct from every other glyph in the set.
            .glm => "🔮",
            // Dragon: Alibaba's Qwen (通义千问 Tongyi Qianwen) carries the
            // Chinese heritage glyph. The literal 千问 "thousand questions"
            // reading (❓) collided with the set's `?` unknown glyph and
            // read as an identity bug, so it was retired in 0.3.12.
            .qwen => "🐉",
            // Electric light bulb: gas-discharge lamp / neon sign glow for
            // Gemini 4 Neon, distinct from every other glyph in the set.
            .gemini_neon => "💡",
            // Gem stone (diamond): crystalline carbon allotrope for Gemini 4
            // Carbon — pairs Carbon's iconic crystal form with Gemini's
            // gem-bright name.
            .gemini_carbon => "💎",
            .unknown => "?",
        };
    }
};

/// Reasoning effort tiers shared across producers. Claude Code sends a
/// structured `effort.level`; Codex embeds the same lowercase token in
/// `model.display_name` ("gpt-5.6-sol xhigh"). "none"/"default" mean effort
/// is unset upstream, so they hide the badge instead of rendering noise.
const EffortLevel = enum {
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,
    ultra,

    /// Case-insensitive exact match against a single label token.
    fn fromLabel(text: []const u8) ?EffortLevel {
        inline for (@typeInfo(EffortLevel).@"enum".fields) |field| {
            if (std.ascii.eqlIgnoreCase(text, field.name)) {
                return @field(EffortLevel, field.name);
            }
        }
        return null;
    }

    /// Scan whitespace-separated display-name tokens for an effort label.
    /// Codex model-with-reasoning names are "{model} {effort}[ {tier}]", so
    /// the effort token is not necessarily last; hyphenated model parts
    /// ("gpt-5.6-luna") never match because only whole tokens are compared.
    fn fromDisplayName(name: []const u8) ?EffortLevel {
        var tokens = std.mem.tokenizeScalar(u8, name, ' ');
        while (tokens.next()) |token| {
            if (fromLabel(token)) |level| return level;
        }
        return null;
    }

    /// Emoji dot dial graded by compute burn: dim at the bottom, hot at the
    /// top, purple past the redline. Emoji rather than a text glyph because
    /// the badge sits directly after the emoji model glyph: two emoji share
    /// the same vertical box and align, while partial-height blocks anchor
    /// to the cell floor and read as floating next to baseline-bound
    /// neighbors, and left-fill blocks read as a stray context-gauge cell.
    /// The dot carries its own color, so no ANSI grading is applied; it
    /// renders two columns wide. All codepoints are default emoji
    /// presentation (no VS16), so width is stable across terminals.
    fn meter(self: EffortLevel) []const u8 {
        return switch (self) {
            .minimal => "⚫",
            .low => "⚪",
            .medium => "🔵",
            .high => "🟡",
            .xhigh => "🟠",
            .max => "🔴",
            .ultra => "🟣",
        };
    }
};

/// Structured `effort.level` (Claude Code) is authoritative when it parses,
/// followed by `model.effort` (Antigravity CLI), then the display-name scan
/// (Codex). Unknown labels fall through so the badge hides rather than guessing
/// a tier color.
fn resolveEffort(input: StatuslineInput) ?EffortLevel {
    if (input.effort) |effort| {
        if (effort.level) |level| {
            if (EffortLevel.fromLabel(level)) |resolved| return resolved;
        }
    }
    if (input.model) |model| {
        if (model.effort) |level| {
            if (EffortLevel.fromLabel(level)) |resolved| return resolved;
        }
        if (model.display_name) |name| {
            if (EffortLevel.fromDisplayName(name)) |resolved| return resolved;
        }
    }
    return null;
}

fn formatEffort(writer: anytype, input: StatuslineInput) !bool {
    const level = resolveEffort(input) orelse return false;
    try writer.writeAll(level.meter());
    return true;
}

/// User-facing Codex service tiers. Codex accepts both "fast" and "priority"
/// for Fast mode, while served responses normalize the tier to "priority";
/// both labels therefore map to one state.
const ServiceTier = enum {
    fast,

    fn fromLabel(label: []const u8) ?ServiceTier {
        if (std.ascii.eqlIgnoreCase(label, "fast") or
            std.ascii.eqlIgnoreCase(label, "priority"))
        {
            return .fast;
        }
        return null;
    }

    fn fromDisplayName(name: []const u8) ?ServiceTier {
        var tokens = std.mem.tokenizeScalar(u8, name, ' ');
        while (tokens.next()) |token| {
            if (ServiceTier.fromLabel(token)) |tier| return tier;
        }
        return null;
    }

    fn badge(self: ServiceTier) []const u8 {
        return switch (self) {
            .fast => "🚀",
        };
    }
};

fn resolveServiceTier(input: StatuslineInput) ?ServiceTier {
    const model = input.model orelse return null;
    const name = model.display_name orelse return null;
    if (!ModelType.fromName(name).isCodex()) return null;
    if (input.service_tier) |label| return ServiceTier.fromLabel(label);
    return ServiceTier.fromDisplayName(name);
}

fn formatServiceTier(writer: anytype, input: StatuslineInput) !bool {
    const tier = resolveServiceTier(input) orelse return false;
    try writer.writeAll(tier.badge());
    return true;
}

/// Configuration for gauge display
const GaugeConfig = struct {
    width: u8 = 5, // 5 characters for better granularity
    empty_char: []const u8 = "░",
};

/// Default gauge configuration
const default_gauge_config = GaugeConfig{};

/// Eighth block characters for sub-character precision (8 levels per char)
/// Index 0 = empty, 1-7 = partial, 8 = full
const eighth_blocks = [_][]const u8{
    "░", // 0/8 - empty (use config empty_char in practice)
    "▏", // 1/8
    "▎", // 2/8
    "▍", // 3/8
    "▌", // 4/8
    "▋", // 5/8
    "▊", // 6/8
    "▉", // 7/8
    "█", // 8/8 - full
};

/// Context percentage with color coding and gauge display
const ContextUsage = struct {
    percentage: f64,
    total_tokens: u64 = 0, // For debug display

    /// Calculate RGB color using smooth gradient: green → yellow → red
    /// Returns (r, g, b) tuple for 24-bit true color
    fn gradientColor(self: ContextUsage) struct { r: u8, g: u8, b: u8 } {
        const pct = @min(100.0, @max(0.0, self.percentage));

        if (pct <= 50.0) {
            // Green to Yellow: increase red from 0 to 255
            const t = pct / 50.0;
            return .{
                .r = @intFromFloat(t * 255.0),
                .g = 255,
                .b = 0,
            };
        } else {
            // Yellow to Red: decrease green from 255 to 0
            const t = (pct - 50.0) / 50.0;
            return .{
                .r = 255,
                .g = @intFromFloat((1.0 - t) * 255.0),
                .b = 0,
            };
        }
    }

    /// Format as a high-fidelity color-coded gauge using eighth blocks
    /// 5 chars × 8 levels = 40 discrete steps (2.5% precision)
    /// Uses background color to eliminate gaps between partial and empty blocks
    fn formatGauge(self: ContextUsage, writer: anytype, config: GaugeConfig) !void {
        _ = config; // empty_char not used with background color approach
        const width: u32 = 5; // Fixed width for gauge
        // Total steps = width * 8 (8 levels per character)
        const total_steps: f64 = @as(f64, @floatFromInt(width)) * 8.0;
        const filled_steps = (self.percentage / 100.0) * total_steps;
        const steps: u32 = @intFromFloat(@floor(filled_steps));

        // Get gradient color
        const rgb = self.gradientColor();

        // Set background color for empty space, foreground for filled
        try writer.print("{s}\x1b[38;2;{d};{d};{d}m", .{ colors.bg_dark_gray, rgb.r, rgb.g, rgb.b });

        // Render each character
        for (0..width) |i| {
            const char_start: u32 = @intCast(i * 8);
            const char_end: u32 = char_start + 8;

            if (steps >= char_end) {
                // Fully filled character
                try writer.print("{s}", .{eighth_blocks[8]});
            } else if (steps <= char_start) {
                // Empty character - use space so background shows through
                try writer.print(" ", .{});
            } else {
                // Partially filled - background shows through the empty part
                const partial = steps - char_start;
                try writer.print("{s}", .{eighth_blocks[partial]});
            }
        }

        try writer.print("{s}", .{colors.reset});
    }

    /// Legacy color function for non-gradient uses
    fn color(self: ContextUsage) []const u8 {
        if (self.percentage >= 90.0) return colors.red;
        if (self.percentage >= 70.0) return colors.orange;
        if (self.percentage >= 50.0) return colors.yellow;
        return colors.green;
    }

    /// Format as percentage number (legacy, kept for flexibility)
    fn format(self: ContextUsage, writer: anytype) !void {
        if (self.percentage >= 90.0) {
            try writer.print("{d:.1}", .{self.percentage});
        } else {
            try writer.print("{d}", .{@as(u32, @intFromFloat(@round(self.percentage)))});
        }
    }
};

/// Git file status representation
const GitStatus = struct {
    added: u32 = 0,
    modified: u32 = 0,
    deleted: u32 = 0,
    untracked: u32 = 0,

    fn isEmpty(self: GitStatus) bool {
        return self.added == 0 and self.modified == 0 and
            self.deleted == 0 and self.untracked == 0;
    }

    /// Format git status indicators (no leading space, space-separated)
    fn format(self: GitStatus, writer: anytype) !void {
        var first = true;
        if (self.added > 0) {
            try writer.print("+{d}", .{self.added});
            first = false;
        }
        if (self.modified > 0) {
            if (!first) try writer.print(" ", .{});
            try writer.print("~{d}", .{self.modified});
            first = false;
        }
        if (self.deleted > 0) {
            if (!first) try writer.print(" ", .{});
            try writer.print("-{d}", .{self.deleted});
            first = false;
        }
        if (self.untracked > 0) {
            if (!first) try writer.print(" ", .{});
            try writer.print("?{d}", .{self.untracked});
        }
    }

    fn parse(output: []const u8) GitStatus {
        var status = GitStatus{};
        var lines = std.mem.splitScalar(u8, output, '\n');

        while (lines.next()) |line| {
            if (line.len < 2) continue;
            const code = line[0..2];

            if (code[0] == 'A' or std.mem.eql(u8, code, "M ")) {
                status.added += 1;
            } else if (code[1] == 'M' or std.mem.eql(u8, code, " M")) {
                status.modified += 1;
            } else if (code[0] == 'D' or std.mem.eql(u8, code, " D")) {
                status.deleted += 1;
            } else if (std.mem.eql(u8, code, "??")) {
                status.untracked += 1;
            }
        }

        return status;
    }
};

/// Read all content from a reader (replacement for readAllAlloc in Zig 0.15.1)
fn readAllAlloc(allocator: Allocator, reader: *std.Io.Reader) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    _ = try reader.streamRemaining(&aw.writer);
    return aw.toOwnedSlice();
}

const default_debug_log_path: []const u8 = "/tmp/statusline-debug.log";

const version_string: []const u8 = @import("build_options").version;

/// How one invocation behaves. `render`, `activity_hook`, `session_report`,
/// and `subagents` consume stdin; `version` and `help` must not, because they are typed at a
/// terminal where nothing will ever arrive on fd 0 and the read would hang
/// forever.
const RunMode = enum { render, activity_hook, session_report, subagents, version, help };

/// Claim an argument as a mode-selecting flag, or return null to leave it for
/// the render-mode parser. Kept separate from the argument loop so the claimed
/// set is directly testable — silently swallowing an unknown flag is what made
/// `statusline --version` print a status line instead of a version.
fn cliFlagMode(arg: []const u8) ?RunMode {
    if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) return .version;
    if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return .help;
    return null;
}

const help_text: []const u8 =
    \\statusline — single-line status renderer for agent statusline payloads.
    \\
    \\Usage:
    \\  statusline [--debug]              Render a status line from JSON on stdin.
    \\  statusline activity-hook <event>  Record a prompt/idle activity event.
    \\  statusline subagents              Render Claude Code subagent panel rows.
    \\  statusline auto-compact           Record Claude Code's auto-compact
    \\                                    threshold for a session.
    \\  statusline footer                 Record the width Claude Code's footer
    \\                                    gives a session's status line.
    \\  statusline permission-mode        Record Claude Code's active permission
    \\                                    mode for a session.
    \\  statusline --version, -V          Print the version and exit.
    \\  statusline --help, -h             Print this help and exit.
    \\
    \\Render mode reads one JSON payload on stdin and writes one line to stdout.
    \\It never fails the line: missing data hides a segment rather than erroring.
    \\With the bundled Claude Code plugin, the line fits the footer's width: it
    \\shortens the path, session name and time, then wraps to a second line.
    \\
    \\Questions waiting:
    \\  "❓3 waiting" at the start of the line (❓3 where no row has space) means
    \\  that three questions wait for your answer. Any program may set it, by
    \\  replacing the file questions-waiting in the state dir with a number from
    \\  1 to 9999. 0, no file, or anything else shows nothing.
    \\
    \\Subagents mode is the command for Claude Code's subagentStatusLine setting.
    \\It reads the tasks payload on stdin and writes one {"id","content"} JSON
    \\line per task it can render; a task it cannot render keeps Claude Code's
    \\default row, and an unparseable payload writes nothing.
    \\
    \\Context gauge:
    \\  The bar fills against the auto-compact ceiling, not the model's full
    \\  context window, because auto-compact is what actually ends the session.
    \\  With the bundled Claude Code plugin enabled, the ceiling is the
    \\  threshold Claude Code itself reports (statusline auto-compact). Until
    \\  that report lands, or without the plugin, it is derived:
    \\
    \\    ceiling = resolved window - min(max output tokens, 20000) - 13000
    \\
    \\  Those two reserves are flat token counts, not a share of the window, so
    \\  a bigger window does not buy a bigger buffer. The resolved window is:
    \\
    \\    1. CLAUDE_CODE_AUTO_COMPACT_WINDOW   env var, wins outright
    \\    2. modelSettings.<model>.autoCompactWindow, then the top-level
    \\       autoCompactWindow, from the settings file below (/autocompact
    \\       saves the per-model form)
    \\    3. Claude Code's default: 400000 on a 1M-token model, which is
    \\       also what "auto" means
    \\    4. context_window.context_window_size from the stdin payload
    \\
    \\  A configured window is clamped to the model's window and values under
    \\  100000 are ignored, matching what the client itself honors. If the gauge
    \\  reads lower than expected, the configured window is probably not being
    \\  found: check steps 1 and 2 before suspecting the token count. Compare
    \\  against the client's own /context, whose "Autocompact buffer" line is
    \\  the same two reserves added together.
    \\
    \\Environment:
    \\  CLAUDE_CODE_AUTO_COMPACT_WINDOW  Auto-compact window in tokens.
    \\  CLAUDE_CODE_MAX_OUTPUT_TOKENS    Output allowance withheld from the
    \\                                   ceiling; only lowers it below 20000.
    \\  CLAUDE_CONFIG_DIR                Settings dir; defaults to $HOME/.claude.
    \\  STATUSLINE_DEBUG                 Truthy enables debug logging.
    \\  STATUSLINE_DEBUG_LOG             Debug log path; defaults to
    \\                                   /tmp/statusline-debug.log.
    \\  STATUSLINE_CAPTURE_DIR           Directory to dump the raw stdin payload
    \\                                   to, as input.json. The fastest way to
    \\                                   see exactly what a producer sent.
    \\  STATUSLINE_STATE_DIR             State dir for activity and the questions
    \\                                   waiting; defaults to agent-statusline in
    \\                                   $XDG_STATE_HOME or ~/.local/state.
    \\
;

fn envFlag(value: ?[]const u8) bool {
    const v = value orelse return false;
    return v.len > 0 and
        !std.mem.eql(u8, v, "0") and
        !std.mem.eql(u8, v, "false") and
        !std.mem.eql(u8, v, "FALSE") and
        !std.mem.eql(u8, v, "no") and
        !std.mem.eql(u8, v, "NO");
}

fn debugLogPath(init: std.process.Init) ?[]const u8 {
    if (init.environ_map.get("STATUSLINE_DEBUG_LOG")) |path| {
        if (path.len > 0 and std.Io.Dir.path.isAbsolute(path)) return path;
    }
    return null;
}

fn appendDebug(io: std.Io, path: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
    const log_path = path orelse return;
    const debug_file = std.Io.Dir.createFileAbsolute(io, log_path, .{ .truncate = false }) catch return;
    defer debug_file.close(io);
    var file_buffer: [1024]u8 = undefined;
    var file_writer = debug_file.writer(io, &file_buffer);
    const stat = debug_file.stat(io) catch null;
    if (stat) |s| file_writer.seekTo(s.size) catch {};
    const debug_writer = &file_writer.interface;
    const timestamp = std.Io.Clock.real.now(io).toSeconds();
    debug_writer.print("[{d}] ", .{timestamp}) catch return;
    debug_writer.print(fmt, args) catch return;
    debug_writer.print("\n", .{}) catch return;
    debug_writer.flush() catch {};
}

fn writeCaptureFile(io: std.Io, dir: ?[]const u8, suffix: []const u8, content: []const u8) void {
    const capture_dir = dir orelse return;
    if (capture_dir.len == 0 or !std.Io.Dir.path.isAbsolute(capture_dir)) return;

    var path_buf: [1024]u8 = undefined;
    const timestamp = std.Io.Clock.real.now(io);
    const path = std.fmt.bufPrint(&path_buf, "{s}/statusline-{d}.{s}", .{
        capture_dir,
        timestamp.nanoseconds,
        suffix,
    }) catch return;

    const file = std.Io.Dir.createFileAbsolute(io, path, .{}) catch return;
    defer file.close(io);
    file.writeStreamingAll(io, content) catch {};
}

/// Execute a shell command and return trimmed output
fn execCommand(allocator: Allocator, io: std.Io, command: [:0]const u8, cwd: ?[]const u8) ![]const u8 {
    const argv = [_][]const u8{ "sh", "-c", command };

    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer child.kill(io);

    const stdout = child.stdout.?;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_reader = stdout.readerStreaming(io, &stdout_buffer);
    const reader = &stdout_reader.interface;
    const raw_output = try readAllAlloc(allocator, reader);
    defer allocator.free(raw_output);

    _ = try child.wait(io);

    const trimmed = std.mem.trim(u8, raw_output, " \t\n\r");
    return allocator.dupe(u8, trimmed);
}

/// Ceiling on the max-output allowance the client withholds from the context
/// window. The allowance is the model's own output limit, but never more than
/// this, so for every current model this constant is what actually binds.
const auto_compact_output_reserve_max: i64 = 20_000;

/// Flat headroom the client subtracts below the output allowance before arming
/// auto-compact. Together the two reserves are the entire compact buffer — it is
/// not a fraction of the window, which is why a bigger window does not buy a
/// bigger buffer.
const auto_compact_headroom_tokens: i64 = 13_000;

/// Model window assumed when a producer sends no `context_window_size`.
const default_context_window_size: i64 = 200_000;

/// Smallest auto-compact window the client accepts. Values below this are
/// rejected rather than clamped, matching the client's own settings validation.
const auto_compact_window_min: i64 = 100_000;

/// Model window at and above which Claude Code compacts early by default.
const claude_code_long_context_window: f64 = 1_000_000.0;

/// Window Claude Code compacts at on a long-context model when no
/// `autoCompactWindow` is configured or it is set to "auto" (2.1.334 ships it
/// as the built-in fallback and announces "Autocompact now defaults to
/// {size} tokens"). A server-served per-model default can replace it; the
/// statusline payload does not carry that value, so this fallback stands in.
const claude_code_long_context_auto_window: i64 = 400_000;

/// Which window applies when no auto-compact window is configured.
const UnconfiguredWindow = enum {
    /// The model's own window, for producers with no early-compact default.
    model_window,
    /// Claude Code's default: early compaction on long-context models.
    claude_code_default,
};

/// The token count at which the client auto-compacts, and the two inputs that
/// move it. Resolved once per render so every usage path divides by the same
/// number.
///
/// Claude Code 2.1.220 arms auto-compact at
/// `min(model_window, configured_window) - min(max_output_tokens, 20_000) - 13_000`
/// (`toy` -> `uFe` -> `uMu`, and the reactive/in-process paths via `gJr`). The
/// reserve is those two flat constants, not a percentage of the window: on a 1M
/// model with `autoCompactWindow` 400_000 the ceiling is 367_000, which the
/// client corroborates by reporting a 33k "Autocompact buffer" in `/context`.
const ContextCeiling = struct {
    /// Configured auto-compact window; `null` defers to `unconfigured`.
    auto_compact_window: ?i64 = null,
    /// Window in force when nothing is configured (or the setting is "auto").
    unconfigured: UnconfiguredWindow = .model_window,
    /// The client's own reported decision; when present it is the ceiling and
    /// every field above is a fallback.
    reported: ?AutoCompactState = null,
    /// Producer-declared auto-compact mode; renders "(auto)" beside the gauge.
    auto_compact_enabled: ?bool = null,
    /// The client's max-output allowance, already capped at its own ceiling.
    output_reserve: i64 = auto_compact_output_reserve_max,

    fn tokens(self: ContextCeiling, window_size: f64) f64 {
        if (self.reported) |reported| {
            if (reported.enabled) {
                if (reported.threshold) |threshold| return @floatFromInt(threshold);
            } else {
                // With auto-compact off the client shows the share of the whole
                // window in use; there is no reserve to count down to.
                return window_size;
            }
        }
        const resolved = if (self.auto_compact_window) |configured|
            // The client never lets a configured window exceed what the model holds.
            @min(window_size, @as(f64, @floatFromInt(configured)))
        else switch (self.unconfigured) {
            .model_window => window_size,
            .claude_code_default => if (window_size >= claude_code_long_context_window)
                @min(window_size, @as(f64, @floatFromInt(claude_code_long_context_auto_window)))
            else
                window_size,
        };
        const reserve: f64 = @floatFromInt(self.output_reserve + auto_compact_headroom_tokens);
        return resolved - reserve;
    }
};

/// Resolve the client's max-output allowance from the environment. The client
/// clamps `CLAUDE_CODE_MAX_OUTPUT_TOKENS` to the model's own limit before
/// capping the reserve; every current model's limit sits far above the cap, so
/// clamping only matters when the operator lowered the variable below it.
fn resolveOutputReserve(raw: ?[]const u8) i64 {
    const value = raw orelse return auto_compact_output_reserve_max;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    const parsed = std.fmt.parseInt(i64, trimmed, 10) catch return auto_compact_output_reserve_max;
    if (parsed <= 0) return auto_compact_output_reserve_max;
    return @min(parsed, auto_compact_output_reserve_max);
}

/// Usage as a percentage of the auto-compact ceiling, clamped to [0, 100].
/// A non-positive ceiling means the payload described a window smaller than the
/// client's own reserve; report 0 rather than dividing, so a malformed payload
/// hides the gauge instead of pinning it full.
fn percentageOfCeiling(total_tokens: f64, ceiling: f64) f64 {
    if (!(ceiling > 0.0)) return 0.0;
    return @min(100.0, @max(0.0, total_tokens * 100.0 / ceiling));
}

/// Parse a configured auto-compact window, rejecting what the client rejects.
fn parseAutoCompactWindow(raw: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const value = std.fmt.parseInt(i64, trimmed, 10) catch return null;
    if (value < auto_compact_window_min) return null;
    return value;
}

/// What one settings file says about the auto-compact window.
const AutoCompactSetting = union(enum) {
    /// "auto": the client's own default for the model.
    auto,
    tokens: i64,

    /// `null` when the value is absent or one the client rejects.
    fn fromJson(value: std.json.Value) ?AutoCompactSetting {
        return switch (value) {
            .string => |text| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, text, " \t\r\n"), "auto")) .auto else null,
            .integer => |tokens| if (tokens >= auto_compact_window_min) .{ .tokens = tokens } else null,
            else => null,
        };
    }
};

/// Strip the spellings Claude Code folds onto one canonical model name: a
/// Bedrock/Vertex prefix before `claude-`, a `[1m]` tag, an `@`/`:` version
/// suffix, a `-v<digits>` revision, and a `-YYYYMMDD` date.
fn canonicalModelName(id: []const u8) []const u8 {
    var name = id;
    if (std.mem.indexOf(u8, name, "claude-")) |start| name = name[start..];
    if (std.mem.indexOfAny(u8, name, "[@:")) |cut| name = name[0..cut];
    if (std.mem.lastIndexOfScalar(u8, name, '-')) |dash| {
        const tail = name[dash + 1 ..];
        const is_revision = tail.len > 1 and tail[0] == 'v' and allDigits(tail[1..]);
        if (is_revision) name = name[0..dash];
    }
    if (std.mem.lastIndexOfScalar(u8, name, '-')) |dash| {
        const tail = name[dash + 1 ..];
        if (tail.len == 8 and allDigits(tail)) name = name[0..dash];
    }
    return name;
}

fn allDigits(text: []const u8) bool {
    for (text) |char| if (!std.ascii.isDigit(char)) return false;
    return text.len > 0;
}

/// Resolve the auto-compact setting a settings document holds for a model.
/// Within one file a `modelSettings.<model>.autoCompactWindow` entry replaces
/// the top-level `autoCompactWindow`; an exact key beats a canonical match.
fn autoCompactSettingFor(root: std.json.Value, model_id: ?[]const u8) ?AutoCompactSetting {
    const settings = switch (root) {
        .object => |object| object,
        else => return null,
    };
    if (model_id) |id| per_model: {
        const model_settings = switch (settings.get("modelSettings") orelse break :per_model) {
            .object => |object| object,
            else => break :per_model,
        };
        var canonical_match: ?AutoCompactSetting = null;
        var entries = model_settings.iterator();
        while (entries.next()) |entry| {
            const window = switch (entry.value_ptr.*) {
                .object => |object| object.get("autoCompactWindow") orelse continue,
                else => continue,
            };
            const setting = AutoCompactSetting.fromJson(window) orelse continue;
            if (std.mem.eql(u8, entry.key_ptr.*, id)) return setting;
            const same_model = std.mem.eql(u8, canonicalModelName(entry.key_ptr.*), canonicalModelName(id));
            if (same_model and canonical_match == null) canonical_match = setting;
        }
        if (canonical_match) |setting| return setting;
    }
    return AutoCompactSetting.fromJson(settings.get("autoCompactWindow") orelse return null);
}

/// Read the auto-compact setting for a model from a Claude Code settings file.
/// The live settings file is generated from every configuration layer, so
/// whatever it holds is the effective value; no layer merging is repeated here.
fn readAutoCompactSetting(allocator: Allocator, io: std.Io, path: []const u8, model_id: ?[]const u8) ?AutoCompactSetting {
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);

    var file_buffer: [4096]u8 = undefined;
    var file_reader = file.readerStreaming(io, &file_buffer);
    const content = readAllAlloc(allocator, &file_reader.interface) catch return null;
    defer allocator.free(content);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return null;
    defer parsed.deinit();
    return autoCompactSettingFor(parsed.value, model_id);
}

/// Pick the context usage a payload can support, given the resolved ceiling.
///
/// The two producers do not share a reserve model, so the shape decides
/// (REQ-SL-092). Codex withholds a flat baseline from both the window and the
/// used count and reports the result itself; that figure is its own answer to
/// "how full am I", and re-basing it onto Claude's auto-compact ceiling would
/// corrupt it. Claude Code's `used_percentage`, by contrast, divides by the raw
/// model window with none of the reserve removed, so it reads far lower than the
/// session's true position and its exact token counts must be used instead.
///
/// Returns `null` when the payload supports neither, which is the caller's
/// signal to fall back to the transcript scan.
fn contextUsageFromPayload(ctx: ContextWindow, ceiling: ContextCeiling) ?ContextUsage {
    const window_size: f64 = @floatFromInt(ctx.context_window_size orelse default_context_window_size);

    if (ctx.current_usage) |current| {
        if (current.isCodexShape()) {
            // Codex always sends both; the percentage carries its reserve model.
            if (ctx.used_percentage) |pct| {
                return ContextUsage{
                    .percentage = @min(100.0, @max(0.0, pct)),
                    .total_tokens = @intCast(current.totalTokens()),
                };
            }
        } else {
            const total_tokens = current.totalTokens();
            return ContextUsage{
                .percentage = percentageOfCeiling(@floatFromInt(total_tokens), ceiling.tokens(window_size)),
                .total_tokens = @intCast(total_tokens),
            };
        }
    }

    if (ctx.used_percentage) |pct| {
        return ContextUsage{ .percentage = @min(100.0, @max(0.0, pct)) };
    }

    return null;
}

/// Antigravity CLI computes its own `used_percentage` against the active
/// model's context window and omits `current_usage.total_tokens`. Trust its
/// percentage verbatim so a host `~/.claude/settings.json` `autoCompactWindow`
/// or Claude Code's 33k reserve never rescales an Antigravity session.
fn antigravityContextUsage(ctx: ContextWindow) ContextUsage {
    const total: u64 = if (ctx.current_usage) |cur| @intCast(cur.totalTokens()) else 0;
    if (ctx.used_percentage) |pct| {
        return .{
            .percentage = @min(100.0, @max(0.0, pct)),
            .total_tokens = total,
        };
    }
    return .{ .percentage = 0.0, .total_tokens = total };
}

/// Calculate context usage percentage from API-provided values
/// NOTE: This function is inaccurate - API values are cumulative session totals that
/// don't reflect current context window position. Use calculateContextUsage() instead,
/// which reads actual per-message token counts from the transcript file.
/// Kept for reference/testing only.
fn calculateContextUsageFromApi(input: StatuslineInput, ceiling: ContextCeiling) ContextUsage {
    const ctx = input.context_window orelse return ContextUsage{ .percentage = 0.0 };
    const window_size = ctx.context_window_size orelse return ContextUsage{ .percentage = 0.0 };
    if (window_size == 0) return ContextUsage{ .percentage = 0.0 };

    const input_tokens = ctx.total_input_tokens orelse 0;
    const output_tokens = ctx.total_output_tokens orelse 0;
    const total_tokens = input_tokens + output_tokens;

    const effective_size: i64 = @intFromFloat(ceiling.tokens(@floatFromInt(window_size)));
    if (effective_size <= 0) return ContextUsage{ .percentage = 0.0 };

    // Use modulus to get current position within context window (tokens are cumulative)
    const current_tokens = @mod(total_tokens, effective_size);
    const current: f64 = @floatFromInt(current_tokens);
    const size: f64 = @floatFromInt(effective_size);

    return ContextUsage{ .percentage = (current * 100.0) / size };
}

/// Calculate context usage percentage from transcript file
/// Parses the last assistant message to get current token counts
/// Divides by the auto-compact ceiling, not the model's full window
fn calculateContextUsage(allocator: Allocator, io: std.Io, transcript_path: ?[]const u8, context_window_size: ?i64, ceiling: ContextCeiling) !ContextUsage {
    if (transcript_path == null) return ContextUsage{ .percentage = 0.0 };

    var file = if (std.Io.Dir.path.isAbsolute(transcript_path.?))
        std.Io.Dir.openFileAbsolute(io, transcript_path.?, .{}) catch {
            return ContextUsage{ .percentage = 0.0 };
        }
    else
        std.Io.Dir.cwd().openFile(io, transcript_path.?, .{}) catch {
            return ContextUsage{ .percentage = 0.0 };
        };
    defer file.close(io);

    const stat = file.stat(io) catch {
        return ContextUsage{ .percentage = 0.0 };
    };
    const file_size = stat.size;
    const read_size: u64 = 512 * 1024; // 512KB should be plenty for last 50 lines

    var file_buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &file_buffer);
    if (file_size > read_size) {
        file_reader.seekTo(file_size - read_size) catch return ContextUsage{ .percentage = 0.0 };
    }

    const content = readAllAlloc(allocator, &file_reader.interface) catch {
        return ContextUsage{ .percentage = 0.0 };
    };
    defer allocator.free(content);

    // Find last assistant message with usage data (scan from end)
    var line_iter = std.mem.splitBackwardsScalar(u8, content, '\n');
    var lines_checked: u32 = 0;

    while (line_iter.next()) |line| {
        if (line.len == 0) continue;
        lines_checked += 1;
        if (lines_checked > 100) break; // Only check last 100 lines

        const parsed = json.parseFromSlice(json.Value, allocator, line, .{}) catch continue;
        defer parsed.deinit();

        if (parsed.value != .object) continue;

        const msg = parsed.value.object.get("message") orelse continue;
        if (msg != .object) continue;

        const role = msg.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, "assistant")) continue;

        const usage = msg.object.get("usage") orelse continue;
        if (usage != .object) continue;

        const tokens = struct {
            input: f64,
            output: f64,
            cache_read: f64,
            cache_creation: f64,
        }{
            .input = extractTokenCount(usage.object, "input_tokens"),
            .output = extractTokenCount(usage.object, "output_tokens"),
            .cache_read = extractTokenCount(usage.object, "cache_read_input_tokens"),
            .cache_creation = extractTokenCount(usage.object, "cache_creation_input_tokens"),
        };

        const total = tokens.input + tokens.output + tokens.cache_read + tokens.cache_creation;
        // Use API-provided context window size if available, otherwise the default.
        const window_size: f64 = @floatFromInt(context_window_size orelse default_context_window_size);
        const pct = percentageOfCeiling(total, ceiling.tokens(window_size));
        return ContextUsage{ .percentage = pct, .total_tokens = @intFromFloat(total) };
    }

    return ContextUsage{ .percentage = 0.0, .total_tokens = 0 };
}

/// Extract token count from JSON object
fn extractTokenCount(obj: std.json.ObjectMap, field: []const u8) f64 {
    const value = obj.get(field) orelse return 0;
    return switch (value) {
        .integer => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        else => 0,
    };
}

/// Format session duration from API-provided cost.total_duration_ms
/// Rounds to nearest hour when >= 1 hour, otherwise shows minutes
fn formatSessionDuration(input: StatuslineInput, writer: anytype) !bool {
    const cost = input.cost orelse return false;
    const duration_ms = cost.total_duration_ms orelse return false;

    const total_minutes = @divTrunc(duration_ms, 1000 * 60);
    const hours = @divTrunc(total_minutes, 60);
    const minutes = @mod(total_minutes, 60);

    if (hours > 0) {
        // Round to nearest hour
        const rounded_hours = if (minutes >= 30) hours + 1 else hours;
        try writer.print("{d}h", .{rounded_hours});
    } else if (total_minutes > 0) {
        try writer.print("{d}m", .{total_minutes});
    } else {
        try writer.print("<1m", .{});
    }
    return true;
}

/// Format session cost from API-provided cost.total_cost_usd or cost.total_usd
/// Rounds based on amount: <$1 shows 2 decimals, $1-10 shows 1 decimal, >=$10 rounds to whole
fn formatCost(input: StatuslineInput, writer: anytype) !bool {
    const cost = input.cost orelse return false;
    const usd = cost.total_cost_usd orelse cost.total_usd orelse return false;
    if (usd < 0.001) return false; // Skip if negligible

    if (usd < 1.0) {
        try writer.print("${d:.2}", .{usd});
    } else if (usd < 10.0) {
        try writer.print("${d:.1}", .{usd});
    } else {
        try writer.print("${d}", .{@as(u32, @intFromFloat(@round(usd)))});
    }
    return true;
}

/// Format lines changed from API-provided cost.total_lines_added/removed
fn formatLinesChanged(input: StatuslineInput, writer: anytype) !bool {
    const cost = input.cost orelse return false;
    const added = cost.total_lines_added orelse 0;
    const removed = cost.total_lines_removed orelse 0;
    if (added == 0 and removed == 0) return false;
    try writer.print("{s}+{d}{s}/{s}-{d}{s}", .{
        colors.green,
        added,
        colors.reset,
        colors.red,
        removed,
        colors.reset,
    });
    return true;
}

fn formatCompactCount(writer: anytype, value: i64) !bool {
    if (value < 0) return false;
    const count: u64 = @intCast(value);
    if (count < 1000) {
        try writer.print("{d}", .{count});
        return true;
    }

    const units = [_]struct { suffix: []const u8, scale: u64 }{
        .{ .suffix = "M", .scale = 1_000_000 },
        .{ .suffix = "k", .scale = 1_000 },
    };

    inline for (units) |unit| {
        if (count >= unit.scale) {
            var whole = @divTrunc(count, unit.scale);
            const remainder = @mod(count, unit.scale);
            var decimal = @divTrunc(remainder * 10 + @divTrunc(unit.scale, 2), unit.scale);
            if (decimal == 10) {
                whole += 1;
                decimal = 0;
            }
            if (decimal == 0) {
                try writer.print("{d}{s}", .{ whole, unit.suffix });
            } else {
                try writer.print("{d}.{d}{s}", .{ whole, decimal, unit.suffix });
            }
            return true;
        }
    }

    return false;
}

fn formatCodexGoal(writer: anytype, input: StatuslineInput) !bool {
    const goal = input.goal orelse return false;
    if (!goal.isActive()) return false;

    try writer.print(" {s}🎯{s}", .{ colors.yellow, colors.light_gray });

    const used = goal.tokens_used;
    const budget = goal.token_budget;
    if (used != null and used.? >= 0 and budget != null and budget.? > 0) {
        _ = try formatCompactCount(writer, used.?);
        try writer.writeByte('/');
        _ = try formatCompactCount(writer, budget.?);
    } else if (used != null and used.? >= 0) {
        _ = try formatCompactCount(writer, used.?);
    } else {
        try writer.writeAll("active");
    }

    try writer.writeAll(colors.reset);
    return true;
}

const PermissionDisplay = struct {
    color: []const u8,
    primary: []const u8,
    secondary: ?[]const u8 = null,
};

fn sandboxPolicyKind(sandbox_policy: ?json.Value) ?[]const u8 {
    const value = sandbox_policy orelse return null;
    return switch (value) {
        .string => |kind| kind,
        .object => |object| blk: {
            const kind = object.get("type") orelse break :blk null;
            if (kind == .string) break :blk kind.string;
            break :blk null;
        },
        else => null,
    };
}

fn approvalLabel(policy: ?[]const u8) ?[]const u8 {
    const value = policy orelse return null;
    if (std.ascii.eqlIgnoreCase(value, "on-request")) return "ask";
    if (std.ascii.eqlIgnoreCase(value, "on-failure")) return "ask";
    if (std.ascii.eqlIgnoreCase(value, "untrusted")) return "trust";
    if (std.ascii.eqlIgnoreCase(value, "granular")) return "gran";
    if (std.ascii.eqlIgnoreCase(value, "never")) return "never";
    return value;
}

fn sandboxLabel(kind: ?[]const u8) ?[]const u8 {
    const value = kind orelse return null;
    if (std.ascii.eqlIgnoreCase(value, "danger-full-access")) return "full";
    if (std.ascii.eqlIgnoreCase(value, "workspace-write")) return "work";
    if (std.ascii.eqlIgnoreCase(value, "read-only")) return "ro";
    if (std.ascii.eqlIgnoreCase(value, "external-sandbox")) return "ext";
    if (std.ascii.eqlIgnoreCase(value, "unrestricted")) return "full";
    if (std.ascii.eqlIgnoreCase(value, "restricted")) return "work";
    if (std.ascii.eqlIgnoreCase(value, "external")) return "ext";
    return value;
}

fn profileSandboxLabel(permissions: PermissionsInput) ?[]const u8 {
    if (permissions.yolo orelse false) return "full";

    if (permissions.active_profile_id) |profile_id| {
        if (asciiContainsIgnoreCase(profile_id, "danger-full-access")) return "full";
        if (asciiContainsIgnoreCase(profile_id, "read-only")) return "ro";
        if (asciiContainsIgnoreCase(profile_id, "workspace")) return "work";
    }
    if (permissions.active_profile_extends) |profile_extends| {
        if (asciiContainsIgnoreCase(profile_extends, "danger-full-access")) return "full";
        if (asciiContainsIgnoreCase(profile_extends, "read-only")) return "ro";
        if (asciiContainsIgnoreCase(profile_extends, "workspace")) return "work";
    }

    return sandboxLabel(permissions.file_system);
}

fn codexPermissionColor(approval: ?[]const u8, sandbox: ?[]const u8, permissions: ?PermissionsInput) []const u8 {
    if (permissions) |perms| {
        if (perms.yolo orelse false) return colors.red;
        if (perms.file_system) |file_system| {
            if (std.ascii.eqlIgnoreCase(file_system, "unrestricted")) return colors.red;
            if (std.ascii.eqlIgnoreCase(file_system, "external")) return colors.yellow;
        }
        if (profileSandboxLabel(perms)) |label| {
            if (std.ascii.eqlIgnoreCase(label, "full")) return colors.red;
            if (std.ascii.eqlIgnoreCase(label, "work") or std.ascii.eqlIgnoreCase(label, "ext")) return colors.yellow;
            if (std.ascii.eqlIgnoreCase(label, "ro")) return colors.green;
        }
    }

    if (sandbox) |kind| {
        if (std.ascii.eqlIgnoreCase(kind, "danger-full-access")) return colors.red;
        if (std.ascii.eqlIgnoreCase(kind, "workspace-write")) return colors.yellow;
        if (std.ascii.eqlIgnoreCase(kind, "external-sandbox")) return colors.yellow;
        if (std.ascii.eqlIgnoreCase(kind, "read-only")) return colors.green;
    }

    if (approval) |policy| {
        if (std.ascii.eqlIgnoreCase(policy, "never")) return colors.yellow;
    }

    return colors.green;
}

fn claudePermissionDisplay(mode: []const u8) PermissionDisplay {
    if (std.ascii.eqlIgnoreCase(mode, "bypassPermissions")) {
        return .{ .color = colors.red, .primary = "bypass" };
    }
    if (std.ascii.eqlIgnoreCase(mode, "acceptEdits") or
        std.ascii.eqlIgnoreCase(mode, "accept-edits"))
    {
        return .{ .color = colors.yellow, .primary = "edits" };
    }
    if (std.ascii.eqlIgnoreCase(mode, "auto")) {
        return .{ .color = colors.yellow, .primary = "auto" };
    }
    if (std.ascii.eqlIgnoreCase(mode, "plan")) {
        return .{ .color = colors.green, .primary = "plan" };
    }
    if (std.ascii.eqlIgnoreCase(mode, "default")) {
        return .{ .color = colors.green, .primary = "default" };
    }
    return .{ .color = colors.yellow, .primary = mode };
}

fn codexExplicitPermissionDisplay(permissions: PermissionsInput) ?PermissionDisplay {
    const mode = permissions.mode orelse return null;
    if (mode.len == 0) return null;

    if (std.ascii.eqlIgnoreCase(mode, "auto")) {
        return .{ .color = colors.yellow, .primary = "auto" };
    }
    if (std.ascii.eqlIgnoreCase(mode, "ask")) {
        return .{
            .color = codexPermissionColor(permissions.approval_policy, null, permissions),
            .primary = "ask",
            .secondary = profileSandboxLabel(permissions),
        };
    }
    if (std.ascii.eqlIgnoreCase(mode, "read-only") or std.ascii.eqlIgnoreCase(mode, "readonly")) {
        return .{ .color = colors.green, .primary = "ro" };
    }
    if (std.ascii.eqlIgnoreCase(mode, "workspace-write") or
        std.ascii.eqlIgnoreCase(mode, "workspace") or
        std.ascii.eqlIgnoreCase(mode, "work"))
    {
        return .{ .color = colors.yellow, .primary = "work" };
    }
    if (std.ascii.eqlIgnoreCase(mode, "yolo") or
        std.ascii.eqlIgnoreCase(mode, "full-access") or
        std.ascii.eqlIgnoreCase(mode, "danger-full-access"))
    {
        return .{ .color = colors.red, .primary = "full" };
    }

    if (permissions.label) |label| {
        if (label.len > 0) return .{ .color = colors.yellow, .primary = label };
    }
    return .{ .color = colors.yellow, .primary = mode };
}

fn nextTurnPermissionsInput(permissions: NextTurnPermissionsInput) PermissionsInput {
    return .{
        .mode = permissions.mode,
        .label = permissions.label,
        .approval_policy = permissions.approval_policy,
        .approvals_reviewer = permissions.approvals_reviewer,
        .active_profile_id = permissions.active_profile_id,
        .active_profile_extends = permissions.active_profile_extends,
        .file_system = permissions.file_system,
        .network = permissions.network,
        .enforcement = permissions.enforcement,
        .yolo = permissions.yolo,
    };
}

fn permissionDisplaysEqual(left: PermissionDisplay, right: PermissionDisplay) bool {
    if (!std.mem.eql(u8, left.primary, right.primary)) return false;
    if (left.secondary == null or right.secondary == null) {
        return left.secondary == null and right.secondary == null;
    }
    return std.mem.eql(u8, left.secondary.?, right.secondary.?);
}

fn writePermissionDisplay(writer: anytype, display: PermissionDisplay) !void {
    try writer.writeAll(display.primary);
    if (display.secondary) |secondary| {
        try writer.print("/{s}", .{secondary});
    }
}

fn codexDisplay(approval_policy: ?[]const u8, sandbox_kind: ?[]const u8, permissions: ?PermissionsInput) ?PermissionDisplay {
    const approval = approvalLabel(approval_policy);
    const sandbox = if (permissions) |perms| profileSandboxLabel(perms) else sandboxLabel(sandbox_kind);
    if (approval == null and sandbox == null) return null;

    return .{
        .color = codexPermissionColor(approval_policy, sandbox_kind, permissions),
        .primary = approval orelse sandbox.?,
        .secondary = if (approval != null) sandbox else null,
    };
}

fn permissionDisplay(input: StatuslineInput, reported_mode: ?[]const u8) ?PermissionDisplay {
    if (input.permissions) |permissions| {
        if (codexExplicitPermissionDisplay(permissions)) |display| return display;
    }

    const top_level_sandbox = sandboxPolicyKind(input.sandbox_policy);
    const has_complete_top_level_codex_mode = input.approval_policy != null and top_level_sandbox != null;
    if (has_complete_top_level_codex_mode) {
        return codexDisplay(input.approval_policy, top_level_sandbox, null);
    }

    if (input.permissions) |permissions| {
        if (codexDisplay(permissions.approval_policy, null, permissions)) |display| return display;
    }

    if (input.approval_policy != null or top_level_sandbox != null) {
        return codexDisplay(input.approval_policy, top_level_sandbox, null);
    }

    if (input.permission_mode) |mode| {
        // Hypothetical statusline support: this is not in Claude Code's
        // documented statusLine schema, but it keeps this renderer compatible
        // if a Claude producer supplies the same field seen in hook payloads.
        if (mode.len > 0) return claudePermissionDisplay(mode);
    }

    if (input.cycle_mode) |mode| {
        if (mode.len > 0) return claudePermissionDisplay(mode);
    }

    if (reported_mode) |mode| {
        if (mode.len > 0) return claudePermissionDisplay(mode);
    }

    return null;
}

fn formatPermissionMode(writer: anytype, input: StatuslineInput, reported_mode: ?[]const u8) !bool {
    const display = permissionDisplay(input, reported_mode) orelse return false;

    try writer.print(" {s}🛡{s}", .{ display.color, colors.light_gray });
    try writePermissionDisplay(writer, display);
    if (input.permissions) |permissions| {
        if (permissions.next_turn) |next_turn| {
            if (codexExplicitPermissionDisplay(nextTurnPermissionsInput(next_turn))) |next_display| {
                if (!permissionDisplaysEqual(display, next_display)) {
                    try writer.writeAll("→");
                    try writePermissionDisplay(writer, next_display);
                    try writer.writeAll(" next");
                }
            }
        }
    }
    try writer.writeAll(colors.reset);
    return true;
}

const state_app_dir = "agent-statusline";

const ActivityKind = enum {
    working,
    idle,
};

const ActivityState = struct {
    version: u8 = 1,
    state: ActivityKind,
    last_prompt_at: ?i64 = null,
    idle_since: ?i64 = null,
    // Diagnostic metadata only. Rendering is lifecycle-hook authoritative:
    // a long-running autonomous turn must not disappear just because it is old.
    updated_at: i64 = 0,
};

const ActivityHookInput = struct {
    session_id: ?[]const u8 = null,
    // Antigravity CLI hook payloads use camelCase `conversationId`, matching
    // the `session_id` / `conversation_id` emitted in its statusLine JSON.
    conversationId: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    hook_event_name: ?[]const u8 = null,
    hookEventName: ?[]const u8 = null,
    model: ?[]const u8 = null,
};

fn resolveStateDir(allocator: Allocator, override_dir: ?[]const u8, xdg_state_home: ?[]const u8, home: []const u8) ?[]const u8 {
    if (override_dir) |dir| {
        if (dir.len > 0 and std.Io.Dir.path.isAbsolute(dir)) return dir;
    }
    if (xdg_state_home) |dir| {
        if (dir.len > 0 and std.Io.Dir.path.isAbsolute(dir)) {
            return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, state_app_dir }) catch null;
        }
    }
    if (home.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}/.local/state/{s}", .{ home, state_app_dir }) catch null;
    }
    return null;
}

fn activitySessionHash(session_id: []const u8) u64 {
    return std.hash.Wyhash.hash(0, session_id);
}

fn activityStatePathForSessionId(allocator: Allocator, state_dir: []const u8, session_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{x}.activity.json", .{ state_dir, activitySessionHash(session_id) });
}

fn activityStatePathForInput(allocator: Allocator, state_dir: []const u8, input: StatuslineInput) ?[]const u8 {
    const session_id = input.session_id orelse return null;
    if (session_id.len == 0) return null;
    return activityStatePathForSessionId(allocator, state_dir, session_id) catch null;
}

fn isDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn isEventTimeLabel(label: []const u8) bool {
    return label.len == 11 and
        isDigit(label[0]) and
        isDigit(label[1]) and
        label[2] == '/' and
        isDigit(label[3]) and
        isDigit(label[4]) and
        label[5] == ' ' and
        isDigit(label[6]) and
        isDigit(label[7]) and
        label[8] == ':' and
        isDigit(label[9]) and
        isDigit(label[10]);
}

fn formatUtcEventTime(seconds: i64) [11]u8 {
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(seconds, 0)) };
    const day_seconds = epoch_seconds.getDaySeconds();
    const month_day = epoch_seconds.getEpochDay().calculateYearDay().calculateMonthDay();
    var label: [11]u8 = undefined;
    var scratch: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&scratch, "{d:0>2}/{d:0>2} {d:0>2}:{d:0>2}", .{
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
    }) catch "01/01 00:00";
    @memcpy(label[0..], text[0..11]);
    return label;
}

fn formatLocalEventTime(seconds: i64) [11]u8 {
    var raw_seconds: c.time_t = @intCast(seconds);
    var local: c.struct_tm = undefined;
    if (c.localtime_r(&raw_seconds, &local) == null) return formatUtcEventTime(seconds);

    var label: [11]u8 = undefined;
    var scratch: [12]u8 = undefined;
    const written = c.strftime(&scratch, scratch.len, "%m/%d %H:%M", &local);
    if (written != 11 or !isEventTimeLabel(scratch[0..11])) return formatUtcEventTime(seconds);
    @memcpy(label[0..], scratch[0..11]);
    return label;
}

fn currentUnixSeconds() i64 {
    const now = c.time(null);
    if (now < 0) return 0;
    return @intCast(now);
}

fn parseActivityState(allocator: Allocator, content: []const u8) ?ActivityState {
    const parsed = json.parseFromSlice(ActivityState, allocator, content, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();
    return parsed.value;
}

fn readActivityState(allocator: Allocator, io: std.Io, path: []const u8) ?ActivityState {
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);

    var file_buffer: [512]u8 = undefined;
    var file_reader = file.readerStreaming(io, &file_buffer);
    const content = readAllAlloc(allocator, &file_reader.interface) catch return null;
    defer allocator.free(content);

    return parseActivityState(allocator, content);
}

fn readActivityStateForInput(allocator: Allocator, io: std.Io, state_dir: ?[]const u8, input: StatuslineInput) ?ActivityState {
    const dir = state_dir orelse return null;
    const path = activityStatePathForInput(allocator, dir, input) orelse return null;
    return readActivityState(allocator, io, path);
}

fn writeActivityState(allocator: Allocator, io: std.Io, path: []const u8, session_id: []const u8, state: ActivityState) void {
    const tmp_path = std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, currentUnixSeconds() }) catch return;
    defer allocator.free(tmp_path);

    const file = std.Io.Dir.createFileAbsolute(io, tmp_path, .{}) catch return;
    defer file.close(io);
    var file_buffer: [512]u8 = undefined;
    var file_writer = file.writer(io, &file_buffer);
    const writer = &file_writer.interface;
    writer.print(
        "{{\"version\":{d},\"session_id_hash\":\"{x}\",\"state\":\"{s}\",\"last_prompt_at\":",
        .{ state.version, activitySessionHash(session_id), @tagName(state.state) },
    ) catch return;
    if (state.last_prompt_at) |seconds| {
        writer.print("{d}", .{seconds}) catch return;
    } else {
        writer.writeAll("null") catch return;
    }
    writer.writeAll(",\"idle_since\":") catch return;
    if (state.idle_since) |seconds| {
        writer.print("{d}", .{seconds}) catch return;
    } else {
        writer.writeAll("null") catch return;
    }
    writer.print(",\"updated_at\":{d}}}\n", .{state.updated_at}) catch return;
    writer.flush() catch return;

    std.Io.Dir.renameAbsolute(tmp_path, path, io) catch {
        std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};
        return;
    };
}

fn activityEventName(cli_arg: ?[]const u8, hook_input: ActivityHookInput) ?[]const u8 {
    if (cli_arg) |event| {
        if (event.len > 0) return event;
    }
    if (hook_input.hook_event_name) |event| {
        if (event.len > 0) return event;
    }
    if (hook_input.hookEventName) |event| {
        if (event.len > 0) return event;
    }
    return null;
}

fn handleActivityHook(
    allocator: Allocator,
    io: std.Io,
    state_dir: ?[]const u8,
    event_arg: ?[]const u8,
    hook_json: []const u8,
    now_seconds: i64,
) void {
    const dir = state_dir orelse return;
    const parsed = json.parseFromSlice(ActivityHookInput, allocator, hook_json, .{
        .ignore_unknown_fields = true,
    }) catch return;
    defer parsed.deinit();

    const session_id = parsed.value.session_id orelse parsed.value.conversationId orelse return;
    if (session_id.len == 0) return;
    const path = activityStatePathForSessionId(allocator, dir, session_id) catch return;
    defer allocator.free(path);
    std.Io.Dir.cwd().createDirPath(io, dir) catch return;

    const event = activityEventName(event_arg, parsed.value) orelse return;
    if (std.mem.eql(u8, event, "SessionStart")) {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        return;
    }
    if (std.mem.eql(u8, event, "UserPromptSubmit")) {
        writeActivityState(allocator, io, path, session_id, .{
            .state = .working,
            .last_prompt_at = now_seconds,
            .idle_since = null,
            .updated_at = now_seconds,
        });
        return;
    }
    if (std.mem.eql(u8, event, "PreInvocation")) {
        // Antigravity fires PreInvocation before every model call in a turn,
        // including tool-loop continuations. Keep the initial prompt timestamp
        // while already working; only absent or idle state starts a new clock.
        const previous = readActivityState(allocator, io, path);
        const prompt_at = if (previous) |prev|
            if (prev.state == .working and prev.last_prompt_at != null) prev.last_prompt_at.? else now_seconds
        else
            now_seconds;
        writeActivityState(allocator, io, path, session_id, .{
            .state = .working,
            .last_prompt_at = prompt_at,
            .idle_since = null,
            .updated_at = now_seconds,
        });
        return;
    }
    if (std.mem.eql(u8, event, "Stop")) {
        const previous = readActivityState(allocator, io, path);
        writeActivityState(allocator, io, path, session_id, .{
            .state = .idle,
            .last_prompt_at = if (previous) |state| state.last_prompt_at else null,
            .idle_since = now_seconds,
            .updated_at = now_seconds,
        });
    }
}

/// Claude Code's own auto-compact decision for a session, as its mods API
/// reports it (`$.session.usage({ breakdown })`). It already folds in every
/// input the client weighs — env, settings, `/autocompact`, served defaults,
/// experiments — so when present it replaces the renderer's own resolution.
const AutoCompactState = struct {
    enabled: bool,
    /// Token count at which compaction runs; absent when it is off.
    threshold: ?i64 = null,
};

/// The footer row Claude Code draws the status line in, as its mods API
/// reports it (`ui.render` `StatusLine` props). The statusline payload carries
/// no width, so this is what lets the line fit instead of being cut.
const FooterSize = struct {
    columns: u16,
    /// Rows the footer grants the status line; 1 forbids wrapping.
    max_rows: u8,
};

/// Claude Code's active permission mode for a session, as its mods API reports
/// it (`engine.mode`, e.g. `auto`, `bypassPermissions`, `plan`). Stored inline
/// in a zero-initialized fixed buffer so `SessionReport` values carry no heap
/// pointers that could dangle past `json.parseFromSlice`'s arena.
const PermissionModeState = struct {
    const max_len = 32;

    buf: [max_len]u8 = @splat(0),
    len: u8 = 0,

    fn fromSlice(raw: []const u8) ?PermissionModeState {
        if (raw.len == 0 or raw.len > max_len) return null;
        for (raw) |byte| {
            if (byte < 0x20 or byte == 0x7f) return null;
        }
        var state: PermissionModeState = .{ .len = @intCast(raw.len) };
        @memcpy(state.buf[0..raw.len], raw);
        return state;
    }

    fn slice(self: *const PermissionModeState) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !PermissionModeState {
        const Raw = struct { mode: []const u8 };
        const raw = try json.innerParse(Raw, allocator, source, options);
        return fromSlice(raw.mode) orelse error.InvalidCharacter;
    }

    pub fn jsonStringify(self: *const PermissionModeState, jw: anytype) !void {
        try jw.write(.{ .mode = self.slice() });
    }
};

/// A per-session fact the plugin's mod reports and render mode reads. Each kind
/// is one subcommand, one typed value, and one state file; adding a kind adds a
/// case here and nowhere else.
const SessionReport = enum {
    auto_compact,
    footer,
    permission_mode,

    fn fromArg(arg: []const u8) ?SessionReport {
        if (std.mem.eql(u8, arg, "auto-compact")) return .auto_compact;
        if (std.mem.eql(u8, arg, "footer")) return .footer;
        if (std.mem.eql(u8, arg, "permission-mode")) return .permission_mode;
        return null;
    }

    fn Value(comptime self: SessionReport) type {
        return switch (self) {
            .auto_compact => AutoCompactState,
            .footer => FooterSize,
            .permission_mode => PermissionModeState,
        };
    }

    /// The stdin shape: `{"session_id": "...", "<kind>": <value>}`.
    fn Message(comptime self: SessionReport) type {
        return switch (self) {
            .auto_compact => struct { session_id: []const u8, auto_compact: AutoCompactState },
            .footer => struct { session_id: []const u8, footer: FooterSize },
            .permission_mode => struct { session_id: []const u8, permission_mode: PermissionModeState },
        };
    }

    fn fileSuffix(comptime self: SessionReport) []const u8 {
        return switch (self) {
            .auto_compact => "auto-compact",
            .footer => "footer",
            .permission_mode => "permission-mode",
        };
    }
};

fn sessionReportPath(allocator: Allocator, comptime kind: SessionReport, state_dir: []const u8, session_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{x}." ++ kind.fileSuffix() ++ ".json", .{ state_dir, activitySessionHash(session_id) });
}

fn readSessionReport(comptime kind: SessionReport, allocator: Allocator, io: std.Io, state_dir: ?[]const u8, session_id: ?[]const u8) ?kind.Value() {
    const dir = state_dir orelse return null;
    const id = session_id orelse return null;
    if (id.len == 0) return null;
    const path = sessionReportPath(allocator, kind, dir, id) catch return null;
    defer allocator.free(path);

    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var file_buffer: [256]u8 = undefined;
    var file_reader = file.readerStreaming(io, &file_buffer);
    const content = readAllAlloc(allocator, &file_reader.interface) catch return null;
    defer allocator.free(content);

    const parsed = json.parseFromSlice(kind.Value(), allocator, content, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();
    return parsed.value;
}

/// Store a reported value for the render path. Written to a temporary file and
/// renamed, so a concurrent render never reads half of it; a malformed report
/// leaves the stored value intact.
fn recordSessionReport(comptime kind: SessionReport, allocator: Allocator, io: std.Io, state_dir: ?[]const u8, report_json: []const u8) void {
    const dir = state_dir orelse return;
    const parsed = json.parseFromSlice(kind.Message(), allocator, report_json, .{
        .ignore_unknown_fields = true,
    }) catch return;
    defer parsed.deinit();
    const report = parsed.value;
    if (report.session_id.len == 0) return;

    std.Io.Dir.cwd().createDirPath(io, dir) catch return;
    const path = sessionReportPath(allocator, kind, dir, report.session_id) catch return;
    defer allocator.free(path);
    const tmp_path = std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, currentUnixSeconds() }) catch return;
    defer allocator.free(tmp_path);

    {
        const file = std.Io.Dir.createFileAbsolute(io, tmp_path, .{}) catch return;
        defer file.close(io);
        var file_buffer: [256]u8 = undefined;
        var file_writer = file.writer(io, &file_buffer);
        const writer = &file_writer.interface;
        json.Stringify.value(@field(report, @tagName(kind)), .{}, writer) catch return;
        writer.writeAll("\n") catch return;
        writer.flush() catch return;
    }
    std.Io.Dir.renameAbsolute(tmp_path, path, io) catch {
        std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};
    };
}

/// How many questions wait for the person's answer, as one decimal number any
/// program may write. It belongs to the machine, not to a session, so every
/// status line shows the same count.
const questions_waiting_file = "questions-waiting";

/// Digits accepted in that file; a longer number is a broken file, not a count.
const questions_waiting_digits_max = 4;

fn parseQuestionsWaiting(content: []const u8) ?u16 {
    const digits = if (std.mem.endsWith(u8, content, "\n")) content[0 .. content.len - 1] else content;
    if (digits.len == 0 or digits.len > questions_waiting_digits_max) return null;
    for (digits) |byte| {
        if (!isDigit(byte)) return null;
    }
    const count = std.fmt.parseInt(u16, digits, 10) catch return null;
    return if (count == 0) null else count;
}

fn readQuestionsWaiting(allocator: Allocator, io: std.Io, state_dir: ?[]const u8) ?u16 {
    const dir = state_dir orelse return null;
    const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, questions_waiting_file }) catch return null;
    defer allocator.free(path);
    // One byte more than the longest valid content, so an oversized file reads
    // as too long instead of as a number cut short.
    var buffer: [questions_waiting_digits_max + "\n".len + 1]u8 = undefined;
    const content = std.Io.Dir.cwd().readFile(io, path, &buffer) catch return null;
    return parseQuestionsWaiting(content);
}

fn formatQuestionsWaiting(writer: anytype, count: u16, detail: Detail) !void {
    const word: []const u8 = switch (detail) {
        .full => " waiting",
        .compact => "",
    };
    try writer.print("❓{s}{d}{s}{s}", .{ colors.yellow, count, word, colors.reset });
}

fn activityDisplay(state: ActivityState) ?struct { emoji: []const u8, seconds: i64 } {
    return switch (state.state) {
        .working => if (state.last_prompt_at) |seconds| .{ .emoji = "💬", .seconds = seconds } else null,
        .idle => if (state.idle_since) |seconds| .{ .emoji = "💤", .seconds = seconds } else null,
    };
}

fn formatActivityTime(writer: anytype, state: ?ActivityState, detail: Detail) !bool {
    const s = state orelse return false;
    const display = activityDisplay(s) orelse return false;
    const stamp = formatLocalEventTime(display.seconds);
    // "MM/DD HH:MM"; compact keeps the time, since a stale date is rare and
    // the time is what tells a glance how long ago.
    const label: []const u8 = switch (detail) {
        .full => &stamp,
        .compact => stamp[6..],
    };
    try writer.print(" {s}{s}{s}{s}", .{ display.emoji, colors.light_gray, label, colors.reset });
    return true;
}

/// Get the last segment of a path (e.g., "/foo/bar/baz" -> "baz")
fn getLastPathSegment(path: []const u8) []const u8 {
    if (path.len == 0) return path;

    // Handle trailing slash
    var end = path.len;
    while (end > 0 and path[end - 1] == '/') : (end -= 1) {}
    if (end == 0) return "";

    // Find the last slash before end
    var start = end;
    while (start > 0 and path[start - 1] != '/') : (start -= 1) {}

    return path[start..end];
}

/// How many trailing path segments the branch name covers.
/// 0 means no match: the branch carries information the path does not,
/// so it earns its own bracket display. Non-zero means the path already
/// shows the branch and the bracket can be dropped:
///   - exact leaf: branch "main" in ".../main" -> 1
///   - slash-aware: branch "bb/720-x" in ".../bb/720-x" -> 2
///   - prefix-dropped worktree dir: branch "worktree-prf-x" in ".../prf-x" -> 1
fn branchPathMatch(branch: []const u8, path: []const u8) usize {
    if (branch.len == 0 or path.len == 0) return 0;

    // Walk '/'-separated branch parts and path segments backward in lockstep;
    // a full match means every branch part is mirrored by a trailing segment.
    var b_it = std.mem.splitBackwardsScalar(u8, branch, '/');
    var p_it = std.mem.splitBackwardsScalar(u8, path, '/');
    var matched: usize = 0;
    var full_match = true;
    while (b_it.next()) |b_part| {
        if (b_part.len == 0) {
            full_match = false;
            break;
        }
        // Skip empty path segments from trailing or doubled slashes
        const p_part: ?[]const u8 = while (p_it.next()) |p| {
            if (p.len > 0) break p;
        } else null;
        if (p_part == null or !std.mem.eql(u8, b_part, p_part.?)) {
            full_match = false;
            break;
        }
        matched += 1;
    }
    if (full_match) return matched;

    // Worktree dirs often drop a branch prefix (dir "prf-x" for branch
    // "worktree-prf-x"). Require a separator boundary so leaf "a-leaf"
    // does not match branch "not-a-leaf"-style accidental suffixes.
    const leaf = getLastPathSegment(path);
    if (leaf.len > 0 and branch.len > leaf.len and std.mem.endsWith(u8, branch, leaf)) {
        const sep = branch[branch.len - leaf.len - 1];
        if (sep == '-' or sep == '/' or sep == '_') return 1;
    }

    return 0;
}

/// Abbreviate a git branch name intelligently
/// Detects Linear issue format (e.g., SEND-77-description -> SEND-77)
/// Otherwise uses smart compaction like path segments
fn abbreviateBranch(allocator: Allocator, branch: []const u8) ![]const u8 {
    if (branch.len == 0) return try allocator.dupe(u8, branch);

    // Try to detect Linear issue pattern: PREFIX-NUMBER-...
    // Pattern: [A-Z]+-[0-9]+(-.*)?
    var i: usize = 0;

    // Find uppercase prefix
    while (i < branch.len and branch[i] >= 'A' and branch[i] <= 'Z') : (i += 1) {}

    // Need at least one uppercase letter followed by hyphen
    if (i == 0 or i >= branch.len or branch[i] != '-') {
        return abbreviateSegment(allocator, branch);
    }

    i += 1; // skip the hyphen

    // Find digits
    const num_start = i;
    while (i < branch.len and branch[i] >= '0' and branch[i] <= '9') : (i += 1) {}

    // Need at least one digit
    if (i == num_start) {
        return abbreviateSegment(allocator, branch);
    }

    // Valid if at end of string or followed by hyphen
    if (i == branch.len or branch[i] == '-') {
        // This looks like a Linear issue! Return PREFIX-NUMBER
        return try allocator.dupe(u8, branch[0..i]);
    }

    // Doesn't match pattern, fall back to segment abbreviation
    return abbreviateSegment(allocator, branch);
}

/// Abbreviate a path segment intelligently
fn abbreviateSegment(allocator: Allocator, segment: []const u8) ![]const u8 {
    if (segment.len <= 5) return try allocator.dupe(u8, segment);

    // Check if segment contains separators
    if (std.mem.indexOfAny(u8, segment, "-_") == null) {
        // No separators, just take first few characters for very long names
        if (segment.len > 8) {
            return try allocator.dupe(u8, segment[0..3]);
        } else {
            return try allocator.dupe(u8, segment);
        }
    }

    var result = try std.ArrayList(u8).initCapacity(allocator, 0);

    var parts = std.mem.splitAny(u8, segment, "-_");
    var first = true;

    while (parts.next()) |part| {
        if (part.len == 0) continue;

        if (!first) try result.append(allocator, '-');

        if (part.len >= 3 and std.mem.eql(u8, part[0..2], "0x")) {
            try result.appendSlice(allocator, part[0..3]);
        } else if (part.len <= 3) {
            try result.appendSlice(allocator, part);
        } else {
            try result.append(allocator, part[0]);
        }

        first = false;
    }

    if (result.items.len == 0) {
        result.deinit(allocator);
        return try allocator.dupe(u8, segment);
    }

    return try result.toOwnedSlice(allocator);
}

/// Format path with home directory abbreviation and intelligent shortening
fn formatPath(writer: anytype, path: []const u8, home: []const u8) !void {
    if (home.len > 0 and std.mem.startsWith(u8, path, home)) {
        try writer.print("~{s}", .{path[home.len..]});
    } else {
        try writer.print("{s}", .{path});
    }
}

/// Worktree plumbing directory names that carry no signal on the status
/// line; runs of dropped segments collapse into a single "…".
const plumbing_segments = [_][]const u8{ ".bare", ".claude", "worktrees", ".worktrees" };

/// At most this many real segments render; deeper paths elide middles into
/// "…". Branch-covered tail segments are never elided.
const max_path_segments = 5;

/// Backstop cap (display chars) for the zmx session name after leaf dedupe
const max_zmx_display = 16;

/// How much of each segment a layout spends. `compact` is what the line falls
/// back to when the full form does not fit the footer (see `arrangeLine`).
const Detail = enum { full, compact };

/// Depth cap for a compact path: the first segment, one middle, and the tail.
const max_path_segments_compact = 3;

/// Cap for a compact zmx session name, after its leaf dedupe and its cut at the
/// first '.' (`s14.g9302` -> `s14`).
const max_zmx_display_compact = 8;

fn isPlumbingSegment(segment: []const u8) bool {
    for (plumbing_segments) |p| {
        if (std.mem.eql(u8, segment, p)) return true;
    }
    return false;
}

/// Fish-style compaction for non-leaf path segments: one character per
/// '-'/'_'-separated part ("code" -> "c", "claude-code" -> "c-c").
/// Middles are navigation context, not identity, so they crush harder than
/// abbreviateSegment (which branch display still uses). Exceptions that keep
/// segments recognizable: "0x" parts keep three chars (0xb, 0xs), a leading
/// '.'/'_' stays attached to the first letter (.config -> .c, _work -> _w).
fn fishSegment(allocator: Allocator, segment: []const u8) ![]const u8 {
    if (segment.len == 0) return try allocator.dupe(u8, segment);

    var result = try std.ArrayList(u8).initCapacity(allocator, 0);
    errdefer result.deinit(allocator);

    var rest = segment;
    if (segment[0] == '.' or segment[0] == '_') {
        try result.append(allocator, segment[0]);
        rest = segment[1..];
    }

    var parts = std.mem.splitAny(u8, rest, "-_");
    var first = true;
    while (parts.next()) |part| {
        if (part.len == 0) continue;

        if (!first) try result.append(allocator, '-');

        if (part.len >= 3 and std.mem.eql(u8, part[0..2], "0x")) {
            try result.appendSlice(allocator, part[0..3]);
        } else {
            try result.append(allocator, part[0]);
        }

        first = false;
    }

    // Segment was all separators/punctuation; show it rather than nothing
    if (result.items.len == 0 or rest.len == 0) {
        result.deinit(allocator);
        return try allocator.dupe(u8, segment);
    }

    return try result.toOwnedSlice(allocator);
}

/// Format path with intelligent shortening for statusline display.
/// highlight_trailing is the number of trailing segments covered by the git
/// branch (see branchPathMatch); they render full and green since they stand
/// in for the branch display. 0 means no branch match (leaf still renders
/// full, uncolored). `compact` crushes every middle segment and caps depth at
/// `max_path_segments_compact`, so short paths shrink too.
fn formatPathShort(allocator: Allocator, writer: anytype, path: []const u8, home: []const u8, highlight_trailing: usize, detail: Detail) !void {
    var display_path = path;
    var has_home = false;

    if (std.mem.startsWith(u8, path, "~/")) {
        display_path = path[1..]; // Remove the "~" but keep the "/"
        has_home = true;
    } else if (home.len > 0 and std.mem.startsWith(u8, path, home)) {
        display_path = path[home.len..];
        has_home = true;
    }

    var segments = try std.ArrayList([]const u8).initCapacity(allocator, 0);
    defer segments.deinit(allocator);

    var parts = std.mem.splitScalar(u8, display_path, '/');
    while (parts.next()) |part| {
        if (part.len > 0) {
            try segments.append(allocator, part);
        }
    }

    const n = segments.items.len;
    if (has_home) try writer.print("~", .{});
    if (n == 0) return;

    // The tail (branch-covered segments, at minimum the leaf) always renders
    // full and is exempt from plumbing/depth elision.
    const keep_tail = @min(@max(highlight_trailing, 1), n);
    const tail_start = n - keep_tail;

    var keep = try allocator.alloc(bool, n);
    defer allocator.free(keep);
    @memset(keep, true);

    // Short paths render untouched at full detail; elision only pays off at
    // depth. Compact detail elides at any depth.
    const elide = n > 3 or detail == .compact;
    const segment_cap: usize = switch (detail) {
        .full => max_path_segments,
        .compact => max_path_segments_compact,
    };
    if (elide) {
        for (segments.items[0..tail_start], 0..) |segment, i| {
            if (isPlumbingSegment(segment)) keep[i] = false;
        }

        var kept: usize = 0;
        for (keep) |k| kept += @intFromBool(k);

        // Depth cap: drop middles oldest-first, but never the first segment
        // (anchors where the path lives) or the tail.
        if (kept > segment_cap) {
            var to_drop = kept - segment_cap;
            var i: usize = 1;
            while (to_drop > 0 and i < tail_start) : (i += 1) {
                if (keep[i]) {
                    keep[i] = false;
                    to_drop -= 1;
                }
            }
        }
    }

    var elided = false;
    for (segments.items, 0..) |segment, i| {
        if (!keep[i]) {
            // Coalesce consecutive dropped segments into one ellipsis
            if (!elided) try writer.print("/…", .{});
            elided = true;
            continue;
        }
        elided = false;
        try writer.print("/", .{});

        if (i >= tail_start) {
            if (highlight_trailing > 0) {
                try writer.print("{s}{s}{s}", .{ colors.green, segment, colors.cyan });
            } else {
                try writer.print("{s}", .{segment});
            }
        } else if (!elide) {
            try writer.print("{s}", .{segment});
        } else {
            const abbreviated = try fishSegment(allocator, segment);
            defer allocator.free(abbreviated);
            try writer.print("{s}", .{abbreviated});
        }
    }
}

/// Strip a leading or trailing occurrence of the directory leaf (plus its
/// joining separator) from a zmx session name. Session names are typically
/// derived from the worktree directory, so the leaf is already on the line.
/// Returns a slice of `session`; empty slice means the whole name was
/// redundant. Middle occurrences are left alone (would need allocation).
fn dedupeZmxSession(session: []const u8, leaf: []const u8) []const u8 {
    if (leaf.len == 0 or session.len < leaf.len) return session;
    if (std.mem.eql(u8, session, leaf)) return session[0..0];

    // Separator boundary required so leaf "send-connect" does not eat into
    // an unrelated session like "send-connector-x"
    if (std.mem.startsWith(u8, session, leaf)) {
        const sep = session[leaf.len];
        if (sep == '-' or sep == '_' or sep == '.' or sep == ':') {
            return session[leaf.len + 1 ..];
        }
    }
    if (std.mem.endsWith(u8, session, leaf)) {
        const sep = session[session.len - leaf.len - 1];
        if (sep == '-' or sep == '_' or sep == '.' or sep == ':') {
            return session[0 .. session.len - leaf.len - 1];
        }
    }
    return session;
}

/// Truncate to at most max_len bytes without splitting a UTF-8 sequence
fn truncateUtf8(s: []const u8, max_len: usize) []const u8 {
    if (s.len <= max_len) return s;
    var end = max_len;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// Strip the domain from a hostname: everything before the first dot
/// (aem5.local -> aem5, host.lan.example -> host, build-7 -> build-7). Pure so
/// the syscall wrapper below stays trivially testable.
fn shortHostname(full: []const u8) []const u8 {
    const dot = std.mem.indexOfScalar(u8, full, '.') orelse return full;
    return full[0..dot];
}

/// Short hostname for the location prefix, backed by the gethostname(2) syscall
/// (no subprocess cost, fits the low-latency guardrail). Returns "" on failure;
/// callers treat an empty host as "skip the host token". `buf` must outlive the
/// returned slice — it borrows from it.
fn getShortHostname(buf: *[std.posix.HOST_NAME_MAX]u8) []const u8 {
    const full = std.posix.gethostname(buf) catch return "";
    return shortHostname(full);
}

/// Write the shell-prompt-style location prefix `host/session@` that sits in
/// front of the path. Host is cyan (the machine must be unmistakable), the zmx
/// session and the `@` joiner are gray. Pure formatting (no env / syscalls) so
/// it is unit-testable. host=="" skips the host token; session=="" skips the
/// session token (the leaf-dedupe collapsed it); the `/` separator only appears
/// when a host precedes the session. The trailing gray `@` always joins to the
/// path that follows. `truncated` appends an ellipsis to a capped session.
/// Emits nothing when there is neither a host nor a session.
fn writeLocationPrefix(writer: anytype, host: []const u8, session: []const u8, truncated: bool) !void {
    if (host.len == 0 and session.len == 0) return;

    if (host.len > 0) try writer.print("{s}{s}", .{ colors.cyan, host });
    if (session.len > 0) {
        const sep = if (host.len > 0) "/" else "";
        try writer.print("{s}{s}{s}", .{ colors.gray, sep, session });
        if (truncated) try writer.print("…", .{});
    }
    try writer.print("{s}@{s}", .{ colors.gray, colors.reset });
}

/// Resolve host + zmx session and render the location prefix. The zmx session
/// is leaf-deduped against the worktree name already shown on the path (a
/// session that just repeats the leaf collapses to nothing, leaving `host@`)
/// and capped at max_zmx_display.
fn renderLocationPrefix(writer: anytype, current_dir: ?[]const u8, zmx_session: ?[]const u8, detail: Detail) !void {
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = getShortHostname(&host_buf);

    var session: []const u8 = "";
    var truncated = false;
    if (zmx_session) |zmx| {
        if (zmx.len > 0) {
            const leaf = if (current_dir) |dir| getLastPathSegment(dir) else "";
            const deduped = dedupeZmxSession(zmx, leaf);
            const name: []const u8, const cap: usize = switch (detail) {
                .full => .{ deduped, max_zmx_display },
                .compact => .{ deduped[0 .. std.mem.indexOfScalar(u8, deduped, '.') orelse deduped.len], max_zmx_display_compact },
            };
            if (name.len > cap) {
                session = truncateUtf8(name, cap - 1);
                truncated = true;
            } else {
                session = name;
            }
        }
    }

    try writeLocationPrefix(writer, host, session, truncated);
}

/// One rendering of the line at one detail level, in its three runs: the
/// location, the session state (each segment opens with its own space), and
/// the activity time that ends the line.
const LineParts = struct {
    location: []const u8,
    session: []const u8,
    tail: []const u8,

    fn singleWidth(self: LineParts) usize {
        return displayWidth(self.location) + displayWidth(self.session) + displayWidth(self.tail);
    }
};

const LineLayouts = struct { full: LineParts, compact: LineParts };

/// Fit the line to the footer: the full line when it fits, else the compact
/// line, else the compact line wrapped after the location. Without a footer
/// size (any producer but Claude Code with the plugin) the full single line is
/// written, as before footer reports existed. A footer that grants one row
/// never wraps; Claude Code cuts what does not fit.
fn arrangeLine(writer: anytype, layouts: LineLayouts, footer: ?FooterSize) !void {
    const size = footer orelse return writeSingleLine(writer, layouts.full);
    // `columns` is already the row's usable width, Claude Code's indent outside it.
    const usable: usize = size.columns;
    if (layouts.full.singleWidth() <= usable) return writeSingleLine(writer, layouts.full);
    if (layouts.compact.singleWidth() <= usable or size.max_rows < 2) return writeSingleLine(writer, layouts.compact);

    try writeWrappedLine(writer, layouts.compact);
}

fn writeSingleLine(writer: anytype, parts: LineParts) !void {
    try writer.print("{s}{s}{s}", .{ parts.location, parts.session, parts.tail });
}

fn writeWrappedLine(writer: anytype, compact: LineParts) !void {
    try writer.writeAll(compact.location);
    const second = std.mem.trimStart(u8, compact.session, " ");
    const tail = if (second.len == 0) std.mem.trimStart(u8, compact.tail, " ") else compact.tail;
    if (second.len == 0 and tail.len == 0) return;
    try writer.print("\n{s}{s}", .{ second, tail });
}

/// Between the questions waiting and what follows them on the same row.
const waiting_separator = " " ++ colors.gray ++ "·" ++ colors.reset ++ " ";

/// Where the questions waiting go: on the row of the full line, of the compact
/// line, or of the wrapped line's location, or on a row above the line.
const WaitingPlace = enum { full_line, compact_line, wrapped_line, own_row };

/// The first place where a sign `sign_width` columns wide cuts nothing that
/// would fit without it, or null when there is none.
fn placeWaiting(sign_width: usize, layouts: LineLayouts, footer: ?FooterSize) ?WaitingPlace {
    const size = footer orelse return .full_line;
    const usable: usize = size.columns;
    const lead_width = sign_width + comptime displayWidth(waiting_separator);
    if (lead_width + layouts.full.singleWidth() <= usable) return .full_line;
    if (lead_width + layouts.compact.singleWidth() <= usable) return .compact_line;
    if (size.max_rows < 2) return null;
    if (lead_width + displayWidth(layouts.compact.location) <= usable) return .wrapped_line;
    const line_keeps_its_rows = size.max_rows >= 3 or layouts.compact.singleWidth() <= usable;
    return if (sign_width <= usable and line_keeps_its_rows) .own_row else null;
}

/// The line with the questions waiting first, where no cut at the right edge
/// reaches them. The path shortens and the line wraps before the sign loses
/// its word, because a bare number does not say what waits.
fn arrangeLineWithWaiting(writer: anytype, questions_waiting: ?u16, layouts: LineLayouts, footer: ?FooterSize) !void {
    const count = questions_waiting orelse return arrangeLine(writer, layouts, footer);
    var full_buf: [64]u8 = undefined;
    var full = std.Io.Writer.fixed(&full_buf);
    try formatQuestionsWaiting(&full, count, .full);
    if (placeWaiting(displayWidth(full.buffered()), layouts, footer)) |place| {
        return writeLineWithWaiting(writer, full.buffered(), place, layouts, footer);
    }

    var short_buf: [64]u8 = undefined;
    var short = std.Io.Writer.fixed(&short_buf);
    try formatQuestionsWaiting(&short, count, .compact);
    const one_row = if (footer) |size| size.max_rows < 2 else false;
    const place = placeWaiting(displayWidth(short.buffered()), layouts, footer) orelse
        if (one_row) WaitingPlace.compact_line else WaitingPlace.wrapped_line;
    try writeLineWithWaiting(writer, short.buffered(), place, layouts, footer);
}

fn writeLineWithWaiting(writer: anytype, sign: []const u8, place: WaitingPlace, layouts: LineLayouts, footer: ?FooterSize) !void {
    try writer.writeAll(sign);
    try writer.writeAll(if (place == .own_row) "\n" else waiting_separator);
    switch (place) {
        .full_line => try writeSingleLine(writer, layouts.full),
        .compact_line => try writeSingleLine(writer, layouts.compact),
        .wrapped_line => try writeWrappedLine(writer, layouts.compact),
        .own_row => {
            var remaining = footer.?;
            remaining.max_rows -= 1;
            try arrangeLine(writer, layouts, remaining);
        },
    }
}

/// Terminal columns `text` occupies: SGR escapes take none, wide characters
/// take two. Wide covers every emoji the renderer prints (East Asian Width W,
/// plus VS16 widening the character before it) and the CJK blocks a path or
/// branch name can carry. It only steers the layout choice; a miss leaves the
/// line one column off, never broken.
fn displayWidth(text: []const u8) usize {
    var width: usize = 0;
    var previous: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            // CSI: ESC [ parameters... final byte in 0x40..0x7E.
            i += 1;
            if (i < text.len and text[i] == '[') {
                i += 1;
                while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
            }
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + len, text.len);
        const cp = std.unicode.utf8Decode(text[i..end]) catch text[i];
        i = end;
        const cells = codepointWidth(cp);
        if (cp == 0xfe0f) {
            // VS16 asks for emoji presentation: the character before it is wide.
            width += 2 -| previous;
            previous = 2;
            continue;
        }
        width += cells;
        previous = cells;
    }
    return width;
}

fn codepointWidth(cp: u21) usize {
    if (cp < 0x20) return 0;
    if (cp == 0x200d or (cp >= 0xfe00 and cp <= 0xfe0f)) return 0;
    const is_wide = switch (cp) {
        0x1100...0x115f, 0x2e80...0x303e, 0x3041...0x33ff, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xa000...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xff00...0xff60, 0xffe0...0xffe6 => true,
        0x231a, 0x231b, 0x23e9...0x23ec, 0x23f0, 0x23f3, 0x25fd, 0x25fe, 0x2614, 0x2615, 0x2648...0x2653, 0x267f, 0x2693, 0x26a1, 0x26aa, 0x26ab, 0x26bd, 0x26be, 0x26c4, 0x26c5, 0x26ce, 0x26d4, 0x26ea, 0x26f2, 0x26f3, 0x26f5, 0x26fa, 0x26fd, 0x2705, 0x270a, 0x270b, 0x2728, 0x274c, 0x274e, 0x2753...0x2755, 0x2757, 0x2795...0x2797, 0x27b0, 0x27bf, 0x2b1b, 0x2b1c, 0x2b50, 0x2b55 => true,
        // Emoji blocks, minus the text-presentation symbols in them the
        // renderer prints (🛡 shield).
        0x1f6e1 => false,
        0x1f300...0x1f64f, 0x1f680...0x1f6e0, 0x1f6e2...0x1f6ff, 0x1f900...0x1f9ff, 0x1fa70...0x1faff, 0x1f7e0...0x1f7eb, 0x1f004, 0x1f0cf, 0x1f18e, 0x1f191...0x1f19a, 0x20000...0x3fffd => true,
        else => false,
    };
    return if (is_wide) 2 else 1;
}

/// Git facts for the location segment, read once per render.
const LocationGit = struct {
    branch: []const u8,
    /// Trailing path segments the branch name covers (see branchPathMatch).
    branch_match: usize,
    status: GitStatus,
};

/// Everything the location segment shows: `host/session@path [branch status]`.
const LocationFacts = struct {
    current_dir: ?[]const u8,
    zmx_session: ?[]const u8,
    home: []const u8,
    git: ?LocationGit,
};

/// Write the location segment at a detail level. Pure formatting over facts
/// already gathered, so both levels cost no extra subprocesses.
fn writeLocation(allocator: Allocator, writer: anytype, facts: LocationFacts, detail: Detail) !void {
    // Shell-prompt-style location prefix `host/session@` in front of the path:
    // host cyan (the machine you must not mistake), zmx session + `@` joiner
    // gray. Folds "which host" and "which zmx session" into the location token.
    try renderLocationPrefix(writer, facts.current_dir, facts.zmx_session, detail);

    // Path renders cyan, continuing from the prefix's reset.
    try writer.print("{s}", .{colors.cyan});
    const dir = facts.current_dir orelse {
        try writer.print("~{s}", .{colors.reset});
        return;
    };
    const branch_match = if (facts.git) |g| g.branch_match else 0;
    // Branch-covered trailing segments render green in place of a bracket display.
    try formatPathShort(allocator, writer, dir, facts.home, branch_match, detail);

    const git = facts.git orelse {
        try writer.print("{s}", .{colors.reset});
        return;
    };
    const show_branch = git.branch_match == 0 and git.branch.len > 0;
    const has_status = !git.status.isEmpty();
    if (!show_branch and !has_status) {
        try writer.print("{s}", .{colors.reset});
        return;
    }
    try writer.print(" {s}{s}[", .{ colors.reset, colors.green });
    if (show_branch) {
        const abbrev_branch = try abbreviateBranch(allocator, git.branch);
        defer allocator.free(abbrev_branch);
        try writer.print("{s}", .{abbrev_branch});
    }
    if (has_status) {
        if (show_branch) try writer.print(" ", .{});
        try git.status.format(writer);
    }
    try writer.print("]{s}", .{colors.reset});
}

/// Check if directory is a git repository
fn isGitRepo(allocator: Allocator, io: std.Io, dir: []const u8) bool {
    var buf: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const temp_alloc = fba.allocator();

    const cmd = temp_alloc.dupeZ(u8, "git rev-parse --is-inside-work-tree") catch return false;

    const result = execCommand(allocator, io, cmd, dir) catch return false;
    defer allocator.free(result);

    return std.mem.eql(u8, result, "true");
}

/// Get current git branch name
fn getGitBranch(allocator: Allocator, io: std.Io, dir: []const u8) ![]const u8 {
    var buf: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const temp_alloc = fba.allocator();

    const cmd = try temp_alloc.dupeZ(u8, "git symbolic-ref -q --short HEAD || git describe --tags --exact-match");

    return execCommand(allocator, io, cmd, dir) catch try allocator.dupe(u8, "");
}

/// Get git status information
fn getGitStatus(allocator: Allocator, io: std.Io, dir: []const u8) !GitStatus {
    var buf: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const temp_alloc = fba.allocator();

    const cmd = try temp_alloc.dupeZ(u8, "git status --porcelain");

    const output = execCommand(allocator, io, cmd, dir) catch return GitStatus{};
    defer allocator.free(output);

    return GitStatus.parse(output);
}

/// The `subagentStatusLine` payload: one object per refresh tick carrying
/// every visible agent-panel row. Tasks stay untyped here so each one parses
/// on its own, and a task this renderer cannot read keeps its default row
/// instead of blanking the whole panel.
const SubagentStatusInput = struct {
    tasks: []const json.Value = &.{},
};

/// One agent-panel row. Claude Code omits optional fields until they have a
/// value: `model` until the subagent's model resolves, `contextWindowSize`
/// whenever `model` is absent. `id` is required because a row body can only be
/// replaced by echoing it.
const SubagentTask = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    agentType: ?[]const u8 = null,
    description: ?[]const u8 = null,
    label: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// A tier label (`high`) or a numeric thinking-token budget.
    effort: ?json.Value = null,
    contextWindowSize: ?f64 = null,
    tokenCount: ?f64 = null,

    /// Only a tier label maps onto the effort dial; a numeric budget has no
    /// tier, so it hides the badge like an unknown label does.
    fn effortLevel(self: SubagentTask) ?EffortLevel {
        const effort = self.effort orelse return null;
        return switch (effort) {
            .string => |label| EffortLevel.fromLabel(label),
            else => null,
        };
    }

    /// Token count against the same auto-compact ceiling the main line's gauge
    /// uses, so a subagent bar and the session bar read on one scale.
    fn contextUsage(self: SubagentTask, ceiling: ContextCeiling) ?ContextUsage {
        const window_size = self.contextWindowSize orelse return null;
        const token_count = self.tokenCount orelse return null;
        return .{ .percentage = percentageOfCeiling(token_count, ceiling.tokens(window_size)) };
    }
};

/// The agent panel shows a handful of rows; this bounds the work per tick if
/// a payload ever carries far more.
const subagent_rows_max = 64;
/// Task text kept per row. The panel clips each row at its `columns` width,
/// so text past a wide terminal is never seen.
const subagent_name_bytes_max = 48;
const subagent_label_bytes_max = 160;
/// Holds the model slot until Claude Code resolves the subagent's model. It
/// must differ from `ModelType.unknown`'s `?`, which means a resolved model
/// this renderer does not recognize.
const subagent_model_pending = colors.gray ++ "⋯" ++ colors.reset;

/// Write task-provided text as one plain run: control bytes become spaces so
/// a description cannot break the row or inject terminal escapes.
fn writeRowText(writer: *std.Io.Writer, text: []const u8, bytes_max: usize) !void {
    for (truncateUtf8(text, bytes_max)) |byte| {
        try writer.writeByte(if (byte < 0x20 or byte == 0x7f) ' ' else byte);
    }
}

/// Row body in the main line's model-segment order: gauge, model glyph,
/// effort dial, then who the subagent is and what it is doing.
fn formatSubagentRow(writer: *std.Io.Writer, task: SubagentTask, ceiling: ContextCeiling) !void {
    if (task.model) |model_id| {
        if (task.contextUsage(ceiling)) |usage| {
            try usage.formatGauge(writer, default_gauge_config);
            try writer.writeAll(" ");
        }
        try writer.writeAll(ModelType.fromName(model_id).emoji());
    } else {
        try writer.writeAll(subagent_model_pending);
    }
    if (task.effortLevel()) |level| try writer.writeAll(level.meter());
    if (task.name orelse task.agentType) |who| {
        try writer.writeAll(" ");
        try writeRowText(writer, who, subagent_name_bytes_max);
    }
    if (task.label orelse task.description) |doing| {
        try writer.print(" {s}· ", .{colors.gray});
        try writeRowText(writer, doing, subagent_label_bytes_max);
        try writer.writeAll(colors.reset);
    }
}

/// Write one `{"id","content"}` JSON line per renderable task. A payload that
/// does not parse returns the parse error before anything is written, which
/// leaves every row on Claude Code's default rendering.
fn writeSubagentRows(allocator: Allocator, writer: *std.Io.Writer, input_json: []const u8, ceiling: ContextCeiling) !void {
    const input = try json.parseFromSliceLeaky(SubagentStatusInput, allocator, input_json, .{
        .ignore_unknown_fields = true,
    });
    const tasks = input.tasks[0..@min(input.tasks.len, subagent_rows_max)];
    for (tasks) |value| {
        // A task without a string `id`, or with a field of the wrong type,
        // cannot be addressed or read; skipping it keeps its default row.
        const task = json.parseFromValueLeaky(SubagentTask, allocator, value, .{
            .ignore_unknown_fields = true,
        }) catch continue;

        var row_buffer: [1024]u8 = undefined;
        var row: std.Io.Writer = .fixed(&row_buffer);
        // Text caps keep a row far below the buffer; should one still not
        // fit, the default row is better than a clipped escape sequence.
        formatSubagentRow(&row, task, ceiling) catch continue;

        try json.Stringify.value(.{ .id = task.id, .content = row.buffered() }, .{}, writer);
        try writer.writeAll("\n");
    }
}

pub fn main(init: std.process.Init) !void {
    // Use ArenaAllocator for better performance - free everything at once
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const io = init.io;
    const home = init.environ_map.get("HOME") orelse "";
    const zmx_session = init.environ_map.get("ZMX_SESSION");
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.skip();

    var run_mode: RunMode = .render;
    var hook_event_arg: ?[]const u8 = null;
    var report_kind: SessionReport = .auto_compact;
    var debug_mode = false;
    while (args.next()) |arg| {
        if (cliFlagMode(arg)) |mode| {
            run_mode = mode;
            break;
        } else if (std.mem.eql(u8, arg, "--debug")) {
            debug_mode = true;
        } else if (std.mem.eql(u8, arg, "activity-hook")) {
            run_mode = .activity_hook;
        } else if (std.mem.eql(u8, arg, "subagents")) {
            run_mode = .subagents;
        } else if (SessionReport.fromArg(arg)) |kind| {
            run_mode = .session_report;
            report_kind = kind;
        } else if (run_mode == .activity_hook and hook_event_arg == null) {
            hook_event_arg = arg;
        }
    }

    // Answered before stdin is touched. Both are typed at a terminal, where
    // fd 0 stays open with nothing coming, so reading first would hang.
    switch (run_mode) {
        .version, .help => {
            var out_buffer: [4096]u8 = undefined;
            var out_wrapper = std.Io.File.stdout().writer(io, &out_buffer);
            const out = &out_wrapper.interface;
            if (run_mode == .version) {
                out.print("statusline {s}\n", .{version_string}) catch {};
            } else {
                out.print("{s}", .{help_text}) catch {};
            }
            out.flush() catch {};
            return;
        },
        .render, .activity_hook, .session_report, .subagents => {},
    }
    debug_mode = debug_mode or envFlag(init.environ_map.get("STATUSLINE_DEBUG"));
    const env_debug_log_path = debugLogPath(init);
    const debug_log_path = env_debug_log_path orelse if (debug_mode) default_debug_log_path else null;
    const capture_dir = init.environ_map.get("STATUSLINE_CAPTURE_DIR");
    const state_dir = resolveStateDir(
        allocator,
        init.environ_map.get("STATUSLINE_STATE_DIR"),
        init.environ_map.get("XDG_STATE_HOME"),
        home,
    );

    // Read and parse JSON input
    var stdin_buffer: [8192]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &stdin_buffer);
    const stdin = &stdin_reader.interface;
    const input_json = try readAllAlloc(allocator, stdin);
    writeCaptureFile(io, capture_dir, "input.json", input_json);

    // Debug logging
    appendDebug(io, debug_log_path, "Input JSON: {s}", .{input_json});

    if (run_mode == .activity_hook) {
        handleActivityHook(allocator, io, state_dir, hook_event_arg, input_json, currentUnixSeconds());

        var stdout_buffer: [256]u8 = undefined;
        var stdout_writer_wrapper = std.Io.File.stdout().writer(io, &stdout_buffer);
        const stdout = &stdout_writer_wrapper.interface;
        stdout.print("{{}}\n", .{}) catch {};
        stdout.flush() catch {};
        return;
    }

    if (run_mode == .session_report) {
        switch (report_kind) {
            inline else => |kind| recordSessionReport(kind, allocator, io, state_dir, input_json),
        }
        return;
    }

    if (run_mode == .subagents) {
        // Rows are collected first so a failure mid-payload never leaves a
        // partial JSON line on stdout.
        var rows: std.Io.Writer.Allocating = .init(allocator);
        const ceiling: ContextCeiling = .{
            .output_reserve = resolveOutputReserve(init.environ_map.get("CLAUDE_CODE_MAX_OUTPUT_TOKENS")),
        };
        writeSubagentRows(allocator, &rows.writer, input_json, ceiling) catch |err| {
            appendDebug(io, debug_log_path, "Subagent rows error: {any}", .{err});
            rows.clearRetainingCapacity();
        };
        const output = rows.written();
        appendDebug(io, debug_log_path, "Output: {s}", .{output});
        writeCaptureFile(io, capture_dir, "output.jsonl", output);

        var stdout_buffer: [4096]u8 = undefined;
        var stdout_writer_wrapper = std.Io.File.stdout().writer(io, &stdout_buffer);
        const stdout = &stdout_writer_wrapper.interface;
        stdout.writeAll(output) catch {};
        stdout.flush() catch {};
        return;
    }

    const maybe_input: ?StatuslineInput = if (isKimiPayload(init.environ_map, input_json)) blk: {
        const kimi_parsed = json.parseFromSlice(KimiStatuslineInput, allocator, input_json, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            appendDebug(io, debug_log_path, "Parse error: {any}", .{err});
            break :blk null;
        };
        break :blk inputFromKimi(kimi_parsed.value);
    } else blk: {
        const parsed = json.parseFromSlice(StatuslineInput, allocator, input_json, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            appendDebug(io, debug_log_path, "Parse error: {any}", .{err});
            break :blk null;
        };
        break :blk parsed.value;
    };

    const input = maybe_input orelse {
        var stdout_buffer: [256]u8 = undefined;
        var stdout_writer_wrapper = std.Io.File.stdout().writer(io, &stdout_buffer);
        const stdout = &stdout_writer_wrapper.interface;
        const fallback = colors.cyan ++ "~" ++ colors.reset;
        writeCaptureFile(io, capture_dir, "output.ansi", fallback);
        stdout.print("{s}\n", .{fallback}) catch {};
        stdout.flush() catch {};
        return;
    };
    const activity_state = readActivityStateForInput(allocator, io, state_dir, input);

    // Location facts are gathered once: the git calls are the only
    // subprocesses on the render path, and both detail levels share them.
    const current_dir = if (input.workspace) |ws| ws.current_dir else null;
    var git: ?LocationGit = null;
    if (current_dir) |dir| {
        if (isGitRepo(allocator, io, dir)) {
            const branch = try getGitBranch(allocator, io, dir);
            git = .{
                .branch = branch,
                .branch_match = branchPathMatch(branch, dir),
                .status = try getGitStatus(allocator, io, dir),
            };
        }
    }
    defer if (git) |g| allocator.free(g.branch);
    const location: LocationFacts = .{
        .current_dir = current_dir,
        .zmx_session = zmx_session,
        .home = home,
        .git = git,
    };

    var location_full_buf: [512]u8 = undefined;
    var location_full = std.Io.Writer.fixed(&location_full_buf);
    try writeLocation(allocator, &location_full, location, .full);
    var location_compact_buf: [512]u8 = undefined;
    var location_compact = std.Io.Writer.fixed(&location_compact_buf);
    try writeLocation(allocator, &location_compact, location, .compact);

    // Session state: every segment after the location, each opening with its
    // own space. Only the activity time differs between detail levels, so the
    // rest is written once.
    var session_buf: [768]u8 = undefined;
    var writer = std.Io.Writer.fixed(&session_buf);

    const reported_permission_mode = if (input.auto_compact == null and !input.isAntigravity())
        readSessionReport(.permission_mode, allocator, io, state_dir, input.session_id)
    else
        null;

    _ = try formatCodexGoal(&writer, input);
    _ = try formatPermissionMode(&writer, input, if (reported_permission_mode) |*pm| pm.slice() else null);

    // Add model display with gauge
    if (input.model) |model| {
        if (model.display_name) |name| {
            const model_type = ModelType.fromIdentity(model.id, name);

            // A configured auto-compact window moves the gauge's ceiling, so
            // resolve it the way the client does: the producer's declared
            // window (pi) first, then env var, then the generated settings
            // file. The env branch costs no I/O; the settings read only happens
            // when both prior sources are empty, and is far cheaper than the
            // transcript scan below. A payload window must win over ~/.claude
            // settings: pi has no autoCompactWindow concept and must not
            // inherit Claude Code's numbers.
            const is_agy = input.isAntigravity();
            const ceiling: ContextCeiling = .{
                .auto_compact_enabled = if (input.auto_compact) |ac| ac.enabled else null,
                .auto_compact_window = acw: {
                    if (input.auto_compact) |ac| {
                        if (ac.window) |declared| {
                            if (declared > 0) break :acw declared;
                        }
                    }
                    // Antigravity CLI owns its own context accounting; never
                    // read Claude Code's env or settings file for it.
                    if (is_agy) break :acw null;
                    if (init.environ_map.get("CLAUDE_CODE_AUTO_COMPACT_WINDOW")) |raw| {
                        if (parseAutoCompactWindow(raw)) |configured| break :acw configured;
                    }
                    const settings_path = if (init.environ_map.get("CLAUDE_CONFIG_DIR")) |dir|
                        std.fmt.allocPrint(allocator, "{s}/settings.json", .{dir}) catch break :acw null
                    else if (home.len > 0)
                        std.fmt.allocPrint(allocator, "{s}/.claude/settings.json", .{home}) catch break :acw null
                    else
                        break :acw null;
                    defer allocator.free(settings_path);
                    const setting = readAutoCompactSetting(allocator, io, settings_path, model.id) orelse break :acw null;
                    break :acw switch (setting) {
                        .auto => null,
                        .tokens => |tokens| tokens,
                    };
                },
                // Claude Code compacts long-context models early unless told
                // otherwise; producers that declare their own window or own
                // their accounting keep the model window.
                .unconfigured = if (input.auto_compact != null or is_agy) .model_window else .claude_code_default,
                .reported = if (input.auto_compact != null or is_agy)
                    null
                else
                    readSessionReport(.auto_compact, allocator, io, state_dir, input.session_id),
                .output_reserve = resolveOutputReserve(init.environ_map.get("CLAUDE_CODE_MAX_OUTPUT_TOKENS")),
            };

            // Calculate context usage from producer-provided fields or fall back to transcript parsing.
            const usage: ContextUsage = blk: {
                if (is_agy) {
                    break :blk if (input.context_window) |ctx| antigravityContextUsage(ctx) else ContextUsage{ .percentage = 0.0 };
                }
                if (input.context_window) |ctx| {
                    if (contextUsageFromPayload(ctx, ceiling)) |from_payload| break :blk from_payload;
                }
                // Fall back to transcript parsing for producers that send neither
                // token counts nor a usage percentage.
                const context_size = if (input.context_window) |ctx| ctx.context_window_size else null;
                break :blk try calculateContextUsage(allocator, io, input.transcript_path, context_size, ceiling);
            };

            // Gauge + model emoji (e.g., "██░ 🎭")
            try writer.print(" ", .{});
            try usage.formatGauge(&writer, default_gauge_config);
            // Show percentage for debugging
            if (debug_mode) {
                try writer.print(" {s}{d:.1}%", .{ colors.gray, usage.percentage });
            }
            // Auto-compact marker mirrors the clients' own position text:
            // Claude Code renders "39% (auto)", pi's footer tags the same.
            if (ceiling.auto_compact_enabled orelse false) {
                try writer.print(" {s}(auto){s}", .{ colors.light_gray, colors.reset });
            }
            try writer.print(" {s}", .{model_type.emoji()});

            // Effort meter attaches directly to the model glyph it grades
            _ = try formatEffort(&writer, input);

            // Fast service tier attaches after the model's effort meter.
            _ = try formatServiceTier(&writer, input);

            // Duration (space-separated, no bullets)
            if (input.cost != null and input.cost.?.total_duration_ms != null) {
                try writer.print(" {s}", .{colors.light_gray});
                _ = try formatSessionDuration(input, &writer);
            }

            // Cost
            if (input.cost) |cost_info| {
                if (cost_info.total_cost_usd orelse cost_info.total_usd) |cost_usd| {
                    if (cost_usd >= 0.001) {
                        try writer.print(" {s}", .{colors.light_gray});
                        _ = try formatCost(input, &writer);
                    }
                }
            }

            // Lines changed
            if (input.cost != null) {
                const added = input.cost.?.total_lines_added orelse 0;
                const removed = input.cost.?.total_lines_removed orelse 0;
                if (added > 0 or removed > 0) {
                    try writer.print(" ", .{});
                    _ = try formatLinesChanged(input, &writer);
                }
            }

            try writer.print("{s}", .{colors.reset});
        }
    }

    // Activity is hook-owned so prompt and idle timestamps reflect actual
    // lifecycle transitions instead of incidental status payload changes.
    var activity_full_buf: [64]u8 = undefined;
    var activity_full = std.Io.Writer.fixed(&activity_full_buf);
    _ = try formatActivityTime(&activity_full, activity_state, .full);
    var activity_compact_buf: [64]u8 = undefined;
    var activity_compact = std.Io.Writer.fixed(&activity_compact_buf);
    _ = try formatActivityTime(&activity_compact, activity_state, .compact);

    // Claude Code only: the footer size comes from the plugin's mod. Other
    // producers report none and keep the full single line.
    const footer = if (input.isAntigravity()) null else readSessionReport(.footer, allocator, io, state_dir, input.session_id);
    var output_buf: [2048]u8 = undefined;
    var output_writer = std.Io.Writer.fixed(&output_buf);
    try arrangeLineWithWaiting(&output_writer, readQuestionsWaiting(allocator, io, state_dir), .{
        .full = .{ .location = location_full.buffered(), .session = writer.buffered(), .tail = activity_full.buffered() },
        .compact = .{ .location = location_compact.buffered(), .session = writer.buffered(), .tail = activity_compact.buffered() },
    }, footer);

    // Output the complete statusline at once
    const output = output_writer.buffered();

    // Debug logging
    appendDebug(io, debug_log_path, "Output: {s}", .{output});
    writeCaptureFile(io, capture_dir, "output.ansi", output);

    var stdout_buffer: [256]u8 = undefined;
    var stdout_writer_wrapper = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer_wrapper.interface;
    stdout.print("{s}\n", .{output}) catch {};
    stdout.flush() catch {};
}

test "ModelType detects models correctly" {
    try std.testing.expectEqual(ModelType.opus, ModelType.fromName("Claude Opus 4.1"));
    try std.testing.expectEqual(ModelType.opus, ModelType.fromName("Opus"));
    try std.testing.expectEqual(ModelType.sonnet, ModelType.fromName("Claude Sonnet 3.5"));
    try std.testing.expectEqual(ModelType.sonnet, ModelType.fromName("Sonnet"));
    try std.testing.expectEqual(ModelType.haiku, ModelType.fromName("Claude Haiku"));
    try std.testing.expectEqual(ModelType.haiku, ModelType.fromName("Haiku"));
    try std.testing.expectEqual(ModelType.fable, ModelType.fromName("Fable 5"));
    try std.testing.expectEqual(ModelType.fable, ModelType.fromName("Fable"));
    try std.testing.expectEqual(ModelType.mythos, ModelType.fromName("Mythos 5.2"));
    try std.testing.expectEqual(ModelType.mythos, ModelType.fromName("claude-mythos-5-2"));
    try std.testing.expectEqual(ModelType.codex, ModelType.fromName("Codex"));
    try std.testing.expectEqual(ModelType.gpt_sol, ModelType.fromName("gpt-6.1"));
    try std.testing.expectEqual(ModelType.gpt_sol, ModelType.fromName("GPT-6.1 high priority"));
    try std.testing.expectEqual(ModelType.gpt_sol, ModelType.fromName("gpt-6.1-sol"));
    try std.testing.expectEqual(ModelType.gpt_sol, ModelType.fromName("GPT-6.1-SOL"));
    try std.testing.expectEqual(ModelType.gpt_sol, ModelType.fromName("gpt-6.1-sol xhigh priority"));
    try std.testing.expectEqual(ModelType.gpt_sol, ModelType.fromName("GPT-6.1 Sol high"));
    try std.testing.expectEqual(ModelType.gpt_sol, ModelType.fromName("gpt-6-sol"));
    try std.testing.expectEqual(ModelType.gpt_sol, ModelType.fromName("GPT-6 Sol xhigh"));
    try std.testing.expectEqual(ModelType.gpt6_luna, ModelType.fromName("gpt-6-luna high"));
    try std.testing.expectEqual(ModelType.gpt6_luna, ModelType.fromName("GPT-6 Luna"));
    try std.testing.expectEqual(ModelType.gpt56_sol, ModelType.fromName("GPT-5.6-Sol"));
    try std.testing.expectEqual(ModelType.gpt56_sol, ModelType.fromName("gpt-5.6-sol xhigh"));
    try std.testing.expectEqual(ModelType.gpt56_sol, ModelType.fromName("GPT-5.6 Sol"));
    try std.testing.expectEqual(ModelType.gpt56_terra, ModelType.fromName("gpt-5.6-terra medium"));
    try std.testing.expectEqual(ModelType.gpt56_terra, ModelType.fromName("GPT-5.6 Terra"));
    try std.testing.expectEqual(ModelType.gpt56_luna, ModelType.fromName("gpt-5.6-luna"));
    try std.testing.expectEqual(ModelType.gpt56_luna, ModelType.fromName("GPT-5.6 Luna"));
    try std.testing.expectEqual(ModelType.gpt55, ModelType.fromName("GPT-5.5"));
    try std.testing.expectEqual(ModelType.gpt55, ModelType.fromName("gpt-5.5 high"));
    try std.testing.expectEqual(ModelType.gpt54, ModelType.fromName("gpt-5.4"));
    try std.testing.expectEqual(ModelType.gpt54_mini, ModelType.fromName("gpt-5.4-mini"));
    try std.testing.expectEqual(ModelType.gpt53_codex_spark, ModelType.fromName("gpt-5.3-codex-spark"));
    try std.testing.expectEqual(ModelType.codex, ModelType.fromName("gpt-5.3-codex"));
    try std.testing.expectEqual(ModelType.kimi, ModelType.fromName("kimi-code/k3"));
    try std.testing.expectEqual(ModelType.kimi, ModelType.fromName("kimi-code/kimi-for-coding"));
    try std.testing.expectEqual(ModelType.kimi, ModelType.fromName("Kimi K2"));
    try std.testing.expectEqual(ModelType.kimi, ModelType.fromName("k3[1m]"));
    try std.testing.expectEqual(ModelType.grok, ModelType.fromName("Grok 4.5"));
    try std.testing.expectEqual(ModelType.grok, ModelType.fromName("Grok Build"));
    try std.testing.expectEqual(ModelType.grok, ModelType.fromName("grok-4"));
    try std.testing.expectEqual(ModelType.grok, ModelType.fromName("grok-build"));
    try std.testing.expectEqual(ModelType.deepseek_flash, ModelType.fromName("DeepSeek-V4-Flash-0731"));
    try std.testing.expectEqual(ModelType.deepseek_flash, ModelType.fromName("deepseek-flash"));
    try std.testing.expectEqual(ModelType.deepseek_flash, ModelType.fromName("DeepSeek V4.1 Flash"));
    try std.testing.expectEqual(ModelType.deepseek_pro, ModelType.fromName("deepseek-v4-pro"));
    try std.testing.expectEqual(ModelType.deepseek_pro, ModelType.fromName("DeepSeek V4 Pro"));
    try std.testing.expectEqual(ModelType.deepseek, ModelType.fromName("deepseek-chat"));
    try std.testing.expectEqual(ModelType.deepseek, ModelType.fromName("deepseek-reasoner"));
    // Tier tokens only apply inside the DeepSeek brand branch; a Gemini Flash
    // name must not inherit the DeepSeek glyph.
    try std.testing.expectEqual(ModelType.unknown, ModelType.fromName("gemini-2.5-flash"));
    try std.testing.expectEqual(ModelType.glm, ModelType.fromName("glm-4.6"));
    try std.testing.expectEqual(ModelType.glm, ModelType.fromName("glm-4.5"));
    try std.testing.expectEqual(ModelType.glm, ModelType.fromName("glm-4.5-air"));
    try std.testing.expectEqual(ModelType.glm, ModelType.fromName("zai/glm-4.6"));
    try std.testing.expectEqual(ModelType.glm, ModelType.fromName("ChatGLM"));
    try std.testing.expectEqual(ModelType.qwen, ModelType.fromName("qwen3.8"));
    try std.testing.expectEqual(ModelType.qwen, ModelType.fromName("Qwen3.8"));
    try std.testing.expectEqual(ModelType.qwen, ModelType.fromName("qwen-3.8-coder"));
    try std.testing.expectEqual(ModelType.gemini_neon, ModelType.fromName("Gemini 4 Neon"));
    try std.testing.expectEqual(ModelType.gemini_neon, ModelType.fromName("Gemini 4 Neon (High)"));
    try std.testing.expectEqual(ModelType.gemini_neon, ModelType.fromName("gemini-4-neon"));
    try std.testing.expectEqual(ModelType.gemini_neon, ModelType.fromName("google/gemini-4-neon"));
    try std.testing.expectEqual(ModelType.gemini_carbon, ModelType.fromName("Gemini 4 Carbon"));
    try std.testing.expectEqual(ModelType.gemini_carbon, ModelType.fromName("Gemini 4 Carbon (High)"));
    try std.testing.expectEqual(ModelType.gemini_carbon, ModelType.fromName("gemini-4-carbon"));
    try std.testing.expectEqual(ModelType.gemini_carbon, ModelType.fromName("gemini-4-carbon-high"));
    try std.testing.expectEqual(ModelType.gemini_carbon, ModelType.fromName("google/gemini-4-carbon"));
    try std.testing.expectEqual(ModelType.unknown, ModelType.fromName("gemini-4-argon"));
    try std.testing.expectEqual(ModelType.unknown, ModelType.fromName("gemini-4-hydrocarbon"));
    try std.testing.expectEqual(ModelType.unknown, ModelType.fromName("Orchestrator (Carbon)"));
    try std.testing.expectEqual(ModelType.unknown, ModelType.fromName("Mystery Model"));
}

test "ModelType prefers a known stable id over a formatted display name" {
    try std.testing.expectEqual(
        ModelType.gpt_sol,
        ModelType.fromIdentity("gpt-6.1", "GPT-6 Luna high"),
    );
    try std.testing.expectEqual(
        ModelType.gpt_sol,
        ModelType.fromIdentity("gpt-6-sol", "GPT-5.6 Luna"),
    );
    try std.testing.expectEqual(
        ModelType.gpt6_luna,
        ModelType.fromIdentity("gpt-6-luna", "GPT-6 Luna"),
    );
    try std.testing.expectEqual(
        ModelType.gpt56_luna,
        ModelType.fromIdentity("gpt-5.6-luna", "GPT-5.6 Luna"),
    );
    try std.testing.expectEqual(
        ModelType.gpt56_sol,
        ModelType.fromIdentity("gpt-5.6-sol", "GPT-5.6 Sol high"),
    );
    try std.testing.expectEqual(
        ModelType.opus,
        ModelType.fromIdentity(null, "Claude Opus 4.1"),
    );
}

test "ModelType emoji representations" {
    try std.testing.expectEqualStrings("🎭", ModelType.opus.emoji());
    try std.testing.expectEqualStrings("📜", ModelType.sonnet.emoji());
    try std.testing.expectEqualStrings("🍃", ModelType.haiku.emoji());
    try std.testing.expectEqualStrings("🦊", ModelType.fable.emoji());
    try std.testing.expectEqualStrings("🔱", ModelType.mythos.emoji());
    try std.testing.expectEqualStrings("🌞", ModelType.gpt_sol.emoji());
    try std.testing.expectEqualStrings("🌕", ModelType.gpt6_luna.emoji());
    try std.testing.expectEqualStrings("☀️", ModelType.gpt56_sol.emoji());
    try std.testing.expectEqualStrings("🌍", ModelType.gpt56_terra.emoji());
    try std.testing.expectEqualStrings("🌙", ModelType.gpt56_luna.emoji());
    try std.testing.expectEqualStrings("🧠", ModelType.gpt55.emoji());
    try std.testing.expectEqualStrings("🔧", ModelType.gpt54.emoji());
    try std.testing.expectEqualStrings("⚡", ModelType.gpt54_mini.emoji());
    try std.testing.expectEqualStrings("🔮", ModelType.glm.emoji());
    try std.testing.expectEqualStrings("✨", ModelType.gpt53_codex_spark.emoji());
    try std.testing.expectEqualStrings("⌘", ModelType.codex.emoji());
    try std.testing.expectEqualStrings("🌑", ModelType.kimi.emoji());
    try std.testing.expectEqualStrings("🌌", ModelType.grok.emoji());
    try std.testing.expectEqualStrings("🐳", ModelType.deepseek.emoji());
    try std.testing.expectEqualStrings("🐳", ModelType.deepseek_pro.emoji());
    try std.testing.expectEqualStrings("🐬", ModelType.deepseek_flash.emoji());
    try std.testing.expectEqualStrings("🐉", ModelType.qwen.emoji());
    try std.testing.expectEqualStrings("💡", ModelType.gemini_neon.emoji());
    try std.testing.expectEqualStrings("💎", ModelType.gemini_carbon.emoji());
    try std.testing.expectEqualStrings("?", ModelType.unknown.emoji());
}

test "Sol and Luna retain Codex Fast support" {
    const names = [_][]const u8{
        "gpt-6.1 xhigh priority",
        "gpt-6.1-sol xhigh priority",
        "GPT-6.1 Sol high priority",
        "gpt-6-sol xhigh priority",
        "gpt-6-luna high priority",
    };
    for (names) |name| {
        const input = StatuslineInput{
            .model = .{ .display_name = name },
            .service_tier = "priority",
        };
        try std.testing.expect(ServiceTier.fast == resolveServiceTier(input).?);
    }
}

test "GPT Sol and Astra retain their glyphs across versions" {
    const cases = [_]struct { name: []const u8, glyph: []const u8 }{
        .{ .name = "gpt-6.2-sol high", .glyph = "🌞" },
        .{ .name = "GPT-6.2 Sol high", .glyph = "🌞" },
        .{ .name = "openai/gpt-7.12-sol", .glyph = "🌞" },
        .{ .name = "gpt-6-astra", .glyph = "🌠" },
        .{ .name = "GPT-6-ASTRA", .glyph = "🌠" },
        .{ .name = "gpt-6-astra xhigh priority", .glyph = "🌠" },
        .{ .name = "gpt-6.1-astra", .glyph = "🌠" },
        .{ .name = "gpt-6.2-astra", .glyph = "🌠" },
        .{ .name = "GPT-7.12 Astra high", .glyph = "🌠" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.glyph, ModelType.fromName(case.name).emoji());
        const input = StatuslineInput{
            .model = .{ .display_name = case.name },
            .service_tier = "priority",
        };
        try std.testing.expectEqual(ServiceTier.fast, resolveServiceTier(input));
    }

    try std.testing.expectEqual(ModelType.codex, ModelType.fromName("gpt-6.10-solution"));
    try std.testing.expectEqual(ModelType.codex, ModelType.fromName("gpt-7-astral"));
    try std.testing.expectEqual(ModelType.unknown, ModelType.fromName("Gemini 7 Sol"));
}

test "EffortLevel fromLabel" {
    try std.testing.expectEqual(EffortLevel.xhigh, EffortLevel.fromLabel("xhigh").?);
    try std.testing.expectEqual(EffortLevel.medium, EffortLevel.fromLabel("medium").?);
    // Producers send lowercase today; stay case-insensitive for safety
    try std.testing.expectEqual(EffortLevel.max, EffortLevel.fromLabel("MAX").?);
    // Unset-effort labels hide the badge
    try std.testing.expect(EffortLevel.fromLabel("none") == null);
    try std.testing.expect(EffortLevel.fromLabel("default") == null);
    // Exact token only — no prefix/substring matches
    try std.testing.expect(EffortLevel.fromLabel("higher") == null);
    try std.testing.expect(EffortLevel.fromLabel("") == null);
}

test "EffortLevel fromDisplayName scans Codex model-with-reasoning names" {
    try std.testing.expectEqual(EffortLevel.xhigh, EffortLevel.fromDisplayName("gpt-5.6-sol xhigh").?);
    try std.testing.expectEqual(EffortLevel.medium, EffortLevel.fromDisplayName("gpt-5.6-terra medium").?);
    // Service-tier suffix after the effort token must not confuse the scan
    try std.testing.expectEqual(EffortLevel.high, EffortLevel.fromDisplayName("gpt-5.5 high priority").?);
    // Hyphenated model parts are one token; "luna" must not match "low" etc.
    try std.testing.expect(EffortLevel.fromDisplayName("gpt-5.6-luna") == null);
    try std.testing.expect(EffortLevel.fromDisplayName("Fable 5") == null);
    // Codex renders unset effort as "default"; badge stays hidden
    try std.testing.expect(EffortLevel.fromDisplayName("gpt-5.6-sol default") == null);
    try std.testing.expect(EffortLevel.fromDisplayName("") == null);
}

test "resolveEffort prefers structured effort over display name" {
    const structured = StatuslineInput{
        .effort = .{ .level = "max" },
        .model = .{ .display_name = "gpt-5.6-sol xhigh" },
    };
    try std.testing.expectEqual(EffortLevel.max, resolveEffort(structured).?);

    const display_only = StatuslineInput{
        .model = .{ .display_name = "gpt-5.6-sol xhigh" },
    };
    try std.testing.expectEqual(EffortLevel.xhigh, resolveEffort(display_only).?);

    // Unknown structured label falls through to the display-name scan
    const unknown_structured = StatuslineInput{
        .effort = .{ .level = "experimental" },
        .model = .{ .display_name = "gpt-5.6-terra medium" },
    };
    try std.testing.expectEqual(EffortLevel.medium, resolveEffort(unknown_structured).?);

    const unsupported = StatuslineInput{ .model = .{ .display_name = "Opus" } };
    try std.testing.expect(resolveEffort(unsupported) == null);
    try std.testing.expect(resolveEffort(StatuslineInput{}) == null);

    // Antigravity CLI embeds effort inside `model.effort` while wrapping the
    // display-name label in parentheses ("Gemini 4 Carbon (High)").
    const agy_model_effort = StatuslineInput{
        .product = "antigravity",
        .model = .{
            .id = "gemini-4-carbon-high",
            .display_name = "Gemini 4 Carbon (High)",
            .effort = "high",
        },
    };
    try std.testing.expectEqual(EffortLevel.high, resolveEffort(agy_model_effort).?);
}

test "Antigravity CLI payload fields trust producer percentage, cycle_mode, and total_usd" {
    const allocator = std.testing.allocator;
    const agy_json =
        \\{
        \\  "product": "antigravity",
        \\  "session_id": "12345678-abcd-ef01-2345-6789abcdef01",
        \\  "conversation_id": "12345678-abcd-ef01-2345-6789abcdef01",
        \\  "model": {
        \\    "id": "gemini-4-carbon-high",
        \\    "display_name": "Gemini 4 Carbon (High)",
        \\    "effort": "high"
        \\  },
        \\  "context_window": {
        \\    "context_window_size": 1048576,
        \\    "used_percentage": 18.6,
        \\    "current_usage": {
        \\      "input_tokens": 170000,
        \\      "output_tokens": 5000,
        \\      "cache_creation_input_tokens": 0,
        \\      "cache_read_input_tokens": 20000
        \\    }
        \\  },
        \\  "cycle_mode": "accept-edits",
        \\  "cost": {
        \\    "total_usd": 0.4213,
        \\    "subagent_usd": 0,
        \\    "estimated": false
        \\  }
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, agy_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expect(parsed.value.isAntigravity());
    try std.testing.expectEqual(ModelType.gemini_carbon, ModelType.fromIdentity(
        parsed.value.model.?.id,
        parsed.value.model.?.display_name.?,
    ));
    try std.testing.expectEqual(EffortLevel.high, resolveEffort(parsed.value).?);

    const usage = antigravityContextUsage(parsed.value.context_window.?);
    try std.testing.expectApproxEqAbs(@as(f64, 18.6), usage.percentage, 0.001);
    try std.testing.expectEqual(@as(u64, 195_000), usage.total_tokens);

    var perm_buf: [64]u8 = undefined;
    var perm_writer = std.Io.Writer.fixed(&perm_buf);
    try std.testing.expect(try formatPermissionMode(&perm_writer, parsed.value, null));
    try std.testing.expect(std.mem.indexOf(u8, perm_writer.buffered(), "🛡") != null);
    try std.testing.expect(std.mem.indexOf(u8, perm_writer.buffered(), "edits") != null);

    var cost_buf: [64]u8 = undefined;
    var cost_writer = std.Io.Writer.fixed(&cost_buf);
    try std.testing.expect(try formatCost(parsed.value, &cost_writer));
    try std.testing.expectEqualStrings("$0.42", cost_writer.buffered());
}

test "EffortLevel meter dots heat up with effort" {
    try std.testing.expectEqualStrings("⚫", EffortLevel.minimal.meter());
    try std.testing.expectEqualStrings("⚪", EffortLevel.low.meter());
    try std.testing.expectEqualStrings("🔵", EffortLevel.medium.meter());
    try std.testing.expectEqualStrings("🟡", EffortLevel.high.meter());
    try std.testing.expectEqualStrings("🟠", EffortLevel.xhigh.meter());
    try std.testing.expectEqualStrings("🔴", EffortLevel.max.meter());
    try std.testing.expectEqualStrings("🟣", EffortLevel.ultra.meter());
}

test "formatEffort renders tier dot without ANSI escapes" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    const rendered = try formatEffort(&writer, .{ .effort = .{ .level = "high" } });
    try std.testing.expect(rendered);
    try std.testing.expectEqualStrings("🟡", writer.buffered());
}

test "formatEffort hides when effort is unavailable" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    const rendered = try formatEffort(&writer, .{});
    try std.testing.expect(!rendered);
    try std.testing.expectEqualStrings("", writer.buffered());
}

test "JSON parsing with effort payload" {
    const allocator = std.testing.allocator;

    // Claude Code shape: structured effort plus a thinking field the
    // renderer ignores (I-6 unknown-field tolerance).
    const claude_json =
        \\{
        \\  "model": { "id": "claude-fable-5", "display_name": "Fable 5" },
        \\  "effort": { "level": "xhigh" },
        \\  "thinking": { "enabled": true }
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, claude_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("xhigh", parsed.value.effort.?.level.?);
    try std.testing.expectEqual(EffortLevel.xhigh, resolveEffort(parsed.value).?);
}

test "ContextUsage color thresholds" {
    const low = ContextUsage{ .percentage = 30.0 };
    const medium = ContextUsage{ .percentage = 60.0 };
    const high = ContextUsage{ .percentage = 80.0 };
    const critical = ContextUsage{ .percentage = 95.0 };

    try std.testing.expectEqualStrings(colors.green, low.color());
    try std.testing.expectEqualStrings(colors.yellow, medium.color());
    try std.testing.expectEqualStrings(colors.orange, high.color());
    try std.testing.expectEqualStrings(colors.red, critical.color());
}

test "ContextUsage gradient color" {
    // 0% = pure green
    const zero = ContextUsage{ .percentage = 0.0 };
    const green = zero.gradientColor();
    try std.testing.expectEqual(@as(u8, 0), green.r);
    try std.testing.expectEqual(@as(u8, 255), green.g);
    try std.testing.expectEqual(@as(u8, 0), green.b);

    // 50% = yellow
    const half = ContextUsage{ .percentage = 50.0 };
    const yellow = half.gradientColor();
    try std.testing.expectEqual(@as(u8, 255), yellow.r);
    try std.testing.expectEqual(@as(u8, 255), yellow.g);
    try std.testing.expectEqual(@as(u8, 0), yellow.b);

    // 100% = red
    const full = ContextUsage{ .percentage = 100.0 };
    const red = full.gradientColor();
    try std.testing.expectEqual(@as(u8, 255), red.r);
    try std.testing.expectEqual(@as(u8, 0), red.g);
    try std.testing.expectEqual(@as(u8, 0), red.b);

    // 75% = orange-ish (halfway between yellow and red)
    const three_quarter = ContextUsage{ .percentage = 75.0 };
    const orange = three_quarter.gradientColor();
    try std.testing.expectEqual(@as(u8, 255), orange.r);
    try std.testing.expectEqual(@as(u8, 127), orange.g); // 255 * 0.5
    try std.testing.expectEqual(@as(u8, 0), orange.b);
}

test "GitStatus parsing" {
    const git_output = " M file1.txt\nA  file2.txt\n D file3.txt\n?? file4.txt\n";
    const status = GitStatus.parse(git_output);

    try std.testing.expectEqual(@as(u32, 1), status.added);
    try std.testing.expectEqual(@as(u32, 1), status.modified);
    try std.testing.expectEqual(@as(u32, 1), status.deleted);
    try std.testing.expectEqual(@as(u32, 1), status.untracked);
    try std.testing.expect(!status.isEmpty());
}

test "GitStatus empty" {
    const empty_status = GitStatus{};
    try std.testing.expect(empty_status.isEmpty());
}

test "formatPath basic functionality" {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    try formatPath(&writer, "/tmp/test/project", "");
    try std.testing.expectEqualStrings("/tmp/test/project", writer.buffered());
}

test "JSON parsing with fixture data" {
    const allocator = std.testing.allocator;

    const opus_json =
        \\{
        \\  "hook_event_name": "Status",
        \\  "session_id": "test123",
        \\  "model": {
        \\    "id": "claude-opus-4-1",
        \\    "display_name": "Opus"
        \\  },
        \\  "workspace": {
        \\    "current_dir": "/Users/allen/test"
        \\  }
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, opus_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("Opus", parsed.value.model.?.display_name.?);
    try std.testing.expectEqualStrings("/Users/allen/test", parsed.value.workspace.?.current_dir.?);
    try std.testing.expectEqualStrings("test123", parsed.value.session_id.?);
}

test "JSON parsing with minimal data" {
    const allocator = std.testing.allocator;

    const minimal_json =
        \\{
        \\  "workspace": {
        \\    "current_dir": "/tmp"
        \\  }
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, minimal_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("/tmp", parsed.value.workspace.?.current_dir.?);
    try std.testing.expect(parsed.value.model == null);
    try std.testing.expect(parsed.value.session_id == null);
}

test "abbreviateSegment function" {
    const allocator = std.testing.allocator;

    {
        const result = try abbreviateSegment(allocator, "0xbigboss");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("0xb", result);
    }

    {
        const result = try abbreviateSegment(allocator, "canton-network");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("c-n", result);
    }

    {
        const result = try abbreviateSegment(allocator, "decentralized-canton-sync");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("d-c-s", result);
    }

    {
        const result = try abbreviateSegment(allocator, "short");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("short", result);
    }

    {
        const result = try abbreviateSegment(allocator, "api");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("api", result);
    }
}

test "abbreviateBranch with Linear issue format" {
    const allocator = std.testing.allocator;

    // Linear issue: SEND-77-description -> SEND-77
    {
        const result = try abbreviateBranch(allocator, "SEND-77-dapp-api-controller");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("SEND-77", result);
    }

    // Linear issue: ENG-1234-some-feature -> ENG-1234
    {
        const result = try abbreviateBranch(allocator, "ENG-1234-some-feature");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("ENG-1234", result);
    }

    // Just the issue number, no description
    {
        const result = try abbreviateBranch(allocator, "PROJ-42");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("PROJ-42", result);
    }

    // Not a Linear issue - falls back to segment abbreviation
    {
        const result = try abbreviateBranch(allocator, "feature-branch-name");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("f-b-n", result);
    }

    // Main/master branches stay as-is
    {
        const result = try abbreviateBranch(allocator, "main");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("main", result);
    }

    // Lowercase prefix - not Linear format, falls back to segment abbreviation
    // Short segments (<=3 chars) stay as-is
    {
        const result = try abbreviateBranch(allocator, "fix-123-bug");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("fix-123-bug", result);
    }

    // Longer segments get abbreviated
    {
        const result = try abbreviateBranch(allocator, "feature-authentication-flow");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("f-a-f", result);
    }
}

test "getLastPathSegment function" {
    // Basic path
    try std.testing.expectEqualStrings("project", getLastPathSegment("/home/user/project"));

    // Path with trailing slash
    try std.testing.expectEqualStrings("project", getLastPathSegment("/home/user/project/"));

    // Single segment
    try std.testing.expectEqualStrings("project", getLastPathSegment("project"));

    // Root
    try std.testing.expectEqualStrings("", getLastPathSegment("/"));

    // Empty
    try std.testing.expectEqualStrings("", getLastPathSegment(""));
}

test "formatPathShort with long path" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    try formatPathShort(allocator, &writer, "/Users/test/0xbigboss/canton-network/canton-foundation/decentralized-canton-sync/token-standard", "", 0, .full);

    const result = writer.buffered();
    try std.testing.expect(result.len < 50);
    try std.testing.expect(std.mem.indexOf(u8, result, "token-standard") != null);
}

test "formatPathShort with short path" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    try formatPathShort(allocator, &writer, "/home/user/project", "", 0, .full);
    try std.testing.expectEqualStrings("/home/user/project", writer.buffered());
}

test "formatPathShort with highlighted last segment" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    try formatPathShort(allocator, &writer, "/home/user/feature-branch", "", 1, .full);
    const result = writer.buffered();
    // Should contain green color code before "feature-branch"
    try std.testing.expect(std.mem.indexOf(u8, result, colors.green) != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "feature-branch") != null);
}

test "formatPathShort drops worktree plumbing segments" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    // Real layout: <repo>.worktrees/.bare/.claude/worktrees/<leaf>
    // The .bare/.claude/worktrees run coalesces into a single ellipsis
    try formatPathShort(allocator, &writer, "/Users/test/0xsend/canton-monorepo.worktrees/.bare/.claude/worktrees/prf-onboarding-hardening", "", 0, .full);
    try std.testing.expectEqualStrings("/U/t/0xs/c-m/…/prf-onboarding-hardening", writer.buffered());
}

test "formatPathShort caps segment depth" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    // 7 real segments, no plumbing: middles drop oldest-first to the cap,
    // keeping the first segment as anchor
    try formatPathShort(allocator, &writer, "/Users/test/0xbigboss/canton-network/canton-foundation/decentralized-canton-sync/token-standard", "", 0, .full);
    try std.testing.expectEqualStrings("/U/…/c-n/c-f/d-c-s/token-standard", writer.buffered());
}

test "formatPathShort highlights branch-covered tail segments" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    // Branch "bb/720-testnet-enablement" covers the last two segments; both
    // render full and green (no abbreviation of the branch display)
    try formatPathShort(allocator, &writer, "/Users/test/canton-data-api.worktrees/bb/720-testnet-enablement", "", 2, .full);
    const result = writer.buffered();
    const expected = "/U/t/c-d-a/" ++ colors.green ++ "bb" ++ colors.cyan ++ "/" ++ colors.green ++ "720-testnet-enablement" ++ colors.cyan;
    try std.testing.expectEqualStrings(expected, result);
}

test "formatPathShort fish-style middles" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    // Deep paths crush every middle to one char per part; leaf stays full
    try formatPathShort(allocator, &writer, "/0xbigboss/0xsend/some-repo/sub/leaf-dir", "", 0, .full);
    try std.testing.expectEqualStrings("/0xb/0xs/s-r/s/leaf-dir", writer.buffered());
}

test "fishSegment function" {
    const allocator = std.testing.allocator;

    {
        const result = try fishSegment(allocator, "code");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("c", result);
    }

    {
        const result = try fishSegment(allocator, "claude-code");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("c-c", result);
    }

    // 0x prefix keeps three chars for recognizability
    {
        const result = try fishSegment(allocator, "0xbigboss");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("0xb", result);
    }

    {
        const result = try fishSegment(allocator, "0xsend");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("0xs", result);
    }

    // Leading punctuation stays attached to the first letter
    {
        const result = try fishSegment(allocator, "_work");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("_w", result);
    }

    {
        const result = try fishSegment(allocator, ".config");
        defer allocator.free(result);
        try std.testing.expectEqualStrings(".c", result);
    }

    // Dot is not a separator: suffix noise like ".worktrees" drops away
    {
        const result = try fishSegment(allocator, "canton-monorepo.worktrees");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("c-m", result);
    }

    // Degenerate all-separator segment passes through rather than vanishing
    {
        const result = try fishSegment(allocator, "_");
        defer allocator.free(result);
        try std.testing.expectEqualStrings("_", result);
    }
}

test "branchPathMatch" {
    // Exact leaf match
    try std.testing.expectEqual(@as(usize, 1), branchPathMatch("main", "/home/user/main"));

    // Slash-aware: branch covers trailing segments
    try std.testing.expectEqual(@as(usize, 2), branchPathMatch("bb/720-testnet-enablement", "/u/r/bb/720-testnet-enablement"));

    // Prefix-dropped worktree dir: branch ends with leaf at '-' boundary
    try std.testing.expectEqual(@as(usize, 1), branchPathMatch("worktree-prf-onboarding-hardening", "/u/r/prf-onboarding-hardening"));

    // No match: unrelated branch
    try std.testing.expectEqual(@as(usize, 0), branchPathMatch("main", "/u/r/send-connect"));

    // No match: slash parts diverge
    try std.testing.expectEqual(@as(usize, 0), branchPathMatch("feature/x", "/u/feature/y"));

    // Suffix without separator boundary is not a match
    try std.testing.expectEqual(@as(usize, 0), branchPathMatch("xprf-onboarding", "/u/prf-onboarding"));

    // Trailing slash on path is tolerated
    try std.testing.expectEqual(@as(usize, 1), branchPathMatch("main", "/home/user/main/"));

    // Empty inputs
    try std.testing.expectEqual(@as(usize, 0), branchPathMatch("", "/u/r/x"));
    try std.testing.expectEqual(@as(usize, 0), branchPathMatch("main", ""));
}

test "dedupeZmxSession" {
    // Leaf at end: keep the prefix
    try std.testing.expectEqualStrings("cm", dedupeZmxSession("cm-prf-onboarding-hardening", "prf-onboarding-hardening"));

    // Leaf at start: keep the unique tail (disambiguates multiple sessions)
    try std.testing.expectEqualStrings("dbe1-0", dedupeZmxSession("send-connect-dbe1-0", "send-connect"));

    // Whole name is the leaf: nothing left
    try std.testing.expectEqualStrings("", dedupeZmxSession("send-connect", "send-connect"));

    // Boundary required: "send-connector" must not match leaf "send-connect"
    try std.testing.expectEqualStrings("send-connector-x", dedupeZmxSession("send-connector-x", "send-connect"));

    // Unrelated session name passes through
    try std.testing.expectEqualStrings("other-session", dedupeZmxSession("other-session", "send-connect"));

    // Empty leaf passes through
    try std.testing.expectEqualStrings("any-session", dedupeZmxSession("any-session", ""));
}

test "truncateUtf8" {
    try std.testing.expectEqualStrings("short", truncateUtf8("short", 16));
    try std.testing.expectEqualStrings("exactly-16-chars", truncateUtf8("exactly-16-chars", 16));
    try std.testing.expectEqualStrings("abcde", truncateUtf8("abcdefgh", 5));
    // Multibyte: "héllo" is h(1) é(2) l l o — cutting at byte 2 would split é
    try std.testing.expectEqualStrings("h", truncateUtf8("héllo", 2));
}

test "shortHostname strips domain" {
    try std.testing.expectEqualStrings("aem5", shortHostname("aem5.local"));
    try std.testing.expectEqualStrings("host", shortHostname("host.lan.example.com"));
    // No dot: passes through unchanged
    try std.testing.expectEqualStrings("build-7", shortHostname("build-7"));
    try std.testing.expectEqualStrings("", shortHostname(""));
    // Leading dot: nothing before it
    try std.testing.expectEqualStrings("", shortHostname(".local"));
}

test "writeLocationPrefix" {
    var buf: [256]u8 = undefined;

    // host + session: host cyan, /session and @ gray, path-bound reset
    {
        var writer = std.Io.Writer.fixed(&buf);
        try writeLocationPrefix(&writer, "aem5", "sox-1", false);
        try std.testing.expectEqualStrings(
            colors.cyan ++ "aem5" ++ colors.gray ++ "/sox-1" ++ colors.gray ++ "@" ++ colors.reset,
            writer.buffered(),
        );
    }

    // host only (session collapsed by leaf-dedupe): host@ with no slash
    {
        var writer = std.Io.Writer.fixed(&buf);
        try writeLocationPrefix(&writer, "aem5", "", false);
        try std.testing.expectEqualStrings(
            colors.cyan ++ "aem5" ++ colors.gray ++ "@" ++ colors.reset,
            writer.buffered(),
        );
    }

    // session only (hostname unavailable): no leading slash before the session
    {
        var writer = std.Io.Writer.fixed(&buf);
        try writeLocationPrefix(&writer, "", "sox-1", false);
        try std.testing.expectEqualStrings(
            colors.gray ++ "sox-1" ++ colors.gray ++ "@" ++ colors.reset,
            writer.buffered(),
        );
    }

    // truncated session gets a trailing ellipsis (no extra color reissue)
    {
        var writer = std.Io.Writer.fixed(&buf);
        try writeLocationPrefix(&writer, "aem5", "verylongsession", true);
        try std.testing.expectEqualStrings(
            colors.cyan ++ "aem5" ++ colors.gray ++ "/verylongsession" ++ "…" ++ colors.gray ++ "@" ++ colors.reset,
            writer.buffered(),
        );
    }

    // neither host nor session: emits nothing
    {
        var writer = std.Io.Writer.fixed(&buf);
        try writeLocationPrefix(&writer, "", "", false);
        try std.testing.expectEqualStrings("", writer.buffered());
    }
}

test "calculateContextUsageFromApi with API values" {
    // Keep the token-derived fallback covered even when producers provide a direct percentage.
    // See: https://github.com/anthropics/claude-code/issues/13783
    // Ceiling = 200000 - 20000 - 13000 = 167000.
    // Test with 50% usage: 83500 % 167000 = 83500, 83500/167000 = 50%
    const input_50 = StatuslineInput{
        .context_window = .{
            .total_input_tokens = 43500,
            .total_output_tokens = 40000,
            .context_window_size = 200000,
        },
    };
    const usage_50 = calculateContextUsageFromApi(input_50, .{});
    try std.testing.expectEqual(@as(f64, 50.0), usage_50.percentage);

    // Test modulus wrap: 250500 tokens (1.5x the ceiling) should also be 50%
    // 250500 % 167000 = 83500, 83500/167000 = 50%
    const input_wrap = StatuslineInput{
        .context_window = .{
            .total_input_tokens = 130500,
            .total_output_tokens = 120000,
            .context_window_size = 200000,
        },
    };
    const usage_wrap = calculateContextUsageFromApi(input_wrap, .{});
    try std.testing.expectEqual(@as(f64, 50.0), usage_wrap.percentage);

    // Test with missing context_window
    const input_empty = StatuslineInput{};
    const usage_empty = calculateContextUsageFromApi(input_empty, .{});
    try std.testing.expectEqual(@as(f64, 0.0), usage_empty.percentage);

    // Test with zero context window size
    const input_zero = StatuslineInput{
        .context_window = .{
            .total_input_tokens = 1000,
            .total_output_tokens = 1000,
            .context_window_size = 0,
        },
    };
    const usage_zero = calculateContextUsageFromApi(input_zero, .{});
    try std.testing.expectEqual(@as(f64, 0.0), usage_zero.percentage);

    // A window smaller than the client's own reserve leaves no ceiling to divide
    // by. Report nothing rather than pinning the gauge full.
    const input_under_reserve = StatuslineInput{
        .context_window = .{
            .total_input_tokens = 1000,
            .total_output_tokens = 1000,
            .context_window_size = 30000,
        },
    };
    const usage_under_reserve = calculateContextUsageFromApi(input_under_reserve, .{});
    try std.testing.expectEqual(@as(f64, 0.0), usage_under_reserve.percentage);
}

test "calculateContextUsage returns zero with no transcript" {
    const allocator = std.testing.allocator;
    const usage = try calculateContextUsage(allocator, std.testing.io, null, 200000, .{});
    try std.testing.expectEqual(@as(f64, 0.0), usage.percentage);
}

test "formatCost function with rounding" {
    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    // Test < $1: shows 2 decimals
    const input_low = StatuslineInput{
        .cost = .{ .total_cost_usd = 0.45 },
    };
    _ = try formatCost(input_low, &writer);
    try std.testing.expectEqualStrings("$0.45", writer.buffered());

    // Test $1-$10: shows 1 decimal
    writer = std.Io.Writer.fixed(&buf);
    const input_mid = StatuslineInput{
        .cost = .{ .total_cost_usd = 5.67 },
    };
    _ = try formatCost(input_mid, &writer);
    try std.testing.expectEqualStrings("$5.7", writer.buffered());

    // Test >= $10: rounds to whole dollars
    writer = std.Io.Writer.fixed(&buf);
    const input_high = StatuslineInput{
        .cost = .{ .total_cost_usd = 54.16 },
    };
    _ = try formatCost(input_high, &writer);
    try std.testing.expectEqualStrings("$54", writer.buffered());

    // Test negligible cost returns false
    writer = std.Io.Writer.fixed(&buf);
    const input_negligible = StatuslineInput{
        .cost = .{ .total_cost_usd = 0.0001 },
    };
    const result_negligible = try formatCost(input_negligible, &writer);
    try std.testing.expect(!result_negligible);

    // Test no cost returns false
    writer = std.Io.Writer.fixed(&buf);
    const input_no_cost = StatuslineInput{};
    const result_no_cost = try formatCost(input_no_cost, &writer);
    try std.testing.expect(!result_no_cost);
}

test "formatLinesChanged function" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    // Test with both added and removed
    const input_both = StatuslineInput{
        .cost = .{
            .total_lines_added = 150,
            .total_lines_removed = 25,
        },
    };
    const result = try formatLinesChanged(input_both, &writer);
    try std.testing.expect(result);
    // Should contain +150 and -25 with color codes
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "+150") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "-25") != null);

    // Test with zeros
    writer = std.Io.Writer.fixed(&buf);
    const input_zeros = StatuslineInput{
        .cost = .{
            .total_lines_added = 0,
            .total_lines_removed = 0,
        },
    };
    const result_zeros = try formatLinesChanged(input_zeros, &writer);
    try std.testing.expect(!result_zeros);

    // Test with no cost
    writer = std.Io.Writer.fixed(&buf);
    const input_no_cost = StatuslineInput{};
    const result_no_cost = try formatLinesChanged(input_no_cost, &writer);
    try std.testing.expect(!result_no_cost);
}

test "JSON parsing with auto_compact field" {
    const allocator = std.testing.allocator;

    const json_with_auto_compact =
        \\{
        \\  "hook_event_name": "Status",
        \\  "session_id": "pi-1",
        \\  "model": {
        \\    "id": "DeepSeek-V4-Flash-0731",
        \\    "display_name": "DeepSeek-V4-Flash-0731"
        \\  },
        \\  "context_window": {
        \\    "context_window_size": 512000,
        \\    "used_percentage": 1.8
        \\  },
        \\  "auto_compact": {
        \\    "enabled": true,
        \\    "window": 495616
        \\  }
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, json_with_auto_compact, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqual(true, parsed.value.auto_compact.?.enabled.?);
    try std.testing.expectEqual(@as(i64, 495616), parsed.value.auto_compact.?.window.?);
}

test "payload auto_compact window positions the Claude-shape ceiling" {
    // A payload-declared window acts as the gauge ceiling for totals-shaped
    // producers, exactly as env/settings do for Claude Code — and must win
    // over any ~/.claude settings on the host.
    const ceiling = ContextCeiling{ .auto_compact_window = 495616 };
    const ctx = ContextWindow{
        .context_window_size = 512000,
        .current_usage = .{
            .input_tokens = 400000,
            .output_tokens = 0,
            .cache_creation_input_tokens = 0,
            .cache_read_input_tokens = 0,
        },
    };

    const usage = contextUsageFromPayload(ctx, ceiling) orelse
        return error.TestFailedMissingUsage;
    // 400000 tokens against ceiling 495616 - 33000 reserve = 462616 → ~86.5%.
    // Against the raw 512000 window it would read ~78.1%, proving the window
    // is in force.
    try std.testing.expectApproxEqAbs(@as(f64, 86.5), usage.percentage, 1.0);
}

const kimi_json =
    \\{
    \\  "model": "K3",
    \\  "cwd": "/work/kimi-code",
    \\  "gitBranch": "main",
    \\  "permissionMode": "auto",
    \\  "planMode": false,
    \\  "contextUsage": 0.25,
    \\  "contextTokens": 262144,
    \\  "maxContextTokens": 1048576,
    \\  "sessionId": "kimi-e2e",
    \\  "version": "0.35.0"
    \\}
;

test "kimi payload translates onto the normalized input" {
    const allocator = std.testing.allocator;
    const parsed = try json.parseFromSlice(KimiStatuslineInput, allocator, kimi_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const input = inputFromKimi(parsed.value);
    try std.testing.expectEqualStrings("/work/kimi-code", input.workspace.?.current_dir.?);
    try std.testing.expectEqualStrings("K3", input.model.?.display_name.?);
    try std.testing.expectEqual(ModelType.kimi, ModelType.fromName(input.model.?.display_name.?));
    try std.testing.expectEqualStrings("kimi-e2e", input.session_id.?);
    try std.testing.expectEqualStrings("0.35.0", input.version.?);
    try std.testing.expectEqualStrings("auto", input.permission_mode.?);

    // Token pair maps to the Codex shape: the producer's percentage is
    // trusted verbatim (no Claude reserve re-base) and the total rides along
    // for the debug readout. 262144/1048576 = 25%.
    const ctx = input.context_window.?;
    try std.testing.expect(ctx.current_usage.?.isCodexShape());
    try std.testing.expectEqual(@as(i64, 262144), ctx.current_usage.?.totalTokens());
    try std.testing.expectEqual(@as(i64, 1048576), ctx.context_window_size.?);
    const usage = contextUsageFromPayload(ctx, ContextCeiling{}) orelse
        return error.TestFailedMissingUsage;
    try std.testing.expectApproxEqAbs(@as(f64, 25.0), usage.percentage, 0.01);
    try std.testing.expectEqual(@as(u64, 262144), usage.total_tokens);
}

test "kimi planMode wins over permissionMode" {
    const input = inputFromKimi(.{ .planMode = true, .permissionMode = "auto" });
    try std.testing.expectEqualStrings("plan", input.permission_mode.?);
}

test "kimi contextUsage fraction is the percentage fallback" {
    // No token pair: contextUsage 0..1 reads as a fraction of the window.
    const input = inputFromKimi(.{ .contextUsage = 0.4 });
    const ctx = input.context_window.?;
    try std.testing.expect(ctx.current_usage == null);
    const usage = contextUsageFromPayload(ctx, ContextCeiling{}) orelse
        return error.TestFailedMissingUsage;
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), usage.percentage, 0.01);
}

test "kimi detection honors env and payload shape" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();

    try std.testing.expect(isKimiPayload(&map, kimi_json));
    try std.testing.expect(!isKimiPayload(&map, "{\"model\":{\"id\":\"x\"}}"));
    try map.put("KIMI_CODE_STATUS_LINE", "1");
    try std.testing.expect(isKimiPayload(&map, "{}"));
}

test "JSON parsing with full API structure" {
    const allocator = std.testing.allocator;

    const full_json =
        \\{
        \\  "hook_event_name": "Status",
        \\  "session_id": "abc123",
        \\  "model": {
        \\    "id": "claude-opus-4-1",
        \\    "display_name": "Opus"
        \\  },
        \\  "workspace": {
        \\    "current_dir": "/test/project",
        \\    "project_dir": "/test"
        \\  },
        \\  "version": "1.0.80",
        \\  "context_window": {
        \\    "total_input_tokens": 15234,
        \\    "total_output_tokens": 4521,
        \\    "context_window_size": 200000
        \\  },
        \\  "cost": {
        \\    "total_cost_usd": 0.01234,
        \\    "total_duration_ms": 45000,
        \\    "total_api_duration_ms": 2300,
        \\    "total_lines_added": 156,
        \\    "total_lines_removed": 23
        \\  }
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, full_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    // Check model
    try std.testing.expectEqualStrings("Opus", parsed.value.model.?.display_name.?);
    try std.testing.expectEqualStrings("claude-opus-4-1", parsed.value.model.?.id.?);

    // Check workspace
    try std.testing.expectEqualStrings("/test/project", parsed.value.workspace.?.current_dir.?);
    try std.testing.expectEqualStrings("/test", parsed.value.workspace.?.project_dir.?);

    // Check context_window
    try std.testing.expectEqual(@as(i64, 15234), parsed.value.context_window.?.total_input_tokens.?);
    try std.testing.expectEqual(@as(i64, 4521), parsed.value.context_window.?.total_output_tokens.?);
    try std.testing.expectEqual(@as(i64, 200000), parsed.value.context_window.?.context_window_size.?);

    // Check cost
    try std.testing.expect(parsed.value.cost.?.total_cost_usd.? > 0.01);
    try std.testing.expectEqual(@as(i64, 45000), parsed.value.cost.?.total_duration_ms.?);
    try std.testing.expectEqual(@as(i64, 156), parsed.value.cost.?.total_lines_added.?);
    try std.testing.expectEqual(@as(i64, 23), parsed.value.cost.?.total_lines_removed.?);
}

test "JSON parsing with current_usage field" {
    const allocator = std.testing.allocator;

    const json_with_usage =
        \\{
        \\  "hook_event_name": "Status",
        \\  "session_id": "abc123",
        \\  "model": {
        \\    "id": "claude-opus-4-1",
        \\    "display_name": "Opus"
        \\  },
        \\  "workspace": {
        \\    "current_dir": "/test/project"
        \\  },
        \\  "context_window": {
        \\    "context_window_size": 200000,
        \\    "current_usage": {
        \\      "input_tokens": 100,
        \\      "output_tokens": 50,
        \\      "cache_creation_input_tokens": 500,
        \\      "cache_read_input_tokens": 67000
        \\    }
        \\  },
        \\  "version": "2.0.70"
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, json_with_usage, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    // Check current_usage is parsed correctly
    try std.testing.expect(parsed.value.context_window != null);
    try std.testing.expect(parsed.value.context_window.?.current_usage != null);

    const cur = parsed.value.context_window.?.current_usage.?;
    try std.testing.expectEqual(@as(i64, 100), cur.input_tokens.?);
    try std.testing.expectEqual(@as(i64, 50), cur.output_tokens.?);
    try std.testing.expectEqual(@as(i64, 500), cur.cache_creation_input_tokens.?);
    try std.testing.expectEqual(@as(i64, 67000), cur.cache_read_input_tokens.?);

    // Total should be 67650
    try std.testing.expectEqual(@as(i64, 67650), cur.totalTokens());

    // Verify percentage calculation: 67650 / (200000 - 33000) = 40.5%
    const pct = percentageOfCeiling(
        @floatFromInt(cur.totalTokens()),
        (ContextCeiling{}).tokens(200_000.0),
    );
    try std.testing.expectApproxEqAbs(@as(f64, 40.5), pct, 0.1);
}

test "a Codex total is authoritative and never summed" {
    // Codex maps cache_read_input_tokens := usage.cached_input_tokens, which is
    // a SUBSET of its input_tokens (OpenAI semantics — the fork's
    // non_cached_input() is input_tokens - cached_input()). Summing the four
    // fields therefore counts every cached token twice: 185000 instead of the
    // 105000 Codex ships in total_tokens. Claude Code's components are disjoint
    // and carry no total, so only it is summed.
    const codex = CurrentUsage{
        .input_tokens = 100_000,
        .output_tokens = 5_000,
        .cache_read_input_tokens = 80_000,
        .cache_creation_input_tokens = 0,
        .total_tokens = 105_000,
    };
    try std.testing.expectEqual(@as(i64, 105_000), codex.totalTokens());

    const claude = CurrentUsage{
        .input_tokens = 2,
        .output_tokens = 246,
        .cache_creation_input_tokens = 863,
        .cache_read_input_tokens = 230_724,
    };
    try std.testing.expectEqual(@as(i64, 231_835), claude.totalTokens());
}

test "Codex keeps its own reserve model instead of inheriting Claude's" {
    // Codex reserves BASELINE_TOKENS = 12000 from BOTH the window and the used
    // count, then reports the result: with a 372000 window and 105000 tokens,
    // remaining = (360000 - 93000) / 360000 = 74%, so used = 26%. Claude's 33k
    // auto-compact reserve is a different model on a different denominator, and
    // applying it here would read 31% against a 339000 ceiling.
    const codex = ContextWindow{
        .context_window_size = 372_000,
        .used_percentage = 26.0,
        .current_usage = .{
            .input_tokens = 100_000,
            .output_tokens = 5_000,
            .cache_read_input_tokens = 80_000,
            .total_tokens = 105_000,
        },
    };
    const usage = contextUsageFromPayload(codex, .{}).?;
    try std.testing.expectApproxEqAbs(@as(f64, 26.0), usage.percentage, 0.001);
    try std.testing.expectEqual(@as(u64, 105_000), usage.total_tokens);

    // A resolved Claude window on the same host must not leak into it.
    const with_claude_window = contextUsageFromPayload(codex, .{ .auto_compact_window = 400_000 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 26.0), with_claude_window.percentage, 0.001);
}

test "a percentage-only producer is trusted verbatim" {
    // REQ-SL-052: Codex sends used_percentage with no current_usage. It has no
    // auto-compact reserve to account for, so its figure already answers "how
    // full am I" — including on a host where a Claude window happens to resolve.
    const codex = ContextWindow{ .context_window_size = 272_000, .used_percentage = 52.0 };
    try std.testing.expectApproxEqAbs(
        @as(f64, 52.0),
        contextUsageFromPayload(codex, .{}).?.percentage,
        0.001,
    );
    try std.testing.expectApproxEqAbs(
        @as(f64, 52.0),
        contextUsageFromPayload(codex, .{ .auto_compact_window = 400_000 }).?.percentage,
        0.001,
    );
    // Out-of-range figures still clamp.
    const over = ContextWindow{ .context_window_size = 272_000, .used_percentage = 140.0 };
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), contextUsageFromPayload(over, .{}).?.percentage, 0.001);
    const under = ContextWindow{ .context_window_size = 272_000, .used_percentage = -5.0 };
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), contextUsageFromPayload(under, .{}).?.percentage, 0.001);
}

test "token counts beat a producer percentage measured against the raw window" {
    // The live payload behind this fix: Claude Code reports 30% because it
    // divides 303100 by the model's full 1M window, subtracting none of the
    // auto-compact reserve. Auto-compact actually fires at 367000, so the true
    // position is 82.6%. Trusting the producer would under-read by 52 points;
    // the superseded 0.775 fraction over-read it to 97.8%.
    const live = ContextWindow{
        .context_window_size = 1_000_000,
        .used_percentage = 30.0,
        .current_usage = .{ .input_tokens = 3_100, .cache_read_input_tokens = 300_000 },
    };
    const usage = contextUsageFromPayload(live, .{ .auto_compact_window = 400_000 }).?;
    try std.testing.expectEqual(@as(u64, 303_100), usage.total_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 82.59), usage.percentage, 0.01);
}

test "token counts win with no configured window too" {
    // Even unconfigured, the producer's percentage divides by the raw model
    // window: 167000 of a 200k window is full, but it would report 84%.
    const at_ceiling = ContextWindow{
        .context_window_size = 200_000,
        .used_percentage = 84.0,
        .current_usage = .{ .input_tokens = 167_000 },
    };
    try std.testing.expectApproxEqAbs(
        @as(f64, 100.0),
        contextUsageFromPayload(at_ceiling, .{}).?.percentage,
        0.001,
    );
}

test "a payload with neither source falls through to the transcript scan" {
    const empty = ContextWindow{ .context_window_size = 200_000 };
    try std.testing.expect(contextUsageFromPayload(empty, .{}) == null);
}

test "configured window prefers exact token counts over a rounded percentage" {
    // used_percentage arrives rounded to whole percent — +/-5000 tokens on a 1M
    // window. current_usage from the captured 2026-07-30 payload totals 231835,
    // which against the 267000 ceiling is 86.83%. The rounded 23% figure implies
    // 230000, a 1835-token gap; that is why token counts win when both exist.
    const cur = CurrentUsage{
        .input_tokens = 2,
        .output_tokens = 246,
        .cache_creation_input_tokens = 863,
        .cache_read_input_tokens = 230724,
    };
    try std.testing.expectEqual(@as(i64, 231835), @as(i64, @intCast(cur.totalTokens())));

    const effective = (ContextCeiling{ .auto_compact_window = 300_000 }).tokens(1_000_000.0);
    try std.testing.expectApproxEqAbs(@as(f64, 267000.0), effective, 0.001);

    const pct = percentageOfCeiling(@floatFromInt(cur.totalTokens()), effective);
    try std.testing.expectApproxEqAbs(@as(f64, 86.83), pct, 0.01);
}

test "CLI flags resolve to their run modes" {
    try std.testing.expectEqual(RunMode.version, cliFlagMode("--version").?);
    try std.testing.expectEqual(RunMode.version, cliFlagMode("-V").?);
    try std.testing.expectEqual(RunMode.help, cliFlagMode("--help").?);
    try std.testing.expectEqual(RunMode.help, cliFlagMode("-h").?);
}

test "CLI flag parsing ignores render-mode arguments" {
    // These must stay unclaimed or they would short-circuit a real render.
    try std.testing.expect(cliFlagMode("--debug") == null);
    try std.testing.expect(cliFlagMode("activity-hook") == null);
    try std.testing.expect(cliFlagMode("Stop") == null);
    try std.testing.expect(cliFlagMode("subagents") == null);
    try std.testing.expect(cliFlagMode("") == null);
}

const SubagentRowLine = struct { id: []const u8, content: []const u8 };

/// Run the subagent renderer and parse every emitted line back as JSON, so
/// each test asserts what Claude Code would read rather than raw bytes.
fn renderSubagentRowsForTest(arena: Allocator, input_json: []const u8) ![]const SubagentRowLine {
    var output: std.Io.Writer.Allocating = .init(arena);
    try writeSubagentRows(arena, &output.writer, input_json, .{});
    const written = output.written();
    if (written.len > 0) try std.testing.expectEqual(@as(u8, '\n'), written[written.len - 1]);

    var lines: std.ArrayList(SubagentRowLine) = .empty;
    var it = std.mem.splitScalar(u8, written, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try lines.append(arena, try json.parseFromSliceLeaky(SubagentRowLine, arena, line, .{}));
    }
    return lines.items;
}

test "subagent rows show each task's resolved model with the main line's glyphs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try renderSubagentRowsForTest(arena,
        \\{"session_id":"s","columns":120,"tasks":[
        \\ {"id":"a1","type":"local_agent","agentType":"Explore","status":"running",
        \\  "description":"Find config","label":"Reading build.zig","startTime":1,
        \\  "model":"claude-haiku-4-5","effort":"high","contextWindowSize":200000,
        \\  "tokenCount":83500,"tokenSamples":[1,2],"cwd":"/tmp"},
        \\ {"id":"a2","name":"reviewer","agentType":"code-reviewer","status":"running",
        \\  "description":"Review diff","label":"Review diff","startTime":2,
        \\  "model":"claude-opus-5-5","tokenCount":0,"tokenSamples":[],"cwd":"/tmp"},
        \\ {"id":"a3","name":"carbon","agentType":"general-purpose","status":"running",
        \\  "description":"Check glyph","label":"Check glyph","startTime":3,
        \\  "model":"gemini-4-carbon-high","effort":"high","tokenCount":0,"tokenSamples":[],"cwd":"/tmp"}
        \\]}
    );
    try std.testing.expectEqual(@as(usize, 3), rows.len);

    try std.testing.expectEqualStrings("a1", rows[0].id);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].content, "🍃🟡 Explore") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].content, "Reading build.zig") != null);
    // 83500 of a 200000 window is half the 167000-token auto-compact ceiling:
    // two full cells and an empty remainder.
    try std.testing.expect(std.mem.indexOf(u8, rows[0].content, "██▌  ") != null);

    // A name wins over the agent type, and a row with no window has no gauge.
    try std.testing.expectEqualStrings("a2", rows[1].id);
    try std.testing.expect(std.mem.startsWith(u8, rows[1].content, "🎭 reviewer"));
    try std.testing.expect(std.mem.indexOf(u8, rows[1].content, "code-reviewer") == null);

    // Gemini 4 Carbon renders its dedicated glyph and effort dial.
    try std.testing.expectEqualStrings("a3", rows[2].id);
    try std.testing.expect(std.mem.startsWith(u8, rows[2].content, "💎🟡 carbon"));
}

test "subagent rows hold a pending marker until the model resolves" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try renderSubagentRowsForTest(arena,
        \\{"tasks":[
        \\ {"id":"p","agentType":"general-purpose","description":"Plan it","tokenCount":0},
        \\ {"id":"u","agentType":"general-purpose","description":"Odd model","model":"mystery-1",
        \\  "effort":4096,"contextWindowSize":100000,"tokenCount":5000}
        \\]}
    );
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(std.mem.startsWith(u8, rows[0].content, subagent_model_pending ++ " general-purpose"));
    // An unrecognized resolved model is `?`, not the pending marker; a numeric
    // effort budget has no tier and shows no dial.
    try std.testing.expect(std.mem.indexOf(u8, rows[1].content, "? general-purpose") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[1].content, "⋯") == null);
}

test "subagent rows skip tasks they cannot address and degrade on bad payloads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try renderSubagentRowsForTest(arena,
        \\{"tasks":[{"description":"no id"},{"id":7},{"id":"bad","model":12},{"id":"ok","model":"claude-sonnet-5"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("ok", rows[0].id);
    try std.testing.expectEqualStrings("📜", rows[0].content);

    try std.testing.expectEqual(@as(usize, 0), (try renderSubagentRowsForTest(arena, "{\"tasks\":[]}")).len);
    try std.testing.expectEqual(@as(usize, 0), (try renderSubagentRowsForTest(arena, "{}")).len);

    var sink: std.Io.Writer.Allocating = .init(arena);
    for ([_][]const u8{ "{\"tasks\":[", "{\"tasks\":{}}", "not json", "" }) |malformed| {
        if (writeSubagentRows(arena, &sink.writer, malformed, .{})) |_| {
            return error.TestExpectedError;
        } else |_| {}
    }
    try std.testing.expectEqual(@as(usize, 0), sink.written().len);
}

test "subagent row text cannot break the row or inject escapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try renderSubagentRowsForTest(arena,
        \\{"tasks":[{"id":"x","model":"claude-fable-5","agentType":"a\nb","label":"line one\nline two \u001b[31mred"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].content, "a b") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].content, "line one line two  [31mred") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, rows[0].content, '\n') == null);
}

test "ServiceTier recognizes Codex Fast aliases as exact tokens" {
    try std.testing.expectEqual(ServiceTier.fast, ServiceTier.fromDisplayName("gpt-5.6-sol xhigh priority").?);
    try std.testing.expectEqual(ServiceTier.fast, ServiceTier.fromDisplayName("gpt-5.6-terra medium fast").?);
    try std.testing.expectEqual(ServiceTier.fast, ServiceTier.fromDisplayName("gpt-5.5 high PRIORITY").?);
    try std.testing.expect(ServiceTier.fromDisplayName("gpt-5.6-sol xhigh ultrafast") == null);
    try std.testing.expect(ServiceTier.fromDisplayName("gpt-5.6-sol xhigh default") == null);
    try std.testing.expect(ServiceTier.fromDisplayName("gpt-5.6-sol xhigh fast-track") == null);
}

test "Fast tier prefers Codex structured service tier with legacy display-name fallback" {
    const structured_priority = StatuslineInput{
        .model = .{ .display_name = "gpt-5.6-sol xhigh" },
        .service_tier = "priority",
    };
    try std.testing.expectEqual(ServiceTier.fast, resolveServiceTier(structured_priority).?);

    const structured_default = StatuslineInput{
        .model = .{ .display_name = "gpt-5.6-sol xhigh priority" },
        .service_tier = "default",
    };
    try std.testing.expect(resolveServiceTier(structured_default) == null);

    const legacy_priority = StatuslineInput{
        .model = .{ .display_name = "gpt-5.6-sol xhigh priority" },
    };
    try std.testing.expectEqual(ServiceTier.fast, resolveServiceTier(legacy_priority).?);

    const fast_without_effort = StatuslineInput{
        .model = .{ .display_name = "gpt-5.6-sol fast" },
    };
    try std.testing.expectEqual(ServiceTier.fast, resolveServiceTier(fast_without_effort).?);

    const non_codex = StatuslineInput{
        .model = .{ .display_name = "Claude Opus priority" },
        .service_tier = "priority",
    };
    try std.testing.expect(resolveServiceTier(non_codex) == null);
    try std.testing.expect(resolveServiceTier(StatuslineInput{}) == null);
}

test "formatServiceTier renders the Fast badge without ANSI escapes" {
    var buf: [16]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const rendered = try formatServiceTier(&writer, StatuslineInput{
        .model = .{ .display_name = "gpt-5.6-sol xhigh priority" },
    });

    try std.testing.expect(rendered);
    try std.testing.expectEqualStrings("🚀", writer.buffered());
}

test "formatServiceTier hides unavailable tiers without output" {
    var buf: [16]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const rendered = try formatServiceTier(&writer, StatuslineInput{
        .model = .{ .display_name = "gpt-5.6-sol xhigh default" },
    });

    try std.testing.expect(!rendered);
    try std.testing.expectEqualStrings("", writer.buffered());
}

test "version string is populated from the package manifest" {
    // Guards against the binary reporting an empty or placeholder version,
    // which would make `--version` useless for the triage it exists to serve.
    try std.testing.expect(version_string.len > 0);
    try std.testing.expect(std.mem.indexOfScalar(u8, version_string, '.') != null);
}

test "help text names the triage-relevant environment variables" {
    // --help exists to answer "why is the gauge reading what it reads", so the
    // two variables that move the context ceiling must be discoverable there.
    try std.testing.expect(std.mem.indexOf(u8, help_text, "CLAUDE_CODE_AUTO_COMPACT_WINDOW") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "CLAUDE_CONFIG_DIR") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "--debug") != null);
}

test "JSON parsing with Codex used_percentage field" {
    const allocator = std.testing.allocator;

    const codex_json =
        \\{
        \\  "hook_event_name": "Status",
        \\  "session_id": "codex-session",
        \\  "model": {
        \\    "id": "gpt-5.6-sol",
        \\    "display_name": "gpt-5.6-sol xhigh"
        \\  },
        \\  "workspace": {
        \\    "current_dir": "/Users/allen/0xbigboss/openai/codex-custom-statusline",
        \\    "project_dir": "/Users/allen/0xbigboss/openai/codex-custom-statusline"
        \\  },
        \\  "context_window": {
        \\    "context_window_size": 372000,
        \\    "used_percentage": 52,
        \\    "current_usage": {
        \\      "input_tokens": 10,
        \\      "output_tokens": 5,
        \\      "cache_creation_input_tokens": 0,
        \\      "cache_read_input_tokens": 0
        \\    }
        \\  }
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, codex_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqual(ModelType.gpt56_sol, ModelType.fromName(parsed.value.model.?.display_name.?));
    try std.testing.expectEqual(@as(f64, 52.0), parsed.value.context_window.?.used_percentage.?);
    try std.testing.expectEqual(@as(i64, 15), parsed.value.context_window.?.current_usage.?.totalTokens());
}

test "JSON parsing with Codex active goal payload" {
    const allocator = std.testing.allocator;

    const codex_json =
        \\{
        \\  "session_id": "codex-session",
        \\  "goal": {
        \\    "objective": "Add goal attention",
        \\    "status": "active",
        \\    "token_budget": 50000,
        \\    "tokens_used": 12500,
        \\    "time_used_seconds": 120
        \\  }
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, codex_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const goal = parsed.value.goal.?;
    try std.testing.expect(goal.isActive());
    try std.testing.expectEqualStrings("Add goal attention", goal.objective.?);
    try std.testing.expectEqualStrings("active", goal.status.?);
    try std.testing.expectEqual(@as(i64, 50000), goal.token_budget.?);
    try std.testing.expectEqual(@as(i64, 12500), goal.tokens_used.?);
    try std.testing.expectEqual(@as(i64, 120), goal.time_used_seconds.?);
}

test "JSON parsing with permission mode payloads" {
    const allocator = std.testing.allocator;

    const codex_json =
        \\{
        \\  "approval_policy": "never",
        \\  "sandbox_policy": { "type": "danger-full-access" },
        \\  "permissions": {
        \\    "mode": "auto",
        \\    "label": "Auto",
        \\    "approval_policy": "on-request",
        \\    "approvals_reviewer": "auto_review",
        \\    "active_profile_id": ":workspace",
        \\    "active_profile_extends": null,
        \\    "file_system": "restricted",
        \\    "network": "restricted",
        \\    "enforcement": "managed",
        \\    "yolo": false
        \\  },
        \\  "permission_mode": "default"
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, codex_json, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("never", parsed.value.approval_policy.?);
    try std.testing.expectEqualStrings("danger-full-access", parsed.value.sandbox_policy.?.object.get("type").?.string);
    try std.testing.expectEqualStrings("auto", parsed.value.permissions.?.mode.?);
    try std.testing.expectEqualStrings("Auto", parsed.value.permissions.?.label.?);
    try std.testing.expectEqualStrings("on-request", parsed.value.permissions.?.approval_policy.?);
    try std.testing.expectEqualStrings("auto_review", parsed.value.permissions.?.approvals_reviewer.?);
    try std.testing.expectEqualStrings(":workspace", parsed.value.permissions.?.active_profile_id.?);
    try std.testing.expectEqualStrings("restricted", parsed.value.permissions.?.file_system.?);
    try std.testing.expectEqualStrings("restricted", parsed.value.permissions.?.network.?);
    try std.testing.expectEqual(false, parsed.value.permissions.?.yolo.?);
    try std.testing.expectEqualStrings("default", parsed.value.permission_mode.?);
}

test "formatCodexGoal renders active token budget and hides inactive goals" {
    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);

        const result = try formatCodexGoal(&writer, StatuslineInput{
            .goal = .{
                .status = "active",
                .token_budget = 50000,
                .tokens_used = 12500,
            },
        });
        try std.testing.expect(result);

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🎯{s}12.5k/50k{s}", .{ colors.yellow, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }

    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);

        const result = try formatCodexGoal(&writer, StatuslineInput{
            .goal = .{
                .status = "paused",
                .token_budget = 50000,
                .tokens_used = 12500,
            },
        });
        try std.testing.expect(!result);
        try std.testing.expectEqualStrings("", writer.buffered());
    }
}

test "formatPermissionMode renders Codex risk badges and hides missing modes" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const result = try formatPermissionMode(&writer, StatuslineInput{}, null);
    try std.testing.expect(!result);
    try std.testing.expectEqualStrings("", writer.buffered());
}

test "formatPermissionMode colors Codex and Claude modes" {
    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);

        const result = try formatPermissionMode(&writer, StatuslineInput{
            .approval_policy = "never",
            .sandbox_policy = json.Value{ .string = "danger-full-access" },
        }, null);
        try std.testing.expect(result);

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}never/full{s}", .{ colors.red, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }

    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);

        const result = try formatPermissionMode(&writer, StatuslineInput{
            .permissions = .{
                .mode = "auto",
                .label = "Auto",
                .approval_policy = "on-request",
                .approvals_reviewer = "auto_review",
                .active_profile_id = ":workspace",
                .file_system = "restricted",
                .network = "restricted",
                .yolo = false,
            },
        }, null);
        try std.testing.expect(result);

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}auto{s}", .{ colors.yellow, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }

    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);

        const result = try formatPermissionMode(&writer, StatuslineInput{
            .permissions = .{
                .approval_policy = "on-request",
                .active_profile_id = ":workspace",
                .file_system = "restricted",
                .network = "restricted",
                .yolo = false,
            },
        }, null);
        try std.testing.expect(result);

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}ask/work{s}", .{ colors.yellow, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }

    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);

        const result = try formatPermissionMode(&writer, StatuslineInput{
            .approval_policy = "on-request",
            .sandbox_policy = json.Value{ .string = "read-only" },
        }, null);
        try std.testing.expect(result);

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}ask/ro{s}", .{ colors.green, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }

    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);

        const result = try formatPermissionMode(&writer, StatuslineInput{
            .permission_mode = "bypassPermissions",
        }, null);
        try std.testing.expect(result);

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}bypass{s}", .{ colors.red, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }
}

test "formatPermissionMode does not let partial top-level Codex fields mask nested permissions" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const result = try formatPermissionMode(&writer, StatuslineInput{
        .approval_policy = "on-request",
        .permissions = .{
            .approval_policy = "never",
            .active_profile_id = ":danger-full-access",
            .file_system = "unrestricted",
            .network = "enabled",
            .yolo = true,
        },
    }, null);
    try std.testing.expect(result);

    var expected_buf: [128]u8 = undefined;
    var expected_writer = std.Io.Writer.fixed(&expected_buf);
    try expected_writer.print(" {s}🛡{s}never/full{s}", .{ colors.red, colors.light_gray, colors.reset });
    try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
}

test "formatPermissionMode distinguishes active and next-turn Codex permissions" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const result = try formatPermissionMode(&writer, StatuslineInput{
        .permissions = .{
            .mode = "auto",
            .label = "Auto",
            .approval_policy = "on-request",
            .approvals_reviewer = "auto_review",
            .active_profile_id = ":workspace",
            .file_system = "restricted",
            .network = "restricted",
            .yolo = false,
            .next_turn = .{
                .mode = "yolo",
                .label = "YOLO",
            },
        },
    }, null);
    try std.testing.expect(result);

    var expected_buf: [128]u8 = undefined;
    var expected_writer = std.Io.Writer.fixed(&expected_buf);
    try expected_writer.print(" {s}🛡{s}auto→full next{s}", .{ colors.yellow, colors.light_gray, colors.reset });
    try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
}

test "formatCodexGoal supports boolean active payloads without counters" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const result = try formatCodexGoal(&writer, StatuslineInput{
        .goal = .{
            .active = true,
        },
    });
    try std.testing.expect(result);

    var expected_buf: [128]u8 = undefined;
    var expected_writer = std.Io.Writer.fixed(&expected_buf);
    try expected_writer.print(" {s}🎯{s}active{s}", .{ colors.yellow, colors.light_gray, colors.reset });
    try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
}

test "formatCodexGoal status active wins over active false" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const result = try formatCodexGoal(&writer, StatuslineInput{
        .goal = .{
            .status = "active",
            .active = false,
        },
    });
    try std.testing.expect(result);

    var expected_buf: [128]u8 = undefined;
    var expected_writer = std.Io.Writer.fixed(&expected_buf);
    try expected_writer.print(" {s}🎯{s}active{s}", .{ colors.yellow, colors.light_gray, colors.reset });
    try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
}

test "formatCodexGoal renders zero used tokens when present without budget" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const result = try formatCodexGoal(&writer, StatuslineInput{
        .goal = .{
            .status = "active",
            .tokens_used = 0,
        },
    });
    try std.testing.expect(result);

    var expected_buf: [128]u8 = undefined;
    var expected_writer = std.Io.Writer.fixed(&expected_buf);
    try expected_writer.print(" {s}🎯{s}0{s}", .{ colors.yellow, colors.light_gray, colors.reset });
    try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
}

test "current_usage field fallback when missing" {
    const allocator = std.testing.allocator;

    // JSON without current_usage (older or smaller producer payloads)
    const json_without_usage =
        \\{
        \\  "model": {
        \\    "display_name": "Opus"
        \\  },
        \\  "workspace": {
        \\    "current_dir": "/test"
        \\  },
        \\  "context_window": {
        \\    "context_window_size": 200000
        \\  },
        \\  "version": "1.0.80"
        \\}
    ;

    const parsed = try json.parseFromSlice(StatuslineInput, allocator, json_without_usage, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    // current_usage should be null for older versions
    try std.testing.expect(parsed.value.context_window != null);
    try std.testing.expect(parsed.value.context_window.?.current_usage == null);
}

test "resolveStateDir uses neutral statusline-owned paths" {
    const allocator = std.testing.allocator;

    try std.testing.expectEqualStrings(
        "/tmp/statusline-state",
        resolveStateDir(allocator, "/tmp/statusline-state", "/tmp/xdg-state", "/home/test").?,
    );

    const xdg = resolveStateDir(allocator, null, "/tmp/xdg-state", "/home/test").?;
    defer allocator.free(xdg);
    try std.testing.expectEqualStrings("/tmp/xdg-state/" ++ state_app_dir, xdg);

    const home = resolveStateDir(allocator, null, null, "/home/test").?;
    defer allocator.free(home);
    try std.testing.expectEqualStrings("/home/test/.local/state/" ++ state_app_dir, home);
}

test "formatUtcEventTime formats date and time" {
    try std.testing.expectEqualStrings("01/01 00:00", &formatUtcEventTime(0));
    try std.testing.expectEqualStrings("01/01 01:05", &formatUtcEventTime((60 * 60) + (5 * 60)));
    try std.testing.expectEqualStrings("01/01 23:59", &formatUtcEventTime((23 * 60 * 60) + (59 * 60)));
}

test "parseActivityState parses lifecycle state" {
    const parsed = parseActivityState(std.testing.allocator,
        \\{"version":1,"session_id_hash":"2a","state":"idle","last_prompt_at":10,"idle_since":20,"updated_at":20}
    ).?;
    try std.testing.expectEqual(ActivityKind.idle, parsed.state);
    try std.testing.expectEqual(@as(?i64, 10), parsed.last_prompt_at);
    try std.testing.expectEqual(@as(?i64, 20), parsed.idle_since);
    try std.testing.expectEqual(@as(i64, 20), parsed.updated_at);
    try std.testing.expect(parseActivityState(std.testing.allocator, "{\"state\":\"unknown\"}") == null);
}

test "activity hook input parses Codex user prompt submit payload" {
    const parsed = try json.parseFromSlice(ActivityHookInput, std.testing.allocator,
        \\{"session_id":"sid-1","hook_event_name":"UserPromptSubmit","prompt":"fix it","turn_id":"turn-1","cwd":"/tmp/repo","permission_mode":"default"}
    , .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("sid-1", parsed.value.session_id.?);
    try std.testing.expectEqualStrings("UserPromptSubmit", parsed.value.hook_event_name.?);
}

test "activity hook lifecycle writes prompt, idle, and session-start states" {
    const allocator = std.testing.allocator;
    const tmp_path = try std.fmt.allocPrint(allocator, "/tmp/agent-statusline-test-{x}", .{std.testing.random_seed});
    defer allocator.free(tmp_path);

    const io = std.testing.io;
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, tmp_path) catch {};
    const prompt_json = "{\"session_id\":\"sid-lifecycle\",\"hook_event_name\":\"UserPromptSubmit\"}";
    handleActivityHook(allocator, io, tmp_path, null, prompt_json, 10);

    const state_path = try activityStatePathForSessionId(allocator, tmp_path, "sid-lifecycle");
    defer allocator.free(state_path);

    const working = readActivityState(allocator, io, state_path).?;
    try std.testing.expectEqual(ActivityKind.working, working.state);
    try std.testing.expectEqual(@as(?i64, 10), working.last_prompt_at);
    try std.testing.expectEqual(@as(?i64, null), working.idle_since);
    try std.testing.expectEqual(@as(i64, 10), working.updated_at);

    handleActivityHook(allocator, io, tmp_path, "Stop", "{\"session_id\":\"sid-lifecycle\"}", 20);
    const idle = readActivityState(allocator, io, state_path).?;
    try std.testing.expectEqual(ActivityKind.idle, idle.state);
    try std.testing.expectEqual(@as(?i64, 10), idle.last_prompt_at);
    try std.testing.expectEqual(@as(?i64, 20), idle.idle_since);
    try std.testing.expectEqual(@as(i64, 20), idle.updated_at);

    handleActivityHook(allocator, io, tmp_path, "SessionStart", "{\"session_id\":\"sid-lifecycle\"}", 30);
    try std.testing.expect(readActivityState(allocator, io, state_path) == null);

    // Antigravity camelCase hook payloads (`conversationId`, `hookEventName`,
    // `PreInvocation`) preserve the turn's initial prompt timestamp across
    // multi-step tool invocations until `Stop` transitions to idle.
    const agy_state_path = try activityStatePathForSessionId(allocator, tmp_path, "conv-agy-1");
    defer allocator.free(agy_state_path);

    handleActivityHook(
        allocator,
        io,
        tmp_path,
        null,
        "{\"conversationId\":\"conv-agy-1\",\"hookEventName\":\"PreInvocation\",\"invocationNum\":1}",
        100,
    );
    const agy_step1 = readActivityState(allocator, io, agy_state_path).?;
    try std.testing.expectEqual(ActivityKind.working, agy_step1.state);
    try std.testing.expectEqual(@as(?i64, 100), agy_step1.last_prompt_at);

    handleActivityHook(
        allocator,
        io,
        tmp_path,
        "PreInvocation",
        "{\"conversationId\":\"conv-agy-1\",\"hookEventName\":\"PreInvocation\",\"invocationNum\":2}",
        125,
    );
    const agy_step2 = readActivityState(allocator, io, agy_state_path).?;
    try std.testing.expectEqual(ActivityKind.working, agy_step2.state);
    try std.testing.expectEqual(@as(?i64, 100), agy_step2.last_prompt_at);
    try std.testing.expectEqual(@as(i64, 125), agy_step2.updated_at);

    handleActivityHook(
        allocator,
        io,
        tmp_path,
        "Stop",
        "{\"conversationId\":\"conv-agy-1\",\"hookEventName\":\"Stop\",\"terminationReason\":\"NO_TOOL_CALL\"}",
        140,
    );
    const agy_idle = readActivityState(allocator, io, agy_state_path).?;
    try std.testing.expectEqual(ActivityKind.idle, agy_idle.state);
    try std.testing.expectEqual(@as(?i64, 100), agy_idle.last_prompt_at);
    try std.testing.expectEqual(@as(?i64, 140), agy_idle.idle_since);
}

test "activityDisplay chooses prompt and idle timestamps" {
    const working = activityDisplay(.{
        .state = .working,
        .last_prompt_at = 10,
        .updated_at = 10,
    }).?;
    try std.testing.expectEqualStrings("💬", working.emoji);
    try std.testing.expectEqual(@as(i64, 10), working.seconds);

    const idle = activityDisplay(.{
        .state = .idle,
        .last_prompt_at = 10,
        .idle_since = 20,
        .updated_at = 20,
    }).?;
    try std.testing.expectEqualStrings("💤", idle.emoji);
    try std.testing.expectEqual(@as(i64, 20), idle.seconds);

    try std.testing.expect(activityDisplay(.{
        .state = .working,
        .updated_at = 0,
    }) == null);
}

test "formatActivityTime renders working prompt timestamp" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const result = try formatActivityTime(&writer, ActivityState{
        .state = .working,
        .last_prompt_at = 0,
        .updated_at = 0,
    }, .full);
    try std.testing.expect(result);

    const label = formatLocalEventTime(0);
    var expected_buf: [128]u8 = undefined;
    var expected_writer = std.Io.Writer.fixed(&expected_buf);
    try expected_writer.print(" 💬{s}{s}{s}", .{ colors.light_gray, label, colors.reset });
    try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
}

test "formatActivityTime renders idle timestamp" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    const result = try formatActivityTime(&writer, ActivityState{
        .state = .idle,
        .last_prompt_at = 0,
        .idle_since = 60,
        .updated_at = 60,
    }, .full);
    try std.testing.expect(result);

    const label = formatLocalEventTime(60);
    var expected_buf: [128]u8 = undefined;
    var expected_writer = std.Io.Writer.fixed(&expected_buf);
    try expected_writer.print(" 💤{s}{s}{s}", .{ colors.light_gray, label, colors.reset });
    try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
}

test "the gauge ceiling matches the client's auto-compact threshold" {
    // Claude Code 2.1.220 arms auto-compact at
    //   min(model_window, configured) - min(max_output_tokens, 20_000) - 13_000
    // (`toy` -> `uFe` -> `uMu`, and the reactive path via `gJr`). On a 1M model
    // with autoCompactWindow 400_000 that is 367_000, which the client's own
    // /context corroborates by reporting a 33k "Autocompact buffer".
    try std.testing.expectApproxEqAbs(
        @as(f64, 367_000.0),
        (ContextCeiling{ .auto_compact_window = 400_000 }).tokens(1_000_000.0),
        0.001,
    );
}

test "the reserve is flat, so a larger window keeps every extra token" {
    // The superseded model took 22.5% of the window, which made the reserve grow
    // with the window and cost 192k tokens of headroom at 1M. The client's
    // reserve is two constants; scaling the window scales only usable context.
    try std.testing.expectApproxEqAbs(
        @as(f64, 167_000.0),
        (ContextCeiling{}).tokens(200_000.0),
        0.001,
    );
    try std.testing.expectApproxEqAbs(
        @as(f64, 967_000.0),
        (ContextCeiling{}).tokens(1_000_000.0),
        0.001,
    );
}

test "the ceiling follows a configured auto-compact window" {
    // A 300k window on a 1M model: the ceiling follows the configured window,
    // not the model's, so the gauge fills ~3.6x sooner than it otherwise would.
    try std.testing.expectApproxEqAbs(
        @as(f64, 267_000.0),
        (ContextCeiling{ .auto_compact_window = 300_000 }).tokens(1_000_000.0),
        0.001,
    );
}

test "the ceiling clamps a configured window to the model window" {
    // The client never lets a configured window exceed what the model can hold.
    try std.testing.expectApproxEqAbs(
        (ContextCeiling{}).tokens(200_000.0),
        (ContextCeiling{ .auto_compact_window = 900_000 }).tokens(200_000.0),
        0.001,
    );
}

test "a lowered max-output allowance raises the ceiling" {
    // CLAUDE_CODE_MAX_OUTPUT_TOKENS below the 20k cap shrinks the reserve the
    // client withholds, so the session gets that difference back.
    try std.testing.expectApproxEqAbs(
        @as(f64, 378_808.0),
        (ContextCeiling{ .auto_compact_window = 400_000, .output_reserve = 8_192 }).tokens(1_000_000.0),
        0.001,
    );
}

test "resolveOutputReserve caps at the client's own ceiling" {
    // Unset, unparseable, non-positive, and above-cap values all land on the cap
    // because the client caps the reserve regardless of the model's limit.
    try std.testing.expectEqual(@as(i64, 20_000), resolveOutputReserve(null));
    try std.testing.expectEqual(@as(i64, 20_000), resolveOutputReserve("64000"));
    try std.testing.expectEqual(@as(i64, 20_000), resolveOutputReserve("garbage"));
    try std.testing.expectEqual(@as(i64, 20_000), resolveOutputReserve(""));
    try std.testing.expectEqual(@as(i64, 20_000), resolveOutputReserve("0"));
    try std.testing.expectEqual(@as(i64, 20_000), resolveOutputReserve("-1"));
    // Only a value below the cap actually moves it.
    try std.testing.expectEqual(@as(i64, 8_192), resolveOutputReserve("8192"));
    try std.testing.expectEqual(@as(i64, 8_192), resolveOutputReserve(" 8192\n"));
}

test "percentageOfCeiling clamps and refuses a non-positive ceiling" {
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), percentageOfCeiling(83_500.0, 167_000.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), percentageOfCeiling(999_999.0, 167_000.0), 0.001);
    // A window under the client's reserve leaves nothing to divide by.
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), percentageOfCeiling(1_000.0, 0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), percentageOfCeiling(1_000.0, -3_000.0), 0.001);
}

test "parseAutoCompactWindow accepts valid values and rejects the rest" {
    try std.testing.expectEqual(@as(?i64, 300_000), parseAutoCompactWindow("300000"));
    try std.testing.expectEqual(@as(?i64, 100_000), parseAutoCompactWindow(" 100000\n"));
    // Below the client's floor, so the client would ignore it too.
    try std.testing.expectEqual(@as(?i64, null), parseAutoCompactWindow("99999"));
    try std.testing.expectEqual(@as(?i64, null), parseAutoCompactWindow("auto"));
    try std.testing.expectEqual(@as(?i64, null), parseAutoCompactWindow(""));
}

test "Claude Code's default compacts a 1M model at 400k" {
    // Claude Code 2.1.334 falls back to a 400k window on long-context models
    // when autoCompactWindow is unset or "auto"; 400k minus the 33k reserve.
    const claude = ContextCeiling{ .unconfigured = .claude_code_default };
    try std.testing.expectApproxEqAbs(@as(f64, 367_000.0), claude.tokens(1_000_000.0), 0.001);
    // A 200k model has no early-compact default.
    try std.testing.expectApproxEqAbs(@as(f64, 167_000.0), claude.tokens(200_000.0), 0.001);
    // A configured window still wins over the default.
    const configured = ContextCeiling{ .auto_compact_window = 600_000, .unconfigured = .claude_code_default };
    try std.testing.expectApproxEqAbs(@as(f64, 567_000.0), configured.tokens(1_000_000.0), 0.001);
}

test "canonicalModelName folds dated, [1m], Bedrock and Vertex spellings" {
    try std.testing.expectEqualStrings("claude-opus-5-5", canonicalModelName("claude-opus-5-5"));
    try std.testing.expectEqualStrings("claude-opus-5-5", canonicalModelName("claude-opus-5-5[1m]"));
    try std.testing.expectEqualStrings("claude-opus-5-5", canonicalModelName("claude-opus-5-5-20261101"));
    try std.testing.expectEqualStrings("claude-opus-5-5", canonicalModelName("us.anthropic.claude-opus-5-5-20261101-v1:0"));
    try std.testing.expectEqualStrings("claude-opus-5-5", canonicalModelName("claude-opus-5-5@20261101"));
}

fn testAutoCompactSetting(settings_json: []const u8, model_id: ?[]const u8) !?AutoCompactSetting {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, settings_json, .{});
    defer parsed.deinit();
    return autoCompactSettingFor(parsed.value, model_id);
}

test "autoCompactSettingFor reads top-level, per-model, and auto values" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(?AutoCompactSetting, null), try testAutoCompactSetting("{}", "claude-opus-5-5"));
    try expectEqual(
        @as(?AutoCompactSetting, .{ .tokens = 400_000 }),
        try testAutoCompactSetting("{\"autoCompactWindow\":400000}", "claude-opus-5-5[1m]"),
    );
    try expectEqual(
        @as(?AutoCompactSetting, .auto),
        try testAutoCompactSetting("{\"autoCompactWindow\":\"auto\"}", "claude-opus-5-5"),
    );
    // Below the client's floor is ignored, as the client ignores it.
    try expectEqual(@as(?AutoCompactSetting, null), try testAutoCompactSetting("{\"autoCompactWindow\":50000}", null));

    // /autocompact saves per model; that entry replaces the top-level value.
    const per_model =
        \\{"autoCompactWindow":300000,"modelSettings":{
        \\  "claude-fable-5-1":{"effortLevel":"high"},
        \\  "claude-opus-5-5":{"autoCompactWindow":500000}}}
    ;
    try expectEqual(@as(?AutoCompactSetting, .{ .tokens = 500_000 }), try testAutoCompactSetting(per_model, "claude-opus-5-5[1m]"));
    try expectEqual(@as(?AutoCompactSetting, .{ .tokens = 300_000 }), try testAutoCompactSetting(per_model, "claude-fable-5-1"));
    try expectEqual(@as(?AutoCompactSetting, .{ .tokens = 300_000 }), try testAutoCompactSetting(per_model, null));

    // An exact key beats a canonical match.
    const exact =
        \\{"modelSettings":{"claude-opus-5-5":{"autoCompactWindow":500000},
        \\  "claude-opus-5-5[1m]":{"autoCompactWindow":"auto"}}}
    ;
    try expectEqual(@as(?AutoCompactSetting, .auto), try testAutoCompactSetting(exact, "claude-opus-5-5[1m]"));
}

test "a reported auto-compact threshold is the ceiling" {
    // The client's own threshold wins over every fallback, including a
    // configured window and the long-context default.
    const reported = ContextCeiling{
        .auto_compact_window = 600_000,
        .unconfigured = .claude_code_default,
        .reported = .{ .enabled = true, .threshold = 487_000 },
    };
    try std.testing.expectApproxEqAbs(@as(f64, 487_000.0), reported.tokens(1_000_000.0), 0.001);
    // Auto-compact off: the gauge is the share of the whole window.
    const disabled = ContextCeiling{ .unconfigured = .claude_code_default, .reported = .{ .enabled = false } };
    try std.testing.expectApproxEqAbs(@as(f64, 1_000_000.0), disabled.tokens(1_000_000.0), 0.001);
    // Enabled with no threshold leaves the fallback resolution in force.
    const partial = ContextCeiling{ .unconfigured = .claude_code_default, .reported = .{ .enabled = true } };
    try std.testing.expectApproxEqAbs(@as(f64, 367_000.0), partial.tokens(1_000_000.0), 0.001);
}

test "an auto-compact report round-trips through session state" {
    const allocator = std.testing.allocator;
    const tmp_path = try std.fmt.allocPrint(allocator, "/tmp/agent-statusline-compact-test-{x}", .{std.testing.random_seed});
    defer allocator.free(tmp_path);
    const io = std.testing.io;
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, tmp_path) catch {};

    try std.testing.expectEqual(@as(?AutoCompactState, null), readSessionReport(.auto_compact, allocator, io, tmp_path, "sid-compact"));

    recordSessionReport(.auto_compact, allocator, io, tmp_path,
        \\{"session_id":"sid-compact","auto_compact":{"enabled":true,"threshold":367000}}
    );
    try std.testing.expectEqual(
        @as(?AutoCompactState, .{ .enabled = true, .threshold = 367_000 }),
        readSessionReport(.auto_compact, allocator, io, tmp_path, "sid-compact"),
    );
    // Another session sees nothing of it.
    try std.testing.expectEqual(@as(?AutoCompactState, null), readSessionReport(.auto_compact, allocator, io, tmp_path, "sid-other"));

    recordSessionReport(.auto_compact, allocator, io, tmp_path,
        \\{"session_id":"sid-compact","auto_compact":{"enabled":false}}
    );
    try std.testing.expectEqual(
        @as(?AutoCompactState, .{ .enabled = false }),
        readSessionReport(.auto_compact, allocator, io, tmp_path, "sid-compact"),
    );
    // A malformed report leaves the stored state intact.
    recordSessionReport(.auto_compact, allocator, io, tmp_path, "{\"session_id\":\"sid-compact\"}");
    try std.testing.expectEqual(
        @as(?AutoCompactState, .{ .enabled = false }),
        readSessionReport(.auto_compact, allocator, io, tmp_path, "sid-compact"),
    );
}

test "displayWidth skips SGR and counts emoji as two columns" {
    try std.testing.expectEqual(@as(usize, 4), displayWidth("\x1b[36maem5\x1b[0m"));
    // Gauge blocks are one column each; the model glyph and effort dot two.
    try std.testing.expectEqual(@as(usize, 3 + 1 + 2 + 2), displayWidth("██░ 🎭🔵"));
    // The shield is text presentation; VS16 widens the sun.
    try std.testing.expectEqual(@as(usize, 1), displayWidth("🛡"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("☀️"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("日本"));
}

const test_layouts: LineLayouts = .{
    // 20 + 10 + 6 = 36 columns full; 12 + 10 + 5 = 27 compact.
    .full = .{ .location = "host@~/long/location", .session = " ██░ 🎭 1h", .tail = " 12:34" },
    .compact = .{ .location = "host@~/l/loc", .session = " ██░ 🎭 1h", .tail = " 1234" },
};

fn testArrange(buf: []u8, footer: ?FooterSize) ![]const u8 {
    var writer = std.Io.Writer.fixed(buf);
    try arrangeLine(&writer, test_layouts, footer);
    return writer.buffered();
}

test "arrangeLineWithWaiting keeps the word until no row has space for it" {
    // The sign is 11 columns with its word and 3 without; the separator is 3.
    const word = "❓\x1b[33m3 waiting\x1b[0m";
    const short = "❓\x1b[33m3\x1b[0m";
    const dot = " \x1b[90m·\x1b[0m ";
    const full_line = "host@~/long/location ██░ 🎭 1h 12:34";
    const compact_line = "host@~/l/loc ██░ 🎭 1h 1234";
    const wrapped_line = "host@~/l/loc\n██░ 🎭 1h 1234";
    const cases = [_]struct { footer: ?FooterSize, line: []const u8 }{
        .{ .footer = null, .line = word ++ dot ++ full_line },
        .{ .footer = .{ .columns = 50, .max_rows = 5 }, .line = word ++ dot ++ full_line },
        .{ .footer = .{ .columns = 49, .max_rows = 5 }, .line = word ++ dot ++ compact_line },
        .{ .footer = .{ .columns = 41, .max_rows = 5 }, .line = word ++ dot ++ compact_line },
        .{ .footer = .{ .columns = 40, .max_rows = 5 }, .line = word ++ dot ++ wrapped_line },
        .{ .footer = .{ .columns = 26, .max_rows = 2 }, .line = word ++ dot ++ wrapped_line },
        .{ .footer = .{ .columns = 25, .max_rows = 5 }, .line = word ++ "\n" ++ wrapped_line },
        .{ .footer = .{ .columns = 11, .max_rows = 3 }, .line = word ++ "\n" ++ wrapped_line },
        // Too few rows, or a row narrower than the word: only the number is left.
        .{ .footer = .{ .columns = 25, .max_rows = 2 }, .line = short ++ dot ++ wrapped_line },
        .{ .footer = .{ .columns = 40, .max_rows = 1 }, .line = short ++ dot ++ compact_line },
        .{ .footer = .{ .columns = 15, .max_rows = 1 }, .line = short ++ dot ++ compact_line },
        .{ .footer = .{ .columns = 10, .max_rows = 3 }, .line = short ++ "\n" ++ wrapped_line },
    };
    var buf: [256]u8 = undefined;
    for (cases) |case| {
        var writer = std.Io.Writer.fixed(&buf);
        try arrangeLineWithWaiting(&writer, 3, test_layouts, case.footer);
        try std.testing.expectEqualStrings(case.line, writer.buffered());
    }
}

test "arrangeLineWithWaiting above a line that fits one row leaves that line whole" {
    const line: LineParts = .{ .location = "host@~/a/longer/location", .session = "", .tail = " 1234" };
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try arrangeLineWithWaiting(&writer, 3, .{ .full = line, .compact = line }, .{ .columns = 30, .max_rows = 2 });
    try std.testing.expectEqualStrings("❓\x1b[33m3 waiting\x1b[0m\nhost@~/a/longer/location 1234", writer.buffered());
}

test "parseQuestionsWaiting accepts one short number and nothing else" {
    const cases = [_]struct { content: []const u8, count: ?u16 }{
        .{ .content = "3", .count = 3 },
        .{ .content = "3\n", .count = 3 },
        .{ .content = "9999\n", .count = 9999 },
        .{ .content = "0\n", .count = null },
        .{ .content = "", .count = null },
        .{ .content = "\n", .count = null },
        .{ .content = "3\n\n", .count = null },
        .{ .content = " 3", .count = null },
        .{ .content = "-3", .count = null },
        .{ .content = "+3", .count = null },
        .{ .content = "1_0", .count = null },
        .{ .content = "3.5", .count = null },
        .{ .content = "three", .count = null },
        .{ .content = "\x1b[31m", .count = null },
        .{ .content = "10000", .count = null },
        .{ .content = "10000\n", .count = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.count, parseQuestionsWaiting(case.content));
    }
}

test "arrangeLine fits full, then compact, then wraps" {
    var buf: [256]u8 = undefined;
    // No footer report: the full single line, whatever its width.
    try std.testing.expectEqualStrings("host@~/long/location ██░ 🎭 1h 12:34", try testArrange(&buf, null));
    // A line exactly as wide as the row fits.
    try std.testing.expectEqualStrings("host@~/long/location ██░ 🎭 1h 12:34", try testArrange(&buf, .{ .columns = 36, .max_rows = 5 }));
    try std.testing.expectEqualStrings("host@~/l/loc ██░ 🎭 1h 1234", try testArrange(&buf, .{ .columns = 35, .max_rows = 5 }));
    try std.testing.expectEqualStrings("host@~/l/loc ██░ 🎭 1h 1234", try testArrange(&buf, .{ .columns = 27, .max_rows = 5 }));
    // Narrower than the compact line: wrap after the location, no leading space.
    try std.testing.expectEqualStrings("host@~/l/loc\n██░ 🎭 1h 1234", try testArrange(&buf, .{ .columns = 26, .max_rows = 5 }));
    // One row granted: never wrap, the compact line is cut by the client.
    try std.testing.expectEqualStrings("host@~/l/loc ██░ 🎭 1h 1234", try testArrange(&buf, .{ .columns = 20, .max_rows = 1 }));
}

test "arrangeLine wraps a tail-only session without a leading space" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try arrangeLine(&writer, .{
        .full = .{ .location = "host@~/a/very/long/location", .session = "", .tail = " 12:34" },
        .compact = .{ .location = "host@~/a/v/location", .session = "", .tail = " 12:34" },
    }, .{ .columns = 10, .max_rows = 3 });
    try std.testing.expectEqualStrings("host@~/a/v/location\n12:34", writer.buffered());
}

test "compact path crushes short paths and caps depth at three" {
    const allocator = std.testing.allocator;
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try formatPathShort(allocator, &writer, "/home/user/alleneubank/agent-statusline", "/home/user", 0, .compact);
    try std.testing.expectEqualStrings("~/a/agent-statusline", writer.buffered());

    writer = std.Io.Writer.fixed(&buf);
    try formatPathShort(allocator, &writer, "/home/user/alleneubank/0xsend/sendapp.worktrees/dev", "/home/user", 0, .compact);
    try std.testing.expectEqualStrings("~/a/…/s/dev", writer.buffered());
}

test "compact location prefix cuts the zmx session at its first dot" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try renderLocationPrefix(&writer, "/tmp/project", "s14.g9302", .compact);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "s14") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "g9302") == null);

    writer = std.Io.Writer.fixed(&buf);
    try renderLocationPrefix(&writer, "/tmp/project", "s14.g9302", .full);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "s14.g9302") != null);
}

test "compact activity time drops the date" {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    const state = ActivityState{ .state = .idle, .last_prompt_at = 0, .idle_since = 60, .updated_at = 60 };
    _ = try formatActivityTime(&writer, state, .compact);
    const label = formatLocalEventTime(60);
    var expected_buf: [128]u8 = undefined;
    var expected = std.Io.Writer.fixed(&expected_buf);
    try expected.print(" 💤{s}{s}{s}", .{ colors.light_gray, label[6..], colors.reset });
    try std.testing.expectEqualStrings(expected.buffered(), writer.buffered());
}

test "a footer report round-trips through session state" {
    const allocator = std.testing.allocator;
    const tmp_path = try std.fmt.allocPrint(allocator, "/tmp/agent-statusline-footer-test-{x}", .{std.testing.random_seed});
    defer allocator.free(tmp_path);
    const io = std.testing.io;
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, tmp_path) catch {};

    recordSessionReport(.footer, allocator, io, tmp_path,
        \\{"session_id":"sid-footer","footer":{"columns":96,"max_rows":5}}
    );
    try std.testing.expectEqual(
        @as(?FooterSize, .{ .columns = 96, .max_rows = 5 }),
        readSessionReport(.footer, allocator, io, tmp_path, "sid-footer"),
    );
    // Kinds keep separate files.
    try std.testing.expectEqual(@as(?AutoCompactState, null), readSessionReport(.auto_compact, allocator, io, tmp_path, "sid-footer"));
}

test "a permission-mode report round-trips through session state and rejects invalid modes" {
    const allocator = std.testing.allocator;
    const tmp_path = try std.fmt.allocPrint(allocator, "/tmp/agent-statusline-perm-test-{x}", .{std.testing.random_seed});
    defer allocator.free(tmp_path);
    const io = std.testing.io;
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, tmp_path) catch {};

    try std.testing.expectEqual(@as(?PermissionModeState, null), readSessionReport(.permission_mode, allocator, io, tmp_path, "sid-perm"));

    recordSessionReport(.permission_mode, allocator, io, tmp_path,
        \\{"session_id":"sid-perm","permission_mode":{"mode":"auto"}}
    );
    const first = readSessionReport(.permission_mode, allocator, io, tmp_path, "sid-perm").?;
    try std.testing.expectEqualStrings("auto", first.slice());
    try std.testing.expectEqual(@as(?PermissionModeState, null), readSessionReport(.permission_mode, allocator, io, tmp_path, "sid-other"));
    try std.testing.expectEqual(@as(?FooterSize, null), readSessionReport(.footer, allocator, io, tmp_path, "sid-perm"));

    recordSessionReport(.permission_mode, allocator, io, tmp_path,
        \\{"session_id":"sid-perm","permission_mode":{"mode":"bypassPermissions"}}
    );
    const second = readSessionReport(.permission_mode, allocator, io, tmp_path, "sid-perm").?;
    try std.testing.expectEqualStrings("bypassPermissions", second.slice());

    // Empty, control-byte, overlong, and malformed reports leave prior state intact.
    for ([_][]const u8{
        "{\"session_id\":\"sid-perm\",\"permission_mode\":{\"mode\":\"\"}}",
        "{\"session_id\":\"sid-perm\",\"permission_mode\":{\"mode\":\"auto\\n\"}}",
        "{\"session_id\":\"sid-perm\",\"permission_mode\":{\"mode\":\"012345678901234567890123456789012\"}}",
        "{\"session_id\":\"sid-perm\"}",
    }) |bad| {
        recordSessionReport(.permission_mode, allocator, io, tmp_path, bad);
        const kept = readSessionReport(.permission_mode, allocator, io, tmp_path, "sid-perm").?;
        try std.testing.expectEqualStrings("bypassPermissions", kept.slice());
    }
}

test "formatPermissionMode uses reported Claude mode only when payload omits permission fields" {
    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try std.testing.expect(try formatPermissionMode(&writer, StatuslineInput{}, "bypassPermissions"));

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}bypass{s}", .{ colors.red, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }
    {
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try std.testing.expect(try formatPermissionMode(&writer, StatuslineInput{}, "auto"));

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}auto{s}", .{ colors.yellow, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }
    {
        // Stdin permission_mode wins over a reported mode.
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try std.testing.expect(try formatPermissionMode(&writer, StatuslineInput{ .permission_mode = "plan" }, "bypassPermissions"));

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}plan{s}", .{ colors.green, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }
    {
        // Codex payload permissions win over a reported mode.
        var buf: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try std.testing.expect(try formatPermissionMode(&writer, StatuslineInput{
            .permissions = .{ .mode = "auto" },
        }, "bypassPermissions"));

        var expected_buf: [128]u8 = undefined;
        var expected_writer = std.Io.Writer.fixed(&expected_buf);
        try expected_writer.print(" {s}🛡{s}auto{s}", .{ colors.yellow, colors.light_gray, colors.reset });
        try std.testing.expectEqualStrings(expected_writer.buffered(), writer.buffered());
    }
}
