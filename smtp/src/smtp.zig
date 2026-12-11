//! Sending `spider.mail` through an SMTP server (`spider_smtp`): any mail
//! provider's SMTP relay, a company's own mail server, or a local mail
//! catcher in development. It plugs into `spider.mail.Mailer` as a
//! `.custom` transport, so the app's code that sends stays the same.
//!
//! ```zig
//! const smtp = @import("spider_smtp");
//!
//! // once, at startup: the Smtp must outlive the Mailer
//! var server: smtp.Smtp = try .init(allocator, try smtp.Config.fromEnv());
//! defer server.deinit();
//! const mailer: spider.mail.Mailer = .{
//!     .backend = .{ .custom = server.transport() },
//!     .from = try spider.mail.Mailbox.parse("Shop <shop@example.com>"),
//! };
//!
//! // in a handler, as with any backend
//! _ = try mailer.send(c, .{ .to = &.{.{ .address = "ada@example.com" }}, .subject = "Hi", .text = "Hello" });
//! ```
//!
//! TLS by default (STARTTLS on 587, or implicit TLS on 465), with the
//! server's certificate checked against the system's root certificates;
//! AUTH PLAIN or LOGIN. A password is never sent in the clear: `.none` is
//! for a server on the same machine or network that asks for no login.
//! One connection per message. No attachments (`spider.mail` has none).
//!
//! A Spider module (`spider_module` below) with no tables or routes:
//! mounting it is optional, and makes the server refuse to start while the
//! SMTP_* variables are set but wrong.

const std = @import("std");
const builtin = @import("builtin");
const spider = @import("spider");
const mime = @import("mime.zig");
const session = @import("session.zig");
const connection = @import("connection.zig");

const Mail = spider.mail.Mail;
const Receipt = spider.mail.Receipt;
const Io = std.Io;

// warn under `zig test` only: the test runner fails any test that logs at
// err level, and the tests trigger these on purpose.
const log = if (builtin.is_test) std.log.warn else std.log.err;

pub const spider_module = spider.module(.{
    .name = "smtp",
    .version = "0.1.0",
    .spider = ">=0.14.0-dev <0.15.0",
    .env = .{ .optional = .{ "SMTP_HOST", "SMTP_PORT", "SMTP_SECURITY", "SMTP_USERNAME", "SMTP_PASSWORD", "SMTP_CLIENT_NAME", "MAIL_TIMEOUT_MS" } },
});

/// Run before the server starts, when the module is mounted: with SMTP_HOST
/// set, the other SMTP_* variables must make a valid `Config`.
pub fn check(c: *spider.Check) !void {
    if (c.env("SMTP_HOST") == null) return;
    if (Config.fromLookup(spider.env.get)) |_| {} else |err| {
        c.fail("SMTP settings: {s} (see Config.fromEnv)", .{@errorName(err)});
    }
}

/// How the connection is protected.
pub const Security = enum {
    /// Connect in the clear, then STARTTLS before anything else; the send
    /// fails if the server does not offer it. Port 587 by default.
    starttls,
    /// TLS from the first byte. Port 465 by default.
    tls,
    /// No TLS at all, and no login. Port 25 by default. For a server on the
    /// same machine or a trusted network (a mail catcher in development).
    none,
};

/// Where and how to send.
pub const Config = struct {
    /// The server's host name. With TLS the certificate must be issued for it.
    host: []const u8,
    /// null: 587, 465 or 25, after `security`.
    port: ?u16 = null,
    security: Security = .starttls,
    /// Both or neither. Not allowed with `security = .none`.
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    /// The name this client gives in EHLO.
    client_name: []const u8 = "localhost",
    /// How long one send may take, connection included, before it fails
    /// with `error.MailDeliveryFailed`. 0: no limit.
    timeout_ms: u32 = 30_000,

    /// The port in `port`, or the usual one for `security`.
    pub fn portOrDefault(self: Config) u16 {
        return self.port orelse switch (self.security) {
            .starttls => 587,
            .tls => 465,
            .none => 25,
        };
    }

    /// Fails when the settings cannot work: `SmtpHostMissing`,
    /// `SmtpCredentialsIncomplete` (a username without a password or the
    /// other way round), `SmtpLoginWithoutTls` (credentials with
    /// `security = .none`).
    pub fn validate(self: Config) !void {
        if (self.host.len == 0) return error.SmtpHostMissing;
        if ((self.username == null) != (self.password == null)) return error.SmtpCredentialsIncomplete;
        if (self.username != null and self.security == .none) return error.SmtpLoginWithoutTls;
    }

    /// Reads SMTP_HOST (required), SMTP_PORT, SMTP_SECURITY (starttls, tls or
    /// none; default starttls), SMTP_USERNAME, SMTP_PASSWORD,
    /// SMTP_CLIENT_NAME and MAIL_TIMEOUT_MS (default 30000, 0 for no limit),
    /// with `.env` loaded. Fails as `validate`, and with `SmtpPortInvalid`,
    /// `SmtpSecurityUnknown` or `SmtpTimeoutInvalid` for a value that does
    /// not parse. The strings are borrowed from the environment.
    pub fn fromEnv() !Config {
        return fromLookup(spider.env.get);
    }

    /// fromEnv() over any variable lookup.
    pub fn fromLookup(lookup: *const fn (key: []const u8) ?[]const u8) !Config {
        var config: Config = .{ .host = nonEmpty(lookup("SMTP_HOST")) orelse return error.SmtpHostMissing };
        if (nonEmpty(lookup("SMTP_PORT"))) |text| config.port = std.fmt.parseInt(u16, text, 10) catch return error.SmtpPortInvalid;
        if (nonEmpty(lookup("SMTP_SECURITY"))) |text| config.security = std.meta.stringToEnum(Security, text) orelse return error.SmtpSecurityUnknown;
        config.username = nonEmpty(lookup("SMTP_USERNAME"));
        config.password = nonEmpty(lookup("SMTP_PASSWORD"));
        if (nonEmpty(lookup("SMTP_CLIENT_NAME"))) |name| config.client_name = name;
        if (nonEmpty(lookup("MAIL_TIMEOUT_MS"))) |text| config.timeout_ms = std.fmt.parseInt(u32, text, 10) catch return error.SmtpTimeoutInvalid;
        try config.validate();
        return config;
    }
};

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len == 0) null else v;
}

/// One SMTP server to send through. Create it once at startup and keep it
/// (it holds the root certificates, read on the first TLS send); safe to
/// use from several requests at once.
pub const Smtp = struct {
    config: Config,
    trust: connection.Trust,

    /// Fails as `Config.validate`. `gpa` holds the root certificates until
    /// `deinit`.
    pub fn init(gpa: std.mem.Allocator, config: Config) !Smtp {
        try config.validate();
        return .{ .config = config, .trust = .{ .gpa = gpa } };
    }

    pub fn deinit(self: *Smtp) void {
        self.trust.deinit();
    }

    /// The transport for `spider.mail.Mailer`: `.backend = .{ .custom =
    /// smtp.transport() }`. Errors of a send: `MailUnauthorized` (the server
    /// refused the login, or wants one), `MailRejected` (it refused this
    /// message, sender or a recipient: nothing was sent to anyone),
    /// `MailDeliveryFailed` (network, TLS, a temporary refusal, or the
    /// timeout: worth retrying). The receipt's id is the Message-ID this
    /// transport gave the message, without the angle brackets.
    pub fn transport(self: *Smtp) spider.mail.Transport {
        return .{ .ptr = self, .sendFn = sendFn };
    }

    fn sendFn(ptr: *anyopaque, arena: std.mem.Allocator, io: Io, mail: Mail) anyerror!Receipt {
        const self: *Smtp = @ptrCast(@alignCast(ptr));
        return self.send(arena, io, mail);
    }

    fn send(self: *Smtp, arena: std.mem.Allocator, io: Io, mail: Mail) !Receipt {
        const from = mail.from.?.address;
        const id = try uniqueId(arena, io);
        const message_id = try std.fmt.allocPrint(arena, "{s}@{s}", .{ id, domainOf(from) });
        var date_buffer: [40]u8 = undefined;
        const message = try mime.render(arena, mail, .{
            .message_id = try std.fmt.allocPrint(arena, "<{s}>", .{message_id}),
            .date = try mime.formatDate(&date_buffer, @intCast(@max(0, Io.Clock.real.now(io).toSeconds()))),
            .boundary = try std.fmt.allocPrint(arena, "=_{s}", .{id}),
        });
        const envelope: session.Envelope = .{ .from = from, .recipients = try recipients(arena, mail) };

        self.deliverWithin(arena, io, envelope, message) catch |err| return mailError(err);
        return .{ .message_id = message_id };
    }

    /// The conversation, raced against `timeout_ms`. Whoever loses is
    /// canceled: cancelation interrupts a blocked read or write, and the
    /// conversation's own `defer` closes the socket.
    fn deliverWithin(self: *Smtp, arena: std.mem.Allocator, io: Io, envelope: session.Envelope, message: []const u8) !void {
        if (self.config.timeout_ms == 0) return self.deliver(arena, io, envelope, message);

        var buffer: [2]Race = undefined;
        var select: Io.Select(Race) = .init(io, &buffer);
        defer while (select.cancel()) |_| {};
        try select.concurrent(.delivered, deliver, .{ self, arena, io, envelope, message });
        try select.concurrent(.deadline, Io.sleep, .{ io, Io.Duration.fromMilliseconds(self.config.timeout_ms), Io.Clock.awake });
        return switch (try select.await()) {
            .delivered => |outcome| outcome,
            .deadline => {
                log("smtp: no answer from {s} within {d} ms", .{ self.config.host, self.config.timeout_ms });
                return error.MailDeliveryFailed;
            },
        };
    }

    const Race = union(enum) {
        delivered: anyerror!void,
        deadline: Io.Cancelable!void,
    };

    fn deliver(self: *Smtp, arena: std.mem.Allocator, io: Io, envelope: session.Envelope, message: []const u8) anyerror!void {
        const config = self.config;
        const link = try connection.Connection.open(arena, io, config.host, config.portOrDefault());
        defer link.close();
        if (config.security == .tls) try link.startTls(arena, config.host, &self.trust);

        var conversation: session.Session = .{ .arena = arena, .reader = link.reader(), .writer = link.writer(), .socket = link.socket() };
        try conversation.greeting();
        var caps = try conversation.hello(config.client_name);
        if (config.security == .starttls) {
            try conversation.startTls(caps);
            try link.startTls(arena, config.host, &self.trust);
            conversation.reader = link.reader();
            conversation.writer = link.writer();
            conversation.socket = link.socket();
            caps = try conversation.hello(config.client_name);
        }
        if (config.username) |username| try conversation.authenticate(caps, username, config.password.?);
        try conversation.send(caps, envelope, message);
        conversation.quit();
    }
};

/// The `spider.mail` errors pass through; anything else (DNS, connection,
/// TLS, a server that hangs up or talks nonsense) is a failed delivery,
/// named in the log.
fn mailError(err: anyerror) anyerror {
    switch (err) {
        error.MailUnauthorized, error.MailRejected, error.MailDeliveryFailed, error.OutOfMemory, error.Canceled => return err,
        else => {
            log("smtp: delivery failed: {s}", .{@errorName(err)});
            return error.MailDeliveryFailed;
        },
    }
}

/// 16 random bytes in hex: the Message-ID's left part and the MIME boundary.
fn uniqueId(arena: std.mem.Allocator, io: Io) ![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    return std.fmt.allocPrint(arena, "{x}", .{&bytes});
}

fn domainOf(address: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, address, '@') orelse return address;
    return address[at + 1 ..];
}

/// Every address the server delivers to: To, Cc and Bcc.
fn recipients(arena: std.mem.Allocator, mail: Mail) ![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    for ([_][]const spider.mail.Mailbox{ mail.to, mail.cc, mail.bcc }) |list| {
        for (list) |mailbox| try all.append(arena, mailbox.address);
    }
    return all.items;
}

// ── tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

test {
    _ = mime;
    _ = session;
    _ = @import("reply.zig");
}

fn lookupIn(comptime pairs: []const [2][]const u8) *const fn ([]const u8) ?[]const u8 {
    return struct {
        fn get(key: []const u8) ?[]const u8 {
            for (pairs) |pair| if (std.mem.eql(u8, pair[0], key)) return pair[1];
            return null;
        }
    }.get;
}

test "the manifest compiles against this Spider" {
    try testing.expectEqualStrings("smtp", spider_module.manifest.name);
    try testing.expectEqualStrings("0.1.0", spider_module.manifest.version);
}

test "Config.fromLookup: every variable" {
    const config = try Config.fromLookup(lookupIn(&.{
        .{ "SMTP_HOST", "smtp.example.com" },
        .{ "SMTP_PORT", "2525" },
        .{ "SMTP_SECURITY", "tls" },
        .{ "SMTP_USERNAME", "ada" },
        .{ "SMTP_PASSWORD", "secret" },
        .{ "SMTP_CLIENT_NAME", "app.example.com" },
        .{ "MAIL_TIMEOUT_MS", "5000" },
    }));
    try testing.expectEqualStrings("smtp.example.com", config.host);
    try testing.expectEqual(@as(u16, 2525), config.portOrDefault());
    try testing.expectEqual(Security.tls, config.security);
    try testing.expectEqualStrings("ada", config.username.?);
    try testing.expectEqualStrings("app.example.com", config.client_name);
    try testing.expectEqual(@as(u32, 5000), config.timeout_ms);
}

test "Config.fromLookup: defaults, and the port follows the security" {
    const config = try Config.fromLookup(lookupIn(&.{.{ "SMTP_HOST", "smtp.example.com" }}));
    try testing.expectEqual(Security.starttls, config.security);
    try testing.expectEqual(@as(u16, 587), config.portOrDefault());
    try testing.expectEqual(@as(u32, 30_000), config.timeout_ms);
    try testing.expectEqual(@as(u16, 465), (Config{ .host = "h", .security = .tls }).portOrDefault());
    try testing.expectEqual(@as(u16, 25), (Config{ .host = "h", .security = .none }).portOrDefault());
}

test "Config.fromLookup: settings that cannot work" {
    try testing.expectError(error.SmtpHostMissing, Config.fromLookup(lookupIn(&.{.{ "SMTP_HOST", "" }})));
    try testing.expectError(error.SmtpPortInvalid, Config.fromLookup(lookupIn(&.{ .{ "SMTP_HOST", "h" }, .{ "SMTP_PORT", "70000" } })));
    try testing.expectError(error.SmtpSecurityUnknown, Config.fromLookup(lookupIn(&.{ .{ "SMTP_HOST", "h" }, .{ "SMTP_SECURITY", "ssl" } })));
    try testing.expectError(error.SmtpTimeoutInvalid, Config.fromLookup(lookupIn(&.{ .{ "SMTP_HOST", "h" }, .{ "MAIL_TIMEOUT_MS", "soon" } })));
    try testing.expectError(error.SmtpCredentialsIncomplete, Config.fromLookup(lookupIn(&.{ .{ "SMTP_HOST", "h" }, .{ "SMTP_USERNAME", "ada" } })));
    try testing.expectError(error.SmtpLoginWithoutTls, Config.fromLookup(lookupIn(&.{
        .{ "SMTP_HOST", "h" },
        .{ "SMTP_SECURITY", "none" },
        .{ "SMTP_USERNAME", "ada" },
        .{ "SMTP_PASSWORD", "secret" },
    })));
}

test "Smtp.init refuses a config that cannot work" {
    try testing.expectError(error.SmtpLoginWithoutTls, Smtp.init(testing.allocator, .{
        .host = "h",
        .security = .none,
        .username = "ada",
        .password = "secret",
    }));
}

test "recipients: to, cc and bcc, in that order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const all = try recipients(arena.allocator(), .{
        .to = &.{.{ .address = "a@example.com" }},
        .cc = &.{.{ .address = "b@example.com" }},
        .bcc = &.{.{ .address = "c@example.com" }},
    });
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("c@example.com", all[2]);
}
