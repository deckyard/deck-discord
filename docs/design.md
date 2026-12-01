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

Out of scope:

- **The gateway.** A bot that reads messages, rather than answering
  commands, needs the live websocket connection (identify, heartbeat,
  resume). It is a separate step, listed in Deckyard's ideas.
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

## Errors

`DiscordError` (kind `"discord"`) is the one struct for every error of that
kind:

- an input the deck refuses, thrown before anything is sent, has `status` 0,
  and only that: a caller may retry it without risking a duplicate;
- a 2xx answer that cannot be read keeps its status;
- an answer outside 2xx from a bot call carries the HTTP `status`,
  Discord's JSON `code` and `message`, and for a 429 `retryAfterMs` (from
  `retry_after`, else `Retry-After`), `global` and the route's `bucket`.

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
- The tests use `httpd` and `task` for the loopback server; they pass on
  0.27.0 and 0.28.0.
