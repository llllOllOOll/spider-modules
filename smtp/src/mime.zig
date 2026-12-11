//! Internal: a `spider.mail.Mail` written as the message SMTP carries
//! (RFC 5322 headers, RFC 2045 MIME body). Every line ends in CRLF and stays
//! far under the 998-byte limit; the bodies go as quoted-printable and
//! non-ASCII header text as RFC 2047 encoded words, so the message is plain
//! 7-bit ASCII whatever the server supports. Bcc is left out: it travels in
//! the envelope only.

const std = @import("std");
const spider = @import("spider");

const Mail = spider.mail.Mail;
const Mailbox = spider.mail.Mailbox;
const Writer = std.Io.Writer;

/// What the message needs from outside: these change on every send.
pub const Stamp = struct {
    /// `<...@domain>`, as it goes in the Message-ID header.
    message_id: []const u8,
    /// RFC 5322 date: `Thu, 11 Dec 2026 08:55:00 +0000` (`formatDate`).
    date: []const u8,
    /// Separates the parts of a message with both bodies. Never produced by
    /// quoted-printable: it starts with "=_".
    boundary: []const u8,
};

/// The message, headers and body, ready for DATA (before dot-stuffing).
/// `mail` passed `spider.mail.validate`.
pub fn render(arena: std.mem.Allocator, mail: Mail, stamp: Stamp) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("Date: {s}\r\n", .{stamp.date});
    try addressHeader(arena, w, "From", &.{mail.from.?});
    if (mail.to.len > 0) try addressHeader(arena, w, "To", mail.to);
    if (mail.cc.len > 0) try addressHeader(arena, w, "Cc", mail.cc);
    if (mail.reply_to) |reply_to| try addressHeader(arena, w, "Reply-To", &.{reply_to});
    try w.writeAll("Subject: ");
    try headerText(w, mail.subject, "Subject: ".len);
    try w.print("\r\nMessage-ID: {s}\r\nMIME-Version: 1.0\r\n", .{stamp.message_id});

    const text = nonEmpty(mail.text);
    const html = nonEmpty(mail.html);
    if (text != null and html != null) {
        try w.print("Content-Type: multipart/alternative; boundary=\"{s}\"\r\n\r\n", .{stamp.boundary});
        try part(w, stamp.boundary, "text/plain", text.?);
        try part(w, stamp.boundary, "text/html", html.?);
        try w.print("--{s}--\r\n", .{stamp.boundary});
    } else if (text) |body| {
        try bodyHeaders(w, "text/plain");
        try quotedPrintable(w, body);
    } else {
        try bodyHeaders(w, "text/html");
        try quotedPrintable(w, html.?);
    }
    return out.toOwnedSlice();
}

fn nonEmpty(body: ?[]const u8) ?[]const u8 {
    const b = body orelse return null;
    return if (b.len == 0) null else b;
}

fn part(w: *Writer, boundary: []const u8, content_type: []const u8, body: []const u8) !void {
    try w.print("--{s}\r\n", .{boundary});
    try bodyHeaders(w, content_type);
    try quotedPrintable(w, body);
}

fn bodyHeaders(w: *Writer, content_type: []const u8) !void {
    try w.print("Content-Type: {s}; charset=UTF-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n", .{content_type});
}

/// Header lines are folded before this many characters.
const fold_at = 76;

/// `To: a, b, c`, folded onto continuation lines as it grows.
fn addressHeader(arena: std.mem.Allocator, w: *Writer, name: []const u8, mailboxes: []const Mailbox) !void {
    try w.print("{s}: ", .{name});
    var column = name.len + 2;
    for (mailboxes, 0..) |mailbox, i| {
        const item = try mailboxText(arena, mailbox);
        if (i > 0) {
            if (column + item.len + 2 > fold_at) {
                try w.writeAll(",\r\n ");
                column = 1;
            } else {
                try w.writeAll(", ");
                column += 2;
            }
        }
        try w.writeAll(item);
        column += lastLineLength(item);
    }
    try w.writeAll("\r\n");
}

/// `Name <address>`; a name with non-ASCII characters goes as encoded words.
fn mailboxText(arena: std.mem.Allocator, mailbox: Mailbox) ![]const u8 {
    const name = mailbox.name orelse return mailbox.address;
    if (isPlainAscii(name)) return mailbox.toHeader(arena);
    var out: Writer.Allocating = .init(arena);
    try encodedWords(&out.writer, name);
    try out.writer.print(" <{s}>", .{mailbox.address});
    return out.toOwnedSlice();
}

fn lastLineLength(text: []const u8) usize {
    const newline = std.mem.lastIndexOfScalar(u8, text, '\n') orelse return text.len;
    return text.len - newline - 1;
}

/// Plain ASCII text as it is; anything else (or text too long for one
/// line) as encoded words. `column` is where the text starts on its line.
fn headerText(w: *Writer, text: []const u8, column: usize) !void {
    if (isPlainAscii(text) and column + text.len <= fold_at) return w.writeAll(text);
    try encodedWords(w, text);
}

fn isPlainAscii(text: []const u8) bool {
    for (text) |ch| if (ch < 0x20 or ch > 0x7e) return false;
    return true;
}

/// Raw bytes per encoded word: 45 bytes are 60 base64 characters, and with
/// `=?UTF-8?B?` and `?=` the word stays under RFC 2047's 75.
const word_bytes = 45;

/// `=?UTF-8?B?...?=` words, one per line after the first, each cut on a
/// UTF-8 character boundary (a decoder joins the words and drops the folds
/// between them).
fn encodedWords(w: *Writer, text: []const u8) !void {
    var rest = text;
    var first = true;
    while (rest.len > 0) {
        const cut = utf8Cut(rest, word_bytes);
        if (!first) try w.writeAll("\r\n ");
        first = false;
        var encoded: [std.base64.standard.Encoder.calcSize(word_bytes)]u8 = undefined;
        try w.print("=?UTF-8?B?{s}?=", .{std.base64.standard.Encoder.encode(&encoded, rest[0..cut])});
        rest = rest[cut..];
    }
}

/// The longest prefix of at most `max` bytes that does not split a UTF-8
/// character (text that is not UTF-8 is cut at `max`).
fn utf8Cut(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var cut = max;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return if (cut == 0) max else cut;
}

/// Quoted-printable lines stay within this many characters (RFC 2045).
const qp_line = 76;

/// RFC 2045 quoted-printable. Line breaks in the text (LF or CRLF) become
/// CRLF; longer lines are split with soft breaks (`=` at the end).
fn quotedPrintable(w: *Writer, body: []const u8) !void {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
        var column: usize = 0;
        for (line, 0..) |ch, i| {
            const last = i == line.len - 1;
            const literal = (ch >= 33 and ch <= 126 and ch != '=') or ((ch == ' ' or ch == '\t') and !last);
            const width: usize = if (literal) 1 else 3;
            // Room for the soft break's own `=`.
            if (column + width > qp_line - 1) {
                try w.writeAll("=\r\n");
                column = 0;
            }
            if (literal) try w.writeByte(ch) else try w.print("={X:0>2}", .{ch});
            column += width;
        }
        try w.writeAll("\r\n");
    }
}

/// `Thu, 11 Dec 2026 08:55:00 +0000` for `seconds` since the Unix epoch, UTC.
pub fn formatDate(buffer: []u8, seconds: u64) ![]const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    const weekdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    return std.fmt.bufPrint(buffer, "{s}, {d} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} +0000", .{
        weekdays[@intCast(day.day % 7)],
        @as(u32, month_day.day_index) + 1,
        months[@backingInt(month_day.month) - 1],
        @as(u32, year_day.year),
        @as(u32, time.getHoursIntoDay()),
        @as(u32, time.getMinutesIntoHour()),
        @as(u32, time.getSecondsIntoMinute()),
    });
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

const test_stamp: Stamp = .{
    .message_id = "<abc@example.com>",
    .date = "Fri, 11 Dec 2026 08:55:00 +0000",
    .boundary = "=_b",
};
const ada: Mailbox = .{ .name = "Ada", .address = "ada@example.com" };
const bob: Mailbox = .{ .address = "bob@example.com" };

fn repeat(arena: std.mem.Allocator, text: []const u8, times: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..times) |_| try out.appendSlice(arena, text);
    return out.items;
}

fn renderFor(arena: std.mem.Allocator, mail: Mail) ![]const u8 {
    return render(arena, mail, test_stamp);
}

test "render: a text message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try renderFor(arena.allocator(), .{ .from = ada, .to = &.{bob}, .subject = "Hi", .text = "Hello\nthere" });
    try testing.expectEqualStrings(
        "Date: Fri, 11 Dec 2026 08:55:00 +0000\r\n" ++
            "From: Ada <ada@example.com>\r\n" ++
            "To: bob@example.com\r\n" ++
            "Subject: Hi\r\n" ++
            "Message-ID: <abc@example.com>\r\n" ++
            "MIME-Version: 1.0\r\n" ++
            "Content-Type: text/plain; charset=UTF-8\r\n" ++
            "Content-Transfer-Encoding: quoted-printable\r\n" ++
            "\r\n" ++
            "Hello\r\n" ++
            "there\r\n",
        out,
    );
}

test "render: both bodies make a multipart/alternative, text first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try renderFor(arena.allocator(), .{ .from = ada, .to = &.{bob}, .text = "Hi", .html = "<p>Hi</p>" });
    try testing.expect(std.mem.indexOf(u8, out, "Content-Type: multipart/alternative; boundary=\"=_b\"\r\n\r\n--=_b\r\nContent-Type: text/plain") != null);
    const html_at = std.mem.indexOf(u8, out, "--=_b\r\nContent-Type: text/html; charset=UTF-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n<p>Hi</p>\r\n").?;
    try testing.expect(html_at > std.mem.indexOf(u8, out, "text/plain").?);
    try testing.expect(std.mem.endsWith(u8, out, "--=_b--\r\n"));
}

test "render: cc and reply-to are headers, bcc is not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const carol: Mailbox = .{ .address = "carol@example.com" };
    const out = try renderFor(arena.allocator(), .{ .from = ada, .cc = &.{bob}, .bcc = &.{carol}, .reply_to = bob, .text = "x" });
    try testing.expect(std.mem.indexOf(u8, out, "Cc: bob@example.com\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Reply-To: bob@example.com\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\r\nTo:") == null);
    try testing.expect(std.mem.indexOf(u8, out, "carol") == null);
}

test "render: a long recipient list is folded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var many: [10]Mailbox = undefined;
    for (&many, 0..) |*m, i| m.* = .{ .address = try std.fmt.allocPrint(arena.allocator(), "person{d}@example.com", .{i}) };
    const out = try renderFor(arena.allocator(), .{ .from = ada, .to = &many, .text = "x" });
    var lines = std.mem.splitSequence(u8, out, "\r\n");
    while (lines.next()) |line| try testing.expect(line.len <= fold_at);
    try testing.expect(std.mem.indexOf(u8, out, ",\r\n person") != null);
}

test "render: non-ASCII subject and name become encoded words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const named: Mailbox = .{ .name = "José", .address = "jose@example.com" };
    const out = try renderFor(arena.allocator(), .{ .from = named, .to = &.{bob}, .subject = "Olá", .text = "x" });
    try testing.expect(std.mem.indexOf(u8, out, "From: =?UTF-8?B?Sm9zw6k=?= <jose@example.com>\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Subject: =?UTF-8?B?T2zDoQ==?=\r\n") != null);
}

test "encodedWords: a long subject is split on character boundaries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const subject = try repeat(arena.allocator(), "é", 40); // 2-byte characters: 45 bytes would split one
    var out: Writer.Allocating = .init(arena.allocator());
    try encodedWords(&out.writer, subject);
    var decoded: std.ArrayList(u8) = .empty;
    var words = std.mem.splitSequence(u8, out.written(), "\r\n ");
    while (words.next()) |word| {
        try testing.expect(word.len <= 75);
        const payload = word["=?UTF-8?B?".len .. word.len - 2];
        var buf: [word_bytes]u8 = undefined;
        const n = try std.base64.standard.Decoder.calcSizeForSlice(payload);
        try std.base64.standard.Decoder.decode(buf[0..n], payload);
        try testing.expect(std.unicode.utf8ValidateSlice(buf[0..n]));
        try decoded.appendSlice(arena.allocator(), buf[0..n]);
    }
    try testing.expectEqualStrings(subject, decoded.items);
}

test "quotedPrintable: escapes, trailing spaces and soft breaks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    try quotedPrintable(&out.writer, "a=b ação \r\nend\t");
    try testing.expectEqualStrings("a=3Db a=C3=A7=C3=A3o=20\r\nend=09\r\n", out.written());

    var long: Writer.Allocating = .init(arena.allocator());
    const xs = try repeat(arena.allocator(), "x", 200);
    try quotedPrintable(&long.writer, xs);
    var lines = std.mem.splitSequence(u8, long.written(), "\r\n");
    var joined: std.ArrayList(u8) = .empty;
    while (lines.next()) |line| {
        try testing.expect(line.len <= qp_line);
        try joined.appendSlice(arena.allocator(), std.mem.trimEnd(u8, line, "="));
    }
    try testing.expectEqualStrings(xs, joined.items);
}

test "formatDate: RFC 5322 date in UTC" {
    var buf: [40]u8 = undefined;
    try testing.expectEqualStrings("Thu, 1 Jan 1970 00:00:00 +0000", try formatDate(&buf, 0));
    // 2026-12-11 08:55:00 UTC
    try testing.expectEqualStrings("Fri, 11 Dec 2026 08:55:00 +0000", try formatDate(&buf, 1796979300));
}
