# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.27.0

/**
 * Discord for Jennifer programs, on top of the `http` module: post to a
 * channel webhook, answer slash commands and buttons as a bot, and send and
 * edit messages with a bot token.
 *
 * - **Webhooks:** `send(webhookUrl, content)` posts a plain message; the
 *   `message` builder assembles a richer payload from embeds (`embed`, plus
 *   `embedField` / `embedFooter` / `embedAuthor`), buttons (`buttonRow`) and
 *   webhook identity overrides (`username` / `avatar`), and `sendMessage`
 *   posts it. The webhook URL is a secret: read it from the environment.
 * - **Interactions:** `interactions(publicKey)` plus `onCommand` /
 *   `onComponent` handlers, served from a `web` route by `serveInteraction`,
 *   which verifies Discord's Ed25519 signature before anything is parsed.
 *   Handlers return `reply`, `deferReply`, `updateMessage`, ...; `followUp`
 *   and `editReply` answer later.
 * - **REST with a bot token:** `bot(token)`, `createMessage`, `editMessage`,
 *   `setGlobalCommands` / `setGuildCommands`. Discord's errors throw one
 *   `DiscordError` (status, Discord's code, `retryAfterMs` under a rate
 *   limit); `waitForRetry` waits a 429 out.
 *
 * Needs the default `jennifer` binary, since `http` uses `net`. Every error
 * of kind `"discord"` is a `DiscordError`; a URL other than `https://` (or
 * `http://` to a loopback host) is one, thrown before anything is sent.
 *
 * Replaces the `discord` module of the Jennifer standard library (since 0.18.0,
 * deprecated from 0.26.0, removed in 0.28.0) with the same surface.
 *
 * @module discord
 * @example
 *   discord.send("https://discord.com/api/webhooks/1/xxx", "deploy finished");
 *   def m as discord.Message init discord.embed(
 *       discord.content(discord.message(), "heads up"), "Deploy", "build 1234 is live", 3066993);
 *   discord.sendMessage("https://discord.com/api/webhooks/1/xxx", $m);
 */
use json;
use strings;
use convert;
use binary;
use crypto;
use encoding;
use lists;
use maps;
use math;
use net;
use regex;
use time;
import "http.j" as http;
import "web.j" as web;

/**
 * One embed under construction: the title / description / colour card plus the
 * optional field list, footer, and author. The `fields` entries and the
 * `footer` / `author` strings are pre-rendered JSON fragments ("" to omit).
 * @field title {string} the embed title
 * @field description {string} the embed body (Discord markdown)
 * @field color {int} the left-bar colour as a decimal RGB integer
 * @field fields {list of string} pre-rendered field JSON fragments
 * @field footer {string} "" or a pre-rendered footer JSON object
 * @field author {string} "" or a pre-rendered author JSON object
 */
export def struct Embed {
    title as string,
    description as string,
    color as int,
    fields as list of string,
    footer as string,
    author as string
};

/**
 * A rich message under construction: a top-level `content` string, a list of
 * embeds, optional webhook-identity overrides (`username` / `avatar`, each ""
 * to omit), and an optional pre-rendered `allowed_mentions` object.
 * @field content {string} the message content ("" to omit; embeds must then be present)
 * @field embeds {list of Embed} the message embeds
 * @field username {string} "" or a per-message username override
 * @field avatar {string} "" or a per-message avatar image URL override
 * @field allowedMentions {string} "" for the default, or a rendered allowed_mentions object
 * @field components {list of list of Button} rows of buttons (`buttonRow`)
 */
export def struct Message {
    content as string,
    embeds as list of Embed,
    username as string,
    avatar as string,
    allowedMentions as string,
    components as list of list of Button
};

/**
 * One message button. Build it with `button`, `styledButton` or `linkButton`.
 * @field label {string} the text on the button (1-80 characters)
 * @field style {int} 1 primary, 2 secondary, 3 success, 4 danger, 5 link
 * @field customId {string} what the press reports back (`Interaction.customId`); "" for a link
 * @field url {string} the link a style-5 button opens; "" otherwise
 */
export def struct Button {
    label as string,
    style as int,
    customId as string,
    url as string
};

/**
 * Every error of kind `"discord"`: a refused input (nothing sent; the
 * numeric fields are 0) or an API error answered by Discord.
 * @field kind {string} always "discord"
 * @field message {string} "discord: " and what went wrong (Discord's own message for an API error)
 * @field status {int} the HTTP status of Discord's answer; 0 for a local check
 * @field code {int} Discord's JSON error code (10003 unknown channel, 50013 missing permissions,
 *        ...); 0 if none
 * @field retryAfterMs {int} under a rate limit (429), how long to wait, in milliseconds; 0
 *        otherwise
 * @field global {bool} whether that rate limit is the global one rather than a route's
 * @field bucket {string} the rate limit bucket of the route (`X-RateLimit-Bucket`), "" if not sent
 */
export def struct DiscordError {
    kind as string,
    message as string,
    status as int,
    code as int,
    retryAfterMs as int,
    global as bool,
    bucket as string
};

# fail throws a DiscordError for a local check: nothing was sent.
func fail(msg as string) {
    throw DiscordError{
        kind: "discord",
        message: "discord: " + $msg,
        status: 0,
        code: 0,
        retryAfterMs: 0,
        global: false,
        bucket: ""
    };
}

# isLoopback reports whether an http:// URL (scheme already stripped) names a
# loopback host, so a local test server can stand in for Discord.
func isLoopback(rest as string) {
    def authority as string init $rest;
    for (def stop in ["/", "?", "#"]) {
        def i as int init strings.indexOf($authority, $stop);
        if ($i >= 0) {
            $authority = $authority[..$i];
        }
    }
    def at as int init strings.lastIndexOf($authority, "@");
    if ($at >= 0) {
        $authority = $authority[$at + 1..];
    }
    def host as string init $authority;
    if (strings.startsWith($host, "[")) {
        def rb as int init strings.indexOf($host, "]");
        if ($rb >= 0) {
            $host = $host[..$rb + 1];
        }
    } else {
        def colon as int init strings.indexOf($host, ":");
        if ($colon >= 0) {
            $host = $host[..$colon];
        }
    }
    $host = strings.lower($host);
    return $host == "127.0.0.1" or $host == "localhost" or $host == "[::1]";
}

# checkWebhook throws unless the URL is https://, or http:// to a loopback host.
# `http` sends a plain http:// URL to any host in the clear (before Jennifer
# 0.26.0, a missing or mistyped scheme too), and the URL is the secret. The
# message leaves the URL out.
func checkWebhook(webhookUrl as string) {
    def lower as string init strings.lower($webhookUrl);
    if (strings.startsWith($lower, "https://")) {
        return;
    }
    if (strings.startsWith($lower, "http://") and isLoopback($webhookUrl[7..])) {
        return;
    }
    fail("the webhook URL must start with https://");
}

# post sends a JSON payload to a Discord webhook URL.
func post(webhookUrl as string, payload as string) {
    checkWebhook($webhookUrl);
    def headers as map of string to string init {};
    return http.post($webhookUrl, "application/json", $payload, $headers);
}

/**
 * Post a plain-text message to a Discord Webhook.
 * @param webhookUrl {string} the channel Webhook URL
 * @param content {string} the message content (Discord markdown)
 * @return {http.Response} Discord answers 204 No Content on success
 */
export func send(webhookUrl as string, content as string) {
    def payload as map of string to string init {"content": $content};
    return post($webhookUrl, json.encode($payload));
}

# --- rich-message builder (exported) ----------------------------------------

/**
 * Start an empty rich message (no content, no embeds, default identity).
 * @return {Message} a fresh message
 */
export func message() {
    def m as Message;
    return $m;
}

/**
 * Set the top-level message content. Returns a fresh message.
 * @param m {Message} the message
 * @param content {string} the content text
 * @return {Message} a message with the content set
 */
export func content(m as Message, content as string) {
    def out as Message init $m;
    $out.content = $content;
    return $out;
}

/**
 * Set a per-message username override (the name Discord shows instead of the
 * webhook's configured name). Returns a fresh message.
 * @param m {Message} the message
 * @param name {string} the display name to show
 * @return {Message} a message with the username override set
 */
export func username(m as Message, name as string) {
    def out as Message init $m;
    $out.username = $name;
    return $out;
}

/**
 * Set a per-message avatar override (the image Discord shows instead of the
 * webhook's configured avatar). Returns a fresh message.
 * @param m {Message} the message
 * @param url {string} the avatar image URL
 * @return {Message} a message with the avatar override set
 */
export func avatar(m as Message, url as string) {
    def out as Message init $m;
    $out.avatar = $url;
    return $out;
}

/**
 * Turn off mention parsing for this message: `@everyone`, `@here`, `<@id>`
 * and `<@&role>` in the content then show as text and notify nobody. Use it
 * whenever the content or embeds carry text from elsewhere. Returns a fresh
 * message.
 * @param m {Message} the message
 * @return {Message} a message that pings nobody
 */
export func noMentions(m as Message) {
    def out as Message init $m;
    $out.allowedMentions = '{"parse":[]}';
    return $out;
}

/**
 * Add an embed (a titled, coloured card). `color` is a decimal RGB integer
 * (e.g. 3066993 for green). At least one of `title` / `description` should be
 * non-empty. Throws `Error{kind: "discord"}` for a colour outside 0 to
 * 16777215 (0xFFFFFF), which Discord would refuse. Returns a fresh message.
 * @param m {Message} the message
 * @param title {string} the embed title
 * @param description {string} the embed body (Discord markdown)
 * @param color {int} the left-bar colour as a decimal RGB integer
 * @return {Message} a message with the embed appended
 */
export func embed(m as Message, title as string, description as string, color as int) {
    if ($color < 0 or $color > 16777215) {
        fail("embed colour {$color} is outside 0 to 16777215");
    }
    def out as Message init $m;
    def fields as list of string init [];
    def e as Embed init Embed{
        title: $title,
        description: $description,
        color: $color,
        fields: $fields,
        footer: "",
        author: ""
    };
    $out.embeds[] = $e;
    return $out;
}

# lastEmbedIndex returns the index of the most recent embed, or throws if there
# is none to modify.
func lastEmbedIndex(m as Message) {
    if (len($m.embeds) == 0) {
        fail("no embed to modify; add one with embed(...) first");
    }
    return len($m.embeds) - 1;
}

/**
 * Add a field (a name / value pair, optionally inline) to the most recent
 * embed. Throws if the message has no embed yet. Returns a fresh message.
 * @param m {Message} the message
 * @param name {string} the field name (bold heading)
 * @param value {string} the field value (Discord markdown)
 * @param inline {bool} true to let Discord pack this field beside others
 * @return {Message} a message whose latest embed gained the field
 */
export func embedField(m as Message, name as string, value as string, inline as bool) {
    def out as Message init $m;
    def idx as int init lastEmbedIndex($out);
    def e as Embed init $out.embeds[$idx];
    def f as string init '{"name":' + json.encode($name) +
        ",\"value\":" + json.encode($value) +
        ",\"inline\":{$inline}\}";
    $e.fields[] = $f;
    $out.embeds[$idx] = $e;
    return $out;
}

/**
 * Set the footer text on the most recent embed. Throws if the message has no
 * embed yet. Returns a fresh message.
 * @param m {Message} the message
 * @param text {string} the footer text
 * @return {Message} a message whose latest embed gained the footer
 */
export func embedFooter(m as Message, text as string) {
    def out as Message init $m;
    def idx as int init lastEmbedIndex($out);
    def e as Embed init $out.embeds[$idx];
    $e.footer = '{"text":' + json.encode($text) + '}';
    $out.embeds[$idx] = $e;
    return $out;
}

/**
 * Set the author name on the most recent embed. Throws if the message has no
 * embed yet. Returns a fresh message.
 * @param m {Message} the message
 * @param name {string} the author name
 * @return {Message} a message whose latest embed gained the author
 */
export func embedAuthor(m as Message, name as string) {
    def out as Message init $m;
    def idx as int init lastEmbedIndex($out);
    def e as Embed init $out.embeds[$idx];
    $e.author = '{"name":' + json.encode($name) + '}';
    $out.embeds[$idx] = $e;
    return $out;
}

# renderEmbed renders one embed to its JSON object string.
func renderEmbed(e as Embed) {
    def parts as list of string init [];
    $parts[] = "\"title\":" + json.encode($e.title);
    $parts[] = "\"description\":" + json.encode($e.description);
    $parts[] = "\"color\":{$e.color}";
    if (len($e.fields) > 0) {
        $parts[] = "\"fields\":[" + strings.join($e.fields, ",") + "]";
    }
    if (len($e.footer) > 0) {
        $parts[] = "\"footer\":" + $e.footer;
    }
    if (len($e.author) > 0) {
        $parts[] = "\"author\":" + $e.author;
    }
    return '{' + strings.join($parts, ",") + '}';
}

/**
 * Render a message to its JSON payload string.
 * @param m {Message} the message
 * @return {string} the JSON payload Discord expects
 */
export func render(m as Message) {
    def parts as list of string init [];
    if (len($m.username) > 0) {
        $parts[] = "\"username\":" + json.encode($m.username);
    }
    if (len($m.avatar) > 0) {
        $parts[] = "\"avatar_url\":" + json.encode($m.avatar);
    }
    return renderParts($m, $parts);
}

# renderBot renders a message a bot sends (a channel message, an interaction
# reply): the webhook identity overrides belong to webhooks only.
func renderBot(m as Message) {
    ensureBotMessage($m);
    def none as list of string init [];
    return renderParts($m, $none);
}

# renderEdit renders a message that replaces another (an edit, an update of
# the message a button is on): Discord keeps every part that is not sent, so
# an empty content, embed list or button list is sent empty to clear it.
func renderEdit(m as Message) {
    ensureBotMessage($m);
    def body as string init renderParts($m, []);
    def extra as list of string init [];
    if ($m.content == "") {
        $extra[] = "\"content\":\"\"";
    }
    if (len($m.embeds) == 0) {
        $extra[] = "\"embeds\":[]";
    }
    if (len($m.components) == 0) {
        $extra[] = "\"components\":[]";
    }
    if (len($extra) == 0) {
        return $body;
    }
    if ($body == "\{\}") {
        return "\{" + strings.join($extra, ",") + "\}";
    }
    return "\{" + strings.join($extra, ",") + "," + $body[1..];
}

# ensureBotMessage checks a message a bot sends against Discord's limits;
# an interaction response Discord refuses only shows the user "This
# interaction failed", so it must be refused here.
func ensureBotMessage(m as Message) {
    if ($m.username != "" or $m.avatar != "") {
        fail("username and avatar overrides are for webhooks; a bot posts as itself");
    }
    if ($m.content == "" and len($m.embeds) == 0) {
        fail("a message needs content or an embed");
    }
    def n as int init len(strings.chars($m.content));
    if ($n > 2000) {
        fail("message content is at most 2000 characters, got {$n}");
    }
    if (len($m.embeds) > 10) {
        fail("a message holds at most 10 embeds, got {len($m.embeds)}");
    }
    def total as int init 0;
    for (def e in $m.embeds) {
        def title as int init len(strings.chars($e.title));
        def text as int init len(strings.chars($e.description));
        if ($title > 256) {
            fail("an embed title is at most 256 characters, got {$title}");
        }
        if ($text > 4096) {
            fail("an embed description is at most 4096 characters, got {$text}");
        }
        if (len($e.fields) > 25) {
            fail("an embed holds at most 25 fields, got {len($e.fields)}");
        }
        $total = $total + $title + $text;
    }
    if ($total > 6000) {
        fail("the embeds' titles and descriptions are {$total} characters, over Discord's 6000");
    }
}

# renderParts renders the content, embeds, mentions and buttons after `parts`.
func renderParts(m as Message, head as list of string) {
    def parts as list of string init $head;
    if (len($m.content) > 0) {
        $parts[] = "\"content\":" + json.encode($m.content);
    }
    if (len($m.embeds) > 0) {
        def rendered as list of string init [];
        for (def e in $m.embeds) {
            $rendered[] = renderEmbed($e);
        }
        $parts[] = "\"embeds\":[" + strings.join($rendered, ",") + "]";
    }
    if (len($m.allowedMentions) > 0) {
        $parts[] = "\"allowed_mentions\":" + $m.allowedMentions;
    }
    if (len($m.components) > 0) {
        $parts[] = "\"components\":" + renderComponents($m.components);
    }
    return '{' + strings.join($parts, ",") + '}';
}

/**
 * Post a built rich message to a Discord Webhook.
 * @param webhookUrl {string} the channel Webhook URL
 * @param m {Message} the message to send
 * @return {http.Response} Discord answers 204 No Content on success
 */
export func sendMessage(webhookUrl as string, m as Message) {
    def url as string init $webhookUrl;
    if (len($m.components) > 0) {
        # Discord drops a webhook message's components without this flag.
        def sep as string init "?";
        if (strings.contains($url, "?")) {
            $sep = "&";
        }
        $url = $url + $sep + "with_components=true";
    }
    return post($url, render($m));
}

# --- buttons (exported) ------------------------------------------------------

# The button styles by name, for styledButton.
def const BUTTON_STYLES as list of string init ["primary", "secondary", "success", "danger"];

/**
 * A button that reports its press to the bot (style primary). The press
 * arrives as an interaction of kind `INTERACTION_COMPONENT` with `customId`.
 * @param label {string} the text on the button, 1-80 characters
 * @param customId {string} what the press reports back, 1-100 characters
 * @return {Button} the button
 * @throws {DiscordError} kind "discord" on a label or custom id out of range
 */
export func button(label as string, customId as string) {
    return styledButton($label, $customId, "primary");
}

/**
 * A button with a colour: "primary", "secondary", "success" or "danger".
 * @param label {string} the text on the button, 1-80 characters
 * @param customId {string} what the press reports back, 1-100 characters
 * @param style {string} the style name
 * @return {Button} the button
 * @throws {DiscordError} kind "discord" on an unknown style, a label or custom id out of range
 */
export func styledButton(label as string, customId as string, style as string) {
    def at as int init lists.indexOf(BUTTON_STYLES, $style);
    if ($at < 0) {
        fail("unknown button style \"{$style}\" - use one of: " +
            strings.join(BUTTON_STYLES, ", "));
    }
    def b as Button init Button{label: $label, style: $at + 1, customId: $customId, url: ""};
    ensureButton($b);
    return $b;
}

/**
 * A button that opens a link (style 5); it reports nothing to the bot.
 * @param label {string} the text on the button, 1-80 characters
 * @param url {string} an https:// URL
 * @return {Button} the button
 * @throws {DiscordError} kind "discord" on a label out of range or a URL that is not https://
 */
export func linkButton(label as string, url as string) {
    def b as Button init Button{label: $label, style: 5, customId: "", url: $url};
    ensureButton($b);
    return $b;
}

/**
 * Add a row of 1-5 buttons under the message; a message holds at most 5 rows.
 * Returns a fresh message.
 * @param m {Message} the message
 * @param buttons {list of Button} the row
 * @return {Message} a message with the row added
 * @throws {DiscordError} kind "discord" on an empty or overlong row, a sixth row, or a custom id
 *        used twice
 */
export func buttonRow(m as Message, buttons as list of Button) {
    def out as Message init $m;
    $out.components[] = $buttons;
    ensureComponents($out.components);
    return $out;
}

# ensureButton checks a button against Discord's rules.
func ensureButton(b as Button) {
    def n as int init len(strings.chars($b.label));
    if ($n < 1 or $n > 80) {
        fail("a button label is 1-80 characters, got {$n}");
    }
    if ($b.style == 5) {
        if ($b.customId != "" or not strings.startsWith(strings.lower($b.url), "https://")) {
            fail("a link button needs an https:// URL and no custom id");
        }
        return;
    }
    if ($b.style < 1 or $b.style > 4 or $b.url != "") {
        fail("a button is style 1-4 with a custom id, or style 5 with a URL");
    }
    def c as int init len(strings.chars($b.customId));
    if ($c < 1 or $c > 100) {
        fail("a button custom id is 1-100 characters, got {$c}");
    }
}

# ensureComponents checks the button rows of a message (Button literals too).
func ensureComponents(rows as list of list of Button) {
    if (len($rows) > 5) {
        fail("a message holds at most 5 button rows, got {len($rows)}");
    }
    def ids as map of string to bool init {};
    for (def row in $rows) {
        if (len($row) < 1 or len($row) > 5) {
            fail("a button row holds 1-5 buttons, got {len($row)}");
        }
        for (def b in $row) {
            ensureButton($b);
            if ($b.customId != "" and maps.has($ids, $b.customId)) {
                fail("the button custom id \"{$b.customId}\" is used twice");
            }
            $ids[$b.customId] = true;
        }
    }
}

# renderComponents renders button rows as action rows.
func renderComponents(rows as list of list of Button) {
    ensureComponents($rows);
    def out as list of string init [];
    for (def row in $rows) {
        def items as list of string init [];
        for (def b in $row) {
            def target as string init ",\"custom_id\":" + json.encode($b.customId);
            if ($b.style == 5) {
                $target = ",\"url\":" + json.encode($b.url);
            }
            $items[] = "\{\"type\":2,\"style\":{$b.style},\"label\":" + json.encode($b.label) +
                $target + "\}";
        }
        $out[] = "\{\"type\":1,\"components\":[" + strings.join($items, ",") + "]\}";
    }
    return "[" + strings.join($out, ",") + "]";
}

# --- REST with a bot token (exported) ---------------------------------------

/** The public Discord API base, version 10. */
export def const DEFAULT_API as string init "https://discord.com/api/v10";

# The deck's version, in the User-Agent Discord asks bots to send.
def const DECK_VERSION as string init "0.3.0";

# Request timeout of the REST calls, in milliseconds.
def const TIMEOUT_MS as int init 30000;

/**
 * A bot: its token and the API base URL.
 * @field token {string} the bot token from the developer portal (a secret)
 * @field baseUrl {string} the API base, no trailing slash
 */
export def struct Client {
    token as string,
    baseUrl as string
};

/**
 * A message as Discord stored it.
 * @field id {string} the message id
 * @field channelId {string} the channel it is in
 * @field content {string} its text
 */
export def struct SentMessage {
    id as string,
    channelId as string,
    content as string
};

/**
 * One option of a slash command.
 * @field name {string} 1-32 of a-z, 0-9, - and _
 * @field description {string} 1-100 characters
 * @field kind {string} "string", "integer", "boolean", "user", "channel", "role", "mentionable",
 *        "number" or "attachment"
 * @field required {bool} whether the user must fill it in
 */
export def struct CommandOption {
    name as string,
    description as string,
    kind as string,
    required as bool
};

/**
 * A slash command to register (`setGlobalCommands`, `setGuildCommands`).
 * @field name {string} 1-32 of a-z, 0-9, - and _
 * @field description {string} 1-100 characters
 * @field options {list of CommandOption} at most 25, the required ones first
 */
export def struct SlashCommand {
    name as string,
    description as string,
    options as list of CommandOption
};

# The option types by name; the API number is the index + 3.
def const OPTION_KINDS as list of string init [
    "string",
    "integer",
    "boolean",
    "user",
    "channel",
    "role",
    "mentionable",
    "number",
    "attachment"
];

def const NAME_PATTERN as string init '^[-_a-z0-9]{1,32}$';
def const SNOWFLAKE_PATTERN as string init '^[0-9]{1,20}$';
def const TOKEN_PATTERN as string init '^[A-Za-z0-9._-]{1,512}$';

/**
 * A bot against the public API (version 10).
 * @param token {string} the bot token
 * @return {Client} the bot
 * @throws {DiscordError} kind "discord" on an empty or malformed token
 */
export func bot(token as string) {
    return botWith($token, DEFAULT_API);
}

/**
 * A bot against another API base: a test server on loopback.
 * @param token {string} the bot token
 * @param baseUrl {string} https://, or http:// to a loopback host
 * @return {Client} the bot
 * @throws {DiscordError} kind "discord" on a malformed token or a base that is neither
 */
export func botWith(token as string, baseUrl as string) {
    if (not regex.matches(TOKEN_PATTERN, $token)) {
        fail("the bot token is empty or malformed");
    }
    checkBase($baseUrl);
    def base as string init $baseUrl;
    while (strings.endsWith($base, "/")) {
        $base = $base[..len($base) - 1];
    }
    return Client{token: $token, baseUrl: $base};
}

/**
 * A slash command without options.
 * @param name {string} 1-32 of a-z, 0-9, - and _
 * @param description {string} 1-100 characters
 * @return {SlashCommand} the command
 * @throws {DiscordError} kind "discord" on a malformed name or description
 */
export func slashCommand(name as string, description as string) {
    def none as list of CommandOption init [];
    def cmd as SlashCommand init SlashCommand{
        name: $name,
        description: $description,
        options: $none
    };
    ensureCommand($cmd);
    return $cmd;
}

/**
 * Add an option to a slash command. Returns a fresh command.
 * @param cmd {SlashCommand} the command
 * @param name {string} 1-32 of a-z, 0-9, - and _
 * @param description {string} 1-100 characters
 * @param kind {string} the option type ("string", "integer", ...; see `CommandOption`)
 * @param required {bool} whether the user must fill it in
 * @return {SlashCommand} the command with the option
 * @throws {DiscordError} kind "discord" on a malformed option, a 26th option, a
 *         required option after an optional one, or a name used twice
 */
export func withOption(
    cmd as SlashCommand,
    name as string,
    description as string,
    kind as string,
    required as bool) {
    def out as SlashCommand init $cmd;
    $out.options[] = CommandOption{
        name: $name,
        description: $description,
        kind: $kind,
        required: $required
    };
    ensureCommand($out);
    return $out;
}

/**
 * Replace every global slash command of the application with `commands`.
 * Global commands reach every server the bot is in.
 * @param c {Client} the bot
 * @param applicationId {string} the application id
 * @param commands {list of SlashCommand} the commands (at most 100)
 * @return {int} how many commands Discord registered
 * @throws {DiscordError} kind "discord" on a malformed command or id (nothing sent), or an API
 *        error
 */
export func setGlobalCommands(
    c as Client,
    applicationId as string,
    commands as list of SlashCommand) {
    ensureId($applicationId, "application");
    return putCommands($c, "/applications/" + $applicationId + "/commands", $commands);
}

/**
 * Replace the slash commands of the application in one server; these take
 * effect at once, global ones can take a while.
 * @param c {Client} the bot
 * @param applicationId {string} the application id
 * @param guildId {string} the server (guild) id
 * @param commands {list of SlashCommand} the commands (at most 100)
 * @return {int} how many commands Discord registered
 * @throws {DiscordError} kind "discord" on a malformed command or id (nothing sent), or an API
 *        error
 */
export func setGuildCommands(
    c as Client,
    applicationId as string,
    guildId as string,
    commands as list of SlashCommand) {
    ensureId($applicationId, "application");
    ensureId($guildId, "guild");
    return putCommands(
        $c,
        "/applications/" + $applicationId + "/guilds/" + $guildId + "/commands",
        $commands);
}

/**
 * Post a message to a channel as the bot.
 * @param c {Client} the bot
 * @param channelId {string} the channel id
 * @param m {Message} the message (no username or avatar override)
 * @return {SentMessage} the message as Discord stored it
 * @throws {DiscordError} kind "discord" on a malformed id or message (nothing sent), or an API
 *        error
 */
export func createMessage(c as Client, channelId as string, m as Message) {
    ensureId($channelId, "channel");
    def body as string init renderBot($m);
    return sentMessage(apiCall(
        $c,
        "POST",
        "/channels/" + $channelId + "/messages",
        $body,
        true,
        ""));
}

/**
 * Replace the content, embeds and buttons of a message the bot sent.
 * @param c {Client} the bot
 * @param channelId {string} the channel id
 * @param messageId {string} the message id
 * @param m {Message} the new message
 * @return {SentMessage} the edited message
 * @throws {DiscordError} kind "discord" on a malformed id or message (nothing sent), or an API
 *        error
 */
export func editMessage(c as Client, channelId as string, messageId as string, m as Message) {
    ensureId($channelId, "channel");
    ensureId($messageId, "message");
    def body as string init renderEdit($m);
    return sentMessage(apiCall(
        $c,
        "PATCH",
        "/channels/" + $channelId + "/messages/" + $messageId,
        $body,
        true,
        ""));
}

/**
 * Send a further message for an interaction, up to 15 minutes after it
 * arrived (the answer to a `deferReply`, or a second message). Uses the
 * interaction's token, not the bot token.
 * @param c {Client} the bot (for the API base)
 * @param applicationId {string} `Interaction.applicationId`
 * @param interactionToken {string} `Interaction.token`
 * @param m {Message} the message
 * @return {SentMessage} the message as Discord stored it
 * @throws {DiscordError} kind "discord" on a malformed id, token or message (nothing sent), or an
 *        API error
 */
export func followUp(
    c as Client,
    applicationId as string,
    interactionToken as string,
    m as Message) {
    ensureId($applicationId, "application");
    ensureInteractionToken($interactionToken);
    def body as string init renderBot($m);
    return sentMessage(apiCall(
        $c,
        "POST",
        "/webhooks/" + $applicationId + "/" + $interactionToken,
        $body,
        false,
        $interactionToken));
}

/**
 * Replace the first answer to an interaction (its reply, or the "thinking"
 * message a `deferReply` left).
 * @param c {Client} the bot (for the API base)
 * @param applicationId {string} `Interaction.applicationId`
 * @param interactionToken {string} `Interaction.token`
 * @param m {Message} the new message
 * @return {SentMessage} the edited message
 * @throws {DiscordError} kind "discord" on a malformed id, token or message (nothing sent), or an
 *        API error
 */
export func editReply(
    c as Client,
    applicationId as string,
    interactionToken as string,
    m as Message) {
    ensureId($applicationId, "application");
    ensureInteractionToken($interactionToken);
    def body as string init renderEdit($m);
    return sentMessage(apiCall(
        $c,
        "PATCH",
        "/webhooks/" + $applicationId + "/" + $interactionToken + "/messages/@original",
        $body,
        false,
        $interactionToken));
}

/**
 * Wait out a rate limit (429): sleep its `retryAfterMs` and return true, so
 * the caller retries; return false at once when the error asks for no wait
 * or a longer one than `maxWaitMs`.
 * @param e {DiscordError} the caught error (kind "discord")
 * @param maxWaitMs {int} the longest wait worth it, in milliseconds
 * @return {bool} true after waiting, false when the caller should not retry
 * @throws {DiscordError} kind "discord" on a negative `maxWaitMs`
 */
export func waitForRetry(e as DiscordError, maxWaitMs as int) {
    if ($maxWaitMs < 0) {
        fail("the longest wait must not be negative, got {$maxWaitMs}");
    }
    if ($e.retryAfterMs <= 0 or $e.retryAfterMs > $maxWaitMs) {
        return false;
    }
    time.sleep(time.fromMilliseconds($e.retryAfterMs));
    return true;
}

# checkBase throws unless an API base is https://, or http:// to loopback.
func checkBase(baseUrl as string) {
    def lower as string init strings.lower($baseUrl);
    if (strings.startsWith($lower, "https://") and len($lower) > 8) {
        return;
    }
    if (strings.startsWith($lower, "http://") and isLoopback($baseUrl[7..])) {
        return;
    }
    fail("the API base must start with https:// (http:// only to a loopback host)");
}

func ensureId(id as string, what as string) {
    if (not regex.matches(SNOWFLAKE_PATTERN, $id)) {
        fail("the {$what} id \"{$id}\" is not a Discord id (1-20 digits)");
    }
}

func hasControl(s as string) {
    return regex.matches('[\x00-\x1f\x7f]', $s);
}

func ensureInteractionToken(token as string) {
    if (not regex.matches(TOKEN_PATTERN, $token)) {
        fail("the interaction token is empty or malformed");
    }
}

# ensureCommand checks a slash command against Discord's rules.
func ensureCommand(cmd as SlashCommand) {
    ensureName($cmd.name, "command");
    ensureDescription($cmd.description, $cmd.name);
    if (len($cmd.options) > 25) {
        fail("/{$cmd.name} has {len($cmd.options)} options; Discord allows 25");
    }
    def seen as map of string to bool init {};
    def optional as bool init false;
    for (def o in $cmd.options) {
        ensureName($o.name, "option");
        ensureDescription($o.description, $o.name);
        if (not lists.contains(OPTION_KINDS, $o.kind)) {
            fail("unknown option type \"{$o.kind}\" - use one of: " +
                strings.join(OPTION_KINDS, ", "));
        }
        if (maps.has($seen, $o.name)) {
            fail("/{$cmd.name} has the option \"{$o.name}\" twice");
        }
        $seen[$o.name] = true;
        if ($o.required and $optional) {
            fail("/{$cmd.name}: the required option \"{$o.name}\" must come " +
                "before the optional ones");
        }
        if (not $o.required) {
            $optional = true;
        }
    }
}

func ensureName(name as string, what as string) {
    if (not regex.matches(NAME_PATTERN, $name)) {
        fail("the {$what} name \"{$name}\" must be 1-32 of a-z, 0-9, - and _");
    }
}

func ensureDescription(description as string, name as string) {
    def n as int init len(strings.chars($description));
    if ($n < 1 or $n > 100) {
        fail("the description of \"{$name}\" must be 1-100 characters, got {$n}");
    }
}

# putCommands bulk-overwrites a command list.
func putCommands(c as Client, path as string, commands as list of SlashCommand) {
    if (len($commands) > 100) {
        fail("at most 100 commands, got {len($commands)}");
    }
    def seen as map of string to bool init {};
    def items as list of string init [];
    for (def cmd in $commands) {
        ensureCommand($cmd);
        if (maps.has($seen, $cmd.name)) {
            fail("the command /{$cmd.name} is listed twice");
        }
        $seen[$cmd.name] = true;
        $items[] = renderCommand($cmd);
    }
    def a as Answer init apiCall($c, "PUT", $path, "[" + strings.join($items, ",") + "]", true, "");
    def n as int init 0;
    try {
        $n = json.length($a.node, "");
    } catch (e) {
        malformedAnswer($e, $a.status);
    }
    return $n;
}

func renderCommand(cmd as SlashCommand) {
    def opts as list of string init [];
    for (def o in $cmd.options) {
        def kind as int init lists.indexOf(OPTION_KINDS, $o.kind) + 3;
        $opts[] = "\{\"name\":" + json.encode($o.name) + ",\"description\":" +
            json.encode($o.description) + ",\"type\":{$kind},\"required\":{$o.required}\}";
    }
    return "\{\"type\":1,\"name\":" + json.encode($cmd.name) + ",\"description\":" +
        json.encode($cmd.description) + ",\"options\":[" + strings.join($opts, ",") + "]\}";
}

# One 2xx answer: its status and decoded body.
def struct Answer {
    status as int,
    node as json.Value
};

# sentMessage reads a message object.
func sentMessage(a as Answer) {
    def m as SentMessage;
    try {
        $m.id = json.asString($a.node, "/id");
        $m.channelId = json.asString($a.node, "/channel_id");
        if (json.has($a.node, "/content")) {
            $m.content = json.asString($a.node, "/content");
        }
    } catch (e) {
        malformedAnswer($e, $a.status);
    }
    return $m;
}

# malformedAnswer rethrows a json error from reading a 2xx answer: the
# request was sent, so the error carries the answer's status, never 0.
func malformedAnswer(e as Error, status as int) {
    if ($e.kind == "discord" or $e.kind == "limit") {
        throw $e;
    }
    failStatus("malformed answer (HTTP {$status}): " + $e.message, $status);
}

# malformed rethrows a json error from reading an answer as a DiscordError.
func malformed(e as Error) {
    if ($e.kind == "discord" or $e.kind == "limit") {
        throw $e;
    }
    fail("malformed answer: " + $e.message);
}

# apiCall sends one REST request and returns the decoded answer (an empty
# object for 204). `auth` sends the bot token; `secret` (an interaction
# token in the path) is removed from any transport error.
func apiCall(
    c as Client,
    method as string,
    path as string,
    body as string,
    auth as bool,
    secret as string) {
    def headers as map of string to string init {
        "User-Agent": "DiscordBot (https://github.com/deckyard/deck-discord, " + DECK_VERSION + ")"
    };
    if ($body != "") {
        $headers["Content-Type"] = "application/json";
    }
    if ($auth) {
        $headers["Authorization"] = "Bot " + $c.token;
    }
    def o as http.Options;
    $o.timeoutMs = TIMEOUT_MS;
    def resp as http.Response;
    try {
        $resp = http.send($method, $c.baseUrl + $path, $headers, $body, $o);
    } catch (e) {
        if ($e.kind == "net") {
            netFailed($e, $secret);
        }
        transportFailed($e, $secret);
    }
    if ($resp.status < 200 or $resp.status > 299) {
        apiError($resp);
    }
    if ($resp.status == 204 or $resp.body == "") {
        return Answer{status: $resp.status, node: json.map()};
    }
    def node as json.Value;
    try {
        $node = json.decode($resp.body);
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        failStatus("answer is not JSON (HTTP {$resp.status})", $resp.status);
    }
    return Answer{status: $resp.status, node: $node};
}

# netFailed rethrows a socket failure with the secret removed from it.
func netFailed(e as net.NetError, secret as string) {
    def out as net.NetError init $e;
    $out.message = redact($e.message, $secret);
    throw $out;
}

# transportFailed rethrows any other transport failure with the secret
# removed and its kind kept ("limit", "timeout", "closed", "cancelled", or
# http's own for malformed framing): the request may have reached Discord,
# so it is never a DiscordError, whose status 0 means nothing was sent.
func transportFailed(e as Error, secret as string) {
    throw Error{kind: $e.kind, message: "discord: " + redact($e.message, $secret)};
}

func redact(s as string, secret as string) {
    if ($secret == "") {
        return $s;
    }
    return strings.replace($s, $secret, "<redacted>");
}

func failStatus(msg as string, status as int) {
    throw DiscordError{
        kind: "discord",
        message: "discord: " + $msg,
        status: $status,
        code: 0,
        retryAfterMs: 0,
        global: false,
        bucket: ""
    };
}

# apiError throws the DiscordError for an answer outside 2xx: Discord's code
# and message, and under a rate limit how long to wait.
func apiError(resp as http.Response) {
    def e as DiscordError init DiscordError{
        kind: "discord",
        message: "discord: HTTP {$resp.status}",
        status: $resp.status,
        code: 0,
        retryAfterMs: 0,
        global: false,
        bucket: http.header($resp, "X-RateLimit-Bucket")
    };
    def node as json.Value;
    def isJson as bool init true;
    try {
        $node = json.decode($resp.body);
    } catch (bad) {
        $isJson = false;
    }
    if ($isJson and json.typeOf($node, "") == "map") {
        if (json.typeOf($node, "/message") == "string") {
            $e.message = "discord: " + json.asString($node, "/message");
        }
        if (json.typeOf($node, "/code") == "int") {
            $e.code = json.asInt($node, "/code");
        }
        def retry as string init json.typeOf($node, "/retry_after");
        if ($retry == "float" or $retry == "int") {
            def seconds as float init json.asFloat($node, "/retry_after");
            $e.retryAfterMs = convert.toInt(math.ceil($seconds * 1000.0));
        }
        if (json.typeOf($node, "/global") == "bool") {
            $e.global = json.asBool($node, "/global");
        }
    }
    if ($resp.status == 429 and $e.retryAfterMs == 0) {
        def header as string init http.header($resp, "Retry-After");
        if (regex.matches('^[0-9]{1,6}$', $header)) {
            $e.retryAfterMs = convert.toInt($header) * 1000;
        }
    }
    throw $e;
}

# --- interactions (exported) -------------------------------------------------

/** Interaction kinds (`Interaction.kind`). */
export def const INTERACTION_PING as int init 1;
export def const INTERACTION_COMMAND as int init 2;
export def const INTERACTION_COMPONENT as int init 3;
export def const INTERACTION_AUTOCOMPLETE as int init 4;
export def const INTERACTION_MODAL as int init 5;

# The largest interaction body accepted; Discord's are a few KB.
def const MAX_INTERACTION_BYTES as int init 1048576;

# A signed request older or newer than this is refused (replay window).
def const MAX_SKEW_SECONDS as int init 300;

/**
 * One interaction Discord sent: a slash command, a button press, ...
 * @field id {string} the interaction id
 * @field applicationId {string} the application it is for
 * @field kind {int} `INTERACTION_PING`, `_COMMAND`, `_COMPONENT`, `_AUTOCOMPLETE` or `_MODAL`
 * @field token {string} the interaction token, for `followUp` / `editReply` (15 minutes)
 * @field guildId {string} the server, "" in a direct message
 * @field channelId {string} the channel, "" if not sent
 * @field userId {string} who triggered it
 * @field userName {string} their user name
 * @field command {string} a command's name, "" otherwise
 * @field subcommand {string} a subcommand's name ("group sub" for a group), "" if none
 * @field options {map of string to string} a command's options, every value as text
 * @field customId {string} a pressed button's custom id, "" otherwise
 * @field messageId {string} the message the pressed button is on, "" otherwise
 */
export def struct Interaction {
    id as string,
    applicationId as string,
    kind as int,
    token as string,
    guildId as string,
    channelId as string,
    userId as string,
    userName as string,
    command as string,
    subcommand as string,
    options as map of string to string,
    customId as string,
    messageId as string
};

/**
 * The answer to an interaction, built by `reply`, `deferReply`, ...
 * @field kind {int} Discord's response type (1 pong, 4 message, 5 deferred message, 6 deferred
 *        update, 7 update)
 * @field data {string} the rendered `data` object, "" for none
 */
export def struct InteractionResponse {
    kind as int,
    data as string
};

/**
 * An interactions endpoint: the application's public key and the handlers.
 * Build it with `interactions`, `onCommand` and `onComponent`.
 * @field publicKey {bytes} the application's Ed25519 public key
 * @field commands {map of string to func} handlers by command name
 * @field components {map of string to func} handlers by custom id prefix
 */
export def struct Interactions {
    publicKey as bytes,
    commands as map of string to func,
    components as map of string to func
};

/**
 * What `handleInteraction` answers: the HTTP status and body.
 * @field status {int} 200, or 401 for a bad signature, 400 for a malformed body
 * @field body {string} the JSON (or plain-text) body
 */
export def struct HttpAnswer {
    status as int,
    body as string
};

/**
 * An interactions endpoint for the application with this public key (the
 * hex string on the developer portal's General Information page).
 * @param publicKeyHex {string} 64 hex digits
 * @return {Interactions} an endpoint without handlers
 * @throws {DiscordError} kind "discord" on a key that is not 64 hex digits
 */
export func interactions(publicKeyHex as string) {
    if (not regex.matches('^[0-9a-fA-F]{64}$', $publicKeyHex)) {
        fail("the application public key must be 64 hex digits");
    }
    def ix as Interactions;
    $ix.publicKey = encoding.fromText("hex", strings.lower($publicKeyHex));
    return $ix;
}

/**
 * Handle a command: a slash command, or a user or message (context-menu)
 * command by its display name. `handler(i as discord.Interaction)` returns
 * a reply or a deferral (`updateMessage` / `deferUpdate` are for button
 * presses and are refused). Returns a fresh endpoint.
 * @param ix {Interactions} the endpoint
 * @param name {string} the command name
 * @param handler {func} the handler
 * @return {Interactions} the endpoint with the handler
 * @throws {DiscordError} kind "discord" on a malformed name or a name handled twice
 */
export func onCommand(ix as Interactions, name as string, handler as func) {
    # Slash command names are lower case; user and message (context-menu)
    # commands may have capitals and spaces: 1-32 characters either way.
    def n as int init len(strings.chars($name));
    if ($n < 1 or $n > 32 or hasControl($name)) {
        fail("a command name is 1-32 characters without control characters");
    }
    if (maps.has($ix.commands, $name)) {
        fail("/{$name} has a handler already");
    }
    def out as Interactions init $ix;
    $out.commands[$name] = $handler;
    return $out;
}

/**
 * Handle button presses whose custom id starts with `prefix` (the longest
 * matching prefix wins): `handler(i as discord.Interaction)` returns the
 * `InteractionResponse`. Returns a fresh endpoint.
 * @param ix {Interactions} the endpoint
 * @param prefix {string} the custom id prefix, 1-100 characters
 * @param handler {func} the handler
 * @return {Interactions} the endpoint with the handler
 * @throws {DiscordError} kind "discord" on an empty prefix or one handled twice
 */
export func onComponent(ix as Interactions, prefix as string, handler as func) {
    if ($prefix == "" or len(strings.chars($prefix)) > 100) {
        fail("a component prefix is 1-100 characters");
    }
    if (maps.has($ix.components, $prefix)) {
        fail("the component prefix \"{$prefix}\" has a handler already");
    }
    def out as Interactions init $ix;
    $out.components[$prefix] = $handler;
    return $out;
}

/**
 * Serve one interaction request in a `web` route: verify the signature
 * (401 otherwise, before the body is parsed), answer a PING, and call the
 * handler of the command or button, writing its response.
 * @param ix {Interactions} the endpoint
 * @param ctx {web.Context} the request
 * @example
 *   func interactionRoute(ctx as web.Context) {
 *       discord.serveInteraction($endpoint, $ctx);
 *   }
 */
export func serveInteraction(ix as Interactions, ctx as web.Context) {
    def a as HttpAnswer init handleInteraction(
        $ix,
        web.header($ctx, "X-Signature-Ed25519"),
        web.header($ctx, "X-Signature-Timestamp"),
        web.body($ctx),
        time.unix(time.now()));
    if ($a.status == 200) {
        web.sendJson($ctx, 200, json.decode($a.body));
    } else {
        web.text($ctx, $a.status, $a.body);
    }
}

/**
 * The web-free core of `serveInteraction`: check one request and run its
 * handler. Pure but for the handlers it calls.
 * @param ix {Interactions} the endpoint
 * @param signatureHex {string} the `X-Signature-Ed25519` header
 * @param timestamp {string} the `X-Signature-Timestamp` header
 * @param body {bytes} the request body
 * @param nowSec {int} the current Unix time, for the replay window
 * @return {HttpAnswer} the status and body to answer with
 */
export func handleInteraction(
    ix as Interactions,
    signatureHex as string,
    timestamp as string,
    body as bytes,
    nowSec as int) {
    if (len($ix.publicKey) != 32) {
        fail("the endpoint has no public key; build it with interactions(publicKeyHex)");
    }
    # Interaction payloads are a few KB; a large body is refused before the
    # signature work, which anyone can make the endpoint do.
    if (len($body) > MAX_INTERACTION_BYTES) {
        return HttpAnswer{status: 413, body: "interaction too large"};
    }
    if (not verifyInteraction($ix.publicKey, $signatureHex, $timestamp, $body, $nowSec)) {
        return HttpAnswer{status: 401, body: "invalid request signature"};
    }
    def i as Interaction;
    try {
        $i = parseInteraction(encoding.decode("utf-8", $body));
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        return HttpAnswer{status: 400, body: "malformed interaction"};
    }
    def r as InteractionResponse init dispatch($ix, $i);
    return HttpAnswer{status: 200, body: renderResponse($r)};
}

/**
 * Check a request's Ed25519 signature over timestamp + body against the
 * application's public key, and that the timestamp is within 5 minutes of
 * `nowSec` (an old signed request cannot be replayed).
 * @param publicKey {bytes} the 32-byte public key
 * @param signatureHex {string} the `X-Signature-Ed25519` header
 * @param timestamp {string} the `X-Signature-Timestamp` header (Unix seconds)
 * @param body {bytes} the request body as received
 * @param nowSec {int} the current Unix time
 * @return {bool} true when the request is Discord's and fresh
 */
export func verifyInteraction(
    publicKey as bytes,
    signatureHex as string,
    timestamp as string,
    body as bytes,
    nowSec as int) {
    if (len($publicKey) != 32 or not regex.matches('^[0-9a-fA-F]{128}$', $signatureHex)) {
        return false;
    }
    if (not regex.matches('^[0-9]{1,12}$', $timestamp)) {
        return false;
    }
    def skew as int init convert.toInt($timestamp) - $nowSec;
    if ($skew > MAX_SKEW_SECONDS or $skew < -MAX_SKEW_SECONDS) {
        return false;
    }
    def signed as bytes init binary.concat(encoding.encode("utf-8", $timestamp), $body);
    return crypto.verify(
        "ed25519",
        $signed,
        encoding.fromText("hex", strings.lower($signatureHex)),
        $publicKey);
}

/**
 * Parse an interaction body. Pure: no network, no signature check (use
 * `handleInteraction` for a request).
 * @param body {string} the JSON body
 * @return {Interaction} the interaction
 * @throws {DiscordError} kind "discord" on a body that is not an interaction
 */
export func parseInteraction(body as string) {
    def node as json.Value;
    try {
        $node = json.decode($body);
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        fail("the interaction is not JSON");
    }
    def i as Interaction;
    try {
        $i.id = json.asString($node, "/id");
        $i.applicationId = json.asString($node, "/application_id");
        $i.kind = json.asInt($node, "/type");
        $i.token = json.asString($node, "/token");
        $i.guildId = optString($node, "/guild_id");
        $i.channelId = optString($node, "/channel_id");
        def user as string init "/user";
        if (json.has($node, "/member/user")) {
            $user = "/member/user";
        }
        $i.userId = optString($node, $user + "/id");
        $i.userName = optString($node, $user + "/username");
        if ($i.kind == INTERACTION_COMMAND or $i.kind == INTERACTION_AUTOCOMPLETE) {
            $i.command = json.asString($node, "/data/name");
            $i = commandOptions($i, $node, "/data");
        } elseif ($i.kind == INTERACTION_COMPONENT or $i.kind == INTERACTION_MODAL) {
            $i.customId = json.asString($node, "/data/custom_id");
            $i.messageId = optString($node, "/message/id");
        }
    } catch (e) {
        malformed($e);
    }
    if ($i.kind < 1 or $i.kind > 5) {
        fail("unknown interaction type {$i.kind}");
    }
    return $i;
}

/**
 * A command option's value as text.
 * @param i {Interaction} the interaction
 * @param name {string} the option name
 * @return {string} the value
 * @throws {DiscordError} kind "discord" when the option was not given
 */
export func option(i as Interaction, name as string) {
    if (not maps.has($i.options, $name)) {
        fail("/{$i.command} has no option \"{$name}\"");
    }
    return $i.options[$name];
}

/**
 * A command option's value as text, or `fallback` when it was not given.
 * @param i {Interaction} the interaction
 * @param name {string} the option name
 * @param fallback {string} the value of a missing option
 * @return {string} the value
 */
export func optionOr(i as Interaction, name as string, fallback as string) {
    if (maps.has($i.options, $name)) {
        return $i.options[$name];
    }
    return $fallback;
}

/** The answer to a PING (Discord checks the endpoint with one). */
export func pong() {
    return InteractionResponse{kind: 1, data: ""};
}

/**
 * Answer with a text message in the channel. Mentions in the text notify
 * nobody (the text often echoes user input).
 * @param text {string} 1-2000 characters
 * @return {InteractionResponse} the response
 * @throws {DiscordError} kind "discord" on an empty or overlong text
 */
export func reply(text as string) {
    return InteractionResponse{kind: 4, data: replyData($text, false)};
}

/**
 * Answer with a text message only the user who triggered it sees.
 * @param text {string} 1-2000 characters
 * @return {InteractionResponse} the response
 * @throws {DiscordError} kind "discord" on an empty or overlong text
 */
export func replyEphemeral(text as string) {
    return InteractionResponse{kind: 4, data: replyData($text, true)};
}

/**
 * Answer with a built message (embeds, buttons).
 * @param m {Message} the message (no username or avatar override)
 * @return {InteractionResponse} the response
 * @throws {DiscordError} kind "discord" on a message without content or embeds
 */
export func replyMessage(m as Message) {
    return InteractionResponse{kind: 4, data: renderBot($m)};
}

/**
 * Answer "thinking..." now and the real message later, with `editReply` or
 * `followUp`; Discord needs an answer within 3 seconds.
 * @param ephemeral {bool} whether only the user sees the answer
 * @return {InteractionResponse} the response
 */
export func deferReply(ephemeral as bool) {
    if ($ephemeral) {
        return InteractionResponse{kind: 5, data: '{"flags":64}'};
    }
    return InteractionResponse{kind: 5, data: ""};
}

/**
 * Answer a button press by replacing the message the button is on.
 * @param m {Message} the new message
 * @return {InteractionResponse} the response
 * @throws {DiscordError} kind "discord" on a message without content or embeds
 */
export func updateMessage(m as Message) {
    return InteractionResponse{kind: 7, data: renderEdit($m)};
}

/**
 * Acknowledge a button press and change the message later (`editReply`).
 * @return {InteractionResponse} the response
 */
export func deferUpdate() {
    return InteractionResponse{kind: 6, data: ""};
}

/**
 * The JSON body of a response.
 * @param r {InteractionResponse} the response
 * @return {string} the body Discord expects
 */
export func renderResponse(r as InteractionResponse) {
    if ($r.data == "") {
        return "\{\"type\":{$r.kind}\}";
    }
    return "\{\"type\":{$r.kind},\"data\":" + $r.data + "\}";
}

func replyData(text as string, ephemeral as bool) {
    def n as int init len(strings.chars($text));
    if ($n < 1 or $n > 2000) {
        fail("a reply is 1-2000 characters, got {$n}");
    }
    def flags as string init "";
    if ($ephemeral) {
        $flags = ",\"flags\":64";
    }
    return "\{\"content\":" + json.encode($text) + ",\"allowed_mentions\":\{\"parse\":[]\}" +
        $flags + "\}";
}

# dispatch finds and runs the handler of an interaction.
func dispatch(ix as Interactions, i as Interaction) {
    if ($i.kind == INTERACTION_PING) {
        return pong();
    }
    if ($i.kind == INTERACTION_COMMAND and maps.has($ix.commands, $i.command)) {
        def h as func init $ix.commands[$i.command];
        return checkedResponse($i, $h($i));
    }
    if ($i.kind == INTERACTION_COMPONENT) {
        def best as string init "";
        for (def prefix in maps.keys($ix.components)) {
            if (strings.startsWith($i.customId, $prefix) and len($prefix) > len($best)) {
                $best = $prefix;
            }
        }
        if ($best != "") {
            def h as func init $ix.components[$best];
            return checkedResponse($i, $h($i));
        }
    }
    if ($i.kind == INTERACTION_AUTOCOMPLETE) {
        # Autocomplete takes only a list of choices (type 8): none.
        return InteractionResponse{kind: 8, data: '{"choices":[]}'};
    }
    return replyEphemeral("This bot has no handler for that.");
}

# checkedResponse refuses a response the interaction cannot take: updating
# or deferring an update of a message is for button presses only. Discord
# would show the user "This interaction failed" and tell the bot nothing.
func checkedResponse(i as Interaction, r as InteractionResponse) {
    if (($r.kind == 6 or $r.kind == 7) and $i.kind != INTERACTION_COMPONENT) {
        fail("updateMessage and deferUpdate answer a button press, not a command");
    }
    if ($r.kind < 4 or $r.kind > 7) {
        fail("a handler must answer with a reply, a deferral or an update, got type {$r.kind}");
    }
    return $r;
}

# commandOptions reads a command's options, descending into a subcommand
# (type 1) or a subcommand group (type 2).
func commandOptions(i as Interaction, node as json.Value, base as string) {
    def out as Interaction init $i;
    def ptr as string init $base + "/options";
    def depth as int init 0;
    while (json.has($node, $ptr) and $depth < 3) {
        def n as int init json.length($node, $ptr);
        def nested as string init "";
        for (def k in 0..$n) {
            def at as string init $ptr + "/{$k}";
            def t as int init json.asInt($node, $at + "/type");
            def name as string init json.asString($node, $at + "/name");
            if ($t == 1 or $t == 2) {
                $out.subcommand = strings.trim($out.subcommand + " " + $name);
                $nested = $at + "/options";
            } else {
                $out.options[$name] = valueText($node, $at + "/value");
            }
        }
        if ($nested == "") {
            return $out;
        }
        $ptr = $nested;
        $depth = $depth + 1;
    }
    return $out;
}

# valueText is an option value as text: strings as they are, numbers and
# booleans as JSON writes them.
func valueText(node as json.Value, ptr as string) {
    def t as string init json.typeOf($node, $ptr);
    if ($t == "string") {
        return json.asString($node, $ptr);
    }
    if ($t == "missing") {
        return "";
    }
    return json.encode(json.get($node, $ptr));
}

func optString(node as json.Value, ptr as string) {
    if (json.has($node, $ptr)) {
        return json.asString($node, $ptr);
    }
    return "";
}
