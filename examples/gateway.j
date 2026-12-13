#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.27.0

/**
 * A bot on the gateway: DISCORD_BOT_TOKEN=... jennifer run examples/gateway.j
 *
 * Prints the messages and reactions it sees and answers "!ping" with "pong"
 * in the same channel. Needs the Message Content intent switched on in the
 * developer portal (Bot, Privileged Gateway Intents). Without the variable it
 * prints a hint and connects to nothing.
 */

use io;
use os;

import "../src/discord.j" as discord;

def token as string init os.getEnv("DISCORD_BOT_TOKEN");

# handle prints one event and answers a ping.
func handle(bot as discord.Client, ev as discord.Event) {
    match ($ev) {
        when Ready(r) {
            io.printf("ready as %s in %d servers\n", $r.user.username, len($r.guildIds));
        }
        when Resumed { io.printf("resumed\n"); }
        when MessageCreate(m) {
            def msg as discord.GatewayMessage init $m.message;
            io.printf("#%s %s: %s\n", $msg.channelId, $msg.author.username, $msg.content);
            if ($msg.content == "!ping" and not $msg.author.bot) {
                discord.createMessage(
                    $bot,
                    $msg.channelId,
                    discord.content(discord.message(), "pong"));
            }
        }
        when ReactionAdd(r) {
            io.printf("reaction %s on %s\n", $r.reaction.emojiName, $r.reaction.messageId);
        }
        else {
        }
    }
}

if (len($token) == 0) {
    io.printf("set DISCORD_BOT_TOKEN to connect\n");
} else {
    def bot as discord.Client init discord.bot($token);
    def g as discord.Gateway init discord.gateway(
        $bot,
        discord.INTENT_GUILDS |
            discord.INTENT_GUILD_MESSAGES |
            discord.INTENT_GUILD_MESSAGE_REACTIONS | discord.INTENT_MESSAGE_CONTENT);
    while (true) { # lint-disable: L105
        handle($bot, discord.nextEvent($g));
    }
}
