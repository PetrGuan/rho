// Argument classification and initial prompt order follow Pi cli/{args,initial-message}.ts (MIT, Earendil Inc.).
const std = @import("std");
const Bytes = []const u8;
const Args = std.ArrayList(Bytes);
const Allocator = std.mem.Allocator;

pub const version = @import("identity.zig").version;
pub const help =
    \\rho — native coding agent (read-only by default)
    \\Usage: rho -p [@file ...] [prompt ...] --model ID --base-url http://127.0.0.1:PORT/v1
    \\       rho -p prompt --model openai/ID    (HTTPS; stored OpenAI key before OPENAI_API_KEY)
    \\       rho --mode json --model ID --base-url URL prompt
    \\       rho --mode rpc       JSONL commands, responses and live session events
    \\       rho auth list [--agent-dir DIR]   Stored provider IDs and types only (JSON)
    \\       rho auth login openai --api-key [--agent-dir DIR]   Hidden prompt in standard build; never pass a value
    \\       rho auth logout openai [--agent-dir DIR]   Remove local literal key only; environment unchanged
    \\       rho auth check --provider openai [--json] [--no-refresh] [--agent-dir DIR]
    \\                         Offline readiness: 0 ready, 1 not_ready, 2 invalid. No secrets.
    \\       rho --refresh-models --base-url URL [--agent-dir DIR]
    \\                         Fetch one typed public local catalog; update the private cache
    \\       rho --bug-report [--submit PORT [--confirm DIGEST]] < events.jsonl
    \\                         Redacted JSON preview; confirmed delivery to 127.0.0.1 only
    \\  -p, --print            Print the last answer and exit; also used with pipes
    \\      --mode MODE        text (default), json events or RPC preview
    \\      --agent-dir DIR    User state (overrides RHO_CODING_AGENT_DIR; default ~/.rho/agent)
    \\  -a, --approve          Trust project settings and named ancestor instructions for this run
    \\ -na, --no-approve       Ignore project resources for this run (takes precedence)
    \\ -nc, --no-context-files Skip user and project AGENTS.md / CLAUDE.md instructions
    \\      --skill PATH       Register a Markdown skill file or directory (repeatable)
    \\      --prompt-template PATH   Register a Markdown template file or directory
    \\ -ns, --no-skills        Skip default skill directories
    \\ -np, --no-prompt-templates   Skip default prompt directories
    \\      --trust-project status|yes|no|clear   Inspect or remember trust; no model request
    \\      --set-settings JSON   Merge a user settings patch, then exit
    \\      --set-project-settings JSON   Merge settings only for a trusted project
    \\      --list-models [FILTER]   Offline inventory (text or --mode json), not account access
    \\      --provider NAME    local or openai; provider is fixed for this process
    \\      --model ID[:LEVEL] Plain IDs are local. Use openai/ID to send data to OpenAI
    \\      --models PATTERNS  Ordered catalog scope, e.g. 'team/**:high,local/chat-?'; local RPC switching
    \\      --base-url URL     Local only: loopback HTTP(S) API base, never gets a key
    \\      --cache-warming JSON  RPC only, explicit local --model and --base-url. May bill one
    \\                         idle refresh per prompt; set ttlMs,input,output,cacheRead,cacheWrite.
    \\      --request-timeout-ms N   Overall deadline, default 300000
    \\      --header-timeout-ms N    Deadline for final headers, default 60000
    \\      --idle-timeout-ms N      SSE idle deadline, default 60000
    \\  -t, --tools LIST       Select read,bash,edit,write,ls,find,grep or +/- names
    \\                         ls/find/grep are opt-in. find needs fd and grep needs rg on PATH.
    \\ -xt, --exclude-tools L  Exclude named tools, even when authorized
    \\  -nt, --no-tools        Disable all model tools
    \\      --allow-effects LIST  Direct CLI only: write, shell, or write,shell
    \\                         write: edit/write under the launch directory, including hidden files
    \\                         shell: arbitrary Bash as you, NOT restricted to the project
    \\                         Without these grants, only the interactive terminal can ask once.
    \\      --no-session       In-memory only; otherwise save private per-project JSONL
    \\  -c, --continue         Resume this project's most recently modified session
    \\      --session ID|PATH  Open a saved Rho session in this project
    \\      --context-edit ID  With exact --session: append stdin JSON null or {"content":...}
    \\      --export NAME.html|NAME.jsonl   With exact --session: save the raw active branch
    \\                         privately in the agent exports directory, including hidden data
    \\      --export-presentation   Add a display-only record to the JSONL copy
    \\      --expect-model ID --expect-leaf ID  Resume only an unchanged route and leaf
    \\      --session-id ID    Create a new session with this ID (never overwrite)
    \\  -n, --name NAME        Session title; saved with the next prompt
    \\      --list-sessions    List saved IDs in this project and exit
    \\      --search QUERY     With --list-sessions: tokens, "phrase", or re:PATTERN
    \\      --named --recent --all-projects   Session list filters; all projects emits JSONL
    \\      --import-session PATH   Read source without changing it, save a copy, print ID
    \\      --use-current-cwd  Import only: use this project if the stored directory is missing
    \\      --block-images     Replace inline images with text in model requests only
    \\      --thinking LEVEL   off, minimal, low, medium, high, xhigh, max
    \\      --system-prompt S  Replace the default instructions
    \\  -h, --help             Show this help
    \\  -v, --version          Show version
    \\Not a sandbox. @file attaches that file even outside the working directory.
    \\Visible skill snapshots can be read by exact location, not by directory.
    \\--no-session does not prevent file changes. Project settings cannot authorize tools.
    \\
;

// Keep the offline classifier in sync with the fixed CLI recovery instructions.
pub const outcome_text = .{
    .SessionWriteOutcomeUnknown = "session save not confirmed; inspect the log before retrying",
    .SessionSyncFailed = "session bytes written but sync failed; inspect the log before retrying",
    .SessionCloseFailed = "session close failed; inspect the log before retrying",
    .ProcessOutcomeUnknown = "command outcome unknown; inspect running processes and files before retrying",
    .WriteOutcomeUnknown = "write outcome unknown; inspect the target and sibling .rho-* directories before retrying",
    .AppliedButCleanupFailed = "write applied but cleanup failed; inspect sibling .rho-* directories before continuing",
    .StagingCleanupFailed = "write not published but staging cleanup failed; inspect sibling .rho-* directories",
};

pub const Mode = enum { interactive, text, json, rpc };
pub const Thinking = @import("protocol/message.zig").Thinking;
pub const Tool = enum { read, bash, edit, write, ls, find, grep };
pub const Tools = std.EnumSet(Tool);
pub const defaults = Tools.initMany(&.{ .read, .bash, .edit, .write });
const Option = struct { name: Bytes, value: ?Bytes };
pub const Flag = struct { name: Bytes, boolean: bool };

pub const SessionChoice = union(enum) { memory, recent, open: Bytes, create: Bytes, list, import: Bytes };
pub const TrustCommand = enum { status, yes, no, clear };
pub const Management = union(enum) { trust: TrustCommand, user: Bytes, project: Bytes };
pub const QueueMode = enum { @"one-at-a-time", all };

// Check the setting before resource discovery. A well-formed name may still be unavailable.
pub fn themeNames(value: Bytes) !struct { light: Bytes, dark: Bytes } {
    if (value.len > 256) return error.InvalidTheme;
    const pair = std.mem.cutScalar(u8, value, '/') orelse .{ value, value };
    const light = try trimPipe(pair[0]);
    const dark = try trimPipe(pair[1]);
    for ([_]Bytes{ light, dark }) |name| {
        if (name.len == 0 or name[0] == '-' or std.mem.findAny(u8, name, "/\\") != null) return error.InvalidTheme;
    }
    for (value) |b| if (b < 32 or b == 127) return error.InvalidTheme;
    return .{ .light = light, .dark = dark };
}

pub const Options = struct {
    show_help: bool = false,
    show_version: bool = false,
    print: bool = false,
    selected: ?Mode = null,
    model: ?Bytes = null,
    scope: ?Bytes = null,
    scoped_models: []const @import("models/scope.zig").Member = &.{},
    list_models: ?Bytes = null,
    refresh_models: bool = false,
    auth: ?enum { list, check, login, logout } = null,
    provider: ?@import("protocol/message.zig").ProviderId = null,
    explicit_provider: bool = false,
    openai_shorthand: bool = false,
    expected_model: ?Bytes = null,
    expected_leaf: ?Bytes = null,
    timeouts: @import("providers/http.zig").Timeouts = .{},
    compaction: @import("recovery.zig").Policy = .{},
    retry: @import("retry.zig").Policy = .{},
    warming: ?@import("cache_warming.zig").Policy = null,
    base_url: ?Bytes = null,
    thinking: Thinking = .off,
    block_images: bool = false,
    auto_resize: bool = true,
    invalid_thinking: bool = false,
    explicit_thinking: bool = false,
    agent_dir: ?Bytes = null,
    trust: ?bool = null,
    management: ?Management = null,
    session: ?SessionChoice = null,
    session_search: ?@import("store/session_search.zig").Options = null,
    session_name: ?Bytes = null,
    context_edit: ?Bytes = null,
    export_name: ?Bytes = null,
    presentation: bool = false,
    import_here: bool = false,
    steering: QueueMode = .@"one-at-a-time",
    follow_up: QueueMode = .@"one-at-a-time",
    theme: ?Bytes = null,
    theme_paths: Args = .empty,
    load_themes: bool = false,
    no_themes: bool = false,
    true_color: ?bool = null,
    needs_resources: bool = false,
    no_context_files: bool = false,
    no_skills: bool = false,
    skill_commands: bool = true,
    no_templates: bool = false,
    skill_paths: Args = .empty,
    prompt_paths: Args = .empty,
    tools: Tools = defaults,
    tool_input: ?Bytes = null,
    excluded: Tools = .empty,
    allow_write: bool = false,
    allow_shell: bool = false,
    confirm_effects: bool = false,
    system: ?Bytes = null,
    append: Args = .empty,
    files: Args = .empty,
    messages: Args = .empty,
    resume_flags: Args = .empty,
    unknown: std.ArrayList(Option) = .empty,

    pub fn selectTools(self: *Options, base: Tools) !void {
        const selected = if (self.tool_input) |input| try toolList(input, false, base) else base;
        self.tools = selected.intersectWith(self.excluded.complement());
    }

    pub fn mode(self: Options, in_tty: bool, out_tty: bool) Mode {
        if (self.selected == .rpc or self.selected == .json) return self.selected.?;
        return if (self.print or !in_tty or !out_tty) .text else .interactive;
    }

    // Extension flags are resolved only after registration; no implicit plugin loading.
    pub fn resolveFlags(self: Options, flags: []const Flag) !void {
        if (self.needs_resources) return error.ResourceLoadingNotAvailable;
        for (self.unknown.items) |opt| {
            for (flags) |flag| {
                if (!eql(flag.name, opt.name)) continue;
                if (!flag.boolean and opt.value == null) return error.MissingOptionValue;
                break;
            } else return error.UnknownOption;
        }
    }

    fn positional(self: *Options, a: Allocator, s: Bytes) !void {
        if (std.mem.cutPrefix(u8, s, "@")) |f| {
            if (f.len == 0) return error.MissingFileName;
            try self.files.append(a, f);
        } else try self.messages.append(a, s);
    }
};

fn eql(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}

fn starts(s: Bytes, prefix: Bytes) bool {
    return std.mem.startsWith(u8, s, prefix);
}

fn member(arg: Bytes, names: []const Bytes) bool {
    for (names) |name| if (eql(arg, name)) return true;
    return false;
}

fn take(argv: []const Bytes, i: *usize) !Bytes {
    if (i.* + 1 == argv.len) return error.MissingOptionValue;
    i.* += 1;
    return argv[i.*];
}

pub fn toolList(list: Bytes, exclude: bool, base: Tools) !Tools {
    var result: Tools = .empty;
    var modifiers: ?bool = null;
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |part| {
        const entry = std.mem.trim(u8, part, " \t");
        if (entry.len == 0) continue;
        const signed = entry[0] == '+' or entry[0] == '-';
        if ((exclude and signed) or (modifiers != null and modifiers.? != signed)) return error.UnsupportedToolList;
        if (modifiers == null and signed) result = base;
        modifiers = signed;
        if (eql(entry, "*")) {
            result = .full;
            continue;
        }
        const name = std.meta.stringToEnum(Tool, if (signed) entry[1..] else entry) orelse return error.UnsupportedToolList;
        if (entry[0] == '-') result.remove(name) else result.insert(name);
    }
    return result;
}

fn authCommand(argv: []const Bytes) !Options {
    if (argv.len < 2) return error.InvalidAuthCommand;
    var o: Options = .{};
    o.auth = if (eql(argv[1], "list")) .list else if (eql(argv[1], "check")) .check else if (eql(argv[1], "login")) .login else if (eql(argv[1], "logout")) .logout else return error.InvalidAuthCommand;
    var offline = false;
    var api_key = false;
    var i: usize = 2;
    if (o.auth == .login or o.auth == .logout) {
        if (argv.len < 3 or !eql(argv[2], "openai")) return error.InvalidAuthCommand;
        i = 3;
    }
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eql(arg, "--agent-dir") and o.agent_dir == null) {
            const path = take(argv, &i) catch return error.InvalidAuthCommand;
            if (path.len == 0 or starts(path, "-")) return error.InvalidAuthCommand;
            o.agent_dir = path;
        } else if (o.auth == .login and eql(arg, "--api-key") and !api_key) {
            api_key = true;
        } else if (o.auth != .check) return error.InvalidAuthCommand else if (eql(arg, "--provider") and o.provider == null) {
            if (!eql(take(argv, &i) catch return error.InvalidAuthCommand, "openai")) return error.InvalidAuthCommand;
            o.provider = .openai;
        } else if (eql(arg, "--json") and o.selected == null) {
            o.selected = .json;
        } else if (eql(arg, "--no-refresh") and !offline) {
            offline = true;
        } else return error.InvalidAuthCommand;
    }
    if ((o.auth == .check and o.provider == null) or (o.auth == .login and !api_key)) return error.InvalidAuthCommand;
    return o;
}

/// Lists live in arena, individual arguments borrow argv.
pub fn parse(arena: Allocator, argv: []const Bytes) !Options {
    if (argv.len != 0 and eql(argv[0], "auth")) return authCommand(argv);
    // A metadata GET and cache publication require this complete direct invocation.
    if (argv.len != 0 and eql(argv[0], "--refresh-models")) {
        if ((argv.len != 3 and argv.len != 5) or !eql(argv[1], "--base-url") or argv[2].len == 0 or (argv.len == 5 and (!eql(argv[3], "--agent-dir") or argv[4].len == 0))) return error.InvalidCatalogCommand;
        return .{ .refresh_models = true, .base_url = argv[2], .agent_dir = if (argv.len == 5) argv[4] else null };
    }
    var o: Options = .{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const start = i;
        const arg = argv[i];
        var remember = false;
        if (eql(arg, "--")) {
            for (argv[i + 1 ..]) |s| try o.positional(arena, s);
            break;
        } else if (eql(arg, "--help") or eql(arg, "-h")) {
            o.show_help = true;
        } else if (eql(arg, "--version") or eql(arg, "-v")) {
            o.show_version = true;
        } else if (eql(arg, "--mode")) {
            const name = try take(argv, &i);
            o.selected = std.meta.stringToEnum(Mode, name) orelse return error.InvalidMode;
            if (o.selected == .interactive) return error.InvalidMode;
        } else if (eql(arg, "-p") or eql(arg, "--print")) {
            o.print = true;
            if (i + 1 < argv.len) {
                const next = argv[i + 1];
                if (!starts(next, "@") and (!starts(next, "-") or starts(next, "---")))
                    try o.messages.append(arena, try take(argv, &i));
            }
        } else if (eql(arg, "--agent-dir")) {
            o.agent_dir = try take(argv, &i);
        } else if (member(arg, &.{ "--trust-project", "--set-settings", "--set-project-settings" })) {
            if (o.management != null) return error.ConflictingManagementCommands;
            const value = try take(argv, &i);
            if (eql(arg, "--trust-project")) {
                o.management = .{ .trust = std.meta.stringToEnum(TrustCommand, value) orelse return error.InvalidTrustCommand };
            } else o.management = if (eql(arg, "--set-settings")) .{ .user = value } else .{ .project = value };
        } else if (eql(arg, "--list-models")) {
            if (o.list_models != null) return error.InvalidManagementOptions;
            o.list_models = if (i + 1 < argv.len and !starts(argv[i + 1], "-") and !starts(argv[i + 1], "@")) try take(argv, &i) else "";
        } else if (eql(arg, "--provider")) {
            o.explicit_provider = true;
            o.provider = std.meta.stringToEnum(@import("protocol/message.zig").ProviderId, try take(argv, &i)) orelse return error.UnsupportedProvider;
        } else if (eql(arg, "--cache-warming")) {
            if (o.warming != null) return error.InvalidCacheWarming;
            const raw = try take(argv, &i);
            o.warming = @import("cache_warming.zig").Policy.parse(arena, raw) catch |err| return if (err == error.OutOfMemory) err else error.InvalidCacheWarming;
        } else if (member(arg, &.{ "--request-timeout-ms", "--header-timeout-ms", "--idle-timeout-ms" })) {
            const raw = try take(argv, &i);
            for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidTimeout;
            const ms = std.fmt.parseInt(u32, raw, 10) catch return error.InvalidTimeout;
            if (ms == 0 or ms > 3600000) return error.InvalidTimeout;
            if (eql(arg, "--request-timeout-ms")) o.timeouts.total = ms else if (eql(arg, "--header-timeout-ms")) o.timeouts.headers = ms else o.timeouts.idle = ms;
            remember = true;
        } else if (eql(arg, "--expect-leaf")) {
            const id = try take(argv, &i);
            if (id.len == 0 or id.len > 1024) return error.InvalidEntryId;
            o.expected_leaf = id;
        } else if (eql(arg, "--expect-model")) {
            o.expected_model = try take(argv, &i);
            if (!@import("protocol/message.zig").validModel(o.expected_model.?)) return error.InvalidModel;
        } else if (eql(arg, "--model")) {
            o.model = try take(argv, &i);
            if (!@import("protocol/message.zig").validModel(o.model.?)) return error.InvalidModel;
        } else if (eql(arg, "--base-url")) {
            o.base_url = try take(argv, &i);
        } else if (eql(arg, "--block-images")) {
            o.block_images = true;
            remember = true;
        } else if (eql(arg, "--thinking")) {
            const level = try take(argv, &i);
            if (std.meta.stringToEnum(Thinking, level)) |t| {
                o.thinking = t;
                o.explicit_thinking = true;
                remember = true;
            } else o.invalid_thinking = true;
        } else if (eql(arg, "--system-prompt")) {
            o.system = try take(argv, &i);
            remember = true;
        } else if (eql(arg, "--append-system-prompt")) {
            try o.append.append(arena, try take(argv, &i));
            remember = true;
        } else if (eql(arg, "--export")) {
            if (o.export_name != null) return error.ConflictingManagementCommands;
            o.export_name = try take(argv, &i);
        } else if (eql(arg, "--export-presentation")) {
            o.presentation = true;
        } else if (eql(arg, "--context-edit")) {
            if (o.context_edit != null) return error.ConflictingManagementCommands;
            const target = try take(argv, &i);
            if (target.len == 0 or target.len > 1024) return error.InvalidEntryId;
            o.context_edit = target;
        } else if (eql(arg, "--use-current-cwd")) {
            o.import_here = true;
        } else if (eql(arg, "--name") or eql(arg, "-n")) {
            const name = try trimPipe(try take(argv, &i));
            if (name.len > 4096) return error.InvalidSessionName;
            o.session_name = name;
        } else if (member(arg, &.{ "--search", "--named", "--recent", "--all-projects" })) {
            if (o.session_search == null) o.session_search = .{};
            const filter = &o.session_search.?;
            if (eql(arg, "--search")) {
                filter.query = try take(argv, &i);
            } else if (eql(arg, "--named")) {
                filter.named = true;
            } else if (eql(arg, "--recent")) {
                filter.recent = true;
            } else filter.all = true;
        } else if (member(arg, &.{ "--no-session", "-c", "--continue", "--session", "--session-id", "--list-sessions", "--import-session" })) {
            if (o.session != null) return error.ConflictingSessionOptions;
            if (eql(arg, "--no-session")) o.session = .memory else if (eql(arg, "--list-sessions")) o.session = .list else if (eql(arg, "-c") or eql(arg, "--continue")) o.session = .recent else {
                const value = try take(argv, &i);
                if (value.len == 0) return error.MissingOptionValue;
                o.session = if (eql(arg, "--session")) .{ .open = value } else if (eql(arg, "--session-id")) .{ .create = value } else .{ .import = value };
            }
        } else if (eql(arg, "--skill") or eql(arg, "--prompt-template")) {
            const path = try take(argv, &i);
            if (path.len == 0) return error.MissingOptionValue;
            const target = if (eql(arg, "--skill")) &o.skill_paths else &o.prompt_paths;
            try target.append(arena, path);
        } else if (eql(arg, "--models")) {
            if (o.scope != null) return error.InvalidModelScope;
            const value = try take(argv, &i);
            if (value.len == 0 or value.len > 8192 or starts(value, "--")) return error.InvalidModelScope;
            o.scope = value;
        } else if (eql(arg, "--use-theme")) {
            const value = try take(argv, &i);
            _ = try themeNames(value);
            o.theme = value;
        } else if (eql(arg, "--theme")) {
            const path = try take(argv, &i);
            if (!std.mem.endsWith(u8, path, ".json")) return error.ResourceLoadingNotAvailable;
            if (o.theme_paths.items.len >= 64) return error.LimitExceeded;
            try o.theme_paths.append(arena, path);
        } else if (member(arg, &.{ "--extension", "-e" })) {
            // Recognize Pi resume arguments without pretending to run the requested resources.
            _ = try take(argv, &i);
            o.needs_resources = true;
            remember = true;
        } else if (eql(arg, "--approve") or eql(arg, "-a")) {
            if (o.trust == null) o.trust = true;
        } else if (eql(arg, "--no-approve") or eql(arg, "-na")) {
            o.trust = false;
            remember = true;
        } else if (member(arg, &.{ "--no-context-files", "-nc" })) {
            o.no_context_files = true;
            remember = true;
        } else if (member(arg, &.{ "--no-skills", "-ns" })) {
            o.no_skills = true;
            remember = true;
        } else if (member(arg, &.{ "--no-prompt-templates", "-np" })) {
            o.no_templates = true;
            remember = true;
        } else if (member(arg, &.{ "--no-extensions", "-ne", "--no-mcp", "--no-themes" })) {
            if (eql(arg, "--no-themes")) o.no_themes = true;
            remember = true;
        } else if (eql(arg, "--allow-effects")) {
            // Never persist this in resume_flags or accept it through extension options.
            var effects = std.mem.splitScalar(u8, try take(argv, &i), ',');
            while (effects.next()) |category| {
                if (eql(category, "write")) o.allow_write = true else if (eql(category, "shell")) o.allow_shell = true else return error.UnsupportedEffect;
            }
        } else if (member(arg, &.{ "-nt", "--no-tools", "--no-builtin-tools", "-nbt" })) {
            o.excluded = .full;
            remember = true;
        } else if (member(arg, &.{ "--tools", "-t", "--exclude-tools", "-xt" })) {
            const tools = try take(argv, &i);
            const exclude = eql(arg, "--exclude-tools") or eql(arg, "-xt");
            const list = try toolList(tools, exclude, defaults);
            if (exclude) o.excluded = o.excluded.unionWith(list) else o.tool_input = tools;
            remember = true;
        } else if (starts(arg, "--")) {
            const kv = std.mem.cutScalar(u8, arg[2..], '=');
            const name = if (kv) |pair| pair[0] else arg[2..];
            var value: ?Bytes = if (kv) |pair| pair[1] else null;
            if (name.len == 0) return error.UnknownOption;
            if (kv == null and i + 1 < argv.len and !starts(argv[i + 1], "-") and !starts(argv[i + 1], "@"))
                value = try take(argv, &i);
            try o.unknown.append(arena, .{ .name = name, .value = value });
        } else if (starts(arg, "-")) {
            return error.UnknownOption;
        } else if (!o.print and o.messages.items.len == 0 and eql(arg, "auth")) {
            // A misplaced management command must not be sent to the configured model.
            return error.InvalidAuthCommand;
        } else try o.positional(arena, arg);
        if (remember) try o.resume_flags.appendSlice(arena, argv[start .. i + 1]);
    }
    if ((o.expected_model == null) != (o.expected_leaf == null)) return error.InvalidModelExpectation;
    if (o.expected_model != null and (o.provider == null or o.model != null or o.session == null or o.session.? != .open)) return error.InvalidModelExpectation;
    // Interpret provider shorthand only on direct argv. A project model string is never a route.
    if (o.model) |name| {
        if (o.provider == null) {
            if (std.mem.cutPrefix(u8, name, "openai/")) |model| {
                o.provider = .openai;
                o.openai_shorthand = true;
                o.model = model;
            } else {
                o.provider = .local;
                o.model = std.mem.cutPrefix(u8, name, "local/") orelse name;
            }
        }
        if (o.model.?.len == 0) return error.InvalidModel;
    }
    if (o.base_url != null) {
        if (o.provider == .openai) return error.ProviderEndpointConflict;
        o.provider = .local;
    }
    if (o.warming != null and (o.provider != .local or o.model == null or o.base_url == null)) return error.InvalidCacheRoute;
    try o.selectTools(defaults);
    if (o.list_models != null and (o.management != null or o.session != null or o.selected == .rpc or o.print or o.model != null or o.session_name != null or o.files.items.len != 0 or o.messages.items.len != 0 or o.explicit_thinking or o.invalid_thinking or o.system != null or o.append.items.len != 0 or o.allow_write or o.allow_shell or o.warming != null)) return error.InvalidManagementOptions;
    if (o.management != null and o.session != null) return error.InvalidManagementOptions;
    if (o.session_search != null and (o.session == null or o.session.? != .list)) return error.InvalidManagementOptions;
    if ((o.presentation or o.export_name != null) and (o.export_name == null or o.context_edit != null)) return error.InvalidManagementOptions;
    if ((o.context_edit != null or o.export_name != null) and (o.session == null or o.session.? != .open or o.expected_model != null or o.provider != null or o.explicit_thinking or o.system != null or o.append.items.len != 0)) return error.InvalidManagementOptions;
    const admin = o.management != null or o.context_edit != null or o.export_name != null or (o.session != null and (o.session.? == .list or o.session.? == .import));
    if ((o.theme != null or o.theme_paths.items.len != 0) and (admin or o.list_models != null or o.refresh_models)) return error.InvalidManagementOptions;
    if (o.scope != null and (admin or o.list_models != null or o.expected_model != null)) return error.InvalidManagementOptions;
    if (o.import_here and (o.session == null or o.session.? != .import)) return error.InvalidManagementOptions;
    if (admin and (o.session_name != null or o.print or o.selected != null or o.messages.items.len != 0 or o.files.items.len != 0 or o.allow_write or o.allow_shell)) return error.InvalidManagementOptions;
    if (o.selected == .rpc and (o.files.items.len != 0 or o.messages.items.len != 0)) return error.RpcTakesStdin;
    return o;
}

pub fn whitespace(cp: u21) bool {
    return switch (cp) {
        9...13, 32, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

/// ECMAScript trim for the pipe only, not argv or attachment contents.
pub fn trimPipe(input: Bytes) !Bytes {
    const view = try std.unicode.Utf8View.init(input);
    var it = view.iterator();
    var start: ?usize = null;
    var end: usize = 0;
    while (it.i < input.len) {
        const pos = it.i;
        if (!whitespace(it.nextCodepoint().?)) {
            if (start == null) start = pos;
            end = it.i;
        }
    }
    return input[start orelse 0 .. end];
}

/// Only the caller trims piped stdin. The remaining positional messages are distinct prompts.
pub fn initial(a: Allocator, stdin: Bytes, files: Bytes, messages: []const Bytes) !Bytes {
    return std.mem.concat(a, u8, &.{ stdin, files, if (messages.len != 0) messages[0] else "" });
}

test "Pi option boundaries, exact resume flags and mode precedence" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const o = try parse(a, &.{ "-p", "---\na: b\n---", "-p", "--model", "m", "@first", "--thinking", "wrong", "-t", "read", "--no-tools", "--", "--model", "@second" });
    try t.expectEqualStrings("---\na: b\n---", o.messages.items[0]);
    try t.expectEqualStrings("--model", o.messages.items[1]);
    try t.expectEqualStrings("m", o.model.?);
    try t.expect(o.invalid_thinking and o.tools.count() == 0);
    try t.expectEqualDeep(@as([]const Bytes, &.{ "first", "second" }), o.files.items);
    try t.expectEqualDeep(@as([]const Bytes, &.{ "-t", "read", "--no-tools" }), o.resume_flags.items);
    try t.expectEqual(.json, (try parse(a, &.{ "-p", "--mode", "json" })).mode(true, true));
    try t.expectEqual(.rpc, (try parse(a, &.{ "--mode", "rpc", "-p" })).mode(false, false));
    try t.expectEqual(.text, (Options{}).mode(true, false));
    try t.expectEqual(.text, (Options{}).mode(false, true));
    try t.expectEqual(.interactive, (Options{}).mode(true, true));
    try t.expectError(error.InvalidMode, parse(a, &.{ "--mode", "x" }));
    try t.expectError(error.UnknownOption, parse(a, &.{"-z"}));
    try t.expectError(error.RpcTakesStdin, parse(a, &.{ "--mode", "rpc", "@file" }));
}

test "tool selection cannot grant writes, exclusions win, resume cannot inherit authorization" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const o = try parse(a, &.{ "--exclude-tools", "write", "--allow-effects", "write", "-t", "-read,+write" });
    try t.expect(o.allow_write and !o.allow_shell and o.tools.contains(.edit) and !o.tools.contains(.write) and !o.tools.contains(.read));
    try t.expectEqualDeep(@as([]const Bytes, &.{ "--exclude-tools", "write", "-t", "-read,+write" }), o.resume_flags.items);
    try t.expect(!(try parse(a, o.resume_flags.items)).allow_write);
    try t.expect(!(try parse(a, &.{ "-t", "write,edit", "--", "--allow-effects", "write" })).allow_write);
    try t.expectEqual(0, (try parse(a, &.{ "--no-tools", "-t", "*", "--allow-effects", "write" })).tools.count());
    try t.expectError(error.UnsupportedToolList, parse(a, &.{ "-t", "read,+write" }));
    const approval = try parse(a, &.{ "--approve", "--no-approve", "--approve", "--agent-dir", "other" });
    try t.expect(!approval.trust.?);
    try t.expectEqualDeep(@as([]const Bytes, &.{"--no-approve"}), approval.resume_flags.items);
    const both = try parse(a, &.{ "--allow-effects", "shell,write", "-t", "bash" });
    try t.expect(both.allow_shell and both.allow_write and both.tools.count() == 1);
    try t.expect(!(try parse(a, both.resume_flags.items)).allow_shell);
    for ([_]Bytes{ "", "shell,other", "write,,shell", "*", "write,", "other" }) |arg| try t.expectError(error.UnsupportedEffect, parse(a, &.{ "--allow-effects", arg }));
}

test "extension flag registration and literal first message" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const resources = try parse(a, &.{ "--model", "m", "-e", "./relative.ts", "-ns", "--api-key", "not-a-real-key" });
    try std.testing.expectEqualDeep(@as([]const Bytes, &.{ "-e", "./relative.ts", "-ns" }), resources.resume_flags.items);
    try std.testing.expectError(error.ResourceLoadingNotAvailable, resources.resolveFlags(&.{}));
    try std.testing.expectEqualStrings("A\n B", try trimPipe("\u{feff}　A\n B\u{a0}\n"));
    const o = try parse(a, &.{ "--ext=x=y", "--flag", "@a", "def", "ghi" });
    try std.testing.expectEqualStrings("x=y", o.unknown.items[0].value.?);
    try std.testing.expectError(error.UnknownOption, o.resolveFlags(&.{}));
    try o.resolveFlags(&.{ .{ .name = "ext", .boolean = false }, .{ .name = "flag", .boolean = true } });
    try std.testing.expectError(error.MissingOptionValue, o.resolveFlags(&.{ .{ .name = "ext", .boolean = true }, .{ .name = "flag", .boolean = false } }));
    try std.testing.expectEqualStrings("a", o.files.items[0]);
    try std.testing.expectEqualStrings("abc\nXdef", try initial(a, "abc\n", "X", o.messages.items));
}
