<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Slash commands and buttons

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
