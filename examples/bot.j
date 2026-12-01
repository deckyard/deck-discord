#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.27.0

/**
 * A dice bot on Discord's interactions endpoint:
 *   DISCORD_BOT_TOKEN=... DISCORD_APP_ID=... DISCORD_PUBLIC_KEY=... jennifer run examples/bot.j
 *
 * Registers /roll globally, then serves POST /interactions on port 8080: /roll
 * answers with the dice and an "Again" button, which edits its own message.
 * Put the server behind HTTPS and enter https://<host>/interactions as the
 * application's Interactions Endpoint URL. Without the variables it prints a
 * hint and does nothing.
 */

use convert;
use io;
use math;
use os;
use regex;
use strings;

import "web.j" as web;
import "../src/discord.j" as discord;

def token as string init os.getEnv("DISCORD_BOT_TOKEN");
def appId as string init os.getEnv("DISCORD_APP_ID");
def publicKey as string init os.getEnv("DISCORD_PUBLIC_KEY");

# A spec like 2d6 in its short form ("02d6" becomes "2d6"), or "" when it
# is not one: 1-20 dice of 2-1000 sides. The short form is what goes into a
# button's custom id, so user input never decides its length.
func canonicalSpec(spec as string) {
    if (not regex.matches('^[0-9]{1,4}d[0-9]{1,4}$', $spec)) {
        return "";
    }
    def parts as list of string init strings.split($spec, "d");
    def n as int init convert.toInt($parts[0]);
    def sides as int init convert.toInt($parts[1]);
    if ($n < 1 or $n > 20 or $sides < 2 or $sides > 1000) {
        return "";
    }
    return "{$n}d{$sides}";
}

# The roll of a canonical spec, as text.
func rollText(spec as string) {
    def parts as list of string init strings.split($spec, "d");
    def n as int init convert.toInt($parts[0]);
    def sides as int init convert.toInt($parts[1]);
    def sum as int init 0;
    for (def i in 0..$n) {
        $sum = $sum + math.randInt(1, $sides);
    }
    return $spec + ": " + convert.toString($sum);
}

func rolled(input as string) {
    def spec as string init canonicalSpec($input);
    if ($spec == "") {
        return discord.replyEphemeral("Write it like /roll 2d6 (1-20 dice, 2-1000 sides).");
    }
    def m as discord.Message init discord.content(discord.message(), rollText($spec));
    $m = discord.buttonRow($m, [discord.button("Again", "again:" + $spec)]);
    return discord.replyMessage($m);
}

func roll(i as discord.Interaction) {
    return rolled(discord.optionOr($i, "dice", "1d6"));
}

func again(i as discord.Interaction) {
    def spec as string init canonicalSpec($i.customId[6..]);
    if ($spec == "") {
        return discord.deferUpdate();
    }
    def m as discord.Message init discord.content(discord.message(), rollText($spec));
    $m = discord.buttonRow($m, [discord.button("Again", $i.customId)]);
    return discord.updateMessage($m);
}

if ($token == "" or $appId == "" or $publicKey == "") {
    io.printf("set DISCORD_BOT_TOKEN, DISCORD_APP_ID and DISCORD_PUBLIC_KEY to run the bot\n");
    exit 0;
}

def bot as discord.Client init discord.bot($token);
discord.setGlobalCommands(
    $bot,
    $appId,
    [
        discord.withOption(
            discord.slashCommand("roll", "Roll dice"),
            "dice",
            "Like 2d6",
            "string",
            false)
    ]);

def endpoint as discord.Interactions init discord.interactions($publicKey);
$endpoint = discord.onCommand($endpoint, "roll", roll);
$endpoint = discord.onComponent($endpoint, "again:", again);

func interactionRoute(ctx as web.Context) {
    discord.serveInteraction($endpoint, $ctx);
}

def app as web.App init web.new();
$app = web.post($app, "/interactions", interactionRoute);
io.printf("serving /interactions on :8080\n");
web.run($app, ":8080");
