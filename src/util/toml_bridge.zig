//! Converts parsed TOML values into the JSON value tree used by configuration.

const std = @import("std");
const json = std.json;
const toml = @import("toml");
const fuzz_corpus = @import("fuzz_corpus.zig");

/// Parses TOML source into a std.json.Value tree so callers can reuse
/// existing json.Value-based config parsing unchanged. Allocates from
/// `arena` only (leaky, matching parseFromSliceLeaky elsewhere in config.zig).
pub fn parseToJsonValue(arena: std.mem.Allocator, raw: []const u8) !json.Value {
    var line: ?usize = null;
    return parseToJsonValueAtLine(arena, raw, &line);
}

/// Like `parseToJsonValue`, but returns the TOML parser's one-based source
/// line when syntax parsing fails.  The JSON tree deliberately has no source
/// spans, so callers that turn it into a schema need this boundary to retain
/// useful syntax diagnostics.
pub fn parseToJsonValueAtLine(arena: std.mem.Allocator, raw: []const u8, error_line: *?usize) !json.Value {
    var parser = toml.Parser(toml.Table).init(arena);
    defer parser.deinit();
    const result = parser.parseString(raw) catch |err| {
        if (parser.error_info) |info| switch (info) {
            .parse => |position| error_line.* = position.line,
            else => {},
        };
        return err;
    };
    return tableToJson(arena, result.value);
}

fn tableToJson(arena: std.mem.Allocator, table: toml.Table) !json.Value {
    var obj: json.ObjectMap = .empty;
    var it = table.iterator();
    while (it.next()) |entry| {
        try obj.put(arena, entry.key_ptr.*, try valueToJson(arena, entry.value_ptr.*));
    }
    return json.Value{ .object = obj };
}

fn valueToJson(arena: std.mem.Allocator, value: toml.Value) (std.mem.Allocator.Error || error{UnsupportedTomlType})!json.Value {
    return switch (value) {
        .string => |s| json.Value{ .string = s },
        .integer => |i| json.Value{ .integer = i },
        .float => |f| json.Value{ .float = f },
        .boolean => |b| json.Value{ .bool = b },
        .date, .time, .datetime => error.UnsupportedTomlType,
        .array => |arr| blk: {
            var list = json.Array.init(arena);
            for (arr.items) |item| try list.append(try valueToJson(arena, item));
            break :blk json.Value{ .array = list };
        },
        .table => |t| try tableToJson(arena, t.*),
    };
}

test "parseToJsonValue converts nested tables, arrays and scalars" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const val = try parseToJsonValue(arena,
        \\default_provider = "kimi-k3"
        \\
        \\[providers.kimi-k3]
        \\kind = "openai_compat"
        \\tags = ["fast", "cheap"]
        \\
        \\[providers.kimi-k3.models.kimi-k3]
        \\context_window = 1048576
        \\temperature = 0.7
    );

    try std.testing.expectEqualStrings("kimi-k3", val.object.get("default_provider").?.string);
    const kimi = val.object.get("providers").?.object.get("kimi-k3").?.object;
    try std.testing.expectEqualStrings("openai_compat", kimi.get("kind").?.string);
    try std.testing.expectEqualStrings("fast", kimi.get("tags").?.array.items[0].string);
    const model = kimi.get("models").?.object.get("kimi-k3").?.object;
    try std.testing.expectEqual(@as(i64, 1048576), model.get("context_window").?.integer);
    try std.testing.expectEqual(@as(f64, 0.7), model.get("temperature").?.float);
}

test "parseToJsonValue rejects date/time values, unused by clanker's config schema" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.UnsupportedTomlType, parseToJsonValue(arena, "d = 2022-07-03"));
    try std.testing.expectError(error.UnsupportedTomlType, parseToJsonValue(arena, "t = 14:30:00"));
    try std.testing.expectError(error.UnsupportedTomlType, parseToJsonValue(arena, "dt = 2022-07-03T14:30:00"));
}

// --------------------------------------------------------------- fuzz target

/// Seed documents in the shapes a hand-edited config actually takes, plus
/// the truncations and nesting a hostile file reaches first: deep inline
/// tables and arrays (stack recursion in `valueToJson`), unterminated
/// strings and headers at every offset, dates the bridge must refuse, and
/// duplicate keys. Random bytes alone rarely produce a valid header, so a
/// corpus-free run would fuzz the lexer's error path and nothing else.
const toml_fuzz_corpus = [_][]const u8{
    fuzz_corpus.entry(""),
    fuzz_corpus.entry("default_provider = \"kimi-k3\"\n"),
    fuzz_corpus.entry("[providers.kimi-k3]\nkind = \"openai_compat\"\n"),
    fuzz_corpus.entry("[providers.kimi-k3.models.kimi-k3]\ncontext_window = 1048576\ntemperature = 0.7\n"),
    fuzz_corpus.entry("tags = [\"fast\", \"cheap\"]\n"),
    fuzz_corpus.entry("ints = [0, -1, 9223372036854775807, -9223372036854775808]\n"),
    fuzz_corpus.entry("floats = [0.0, -0.0, 1e308, inf, nan]\n"),
    fuzz_corpus.entry("bools = [true, false]\n"),
    fuzz_corpus.entry("nested = { a = { b = { c = [1, [2, [3]]] } } }\n"),
    fuzz_corpus.entry("deep = [[[[[[[[[[1]]]]]]]]]]\n"),
    fuzz_corpus.entry("d = 2022-07-03\n"),
    fuzz_corpus.entry("t = 14:30:00\n"),
    fuzz_corpus.entry("dt = 2022-07-03T14:30:00Z\n"),
    fuzz_corpus.entry("s = \"unterminated\n"),
    fuzz_corpus.entry("s = \"\"\"multi\nline\"\"\"\n"),
    fuzz_corpus.entry("s = 'literal\\no escape'\n"),
    fuzz_corpus.entry("[unclosed\n"),
    fuzz_corpus.entry("[]\n"),
    fuzz_corpus.entry("[.]\n"),
    fuzz_corpus.entry("a = 1\na = 2\n"),
    fuzz_corpus.entry("a = \n"),
    fuzz_corpus.entry("= 1\n"),
    fuzz_corpus.entry("a b = 1\n"),
    fuzz_corpus.entry("# only a comment\n"),
    fuzz_corpus.entry("\"quoted key\" = 1\n"),
    fuzz_corpus.entry("'quoted' = 1\n"),
    fuzz_corpus.entry("a = 0x10\nb = 0o17\nc = 0b101\nd = 1_000_000\n"),
    fuzz_corpus.entry("a = [1,\n2,\n]\n"),
    fuzz_corpus.entry("a = [1,,2]\n"),
    fuzz_corpus.entry("\x00\xff binary \x00\n"),
    fuzz_corpus.entry("a = \"\\u00e9\\U0001F600\"\n"),
    fuzz_corpus.entry("a = \"\\ud800 lone surrogate\"\n"),
    fuzz_corpus.entry("[a]\nb = 1\n[a]\nc = 2\n"),
};

test "fuzz: no config bytes crash the bridge, and every success round-trips" {
    // `config.toml` is operator-edited text and `parseToJsonValueAtLine`
    // feeds `config.zig`'s schema walk, so the properties are stronger than
    // survival:
    //
    //   * no input panics, hangs, or recurses off the stack -- deep nesting
    //     is refused as an error, never a crash;
    //   * a success is always a JSON object (the TOML root is a table) that
    //     serializes and re-parses to an equal tree (pair assertion across
    //     the TOML-to-JSON trust boundary: a string or float the bridge
    //     corrupts would otherwise reach the schema walk altered);
    //   * no date/time value ever survives into the tree -- the bridge
    //     refuses them by contract, and a leak would hand `config.zig` a
    //     string it reads as something else;
    //   * a reported error line is inside the input (1-based, or null when
    //     the parser named no position), so the diagnostic `config.zig`
    //     prints cannot point past the end of the file.
    const Ctx = struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [4096]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];

            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var line: ?usize = null;
            const val = parseToJsonValueAtLine(arena, input, &line) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (line) |ln| {
                    try std.testing.expect(ln >= 1);
                    // One past the last newline is the empty final line a
                    // parser can legitimately report at EOF.
                    var lines: usize = 1;
                    for (input) |c| {
                        if (c == '\n') lines += 1;
                    }
                    try std.testing.expect(ln <= lines);
                }
                return;
            };

            try std.testing.expect(val == .object);
            var has_non_finite = false;
            try checkTree(val, &has_non_finite);

            if (has_non_finite) return;
            var out: std.Io.Writer.Allocating = .init(arena);
            try json.Stringify.value(val, .{}, &out.writer);
            const again = json.parseFromSliceLeaky(json.Value, arena, out.written(), .{}) catch return error.RoundTripUnparseable;
            try std.testing.expect(equal(val, again));
        }

        fn checkTree(v: json.Value, has_non_finite: *bool) !void {
            switch (v) {
                .object => |o| {
                    var it = o.iterator();
                    while (it.next()) |e| try checkTree(e.value_ptr.*, has_non_finite);
                },
                .array => |a| for (a.items) |item| try checkTree(item, has_non_finite),
                .string => |s| {
                    // The bridge takes strings from the TOML parser; a
                    // string that is not valid UTF-8 would make
                    // `Stringify` silently emit a byte array downstream.
                    try std.testing.expect(std.unicode.utf8ValidateSlice(s));
                },
                .float => |f| {
                    // A non-finite float is the one value this bridge may
                    // hand on that JSON cannot spell (`Stringify` emits
                    // `null`). `config.zig` refuses it field-wise with
                    // `FieldNotNumber` before any re-serialization, so it
                    // is allowed to reach here -- but then the round-trip
                    // below must not claim equality for it. Flag it so the
                    // caller skips the (meaningless) equality check.
                    if (!std.math.isFinite(f)) has_non_finite.* = true;
                },
                else => {},
            }
        }

        fn equal(a: json.Value, b: json.Value) bool {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                .null => true,
                .bool => |x| x == b.bool,
                .integer => |x| x == b.integer,
                .float => |x| x == b.float,
                .number_string => |x| std.mem.eql(u8, x, b.number_string),
                .string => |x| std.mem.eql(u8, x, b.string),
                .array => |x| blk: {
                    if (x.items.len != b.array.items.len) break :blk false;
                    for (x.items, b.array.items) |xi, bi| {
                        if (!equal(xi, bi)) break :blk false;
                    }
                    break :blk true;
                },
                .object => |x| blk: {
                    if (x.count() != b.object.count()) break :blk false;
                    var it = x.iterator();
                    while (it.next()) |e| {
                        const bv = b.object.get(e.key_ptr.*) orelse break :blk false;
                        if (!equal(e.value_ptr.*, bv)) break :blk false;
                    }
                    break :blk true;
                },
            };
        }
    };
    try std.testing.fuzz({}, Ctx.one, .{ .corpus = &toml_fuzz_corpus });
}
