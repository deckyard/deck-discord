<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# The gateway

A bot that answers slash commands needs only the
[interactions endpoint](index.md#a-bot-slash-commands-and-buttons). A bot
that reads messages, reactions or member changes needs Discord™'s
[gateway](https://discord.com/developers/docs/events/gateway): a live
WebSocket connection over which Discord pushes events. The deck keeps that
connection (identify, heartbeat, resume) on a task of its own and hands the
events out one at a time.

## Reading events

```jennifer
import "@deckyard/discord/" as discord;

def bot as discord.Client init discord.bot(os.getEnv("DISCORD_BOT_TOKEN"));
def g as discord.Gateway init discord.gateway(
    $bot,
    discord.INTENT_GUILD_MESSAGES | discord.INTENT_MESSAGE_CONTENT);
while (true) { # lint-disable: L105
    def ev as discord.Event init discord.nextEvent($g);
    match ($ev) {
        when Ready(r) {
            io.printf("logged in as %s\n", $r.user.username);
        }
        when MessageCreate(m) {
            if ($m.message.content == "!ping" and not $m.message.author.bot) {
                discord.createMessage(
                    $bot,
                    $m.message.channelId,
                    discord.content(discord.message(), "pong"));
            }
        }
        else {
        }
    }
}
```

`gateway` asks Discord for the URL (`GET /gateway/bot`), connects and
identifies; `nextEvent` blocks for the next event, `nextEventTimeout` waits
at most a given time (kind `"timeout"`, nothing taken). `closeGateway` sends
close code 1000, which ends the session and takes the bot offline. A
program that ends without it just drops the connection; the task holding it
does not keep the program alive.

## Events

`nextEvent` returns an `Event`, an enum read with `match`:

| Variant | Dispatch | Payload |
|---|---|---|
| `Ready` | `READY` | `sessionId`, `user` (the bot), `guildIds`, `applicationId` |
| `Resumed` | `RESUMED` | none; the events missed during a reconnect come before it |
| `MessageCreate` | `MESSAGE_CREATE` | `message as GatewayMessage` |
| `MessageUpdate` | `MESSAGE_UPDATE` | `message as GatewayMessage`; fields Discord leaves out are empty |
| `MessageDelete` | `MESSAGE_DELETE` | `id`, `channelId`, `guildId` |
| `ReactionAdd` | `MESSAGE_REACTION_ADD` | `reaction as Reaction` |
| `ReactionRemove` | `MESSAGE_REACTION_REMOVE` | `reaction as Reaction` |
| `MemberAdd` | `GUILD_MEMBER_ADD` | `member as Member` |
| `MemberUpdate` | `GUILD_MEMBER_UPDATE` | `member as Member` |
| `MemberRemove` | `GUILD_MEMBER_REMOVE` | `guildId`, `user as User` |
| `Dispatch` | any other | `name`, `seq`, `data` (the `d` object as JSON text) |

`GatewayMessage.raw` holds the whole `d` object as JSON text, for the fields
the struct does not carry (embeds, attachments, the reply reference):
`json.decode($m.message.raw)`.

## Intents

Discord sends only the event groups the bot asks for. OR the constants:

| Constant | Brings |
|---|---|
| `INTENT_GUILDS` | servers, channels, roles |
| `INTENT_GUILD_MEMBERS` | `GUILD_MEMBER_*` (privileged) |
| `INTENT_GUILD_MESSAGES` | messages in servers |
| `INTENT_GUILD_MESSAGE_REACTIONS` | reactions in servers |
| `INTENT_DIRECT_MESSAGES` | direct messages |
| `INTENT_DIRECT_MESSAGE_REACTIONS` | reactions in direct messages |
| `INTENT_MESSAGE_CONTENT` | no events: fills `content` (privileged) |
| `INTENT_GUILD_PRESENCES` | presence updates (privileged) |

The [cheatsheet](cheatsheet.md#gateway) lists all 21. A privileged intent
must be switched on in the developer portal first, or Discord closes the
connection with 4014 (a `DiscordError`). Without `INTENT_MESSAGE_CONTENT` a
message's `content` is empty, except in direct messages and messages that
mention the bot. An unknown bit is refused before connecting.

## Options

`gatewayWith(bot, o)` takes a `GatewayOptions`; start from
`gatewayOptions(intents)` and change what you need. 0 is the default:

| Field | Default | |
|---|---|---|
| `intents` | | the `INTENT_*` flags |
| `url` | `""` | `""` asks `GET /gateway/bot`; else `wss://` (`ws://` only to loopback), without a query |
| `queueSize` | 1000 | events held for `nextEvent`, at most 100000 |
| `maxPayloadBytes` | 16 MiB | the largest gateway message, at most 64 MiB |
| `maxRetries` | 5 | reconnects in a row without a new or resumed session |
| `retryDelayMs` | 1000 | the base delay between reconnects, at most 60000 |

## Connection handling

| Discord sends | The deck |
|---|---|
| Hello (op 10) | sends Identify, or Resume with the session id and last sequence number; first heartbeat after a random part of the interval |
| Heartbeat ACK (op 11) | marks the heartbeat answered |
| no ACK by the next heartbeat | drops the connection (close 4000) and resumes |
| Heartbeat (op 1) | sends a heartbeat at once |
| Reconnect (op 7) | drops the connection and resumes at READY's `resume_gateway_url` |
| Invalid Session (op 9), `true` | drops the connection and resumes |
| Invalid Session (op 9), `false` | waits 1 to 5 `retryDelayMs`, connects to the first URL and identifies |
| close 4007, 4009 | identifies again |
| close 4004, 4010-4014 | fails: `DiscordError` with the close code in `closeCode` |
| any other close, a dropped or stalled connection | resumes when there is a session, else identifies |

A drop the deck makes to resume uses close code 4000, which keeps the
session; Discord ends it on 1000 and 1001. The first resume is immediate,
later attempts wait `retryDelayMs`, doubling up to a minute. A new or resumed
session resets the count; `maxRetries` attempts in a row without one end the
gateway with the last failure.

## The queue

Events wait in a queue of `queueSize` until `nextEvent` takes them. When
one more arrives on a full queue, the gateway closes the connection (code
1000) and stops: `nextEvent` returns the queued events, then throws kind
`"limit"`. Nothing is dropped silently, and the connection task never
blocks on a slow reader, which would stop its heartbeat.

## Errors

| Kind | When |
|---|---|
| `"discord"` (`DiscordError`) | a close code Discord says not to reconnect after (`closeCode` = the close code, `status` and `code` 0); a malformed message, a binary message or an unknown opcode (`closeCode` 0); reconnects run out after close codes; an input refused before connecting; `GET /gateway/bot` failing or reporting no session starts left (`retryAfterMs` until the reset) |
| `"limit"` | a full queue, a message over `maxPayloadBytes`, a JSON nesting cap |
| `"net"`, `"timeout"`, `"closed"`, `"websocket"` | the last failed reconnect, as the transport reported it (`"timeout"` also for no Hello within 30 s or an unanswered heartbeat) |
| `"closed"` | `nextEvent` after `closeGateway` |

A malformed message ends the gateway rather than being skipped: a client
that cannot read what Discord sends cannot keep its sequence number right.

## Limits and scope

- One shard. A bot in more than 2,500 servers needs sharding, which this
  deck does not do (Discord closes with 4011).
- No sending over the gateway besides heartbeats, Identify and Resume
  (presence updates, voice, member requests).
- JSON encoding without compression.
- Each sent payload is checked against Discord's 4096-byte limit.

## Runtime

Uses the bundled `websocket` module over `net`, so it needs the default
`jennifer` binary, like the rest of the deck. The connection, a reader per
connection and the heartbeat run on spawned tasks.
