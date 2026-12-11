# spider_smtp

Sends `spider.mail` through an SMTP server: a mail provider's SMTP relay,
a company's own mail server, or a local mail catcher in development. It
plugs into `spider.mail.Mailer` as a `.custom` transport, so the code that
sends mail does not change.

- **TLS by default**: STARTTLS on port 587, or TLS from the first byte on
  465. The server's certificate is checked against the system's root
  certificates and must be issued for the host name. A server that does
  not offer STARTTLS is refused, never talked to in the clear.
- **Login** with AUTH PLAIN, or AUTH LOGIN when that is all the server
  offers. A password is never sent without TLS: `security = .none` (port
  25) is for a server on the same machine or a trusted network that asks
  for no login.
- **Messages** as `spider.mail` builds them: text, HTML or both
  (`multipart/alternative`), quoted-printable, any language in the subject
  and the names (RFC 2047). Bcc goes in the envelope only, never in the
  headers. Addresses outside ASCII need a server that offers SMTPUTF8.
- **All or nothing**: a refused sender or recipient stops the send before
  the message is transmitted, so no one gets it.
- **A deadline** for the whole send (30 seconds unless set otherwise),
  connection included.
- The same errors as the other `spider.mail` backends: `MailUnauthorized`
  (the login was refused, or the server wants one), `MailRejected` (this
  message, sender or recipient will not be taken), `MailDeliveryFailed`
  (network, TLS, a temporary refusal, the deadline: worth retrying). The
  server's own words go to the log.

Not in this version: attachments (`spider.mail` has none), OAuth login
(XOAUTH2), keeping connections open between sends, and servers that ask
the client for a certificate during the TLS handshake.

## Use

```zig
// build.zig — the package gets the app's own spider
const modules_dep = b.dependency("spider_modules", .{});
const smtp_mod = b.createModule(.{
    .root_source_file = modules_dep.path("smtp/src/smtp.zig"),
    .target = target,
    .imports = &.{.{ .name = "spider", .module = spider_mod }},
});
exe.root_module.addImport("spider_smtp", smtp_mod);
```

```zig
// main.zig — once, at startup: the Smtp must outlive the Mailer
const smtp = @import("spider_smtp");

var server: smtp.Smtp = try .init(allocator, try smtp.Config.fromEnv());
defer server.deinit();
const mailer: spider.mail.Mailer = .{
    .backend = .{ .custom = server.transport() },
    .from = try spider.mail.Mailbox.parse("Shop <shop@example.com>"),
};

// in a handler, as with any backend
_ = try mailer.send(c, .{
    .to = &.{.{ .address = "ada@example.com" }},
    .subject = "Your order",
    .text = "Thanks!",
    .html = "<p>Thanks!</p>",
});
```

Tests keep using the `.memory` backend of `spider.mail`; only `main.zig`
chooses SMTP.

## Settings

`Config.fromEnv()` reads, with `.env` loaded:

| Variable | Meaning | Default |
|---|---|---|
| `SMTP_HOST` | the server's host name (required) | — |
| `SMTP_SECURITY` | `starttls`, `tls` or `none` | `starttls` |
| `SMTP_PORT` | the port | 587, 465 or 25, after the security |
| `SMTP_USERNAME`, `SMTP_PASSWORD` | the login, both or neither | no login |
| `SMTP_CLIENT_NAME` | the name given in EHLO | `localhost` |
| `MAIL_TIMEOUT_MS` | how long one send may take; 0 for no limit | 30000 |

Settings that cannot work fail at startup: `SmtpHostMissing`,
`SmtpCredentialsIncomplete`, `SmtpLoginWithoutTls`, `SmtpPortInvalid`,
`SmtpSecurityUnknown`, `SmtpTimeoutInvalid`. Mounting the module
(`server.mount(.{@import("spider_smtp")})`) also makes `spider check
--modules` and `listen()` report them; mounting is optional.

In development, a local mail catcher listening on port 1025 takes the mail
without sending it anywhere: `SMTP_HOST=localhost`, `SMTP_PORT=1025`,
`SMTP_SECURITY=none`.

## Tests

```sh
zig build test-smtp --fork=../spider   # from the repository's root
```

Unit tests of the message, the replies and the conversation, then the
transport against a scripted SMTP server on 127.0.0.1 (a whole send, a
refused recipient, a silent server and the deadline, a server that hangs
up, nobody listening). No network needed.
