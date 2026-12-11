// The SMTP transport against a scripted local server, over a real socket:
// no network needed. The server answers each command the client sends with
// the next reply of its script (the message after DATA counts as one
// command), records what it received, and can go silent or hang up.
//
//   zig build test-smtp
//
// The server runs on its own thread with its own Io; the transport under
// test gets another.

const std = @import("std");
const spider = @import("spider");
const smtp = @import("spider_smtp");

const Io = std.Io;
const t = std.testing;

const Step = union(enum) {
    /// Send this reply (CRLF added).
    reply: []const u8,
    /// Read the next command and say nothing for this long.
    silent_ms: u32,
    /// Close the connection.
    hang_up,
};

const Server = struct {
    threaded: Io.Threaded,
    listener: Io.net.Server,
    port: u16,
    script: []const Step,
    thread: std.Thread,
    /// Everything the client sent, commands and message.
    received: std.ArrayList(u8) = .empty,
    joined: bool = false,

    fn start(script: []const Step) !*Server {
        const self = try std.heap.smp_allocator.create(Server);
        errdefer std.heap.smp_allocator.destroy(self);
        self.* = .{ .threaded = .init(std.heap.smp_allocator, .{}), .listener = undefined, .port = 0, .script = script, .thread = undefined };
        const io = self.threaded.io();
        var address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.listener = try address.listen(io, .{ .reuse_address = true });
        self.port = self.listener.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    /// Waits until the script has run (or the client left).
    fn wait(self: *Server) void {
        if (self.joined) return;
        self.thread.join();
        self.joined = true;
    }

    fn stop(self: *Server) void {
        self.wait();
        const io = self.threaded.io();
        self.listener.deinit(io);
        self.received.deinit(std.heap.smp_allocator);
        self.threaded.deinit();
        std.heap.smp_allocator.destroy(self);
    }

    fn run(self: *Server) void {
        const io = self.threaded.io();
        const stream = self.listener.accept(io) catch return;
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &write_buffer);

        var message_next = false;
        for (self.script, 0..) |step, i| {
            // The greeting comes before any command.
            var command: []const u8 = "";
            if (i > 0) {
                const read = if (message_next) self.readMessage(&reader.interface) else self.readCommand(&reader.interface);
                command = read catch return;
            }
            message_next = false;
            switch (step) {
                .reply => |text| {
                    message_next = std.mem.eql(u8, command, "DATA\r\n") and std.mem.startsWith(u8, text, "354");
                    writer.interface.print("{s}\r\n", .{text}) catch return;
                    writer.interface.flush() catch return;
                },
                .silent_ms => |ms| Io.sleep(io, .fromMilliseconds(ms), .awake) catch {},
                .hang_up => return,
            }
        }
    }

    fn readCommand(self: *Server, reader: *Io.Reader) ![]const u8 {
        const line = try reader.takeDelimiterInclusive('\n');
        const begin = self.received.items.len;
        try self.received.appendSlice(std.heap.smp_allocator, line);
        return self.received.items[begin..];
    }

    /// Lines up to the lone "." that ends the data.
    fn readMessage(self: *Server, reader: *Io.Reader) ![]const u8 {
        while (true) {
            const line = try self.readCommand(reader);
            if (std.mem.eql(u8, line, ".\r\n")) return line;
        }
    }
};

const Backend = struct {
    threaded: Io.Threaded,

    fn init() Backend {
        return .{ .threaded = .init(std.heap.smp_allocator, .{}) };
    }
    fn deinit(self: *Backend) void {
        self.threaded.deinit();
    }
};

const mail: spider.mail.Mail = .{
    .from = .{ .name = "Shop", .address = "shop@example.com" },
    .to = &.{.{ .address = "ada@example.com" }},
    .bcc = &.{.{ .address = "audit@example.com" }},
    .subject = "Your order",
    .text = "Thanks!\n.a line that starts with a dot",
};

const accepting = [_]Step{
    .{ .reply = "220 local ready" },
    .{ .reply = "250-local\r\n250 SIZE 100000" },
    .{ .reply = "250 sender ok" },
    .{ .reply = "250 ada ok" },
    .{ .reply = "250 audit ok" },
    .{ .reply = "354 go on" },
    .{ .reply = "250 queued" },
    .{ .reply = "221 bye" },
};

/// Sends `mail` through an Smtp pointed at 127.0.0.1:`port`, as an app
/// would: a Mailer with the transport.
fn sendTo(port: u16, timeout_ms: u32) !spider.mail.Receipt {
    var backend: Backend = .init();
    defer backend.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();

    var transport: smtp.Smtp = try .init(t.allocator, .{
        .host = "127.0.0.1",
        .port = port,
        .security = .none,
        .timeout_ms = timeout_ms,
    });
    defer transport.deinit();
    const mailer: spider.mail.Mailer = .{ .backend = .{ .custom = transport.transport() } };
    const receipt = try mailer.sendWith(arena.allocator(), backend.threaded.io(), mail);
    return .{ .message_id = try t.allocator.dupe(u8, receipt.message_id.?) };
}

test "a message goes through: envelope with bcc, headers without it, dot-stuffed body" {
    const server: *Server = try .start(&accepting);
    defer server.stop();

    const receipt = try sendTo(server.port, 5000);
    defer t.allocator.free(receipt.message_id.?);
    server.wait();
    const got = server.received.items;

    try t.expect(std.mem.startsWith(u8, got, "EHLO localhost\r\nMAIL FROM:<shop@example.com>\r\nRCPT TO:<ada@example.com>\r\nRCPT TO:<audit@example.com>\r\nDATA\r\n"));
    try t.expect(std.mem.indexOf(u8, got, "From: Shop <shop@example.com>\r\n") != null);
    try t.expect(std.mem.indexOf(u8, got, "audit@example.com>\r\nDATA") != null);
    try t.expect(std.mem.indexOf(u8, got, "Bcc") == null);
    try t.expect(std.mem.indexOf(u8, got, "\r\n..a line that starts with a dot\r\n") != null);
    try t.expect(std.mem.endsWith(u8, got, "\r\n.\r\nQUIT\r\n"));
    const header = try std.fmt.allocPrint(t.allocator, "Message-ID: <{s}>\r\n", .{receipt.message_id.?});
    defer t.allocator.free(header);
    try t.expect(std.mem.indexOf(u8, got, header) != null);
    try t.expect(std.mem.endsWith(u8, receipt.message_id.?, "@example.com"));
}

test "a refused recipient is MailRejected, and no DATA is sent" {
    const server: *Server = try .start(&.{
        .{ .reply = "220 local ready" },
        .{ .reply = "250 local" },
        .{ .reply = "250 sender ok" },
        .{ .reply = "550 5.1.1 no such user" },
        .{ .reply = "221 bye" },
    });
    defer server.stop();
    try t.expectError(error.MailRejected, sendTo(server.port, 5000));
}

test "a server that goes silent fails at the timeout" {
    const server: *Server = try .start(&.{
        .{ .reply = "220 local ready" },
        .{ .silent_ms = 1500 },
    });
    defer server.stop();
    var backend: Backend = .init();
    defer backend.deinit();
    const io = backend.threaded.io();
    const started = Io.Timestamp.now(io, .awake);
    try t.expectError(error.MailDeliveryFailed, sendTo(server.port, 200));
    const waited = started.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try t.expect(waited < 1000);
}

test "a server that hangs up mid-conversation is MailDeliveryFailed" {
    const server: *Server = try .start(&.{
        .{ .reply = "220 local ready" },
        .{ .reply = "250 local" },
        .hang_up,
    });
    defer server.stop();
    try t.expectError(error.MailDeliveryFailed, sendTo(server.port, 5000));
}

test "nobody listening is MailDeliveryFailed" {
    // A port that was free a moment ago.
    const server: *Server = try .start(&.{.hang_up});
    const port = server.port;
    {
        // Let the server take its one connection and leave.
        var backend: Backend = .init();
        defer backend.deinit();
        const io = backend.threaded.io();
        var address = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
        const stream = try address.connect(io, .{ .mode = .stream });
        stream.close(io);
    }
    server.stop();

    try t.expectError(error.MailDeliveryFailed, sendTo(port, 5000));
}
