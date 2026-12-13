<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Design

## Scope

The deck talks to Discord™ three ways:

- **Webhooks:** plain text with `send`, and rich messages (content, embeds
  with fields, footer and author, buttons, per-message username and avatar)
  built with `message` and the builder steps and posted with `sendMessage`.
  `render` returns the JSON payload without sending it.
- **An interactions endpoint** for slash commands and buttons: `interactions`
  with `onCommand` / `onComponent` handlers, served from a `web` route by
  `serveInteraction`; replies, deferred replies, message updates, and
  `followUp` / `editReply` with the interaction token.
- **REST with a bot token:** `createMessage`, `editMessage`, and command
  registration (`setGlobalCommands`, `setGuildCommands`).
- **The gateway** for bots that read: `gateway` / `gatewayWith` keep the
  WebSocket connection (identify, heartbeat, resume), `nextEvent` hands out
  typed events (messages, reactions, members; any other dispatch as JSON
  text) from a bounded queue.

Out of scope:

- **Gateway sharding, compression and sends** other than heartbeat,
  Identify and Resume (presence, voice, member requests). One shard covers
  2,500 servers.
- **Attachments and uploads**, select menus, modals, autocomplete answers,
  threads and forum channels. Autocomplete and modal interactions are parsed
  and tagged, and get the "no handler" answer.
- **Client-side rate limiting.** The deck reports a 429 with its wait and
  bucket and leaves the retry to the caller (`waitForRetry`); it keeps no
  per-bucket state between calls.
- **Webhook payload limits** (content length, number of embeds and fields)
  are Discord's to enforce; a webhook send returns the `400`.

## Decisions

- **A deck, not a bundled module.** A client for one vendor's service belongs
  in the deck ecosystem, so Discord's API changes never touch the
  interpreter's release cycle. The deck is one of the bundled modules that
  `jennifer` moves out (M30.1 in its milestones, formerly M28.32).
- **Same surface as the module.** The types and functions are those of the
  standard library's `discord` module, so migrating changes only the import.
  Three additions differ: `noMentions` with the `Message` field
  `allowedMentions` behind it, the colour range check in `embed`, and the
  webhook URL check.
- **The response is returned, not judged.** `send` and `sendMessage` return
  the `http.Response`. Discord answers `204` on success; a deleted webhook
  (`404`), a malformed payload (`400`) or rate limiting (`429`) is a response
  the caller reads, not an error. A notifier usually logs a failure and
  carries on, and a status is easier to log than a caught error.
- **Immutable builder.** Every step takes a `Message` and returns a new one,
  so a partly built message can be reused as a template. The field, footer
  and author steps modify the latest embed.
- **Hand-rendered JSON.** `render` writes the payload itself, with every
  string passed through `json.encode`, so the key order is fixed and empty
  parts (no username, no avatar, no content, no embeds) are left out instead
  of being sent as empty strings, which Discord would reject or show.
- **The interaction signature before anything else.** `handleInteraction`
  verifies Discord's Ed25519 signature over timestamp + body, and that the
  timestamp is within 5 minutes, before the body is decoded; anything else
  is a 401, as Discord requires and tests. The replay window keeps an old
  signed request from being sent again later.
- **Handlers are func values.** `onCommand` and `onComponent` keep them in
  the `Interactions` value; components match by the longest custom id prefix,
  so `"vote:"` handles `"vote:yes"` and `"vote:no"`. An interaction without
  a handler gets an ephemeral note rather than an error, since Discord shows
  the user a failure for anything but an answer.
- **Replies notify nobody by default.** `reply` and `replyEphemeral` send
  `allowed_mentions: {"parse": []}`, since a reply usually echoes a user's
  input; a message that should ping goes through `replyMessage`.
- **Bot errors are thrown, webhook answers returned.** The webhook sends keep
  the module's contract (the `http.Response`); the bot calls, new and with
  results to return, throw one `DiscordError` for every answer outside 2xx,
  with Discord's code and the rate limit fields.
- **Edits replace.** `editMessage`, `editReply` and `updateMessage` send an
  empty content, embed list or button list for the parts the new message
  leaves out, since Discord keeps whatever an edit does not mention.
- **Responses must fit the interaction.** An interaction response Discord
  refuses only shows the user "This interaction failed", so the deck checks
  it: message limits, and no message update answering a command. An
  autocomplete without a handler gets an empty choice list (the only answer
  it accepts).
- **Webhook buttons** need `?with_components=true`, which `sendMessage`
  adds; a channel webhook still shows only link buttons, custom-id buttons
  need a webhook owned by an application.
- **Inputs Discord would refuse are refused locally:** ids that are not
  snowflakes, malformed command and option names, descriptions out of range,
  required options after optional ones, more than 25 options or 100
  commands, duplicate names, button labels and custom ids out of range, rows
  of more than 5 buttons or messages of more than 5 rows, a duplicate custom
  id, a link button without an `https://` URL, username or avatar overrides
  on a bot message, a reply or message content over 2000 characters, more
  than 10 embeds, an embed title over 256 or description over 4096
  characters, more than 25 fields, more than 6000 characters of embed text.
- **A large interaction body is refused before its signature is checked**
  (413 over 1 MiB): the check runs for anyone who posts to the endpoint.
- **Mentions are opt-out per message.** Discord acts on `@everyone`, `@here`,
  `<@id>` and `<@&role>` wherever the text came from. `noMentions` adds
  `"allowed_mentions": {"parse": []}`; it is a builder step rather than a
  default so that a message meant to ping someone keeps working as it did in
  the module. `send` has no such option; untrusted text goes through
  `sendMessage`.

### The gateway

- **One task owns the connection.** The driver task is the only writer to
  the socket and the only holder of the session (id, resume URL, last
  sequence number); a reader task per connection only passes messages on.
  Everything reaches the driver through one channel: frames tagged with
  their connection's number (a stale reader's are dropped), `nextEvent`'s
  requests and `closeGateway`. No state is shared, so no lock is needed.
  The driver's state is one value, the session and the current connection's
  phase, which one function per event takes and returns (connect, timer,
  frame, failure); the event queue stays outside it, because before Jennifer
  0.29.0 handing a value to a function and back copies it.
- **The heartbeat runs on the driver,** which waits on its channel with
  `recvTimeout` up to the next beat. It never waits on the caller, so a slow
  `nextEvent` loop cannot starve the heartbeat. A beat not acknowledged by
  the next is a zombie connection: dropped with close 4000 and resumed.
- **The queue is the driver's list, handed out on request.** `nextEvent`
  asks, the driver answers from the queue or with the next event. The driver
  therefore never blocks on a slow reader. A full queue fails the gateway
  with `"limit"` after the queued events are read: dropping events would
  break the sequence the caller sees, blocking would stop the heartbeat.
- **Strict messages.** A message that is not JSON, lacks `op` (or `s`, `t`,
  `d` on a dispatch), carries an unknown opcode, is binary, or a typed event
  missing a field Discord always sends ends the gateway with a
  `DiscordError`. `MESSAGE_UPDATE` requires only `id` and `channel_id`,
  since Discord documents no guaranteed fields for it.
- **Reconnect policy** follows Discord's table: resume after a drop, op 7,
  op 9 `true` and the close codes that allow it; identify again after op 9
  `false` (waiting 1 to 5 base delays), 4007 and 4009; stop on 4004 and
  4010-4014. The deck closes with 4000 to keep the session and 1000 when it
  gives up or is closed. `maxRetries` bounds reconnects in a row: Discord
  resets a token that identifies 1000 times in a day.
- **URLs are checked like the REST base.** The gateway URL and READY's
  `resume_gateway_url` must be `wss://` (`ws://` only to loopback), since
  the token goes there. `GET /gateway/bot` reporting no session starts left
  is refused before connecting.
- **The driver task is discarded,** so a program that ends without
  `closeGateway` is not held open by it; its error still reaches
  `nextEvent` through `task.wait`.

## Errors

`DiscordError` (kind `"discord"`) is the one struct for every error of that
kind:

- an input the deck refuses, thrown before anything is sent, has `status` 0,
  and only that: a caller may retry it without risking a duplicate;
- a 2xx answer that cannot be read keeps its status;
- an answer outside 2xx from a bot call carries the HTTP `status`,
  Discord's JSON `code` and `message`, and for a 429 `retryAfterMs` (from
  `retry_after`, else `Retry-After`), `global` and the route's `bucket`.

- a gateway failure has `status` and `code` 0 and in `closeCode` the close
  code Discord ended the connection with (4004, 4010-4014, or any after
  reconnects ran out), or 0 for a malformed message. A field of its own, so
  `code` always means Discord's JSON error code.

The webhook sends return Discord's answer instead (see above). Transport
failures come from `http` with their own kind (malformed framing too, since
the request may have arrived): `"timeout"`, `"closed"`, `"limit"`, and
a `net.NetError` of kind `"net"`; an interaction token in the request path is
removed from their messages.

## Security and limits

- **The webhook URL is the credential.** It carries the webhook's token, so
  anyone holding it can post to the channel. The docs tell callers to read it
  from the environment or a config file.
- **No cleartext sends.** `http` sends a plain `http://` URL to any host in
  the clear, so the deck refuses anything but `https://`. `http://` is allowed
  only to `127.0.0.1`, `localhost` and `[::1]`, for a local test server. The
  host is taken from the authority after any `user@` part, so
  `http://127.0.0.1@evil.example/` is refused.
- **Untrusted text** belongs in a message sent with `noMentions`; the deck
  escapes it as JSON, so it cannot change the payload's structure.
- **The bot token** goes in the `Authorization` header, never in a URL, and
  only to the configured API base (`https://`, or `http://` to loopback for
  a test server). Follow-ups and `editReply` use the interaction token, which
  is in the path, and send no bot token.
- **The interactions endpoint** refuses an unsigned, wrongly signed or stale
  request with 401 before parsing it; only the 32-byte public key is needed
  to check, so the endpoint holds no secret.
- Response size, deadlines and redirects are `http`'s defaults; the deck adds
  no caps of its own and no retries.
- **Gateway caps:** 1000 queued events (at most 100000), 16 MiB per message
  (at most the `websocket` module's 64 MiB), 4096 bytes per sent payload
  (Discord's limit), 30 s for Hello, 5 reconnects in a row, delays doubling
  up to a minute. A reached cap is kind `"limit"`; the generic kinds from
  `websocket` and `net` pass through unchanged.

## Testing and validation

`src/discord_test.j` tests the rendered payloads directly (escaping, field,
footer and author order, identity overrides, mentions, colour range,
buttons) and sends through an `httpd` server on a loopback port that answers
like Discord: a webhook's `204` and unknown-webhook `404`, the REST answers,
a rate-limited `429` with its bucket, and an error with Discord's code; the
fake checks the method, path, `Authorization`, `User-Agent` and body. The
interactions tests sign requests with a key pair made at test time and check
PING, command and button dispatch, subcommand options, the 401 for a bad,
missing or stale signature, the 400 for a signed but malformed body, and
`serveInteraction` in a `web` app.

The gateway tests run against a fake gateway in the overlay: a `net`
listener that answers the WebSocket handshake and plays a script of steps
(send Hello, a dispatch, a close code; report the next payload with a given
op; answer heartbeats or not) while reporting what the client sent. They
cover the Identify and Resume payloads, the heartbeat with its sequence
number and ACK, the missed ACK, op 1, 7 and 9, the fatal and the
session-ending close codes, the retry bound, the queue cap, the payload cap,
malformed messages, `nextEventTimeout`, and `GET /gateway/bot` through the
`httpd` fake. Each typed event is decoded directly from a fixture. The
tests wait on the fake's reports, never on time; heartbeat ordering is
pinned by waiting for a heartbeat carrying a given sequence number.

The tests never reach Discord. `examples/send.j` prints the payload it would
send and posts it when `DISCORD_WEBHOOK_URL` is set; `examples/bot.j` serves
the interactions endpoint and registers its command when the bot variables
are set. Without them both do nothing, so CI runs them offline.

## Known limitations and open questions

- Rate limits are reported, not tracked: a busy bot sees the 429 before it
  waits.
- Embed images, thumbnails, URLs and timestamps, select menus and modals are
  not in the builder. They can be added when someone needs them.
- Threads and forum channels (`thread_id`, `thread_name`) are not supported.

## Dependencies on the interpreter

- The floor is `>=0.27.0`, for the UTF-8 codec of `encoding.decode` and
  `testing.assertThrowsArgs`. 0.26.0 deprecates the bundled module (M30.1)
  and its `http` refuses a URL without a valid scheme.
- `http` needs the `net` capability, so sending needs the default `jennifer`
  binary; building and rendering messages also work on `jennifer-tiny`.
- `crypto.verify("ed25519", ...)` for the interaction signature, `web` for
  `serveInteraction`, `regex` for the input checks.
- The gateway uses the bundled `websocket` module through `connect` and
  `receive` only (their signatures are the same from 0.27.0 to 0.30.0), and
  `channel.recvTimeout`, not `select` / `size`, which 0.27.0 lacks.
  A `DiscordError` re-raised through `task.wait` is rebuilt from its fields,
  since interpreters before `14fad43` lose a thrown struct's identity there.
- The tests use `httpd`, `net` and `task` for the loopback servers; they
  pass on 0.27.0, 0.28.0, 0.29.0 and 0.30.0.
