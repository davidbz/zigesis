//! `zig build lint`: the engineering rules that a reviewer used to have to
//! remember, checked on the syntax tree instead.
//!
//! Usage: lint (--core FILE | FILE)...
//! A file after `--core` is an emulation module and gets the core rules too.

const std = @import("std");
const Ast = std.zig.Ast;

/// The 68000's address bus is 24 bits; a literal this large in core code is a
/// hardware address or a clock, and gets a name where it is defined.
const address_floor = 0x10000;

/// The emulation core is deterministic and allocation-free: no wall clock, no
/// entropy, no heap, no filesystem, no threads. `std.Io.Writer` (a caller's
/// sink, as `state.write` takes) is the one part of `std.Io` allowed.
const banned_std = [_][]const u8{ "time", "Random", "crypto", "heap", "fs", "posix", "process", "Thread" };
const banned_idents = [_][]const u8{ "Allocator", "ArrayList", "ArrayListUnmanaged", "page_allocator", "parseInt", "parseUnsigned", "tokenizeAny", "tokenizeScalar", "tokenizeSequence", "splitAny", "splitScalar", "splitSequence" };

const Linter = struct {
    tree: Ast,
    path: []const u8,
    core: bool,
    quiet: bool = false,
    count: usize = 0,
    /// Tests sit at the bottom of every file, helpers included: everything
    /// from `const testing = ...` or the first `test` on is test code.
    tests_from: Ast.TokenIndex = std.math.maxInt(Ast.TokenIndex),
    consts: std.ArrayList([2]Ast.TokenIndex) = .empty,

    fn report(l: *Linter, tok: Ast.TokenIndex, comptime fmt: []const u8, args: anytype) void {
        l.count += 1;
        if (l.quiet) return;
        const loc = l.tree.tokenLocation(0, tok);
        std.debug.print("{s}:{d}:{d}: " ++ fmt ++ "\n", .{ l.path, loc.line + 1, loc.column + 1 } ++ args);
    }

    fn inConst(l: *const Linter, tok: Ast.TokenIndex) bool {
        for (l.consts.items) |r| {
            if (tok >= r[0] and tok <= r[1]) return true;
        }
        return false;
    }

    fn collectRanges(l: *Linter, gpa: std.mem.Allocator) !void {
        const t = &l.tree;
        for (t.rootDecls()) |d| {
            const first = t.firstToken(d);
            if (t.nodeTag(d) == .test_decl) {
                l.tests_from = @min(l.tests_from, first);
                continue;
            }
            const vd = t.fullVarDecl(d) orelse continue;
            if (std.mem.eql(u8, t.tokenSlice(vd.ast.mut_token + 1), "testing")) {
                l.tests_from = @min(l.tests_from, first);
                continue;
            }
        }
        try l.collectConsts(gpa, t.rootDecls());
    }

    /// A const at container level whose value is not itself a container is a
    /// named constant; a literal anywhere inside one is at its definition.
    fn collectConsts(l: *Linter, gpa: std.mem.Allocator, members: []const Ast.Node.Index) !void {
        const t = &l.tree;
        for (members) |d| {
            const vd = t.fullVarDecl(d) orelse continue;
            if (!std.mem.eql(u8, t.tokenSlice(vd.ast.mut_token), "const")) continue;
            const init = vd.ast.init_node.unwrap() orelse continue;
            var buf: [2]Ast.Node.Index = undefined;
            if (t.fullContainerDecl(&buf, init)) |c| {
                try l.collectConsts(gpa, c.ast.members);
                continue;
            }
            try l.consts.append(gpa, .{ t.firstToken(d), t.lastToken(d) });
        }
    }

    fn endsInReturn(l: *const Linter, node: Ast.Node.Index) bool {
        const t = &l.tree;
        if (t.nodeTag(node) == .@"return") return true;
        var buf: [2]Ast.Node.Index = undefined;
        const stmts = t.blockStatements(&buf, node) orelse return false;
        if (stmts.len == 0) return false;
        return t.nodeTag(stmts[stmts.len - 1]) == .@"return";
    }

    fn elseAfterReturn(l: *Linter) void {
        const t = &l.tree;
        for (0..t.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            const full = t.fullIf(node) orelse continue;
            if (full.ast.else_expr == .none) continue;
            if (!l.endsInReturn(full.ast.then_expr)) continue;
            l.report(full.else_token, "else after return: drop the else and dedent", .{});
        }
    }

    /// A field's array length is a dimension of the machine (channels, ports,
    /// registers): it gets a name, so a parallel array reuses the name rather
    /// than repeating the number.
    fn fieldLengths(l: *Linter) void {
        const t = &l.tree;
        for (0..t.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            const field = t.fullContainerField(node) orelse continue;
            if (field.ast.main_token >= l.tests_from) continue;
            const ty = field.ast.type_expr.unwrap() orelse continue;
            const arr = t.fullArrayType(ty) orelse continue;
            if (t.nodeTag(arr.ast.elem_count) != .number_literal) continue;
            l.report(arr.ast.lbracket, "array field `{s}` has a literal length: name the dimension", .{t.tokenSlice(field.ast.main_token)});
        }
    }

    fn tokens(l: *Linter) void {
        const t = &l.tree;
        const n: u32 = @intCast(t.tokens.len);
        var i: Ast.TokenIndex = 0;
        while (i < n) : (i += 1) {
            const tag = t.tokenTag(i);
            const text = t.tokenSlice(i);
            if (tag == .builtin and std.mem.eql(u8, text, "@cImport")) {
                l.report(i, "@cImport: C headers come in as build-graph modules", .{});
            }
            if (!l.core or i >= l.tests_from) continue;
            switch (tag) {
                .identifier => l.coreIdent(i, text, n),
                .number_literal => l.coreNumber(i, text),
                else => {},
            }
        }
    }

    fn coreIdent(l: *Linter, i: Ast.TokenIndex, text: []const u8, n: u32) void {
        for (banned_idents) |b| {
            if (std.mem.eql(u8, text, b)) l.report(i, "{s} in emulation code: no allocation or text parsing in the core (that is the frontend's job)", .{b});
        }
        if (!std.mem.eql(u8, text, "std") or i + 2 >= n) return;
        if (l.tree.tokenTag(i + 1) != .period) return;
        const member = l.tree.tokenSlice(i + 2);
        for (banned_std) |b| {
            if (std.mem.eql(u8, member, b)) l.report(i, "std.{s} in emulation code: the core is deterministic and does no I/O", .{b});
        }
        if (!std.mem.eql(u8, member, "Io")) return;
        const writer = i + 4 < n and l.tree.tokenTag(i + 3) == .period and
            std.mem.eql(u8, l.tree.tokenSlice(i + 4), "Writer");
        if (!writer) l.report(i, "std.Io in emulation code: take a std.Io.Writer from the caller instead", .{});
    }

    fn coreNumber(l: *Linter, i: Ast.TokenIndex, text: []const u8) void {
        const value = std.zig.parseNumberLiteral(text);
        if (value != .int or value.int < address_floor) return;
        if (l.inConst(i)) return;
        if (i >= 2 and std.mem.eql(u8, l.tree.tokenSlice(i - 2), "@setEvalBranchQuota")) return;
        l.report(i, "{s}: name hardware addresses and clocks in a top-level const", .{text});
    }
};

fn lintSource(gpa: std.mem.Allocator, src: [:0]const u8, path: []const u8, core: bool, quiet: bool) !usize {
    var l = Linter{ .tree = try Ast.parse(gpa, src, .{}), .path = path, .core = core, .quiet = quiet };
    defer l.tree.deinit(gpa);
    defer l.consts.deinit(gpa);
    try l.collectRanges(gpa);
    l.elseAfterReturn();
    if (core) l.fieldLengths();
    l.tokens();
    return l.count;
}

fn lintFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8, core: bool) !usize {
    const src = try std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(1 << 24), .of(u8), 0);
    defer gpa.free(src);
    return lintSource(gpa, src, path, core, false);
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    var total: usize = 0;
    var core = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--core")) {
            core = true;
            continue;
        }
        total += try lintFile(init.io, init.gpa, arg, core);
        core = false;
    }
    if (total == 0) return;
    std.debug.print("{d} lint error(s)\n", .{total});
    std.process.exit(1);
}

fn errors(src: [:0]const u8, core: bool) !usize {
    return lintSource(std.testing.allocator, src, "t.zig", core, true);
}

test "else after a returning branch is flagged, else-if chains with orelse are not" {
    try std.testing.expectEqual(1, try errors("fn f(a: bool) u8 { if (a) { return 1; } else { return 2; } }", false));
    try std.testing.expectEqual(1, try errors("fn f(a: bool) u8 { if (a) return 1 else return 2; }", false));
    try std.testing.expectEqual(0, try errors("fn f(a: ?u8, b: bool) !u8 { if (b) { _ = a orelse return error.X; } else {} return 0; }", false));
}

test "core files: no clock, entropy, heap or I/O outside tests" {
    try std.testing.expectEqual(0, try errors("const std = @import(\"std\"); const testing = std.testing; fn helper(a: Allocator) void { _ = a; }", true));
    try std.testing.expectEqual(1, try errors("const std = @import(\"std\"); fn f() void { _ = std.time.ns_per_s; }", true));
    try std.testing.expectEqual(1, try errors("fn f(a: Allocator) void { _ = a; }", true));
    try std.testing.expectEqual(1, try errors("const std = @import(\"std\"); fn f() void { _ = std.Io.Dir; }", true));
    try std.testing.expectEqual(0, try errors("const std = @import(\"std\"); fn f(w: *std.Io.Writer) void { _ = w; }", true));
    try std.testing.expectEqual(0, try errors("const std = @import(\"std\"); test { _ = std.time; } fn helper(a: Allocator) void { _ = a; }", true));
    try std.testing.expectEqual(0, try errors("const std = @import(\"std\"); fn f() void { _ = std.time; }", false));
}

test "core files: addresses are named at the top level" {
    try std.testing.expectEqual(1, try errors("fn f(a: u32) bool { return a == 0xA11100; }", true));
    try std.testing.expectEqual(0, try errors("const busreq = 0xA11100; fn f(a: u32) bool { return a == busreq; }", true));
    try std.testing.expectEqual(1, try errors("const S = struct { fn f(a: u32) bool { return a == 0xA11100; } };", true));
    try std.testing.expectEqual(0, try errors("const S = struct { const busreq = 0xA11100; };", true));
    try std.testing.expectEqual(0, try errors("fn f() void { @setEvalBranchQuota(200_000); }", true));
}

test "@cImport is flagged everywhere" {
    try std.testing.expectEqual(1, try errors("const c = @cImport({});", false));
}

test "core files: struct array fields name their length" {
    try std.testing.expectEqual(1, try errors("const S = struct { mute: [4]bool = undefined };", true));
    try std.testing.expectEqual(0, try errors("const channels = 4; const S = struct { mute: [channels]bool = undefined };", true));
    try std.testing.expectEqual(0, try errors("const S = struct { mute: [4]bool = undefined };", false));
    try std.testing.expectEqual(0, try errors("fn f() void { var t: [16]i16 = undefined; _ = &t; }", true));
}

test "core files: no text parsing" {
    try std.testing.expectEqual(1, try errors("const std = @import(\"std\"); fn f(s: []const u8) !u8 { return std.fmt.parseInt(u8, s, 10); }", true));
    try std.testing.expectEqual(0, try errors("const std = @import(\"std\"); fn f(s: []const u8) !u8 { return std.fmt.parseInt(u8, s, 10); }", false));
}
