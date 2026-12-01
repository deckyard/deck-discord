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
