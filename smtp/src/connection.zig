//! Internal: the socket to the mail server, in the clear until TLS starts
//! (at once on port 465, after STARTTLS on 587). The server's certificate is
//! checked against the system's root certificates, loaded once per `Trust`
//! and shared by every send.

const std = @import("std");

const Io = std.Io;
const tls = std.crypto.tls;
const Bundle = std.crypto.Certificate.Bundle;

/// The root certificates TLS checks servers against: read from the system
/// on the first TLS connection, then kept.
pub const Trust = struct {
    gpa: std.mem.Allocator,
    lock: Io.RwLock = .init,
    bundle: Bundle = .empty,
    loaded: bool = false,

    pub fn deinit(self: *Trust) void {
        self.bundle.deinit(self.gpa);
    }

    fn load(self: *Trust, io: Io) !void {
        {
            try self.lock.lockShared(io);
            defer self.lock.unlockShared(io);
            if (self.loaded) return;
        }
        var bundle: Bundle = .empty;
        defer bundle.deinit(self.gpa);
        try bundle.rescan(self.gpa, io, Io.Clock.real.now(io));

        try self.lock.lock(io);
        defer self.lock.unlock(io);
        if (self.loaded) return;
        std.mem.swap(Bundle, &self.bundle, &bundle);
        self.loaded = true;
    }
};

/// Bytes of decrypted data held at once beyond one TLS record.
const read_buffer_len = 8 * 1024;
const write_buffer_len = 8 * 1024;

pub const Connection = struct {
    io: Io,
    stream: Io.net.Stream,
    socket_reader: Io.net.Stream.Reader,
    socket_writer: Io.net.Stream.Writer,
    tls_client: ?tls.Client = null,

    /// Connects to `host:port`. The Connection lives in `arena` (its reader
    /// and writer point into it): `close` it, nothing to free.
    pub fn open(arena: std.mem.Allocator, io: Io, host: []const u8, port: u16) !*Connection {
        const name = try Io.net.HostName.init(host);
        const stream = try name.connect(io, port, .{ .mode = .stream });
        errdefer stream.close(io);
        const self = try arena.create(Connection);
        // Both socket buffers hold a whole TLS record, for when TLS starts.
        self.* = .{
            .io = io,
            .stream = stream,
            .socket_reader = stream.reader(io, try arena.alloc(u8, tls.Client.min_buffer_len)),
            .socket_writer = stream.writer(io, try arena.alloc(u8, tls.Client.min_buffer_len)),
        };
        return self;
    }

    /// The TLS handshake, checking that the certificate is valid and was
    /// issued for `host`. From here on `reader` and `writer` are encrypted.
    pub fn startTls(self: *Connection, arena: std.mem.Allocator, host: []const u8, trust: *Trust) !void {
        try trust.load(self.io);
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        self.io.random(&entropy);
        self.tls_client = tls.Client.init(&self.socket_reader.interface, &self.socket_writer.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = trust.gpa, .io = self.io, .lock = &trust.lock, .bundle = &trust.bundle } },
            .read_buffer = try arena.alloc(u8, tls.Client.min_buffer_len + read_buffer_len),
            .write_buffer = try arena.alloc(u8, write_buffer_len),
            .entropy = &entropy,
            .realtime_now = Io.Clock.real.now(self.io),
        }) catch |err| return switch (err) {
            error.WriteFailed => self.socket_writer.err orelse err,
            error.ReadFailed => self.socket_reader.err orelse err,
            else => err,
        };
    }

    pub fn reader(self: *Connection) *Io.Reader {
        if (self.tls_client) |*client| return &client.reader;
        return &self.socket_reader.interface;
    }

    pub fn writer(self: *Connection) *Io.Writer {
        if (self.tls_client) |*client| return &client.writer;
        return &self.socket_writer.interface;
    }

    /// Under TLS, the socket's writer, which `writer().flush()` fills but
    /// does not flush; null in the clear.
    pub fn socket(self: *Connection) ?*Io.Writer {
        if (self.tls_client == null) return null;
        return &self.socket_writer.interface;
    }

    /// Ends TLS politely when it was on, then closes the socket.
    pub fn close(self: *Connection) void {
        if (self.tls_client) |*client| {
            // Best effort: the server may already have hung up after QUIT.
            client.end() catch {};
            self.socket_writer.interface.flush() catch {};
        }
        self.stream.close(self.io);
    }
};
