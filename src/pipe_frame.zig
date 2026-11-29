//! Emacs が unix socket で pipe helper へ送るフレームの復号。
//!
//! - `D` + 長さ (u32 big endian) + バイト列: pty の master に書く入力
//! - `W` + 行数 (u16 big endian) + 桁数 (u16 big endian): pty のサイズ
//!
//! 入力は socket から任意の位置で切れて届くので、状態を持って逐次に
//! 復号する。データの中身は溜めずに、届いた分ずつ返す。
const std = @import("std");

pub const Size = struct { rows: u16, cols: u16 };

pub const Event = union(enum) {
    data: []const u8,
    resize: Size,
};

pub const Step = struct {
    used: usize,
    event: ?Event,
};

pub const Decoder = struct {
    state: State = .tag,
    header: [4]u8 = undefined,
    have: u8 = 0,
    remaining: u32 = 0,

    const State = enum { tag, data_len, data, resize };

    /// `input` (空でないこと) の先頭から復号を 1 歩進める。返す `used`
    /// は消費したバイト数で、`event` はその歩で完成したもの。データ
    /// の event は `input` の一部を指す。
    pub fn next(self: *Decoder, input: []const u8) error{UnknownTag}!Step {
        std.debug.assert(input.len > 0);
        switch (self.state) {
            .tag => {
                self.state = switch (input[0]) {
                    'D' => .data_len,
                    'W' => .resize,
                    else => return error.UnknownTag,
                };
                self.have = 0;
                return .{ .used = 1, .event = null };
            },
            .data_len, .resize => {
                const n = @min(self.header.len - self.have, input.len);
                @memcpy(self.header[self.have..][0..n], input[0..n]);
                self.have += @intCast(n);
                if (self.have < self.header.len) return .{ .used = n, .event = null };
                if (self.state == .resize) {
                    self.state = .tag;
                    return .{ .used = n, .event = .{ .resize = .{
                        .rows = std.mem.readInt(u16, self.header[0..2], .big),
                        .cols = std.mem.readInt(u16, self.header[2..4], .big),
                    } } };
                }
                self.remaining = std.mem.readInt(u32, &self.header, .big);
                self.state = if (self.remaining == 0) .tag else .data;
                return .{ .used = n, .event = null };
            },
            .data => {
                const n: usize = @min(self.remaining, input.len);
                self.remaining -= @intCast(n);
                if (self.remaining == 0) self.state = .tag;
                return .{ .used = n, .event = .{ .data = input[0..n] } };
            },
        }
    }
};

/// テスト用: `chunks` を順に復号し、データは連結して、サイズは順に集める。
fn decodeAll(chunks: []const []const u8, data: *std.ArrayList(u8), sizes: *std.ArrayList(Size)) !void {
    const gpa = std.testing.allocator;
    var decoder: Decoder = .{};
    for (chunks) |chunk| {
        var rest = chunk;
        while (rest.len > 0) {
            const step = try decoder.next(rest);
            rest = rest[step.used..];
            if (step.event) |event| switch (event) {
                .data => |bytes| try data.appendSlice(gpa, bytes),
                .resize => |size| try sizes.append(gpa, size),
            };
        }
    }
}

const sample = "D\x00\x00\x00\x05helloW\x00\x18\x00\x50D\x00\x00\x00\x00D\x00\x00\x00\x01\x03";

test "復号: データとサイズが送った順に出る" {
    const gpa = std.testing.allocator;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var sizes: std.ArrayList(Size) = .empty;
    defer sizes.deinit(gpa);
    try decodeAll(&.{sample}, &data, &sizes);
    try std.testing.expectEqualStrings("hello\x03", data.items);
    try std.testing.expectEqualSlices(Size, &.{.{ .rows = 24, .cols = 80 }}, sizes.items);
}

test "復号: どこで切れて届いても同じ結果になる" {
    const gpa = std.testing.allocator;
    for (1..sample.len) |cut| {
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(gpa);
        var sizes: std.ArrayList(Size) = .empty;
        defer sizes.deinit(gpa);
        try decodeAll(&.{ sample[0..cut], sample[cut..] }, &data, &sizes);
        try std.testing.expectEqualStrings("hello\x03", data.items);
        try std.testing.expectEqualSlices(Size, &.{.{ .rows = 24, .cols = 80 }}, sizes.items);
    }
}

test "復号: 1 バイトずつ届いても同じ結果になる" {
    const gpa = std.testing.allocator;
    var chunks: [sample.len][]const u8 = undefined;
    for (&chunks, 0..) |*chunk, i| chunk.* = sample[i..][0..1];
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var sizes: std.ArrayList(Size) = .empty;
    defer sizes.deinit(gpa);
    try decodeAll(&chunks, &data, &sizes);
    try std.testing.expectEqualStrings("hello\x03", data.items);
    try std.testing.expectEqualSlices(Size, &.{.{ .rows = 24, .cols = 80 }}, sizes.items);
}

test "復号: 知らない種別はエラーになる" {
    var decoder: Decoder = .{};
    try std.testing.expectError(error.UnknownTag, decoder.next("X"));
}
