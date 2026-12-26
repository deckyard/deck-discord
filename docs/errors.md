<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Errors

The webhook sends (`send`, `sendMessage`) return the `http.Response` and do
not inspect it: Discord answers `204` on success, a deleted webhook is a
`404` response. The bot calls throw a `DiscordError` (kind `"discord"`) for
every answer outside 2xx, with the HTTP `status`, Discord's JSON error `code`
(`50013` missing permissions, `10003` unknown channel, ...), and under a rate
limit (`429`) `retryAfterMs`, `global` and the route's `bucket`; an answer
that arrived but cannot be read keeps its status too. An input the deck
refuses is a `DiscordError` with `status` 0, which always means nothing was
sent. A transport failure (no network, refused connection, TLS, a broken
answer) throws from `http` with its own kind. Gateway failures surface from `nextEvent`
([the gateway](gateway.md#errors)).

Discord limits each route bucket and the bot as a whole. `waitForRetry`
sleeps the time a 429 asks for and returns true, so a call can be retried:

```jennifer
while (true) {
    try {
        discord.createMessage($bot, $channel, $m);
        break;
    } catch (e) {
        if ($e.kind != "discord" or not discord.waitForRetry($e, 10000)) {
            throw $e;
        }
    }
}
```
