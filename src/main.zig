const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const utf8 = @import("utf8.zig");
const tz = @import("tz.zig");
const ls = @import("ls.zig");
const exec = @import("exec.zig");
const editor = @import("editor.zig");

const KINDLE_HOME = "/mnt/us/home";
const KINDLE_LOCAL_BIN = "/mnt/us/home/.local/bin";

fn setupEnvironment(gpa: std.mem.Allocator, env_map: *exec.EnvMap) void {
    const home_slice: []const u8 = if (sys.dirExists(KINDLE_HOME)) blk: {
        env_map.put("HOME", KINDLE_HOME) catch {};
        break :blk KINDLE_HOME;
    } else env_map.get("HOME") orelse "/";

    setXdgDefault(gpa, env_map, "XDG_CONFIG_HOME", home_slice, ".config");
    setXdgDefault(gpa, env_map, "XDG_DATA_HOME", home_slice, ".local/share");
    setXdgDefault(gpa, env_map, "XDG_STATE_HOME", home_slice, ".local/state");
    setXdgDefault(gpa, env_map, "XDG_CACHE_HOME", home_slice, ".cache");

    if (sys.dirExists(KINDLE_LOCAL_BIN)) {
        const cur_path = env_map.get("PATH") orelse "";
        var has_bin = false;
        var it = std.mem.splitScalar(u8, cur_path, ':');
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, KINDLE_LOCAL_BIN)) {
                has_bin = true;
                break;
            }
        }
        if (!has_bin) {
            if (std.fmt.allocPrint(gpa, "{s}:{s}", .{ KINDLE_LOCAL_BIN, cur_path }) catch null) |new_path| {
                defer gpa.free(new_path);
                env_map.put("PATH", new_path) catch {};
            }
        }
    }

    if (env_map.get("LANG") == null) env_map.put("LANG", "en_US.UTF-8") catch {};
    if (env_map.get("LC_ALL") == null) env_map.put("LC_ALL", "en_US.UTF-8") catch {};
}

fn setXdgDefault(gpa: std.mem.Allocator, env_map: *exec.EnvMap, key: []const u8, home: []const u8, suffix: []const u8) void {
    if (env_map.get(key) != null) return;
    if (std.fmt.allocPrint(gpa, "{s}/{s}", .{ home, suffix }) catch null) |val| {
        defer gpa.free(val);
        env_map.put(key, val) catch {};
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const env_map = init.environ_map;

    setupEnvironment(gpa, env_map);

    const is_ko = env_map.get("TERMINAL_DATA") != null;

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    var arg_it = init.minimal.args.iterate();
    while (arg_it.next()) |a| {
        try args.append(gpa, a);
    }

    // 1. 命令行参数模式：zksh -c <script> / zksh ls [args...]
    if (args.items.len > 1) {
        const sub = args.items[1];
        if (std.mem.eql(u8, sub, "-c")) {
            if (args.items.len > 2) {
                exec.execFallbackShellScript(gpa, env_map, args.items[2]);
            }
            std.process.exit(0);
        }
        if (std.mem.eql(u8, sub, "ls")) {
            const code = ls.run(gpa, io, args.items[2..], is_ko, env_map.get("TZ"));
            std.process.exit(code);
        }
    }

    // 2. SSH 非交互远程命令透传
    if (env_map.get("SSH_ORIGINAL_COMMAND")) |orig| {
        const trimmed = std.mem.trim(u8, orig, " \t\r\n");
        if (trimmed.len > 0) {
            exec.execFallbackShellScript(gpa, env_map, trimmed);
        }
    }

    // 3. KOReader 目录切换 或 非 TTY 透传
    if (is_ko) {
        if (env_map.get("TERMINAL_DATA")) |td| {
            const td_z = try gpa.dupeSentinel(u8, td, 0);
            defer gpa.free(td_z);
            if (!sys.isErr(linux.chdir(td_z.ptr))) {
                var pwd_buf: [4096]u8 = undefined;
                if (std.process.currentPath(io, &pwd_buf)) |n| {
                    env_map.put("PWD", pwd_buf[0..n]) catch {};
                } else |_| {}
            }
        }
    } else if (!(std.Io.File.stdin().isTty(io) catch false)) {
        exec.execFallbackShellInteractive(gpa, env_map);
    }

    // 4. 交互模式
    const exit_code = try runInteractive(gpa, io, env_map, is_ko);
    std.process.exit(exit_code);
}

fn runInteractive(gpa: std.mem.Allocator, io: std.Io, env_map: *exec.EnvMap, is_ko: bool) !u8 {
    sys.setSignalIgnore(.INT);
    sys.setSignalIgnore(.QUIT);
    sys.setSignalIgnore(.TSTP);
    sys.installTerminateHandlers();

    const tty = sys.TtyGuard.init(!is_ko);
    defer tty.deinit();

    var state = try exec.ShellState.init(gpa, io, env_map, is_ko);
    defer state.deinit(gpa);

    exec.loadRcFile(gpa, io, &state);

    var history = editor.History.init(gpa, env_map);
    defer {
        history.save(gpa);
        history.deinit(gpa);
    }

    if (is_ko) {
        sys.writeAll(sys.STDOUT, "--- zksh ---\nBuiltins: ls, cd, alias, unalias, export, unset, rehash, exit | Inject: cmd |> [row] [col]\n\n");
    } else {
        sys.writeAll(sys.STDOUT, "\x1b[1;36m--- zksh ---\x1b[0m\nBuiltins: ls, cd, alias, unalias, export, unset, \x1b[33mrehash\x1b[0m, exit | Inject: cmd |> [row] [col]\n\n");
    }

    var pending_input: ?[]u8 = null;
    defer if (pending_input) |p| gpa.free(p);

    var multi_buf: std.ArrayList(u8) = .empty;
    defer multi_buf.deinit(gpa);

    var cwd_buf: [4096]u8 = undefined;
    var prompt_styled_buf: [512]u8 = undefined;
    var prompt_plain_buf: [512]u8 = undefined;

    while (!sys.isTerminated()) {
        const is_cont = multi_buf.items.len > 0;
        const cwd: []const u8 = if (is_cont) "" else (if (std.process.currentPath(io, &cwd_buf)) |n| cwd_buf[0..n] else |_| "/");

        const prompt_plain: []const u8 = if (is_cont) "> " else blk: {
            const display_dir: []const u8 = if (is_ko) b2: {
                const base = std.fs.path.basename(cwd);
                break :b2 if (base.len > 0) base else "/";
            } else cwd;
            break :blk std.fmt.bufPrint(&prompt_plain_buf, "zksh:{s} $ ", .{display_dir}) catch "zksh $ ";
        };

        const prompt_styled: []const u8 = if (is_cont)
            (if (is_ko) "> " else "\x1b[1;33m> \x1b[0m")
        else if (is_ko)
            prompt_plain
        else
            std.fmt.bufPrint(&prompt_styled_buf, "\x1b[1;32mzksh:\x1b[1;34m{s}\x1b[0m $ ", .{cwd}) catch prompt_plain;
        const prompt_cells = utf8.displayWidth(prompt_plain);

        const init_slice = if (is_cont) null else pending_input;
        const res = try editor.readline(gpa, io, &tty, &state, &history, prompt_styled, prompt_cells, init_slice, is_cont);
        if (!is_cont) {
            if (pending_input) |p| {
                gpa.free(p);
                pending_input = null;
            }
        }

        switch (res) {
            .eof => break,
            .interrupted => {
                multi_buf.clearRetainingCapacity();
                if (pending_input) |p| {
                    gpa.free(p);
                    pending_input = null;
                }
                state.last_status = 130;
            },
            .line => |line| {
                defer gpa.free(line);

                if (exec.hasLineContinuation(line)) {
                    try multi_buf.appendSlice(gpa, line);
                    try multi_buf.append(gpa, '\n');
                    continue;
                }

                const full_cmd: []const u8 = if (multi_buf.items.len > 0) blk: {
                    try multi_buf.appendSlice(gpa, line);
                    break :blk multi_buf.items;
                } else line;
                defer multi_buf.clearRetainingCapacity();

                const trimmed = std.mem.trim(u8, full_cmd, " \t\r\n");
                if (trimmed.len == 0) continue;
                history.add(gpa, trimmed);

                if (std.mem.indexOfScalar(u8, trimmed, '\n') == null) {
                    if (exec.parseInject(trimmed)) |spec| {
                        if (exec.runInject(gpa, &state, spec)) |selected| {
                            pending_input = selected;
                        }
                        continue;
                    }
                }

                const should_exit = try exec.execute(gpa, io, &state, full_cmd);
                if (should_exit) break;
            },
        }
    }

    return state.last_status;
}

test {
    _ = utf8;
    _ = tz;
    _ = exec;
    _ = editor;
}
