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

## Sending

```jennifer
def url as string init os.getEnv("DISCORD_WEBHOOK_URL");
def r as http.Response init discord.send($url, "deploy finished");
if ($r.status != 204) {
    io.printf("discord: %d %s\n", $r.status, $r.body);
}
```

`send` POSTs `{"content": ...}` as JSON to the webhook URL. The content is
Discord markdown. The webhook URL carries its own token, so treat it as a
secret: read it from the environment or a config file. A URL that does not
start with `https://` throws an error of kind `discord` before anything is
sent, so a missing or mistyped scheme cannot send the token in the clear;
`http://` is allowed only to `127.0.0.1`, `localhost` and `[::1]`, for a local
test server.

## Rich messages

The builder starts from `message()`; every step returns a new `Message`:

```jennifer
def m as discord.Message init discord.content(discord.message(), "Deploy finished");
$m = discord.embed($m, "Deploy", "build 1234 is live", 3066993);
$m = discord.embedField($m, "Duration", "4m 12s", true);
$m = discord.embedFooter($m, "ci");
$m = discord.username($m, "releaser");
def r as http.Response init discord.sendMessage($url, $m);
```

| Step | Sets |
|---|---|
| `content` | the message text |
| `username`, `avatar` | the name and avatar image shown instead of the webhook's own |
| `embed` | appends a card: title, description, left-bar colour as a decimal RGB int (`3066993` is green) |
| `embedField`, `embedFooter`, `embedAuthor` | a field, the footer or the author of the **latest** embed |
| `noMentions` | turns mention parsing off, so the message notifies nobody |

The embed steps throw an error of kind `discord` when the message has no
embed yet, and `embed` throws one for a colour outside 0 to 16777215
(`0xFFFFFF`). `render` returns the JSON payload without sending it, which is
handy for logging and tests. Empty parts are left out of the payload; a
message needs content or at least one embed for Discord to accept it.

## Mentions

Discord acts on `@everyone`, `@here`, `<@id>` and `<@&role>` in the content,
wherever the text came from. When it carries text from elsewhere (a commit
message, a user name), send it with `noMentions`, which adds
`"allowed_mentions": {"parse": []}` so the text shows but notifies nobody:

```jennifer
def m as discord.Message init discord.content(discord.message(), "deployed: " + $commitMessage);
def r as http.Response init discord.sendMessage($url, discord.noMentions($m));
```

`send` has no such option; use `sendMessage` for untrusted text.

## A bot: slash commands and buttons

A bot that answers commands needs no permanent connection. Discord posts each
slash command and button press to an HTTPS endpoint of yours, the
*interactions endpoint URL* on the developer portal, signed with the
application's key. `serveInteraction` checks the signature, answers
Discord's PING, and calls your handler:

```jennifer
func roll(i as discord.Interaction) {
    def dice as string init discord.optionOr($i, "dice", "1d6");
    if (not regex.matches('^[1-9][0-9]?d[1-9][0-9]{0,3}$', $dice)) {
        return discord.replyEphemeral("Write it like /roll 2d6.");
    }
    def m as discord.Message init discord.content(discord.message(), "rolling " + $dice);
    $m = discord.buttonRow($m, [discord.button("Again", "again:" + $dice)]);
    return discord.replyMessage(discord.noMentions($m));
}

func again(i as discord.Interaction) {
    return discord.updateMessage(discord.content(discord.message(), "rolled again: " + $i.customId[6..]));
}

def endpoint as discord.Interactions init discord.interactions(os.getEnv("DISCORD_PUBLIC_KEY"));
$endpoint = discord.onCommand($endpoint, "roll", roll);
$endpoint = discord.onComponent($endpoint, "again:", again);

func interactionRoute(ctx as web.Context) {
    discord.serveInteraction($endpoint, $ctx);
}
```

- **The signature comes first.** A request whose `X-Signature-Ed25519` does
  not verify against the public key over `X-Signature-Timestamp` + body, or
  whose timestamp is more than 5 minutes off, gets 401 before its body is
  parsed. Discord tests the endpoint with such requests when you save the URL.
- **Handlers return the answer**: `reply` and `replyEphemeral` (text,
  mentions off), `replyMessage` (embeds, buttons), `updateMessage` (replace
  the message a button is on; parts it leaves out are cleared),
  `deferReply` / `deferUpdate` (answer later). A response Discord would
  refuse (text over 2000 characters, an update answering a command) throws:
  Discord itself would only show the user "This interaction failed".
- **Check what goes into a custom id.** It is 1-100 characters; build it
  from validated input, as `roll` does, or the button throws.
- **3 seconds.** Discord drops an interaction not answered in time. For slow
  work, return `deferReply(false)` and send the result with `editReply` (or
  more messages with `followUp`), using the interaction's own token for up to
  15 minutes.
- **Dispatch**: commands by name (slash commands, and user or message
  commands by their display name), buttons by the longest matching custom
  id prefix; anything without a handler gets an ephemeral "no handler" note,
  an autocomplete an empty choice list.
  `handleInteraction` is the same without `web`, for tests or another server.

## Commands and messages with a bot token

The bot token (developer portal, Bot) authorizes REST calls as the bot.
Register the commands once, at deploy time:

```jennifer
def bot as discord.Client init discord.bot(os.getEnv("DISCORD_BOT_TOKEN"));
def roll as discord.SlashCommand init discord.withOption(
    discord.slashCommand("roll", "Roll dice"),
    "dice",
    "Like 2d6",
    "string",
    false);
discord.setGlobalCommands($bot, $appId, [$roll]);
```

`setGuildCommands` registers them in one server, where they appear at once;
global ones can take a while. Both replace the whole list. `createMessage`
and `editMessage` post and edit as the bot in a channel it may write to; an
edit clears the content, embeds or buttons the new message leaves out.
Names, descriptions, option order and ids are checked before anything is
sent.

## Reading messages: the gateway

A bot that reacts to messages, reactions or members, rather than to
commands, connects to the gateway and reads typed events:

```jennifer
def g as discord.Gateway init discord.gateway($bot, discord.INTENT_GUILD_MESSAGES);
def ev as discord.Event init discord.nextEvent($g);
```

Heartbeat, resume after a drop and the bounded event queue are described in
[the gateway](gateway.md).

## Errors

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

## Runtime

Needs `net`, so it runs on the default `jennifer` binary. The stock
`jennifer-tiny` has no network driver and every send throws; building and
rendering messages works on both.

## Moving from `@jennifer/discord`

Up to 0.1.0 this deck was `@jennifer/discord`. Change the `[decks]` entry to
`"@deckyard/discord" = "^0.4.0"` and the imports:

```jennifer
import "@deckyard/discord/" as discord;
```

## Moving from the standard library module

Jennifer has shipped `discord` as a standard library module
(`modules/discord.j`) since 0.18.0; `username`, `avatar`, `embedField`,
`embedFooter` and `embedAuthor` came in 0.23.0. The module is deprecated from
Jennifer 0.26.0 and removed in 0.28.0. This deck replaces it with the same
types and functions; only the import changes:

```jennifer
import "discord.j" as discord;             # before
import "@deckyard/discord/" as discord;    # after: jvc add @deckyard/discord
```

Three things differ from the module: the deck adds `noMentions` and the
`Message.allowedMentions` field behind it (so a `Message{...}` literal needs
the extra field), `embed` refuses an out-of-range colour, and a webhook URL
that is not `https://`, which the module would have sent, throws. Since 0.3.0
`Message` also has `components` (buttons), its errors are `DiscordError`s,
and the bot functions above are new. Since 0.4.0 `DiscordError` has `closeCode` (a
`DiscordError{...}` literal needs the extra field), and the gateway is new.

## Trademarks

Discord™ is a trademark of Discord Inc. Other product and company names may
be trademarks of their respective owners. They are used only to identify the
products this deck works with. This deck is an independent project, not
affiliated with, sponsored or endorsed by Discord Inc.
