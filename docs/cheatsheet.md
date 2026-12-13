<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# discord cheatsheet

Every export of `@deckyard/discord`. Background is in
[the introduction](index.md).

```jennifer
import "@deckyard/discord/" as discord;
import "http.j" as http;
```

Both webhook sends POST JSON to the webhook URL and return the
`http.Response` unchecked: `204` on success, `404` for a deleted webhook. The
bot calls throw a `DiscordError` for any answer outside 2xx. Every error of
kind `"discord"` is a `DiscordError`; an input the deck refuses is one with
`status` 0, thrown before anything is sent. Transport failures throw from
`http` (`net.NetError`, `"timeout"`, `"closed"`, `"limit"`).

## Types

### `Message`

| Field | Meaning |
|---|---|
| `content as string` | message text; `""` to omit |
| `embeds as list of Embed` | the embeds, in order |
| `username as string` | display name override; `""` for none |
| `avatar as string` | avatar image URL override; `""` for none |
| `allowedMentions as string` | rendered `allowed_mentions` object; `""` for Discord™'s default |
| `components as list of list of Button` | rows of buttons (`buttonRow`) |

### `Button`

| Field | Meaning |
|---|---|
| `label as string` | text, 1-80 characters |
| `style as int` | 1 primary, 2 secondary, 3 success, 4 danger, 5 link |
| `customId as string` | reported back on a press, 1-100 characters; `""` for a link |
| `url as string` | the link of a style-5 button; `""` otherwise |

### `DiscordError`

| Field | Meaning |
|---|---|
| `kind as string` | always `"discord"` |
| `message as string` | `discord: ` and Discord's message, or what the deck refused |
| `status as int` | HTTP status, also of an answer that could not be read; 0 only when nothing was sent |
| `code as int` | Discord's JSON error code (50013 missing permissions, ...); 0 if none |
| `closeCode as int` | the WebSocket close code that ended a gateway connection (4004, ...); 0 for every other error |
| `retryAfterMs as int` | under a rate limit, the wait in milliseconds; 0 otherwise |
| `global as bool` | the rate limit is the global one |
| `bucket as string` | `X-RateLimit-Bucket` of the route, `""` if not sent |

### `Client`

| Field | Meaning |
|---|---|
| `token as string` | bot token (a secret) |
| `baseUrl as string` | API base, no trailing slash |

### `SentMessage`

| Field | Meaning |
|---|---|
| `id as string` | message id |
| `channelId as string` | channel id |
| `content as string` | text |

### `SlashCommand`

| Field | Meaning |
|---|---|
| `name as string` | 1-32 of a-z, 0-9, `-`, `_` |
| `description as string` | 1-100 characters |
| `options as list of CommandOption` | at most 25, required ones first |

### `CommandOption`

| Field | Meaning |
|---|---|
| `name as string` | 1-32 of a-z, 0-9, `-`, `_` |
| `description as string` | 1-100 characters |
| `kind as string` | `"string"`, `"integer"`, `"boolean"`, `"user"`, `"channel"`, `"role"`, `"mentionable"`, `"number"`, `"attachment"` |
| `required as bool` | must be filled in |

### `Interaction`

| Field | Meaning |
|---|---|
| `id as string` | interaction id |
| `applicationId as string` | application id |
| `kind as int` | `INTERACTION_*` |
| `token as string` | for `followUp` / `editReply`, valid 15 minutes |
| `guildId as string` | server, `""` in a DM |
| `channelId as string` | channel |
| `userId as string` | who triggered it |
| `userName as string` | their user name |
| `command as string` | a command's name |
| `subcommand as string` | subcommand (`"group sub"` for a group), `""` if none |
| `options as map of string to string` | option values as text |
| `customId as string` | a pressed button's custom id |
| `messageId as string` | the message the button is on |

### `InteractionResponse`

| Field | Meaning |
|---|---|
| `kind as int` | Discord's response type (1, 4, 5, 6, 7) |
| `data as string` | rendered `data` object, `""` for none |

### `Interactions`

| Field | Meaning |
|---|---|
| `publicKey as bytes` | the application's Ed25519 public key |
| `commands as map of string to func` | handlers by command name |
| `components as map of string to func` | handlers by custom id prefix |

### `HttpAnswer`

| Field | Meaning |
|---|---|
| `status as int` | 200, 401 (signature) or 400 (body) |
| `body as string` | the body to answer with |

### `Embed`

| Field | Meaning |
|---|---|
| `title as string` | embed title |
| `description as string` | embed body |
| `color as int` | left-bar colour, decimal RGB |
| `fields as list of string` | rendered field objects |
| `footer as string` | rendered footer object; `""` for none |
| `author as string` | rendered author object; `""` for none |

## Sending

| Function | Returns | Sends |
|---|---|---|
| `discord.send(webhookUrl, content)` | `http.Response` | `{"content": ...}` |
| `discord.sendMessage(webhookUrl, m)` | `http.Response` | `render(m)`; with buttons, adds `with_components=true` (custom-id buttons need an application-owned webhook) |

## Building

| Function | Returns | Does |
|---|---|---|
| `discord.message()` | `Message` | an empty message |
| `discord.content(m, content)` | `Message` | sets the text |
| `discord.username(m, name)` | `Message` | sets the display name override |
| `discord.avatar(m, url)` | `Message` | sets the avatar override |
| `discord.noMentions(m)` | `Message` | sets `allowed_mentions` so nobody is notified |
| `discord.embed(m, title, description, color)` | `Message` | appends an embed; throws `discord` for a colour outside 0 to 16777215 |
| `discord.embedField(m, name, value, inline)` | `Message` | adds a field to the latest embed; throws `discord` without one |
| `discord.embedFooter(m, text)` | `Message` | sets the latest embed's footer; throws `discord` without one |
| `discord.embedAuthor(m, name)` | `Message` | sets the latest embed's author; throws `discord` without one |
| `discord.render(m)` | `string` | the JSON payload |
| `discord.buttonRow(m, buttons)` | `Message` | adds a row of 1-5 buttons; at most 5 rows, no custom id twice |
| `discord.button(label, customId)` | `Button` | primary style |
| `discord.styledButton(label, customId, style)` | `Button` | `"primary"`, `"secondary"`, `"success"`, `"danger"` |
| `discord.linkButton(label, url)` | `Button` | opens an `https://` URL |

## Bot REST

| Function | Returns | Does |
|---|---|---|
| `discord.bot(token)` | `Client` | the public API, v10 |
| `discord.botWith(token, baseUrl)` | `Client` | another base: `https://`, or `http://` to loopback |
| `discord.createMessage(c, channelId, m)` | `SentMessage` | posts as the bot; no username or avatar override; content at most 2000 characters, at most 10 embeds (title 256, description 4096, 25 fields, 6000 characters of titles and descriptions) |
| `discord.editMessage(c, channelId, messageId, m)` | `SentMessage` | replaces content, embeds and buttons; omitted ones are cleared |
| `discord.slashCommand(name, description)` | `SlashCommand` | checked |
| `discord.withOption(cmd, name, description, kind, required)` | `SlashCommand` | adds an option |
| `discord.setGlobalCommands(c, applicationId, commands)` | `int` | replaces the global commands |
| `discord.setGuildCommands(c, applicationId, guildId, commands)` | `int` | replaces one server's commands |
| `discord.waitForRetry(e, maxWaitMs)` | `bool` | sleeps a 429's `retryAfterMs`, true; false when none or longer |

| Constant | Value |
|---|---|
| `DEFAULT_API` | `"https://discord.com/api/v10"` |

## Interactions

| Function | Returns | Does |
|---|---|---|
| `discord.interactions(publicKeyHex)` | `Interactions` | an endpoint for that application |
| `discord.onCommand(ix, name, handler)` | `Interactions` | `handler(i)` returns a reply or a deferral; also user and message commands by display name |
| `discord.onComponent(ix, prefix, handler)` | `Interactions` | for custom ids with that prefix; the longest wins |
| `discord.serveInteraction(ix, ctx)` | | in a `web` route: 413 over 1 MiB, 401 for a bad or stale signature, else the handler's answer |
| `discord.handleInteraction(ix, signatureHex, timestamp, body, nowSec)` | `HttpAnswer` | the same without `web` |
| `discord.verifyInteraction(publicKey, signatureHex, timestamp, body, nowSec)` | `bool` | Ed25519 over timestamp + body, timestamp within 5 minutes |
| `discord.parseInteraction(body)` | `Interaction` | no signature check |
| `discord.option(i, name)` | `string` | throws `discord` when not given |
| `discord.optionOr(i, name, fallback)` | `string` | |
| `discord.pong()` | `InteractionResponse` | answer to a PING |
| `discord.reply(text)` | `InteractionResponse` | a message, 1-2000 characters; mentions notify nobody |
| `discord.replyEphemeral(text)` | `InteractionResponse` | seen by the user only |
| `discord.replyMessage(m)` | `InteractionResponse` | embeds, buttons |
| `discord.deferReply(ephemeral)` | `InteractionResponse` | "thinking..."; answer with `editReply` |
| `discord.updateMessage(m)` | `InteractionResponse` | replaces the message a button is on (omitted parts cleared); for button presses only |
| `discord.deferUpdate()` | `InteractionResponse` | acknowledges a press |
| `discord.renderResponse(r)` | `string` | the JSON body |
| `discord.followUp(c, applicationId, interactionToken, m)` | `SentMessage` | a further message (interaction token, no bot token) |
| `discord.editReply(c, applicationId, interactionToken, m)` | `SentMessage` | replaces the first answer |

| Constant | Value |
|---|---|
| `INTERACTION_PING` | `1` |
| `INTERACTION_COMMAND` | `2` |
| `INTERACTION_COMPONENT` | `3` |
| `INTERACTION_AUTOCOMPLETE` | `4` |
| `INTERACTION_MODAL` | `5` |

## Gateway

The live connection for bots that read messages, reactions and members
([the gateway](gateway.md)). Needs the default `jennifer` binary.

| Function | Returns | Does |
|---|---|---|
| `discord.gateway(c, intents)` | `Gateway` | `GET /gateway/bot`, then connects and identifies on a task of its own |
| `discord.gatewayWith(c, o)` | `Gateway` | the same with `GatewayOptions` |
| `discord.gatewayOptions(intents)` | `GatewayOptions` | the defaults for these intents |
| `discord.nextEvent(g)` | `Event` | the next event; throws the gateway's failure once the queue is empty |
| `discord.nextEventTimeout(g, timeoutMs)` | `Event` | at most `timeoutMs` (0 polls); kind `"timeout"`, nothing taken |
| `discord.closeGateway(g)` | | close code 1000 (the session ends); a second call does nothing |

Queue full (`queueSize` events unread, one more arrives): the gateway closes
with 1000 and `nextEvent` throws kind `"limit"` after the queued events.
Close codes 4004 and 4010-4014 throw a `DiscordError` whose `closeCode` is the
close code; other drops resume (4007 and 4009 identify again), at most
`maxRetries` times in a row.

### `GatewayOptions`

| Field | Meaning |
|---|---|
| `intents as int` | the `INTENT_*` flags ORed together |
| `url as string` | `""` asks `GET /gateway/bot`; else `wss://` (`ws://` to loopback), no query |
| `queueSize as int` | events held for `nextEvent`, 1-100000; 0 = 1000 |
| `maxPayloadBytes as int` | largest gateway message, up to 64 MiB; 0 = 16 MiB |
| `maxRetries as int` | reconnects in a row without a session; 0 = 5 |
| `retryDelayMs as int` | base delay between reconnects, up to 60000; 0 = 1000 |

### `Gateway`

| Field | Meaning |
|---|---|
| `inbox as channel of list of string` | internal: requests and frames for the connection task |
| `events as channel of Event` | internal: events handed to `nextEvent` |
| `driver as task of null` | internal: the task holding the connection |

### `Event`

Read with `match`.

| Variant | Payload |
|---|---|
| `Ready` | `sessionId as string`, `user as User`, `guildIds as list of string`, `applicationId as string` |
| `Resumed` | none |
| `MessageCreate` | `message as GatewayMessage` |
| `MessageUpdate` | `message as GatewayMessage` (fields not sent are empty) |
| `MessageDelete` | `id as string`, `channelId as string`, `guildId as string` |
| `ReactionAdd` | `reaction as Reaction` |
| `ReactionRemove` | `reaction as Reaction` |
| `MemberAdd` | `member as Member` |
| `MemberUpdate` | `member as Member` |
| `MemberRemove` | `guildId as string`, `user as User` |
| `Dispatch` | `name as string`, `seq as int`, `data as string` (any other event, `d` as JSON text) |

### `GatewayMessage`

| Field | Meaning |
|---|---|
| `id as string` | message id |
| `channelId as string` | channel id |
| `guildId as string` | server, `""` in a DM |
| `author as User` | the sender |
| `content as string` | text; `""` without `INTENT_MESSAGE_CONTENT` (except DMs and mentions) |
| `timestamp as string` | ISO 8601 |
| `editedTimestamp as string` | ISO 8601, `""` if never edited |
| `kind as int` | message type (0 default, 19 reply) |
| `mentionIds as list of string` | mentioned user ids |
| `raw as string` | the whole `d` object as JSON text |

### `User`

| Field | Meaning |
|---|---|
| `id as string` | user id |
| `username as string` | user name |
| `globalName as string` | display name, `""` if not set |
| `bot as bool` | a bot account |

### `Reaction`

| Field | Meaning |
|---|---|
| `userId as string` | who reacted |
| `channelId as string` | channel of the message |
| `messageId as string` | the message |
| `guildId as string` | server, `""` in a DM |
| `messageAuthorId as string` | the message's author (adds only), `""` if not sent |
| `emojiId as string` | custom emoji id, `""` for Unicode |
| `emojiName as string` | the emoji or the custom emoji's name, `""` if deleted |
| `animated as bool` | animated custom emoji |
| `burst as bool` | a super reaction |

### `Member`

| Field | Meaning |
|---|---|
| `guildId as string` | server |
| `user as User` | the user |
| `nick as string` | nickname, `""` if none |
| `roles as list of string` | role ids |
| `joinedAt as string` | ISO 8601, `""` if not sent |
| `pending as bool` | membership screening not passed yet |

| Constant | Value |
|---|---|
| `INTENT_GUILDS` | `1` |
| `INTENT_GUILD_MEMBERS` | `2` |
| `INTENT_GUILD_MODERATION` | `4` |
| `INTENT_GUILD_EXPRESSIONS` | `8` |
| `INTENT_GUILD_INTEGRATIONS` | `16` |
| `INTENT_GUILD_WEBHOOKS` | `32` |
| `INTENT_GUILD_INVITES` | `64` |
| `INTENT_GUILD_VOICE_STATES` | `128` |
| `INTENT_GUILD_PRESENCES` | `256` |
| `INTENT_GUILD_MESSAGES` | `512` |
| `INTENT_GUILD_MESSAGE_REACTIONS` | `1024` |
| `INTENT_GUILD_MESSAGE_TYPING` | `2048` |
| `INTENT_DIRECT_MESSAGES` | `4096` |
| `INTENT_DIRECT_MESSAGE_REACTIONS` | `8192` |
| `INTENT_DIRECT_MESSAGE_TYPING` | `16384` |
| `INTENT_MESSAGE_CONTENT` | `32768` |
| `INTENT_GUILD_SCHEDULED_EVENTS` | `65536` |
| `INTENT_AUTO_MODERATION_CONFIGURATION` | `1048576` |
| `INTENT_AUTO_MODERATION_EXECUTION` | `2097152` |
| `INTENT_GUILD_MESSAGE_POLLS` | `16777216` |
| `INTENT_DIRECT_MESSAGE_POLLS` | `33554432` |

`INTENT_GUILD_MEMBERS`, `INTENT_GUILD_PRESENCES` and `INTENT_MESSAGE_CONTENT`
are privileged: enable them in the developer portal.
