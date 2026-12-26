<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# @deckyard/discord

Talks to [Discord™](https://discord.com) with Jennifer's `http` module: posts
to a channel through a
[webhook](https://discord.com/developers/docs/resources/webhook), answers
slash commands and buttons as a bot through an
[interactions endpoint](https://discord.com/developers/docs/interactions/overview),
sends and edits messages with a bot token, and reads messages, reactions and
member changes over [the gateway](gateway.md). The full API is on the
[cheatsheet](cheatsheet.md).

## Conventions

Snippets assume these imports:

```jennifer
import "@deckyard/discord/" as discord;
import "http.j" as http;
```

The trailing slash resolves to the entry module.

## Guides

| Page | What it covers |
|---|---|
| [Sending](sending.md) | webhook messages, embeds, buttons and mentions |
| [Slash commands and buttons](bot.md) | the interactions endpoint, and commands and messages with a bot token |
| [The gateway](gateway.md) | messages, reactions and member changes as typed events over a live connection |
| [Errors](errors.md) | `DiscordError`, rate limits and the error kinds |

## Runtime

Needs `net`, so it runs on the default `jennifer` binary. The stock
`jennifer-tiny` has no network driver and every send throws; building and
rendering messages works on both.

## Trademarks

Discord™ is a trademark of Discord Inc. Other product and company names may
be trademarks of their respective owners. They are used only to identify the
products this deck works with. This deck is an independent project, not
affiliated with, sponsored or endorsed by Discord Inc.
