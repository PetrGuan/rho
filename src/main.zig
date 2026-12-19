const std = @import("std");
const cli = @import("cli.zig");
const config = @import("config.zig");
const os = @import("platform.zig");
const limits = @import("limits.zig");
const attachments = @import("attachments.zig");
const modes = @import("modes.zig");
const Output = modes.Output;
const rpc = @import("rpc.zig");
const session = @import("session.zig");
const store = @import("store/journal.zig");
const msg = @import("protocol/message.zig");
const tools = @import("tools/runner.zig");
const events = @import("protocol/events.zig");
const http = @import("providers/http.zig");
const Bytes = []const u8;
const headless = @import("features").headless;

pub fn main(init: std.process.Init.Minimal) u8 {
    return start(init, false);
}

pub fn start(init: std.process.Init.Minimal, comptime replay: bool) u8 {
    os.installSignals();
    const status = run(init, replay) catch |err| blk: {
        const message: Bytes = switch (err) {
            error.SessionBusy => "another process holds the session; no changes made",
            error.SessionWriteOutcomeUnknown => "session save not confirmed; inspect the log before retrying",
            error.SessionSyncFailed => "session bytes written but sync failed; inspect the log before retrying",
            error.SessionCloseFailed => "session close failed; inspect the log before retrying",
            error.MissingSessionCwd => "MissingSessionCwd: stored directory is missing; use --use-current-cwd to import a copy here",
            error.SessionProjectMismatch => "the saved working directory differs; open the session from its original project",
            error.IncompleteSessionTurn => "session has unfinished tool calls; inspect the previous run before continuing",
            error.UseImportSession => "use --import-session FILE for an explicit read-only import",
            error.InvalidUserSettings => "cannot read, validate or update user settings.json; check JSON and private permissions",
            error.InvalidProjectSettings => "cannot read, validate or update project .rho/settings.json",
            error.InvalidContextFile => "cannot safely load AGENTS.md or CLAUDE.md; check instruction files or pass --no-context-files",
            error.InvalidTemplateFile => "cannot safely load a prompt template; check its permissions, remove the explicit path or use --no-prompt-templates for defaults",
            error.InvalidSkillFile => "cannot safely load a skill; check its permissions, remove the explicit path or use --no-skills for defaults",
            error.InvalidTrustStore => "cannot read, validate or update user trust.json",
            error.NoUserState, error.AgentDirInProject => "choose a private --agent-dir outside the project and Pi directories",
            error.ExpectedModelAndLoopbackBaseUrl => "pass --model ID and a loopback --base-url, or explicitly select --model openai/ID (see --help)",
            error.MissingOpenAIKey => "set OPENAI_API_KEY for explicitly selected OpenAI requests",
            error.InvalidOpenAIKey => "invalid OpenAI bearer key format",
            error.AmbiguousProvider => "cannot rule out a local endpoint; use --provider local --model openai/ID or --provider openai --model ID",
            error.ProviderEndpointConflict => "--base-url is only for local models; OpenAI uses its fixed HTTPS endpoint",
            error.ResumeLeafChanged => "session advanced since this terminal report; explicitly choose the session, model and endpoint again",
            error.ExplicitModelRequired => "saved session and launch provider/model differ; explicitly choose --model to send this history",
            error.RipgrepUnavailable => "grep requires a trusted rg executable outside the project on PATH",
            error.FdUnavailable => "find requires a trusted fd executable outside the project on PATH",
            error.HeadlessRequiresMode => "headless build: pass -p, --mode json or --mode rpc",
            error.MissingPrompt => "provide a prompt, @file or piped input",
            error.UnsupportedEffect => "use --allow-effects write,shell or either category alone; shell is unrestricted",
            error.ProcessOutcomeUnknown => "command outcome unknown; inspect running processes and files before retrying",
            error.WriteOutcomeUnknown => "write outcome unknown; inspect the target and sibling .rho-* directories before retrying",
            error.AppliedButCleanupFailed => "write applied but cleanup failed; inspect sibling .rho-* directories before continuing",
            error.StagingCleanupFailed => "write not published but staging cleanup failed; inspect sibling .rho-* directories",
            else => @errorName(err),
        };
        var buf: [512]u8 = undefined;
        diagnostic(std.fmt.bufPrint(&buf, "rho: {s}\n", .{message}) catch "rho: error\n");
        break :blk @as(u8, 1);
    };
    const sig = os.signalStatus();
    return if (sig != 0) sig else status;
}

fn diagnostic(text: Bytes) void {
    if (headless) os.write(2, text) catch {} else @import("platform/tty.zig").diagnostic(text);
}

fn piped(a: std.mem.Allocator, tty: bool) !Bytes {
    if (tty) return "";
    var data: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = try os.read(0, &buf);
        if (n == 0) break;
        try limits.append(a, &data, buf[0..n], limits.max.frame);
    }
    return cli.trimPipe(data.items);
}

fn run(init: std.process.Init.Minimal, comptime replay: bool) !u8 {
    const gpa = std.heap.c_allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const argv = try init.args.toSlice(a);
    const args = try a.alloc(Bytes, argv.len - 1);
    for (argv[1..], args) |v, *s| {
        if (!std.unicode.utf8ValidateSlice(v)) return error.InvalidUtf8;
        s.* = v;
    }
    var options = try cli.parse(a, args);
    if (options.show_version or options.show_help) {
        try os.write(1, if (options.show_version) cli.version else cli.help);
        if (!options.show_version) try os.write(1, if (headless) "Headless build: pass -p, --mode json or --mode rpc on a terminal.\n" else @import("tui/interactive.zig").help);
        return 0;
    }
    try options.resolveFlags(&.{});
    if (options.invalid_thinking) try os.write(2, "rho: warning: invalid thinking level\n");
    const tty = std.c.isatty(0) != 0;
    const mode = options.mode(tty, std.c.isatty(1) != 0);
    options.confirm_effects = !headless and mode == .interactive and @import("platform/tty.zig").canAsk();
    var cwd_buf: [std.posix.PATH_MAX]u8 = undefined;
    const cwd = try os.cwd(&cwd_buf);
    if (!std.unicode.utf8ValidateSlice(cwd)) return error.InvalidUtf8;
    const edit_input = if (options.context_edit != null) try piped(a, tty) else "";
    if (options.context_edit != null and edit_input.len == 0) return error.ExpectedContextEditJson;
    const explicit_model = options.model != null;
    const startup = try config.start(a, gpa, cwd, &options, null);
    if (startup.handled) return 0;
    const defaults: rpc.Defaults = .{ .model = options.model orelse if (replay) "mock" else "", .thinking = @tagName(options.thinking), .explicit_model = explicit_model, .explicit_thinking = options.explicit_thinking };
    var history: msg.History = .{};
    defer history.deinit(gpa);
    var journal: ?store.Journal = null;
    defer if (journal) |*book| book.deinit();
    const choice = options.session;
    if (choice == null or choice.? != .memory) {
        if (startup.user) |user| {
            const location = try user.sessions(a, cwd);
            if (choice) |selected| switch (selected) {
                .list => {
                    for (try store.list(a, gpa, location, cwd)) |row| {
                        try os.write(1, row.id);
                        try os.write(1, "\n");
                    }
                    return 0;
                },
                .import => |file| {
                    var problem: usize = 0;
                    const imported = @import("store/import.zig").copy(a, gpa, location, cwd, file, options.import_here, &problem, &.{}) catch |err| return sessionError(err, problem);
                    try os.write(1, imported);
                    try os.write(1, "\n");
                    return 0;
                },
                else => {},
            };
            journal = try store.Journal.init(gpa, location, cwd, if (choice != null and choice.? == .create) choice.?.create else null);
            if (choice != null and choice.? == .create) try journal.?.expectNew();
            if (choice != null and (choice.? == .recent or choice.? == .open)) {
                const book = &journal.?;
                if (options.context_edit) |target| {
                    const entry = book.editFile(choice.?.open, target, edit_input, &.{}) catch |err| return sessionError(err, book.problem);
                    try book.finish();
                    try os.write(1, entry);
                    try os.write(1, "\n");
                    return 0;
                }
                const prior = book.restore(if (choice.? == .open) choice.?.open else null, &history) catch |err| return sessionError(err, book.problem);
                try book.warnDamaged();
                if (options.session_name == null) options.session_name = prior.title;
                if (options.expected_model) |expected| {
                    if (prior.provider != options.provider or prior.model == null or !std.mem.eql(u8, prior.model.?, expected)) return error.ExplicitModelRequired;
                    const leaf = book.index.leaf() orelse return error.ResumeLeafChanged;
                    if (!std.mem.eql(u8, book.index.nodes.items[leaf].id, options.expected_leaf.?)) return error.ResumeLeafChanged;
                    options.model = expected;
                } else if (!explicit_model and book.file != null) {
                    const name = try prior.resumeModel(@tagName(options.provider.?), defaults.model);
                    options.model = try a.dupe(u8, name);
                }
                if (!options.explicit_thinking and prior.provider == options.provider) if (prior.thinking) |level| {
                    options.thinking = level;
                };
            }
        } else if (choice != null) return error.NoUserState;
    }
    const outcome = runAgent(a, gpa, replay, mode, tty, cwd, options, &history, if (journal) |*book| book else null, defaults, startup);
    if (journal) |*book| try book.finish();
    return outcome;
}

fn sessionError(err: anyerror, line: usize) anyerror {
    if (line != 0) {
        var buf: [64]u8 = undefined;
        os.write(2, std.fmt.bufPrint(&buf, "rho: session line {d}: ", .{line}) catch return err) catch {};
    }
    return err;
}

fn runAgent(a: std.mem.Allocator, gpa: std.mem.Allocator, comptime replay: bool, mode: cli.Mode, tty: bool, cwd: Bytes, options: cli.Options, history: *msg.History, journal: ?*store.Journal, defaults: rpc.Defaults, startup: config.Startup) !u8 {
    if (headless and mode == .interactive) return error.HeadlessRequiresMode;
    const model = options.model orelse if (replay) "mock" else "";
    const provider_id = options.provider.?;
    if (mode != .interactive and mode != .rpc and !replay and ((provider_id == .local and options.base_url == null) or model.len == 0)) return error.ExpectedModelAndLoopbackBaseUrl;
    var provider = if (replay) try @import("replay.zig").Replay.init(a) else try http.Http.init(a, provider_id, options.base_url, options.timeouts);
    defer if (replay) provider.dispose();
    const Transport = @TypeOf(provider);
    var registry: [7]tools.Tool = undefined;
    var count: usize = 0;
    const can_edit = (options.allow_write or options.confirm_effects) and options.tools.contains(.edit);
    const can_write = (options.allow_write or options.confirm_effects) and options.tools.contains(.write);
    const can_shell = (options.allow_shell or options.confirm_effects) and options.tools.contains(.bash);
    var scope = if (can_edit or can_write or can_shell) try tools.WriteScope.open(cwd, can_edit, can_write, can_shell) else null;
    defer if (scope) |*s| s.close();
    if (scope) |*s| {
        s.policy.files = (can_write or can_edit) and !options.allow_write;
        s.policy.shell = can_shell and !options.allow_shell;
    }
    for ([_]bool{ options.tools.contains(.read), can_shell, can_edit, can_write }, [_]tools.Tool{ tools.read, tools.bash, tools.edit, tools.write }) |allowed, tool| {
        if (!allowed) continue;
        registry[count] = tool;
        count += 1;
    }
    var searches: [3]tools.search.Program = undefined;
    inline for (.{ .ls, .find, .grep }, &searches) |kind, *program| {
        if (options.tools.contains(kind)) {
            program.* = try tools.search.Program.init(a, kind, cwd);
            registry[count] = tools.searchTool(program);
            count += 1;
        }
    }
    const instructions = options.system orelse if (count == 0)
        "You are a coding assistant. No tools are available."
    else if (can_shell)
        "You are a coding assistant. Use only the declared tools. Run commands with bash in the project directory. Prefer targeted edits, verify changes, and report actual tool results."
    else if (scope != null)
        "You are a coding assistant. Use only the declared tools in the current directory. Prefer targeted edits to overwrites. Report changes only after successful tool results. No shell is available."
    else if (count != 1 or !options.tools.contains(.read))
        "You are a coding assistant. Use only the declared read-only tools to inspect the project. Do not claim to have run commands or changed files."
    else
        "You are a coding assistant. Use read to inspect text files in the current directory. Do not claim to have executed commands or made changes.";
    var system: std.ArrayList(u8) = .empty;
    try system.appendSlice(a, instructions);
    if (scope) |s| if (s.policy.files or s.policy.shell) {
        try system.appendSlice(a, "\nSide effects may require one-time user approval in the terminal. Never ask the user to type a code in chat. Respect rejections; do not retry an operation without new user instructions.");
    };
    for (options.append.items) |part| {
        try system.appendSlice(a, "\n\n");
        try system.appendSlice(a, part);
    }

    // Management commands never need discovery. Keep resource scope separate from settings.
    const discover = !options.no_context_files or !options.no_skills or !options.no_templates;
    const bound = if (discover and startup.project_root != null and try @import("store/directory.zig").projectResourcesAllowed(a, cwd, startup.user)) startup.project_root else null;
    if (!options.no_context_files) @import("instructions.zig").append(a, gpa, &system, cwd, startup.user, bound) catch |err| switch (err) {
        error.Aborted, error.OutOfMemory => return err,
        else => return error.InvalidContextFile,
    };
    const catalog = try @import("resources.zig").load(a, gpa, cwd, &options, startup.user, bound != null);
    if (catalog.warnings.len != 0) try os.write(2, catalog.warnings);
    var snapshots: @import("tools/read.zig").Snapshots = .empty;
    if (options.tools.contains(.read)) {
        for (catalog.commands) |cmd| if (cmd.source == .skill and !cmd.document.manual) {
            try snapshots.put(a, cmd.sourceInfo.path, cmd.document.raw);
        };
        if (snapshots.count() != 0) {
            registry[0].ctx = &snapshots;
            try catalog.appendSkills(a, &system);
        }
    }

    var agent: session.Session = .{
        .gpa = gpa,
        .cwd = cwd,
        .history = history.*,
        .journal = journal,
        .title = options.session_name,
        .explicit_model = defaults.explicit_model,
        .compaction = options.compaction,
        .retry_policy = options.retry,
        .system = try modes.instructions(a, system.items, @tagName(provider_id), model, cwd),
        .model = .{ .id = model, .provider = @tagName(provider_id), .thinking = @tagName(options.thinking), .images = if (options.block_images) .blocked else .enabled, .require_finish = if (replay) provider.script.require_finish else true },
        .provider = .{ .ctx = &provider, .send = Transport.send, .check = if (replay) null else Transport.check, .credential = if (replay) null else Transport.credential },
        .registry = registry[0..count],
        .writes = if (scope) |*s| s else null,
        .steering = .{ .mode = if (options.steering == .all) .all else .one },
        .follow_up = .{ .mode = if (options.follow_up == .all) .all else .one },
    };
    history.* = .{};
    defer agent.deinit();
    // RPC has joined its worker here. Never attempt to repair a broken protocol stream.
    errdefer if (agent.request_uncertain) {
        diagnostic(modes.request_warning);
    };
    var out: Output = .{ .mode = mode, .session = &agent, .listeners = &.{}, .catalog = catalog };
    var listeners: [2]events.Listener = undefined;
    listeners[0] = .{ .ctx = &out, .notify = Output.notify };
    if (replay) {
        listeners[1] = .{ .ctx = &provider, .notify = Transport.onEvent };
        agent.hooks = .{ .ctx = &provider, .bind = Transport.bind, .preflight = Transport.preflight, .finalText = Transport.finalText };
    }
    out.listeners = listeners[0..if (replay) 2 else 1];
    if (mode == .rpc) {
        const base_system = if (std.mem.eql(u8, model, defaults.model)) agent.system else try modes.instructions(a, system.items, @tagName(provider_id), defaults.model, cwd);
        try rpc.serve(&out, .{ .defaults = defaults, .base_system = base_system, .prefix = system.items, .hooks = if (replay) provider.rpcHooks() else .{} });
        return 0;
    }
    const stdin = try piped(a, tty);
    const files = try attachments.collect(a, cwd, options.files.items);
    const messages = options.messages.items;
    const initial = try cli.initial(a, stdin, files.text, messages);
    const rest = messages[@min(messages.len, 1)..];
    if (!headless and mode == .interactive) return @import("tui/interactive.zig").serve(&out, initial, files.images, rest, &options);
    try out.bind();
    return out.print(initial, files.images, rest);
}

test {
    if (!headless) _ = @import("tui/interactive.zig");
    _ = cli;
    _ = config;
    _ = @import("store/trust.zig");
    _ = store;
    _ = @import("store/compaction.zig");
    _ = @import("store/memory.zig");
    _ = @import("compaction.zig");
    _ = @import("retry.zig");
    _ = @import("recovery.zig");
    _ = @import("templates.zig");
    _ = @import("frontmatter.zig");
    _ = rpc;
    _ = @import("rpc_client.zig");
    _ = http;
    _ = @import("replay.zig");
    _ = @import("protocol/wire.zig");
    _ = @import("providers/chat_test.zig");
    _ = @import("tools/read.zig");
    _ = @import("tools/edit_test.zig");
    _ = @import("tools/replace_test.zig");
    _ = @import("tools/mutation_queue.zig");
    _ = @import("runtime.zig");
    _ = @import("tools/schema.zig");
    _ = @import("tools/runner_test.zig");
    _ = @import("session_test.zig");
    _ = @import("boundary_test.zig");
    _ = @import("failure_test.zig");
    _ = @import("scale_test.zig");
}
