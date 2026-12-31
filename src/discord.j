# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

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
 * - **Gateway:** `gateway(bot, intents)` keeps the live connection (identify,
 *   heartbeat, resume) on a task of its own; `nextEvent` returns typed
 *   events (`Event`: messages, reactions, members, any other dispatch as
 *   JSON text) from a bounded queue; `closeGateway` ends it.
 *
 * Needs the default `jennifer` binary, since `http` uses `net`. Every error
 * of kind `"discord"` is a `DiscordError`; a URL other than `https://` (or
 * `http://` to a loopback host) is one, thrown before anything is sent.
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
use channel;
use task;
use os;
import "http.j" as http;
import "web.j" as web;
import "websocket.j" as websocket;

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
 * numeric fields are 0), an API error answered by Discord, or a gateway
 * failure (`status` 0, `code` the close code or 0 for a malformed message).
 * @field kind {string} always "discord"
 * @field message {string} "discord: " and what went wrong (Discord's own message for an API error)
 * @field status {int} the HTTP status of Discord's answer; 0 for a local check
 * @field code {int} Discord's JSON error code (10003 unknown channel, 50013 missing permissions,
 *        ...); 0 if none
 * @field closeCode {int} the WebSocket close code that ended a gateway connection (4004,
 *        ...); 0 for every other error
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
    closeCode as int,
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
        closeCode: 0,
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
# `http` sends a plain http:// URL to any host in the clear, and the URL is
# the secret. The message leaves the URL out.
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

# textResponse is a byte response with its body as text; a body that is not
# UTF-8 (a proxy's error page) reads as "", so its status still counts.
func textResponse(r as http.BytesResponse) {
    def body as string init "";
    try {
        $body = encoding.decode("utf-8", $r.body);
    } catch (e) {
        $body = "";
    }
    return http.Response{
        status: $r.status,
        statusText: $r.statusText,
        headers: $r.headers,
        body: $body
    };
}

# post sends a JSON payload to a Discord webhook URL.
func post(webhookUrl as string, payload as string) {
    checkWebhook($webhookUrl);
    def headers as map of string to string init {"Content-Type": "application/json"};
    def o as http.Options;
    def body as bytes init encoding.encode("utf-8", $payload);
    return textResponse(http.sendBytes("POST", $webhookUrl, $headers, $body, $o));
}

/**
 * Post a plain-text message to a Discord Webhook.
 * @param webhookUrl {string} the channel Webhook URL
 * @param content {string} the message content (Discord markdown)
 * @return {http.Response} Discord answers 204 No Content on success
 */
export func send(webhookUrl as string, content as string) as http.Response {
    def payload as map of string to string init {"content": $content};
    return post($webhookUrl, json.encode($payload));
}

# --- rich-message builder (exported) ----------------------------------------

/**
 * Start an empty rich message (no content, no embeds, default identity).
 * @return {Message} a fresh message
 */
export func message() as Message {
    def m as Message;
    return $m;
}

/**
 * Set the top-level message content. Returns a fresh message.
 * @param m {Message} the message
 * @param content {string} the content text
 * @return {Message} a message with the content set
 */
export func content(m as Message, content as string) as Message {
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
export func username(m as Message, name as string) as Message {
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
export func avatar(m as Message, url as string) as Message {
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
export func noMentions(m as Message) as Message {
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
export func embed(m as Message, title as string, description as string, color as int) as Message {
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
export func embedField(m as Message, name as string, value as string, inline as bool) as Message {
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
export func embedFooter(m as Message, text as string) as Message {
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
export func embedAuthor(m as Message, name as string) as Message {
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
export func render(m as Message) as string {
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
export func sendMessage(webhookUrl as string, m as Message) as http.Response {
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
export func button(label as string, customId as string) as Button {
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
export func styledButton(label as string, customId as string, style as string) as Button {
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
export func linkButton(label as string, url as string) as Button {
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
export func buttonRow(m as Message, buttons as list of Button) as Message {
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

# The deck's version, in the User-Agent Discord asks bots to send. Kept equal
# to `package.version` in deck.toml by tools/check-extra.sh.
def const DECK_VERSION as string init "0.5.1";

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
export func bot(token as string) as Client {
    return botWith($token, DEFAULT_API);
}

/**
 * A bot against another API base: a test server on loopback.
 * @param token {string} the bot token
 * @param baseUrl {string} https://, or http:// to a loopback host
 * @return {Client} the bot
 * @throws {DiscordError} kind "discord" on a malformed token or a base that is neither
 */
export func botWith(token as string, baseUrl as string) as Client {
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
export func slashCommand(name as string, description as string) as SlashCommand {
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
    required as bool) as SlashCommand {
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
    commands as list of SlashCommand) as int {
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
    commands as list of SlashCommand) as int {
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
export func createMessage(c as Client, channelId as string, m as Message) as SentMessage {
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
export func editMessage(
    c as Client,
    channelId as string,
    messageId as string,
    m as Message) as SentMessage {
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
    m as Message) as SentMessage {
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
    m as Message) as SentMessage {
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
export func waitForRetry(e as DiscordError, maxWaitMs as int) as bool {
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
    def raw as http.BytesResponse;
    try {
        $raw = http.sendBytes(
            $method,
            $c.baseUrl + $path,
            $headers,
            encoding.encode("utf-8", $body),
            $o);
    } catch (e) {
        if ($e.kind == "net") {
            netFailed($e, $secret);
        }
        # malformed framing: an http.HttpError since jennifer 0.31.0, which
        # transportFailed cannot take
        if ($e.kind == "http") {
            throw Error{kind: "http", message: "discord: " + redact($e.message, $secret)};
        }
        transportFailed($e, $secret);
    }
    def resp as http.Response init textResponse($raw);
    if ($resp.status < 200 or $resp.status > 299) {
        apiError($resp);
    }
    if ($resp.body == "" and len($raw.body) > 0) {
        failStatus("answer is not UTF-8 text (HTTP {$resp.status})", $resp.status);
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
# removed and its kind kept ("limit", "timeout", "closed", "cancelled"; the
# caller does the same for http's own): the request may have reached Discord,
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
        closeCode: 0,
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
        closeCode: 0,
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
            def digits as string init json.encode(json.get($node, "/code"));
            # Discord's codes have 5 or 6 digits; a longer number is none
            if (regex.matches('^[0-9]{1,9}$', $digits)) {
                $e.code = convert.toInt($digits);
            }
        }
        def retry as string init json.typeOf($node, "/retry_after");
        if ($retry == "float" or $retry == "int") {
            def seconds as float init 1000000000.0;
            try {
                $seconds = json.asFloat($node, "/retry_after");
            } catch (inexact) {
                # an integer too large for a float: the longest wait
                $seconds = 1000000000.0;
            }
            # a wait of over 1e9 s is cut there, a negative one is none
            $e.retryAfterMs = convert.toInt(
                math.ceil(math.min(math.max($seconds, 0.0), 1000000000.0) * 1000.0));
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
export func interactions(publicKeyHex as string) as Interactions {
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
export func onCommand(ix as Interactions, name as string, handler as func) as Interactions {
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
export func onComponent(ix as Interactions, prefix as string, handler as func) as Interactions {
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
export func serveInteraction(ix as Interactions, ctx as web.Context) as null {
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
    nowSec as int) as HttpAnswer {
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
    nowSec as int) as bool {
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
export func parseInteraction(body as string) as Interaction {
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
export func option(i as Interaction, name as string) as string {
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
export func optionOr(i as Interaction, name as string, fallback as string) as string {
    if (maps.has($i.options, $name)) {
        return $i.options[$name];
    }
    return $fallback;
}

/** The answer to a PING (Discord checks the endpoint with one). */
export func pong() as InteractionResponse {
    return InteractionResponse{kind: 1, data: ""};
}

/**
 * Answer with a text message in the channel. Mentions in the text notify
 * nobody (the text often echoes user input).
 * @param text {string} 1-2000 characters
 * @return {InteractionResponse} the response
 * @throws {DiscordError} kind "discord" on an empty or overlong text
 */
export func reply(text as string) as InteractionResponse {
    return InteractionResponse{kind: 4, data: replyData($text, false)};
}

/**
 * Answer with a text message only the user who triggered it sees.
 * @param text {string} 1-2000 characters
 * @return {InteractionResponse} the response
 * @throws {DiscordError} kind "discord" on an empty or overlong text
 */
export func replyEphemeral(text as string) as InteractionResponse {
    return InteractionResponse{kind: 4, data: replyData($text, true)};
}

/**
 * Answer with a built message (embeds, buttons).
 * @param m {Message} the message (no username or avatar override)
 * @return {InteractionResponse} the response
 * @throws {DiscordError} kind "discord" on a message without content or embeds
 */
export func replyMessage(m as Message) as InteractionResponse {
    return InteractionResponse{kind: 4, data: renderBot($m)};
}

/**
 * Answer "thinking..." now and the real message later, with `editReply` or
 * `followUp`; Discord needs an answer within 3 seconds.
 * @param ephemeral {bool} whether only the user sees the answer
 * @return {InteractionResponse} the response
 */
export func deferReply(ephemeral as bool) as InteractionResponse {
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
export func updateMessage(m as Message) as InteractionResponse {
    return InteractionResponse{kind: 7, data: renderEdit($m)};
}

/**
 * Acknowledge a button press and change the message later (`editReply`).
 * @return {InteractionResponse} the response
 */
export func deferUpdate() as InteractionResponse {
    return InteractionResponse{kind: 6, data: ""};
}

/**
 * The JSON body of a response.
 * @param r {InteractionResponse} the response
 * @return {string} the body Discord expects
 */
export func renderResponse(r as InteractionResponse) as string {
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

# --- gateway (exported) -------------------------------------------------------

/**
 * Gateway intents (`GatewayOptions.intents`): OR together the event groups
 * the bot needs. `INTENT_GUILD_MEMBERS`, `INTENT_GUILD_PRESENCES` and
 * `INTENT_MESSAGE_CONTENT` are privileged: switch them on in the developer
 * portal first, or Discord closes the connection with 4014.
 * `INTENT_MESSAGE_CONTENT` brings no events; it fills `content` in the
 * messages the other intents deliver.
 */
export def const INTENT_GUILDS as int init 1;
export def const INTENT_GUILD_MEMBERS as int init 2;
export def const INTENT_GUILD_MODERATION as int init 4;
export def const INTENT_GUILD_EXPRESSIONS as int init 8;
export def const INTENT_GUILD_INTEGRATIONS as int init 16;
export def const INTENT_GUILD_WEBHOOKS as int init 32;
export def const INTENT_GUILD_INVITES as int init 64;
export def const INTENT_GUILD_VOICE_STATES as int init 128;
export def const INTENT_GUILD_PRESENCES as int init 256;
export def const INTENT_GUILD_MESSAGES as int init 512;
export def const INTENT_GUILD_MESSAGE_REACTIONS as int init 1024;
export def const INTENT_GUILD_MESSAGE_TYPING as int init 2048;
export def const INTENT_DIRECT_MESSAGES as int init 4096;
export def const INTENT_DIRECT_MESSAGE_REACTIONS as int init 8192;
export def const INTENT_DIRECT_MESSAGE_TYPING as int init 16384;
export def const INTENT_MESSAGE_CONTENT as int init 32768;
export def const INTENT_GUILD_SCHEDULED_EVENTS as int init 65536;
export def const INTENT_AUTO_MODERATION_CONFIGURATION as int init 1048576;
export def const INTENT_AUTO_MODERATION_EXECUTION as int init 2097152;
export def const INTENT_GUILD_MESSAGE_POLLS as int init 16777216;
export def const INTENT_DIRECT_MESSAGE_POLLS as int init 33554432;

# Every intent bit above; any other bit is refused before connecting.
def const KNOWN_INTENTS as int init 53608447;

# The gateway protocol version and encoding, appended to every gateway URL.
def const GATEWAY_QUERY as string init "?v=10&encoding=json";

# Discord closes the connection on a sent payload over 4096 bytes.
def const MAX_GATEWAY_SEND as int init 4096;

def const DEFAULT_QUEUE_SIZE as int init 1000;
def const MAX_QUEUE_SIZE as int init 100000;
def const DEFAULT_MAX_PAYLOAD as int init 16777216;
# The websocket module refuses a message over 64 MiB itself.
def const MAX_PAYLOAD as int init 67108864;
def const DEFAULT_MAX_RETRIES as int init 5;
def const DEFAULT_RETRY_DELAY_MS as int init 1000;
def const MAX_RETRY_DELAY_MS as int init 60000;

# How long a new connection may take to send Hello.
def const HELLO_TIMEOUT_MS as int init 30000;

# Frames the reader task has not handed to the driver yet.
def const INBOX_CAPACITY as int init 256;

# Close codes after which Discord says not to reconnect.
def const FATAL_CLOSE_CODES as list of int init [4004, 4010, 4011, 4012, 4013, 4014];

# Close codes that end the session: reconnect with a new Identify.
def const NEW_SESSION_CLOSE_CODES as list of int init [4007, 4009];

# The close code sent on a connection the deck drops to resume: anything but
# 1000 and 1001 keeps the session.
def const RESUME_CLOSE_CODE as int init 4000;

/**
 * How `gatewayWith` connects. Start from `gatewayOptions(intents)`; 0 in a
 * numeric field means its default.
 * @field intents {int} the `INTENT_*` flags ORed together
 * @field url {string} "" to ask Discord (`GET /gateway/bot`), or the wss:// URL to use (ws:// only
 *        to a loopback host), without a query
 * @field queueSize {int} events held for `nextEvent`, 1-100000 (0 = 1000)
 * @field maxPayloadBytes {int} the largest gateway message accepted, up to 67108864 (0 = 16 MiB)
 * @field maxRetries {int} reconnects in a row without a new or resumed session before the gateway
 *        fails (0 = 5)
 * @field retryDelayMs {int} the base delay between reconnects in milliseconds (0 = 1000)
 */
export def struct GatewayOptions {
    intents as int,
    url as string,
    queueSize as int,
    maxPayloadBytes as int,
    maxRetries as int,
    retryDelayMs as int
};

/**
 * A Discord user as the gateway sends it.
 * @field id {string} the user id
 * @field username {string} the user name
 * @field globalName {string} the display name, "" if not set
 * @field bot {bool} whether the user is a bot
 */
export def struct User {
    id as string,
    username as string,
    globalName as string,
    bot as bool
};

/**
 * A message from `MESSAGE_CREATE` or `MESSAGE_UPDATE`. An update may leave
 * fields out; those are empty.
 * @field id {string} the message id
 * @field channelId {string} the channel it is in
 * @field guildId {string} the server, "" in a direct message
 * @field author {User} who sent it (a webhook's name for a webhook message)
 * @field content {string} its text; "" without `INTENT_MESSAGE_CONTENT` unless the bot is
 *        mentioned or it is a direct message
 * @field timestamp {string} when it was sent (ISO 8601)
 * @field editedTimestamp {string} when it was last edited, "" if never
 * @field kind {int} Discord's message type (0 default, 19 reply, ...)
 * @field mentionIds {list of string} the ids of the users it mentions
 * @field raw {string} the event's whole `d` object as JSON text, for fields not decoded here
 */
export def struct GatewayMessage {
    id as string,
    channelId as string,
    guildId as string,
    author as User,
    content as string,
    timestamp as string,
    editedTimestamp as string,
    kind as int,
    mentionIds as list of string,
    raw as string
};

/**
 * A reaction added to or removed from a message.
 * @field userId {string} who reacted
 * @field channelId {string} the channel of the message
 * @field messageId {string} the message
 * @field guildId {string} the server, "" in a direct message
 * @field messageAuthorId {string} the message's author (adds only), "" if not sent
 * @field emojiId {string} a custom emoji's id, "" for a Unicode emoji
 * @field emojiName {string} the emoji (the character, or a custom emoji's name; "" if deleted)
 * @field animated {bool} whether the custom emoji is animated
 * @field burst {bool} whether it is a super reaction
 */
export def struct Reaction {
    userId as string,
    channelId as string,
    messageId as string,
    guildId as string,
    messageAuthorId as string,
    emojiId as string,
    emojiName as string,
    animated as bool,
    burst as bool
};

/**
 * A server member from `GUILD_MEMBER_ADD` or `GUILD_MEMBER_UPDATE`.
 * @field guildId {string} the server
 * @field user {User} the user
 * @field nick {string} the nickname in that server, "" if none
 * @field roles {list of string} the role ids
 * @field joinedAt {string} when they joined (ISO 8601), "" if not sent
 * @field pending {bool} whether they have not passed membership screening yet
 */
export def struct Member {
    guildId as string,
    user as User,
    nick as string,
    roles as list of string,
    joinedAt as string,
    pending as bool
};

/**
 * One gateway event, as `nextEvent` returns it; read it with `match`.
 * `Ready` starts a session (the bot's user, the ids of its servers) and
 * `Resumed` continues one after a reconnect, with the events missed in
 * between replayed before it. `MessageCreate`, `MessageUpdate`,
 * `MessageDelete`, `ReactionAdd`, `ReactionRemove`, `MemberAdd`,
 * `MemberUpdate` and `MemberRemove` carry the decoded event. `Dispatch` is
 * any other event: its name, sequence number and `d` object as JSON text.
 */
export def enum Event {
    Ready{sessionId as string, user as User, guildIds as list of string, applicationId as string},
    Resumed,
    MessageCreate{message as GatewayMessage},
    MessageUpdate{message as GatewayMessage},
    MessageDelete{id as string, channelId as string, guildId as string},
    ReactionAdd{reaction as Reaction},
    ReactionRemove{reaction as Reaction},
    MemberAdd{member as Member},
    MemberUpdate{member as Member},
    MemberRemove{guildId as string, user as User},
    Dispatch{name as string, seq as int, data as string}
};

/**
 * A running gateway connection, from `gateway` or `gatewayWith`. Its fields
 * are the deck's own plumbing: use `nextEvent`, `nextEventTimeout` and
 * `closeGateway`.
 * @field inbox {channel of list of string} requests and received frames for the connection task
 * @field events {channel of Event} events handed to `nextEvent`
 * @field driver {task of null} the task that holds the connection
 */
export def struct Gateway {
    inbox as channel of list of string,
    events as channel of Event,
    driver as task of null
};

# One decoded gateway payload.
def struct GatewayFrame {
    op as int,
    seq as int,
    name as string,
    node as json.Value
};

/**
 * The default `GatewayOptions` for these intents: Discord picks the URL,
 * 1000 queued events, 16 MiB messages, 5 reconnects, 1 s between them.
 * @param intents {int} the `INTENT_*` flags ORed together
 * @return {GatewayOptions} the options
 */
export func gatewayOptions(intents as int) as GatewayOptions {
    return GatewayOptions{
        intents: $intents,
        url: "",
        queueSize: 0,
        maxPayloadBytes: 0,
        maxRetries: 0,
        retryDelayMs: 0
    };
}

/**
 * Connect a bot to the gateway with the default options: asks Discord for
 * the URL, then identifies on a task of its own. Read the events with
 * `nextEvent`; `Ready` comes first.
 * @param c {Client} the bot
 * @param intents {int} the `INTENT_*` flags ORed together
 * @return {Gateway} the running connection
 * @throws {DiscordError} kind "discord" on a malformed token or intents (nothing sent), an API
 *         error of `GET /gateway/bot`, or no session starts left today
 */
export func gateway(c as Client, intents as int) as Gateway {
    return gatewayWith($c, gatewayOptions($intents));
}

/**
 * Connect a bot to the gateway. The connection, its heartbeat and its
 * reconnects run on a task of their own; errors from there surface from
 * `nextEvent`.
 * @param c {Client} the bot
 * @param o {GatewayOptions} the options (`gatewayOptions(intents)` plus changes)
 * @return {Gateway} the running connection
 * @throws {DiscordError} kind "discord" on a malformed token, intents, option or URL (nothing
 *         sent), an API error of `GET /gateway/bot`, or no session starts left today
 */
export func gatewayWith(c as Client, o as GatewayOptions) as Gateway {
    if (not regex.matches(TOKEN_PATTERN, $c.token)) {
        fail("the bot token is empty or malformed");
    }
    def opts as GatewayOptions init checkGatewayOptions($o);
    def url as string init $opts.url;
    if ($url == "") {
        $url = botGatewayUrl($c);
    }
    def target as string init gatewayTarget($url);
    def inbox as channel of list of string init channel.make(INBOX_CAPACITY);
    def events as channel of Event init channel.make($opts.queueSize);
    def token as string init $c.token;
    def driver as task of null init spawn {
        runGateway($token, $opts, $target, $inbox, $events);
    };
    # The program does not wait for the connection at its end; its error
    # reaches the caller through nextEvent.
    task.discard($driver);
    return Gateway{inbox: $inbox, events: $events, driver: $driver};
}

/**
 * The next event, waiting as long as it takes. Events queue up to
 * `GatewayOptions.queueSize` while nobody reads them; one more ends the
 * gateway with kind "limit" once the queued ones are read.
 * @param g {Gateway} the gateway
 * @return {Event} the event
 * @throws {DiscordError} kind "discord" for a close code Discord says not to reconnect after
 *         (`code` is the close code), reconnects run out, or a malformed message
 * @throws {Error} kind "limit" for a full queue or an oversized message, "closed" after
 *         `closeGateway`; "net", "timeout", "closed" as the last failed reconnect left them
 */
export func nextEvent(g as Gateway) as Event {
    return takeEvent($g, -1);
}

/**
 * The next event, waiting at most `timeoutMs` milliseconds (0 polls). A
 * timeout takes nothing: the event that comes later is the next one returned.
 * @param g {Gateway} the gateway
 * @param timeoutMs {int} the longest wait in milliseconds
 * @return {Event} the event
 * @throws {Error} kind "timeout" when none came in time; otherwise as `nextEvent`
 * @throws {DiscordError} kind "discord" as `nextEvent`, or for a negative `timeoutMs`
 */
export func nextEventTimeout(g as Gateway, timeoutMs as int) as Event {
    if ($timeoutMs < 0) {
        fail("the timeout must not be negative, got {$timeoutMs}");
    }
    return takeEvent($g, $timeoutMs);
}

/**
 * Close the connection (close code 1000, which ends the session: the bot
 * goes offline) and stop its task. Events not read yet are dropped. A second
 * call, or one after the gateway failed, does nothing.
 * @param g {Gateway} the gateway
 */
export func closeGateway(g as Gateway) as null {
    try {
        channel.send($g.inbox, ["q"]);
    } catch (e) {
        if ($e.kind != "closed") {
            throw $e;
        }
    }
    try {
        task.wait($g.driver);
    } catch (e) {
        # The gateway's own failure is nextEvent's to report.
        if ($e.kind == "cancelled") {
            throw $e;
        }
    }
}

# takeEvent hands out one event: one delivered for an earlier request first,
# else it asks the connection task for one. A negative timeout waits forever.
func takeEvent(g as Gateway, timeoutMs as int) {
    try {
        try {
            return channel.recvTimeout($g.events, 0);
        } catch (e) {
            if ($e.kind != "timeout") {
                throw $e;
            }
        }
        channel.send($g.inbox, ["w"]);
        if ($timeoutMs < 0) {
            return channel.recv($g.events);
        }
        return channel.recvTimeout($g.events, $timeoutMs);
    } catch (e) {
        if ($e.kind != "closed") {
            throw $e;
        }
    }
    # The connection task has ended: its error, or a plain close.
    try {
        task.wait($g.driver);
    } catch (e) {
        if ($e.kind != "discord") {
            throw $e;
        }
        throw DiscordError{
            kind: "discord",
            message: $e.message,
            status: $e.status,
            code: $e.code,
            closeCode: $e.closeCode,
            retryAfterMs: $e.retryAfterMs,
            global: $e.global,
            bucket: $e.bucket
        };
    }
    throw Error{kind: "closed", message: "discord: the gateway is closed"};
}

# checkGatewayOptions refuses options Discord or the deck cannot work with and
# fills in the defaults.
func checkGatewayOptions(o as GatewayOptions) {
    if ($o.intents < 0 or ($o.intents & KNOWN_INTENTS) != $o.intents) {
        fail("the intents {$o.intents} are not a combination of the INTENT_* flags");
    }
    if ($o.queueSize < 0 or $o.queueSize > MAX_QUEUE_SIZE) {
        fail("queueSize must be 0-{MAX_QUEUE_SIZE}, got {$o.queueSize}");
    }
    if ($o.maxPayloadBytes < 0 or $o.maxPayloadBytes > MAX_PAYLOAD) {
        fail("maxPayloadBytes must be 0-{MAX_PAYLOAD}, got {$o.maxPayloadBytes}");
    }
    if ($o.maxRetries < 0) {
        fail("maxRetries must not be negative, got {$o.maxRetries}");
    }
    if ($o.retryDelayMs < 0 or $o.retryDelayMs > MAX_RETRY_DELAY_MS) {
        fail("retryDelayMs must be 0-{MAX_RETRY_DELAY_MS}, got {$o.retryDelayMs}");
    }
    if ($o.url != "") {
        gatewayTarget($o.url);
    }
    def out as GatewayOptions init $o;
    if ($out.queueSize == 0) {
        $out.queueSize = DEFAULT_QUEUE_SIZE;
    }
    if ($out.maxPayloadBytes == 0) {
        $out.maxPayloadBytes = DEFAULT_MAX_PAYLOAD;
    }
    if ($out.maxRetries == 0) {
        $out.maxRetries = DEFAULT_MAX_RETRIES;
    }
    if ($out.retryDelayMs == 0) {
        $out.retryDelayMs = DEFAULT_RETRY_DELAY_MS;
    }
    return $out;
}

# gatewayTarget checks a gateway URL (wss://, or ws:// to loopback, no query)
# and adds the version and encoding.
func gatewayTarget(url as string) {
    def lower as string init strings.lower($url);
    def rest as string init "";
    if (strings.startsWith($lower, "wss://") and len($lower) > 6) {
        $rest = $url[6..];
    } elseif (strings.startsWith($lower, "ws://") and isLoopback($url[5..])) {
        $rest = $url[5..];
    } else {
        fail("the gateway URL must start with wss:// (ws:// only to a loopback host)");
    }
    if (strings.contains($rest, "?") or strings.contains($rest, "#") or hasControl($rest)) {
        fail("the gateway URL must have no query, fragment or control characters");
    }
    if (not strings.contains($rest, "/")) {
        return $url + "/" + GATEWAY_QUERY;
    }
    return $url + GATEWAY_QUERY;
}

# botGatewayUrl asks Discord where to connect, and refuses to start a session
# when the day's identify budget is spent: going over it resets the token.
func botGatewayUrl(c as Client) {
    def a as Answer init apiCall($c, "GET", "/gateway/bot", "", true, "");
    def url as string init "";
    def remaining as int init 0;
    def resetAfter as int init 0;
    try {
        $url = json.asString($a.node, "/url");
        $remaining = json.asInt($a.node, "/session_start_limit/remaining");
        $resetAfter = json.asInt($a.node, "/session_start_limit/reset_after");
    } catch (e) {
        malformedAnswer($e, $a.status);
    }
    if ($remaining < 1) {
        throw DiscordError{
            kind: "discord",
            message: "discord: no gateway session starts left; the limit resets in " +
                "{$resetAfter} ms",
            status: $a.status,
            code: 0,
            closeCode: 0,
            retryAfterMs: $resetAfter,
            global: false,
            bucket: ""
        };
    }
    return $url;
}

# failGateway throws a DiscordError for something the gateway sent: a
# malformed message (closeCode 0) or a close code.
func failGateway(msg as string, closeCode as int) {
    throw DiscordError{
        kind: "discord",
        message: "discord: gateway: " + $msg,
        status: 0,
        code: 0,
        closeCode: $closeCode,
        retryAfterMs: 0,
        global: false,
        bucket: ""
    };
}

# nowMs is a monotonic-enough clock for the heartbeat, in milliseconds.
func nowMs() {
    return time.milliseconds(time.sub(time.now(), time.PROGRAM_START));
}

# --- the connection task (private) -------------------------------------------
#
# runGateway owns the connection: it is the only writer, holds the session
# (id, resume URL, last sequence number), times the heartbeat, and keeps the
# event queue. Everything reaches it through `inbox` as a list of strings:
#   ["w"]                       nextEvent wants an event
#   ["q"]                       closeGateway
#   ["t", gen, text]            a text message from the reader of connection gen
#   ["c", gen, code, reason]    a close frame
#   ["b", gen]                  a binary message
#   ["x", gen]                  the reader ended (its error is in its task)
# A reader belongs to one connection (gen); what an older one sends is dropped.

# GatewaySession is the connection task's state besides the event queue: the
# session it resumes (id, resume URL, last sequence number), the reconnect
# count, and where the current connection is. phase is "idle" (waiting to
# connect at wakeAt), "hello" (connected, Hello due by wakeAt) or "live"
# (identified or resuming, the next heartbeat due at wakeAt). gen numbers the
# connections, so what an older connection's reader sends is dropped.
def struct GatewaySession {
    sessionId as string,
    resumeUrl as string,
    seq as int,
    failures as int,
    gen as int,
    phase as string,
    wakeAt as int,
    interval as int,
    acked as bool,
    ws as websocket.Conn,
    reader as task of null
};

func runGateway(
    token as string,
    o as GatewayOptions,
    baseUrl as string,
    inbox as channel of list of string,
    events as channel of Event) {
    defer closeInbox($inbox);
    defer closeEvents($events);
    # The events not handed out yet are queue[head..]; the taken front is
    # cut off once it is the larger half, so taking stays O(1) amortised. The
    # queue stays out of the session, which helpers take and return: before
    # Jennifer 0.29.0 that hands over a copy.
    def queue as list of Event init [];
    def head as int init 0;
    def wants as int init 0;
    def s as GatewaySession;
    $s.seq = -1;
    $s.phase = "idle";
    $s.acked = true;
    while (true) { # lint-disable: L105
        try {
            if ($s.phase == "idle" and nowMs() >= $s.wakeAt) {
                $s = connectGateway($s, $baseUrl, $inbox, $o.maxPayloadBytes);
            }
            def msg as list of string init awaitInbox($inbox, $s.wakeAt);
            if (len($msg) == 0) {
                $s = gatewayTick($s);
                continue;
            }
            if ($msg[0] == "q") {
                gatewayQuit($s);
                return;
            }
            if ($msg[0] == "w" and len($queue) > $head) {
                channel.send($events, $queue[$head]);
                $head = $head + 1;
                if ($head * 2 >= len($queue)) {
                    $queue = $queue[$head..];
                    $head = 0;
                }
                continue;
            }
            if ($msg[0] == "w" and $wants < $o.queueSize) {
                $wants = $wants + 1;
                continue;
            }
            if ($msg[0] == "w") {
                continue;
            }
            if ($s.phase == "idle" or $msg[1] != convert.toString($s.gen)) {
                continue;
            }
            def f as GatewayFrame init gatewayFrameOf($s, $msg);
            if ($f.op != 0) {
                $s = gatewayControl($s, $token, $o, $f);
                continue;
            }
            $s = gatewayDispatched($s, $f);
            def ev as Event init decodeEvent($f.name, $f.seq, $f.node);
            if ($wants > 0) {
                channel.send($events, $ev);
                $wants = $wants - 1;
            } elseif (len($queue) - $head >= $o.queueSize) {
                throw Error{
                    kind: "limit",
                    message: "discord: gateway: the event queue is full ({$o.queueSize} events)"
                };
            } else {
                $queue[] = $ev;
            }
        } catch (e) {
            def again as bool init lists.contains(RETRY_KINDS, $e.kind);
            if ($e.kind == "discord") {
                def d as DiscordError init $e;
                $again = closeRetryable($d.closeCode);
                $s = afterClose($s, $d.closeCode);
            }
            if ($again) {
                $s.failures = $s.failures + 1;
                $again = $s.failures <= $o.maxRetries;
            }
            $s = gatewayDown($s, $again, $o.retryDelayMs);
            if (not $again) {
                # Hand out what was queued before the failure, then fail.
                drainEvents($queue[$head..], $wants, $inbox, $events);
                throw $e;
            }
        }
    }
}

# gatewayQuit ends the session for closeGateway: close 1000 on an open
# connection.
func gatewayQuit(s as GatewaySession) {
    if ($s.phase != "idle") {
        dropConnection($s.ws, $s.reader, 1000);
    }
}

# afterClose forgets the session when Discord closed with a code that asks
# for a new one (4007, 4009); the next connection identifies again.
func afterClose(s as GatewaySession, closeCode as int) {
    if (lists.contains(NEW_SESSION_CLOSE_CODES, $closeCode)) {
        $s.sessionId = "";
        $s.seq = -1;
    }
    return $s;
}

# connectGateway opens connection gen + 1: to the resume URL when there is a
# session, else to the first URL, with a reader task of its own. The reader
# blocks in receive with no deadline (the heartbeat notices a dead peer); the
# session's copy of the connection keeps the write deadline.
func connectGateway(
    s as GatewaySession,
    baseUrl as string,
    inbox as channel of list of string,
    cap as int) {
    $s.gen = $s.gen + 1;
    def url as string init $baseUrl;
    if ($s.sessionId != "") {
        $url = $s.resumeUrl;
    }
    $s.ws = websocket.connect($url);
    def readerConn as websocket.Conn init $s.ws;
    $readerConn.timeoutMs = math.MAX_INT; # the gateway reader waits for events: no deadline
    def readerGen as string init convert.toString($s.gen);
    $s.reader = spawn {
        readGateway($readerConn, $inbox, $readerGen, $cap);
    };
    task.discard($s.reader);
    $s.phase = "hello";
    $s.acked = true;
    $s.wakeAt = nowMs() + HELLO_TIMEOUT_MS;
    return $s;
}

# awaitInbox waits for the next inbox message until wakeAt; [] when the time
# came first.
func awaitInbox(inbox as channel of list of string, wakeAt as int) {
    def wait as int init $wakeAt - nowMs();
    if ($wait < 0) {
        $wait = 0;
    }
    try {
        return channel.recvTimeout($inbox, $wait);
    } catch (e) {
        if ($e.kind != "timeout") {
            throw $e;
        }
    }
    return [];
}

# gatewayTick is wakeAt passing on a connection: no Hello in time, or the
# heartbeat due. A heartbeat not acknowledged by the next one is a zombie
# connection: it is dropped and resumed.
func gatewayTick(s as GatewaySession) {
    if ($s.phase == "hello") {
        throw Error{
            kind: "timeout",
            message: "discord: gateway: no Hello within {HELLO_TIMEOUT_MS} ms"
        };
    }
    if ($s.phase == "live") {
        if (not $s.acked) {
            throw Error{
                kind: "timeout",
                message: "discord: gateway: no heartbeat ACK within {$s.interval} ms"
            };
        }
        sendGateway($s.ws, heartbeatPayload($s.seq));
        $s.acked = false;
        $s.wakeAt = nowMs() + $s.interval;
    }
    return $s;
}

# gatewayFrameOf turns a reader's message for the current connection into a
# frame: a close frame, a binary message or a reader that stopped end the
# connection (the catch in runGateway decides whether to reconnect).
func gatewayFrameOf(s as GatewaySession, msg as list of string) {
    def tag as string init $msg[0];
    if ($tag == "c") {
        def code as int init convert.toInt($msg[2]);
        failGateway("closed with {$code} " + closeMeaning($code) + reasonText($msg[3]), $code);
    }
    if ($tag == "b") {
        failGateway("a binary message (no compression or ETF was asked for)", 0);
    }
    if ($tag == "x") {
        # The reader stopped without a close frame: rethrow its error.
        task.wait($s.reader);
        throw Error{kind: "closed", message: "discord: gateway: the connection ended"};
    }
    return parseGatewayFrame($msg[2]);
}

# gatewayDispatched records a dispatch (op 0): its sequence number, and the
# session READY starts; READY and RESUMED end a run of failures.
func gatewayDispatched(s as GatewaySession, f as GatewayFrame) {
    $s.seq = $f.seq;
    if ($f.name == "READY") {
        $s.sessionId = readyString($f.node, "/d/session_id");
        $s.resumeUrl = resumeTarget(readyString($f.node, "/d/resume_gateway_url"));
        $s.failures = 0;
    } elseif ($f.name == "RESUMED") {
        $s.failures = 0;
    }
    return $s;
}

# gatewayControl answers every opcode but a dispatch: Heartbeat (1),
# Reconnect (7), Invalid Session (9), Hello (10) and Heartbeat ACK (11).
func gatewayControl(s as GatewaySession, token as string, o as GatewayOptions, f as GatewayFrame) {
    if ($f.op == 1) {
        sendGateway($s.ws, heartbeatPayload($s.seq));
    } elseif ($f.op == 7 or $f.op == 9) {
        # Both count as a failure until a session is ready again.
        $s.failures = $s.failures + 1;
        if ($s.failures > $o.maxRetries) {
            failGateway("{$s.failures} reconnects without a session", 0);
        }
        def resumable as bool init true;
        if ($f.op == 9) {
            $resumable = invalidSessionResumable($f.node);
        }
        dropConnection($s.ws, $s.reader, RESUME_CLOSE_CODE);
        $s.phase = "idle";
        if ($resumable) {
            $s.wakeAt = nowMs() + retryDelay($s.failures, $s.sessionId != "", $o.retryDelayMs);
        } else {
            $s.sessionId = "";
            $s.seq = -1;
            # A new Identify after an invalid session waits 1 to 5 base
            # delays, as Discord's identify limit asks.
            $s.wakeAt = nowMs() + $o.retryDelayMs +
                math.floor(math.rand() * 4.0 * convert.toFloat($o.retryDelayMs));
        }
    } elseif ($f.op == 10) {
        if ($s.phase != "hello") {
            failGateway("a second Hello on one connection", 0);
        }
        $s.interval = helloInterval($f.node);
        $s.phase = "live";
        $s.acked = true;
        # The first heartbeat after a random part of the interval, so
        # reconnecting clients do not beat in step.
        $s.wakeAt = nowMs() + math.floor(math.rand() * convert.toFloat($s.interval));
        if ($s.sessionId != "") {
            sendGateway($s.ws, resumePayload($token, $s.sessionId, $s.seq));
        } else {
            sendGateway($s.ws, identifyPayload($token, $o.intents));
        }
    } elseif ($f.op == 11) {
        $s.acked = true;
    } else {
        failGateway("unknown opcode {$f.op}", 0);
    }
    return $s;
}

# gatewayDown takes the connection down after a failure: giving up ends the
# session (1000), a reconnect keeps it (RESUME_CLOSE_CODE) and waits its
# retry delay.
func gatewayDown(s as GatewaySession, again as bool, retryDelayMs as int) {
    if ($s.phase != "idle") {
        def code as int init 1000;
        if ($again) {
            $code = RESUME_CLOSE_CODE;
        }
        dropConnection($s.ws, $s.reader, $code);
        $s.phase = "idle";
    }
    if ($again) {
        $s.wakeAt = nowMs() + retryDelay($s.failures, $s.sessionId != "", $retryDelayMs);
    }
    return $s;
}

# Failure kinds a reconnect may cure: a dropped or stalled connection.
def const RETRY_KINDS as list of string init ["net", "timeout", "closed", "websocket"];

# closeRetryable reports whether Discord allows a reconnect after a close code.
func closeRetryable(code as int) {
    return $code >= 1000 and not lists.contains(FATAL_CLOSE_CODES, $code);
}

# retryDelay is the wait before reconnect attempt `failures`: none for the
# first resume, then the base delay doubling up to a minute.
func retryDelay(failures as int, resumable as bool, base as int) {
    if ($failures <= 1 and $resumable) {
        return 0;
    }
    def d as int init $base;
    def n as int init 1;
    while ($n < $failures and $d < MAX_RETRY_DELAY_MS) {
        $d = $d * 2;
        $n = $n + 1;
    }
    return math.min($d, MAX_RETRY_DELAY_MS);
}

# drainEvents delivers the queued events to the nextEvent calls still to come
# and returns once none is left, or on closeGateway.
func drainEvents(
    queue as list of Event,
    wants as int,
    inbox as channel of list of string,
    events as channel of Event) {
    def at as int init 0;
    def w as int init $wants;
    while ($at < len($queue)) {
        if ($w > 0) {
            channel.send($events, $queue[$at]);
            $at = $at + 1;
            $w = $w - 1;
        } else {
            def msg as list of string init channel.recv($inbox);
            if ($msg[0] == "w") {
                $w = $w + 1;
            } elseif ($msg[0] == "q") {
                return;
            }
        }
    }
}

# dropConnection sends a close frame with `code` and shuts the socket; the
# reader then ends on its own.
func dropConnection(ws as websocket.Conn, reader as task of null, code as int) {
    try {
        net.writeBytes($ws.socket, closeFrame($code));
    } catch (e) { # lint-disable: L103
        # the peer is gone already
    }
    try {
        net.close($ws.socket);
    } catch (e) { # lint-disable: L103
        # closed already
    }
    task.cancel($reader);
}

# closeFrame is a masked client close frame carrying a status code
# (RFC 6455 5.5.1); the websocket module's close sends none.
func closeFrame(code as int) {
    def mask as bytes init crypto.randBytes(4);
    def payload as bytes;
    $payload[] = ($code >> 8) & 0xff;
    $payload[] = $code & 0xff;
    def head as bytes;
    $head[] = 0x88;
    $head[] = 0x82;
    return binary.join([$head, $mask, binary.bitXor($payload, $mask)]);
}

func closeInbox(ch as channel of list of string) {
    try {
        channel.close($ch);
    } catch (e) { # lint-disable: L103
        # closed already
    }
}

func closeEvents(ch as channel of Event) {
    try {
        channel.close($ch);
    } catch (e) { # lint-disable: L103
        # closed already
    }
}

# readGateway is the reader task of one connection: it hands every message
# to the driver, stops at a close frame or a binary message, and on any error
# ends with it (the driver collects it with task.wait).
func readGateway(
    ws as websocket.Conn,
    inbox as channel of list of string,
    gen as string,
    maxBytes as int) {
    defer postReaderEnd($inbox, $gen);
    while (true) { # lint-disable: L105
        def m as websocket.Message init websocket.receive($ws);
        if (len($m.data) > $maxBytes) {
            throw Error{
                kind: "limit",
                message: "discord: gateway: a message of {len($m.data)} bytes is over the " +
                    "{$maxBytes}-byte limit"
            };
        }
        if ($m.kind == "text") {
            channel.send($inbox, ["t", $gen, $m.text]);
        } elseif ($m.kind == "close") {
            def code as int init 1005;
            def reason as string init "";
            if (len($m.data) >= 2) {
                $code = binary.readUint("be", $m.data, 0, 2);
                try {
                    $reason = encoding.decode("utf-8", $m.data[2..]);
                } catch (e) { # lint-disable: L103
                    # an undecodable reason is left out
                }
            }
            channel.send($inbox, ["c", $gen, convert.toString($code), $reason]);
            return;
        } elseif ($m.kind == "binary") {
            channel.send($inbox, ["b", $gen]);
            return;
        }
    }
}

func postReaderEnd(inbox as channel of list of string, gen as string) {
    try {
        channel.send($inbox, ["x", $gen]);
    } catch (e) { # lint-disable: L103
        # the driver has ended
    }
}

# sendGateway sends one payload, refusing what Discord would close the
# connection for.
func sendGateway(ws as websocket.Conn, payload as string) {
    def n as int init encoding.lenBytes($payload);
    if ($n > MAX_GATEWAY_SEND) {
        fail("a gateway payload is at most {MAX_GATEWAY_SEND} bytes, got {$n}");
    }
    websocket.send($ws, $payload);
}

func heartbeatPayload(seq as int) {
    if ($seq < 0) {
        return '{"op":1,"d":null}';
    }
    return "\{\"op\":1,\"d\":{$seq}\}";
}

func identifyPayload(token as string, intents as int) {
    return "\{\"op\":2,\"d\":\{\"token\":" + json.encode($token) + ",\"intents\":{$intents}," +
        "\"properties\":\{\"os\":" + json.encode(os.PLATFORM) +
        ",\"browser\":\"deckyard-discord\",\"device\":\"deckyard-discord\"\}\}\}";
}

func resumePayload(token as string, sessionId as string, seq as int) {
    return "\{\"op\":6,\"d\":\{\"token\":" + json.encode($token) + ",\"session_id\":" +
        json.encode($sessionId) + ",\"seq\":{$seq}\}\}";
}

# closeMeaning names a gateway close code, as Discord documents it.
func closeMeaning(code as int) {
    def names as map of int to string init {
        4000: "unknown error",
        4001: "unknown opcode",
        4002: "decode error",
        4003: "not authenticated",
        4004: "authentication failed",
        4005: "already authenticated",
        4007: "invalid seq",
        4008: "rate limited",
        4009: "session timed out",
        4010: "invalid shard",
        4011: "sharding required",
        4012: "invalid API version",
        4013: "invalid intents",
        4014: "disallowed intents"
    };
    if (maps.has($names, $code)) {
        return "(" + $names[$code] + ")";
    }
    return "";
}

func reasonText(reason as string) {
    if ($reason == "") {
        return "";
    }
    return ": " + $reason;
}

# parseGatewayFrame decodes one gateway payload and checks its envelope.
func parseGatewayFrame(text as string) {
    def node as json.Value;
    try {
        $node = json.decode($text);
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        failGateway("a message is not JSON", 0);
    }
    if (json.typeOf($node, "") != "map" or json.typeOf($node, "/op") != "int") {
        failGateway("a message has no integer op", 0);
    }
    def f as GatewayFrame init GatewayFrame{
        op: gatewayInt($node, "/op"),
        seq: -1,
        name: "",
        node: $node
    };
    if ($f.op == 0) {
        if (json.typeOf($node, "/s") != "int" or json.typeOf($node, "/t") != "string" or
            not json.has($node, "/d")) {
            failGateway("a dispatch without an integer s, a string t and d", 0);
        }
        $f.seq = gatewayInt($node, "/s");
        $f.name = json.asString($node, "/t");
        if ($f.seq < 0) {
            failGateway("a dispatch with a negative sequence number", 0);
        }
    }
    return $f;
}

# gatewayInt reads an integer whose type was checked; one past 64 bits is a
# malformed message.
func gatewayInt(node as json.Value, ptr as string) {
    try {
        return json.asInt($node, $ptr);
    } catch (e) {
        failGateway("a message whose " + $ptr[1..] + " is past 64 bits", 0);
    }
}

func helloInterval(node as json.Value) {
    if (json.typeOf($node, "/d/heartbeat_interval") != "int") {
        failGateway("a Hello without an integer heartbeat_interval", 0);
    }
    def ms as int init gatewayInt($node, "/d/heartbeat_interval");
    if ($ms < 1 or $ms > 3600000) {
        failGateway("a Hello with a heartbeat_interval of {$ms} ms", 0);
    }
    return $ms;
}

func invalidSessionResumable(node as json.Value) {
    if (json.typeOf($node, "/d") != "bool") {
        failGateway("an Invalid Session whose d is not a boolean", 0);
    }
    return json.asBool($node, "/d");
}

func readyString(node as json.Value, ptr as string) {
    if (json.typeOf($node, $ptr) != "string" or json.asString($node, $ptr) == "") {
        failGateway("a READY without " + $ptr[3..], 0);
    }
    return json.asString($node, $ptr);
}

# resumeTarget checks READY's resume_gateway_url like any gateway URL: the
# token goes there.
func resumeTarget(url as string) {
    try {
        return gatewayTarget($url);
    } catch (e) {
        failGateway("READY's resume_gateway_url is not a wss:// URL", 0);
    }
}

# --- event decoding (private) ------------------------------------------------

# decodeEvent turns a dispatch into its Event; any other name is a Dispatch.
func decodeEvent(name as string, seq as int, node as json.Value) {
    try {
        if ($name == "READY") {
            def guildIds as list of string init [];
            for (def i in 0..json.length($node, "/d/guilds")) {
                $guildIds[] = json.asString($node, "/d/guilds/{$i}/id");
            }
            return Event.Ready{
                sessionId: json.asString($node, "/d/session_id"),
                user: decodeUser($node, "/d/user"),
                guildIds: $guildIds,
                applicationId: optString($node, "/d/application/id")
            };
        }
        if ($name == "RESUMED") {
            return Event.Resumed;
        }
        if ($name == "MESSAGE_CREATE") {
            return Event.MessageCreate{message: decodeMessage($node, true)};
        }
        if ($name == "MESSAGE_UPDATE") {
            return Event.MessageUpdate{message: decodeMessage($node, false)};
        }
        if ($name == "MESSAGE_DELETE") {
            return Event.MessageDelete{
                id: json.asString($node, "/d/id"),
                channelId: json.asString($node, "/d/channel_id"),
                guildId: optString($node, "/d/guild_id")
            };
        }
        if ($name == "MESSAGE_REACTION_ADD") {
            return Event.ReactionAdd{reaction: decodeReaction($node)};
        }
        if ($name == "MESSAGE_REACTION_REMOVE") {
            return Event.ReactionRemove{reaction: decodeReaction($node)};
        }
        if ($name == "GUILD_MEMBER_ADD") {
            return Event.MemberAdd{member: decodeMember($node)};
        }
        if ($name == "GUILD_MEMBER_UPDATE") {
            return Event.MemberUpdate{member: decodeMember($node)};
        }
        if ($name == "GUILD_MEMBER_REMOVE") {
            return Event.MemberRemove{
                guildId: json.asString($node, "/d/guild_id"),
                user: decodeUser($node, "/d/user")
            };
        }
        return Event.Dispatch{name: $name, seq: $seq, data: json.encode(json.get($node, "/d"))};
    } catch (e) {
        if ($e.kind == "discord" or $e.kind == "limit") {
            throw $e;
        }
        failGateway("malformed {$name}: " + $e.message, 0);
    }
}

func decodeUser(node as json.Value, ptr as string) {
    def u as User;
    $u.id = json.asString($node, $ptr + "/id");
    $u.username = json.asString($node, $ptr + "/username");
    $u.globalName = nullableString($node, $ptr + "/global_name");
    if (json.has($node, $ptr + "/bot")) {
        $u.bot = json.asBool($node, $ptr + "/bot");
    }
    return $u;
}

# decodeMessage reads a message; `full` (a create) requires the fields
# Discord always sends, an update only the id and channel.
func decodeMessage(node as json.Value, full as bool) {
    def m as GatewayMessage;
    $m.id = json.asString($node, "/d/id");
    $m.channelId = json.asString($node, "/d/channel_id");
    $m.guildId = optString($node, "/d/guild_id");
    if ($full or json.has($node, "/d/author")) {
        $m.author = decodeUser($node, "/d/author");
    }
    if ($full or json.has($node, "/d/content")) {
        $m.content = json.asString($node, "/d/content");
    }
    if ($full or json.has($node, "/d/timestamp")) {
        $m.timestamp = json.asString($node, "/d/timestamp");
    }
    $m.editedTimestamp = nullableString($node, "/d/edited_timestamp");
    if ($full or json.has($node, "/d/type")) {
        $m.kind = json.asInt($node, "/d/type");
    }
    if ($full or json.has($node, "/d/mentions")) {
        for (def i in 0..json.length($node, "/d/mentions")) {
            $m.mentionIds[] = json.asString($node, "/d/mentions/{$i}/id");
        }
    }
    $m.raw = json.encode(json.get($node, "/d"));
    return $m;
}

func decodeReaction(node as json.Value) {
    def r as Reaction;
    $r.userId = json.asString($node, "/d/user_id");
    $r.channelId = json.asString($node, "/d/channel_id");
    $r.messageId = json.asString($node, "/d/message_id");
    $r.guildId = optString($node, "/d/guild_id");
    $r.messageAuthorId = optString($node, "/d/message_author_id");
    if (json.typeOf($node, "/d/emoji") != "map") {
        failGateway("a reaction without an emoji", 0);
    }
    $r.emojiId = nullableString($node, "/d/emoji/id");
    $r.emojiName = nullableString($node, "/d/emoji/name");
    if (json.has($node, "/d/emoji/animated")) {
        $r.animated = json.asBool($node, "/d/emoji/animated");
    }
    if (json.has($node, "/d/burst")) {
        $r.burst = json.asBool($node, "/d/burst");
    }
    return $r;
}

func decodeMember(node as json.Value) {
    def m as Member;
    $m.guildId = json.asString($node, "/d/guild_id");
    $m.user = decodeUser($node, "/d/user");
    $m.nick = nullableString($node, "/d/nick");
    $m.roles = json.asStrings($node, "/d/roles");
    $m.joinedAt = nullableString($node, "/d/joined_at");
    if (json.has($node, "/d/pending")) {
        $m.pending = json.asBool($node, "/d/pending");
    }
    return $m;
}

# nullableString reads a string that may be absent or null ("" then).
func nullableString(node as json.Value, ptr as string) {
    def t as string init json.typeOf($node, $ptr);
    if ($t == "missing" or $t == "null") {
        return "";
    }
    return json.asString($node, $ptr);
}
