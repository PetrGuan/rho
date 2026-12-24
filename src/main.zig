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
const openai = @import("auth/openai.zig");
const routing = @import("models/virtual.zig");
const Bytes = []const u8;
const headless = @import("features").headless;
// Only Zig hosts can attach a recorder; the shipped CLI has no consumer.
pub const omit_telemetry = !@import("builtin").is_test;
pub const omit_virtual = !@import("builtin").is_test;
comptime {
    if (@import("root") == @This() and omit_telemetry) std.debug.assert(@sizeOf(@import("telemetry.zig").Span) == 0);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    return start(init, false);
}

pub fn start(init: std.process.Init.Minimal, comptime replay: bool) u8 {
    os.installSignals();
    var parsing = true;
    const status = run(init, replay, &parsing) catch |err| blk: {
        const message: Bytes = switch (err) {
            error.SessionBusy => "another process holds the session; no changes made",
            error.SessionWriteOutcomeUnknown => cli.outcome_text.SessionWriteOutcomeUnknown,
            error.SessionSyncFailed => cli.outcome_text.SessionSyncFailed,
            error.SessionCloseFailed => cli.outcome_text.SessionCloseFailed,
            error.MissingSessionCwd => "MissingSessionCwd: stored directory is missing; use --use-current-cwd to import a copy here",
            error.SessionProjectMismatch => "the saved working directory differs; open the session from its original project",
            error.IncompleteSessionTurn => "session has unfinished tool calls; inspect the previous run before continuing",
            error.UseImportSession => "use --import-session FILE for an explicit read-only import",
            error.ReportOutcomeUnknown => "report delivery not confirmed; check the local receiver before retrying",
            error.ReportConfirmationMismatch => "report or destination changed; review the preview again (nothing sent)",
            error.InvalidUserSettings => "cannot read, validate or update user settings.json; check JSON and private permissions",
            error.InvalidProjectSettings => "cannot read, validate or update project .rho/settings.json",
            error.InvalidContextFile => "cannot safely load AGENTS.md or CLAUDE.md; check instruction files or pass --no-context-files",
            error.InvalidExportName => "use a plain export filename such as session.html or session.jsonl, not a path",
            error.IncompleteSessionExport => "session contains damaged records; no export created",
            error.ExportSavedButUnreported => "export saved; could not print path, check the private exports directory",
            error.InvalidTemplateFile => "cannot safely load a prompt template; check its permissions, remove the explicit path or use --no-prompt-templates for defaults",
            error.InvalidSkillFile => "cannot safely load a skill; check its permissions, remove the explicit path or use --no-skills for defaults",
            error.InvalidTrustStore => "cannot read, validate or update user trust.json",
            error.NoUserState, error.AgentDirInProject => "choose a private --agent-dir outside the project and Pi directories",
            error.ExpectedModelAndLoopbackBaseUrl => "pass --model ID and a loopback --base-url, or explicitly select --model openai/ID (see --help)",
            error.MissingOpenAIKey => "provide a stored OpenAI API key or set OPENAI_API_KEY",
            error.CredentialChanged => "credentials changed; check the account and restart before sending more history",
            error.UnsupportedCredentialSource => "stored credential unavailable; not falling back to the environment",
            error.RotationNeedsReview => "credential state needs review; not falling back to the environment",
            error.InvalidOpenAIKey => "invalid OpenAI bearer key format",
            error.LoginRequiresTerminal => "API key login requires the standard build on one foreground controlling terminal",
            error.AmbiguousProvider => "cannot rule out a local endpoint; use --provider local --model openai/ID or --provider openai --model ID",
            error.ProviderEndpointConflict => "--base-url is only for local models; OpenAI uses its fixed HTTPS endpoint",
            error.ResumeLeafChanged => "session advanced since this terminal report; explicitly choose the session, model and endpoint again",
            error.ExplicitModelRequired => "saved session and launch provider/model differ; explicitly choose --model to send this history",
            error.InvalidModelScope => "use --models with 1 to 32 comma-separated catalog references",
            error.ModelNotFound => "no matching model; check exact catalog IDs or local patterns with --list-models",
            error.InvalidModelPattern => "invalid local model pattern; use *, ?, [a-z] or ** path components",
            error.ModelScopeLimit => "model scope is too large; narrow --models",
            error.LocalScopeRequired => "model patterns require a local provider",
            error.NotChatModel => "model is not a chat model; see --list-models",
            error.UnsupportedModelAdapter => "selected model needs an unavailable protocol adapter; see --list-models",
            error.ModelProviderRequired => "--models cannot choose a provider or paid default; specify --provider and --model",
            error.InvalidSelectionCatalog => "model catalog is incomplete; check --list-models before choosing a model",
            error.RipgrepUnavailable => "grep requires a trusted rg executable outside the project on PATH",
            error.FdUnavailable => "find requires a trusted fd executable outside the project on PATH",
            error.HeadlessRequiresMode => "headless build: pass -p, --mode json or --mode rpc",
            error.MissingPrompt => "provide a prompt, @file or piped input",
            error.UnsupportedEffect => "use --allow-effects write,shell or either category alone; shell is unrestricted",
            error.ProcessOutcomeUnknown => cli.outcome_text.ProcessOutcomeUnknown,
            error.WriteOutcomeUnknown => cli.outcome_text.WriteOutcomeUnknown,
            error.AppliedButCleanupFailed => cli.outcome_text.AppliedButCleanupFailed,
            error.StagingCleanupFailed => cli.outcome_text.StagingCleanupFailed,
            else => @errorName(err),
        };
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "rho: {s}\n", .{message}) catch "rho: error\n";
        // Even an invalid option can arrive with an inherited, undrained stderr pipe.
        if (parsing) @import("platform/listing.zig").send(2, &.{line}, 200) catch {} else diagnostic(line);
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

fn run(init: std.process.Init.Minimal, comptime replay: bool, parsing: *bool) !u8 {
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
    if (args.len != 0 and std.mem.eql(u8, args[0], "--bug-report")) {
        parsing.* = false;
        return @import("bug_report.zig").run(a, gpa, args[1..], replay);
    }
    var options = try cli.parse(a, args);
    if (options.show_version or options.show_help) {
        try os.write(1, if (options.show_version) cli.version else cli.help);
        if (!options.show_version) try os.write(1, if (headless) "Headless build: pass -p, --mode json or --mode rpc on a terminal.\n" else @import("tui/interactive.zig").help);
        return 0;
    }
    try options.resolveFlags(&.{});
    if (options.warming != null and options.selected != .rpc) return error.InvalidCacheRoute;
    if (options.invalid_thinking) try os.write(2, "rho: warning: invalid thinking level\n");
    const tty = std.c.isatty(0) != 0;
    const mode = options.mode(tty, std.c.isatty(1) != 0);
    options.load_themes = !headless and mode == .interactive;
    if ((options.theme != null or options.theme_paths.items.len != 0) and !options.load_themes) return error.ThemeRequiresInteractiveMode;
    options.confirm_effects = !headless and mode == .interactive and @import("platform/tty.zig").canAsk();
    if (options.auth == .check) {
        const status = openai.Status.check(gpa, options.agent_dir);
        const text = if (options.selected == .json) try @import("protocol/wire.zig").encode(a, status) else @tagName(status.status);
        try @import("platform/listing.zig").send(1, &.{ text, "\n" }, 5000);
        return @backingInt(status.status);
    }
    var cwd_buf: [std.posix.PATH_MAX]u8 = undefined;
    const cwd = try os.cwd(&cwd_buf);
    if (!std.unicode.utf8ValidateSlice(cwd)) return error.InvalidUtf8;
    if (options.auth) |operation| {
        const user = try @import("store/directory.zig").Location.agent(a, cwd, options.agent_dir) orelse return error.NoUserState;
        var auth = try @import("auth/store.zig").Store.init(user);
        defer auth.deinit();
        if (operation == .login or operation == .logout) return @import("auth/command.zig").run(&auth, operation == .login, headless);
        const metadata = try auth.list(&.{});
        try @import("platform/listing.zig").send(1, &.{ try @import("protocol/wire.zig").encode(a, metadata), "\n" }, 5000);
        return 0;
    }
    if (options.list_models != null) return @import("models/inventory.zig").list(a, gpa, cwd, &options);
    if (options.refresh_models) {
        if (replay) return error.CatalogRefreshUnavailable;
        try @import("providers/catalog_http.zig").run(a, gpa, cwd, options.agent_dir, options.base_url.?);
        return 0;
    }
    parsing.* = false;
    if (options.export_name) |name| {
        try @import("store/export.zig").offline(a, gpa, cwd, options.agent_dir, options.session.?.open, name, options.presentation);
        return 0;
    }
    const edit_input = if (options.context_edit != null) try piped(a, tty) else "";
    if (options.context_edit != null and edit_input.len == 0) return error.ExpectedContextEditJson;
    const explicit_model = options.model != null;
    var launch = options;
    var startup = try config.start(a, gpa, cwd, &options, null);
    defer startup.close();
    if (startup.handled) return 0;
    var configured = options;
    parsing.* = true;
    @import("models/select.zig").apply(a, gpa, cwd, startup.user, &launch, &options) catch |err| switch (err) {
        error.AmbiguousModelReported => return 1,
        else => return err,
    };
    parsing.* = false;
    // Reload must compare the effective CLI override, without resolving the catalog again.
    if (options.explicit_thinking and !launch.explicit_thinking) {
        launch.explicit_thinking = true;
        launch.thinking = options.thinking;
        configured.thinking = options.thinking;
    }
    const defaults: rpc.Defaults = .{
        .model = options.model orelse if (replay) "mock" else "",
        .thinking = @tagName(options.thinking),
        .explicit_model = explicit_model,
        .explicit_thinking = options.explicit_thinking,
        .unscoped_model = configured.model orelse if (replay) "mock" else "",
        .unscoped_thinking = @tagName(configured.thinking),
    };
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
                    if (options.session_search) |filter| {
                        const hits = try @import("store/session_search.zig").search(a, gpa, user, cwd, filter, &.{});
                        var output: std.ArrayList(u8) = .empty;
                        for (hits) |hit| {
                            const line = if (filter.all) try std.json.Stringify.valueAlloc(a, .{ .cwd = hit.cwd, .id = hit.id, .name = hit.name }, .{ .escape_unicode = true }) else hit.id;
                            try limits.append(a, &output, line, limits.max.frame - 1);
                            try output.append(a, '\n');
                        }
                        try @import("platform/listing.zig").send(1, &.{output.items}, 5000);
                        return 0;
                    }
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
                    if (!prior.canResumeAs(@tagName(options.provider.?), expected)) return error.ExplicitModelRequired;
                    const leaf = book.index.leaf() orelse return error.ResumeLeafChanged;
                    if (!std.mem.eql(u8, book.index.nodes.items[leaf].id, options.expected_leaf.?)) return error.ResumeLeafChanged;
                    options.model = expected;
                } else if (!explicit_model and book.file != null) {
                    const name = try prior.resumeModel(@tagName(options.provider.?), defaults.unscoped_model);
                    options.model = try a.dupe(u8, name);
                    options.thinking = configured.thinking;
                }
                if (!options.explicit_thinking and prior.provider != null and std.mem.eql(u8, @tagName(prior.provider.?), @tagName(options.provider.?))) if (prior.thinking) |level| {
                    options.thinking = level;
                };
            }
        } else if (choice != null) return error.NoUserState;
    }
    const outcome = runAgent(a, gpa, replay, mode, tty, cwd, options, &history, if (journal) |*book| book else null, defaults, &startup, &launch, &configured);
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

fn runAgent(a: std.mem.Allocator, gpa: std.mem.Allocator, comptime replay: bool, mode: cli.Mode, tty: bool, cwd: Bytes, options: cli.Options, history: *msg.History, journal: ?*store.Journal, defaults: rpc.Defaults, startup: *config.Startup, launch: *const cli.Options, configured: *const cli.Options) !u8 {
    if (headless and mode == .interactive) return error.HeadlessRequiresMode;
    const model = options.model orelse if (replay) "mock" else "";
    const provider_id = options.provider.?;
    if (mode != .interactive and mode != .rpc and !replay and ((provider_id == .local and options.base_url == null) or model.len == 0)) return error.ExpectedModelAndLoopbackBaseUrl;
    var provider = if (replay) try @import("replay.zig").Replay.init(a) else try http.Http.init(a, provider_id, options.base_url, options.timeouts);
    defer if (replay) provider.dispose();
    const router: ?routing.Router = if (replay) provider.router() else null;
    const registered: ?*const routing.Router = if (router) |*r| r else null;
    if (registered) |r| {
        if (provider_id != .local or options.scope != null or options.warming != null) return error.InvalidRouter;
        try r.validate();
    }
    const virtual = try routing.selection(registered, @tagName(provider_id), model, if (journal) |j| j.saved else null, defaults.explicit_model);
    var source: ?openai.Source = if (!replay and provider_id == .openai) try openai.Source.init(startup.user) else null;
    defer if (source) |*access| access.deinit();
    if (!replay) if (source) |*access| {
        provider.resolver = .{ .ctx = access, .acquire = openai.Source.acquire };
    };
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

    var sources = try @import("resource_state.zig").State.init(gpa, cwd, system.items, defaults.model, launch, configured, startup, model);
    defer sources.deinit();
    startup.close();
    if (sources.current.catalog.warnings.len != 0) try os.write(2, sources.current.catalog.warnings);
    if (options.tools.contains(.read)) registry[0].ctx = &sources.current.readable;

    var warming: @import("cache_warming.zig").Warmer = undefined;
    if (options.warming) |policy| warming = .{ .model = model, .policy = policy };
    var agent: session.Session = .{
        .gpa = gpa,
        .cwd = cwd,
        .history = history.*,
        .journal = journal,
        .title = options.session_name,
        .explicit_route = if (defaults.explicit_model) .{ .provider = std.meta.stringToEnum(msg.SavedProvider, @tagName(provider_id)).?, .id = defaults.model } else null,
        .compaction = options.compaction,
        .retry_policy = options.retry,
        .warming = if (options.warming != null) &warming else null,
        .system = sources.current.system,
        .router = registered,
        .model = .{ .id = model, .virtual = virtual, .provider = @tagName(provider_id), .thinking = @tagName(options.thinking), .images = if (options.block_images) .blocked else .enabled, .require_finish = if (replay) provider.script.require_finish else true },
        .provider = .{ .ctx = &provider, .send = Transport.send, .check = if (replay) null else Transport.check, .credential = if (replay) null else Transport.credential },
        .registry = registry[0..count],
        .credential_files = startup.credential_files,
        .writes = if (scope) |*s| s else null,
        .steering = .{ .mode = if (options.steering == .all) .all else .one },
        .follow_up = .{ .mode = if (options.follow_up == .all) .all else .one },
    };
    agent.model.auto_resize = options.auto_resize;
    @import("models/scope.zig").configureImages(options.scoped_models, &agent.model);
    history.* = .{};
    defer agent.deinit();
    // RPC has joined its worker here. Never attempt to repair a broken protocol stream.
    errdefer if (agent.request_uncertain) {
        diagnostic(modes.request_warning);
    };
    var out: Output = .{ .mode = mode, .session = &agent, .listeners = &.{}, .sources = &sources };
    defer out.extensions.invalidate();
    var listeners: [2]events.Listener = undefined;
    listeners[0] = .{ .ctx = &out, .notify = Output.notify };
    if (replay) {
        listeners[1] = .{ .ctx = &provider, .notify = Transport.onEvent };
        agent.hooks = .{ .ctx = &provider, .bind = Transport.bind, .preflight = Transport.preflight, .finalText = Transport.finalText };
        if (provider.script.terminate_tools) agent.tool_hooks.after = Transport.terminate;
        if (provider.script.continuation_check) |check| {
            if (check != .routed_fatal and check != .stalled) agent.hooks.prepareNext = Transport.prepareNext;
            agent.provider.check = Transport.check;
        }
    }
    out.listeners = listeners[0..if (replay) 2 else 1];
    if (mode == .rpc) {
        const literal = [_]@import("models/scope.zig").Member{.{ .id = defaults.model, .thinking = std.meta.stringToEnum(cli.Thinking, defaults.thinking).? }};
        const models = if (registered != null or provider_id != .local or (!replay and options.base_url == null)) &.{} else if (options.scope != null or defaults.model.len == 0) options.scoped_models else &literal;
        try rpc.serve(&out, .{ .defaults = defaults, .models = models, .scoped = options.scope != null, .hooks = if (replay) provider.rpcHooks() else .{} });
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
    _ = openai;
    _ = @import("models/resolve.zig");
    _ = @import("models/scope.zig");
    _ = @import("models/virtual_test.zig");
    _ = @import("auth/login.zig");
    _ = @import("accounts.zig");
    _ = @import("auth/store_test.zig");
    _ = @import("auth/runtime_test.zig");
    _ = @import("auth/rotation_test.zig");
    _ = @import("mcp.zig");
    _ = @import("sandbox.zig");
    _ = @import("local_models.zig");
    _ = @import("provider_protocols.zig");
    _ = @import("models/store_test.zig");
    _ = @import("models/compose.zig");
    _ = @import("models/refresh_test.zig");
    _ = @import("export_html.zig");
    _ = @import("compaction.zig");
    _ = @import("retry.zig");
    _ = @import("cache_warming.zig");
    _ = @import("recovery.zig");
    _ = @import("templates.zig");
    _ = @import("frontmatter.zig");
    _ = @import("resource_rules.zig");
    _ = @import("bug_report.zig");
    _ = rpc;
    _ = @import("rpc_client.zig");
    _ = http;
    _ = @import("replay.zig");
    _ = @import("protocol/wire.zig");
    _ = @import("providers/chat_test.zig");
    _ = @import("tools/read.zig");
    _ = @import("platform/child.zig");
    _ = @import("platform/process_lifetime.zig");
    _ = @import("tools/command_output.zig");
    _ = @import("tools/shell.zig");
    _ = @import("tools/edit_test.zig");
    _ = @import("tools/replace_test.zig");
    _ = @import("tools/mutation_queue.zig");
    _ = @import("runtime.zig");
    _ = @import("tools/schema.zig");
    _ = @import("tools/runner_test.zig");
    _ = @import("telemetry.zig");
    _ = @import("session_test.zig");
    _ = @import("boundary_test.zig");
    _ = @import("failure_test.zig");
    _ = @import("scale_test.zig");
}
