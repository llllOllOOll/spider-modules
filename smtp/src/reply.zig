//! Internal: reading a server's reply (RFC 5321 §4.2). A reply is one or
//! more lines with the same three-digit code: `250-first`, `250-second`,
//! then `250 last`, the space marking the end.

const std = @import("std");

pub const Reply = struct {
    code: u16,
    /// The text of every line, after the code, joined by '\n'.
    text: []const u8,

    /// 2: done, 3: go on (send the data, the next AUTH step), 4: failed
    /// for now, 5: failed for good.
    pub fn class(self: Reply) u16 {
        return self.code / 100;
    }

    /// The reply's lines, one by one (the EHLO capabilities).
    pub fn lines(self: Reply) std.mem.SplitIterator(u8, .scalar) {
        return std.mem.splitScalar(u8, self.text, '\n');
    }
};

/// A reply longer than this is not an SMTP server talking.
const max_lines = 128;

/// Reads one whole reply. `error.ReplyMalformed` when a line does not start
/// with a code or changes code halfway; the reader's errors otherwise
/// (`EndOfStream` when the server hung up).
pub fn read(arena: std.mem.Allocator, reader: *std.Io.Reader) !Reply {
    var text: std.ArrayList(u8) = .empty;
    var code: ?u16 = null;
    for (0..max_lines) |_| {
        const line = trimEnd(try reader.takeDelimiterInclusive('\n'));
        if (line.len < 3) return error.ReplyMalformed;
        const line_code = std.fmt.parseInt(u16, line[0..3], 10) catch return error.ReplyMalformed;
        if (line_code < 200 or line_code > 599) return error.ReplyMalformed;
        if (code != null and code.? != line_code) return error.ReplyMalformed;
        code = line_code;

        const last = line.len == 3 or line[3] == ' ';
        if (!last and line[3] != '-') return error.ReplyMalformed;
        if (text.items.len > 0) try text.append(arena, '\n');
        if (line.len > 4) try text.appendSlice(arena, line[4..]);
        if (last) return .{ .code = line_code, .text = text.items };
    }
    return error.ReplyMalformed;
}

fn trimEnd(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r\n");
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test "read: a one-line reply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var reader: std.Io.Reader = .fixed("220 mail.example.com ESMTP ready\r\n");
    const reply = try read(arena.allocator(), &reader);
    try testing.expectEqual(@as(u16, 220), reply.code);
    try testing.expectEqual(@as(u16, 2), reply.class());
    try testing.expectEqualStrings("mail.example.com ESMTP ready", reply.text);
}

test "read: a multi-line reply keeps every line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var reader: std.Io.Reader = .fixed("250-mail.example.com\r\n250-STARTTLS\r\n250 AUTH PLAIN LOGIN\r\n");
    const reply = try read(arena.allocator(), &reader);
    try testing.expectEqual(@as(u16, 250), reply.code);
    var lines = reply.lines();
    try testing.expectEqualStrings("mail.example.com", lines.next().?);
    try testing.expectEqualStrings("STARTTLS", lines.next().?);
    try testing.expectEqualStrings("AUTH PLAIN LOGIN", lines.next().?);
    try testing.expect(lines.next() == null);
}

test "read: a bare code and a bare LF are accepted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var reader: std.Io.Reader = .fixed("354\n");
    const reply = try read(arena.allocator(), &reader);
    try testing.expectEqual(@as(u16, 354), reply.code);
    try testing.expectEqualStrings("", reply.text);
}

test "read: only the first reply is taken" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var reader: std.Io.Reader = .fixed("250 OK\r\n221 Bye\r\n");
    try testing.expectEqual(@as(u16, 250), (try read(arena.allocator(), &reader)).code);
    try testing.expectEqual(@as(u16, 221), (try read(arena.allocator(), &reader)).code);
}

test "read: refuses what is not a reply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bad = [_][]const u8{
        "hello\r\n",
        "25\r\n",
        "999 no\r\n",
        "250-one\r\n251 two\r\n",
        "250+odd\r\n",
    };
    for (bad) |bytes| {
        var reader: std.Io.Reader = .fixed(bytes);
        try testing.expectError(error.ReplyMalformed, read(arena.allocator(), &reader));
    }
}

test "read: a server that hangs up mid-reply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var reader: std.Io.Reader = .fixed("250-first\r\n");
    try testing.expectError(error.EndOfStream, read(arena.allocator(), &reader));
}
