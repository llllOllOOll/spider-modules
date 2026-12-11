//! Internal: one SMTP conversation (RFC 5321) over a reader and a writer,
//! command by command. Knows nothing of sockets or TLS: after STARTTLS the
//! caller swaps `reader` and `writer` for the encrypted ones and says hello
//! again. A refusal becomes the `spider.mail` error for it, with the
//! server's words in the log.

const std = @import("std");
const builtin = @import("builtin");
const reply_mod = @import("reply.zig");

const Reply = reply_mod.Reply;
const Io = std.Io;

// warn under `zig test` only: the test runner fails any test that logs at
// err level, and the tests trigger these on purpose.
const log = if (builtin.is_test) std.log.warn else std.log.err;

/// What the server said it can do, from its EHLO reply.
pub const Capabilities = struct {
    starttls: bool = false,
    auth_plain: bool = false,
    auth_login: bool = false,
    smtputf8: bool = false,
    /// The largest message it takes, when it said (SIZE).
    max_size: ?u64 = null,

    pub fn parse(hello: Reply) Capabilities {
        var caps: Capabilities = .{};
        var lines = hello.lines();
        _ = lines.next(); // the server's name
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " =");
            const keyword = words.next() orelse continue;
            if (std.ascii.eqlIgnoreCase(keyword, "STARTTLS")) caps.starttls = true;
            if (std.ascii.eqlIgnoreCase(keyword, "SMTPUTF8")) caps.smtputf8 = true;
            if (std.ascii.eqlIgnoreCase(keyword, "SIZE")) {
                const limit = std.fmt.parseInt(u64, words.next() orelse "0", 10) catch 0;
                if (limit > 0) caps.max_size = limit;
            }
            if (std.ascii.eqlIgnoreCase(keyword, "AUTH")) while (words.next()) |mechanism| {
                if (std.ascii.eqlIgnoreCase(mechanism, "PLAIN")) caps.auth_plain = true;
                if (std.ascii.eqlIgnoreCase(mechanism, "LOGIN")) caps.auth_login = true;
            };
        }
        return caps;
    }
};

/// Who the message is from and to, as the server sees it (Bcc included).
pub const Envelope = struct {
    from: []const u8,
    recipients: []const []const u8,
};

/// The step a reply answered: it decides what a refusal means.
const Step = enum { greeting, hello, starttls, auth, mail_from, rcpt_to, data, message };

pub const Session = struct {
    arena: std.mem.Allocator,
    reader: *Io.Reader,
    writer: *Io.Writer,
    /// Under TLS, the socket's writer below `writer`: flushing the TLS
    /// writer only moves the encrypted bytes into this one.
    socket: ?*Io.Writer = null,

    /// The server's first words: 220, or it does not want us.
    pub fn greeting(self: Session) !void {
        try expect(.greeting, try self.readReply(), 220);
    }

    /// EHLO, and what the server offers.
    pub fn hello(self: Session, client_name: []const u8) !Capabilities {
        const answer = try self.command("EHLO {s}", .{client_name});
        try expect(.hello, answer, 250);
        return .parse(answer);
    }

    /// Asks for TLS. On success the caller starts the handshake on the same
    /// socket and says hello again.
    pub fn startTls(self: Session, caps: Capabilities) !void {
        if (!caps.starttls) {
            log("smtp: the server does not offer STARTTLS; refusing to send in the clear", .{});
            return error.MailDeliveryFailed;
        }
        try expect(.starttls, try self.command("STARTTLS", .{}), 220);
    }

    /// AUTH PLAIN, or AUTH LOGIN when that is all the server offers.
    pub fn authenticate(self: Session, caps: Capabilities, username: []const u8, password: []const u8) !void {
        if (caps.auth_plain) {
            const token = try std.fmt.allocPrint(self.arena, "\x00{s}\x00{s}", .{ username, password });
            return expect(.auth, try self.command("AUTH PLAIN {s}", .{try base64(self.arena, token)}), 235);
        }
        if (caps.auth_login) {
            try expect(.auth, try self.command("AUTH LOGIN", .{}), 334);
            try expect(.auth, try self.command("{s}", .{try base64(self.arena, username)}), 334);
            return expect(.auth, try self.command("{s}", .{try base64(self.arena, password)}), 235);
        }
        log("smtp: the server offers no AUTH mechanism this transport speaks (PLAIN, LOGIN)", .{});
        return error.MailUnauthorized;
    }

    /// MAIL FROM, one RCPT TO per recipient, then the message. Any recipient
    /// refused stops the send before DATA: nothing is delivered to the
    /// others either.
    pub fn send(self: Session, caps: Capabilities, envelope: Envelope, message: []const u8) !void {
        if (caps.max_size) |limit| if (message.len > limit) {
            log("smtp: the message has {d} bytes; the server takes at most {d}", .{ message.len, limit });
            return error.MailRejected;
        };
        const utf8 = !isAscii(envelope.from) or for (envelope.recipients) |r| {
            if (!isAscii(r)) break true;
        } else false;
        if (utf8 and !caps.smtputf8) {
            log("smtp: an address is not ASCII and the server does not offer SMTPUTF8", .{});
            return error.MailRejected;
        }

        const params: []const u8 = if (utf8) " SMTPUTF8" else "";
        try expect(.mail_from, try self.command("MAIL FROM:<{s}>{s}", .{ envelope.from, params }), 250);
        for (envelope.recipients) |recipient| {
            const answer = try self.command("RCPT TO:<{s}>", .{recipient});
            if (answer.code != 251) try expect(.rcpt_to, answer, 250);
        }
        try expect(.data, try self.command("DATA", .{}), 354);
        try writeDotStuffed(self.writer, message);
        try self.writer.writeAll(".\r\n");
        try self.flush();
        try expect(.message, try self.readReply(), 250);
    }

    /// Says goodbye. The message is already accepted: a server that hangs
    /// up instead of answering changes nothing.
    pub fn quit(self: Session) void {
        _ = self.command("QUIT", .{}) catch {};
    }

    fn command(self: Session, comptime fmt: []const u8, args: anytype) !Reply {
        try self.writer.print(fmt ++ "\r\n", args);
        try self.flush();
        return self.readReply();
    }

    fn flush(self: Session) !void {
        try self.writer.flush();
        if (self.socket) |socket| try socket.flush();
    }

    fn readReply(self: Session) !Reply {
        return reply_mod.read(self.arena, self.reader);
    }
};

/// Fails with the mail error for a reply that is not `wanted`.
fn expect(step: Step, answer: Reply, wanted: u16) !void {
    if (answer.code == wanted) return;
    log("smtp: {s} answered {d}: {s}", .{ @tagName(step), answer.code, answer.text[0..@min(answer.text.len, 500)] });
    return refusal(step, answer);
}

/// 4xx: worth trying again later. 530/535 (and any 5xx to AUTH): the
/// credentials. Other 5xx: this message, from this sender, to these
/// recipients, will not be taken; before the envelope, the server refused
/// the conversation itself.
fn refusal(step: Step, answer: Reply) error{ MailUnauthorized, MailRejected, MailDeliveryFailed } {
    const code = answer.code;
    if (code / 100 != 5) return error.MailDeliveryFailed;
    if (code == 530 or code == 535 or step == .auth) return error.MailUnauthorized;
    // Servers that want a login do not all say 530 at MAIL FROM: some
    // answer 502 or 550, with words about authentication.
    if (step == .mail_from and std.ascii.findIgnoreCase(answer.text, "authenticat") != null) return error.MailUnauthorized;
    return switch (step) {
        .greeting, .hello, .starttls => error.MailDeliveryFailed,
        else => error.MailRejected,
    };
}

/// RFC 5321 §4.5.2: a line that starts with "." gets a second one, so no
/// line of the message reads as the end of the data. `message` ends in CRLF.
fn writeDotStuffed(w: *Io.Writer, message: []const u8) !void {
    var lines = std.mem.splitSequence(u8, message, "\r\n");
    while (lines.next()) |line| {
        if (lines.peek() == null and line.len == 0) break; // after the last CRLF
        if (std.mem.startsWith(u8, line, ".")) try w.writeByte('.');
        try w.writeAll(line);
        try w.writeAll("\r\n");
    }
}

fn isAscii(text: []const u8) bool {
    for (text) |ch| if (ch > 0x7f) return false;
    return true;
}

fn base64(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(text.len));
    return std.base64.standard.Encoder.encode(out, text);
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

/// A session against canned server replies; what the client wrote is kept.
const Fake = struct {
    arena: std.heap.ArenaAllocator,
    reader: Io.Reader,
    sent: Io.Writer.Allocating,

    fn init(server_says: []const u8) Fake {
        return .{
            .arena = .init(testing.allocator),
            .reader = .fixed(server_says),
            .sent = .init(testing.allocator),
        };
    }
    fn deinit(self: *Fake) void {
        self.sent.deinit();
        self.arena.deinit();
    }
    fn session(self: *Fake) Session {
        return .{ .arena = self.arena.allocator(), .reader = &self.reader, .writer = &self.sent.writer };
    }
};

const ehlo_reply = "250-mail.example.com\r\n250-SIZE 1000\r\n250-STARTTLS\r\n250 AUTH LOGIN PLAIN\r\n";
const two_recipients: Envelope = .{ .from = "ada@example.com", .recipients = &.{ "bob@example.com", "carol@example.com" } };

test "Capabilities.parse: keywords, AUTH mechanisms and SIZE" {
    const caps = Capabilities.parse(.{ .code = 250, .text = "mail.example.com\nsize 1000\nSTARTTLS\nAUTH=LOGIN\nSMTPUTF8" });
    try testing.expect(caps.starttls and caps.auth_login and caps.smtputf8);
    try testing.expect(!caps.auth_plain);
    try testing.expectEqual(@as(?u64, 1000), caps.max_size);
    try testing.expectEqual(Capabilities{}, Capabilities.parse(.{ .code = 250, .text = "mail.example.com" }));
}

test "a whole conversation: greeting, EHLO, AUTH PLAIN, envelope, data, QUIT" {
    var fake: Fake = .init("220 ready\r\n" ++ ehlo_reply ++ "235 ok\r\n250 ok\r\n250 ok\r\n251 forwarded\r\n354 go\r\n250 queued\r\n221 bye\r\n");
    defer fake.deinit();
    const s = fake.session();
    try s.greeting();
    const caps = try s.hello("client.example.com");
    try s.authenticate(caps, "ada", "secret");
    try s.send(caps, two_recipients, "Subject: Hi\r\n\r\n.hidden\r\nend\r\n");
    s.quit();
    try testing.expectEqualStrings(
        "EHLO client.example.com\r\n" ++
            "AUTH PLAIN AGFkYQBzZWNyZXQ=\r\n" ++
            "MAIL FROM:<ada@example.com>\r\n" ++
            "RCPT TO:<bob@example.com>\r\n" ++
            "RCPT TO:<carol@example.com>\r\n" ++
            "DATA\r\n" ++
            "Subject: Hi\r\n\r\n..hidden\r\nend\r\n.\r\n" ++
            "QUIT\r\n",
        fake.sent.written(),
    );
}

/// A writer that hands its bytes to another one without flushing it, as
/// the TLS writer does with the socket's.
const Layer = struct {
    below: *Io.Writer,
    writer: Io.Writer,

    fn init(below: *Io.Writer, buffer: []u8) Layer {
        return .{ .below = below, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Layer = @alignCast(@fieldParentPtr("writer", w));
        try self.below.writeAll(w.buffered());
        w.end = 0;
        return self.below.writeSplat(data, splat);
    }
};

test "a command reaches the socket under a writer that does not flush it" {
    var fake: Fake = .init("250 ok\r\n");
    defer fake.deinit();
    var delivered: Io.Writer.Allocating = .init(testing.allocator);
    defer delivered.deinit();
    var socket_buffer: [64]u8 = undefined;
    var socket: Layer = .init(&delivered.writer, &socket_buffer);
    var tls_buffer: [64]u8 = undefined;
    var tls: Layer = .init(&socket.writer, &tls_buffer);

    var s = fake.session();
    s.writer = &tls.writer;
    s.socket = &socket.writer;
    _ = try s.hello("client.example.com");
    try testing.expectEqualStrings("EHLO client.example.com\r\n", delivered.written());
}

test "authenticate: AUTH LOGIN when PLAIN is not offered" {
    var fake: Fake = .init("334 VXNlcm5hbWU6\r\n334 UGFzc3dvcmQ6\r\n235 ok\r\n");
    defer fake.deinit();
    try fake.session().authenticate(.{ .auth_login = true }, "ada", "secret");
    try testing.expectEqualStrings("AUTH LOGIN\r\nYWRh\r\nc2VjcmV0\r\n", fake.sent.written());
}

test "authenticate: refused credentials and no known mechanism are MailUnauthorized" {
    var refused: Fake = .init("535 5.7.8 bad credentials\r\n");
    defer refused.deinit();
    try testing.expectError(error.MailUnauthorized, refused.session().authenticate(.{ .auth_plain = true }, "ada", "wrong"));

    var none: Fake = .init("");
    defer none.deinit();
    try testing.expectError(error.MailUnauthorized, none.session().authenticate(.{}, "ada", "secret"));
}

test "startTls: never goes on in the clear without the server's STARTTLS" {
    var fake: Fake = .init("");
    defer fake.deinit();
    try testing.expectError(error.MailDeliveryFailed, fake.session().startTls(.{}));
    try testing.expectEqualStrings("", fake.sent.written());
}

test "send: a refused recipient stops before DATA" {
    var fake: Fake = .init("250 ok\r\n550 5.1.1 no such user\r\n");
    defer fake.deinit();
    try testing.expectError(error.MailRejected, fake.session().send(.{}, two_recipients, "x\r\n"));
    try testing.expect(std.mem.indexOf(u8, fake.sent.written(), "DATA") == null);
}

test "send: a temporary failure is MailDeliveryFailed; 530 at MAIL is MailUnauthorized" {
    var busy: Fake = .init("451 try later\r\n");
    defer busy.deinit();
    try testing.expectError(error.MailDeliveryFailed, busy.session().send(.{}, two_recipients, "x\r\n"));

    var no_auth: Fake = .init("530 5.7.0 authentication required\r\n");
    defer no_auth.deinit();
    try testing.expectError(error.MailUnauthorized, no_auth.session().send(.{}, two_recipients, "x\r\n"));
}

test "send: a login asked for with another code at MAIL FROM is MailUnauthorized" {
    const replies = [_][]const u8{
        "502 5.7.0 Please authenticate first\r\n",
        "550 Unauthenticated senders not allowed\r\n",
    };
    for (replies) |reply| {
        var fake: Fake = .init(reply);
        defer fake.deinit();
        try testing.expectError(error.MailUnauthorized, fake.session().send(.{}, two_recipients, "x\r\n"));
    }
    var policy: Fake = .init("550 5.7.1 sender rejected by policy\r\n");
    defer policy.deinit();
    try testing.expectError(error.MailRejected, policy.session().send(.{}, two_recipients, "x\r\n"));
}

test "send: a message over the server's SIZE is refused before MAIL FROM" {
    var fake: Fake = .init("");
    defer fake.deinit();
    try testing.expectError(error.MailRejected, fake.session().send(.{ .max_size = 3 }, two_recipients, "1234\r\n"));
    try testing.expectEqualStrings("", fake.sent.written());
}

test "send: non-ASCII addresses need SMTPUTF8" {
    const utf8_envelope: Envelope = .{ .from = "josé@example.com", .recipients = &.{"bob@example.com"} };
    var refused: Fake = .init("");
    defer refused.deinit();
    try testing.expectError(error.MailRejected, refused.session().send(.{}, utf8_envelope, "x\r\n"));

    var offered: Fake = .init("250 ok\r\n250 ok\r\n354 go\r\n250 ok\r\n");
    defer offered.deinit();
    try offered.session().send(.{ .smtputf8 = true }, utf8_envelope, "x\r\n");
    try testing.expect(std.mem.startsWith(u8, offered.sent.written(), "MAIL FROM:<josé@example.com> SMTPUTF8\r\n"));
}

test "greeting: a server that refuses service, or hangs up" {
    var refused: Fake = .init("554 no service\r\n");
    defer refused.deinit();
    try testing.expectError(error.MailDeliveryFailed, refused.session().greeting());

    var gone: Fake = .init("");
    defer gone.deinit();
    try testing.expectError(error.EndOfStream, gone.session().greeting());
}
