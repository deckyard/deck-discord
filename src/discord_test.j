# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * White-box tests for discord: jennifer test src/discord_test.j
 *
 * The payload rendering is tested directly. The sends go to an `httpd` server
 * on a loopback port, which answers one request like a Discord webhook does
 * and hands back what it received. The gateway runs against a fake gateway
 * on a loopback socket (`fakeGateway`) that plays a script of steps and
 * reports what the client sent.
 */
use encoding;
use httpd;
use maps;
use crypto;
use convert;
use strings;
use time;
use task;
use testing;
use hash;
use channel;
use json;
use os;

/** One request as the fake webhook saw it. */
def struct Seen {
    method as string,
    path as string,
    contentType as string,
    body as string
};

/**
 * Answer one request: 204 on `/webhook`, like Discord, else 404 with
 * Discord's unknown-webhook error.
 *
 * @param srv {httpd.Server} the listening server
 * @return {Seen} the request
 */
func answerOne(srv as httpd.Server) {
    def req as httpd.Request init httpd.accept($srv);
    def seen as Seen init Seen{
        method: httpd.method($req),
        path: httpd.path($req),
        contentType: httpd.header($req, "Content-Type"),
        body: encoding.decode("utf-8", httpd.body($req))
    };
    if ($seen.path == "/webhook") {
        httpd.respond($req, 204, "");
    } else {
        httpd.respond($req, 404, '{"message": "Unknown Webhook", "code": 10015}');
    }
    return $seen;
}

func testRenderContentOnly() {
    def m as Message init content(message(), "deploy done");
    testing.assertEqual(render($m), '{"content":"deploy done"}');
}

func testRenderEmpty() {
    testing.assertEqual(render(message()), '{}');
}

func testEmbed() {
    def m as Message init embed(message(), "Deploy", "build 1234 live", 3066993);
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"Deploy","description":"build 1234 live","color":3066993}]}');
}

func testContentAndEmbed() {
    def m as Message init embed(content(message(), "heads up"), "T", "D", 255);
    testing.assertEqual(
        render($m),
        '{"content":"heads up","embeds":[{"title":"T","description":"D","color":255}]}');
}

func testEmbedEscaping() {
    def m as Message init embed(message(), "a \"q\"", "line\nnl", 0);
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"a \"q\"","description":"line\nnl","color":0}]}');
}

func testMultipleEmbeds() {
    def m as Message init embed(embed(message(), "A", "a", 1), "B", "b", 2);
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"A","description":"a","color":1},{"title":"B","description":"b",' +
            '"color":2}]}');
}

func testEmbedField() {
    def m as Message init embedField(embed(message(), "T", "D", 1), "CPU", "80%", true);
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"T","description":"D","color":1,"fields":[{"name":"CPU",' +
            '"value":"80%","inline":true}]}]}');
}

func testEmbedFieldMultiple() {
    def m as Message init embedField(
        embedField(embed(message(), "T", "D", 1), "a", "1", true),
        "b",
        "2",
        false);
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"T","description":"D","color":1,"fields":[{"name":"a","value":"1",' +
            '"inline":true},{"name":"b","value":"2","inline":false}]}]}');
}

func testEmbedFooter() {
    def m as Message init embedFooter(embed(message(), "T", "D", 1), "ci bot");
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"T","description":"D","color":1,"footer":{"text":"ci bot"}}]}');
}

func testEmbedAuthor() {
    def m as Message init embedAuthor(embed(message(), "T", "D", 1), "deploybot");
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"T","description":"D","color":1,"author":{"name":"deploybot"}}]}');
}

func testEmbedFieldFooterAuthorOrder() {
    def m as Message init embed(message(), "T", "D", 1);
    $m = embedField($m, "k", "v", false);
    $m = embedFooter($m, "foot");
    $m = embedAuthor($m, "auth");
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"T","description":"D","color":1,"fields":[{"name":"k","value":"v",' +
            '"inline":false}],"footer":{"text":"foot"},"author":{"name":"auth"}}]}');
}

func testUsernameAvatar() {
    def m as Message init avatar(username(content(message(), "hi"), "bot"), "https://x/y.png");
    testing.assertEqual(
        render($m),
        '{"username":"bot","avatar_url":"https://x/y.png","content":"hi"}');
}

func testUsernameWithEmbed() {
    def m as Message init username(embed(message(), "T", "D", 1), "releaser");
    testing.assertEqual(
        render($m),
        '{"username":"releaser","embeds":[{"title":"T","description":"D","color":1}]}');
}

func testEmbedFieldEscaping() {
    def m as Message init embedField(embed(message(), "T", "D", 0), "a \"q\"", "line\nnl", true);
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"T","description":"D","color":0,"fields":[{"name":"a \"q\"",' +
            '"value":"line\nnl","inline":true}]}]}');
}

# fieldNoEmbed drives embedField on a message with no embed, which must throw.
func fieldNoEmbed() {
    embedField(message(), "k", "v", true);
}

func testEmbedFieldNoEmbedThrows() {
    testing.assertThrows("fieldNoEmbed", "discord");
}

func testSendPostsTheContent() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of Seen init spawn {
        return answerOne($srv);
    };
    def r as http.Response init send("http://" + httpd.address($srv) + "/webhook", "hello");
    def seen as Seen init task.wait($t);
    testing.assertEqual($r.status, 204);
    testing.assertEqual($seen.method, "POST");
    testing.assertEqual($seen.contentType, "application/json");
    testing.assertEqual($seen.body, '{"content":"hello"}');
}

func testSendMessagePostsTheRenderedPayload() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of Seen init spawn {
        return answerOne($srv);
    };
    def m as Message init embed(content(message(), "heads up"), "Deploy", "live", 3066993);
    def r as http.Response init sendMessage("http://" + httpd.address($srv) + "/webhook", $m);
    def seen as Seen init task.wait($t);
    testing.assertEqual($r.status, 204);
    testing.assertEqual(
        $seen.body,
        '{"content":"heads up","embeds":[{"title":"Deploy","description":"live",' +
            '"color":3066993}]}');
}

func testUnknownWebhookIsAResponse() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of Seen init spawn {
        return answerOne($srv);
    };
    def r as http.Response init send("http://" + httpd.address($srv) + "/gone", "hello");
    task.wait($t);
    testing.assertEqual($r.status, 404);
}

func testNoMentions() {
    def m as Message init noMentions(content(message(), "@everyone <@&123> hi"));
    testing.assertEqual(
        render($m),
        '{"content":"@everyone \u003c@\u0026123\u003e hi","allowed_mentions":{"parse":[]}}');
}

func badColour() {
    embed(message(), "t", "d", 16777216);
}

func negativeColour() {
    embed(message(), "t", "d", -1);
}

func testEmbedColourRange() {
    testing.assertThrows("badColour", "discord");
    testing.assertThrows("negativeColour", "discord");
    testing.assertEqual(len(embed(message(), "t", "d", 16777215).embeds), 1);
    testing.assertEqual(len(embed(message(), "t", "d", 0).embeds), 1);
}

func testWebhookMustBeHttps() {
    for (def url in [
        "discord.com/api/webhooks/1/x",
        "http://discord.com/api/webhooks/1/x",
        "htps://discord.com/api/webhooks/1/x",
        "http://localhost.example.com/x",
        "http://127.0.0.1@evil.example/x",
        ""
    ]) {
        testing.assertThrowsArgs("checkWebhook", [$url], "discord");
    }
}

func testWebhookAcceptsHttpsAndLoopback() {
    for (def url in [
        "https://discord.com/api/webhooks/1/x",
        "HTTPS://discord.com/api/webhooks/1/x",
        "http://127.0.0.1:8080/webhook",
        "http://localhost/webhook",
        "http://[::1]:9/webhook"
    ]) {
        checkWebhook($url);
    }
}

func testSendRefusesPlainHttpBeforeSending() {
    testing.assertThrowsArgs("send", ["http://discord.com/api/webhooks/1/x", "x"], "discord");
}

# --- bots ----------------------------------------------------------------

def const BOT_TOKEN as string init "MTIz.bot-token_x";
def const APP as string init "1000000000000000001";
def const NOW as int init 1764600000;

/** One request as the fake API saw it, with the headers the deck sets. */
def struct ApiSeen {
    method as string,
    path as string,
    auth as string,
    agent as string,
    body as string
};

/**
 * Answer one request with `status`, a JSON `reply` and extra headers.
 */
func answerApi(
    srv as httpd.Server,
    status as int,
    reply as string,
    headers as map of string to string) {
    def req as httpd.Request init httpd.accept($srv);
    def seen as ApiSeen init ApiSeen{
        method: httpd.method($req),
        path: httpd.path($req),
        auth: httpd.header($req, "Authorization"),
        agent: httpd.header($req, "User-Agent"),
        body: encoding.decode("utf-8", httpd.body($req))
    };
    for (def k in maps.keys($headers)) {
        httpd.setHeader($req, $k, $headers[$k]);
    }
    httpd.setHeader($req, "Content-Type", "application/json");
    httpd.respond($req, $status, $reply);
    return $seen;
}

func localBot(srv as httpd.Server) {
    return botWith(BOT_TOKEN, "http://" + httpd.address($srv) + "/api/v10");
}

def const SENT as string init '{"id":"2000000000000000002","channel_id":"3000000000000000003",' +
    '"content":"hi"}';

func testCreateMessageAsTheBot() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 200, SENT, {});
    };
    def m as Message init buttonRow(
        content(message(), "hi"),
        [button("Ack", "ack:1"), linkButton("Docs", "https://example.org")]);
    def sent as SentMessage init createMessage(localBot($srv), "3000000000000000003", $m);
    def seen as ApiSeen init task.wait($t);
    testing.assertEqual($seen.method, "POST");
    testing.assertEqual($seen.path, "/api/v10/channels/3000000000000000003/messages");
    testing.assertEqual($seen.auth, "Bot " + BOT_TOKEN);
    testing.assertTrue(strings.startsWith(
        $seen.agent,
        "DiscordBot (https://github.com/deckyard/deck-discord, "));
    testing.assertEqual(
        $seen.body,
        '{"content":"hi","components":[{"type":1,"components":[' +
            '{"type":2,"style":1,"label":"Ack","custom_id":"ack:1"},' +
            '{"type":2,"style":5,"label":"Docs","url":"https://example.org"}]}]}');
    testing.assertEqual($sent.id, "2000000000000000002");
    testing.assertEqual($sent.channelId, "3000000000000000003");
}

func testEditMessageAndGuildCommands() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 200, SENT, {});
    };
    editMessage(
        localBot($srv),
        "3000000000000000003",
        "2000000000000000002",
        content(message(), "edited"));
    def seen as ApiSeen init task.wait($t);
    testing.assertEqual($seen.method, "PATCH");
    testing.assertEqual(
        $seen.path,
        "/api/v10/channels/3000000000000000003/messages/2000000000000000002");

    def srv2 as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv2);
    def t2 as task of ApiSeen init spawn {
        return answerApi($srv2, 200, '[{"id":"1"},{"id":"2"}]', {});
    };
    def roll as SlashCommand init withOption(
        slashCommand("roll", "Roll dice"),
        "dice",
        "Like 2d6",
        "string",
        true);
    def n as int init setGuildCommands(
        localBot($srv2),
        APP,
        "4000000000000000004",
        [$roll, slashCommand("ping", "Is it up?")]);
    def seen2 as ApiSeen init task.wait($t2);
    testing.assertEqual($n, 2);
    testing.assertEqual($seen2.method, "PUT");
    testing.assertEqual(
        $seen2.path,
        "/api/v10/applications/" + APP + "/guilds/4000000000000000004/commands");
    testing.assertEqual(
        $seen2.body,
        '[{"type":1,"name":"roll","description":"Roll dice","options":[' +
            '{"name":"dice","description":"Like 2d6","type":3,"required":true}]},' +
            '{"type":1,"name":"ping","description":"Is it up?","options":[]}]');
}

# Follow-ups use the interaction token in the path, never the bot token.
func testFollowUpUsesTheInteractionToken() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 200, SENT, {});
    };
    editReply(localBot($srv), APP, "aW50ZXJhY3Rpb24.tok", content(message(), "done"));
    def seen as ApiSeen init task.wait($t);
    testing.assertEqual(
        $seen.path,
        "/api/v10/webhooks/" + APP + "/aW50ZXJhY3Rpb24.tok/messages/@original");
    testing.assertEqual($seen.auth, "");
}

# A 429 is one DiscordError carrying the wait, scope and bucket.
func testRateLimitIsADiscordError() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        return answerApi(
            $srv,
            429,
            '{"message":"You are being rate limited.","retry_after":0.25,"global":false,"code":0}',
            {"X-RateLimit-Bucket": "abcd1234"});
    };
    def got as DiscordError;
    try {
        createMessage(localBot($srv), "3000000000000000003", content(message(), "hi"));
    } catch (e) {
        $got = $e;
    }
    task.wait($t);
    testing.assertEqual($got.kind, "discord");
    testing.assertEqual($got.status, 429);
    testing.assertEqual($got.retryAfterMs, 250);
    testing.assertFalse($got.global);
    testing.assertEqual($got.bucket, "abcd1234");
    testing.assertEqual($got.message, "discord: You are being rate limited.");
    testing.assertTrue(waitForRetry($got, 1000));
    testing.assertFalse(waitForRetry($got, 100));
}

func testApiErrorCarriesDiscordsCode() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 403, '{"message":"Missing Permissions","code":50013}', {});
    };
    def got as DiscordError;
    try {
        createMessage(localBot($srv), "3000000000000000003", content(message(), "hi"));
    } catch (e) {
        $got = $e;
    }
    task.wait($t);
    testing.assertEqual($got.status, 403);
    testing.assertEqual($got.code, 50013);
    testing.assertEqual($got.closeCode, 0);
}

func badChannelId() {
    createMessage(bot(BOT_TOKEN), "general", content(message(), "hi"));
}

func botWithUsername() {
    createMessage(bot(BOT_TOKEN), "3000000000000000003", username(content(message(), "hi"), "x"));
}

func emptyBotMessage() {
    createMessage(bot(BOT_TOKEN), "3000000000000000003", message());
}

func emptyToken() {
    bot("");
}

func plainHttpApi() {
    botWith(BOT_TOKEN, "http://discord.example.org/api");
}

func commandUpperCase() {
    slashCommand("Roll", "x");
}

func requiredAfterOptional() {
    withOption(
        withOption(slashCommand("roll", "x"), "a", "a", "string", false),
        "b",
        "b",
        "string",
        true);
}

func unknownOptionKind() {
    withOption(slashCommand("roll", "x"), "a", "a", "text", false);
}

func commandsListedTwice() {
    setGlobalCommands(bot(BOT_TOKEN), APP, [slashCommand("roll", "x"), slashCommand("roll", "y")]);
}

func sixButtons() {
    buttonRow(
        message(),
        [
            button("1", "1"),
            button("2", "2"),
            button("3", "3"),
            button("4", "4"),
            button("5", "5"),
            button("6", "6")
        ]);
}

func duplicateCustomId() {
    buttonRow(message(), [button("a", "same"), button("b", "same")]);
}

func plainLinkButton() {
    linkButton("Docs", "http://example.org");
}

func unknownButtonStyle() {
    styledButton("x", "x", "blurple");
}

func emptyReply() {
    reply("");
}

func waitNegative() {
    def e as DiscordError;
    waitForRetry($e, -1);
}

# Everything Discord would refuse is refused before sending (bot() points at
# the real API, so a check that let one through would be a network error).
func testBotInputsAreChecked() {
    for (def name in [
        "badChannelId",
        "botWithUsername",
        "emptyBotMessage",
        "emptyToken",
        "plainHttpApi",
        "commandUpperCase",
        "requiredAfterOptional",
        "unknownOptionKind",
        "commandsListedTwice",
        "sixButtons",
        "duplicateCustomId",
        "plainLinkButton",
        "unknownButtonStyle",
        "emptyReply",
        "waitNegative"
    ]) {
        testing.assertThrows($name, "discord");
    }
}

# --- interactions --------------------------------------------------------

def const KEYS as crypto.Keypair init crypto.keypair("ed25519");

func signed(body as string, ts as string) {
    def msg as bytes init encoding.encode("utf-8", $ts + $body);
    return encoding.toText("hex", crypto.sign("ed25519", $msg, KEYS.private));
}

func rollHandler(i as Interaction) {
    return reply("rolled " + optionOr($i, "dice", "1d6") + " for " + $i.userName);
}

func ackHandler(i as Interaction) {
    return updateMessage(content(message(), "acked " + $i.customId));
}

func endpoint() {
    def ix as Interactions init interactions(encoding.toText("hex", KEYS.public));
    $ix = onCommand($ix, "roll", rollHandler);
    $ix = onComponent($ix, "ack:", ackHandler);
    return $ix;
}

func answerTo(body as string) {
    def ts as string init convert.toString(NOW);
    return handleInteraction(
        endpoint(),
        signed($body, $ts),
        $ts,
        encoding.encode("utf-8", $body),
        NOW);
}

def const PING as string init '{"id":"1","application_id":"1000000000000000001","type":1,' +
    '"token":"tok","version":1}';

func testPingIsAnsweredWithPong() {
    def a as HttpAnswer init answerTo(PING);
    testing.assertEqual($a.status, 200);
    testing.assertEqual($a.body, '{"type":1}');
}

func testCommandIsDispatched() {
    def body as string init '{"id":"5","application_id":"1000000000000000001","type":2,' +
        '"token":"tok","guild_id":"7","channel_id":"8",' +
        '"member":{"user":{"id":"42","username":"ada"}},' +
        '"data":{"name":"roll","options":[{"name":"dice","type":3,"value":"2d6"}]}}';
    def a as HttpAnswer init answerTo($body);
    testing.assertEqual($a.status, 200);
    testing.assertEqual(
        $a.body,
        '{"type":4,"data":{"content":"rolled 2d6 for ada","allowed_mentions":{"parse":[]}}}');
}

func testButtonPressIsDispatchedByPrefix() {
    def body as string init '{"id":"6","application_id":"1000000000000000001","type":3,' +
        '"token":"tok","user":{"id":"42","username":"ada"},"message":{"id":"99"},' +
        '"data":{"custom_id":"ack:17","component_type":2}}';
    def a as HttpAnswer init answerTo($body);
    testing.assertEqual(
        $a.body,
        '{"type":7,"data":{"embeds":[],"components":[],"content":"acked ack:17"}}');
}

func testUnknownCommandGetsAnEphemeralNote() {
    def body as string init '{"id":"5","application_id":"1","type":2,"token":"tok",' +
        '"data":{"name":"nope"}}';
    def a as HttpAnswer init answerTo($body);
    testing.assertEqual($a.status, 200);
    testing.assertTrue(strings.contains($a.body, '"flags":64'));
}

# A bad, missing or stale signature is 401 before the body is parsed.
func testSignatureIsCheckedFirst() {
    def ts as string init convert.toString(NOW);
    def body as bytes init encoding.encode("utf-8", PING);
    def ix as Interactions init endpoint();
    testing.assertEqual(handleInteraction($ix, "", $ts, $body, NOW).status, 401);
    def other as string init signed(PING + " ", $ts);
    testing.assertEqual(handleInteraction($ix, $other, $ts, $body, NOW).status, 401);
    def old as string init convert.toString(NOW - 600);
    testing.assertEqual(handleInteraction($ix, signed(PING, $old), $old, $body, NOW).status, 401);
    # Not JSON, but signed: the signature passes, then the body is refused.
    def junk as string init "not json";
    def raw as bytes init encoding.encode("utf-8", $junk);
    testing.assertEqual(handleInteraction($ix, signed($junk, $ts), $ts, $raw, NOW).status, 400);
}

func testSubcommandOptionsAreRead() {
    def i as Interaction init parseInteraction('{"id":"5","application_id":"1","type":2,' +
        '"token":"t","data":{"name":"config","options":[{"name":"set","type":1,"options":[' +
        '{"name":"key","type":3,"value":"color"},{"name":"count","type":4,"value":3},' +
        '{"name":"on","type":5,"value":true}]}]}}');
    testing.assertEqual($i.command, "config");
    testing.assertEqual($i.subcommand, "set");
    testing.assertEqual(option($i, "key"), "color");
    testing.assertEqual(option($i, "count"), "3");
    testing.assertEqual(option($i, "on"), "true");
}

func interactionWithoutToken() {
    parseInteraction('{"id":"5","application_id":"1","type":2,"data":{"name":"x"}}');
}

func badKey() {
    interactions("abc");
}

func handlerTwice() {
    onCommand(onCommand(endpoint(), "x", rollHandler), "x", rollHandler);
}

func testInteractionInputsAreChecked() {
    testing.assertThrows("interactionWithoutToken", "discord");
    testing.assertThrows("badKey", "discord");
    testing.assertThrows("handlerTwice", "discord");
}

func testResponsesRender() {
    testing.assertEqual(renderResponse(deferReply(true)), '{"type":5,"data":{"flags":64}}');
    testing.assertEqual(renderResponse(deferUpdate()), '{"type":6}');
    testing.assertEqual(
        renderResponse(replyEphemeral("only you")),
        '{"type":4,"data":{"content":"only you","allowed_mentions":{"parse":[]},"flags":64}}');
}

# The endpoint in a web app: a signed PING gets the pong, an unsigned one 401.
def const ROUTE_ENDPOINT as Interactions init endpoint();

func interactionRoute(ctx as web.Context) {
    serveInteraction(ROUTE_ENDPOINT, $ctx);
}

func testServeInteractionInAWebApp() {
    def app as web.App init web.new();
    $app = web.post($app, "/interactions", interactionRoute);
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def addr as string init httpd.address($srv);
    def serving as task of null init spawn {
        web.serveOn($app, $srv);
    };
    def ts as string init convert.toString(time.unix(time.now()));
    def o as http.Options;
    $o.timeoutMs = 5000;
    def ok as http.Response init http.send(
        "POST",
        "http://" + $addr + "/interactions",
        {"X-Signature-Ed25519": signed(PING, $ts), "X-Signature-Timestamp": $ts},
        PING,
        $o);
    def bad as http.Response init http.send(
        "POST",
        "http://" + $addr + "/interactions",
        {"X-Signature-Ed25519": signed(PING, $ts), "X-Signature-Timestamp": "1"},
        PING,
        $o);
    httpd.shutdown($srv);
    task.wait($serving);
    testing.assertEqual($ok.status, 200);
    testing.assertEqual(strings.trim($ok.body), '{"type":1}');
    testing.assertEqual($bad.status, 401);
}

func testFollowUpAndDirectResponses() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 200, SENT, {});
    };
    followUp(localBot($srv), APP, "tok", noMentions(content(message(), "later")));
    def seen as ApiSeen init task.wait($t);
    testing.assertEqual($seen.method, "POST");
    testing.assertEqual($seen.path, "/api/v10/webhooks/" + APP + "/tok");
    testing.assertEqual($seen.body, '{"content":"later","allowed_mentions":{"parse":[]}}');
    testing.assertEqual(renderResponse(pong()), '{"type":1}');
    testing.assertEqual(
        renderResponse(replyMessage(embed(message(), "T", "d", 1))),
        '{"type":4,"data":{"embeds":[{"title":"T","description":"d","color":1}]}}');
    def ts as string init convert.toString(NOW);
    def body as bytes init encoding.encode("utf-8", PING);
    testing.assertTrue(verifyInteraction(KEYS.public, signed(PING, $ts), $ts, $body, NOW));
    testing.assertFalse(verifyInteraction(KEYS.public, signed(PING, $ts), $ts, $body, NOW + 301));
}

# --- limits and edge cases ------------------------------------------------

# A large body is refused before any signature work (status 413).
func testLargeInteractionRefusedFirst() {
    def big as bytes init encoding.encode("utf-8", strings.replicate("x", 1048577));
    def ts as string init convert.toString(NOW);
    def a as HttpAnswer init handleInteraction(
        endpoint(),
        strings.replicate("ab", 64),
        $ts,
        $big,
        NOW);
    testing.assertEqual($a.status, 413);
}

# A webhook message with buttons asks Discord to keep them.
func testWebhookButtonsAskForComponents() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        def req as httpd.Request init httpd.accept($srv);
        def seen as ApiSeen init ApiSeen{
            method: httpd.method($req),
            path: httpd.path($req) + "?" + httpd.rawQuery($req),
            auth: "",
            agent: "",
            body: ""
        };
        httpd.respond($req, 204, "");
        return $seen;
    };
    def m as Message init buttonRow(
        content(message(), "x"),
        [linkButton("Docs", "https://example.org")]);
    sendMessage("http://" + httpd.address($srv) + "/webhook?thread_id=5", $m);
    testing.assertEqual(task.wait($t).path, "/webhook?thread_id=5&with_components=true");
}

# An edit sends empty parts, so Discord clears them.
func testEditClearsOmittedParts() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 200, SENT, {});
    };
    editMessage(
        localBot($srv),
        "3000000000000000003",
        "2000000000000000002",
        content(message(), "closed"));
    testing.assertEqual(task.wait($t).body, '{"embeds":[],"components":[],"content":"closed"}');
    testing.assertEqual(
        renderResponse(updateMessage(embed(message(), "T", "d", 1))),
        '{"type":7,"data":{"content":"","components":[],"embeds":[{"title":"T","description":"d",' +
            '"color":1}]}}');
}

func replyTooLong() {
    replyMessage(content(message(), strings.replicate("x", 2001)));
}

func elevenEmbeds() {
    def m as Message init message();
    for (def i in 0..11) {
        $m = embed($m, "t", "d", 1);
    }
    replyMessage($m);
}

func embedTitleTooLong() {
    replyMessage(embed(message(), strings.replicate("t", 257), "d", 1));
}

func embedsTooMuchText() {
    def m as Message init message();
    for (def i in 0..2) {
        $m = embed($m, "t", strings.replicate("d", 4000), 1);
    }
    replyMessage($m);
}

# Messages over Discord's limits are refused, not sent to fail silently.
func testBotMessageLimits() {
    for (def name in ["replyTooLong", "elevenEmbeds", "embedTitleTooLong", "embedsTooMuchText"]) {
        testing.assertThrows($name, "discord");
    }
}

func updateFromCommand(i as Interaction) {
    return updateMessage(content(message(), "no"));
}

func commandAnsweredWithUpdate() {
    def ix as Interactions init interactions(encoding.toText("hex", KEYS.public));
    $ix = onCommand($ix, "roll", updateFromCommand);
    def body as string init '{"id":"5","application_id":"1","type":2,"token":"tok",' +
        '"data":{"name":"roll"}}';
    def ts as string init convert.toString(NOW);
    handleInteraction($ix, signed($body, $ts), $ts, encoding.encode("utf-8", $body), NOW);
}

# A command cannot be answered with a message update; autocomplete without a
# handler gets an empty choice list (type 8).
func testResponseFitsTheInteraction() {
    testing.assertThrows("commandAnsweredWithUpdate", "discord");
    def a as HttpAnswer init answerTo('{"id":"5","application_id":"1","type":4,"token":"tok",' +
        '"data":{"name":"roll"}}');
    testing.assertEqual($a.body, '{"type":8,"data":{"choices":[]}}');
}

# An answer that arrives but cannot be read carries its status: the request
# was sent, so status 0 ("nothing sent") would invite a duplicate.
func testMalformedAnswerKeepsItsStatus() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 200, '{"unexpected":true}', {});
    };
    def got as DiscordError;
    try {
        createMessage(localBot($srv), "3000000000000000003", content(message(), "hi"));
    } catch (e) {
        $got = $e;
    }
    task.wait($t);
    testing.assertEqual($got.kind, "discord");
    testing.assertEqual($got.status, 200);
}

func reportHandler(i as Interaction) {
    return replyEphemeral("reported " + $i.command);
}

# A message command (context menu) is dispatched by its display name.
func testContextMenuCommandIsDispatched() {
    def ix as Interactions init onCommand(
        interactions(encoding.toText("hex", KEYS.public)),
        "Report Message",
        reportHandler);
    def body as string init '{"id":"5","application_id":"1","type":2,"token":"tok",' +
        '"data":{"name":"Report Message","type":3}}';
    def ts as string init convert.toString(NOW);
    def a as HttpAnswer init handleInteraction(
        $ix,
        signed($body, $ts),
        $ts,
        encoding.encode("utf-8", $body),
        NOW);
    testing.assertTrue(strings.contains($a.body, "reported Report Message"));
}

# --- the gateway ---------------------------------------------------------------

# A failure bound for waits on the fake gateway; never what a test checks.
def const BOUND_MS as int init 20000;

def const WS_GUID as string init "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

def const READY_D as string init '{"v":10,"user":{"id":"10","username":"jbot",' +
    '"discriminator":"0","global_name":null,"bot":true},"guilds":[{"id":"20","unavailable":true},' +
    '{"id":"21","unavailable":true}],"session_id":"sess1",' +
    '"resume_gateway_url":"ws://ADDR/resume","application":{"id":"30","flags":0}}';

def const MSG_D as string init '{"id":"100","channel_id":"200","guild_id":"20",' +
    '"author":{"id":"11","username":"ada","discriminator":"0","global_name":"Ada"},' +
    '"member":{"roles":[]},"content":"hello <@10>",' +
    '"timestamp":"2026-12-13T10:00:00.000000+00:00","edited_timestamp":null,"tts":false,' +
    '"mention_everyone":false,"mentions":[{"id":"10","username":"jbot","discriminator":"0",' +
    '"global_name":null,"bot":true}],"mention_roles":[],"attachments":[],"embeds":[],' +
    '"pinned":false,"type":0}';

def const ROOT_PATH as string init "/?v=10&encoding=json";
def const RESUME_PATH as string init "/resume?v=10&encoding=json";

# dispatchStep is a script step sending one dispatch.
func dispatchStep(name as string, s as int, d as string) {
    return "send \{\"op\":0,\"s\":{$s},\"t\":\"{$name}\",\"d\":" + $d + "\}";
}

/** One connection the fake gateway accepted. */
def struct FakeLink {
    conn as net.Conn,
    path as string
};

/** A running fake gateway: its socket, its script task and its channels. */
def struct FakeRun {
    listener as net.Listener,
    seen as channel of string,
    go as channel of string,
    server as task of null
};

func fakeReadN(c as net.Conn, n as int) {
    def parts as list of bytes init [];
    def got as int init 0;
    while ($got < $n) {
        def more as bytes init net.readBytes($c, $n - $got);
        if (len($more) == 0) {
            throw Error{kind: "closed", message: "fake: the client hung up"};
        }
        $parts[] = $more;
        $got = $got + len($more);
    }
    return binary.join($parts);
}

# fakeAccept takes one connection and answers its WebSocket handshake.
func fakeAccept(l as net.Listener) {
    def c as net.Conn init net.accept($l);
    def got as bytes;
    while (not binary.contains($got, encoding.encode("utf-8", "\r\n\r\n"))) {
        def more as bytes init net.readBytes($c, 4096);
        if (len($more) == 0) {
            throw Error{kind: "closed", message: "fake: no handshake"};
        }
        $got = binary.concat($got, $more);
    }
    def lines as list of string init strings.split(encoding.decode("utf-8", $got), "\r\n");
    def words as list of string init strings.split($lines[0], " ");
    def key as string init "";
    for (def line in $lines) {
        if (strings.startsWith(strings.lower($line), "sec-websocket-key:")) {
            $key = strings.trim($line[18..]);
        }
    }
    def accept as string init encoding.toText(
        "base64",
        hash.compute("sha1", encoding.encode("utf-8", $key + WS_GUID)));
    net.writeBytes(
        $c,
        encoding.encode(
            "utf-8",
            "HTTP/1.1 101 Switching Protocols\r\n" +
                "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + $accept +
                "\r\n\r\n"));
    return FakeLink{conn: $c, path: $words[1]};
}

# bigEndian is n as `size` big-endian bytes.
func bigEndian(n as int, size as int) {
    def out as bytes;
    def shift as int init ($size - 1) * 8;
    while ($shift >= 0) {
        $out[] = ($n >> $shift) & 0xff;
        $shift = $shift - 8;
    }
    return $out;
}

# fakeFrame is one unmasked server frame.
func fakeFrame(first as int, payload as bytes) {
    def f as bytes;
    $f[] = $first;
    def n as int init len($payload);
    if ($n < 126) {
        $f[] = $n;
        return binary.concat($f, $payload);
    }
    if ($n < 65536) {
        $f[] = 126;
        return binary.join([$f, bigEndian($n, 2), $payload]);
    }
    $f[] = 127;
    return binary.join([$f, bigEndian($n, 8), $payload]);
}

func fakeSendText(c as net.Conn, text as string) {
    net.writeBytes($c, fakeFrame(0x81, encoding.encode("utf-8", $text)));
}

# fakeRead reads one client frame: its text, "close:CODE", "op:N" or "eof".
func fakeRead(c as net.Conn) {
    def h as bytes;
    try {
        $h = fakeReadN($c, 2);
    } catch (e) {
        return "eof";
    }
    def opcode as int init $h[0] & 15;
    def n as int init $h[1] & 127;
    if ($n == 126) {
        $n = binary.readUint("be", fakeReadN($c, 2), 0, 2);
    } elseif ($n == 127) {
        $n = binary.readUint("be", fakeReadN($c, 8), 0, 8);
    }
    def mask as bytes init fakeReadN($c, 4);
    def payload as bytes;
    if ($n > 0) {
        $payload = binary.bitXor(fakeReadN($c, $n), $mask);
    }
    if ($opcode == 1) {
        return encoding.decode("utf-8", $payload);
    }
    if ($opcode == 8) {
        if (len($payload) < 2) {
            return "close:1005";
        }
        return "close:{binary.readUint("be", $payload, 0, 2)}";
    }
    return "op:{$opcode}";
}

# fakeOp is the op of a frame fakeRead returned, -1 for anything not JSON.
func fakeOp(text as string) {
    if (not strings.startsWith($text, "\{")) {
        return -1;
    }
    return json.asInt(json.decode($text), "/op");
}

# fakeExpect reads client frames up to the first with opcode `op`, answering
# heartbeats on the way when `ack`; "unexpected ..." if the client hangs up.
func fakeExpect(c as net.Conn, op as int, ack as bool) {
    while (true) { # lint-disable: L105
        def text as string init fakeRead($c);
        def got as int init fakeOp($text);
        if ($got == -1) {
            return "unexpected " + $text;
        }
        if ($got == 1 and $ack) {
            fakeSendText($c, '{"op":11}');
        }
        if ($got == $op) {
            return $text;
        }
    }
}

# fakeBeat answers heartbeats until one carries sequence `seq`; returns
# "beat SEQ" (the client got every ACK, or it would have hung up).
func fakeBeat(c as net.Conn, seq as int) {
    while (true) { # lint-disable: L105
        def text as string init fakeExpect($c, 1, true);
        if (fakeOp($text) != 1) {
            return $text;
        }
        def node as json.Value init json.decode($text);
        if (json.typeOf($node, "/d") == "int" and json.asInt($node, "/d") == $seq) {
            return "beat {$seq}";
        }
    }
}

# fakeAwait reads until the client closes: "close:CODE" or "eof".
func fakeAwait(c as net.Conn, ack as bool) {
    while (true) { # lint-disable: L105
        def text as string init fakeRead($c);
        if ($text == "eof" or strings.startsWith($text, "close:")) {
            return $text;
        }
        if (fakeOp($text) == 1 and $ack) {
            fakeSendText($c, '{"op":11}');
        }
    }
}

# fakeStep runs one script step on the current connection.
func fakeStep(
    l as net.Listener,
    link as FakeLink,
    verb as string,
    arg as string,
    ack as bool,
    seen as channel of string) {
    def c as net.Conn init $link.conn;
    if ($verb == "hello") {
        fakeSendText($c, "\{\"op\":10,\"d\":\{\"heartbeat_interval\":" + $arg + "\}\}");
    } elseif ($verb == "send") {
        fakeSendText($c, strings.replace($arg, "ADDR", net.address($l)));
    } elseif ($verb == "binary") {
        net.writeBytes($c, fakeFrame(0x82, encoding.encode("utf-8", $arg)));
    } elseif ($verb == "close") {
        net.writeBytes($c, fakeFrame(0x88, bigEndian(convert.toInt($arg), 2)));
    } elseif ($verb == "expect") {
        channel.send($seen, fakeExpect($c, convert.toInt($arg), $ack));
    } elseif ($verb == "beat") {
        channel.send($seen, fakeBeat($c, convert.toInt($arg)));
    } elseif ($verb == "await") {
        channel.send($seen, fakeAwait($c, $ack));
        net.close($c);
    } else {
        throw Error{kind: "fake", message: "unknown step " + $verb};
    }
}

# fakeGateway plays `steps` against the clients that connect to `l`:
#   accept            take the next connection; reports "path PATH"
#   hello MS          send Hello with that heartbeat interval
#   send JSON         send a text message (ADDR becomes the fake's address)
#   binary TEXT       send a binary message
#   close CODE        send a close frame
#   expect OP         report the next client payload with that op
#   beat SEQ          answer heartbeats until one carries SEQ; reports "beat SEQ"
#   await             report how the client closes ("close:CODE" or "eof")
#   ack / noack       answer heartbeats from here on, or not (default: answer)
#   go                wait for the test to send on `go`
func fakeGateway(
    l as net.Listener,
    steps as list of string,
    seen as channel of string,
    go as channel of string) {
    def link as FakeLink;
    def ack as bool init true;
    try {
        for (def step in $steps) {
            def verb as string init $step;
            def arg as string init "";
            def sp as int init strings.indexOf($step, " ");
            if ($sp >= 0) {
                $verb = $step[..$sp];
                $arg = $step[$sp + 1..];
            }
            if ($verb == "accept") {
                $link = fakeAccept($l);
                channel.send($seen, "path " + $link.path);
            } elseif ($verb == "ack") {
                $ack = true;
            } elseif ($verb == "noack") {
                $ack = false;
            } elseif ($verb == "go") {
                channel.recv($go);
            } else {
                fakeStep($l, $link, $verb, $arg, $ack, $seen);
            }
        }
    } catch (e) {
        channel.send($seen, "error " + $e.kind + ": " + $e.message);
    }
}

func fakeStart(steps as list of string) {
    def l as net.Listener init net.listen("127.0.0.1:0");
    def seen as channel of string init channel.make(64);
    def go as channel of string init channel.make(1);
    def server as task of null init spawn {
        fakeGateway($l, $steps, $seen, $go);
    };
    return FakeRun{listener: $l, seen: $seen, go: $go, server: $server};
}

func fakeStop(run as FakeRun) {
    net.close($run.listener);
    task.wait($run.server);
}

# fakeNext is the fake's next report.
func fakeNext(run as FakeRun) {
    return channel.recvTimeout($run.seen, BOUND_MS);
}

# fakeOptions points the gateway at the fake, with a short retry delay.
func fakeOptions(run as FakeRun, intents as int) {
    def o as GatewayOptions init gatewayOptions($intents);
    $o.url = "ws://" + net.address($run.listener);
    $o.retryDelayMs = 1;
    return $o;
}

func next(g as Gateway) {
    return nextEventTimeout($g, BOUND_MS);
}

# eventName is the variant of an event.
func eventName(ev as Event) {
    match ($ev) {
        when Ready(r) { return "Ready " + $r.sessionId; }
        when Resumed { return "Resumed"; }
        when MessageCreate(m) { return "MessageCreate " + $m.message.id; }
        when MessageUpdate(m) { return "MessageUpdate " + $m.message.id; }
        when MessageDelete(m) { return "MessageDelete " + $m.id; }
        when ReactionAdd(r) { return "ReactionAdd " + $r.reaction.messageId; }
        when ReactionRemove(r) { return "ReactionRemove " + $r.reaction.messageId; }
        when MemberAdd(m) { return "MemberAdd " + $m.member.user.id; }
        when MemberUpdate(m) { return "MemberUpdate " + $m.member.user.id; }
        when MemberRemove(m) { return "MemberRemove " + $m.user.id; }
        when Dispatch(d) { return "Dispatch " + $d.name; }
    }
}

# payloadOf decodes a client payload the fake reported.
func payloadOf(text as string) {
    return json.decode($text);
}

# Identify carries the token, the intents and the client properties; READY
# is the first event, decoded.
func testGatewayIdentifies() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        dispatchStep("READY", 1, READY_D),
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(
        bot(BOT_TOKEN),
        fakeOptions($run, INTENT_GUILDS | INTENT_GUILD_MESSAGES));
    defer closeGateway($g);
    testing.assertEqual(fakeNext($run), "path " + ROOT_PATH);
    def id as json.Value init payloadOf(fakeNext($run));
    testing.assertEqual(json.asString($id, "/d/token"), BOT_TOKEN);
    testing.assertEqual(json.asInt($id, "/d/intents"), 513);
    testing.assertEqual(json.asString($id, "/d/properties/os"), os.PLATFORM);
    testing.assertEqual(json.asString($id, "/d/properties/browser"), "deckyard-discord");
    testing.assertEqual(json.asString($id, "/d/properties/device"), "deckyard-discord");
    def ev as Event init next($g);
    match ($ev) {
        when Ready(r) {
            testing.assertEqual($r.sessionId, "sess1");
            testing.assertEqual($r.user.id, "10");
            testing.assertEqual($r.user.username, "jbot");
            testing.assertEqual($r.user.globalName, "");
            testing.assertTrue($r.user.bot);
            testing.assertEqual($r.guildIds, ["20", "21"]);
            testing.assertEqual($r.applicationId, "30");
        }
        else { testing.assertEqual(eventName($ev), "Ready"); }
    }
    closeGateway($g);
    # 1000 ends the session; a second close does nothing.
    testing.assertEqual(fakeNext($run), "close:1000");
    closeGateway($g);
    testing.assertThrowsArgs("nextEvent", [$g], "closed");
}

# The first heartbeat before any dispatch carries null, later ones the last
# sequence number; acknowledged heartbeats keep the connection.
func testHeartbeatCarriesTheSequence() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 20",
        "expect 2",
        "expect 1",
        dispatchStep("READY", 5, READY_D),
        dispatchStep("MESSAGE_CREATE", 6, MSG_D),
        "beat 6",
        "beat 6",
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    def beat as json.Value init payloadOf(fakeNext($run));
    testing.assertEqual(json.asInt($beat, "/op"), 1);
    testing.assertEqual(json.typeOf($beat, "/d"), "null");
    testing.assertEqual(fakeNext($run), "beat 6");
    testing.assertEqual(fakeNext($run), "beat 6");
    testing.assertEqual(eventName(next($g)), "Ready sess1");
    testing.assertEqual(eventName(next($g)), "MessageCreate 100");
    closeGateway($g);
    testing.assertEqual(fakeNext($run), "close:1000");
}

# A heartbeat without an ACK by the next one: the client drops the
# connection (not with 1000) and resumes at READY's resume URL with the last
# sequence number.
func testMissedAckResumes() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 20",
        "expect 2",
        dispatchStep("READY", 1, READY_D),
        dispatchStep("MESSAGE_CREATE", 2, MSG_D),
        "beat 2",
        "noack",
        "await",
        "accept",
        "hello 45000",
        "expect 6",
        dispatchStep("RESUMED", 3, "null"),
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    testing.assertEqual(fakeNext($run), "path " + ROOT_PATH);
    fakeNext($run);
    testing.assertEqual(fakeNext($run), "beat 2");
    testing.assertEqual(fakeNext($run), "close:4000");
    testing.assertEqual(fakeNext($run), "path " + RESUME_PATH);
    def resume as json.Value init payloadOf(fakeNext($run));
    testing.assertEqual(json.asString($resume, "/d/token"), BOT_TOKEN);
    testing.assertEqual(json.asString($resume, "/d/session_id"), "sess1");
    testing.assertEqual(json.asInt($resume, "/d/seq"), 2);
    testing.assertEqual(eventName(next($g)), "Ready sess1");
    testing.assertEqual(eventName(next($g)), "MessageCreate 100");
    testing.assertEqual(eventName(next($g)), "Resumed");
    closeGateway($g);
    testing.assertEqual(fakeNext($run), "close:1000");
}

# resumeAfter runs a session that `trigger` (a script step) interrupts and
# returns what the fake saw of the client's next connection: its close code
# for the old one, the new path and the op of the first payload.
func resumeAfter(trigger as string) {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        dispatchStep("READY", 1, READY_D),
        $trigger,
        "await",
        "accept",
        "hello 45000",
        "expect 6",
        dispatchStep("RESUMED", 2, "null"),
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    def closed as string init fakeNext($run);
    def path as string init fakeNext($run);
    def resume as json.Value init payloadOf(fakeNext($run));
    testing.assertEqual(json.asString($resume, "/d/session_id"), "sess1");
    testing.assertEqual(json.asInt($resume, "/d/seq"), 1);
    testing.assertEqual(eventName(next($g)), "Ready sess1");
    testing.assertEqual(eventName(next($g)), "Resumed");
    return $closed + " " + $path;
}

# Reconnect (op 7), a resumable Invalid Session (op 9, true) and a
# resumable close code all resume at the resume URL.
func testReconnectAndResumableInvalidSessionResume() {
    testing.assertEqual(resumeAfter('send {"op":7,"d":null}'), "close:4000 path " + RESUME_PATH);
    testing.assertEqual(resumeAfter('send {"op":9,"d":true}'), "close:4000 path " + RESUME_PATH);
    testing.assertEqual(resumeAfter("close 4000"), "close:4000 path " + RESUME_PATH);
    testing.assertEqual(resumeAfter("close 1001"), "close:4000 path " + RESUME_PATH);
}

# identifyAfter is resumeAfter for an interruption that ends the session:
# the client connects to the first URL again and identifies.
func identifyAfter(trigger as string) {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        dispatchStep("READY", 1, READY_D),
        $trigger,
        "await",
        "accept",
        "hello 45000",
        "expect 2",
        dispatchStep("READY", 1, READY_D),
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    def closed as string init fakeNext($run);
    def path as string init fakeNext($run);
    def identify as json.Value init payloadOf(fakeNext($run));
    testing.assertEqual(json.asString($identify, "/d/token"), BOT_TOKEN);
    testing.assertEqual(eventName(next($g)), "Ready sess1");
    testing.assertEqual(eventName(next($g)), "Ready sess1");
    return $closed + " " + $path;
}

# Invalid Session (false) and the close codes that end a session (4007
# invalid seq, 4009 session timed out) start a new session.
func testInvalidSessionIdentifiesAgain() {
    testing.assertEqual(identifyAfter('send {"op":9,"d":false}'), "close:4000 path " + ROOT_PATH);
    testing.assertEqual(identifyAfter("close 4007"), "close:4000 path " + ROOT_PATH);
    testing.assertEqual(identifyAfter("close 4009"), "close:4000 path " + ROOT_PATH);
}

# fatalClose runs a connection Discord closes with `code` and returns the
# error nextEvent throws and how the client answered the close.
func fatalClose(code as int) {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        "close {$code}",
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    testing.assertEqual(fakeNext($run), "close:1000");
    def got as DiscordError;
    try {
        next($g);
    } catch (e) {
        $got = $e;
    }
    testing.assertEqual($got.kind, "discord");
    testing.assertEqual($got.status, 0);
    testing.assertEqual($got.code, 0);
    return $got.closeCode;
}

# The close codes Discord says not to reconnect after end the gateway with a
# DiscordError carrying the code.
func testFatalCloseCodesEndTheGateway() {
    for (def code in [4004, 4010, 4011, 4012, 4013, 4014]) {
        testing.assertEqual(fatalClose($code), $code);
    }
}

# Reconnects in a row without a session are bounded by maxRetries; the last
# failure is the error.
func testReconnectsRunOut() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        "close 4000",
        "await",
        "accept",
        "hello 45000",
        "expect 2",
        "close 4008",
        "await"
    ]);
    defer fakeStop($run);
    def o as GatewayOptions init fakeOptions($run, INTENT_GUILDS);
    $o.maxRetries = 1;
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), $o);
    defer closeGateway($g);
    def got as DiscordError;
    try {
        next($g);
    } catch (e) {
        $got = $e;
    }
    testing.assertEqual($got.closeCode, 4008);
    testing.assertEqual($got.code, 0);
    def opened as string init "path " + ROOT_PATH;
    for (def want in [$opened, "", "close:4000", $opened, "", "close:1000"]) {
        def report as string init fakeNext($run);
        if ($want != "") {
            testing.assertEqual($report, $want);
        }
    }
}

# A heartbeat request (op 1) is answered at once with the last sequence.
func testHeartbeatRequestIsAnswered() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        dispatchStep("READY", 3, READY_D),
        'send {"op":1,"d":null}',
        "expect 1",
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    testing.assertEqual(json.asInt(payloadOf(fakeNext($run)), "/d"), 3);
    testing.assertEqual(eventName(next($g)), "Ready sess1");
}

# Unread events queue up to queueSize; one more ends the gateway with
# "limit" (close 1000) after the queued ones are read.
func testFullQueueIsALimit() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        dispatchStep("READY", 1, READY_D),
        dispatchStep("MESSAGE_CREATE", 2, MSG_D),
        dispatchStep("MESSAGE_CREATE", 3, MSG_D),
        "await"
    ]);
    defer fakeStop($run);
    def o as GatewayOptions init fakeOptions($run, INTENT_GUILDS);
    $o.queueSize = 2;
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), $o);
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    # The client gave up before anything was read.
    testing.assertEqual(fakeNext($run), "close:1000");
    # Queued already: nextEvent returns without waiting.
    testing.assertEqual(eventName(nextEvent($g)), "Ready sess1");
    testing.assertEqual(eventName(nextEvent($g)), "MessageCreate 100");
    testing.assertThrowsArgs("nextEvent", [$g], "limit");
}

# A message over maxPayloadBytes is a "limit".
func testOversizedMessageIsALimit() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        dispatchStep("READY", 1, READY_D),
        "await"
    ]);
    defer fakeStop($run);
    def o as GatewayOptions init fakeOptions($run, INTENT_GUILDS);
    $o.maxPayloadBytes = 100;
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), $o);
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    testing.assertEqual(fakeNext($run), "close:1000");
    testing.assertThrowsArgs("nextEvent", [$g], "limit");
}

# malformedRun returns the error kind and code nextEvent throws after the
# fake sends `step` once the client identified.
func malformedRun(step as string) {
    def run as FakeRun init fakeStart(["accept", "hello 45000", "expect 2", $step, "await"]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    testing.assertEqual(fakeNext($run), "close:1000");
    def kind as string init "";
    def code as int init -1;
    try {
        next($g);
    } catch (e) {
        $kind = $e.kind;
        if ($e.kind == "discord") {
            def d as DiscordError init $e;
            $code = $d.closeCode;
        }
    }
    return "{$kind} {$code}";
}

# A malformed or unexpected message ends the gateway with a DiscordError
# (code 0); nothing is retried.
func testMalformedMessagesEndTheGateway() {
    for (def step in [
        "send not json",
        "send [1]",
        'send {"op":"0"}',
        'send {"op":0,"t":"X","d":{}}',
        'send {"op":0,"s":-1,"t":"X","d":{}}',
        'send {"op":0,"s":1,"t":"X"}',
        'send {"op":42,"d":null}',
        'send {"op":99999999999999999999999}',
        'send {"op":0,"s":99999999999999999999999,"t":"X","d":{}}',
        'send {"op":9,"d":"yes"}',
        'send {"op":10,"d":{"heartbeat_interval":45000}}',
        'send {"op":0,"s":1,"t":"MESSAGE_CREATE","d":{"channel_id":"1"}}',
        'send {"op":0,"s":1,"t":"READY","d":{"session_id":"s","resume_gateway_url":"http://x"}}',
        'binary {}'
    ]) {
        testing.assertEqual(malformedRun($step), "discord 0");
    }
}

# A Hello without a usable interval is malformed too.
func testHelloIntervalIsChecked() {
    def run as FakeRun init fakeStart([
        "accept",
        'send {"op":10,"d":{"heartbeat_interval":0}}',
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    fakeNext($run);
    testing.assertEqual(fakeNext($run), "close:1000");
    testing.assertThrowsArgs("nextEvent", [$g], "discord");
}

# nextEventTimeout throws "timeout" and takes nothing: the event that comes
# later is the next one returned.
func testNextEventTimeout() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        "go",
        dispatchStep("READY", 1, READY_D),
        "await"
    ]);
    defer fakeStop($run);
    def g as Gateway init gatewayWith(bot(BOT_TOKEN), fakeOptions($run, INTENT_GUILDS));
    defer closeGateway($g);
    fakeNext($run);
    fakeNext($run);
    testing.assertThrowsArgs("nextEventTimeout", [$g, 0], "timeout");
    testing.assertThrowsArgs("nextEventTimeout", [$g, -1], "discord");
    channel.send($run.go, "go");
    testing.assertEqual(eventName(nextEventTimeout($g, BOUND_MS)), "Ready sess1");
}

# gateway() asks GET /gateway/bot with the bot token for the URL.
func testGatewayAsksDiscordForTheUrl() {
    def run as FakeRun init fakeStart([
        "accept",
        "hello 45000",
        "expect 2",
        dispatchStep("READY", 1, READY_D),
        "await"
    ]);
    defer fakeStop($run);
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def reply as string init "\{\"url\":\"ws://" + net.address($run.listener) +
        "\",\"shards\":1,\"session_start_limit\":\{\"total\":1000,\"remaining\":999," +
        "\"reset_after\":0,\"max_concurrency\":1\}\}";
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 200, $reply, {});
    };
    def g as Gateway init gateway(localBot($srv), INTENT_GUILDS);
    defer closeGateway($g);
    def seen as ApiSeen init task.wait($t);
    testing.assertEqual($seen.method, "GET");
    testing.assertEqual($seen.path, "/api/v10/gateway/bot");
    testing.assertEqual($seen.auth, "Bot " + BOT_TOKEN);
    testing.assertEqual(fakeNext($run), "path " + ROOT_PATH);
    testing.assertEqual(eventName(next($g)), "Ready sess1");
}

# No session starts left: refused before connecting, with the wait.
func testNoSessionStartsLeft() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def reply as string init '{"url":"wss://gateway.discord.gg","shards":1,' +
        '"session_start_limit":{"total":1000,"remaining":0,"reset_after":5000,' +
        '"max_concurrency":1}}';
    def t as task of ApiSeen init spawn {
        return answerApi($srv, 200, $reply, {});
    };
    def got as DiscordError;
    try {
        gateway(localBot($srv), INTENT_GUILDS);
    } catch (e) {
        $got = $e;
    }
    task.wait($t);
    testing.assertEqual($got.kind, "discord");
    testing.assertEqual($got.retryAfterMs, 5000);
}

func gatewayOptionsWith(
    intents as int,
    queueSize as int,
    maxPayloadBytes as int,
    retryDelayMs as int) {
    def o as GatewayOptions init gatewayOptions($intents);
    $o.queueSize = $queueSize;
    $o.maxPayloadBytes = $maxPayloadBytes;
    $o.retryDelayMs = $retryDelayMs;
    return $o;
}

# Options, intents and URLs Discord or the deck cannot use are refused
# before anything is sent; zeros become the defaults.
func testGatewayOptionsAreChecked() {
    def d as GatewayOptions init checkGatewayOptions(gatewayOptions(INTENT_GUILDS));
    testing.assertEqual($d.queueSize, 1000);
    testing.assertEqual($d.maxPayloadBytes, 16777216);
    testing.assertEqual($d.maxRetries, 5);
    testing.assertEqual($d.retryDelayMs, 1000);
    def all as int init INTENT_GUILDS |
        INTENT_GUILD_MEMBERS |
        INTENT_GUILD_MODERATION |
        INTENT_GUILD_EXPRESSIONS |
        INTENT_GUILD_INTEGRATIONS |
        INTENT_GUILD_WEBHOOKS |
        INTENT_GUILD_INVITES |
        INTENT_GUILD_VOICE_STATES |
        INTENT_GUILD_PRESENCES |
        INTENT_GUILD_MESSAGES |
        INTENT_GUILD_MESSAGE_REACTIONS |
        INTENT_GUILD_MESSAGE_TYPING |
        INTENT_DIRECT_MESSAGES |
        INTENT_DIRECT_MESSAGE_REACTIONS |
        INTENT_DIRECT_MESSAGE_TYPING |
        INTENT_MESSAGE_CONTENT |
        INTENT_GUILD_SCHEDULED_EVENTS |
        INTENT_AUTO_MODERATION_CONFIGURATION |
        INTENT_AUTO_MODERATION_EXECUTION |
        INTENT_GUILD_MESSAGE_POLLS | INTENT_DIRECT_MESSAGE_POLLS;
    testing.assertEqual($all, KNOWN_INTENTS);
    testing.assertEqual(checkGatewayOptions(gatewayOptions($all)).intents, $all);
    for (def bad in [
        gatewayOptionsWith(-1, 0, 0, 0),
        gatewayOptionsWith(1 << 30, 0, 0, 0),
        gatewayOptionsWith(1 << 17, 0, 0, 0),
        gatewayOptionsWith(1, -1, 0, 0),
        gatewayOptionsWith(1, 100001, 0, 0),
        gatewayOptionsWith(1, 0, 67108865, 0),
        gatewayOptionsWith(1, 0, -1, 0),
        gatewayOptionsWith(1, 0, 0, 60001)
    ]) {
        testing.assertThrowsArgs("checkGatewayOptions", [$bad], "discord");
    }
    for (def url in [
        "https://gateway.discord.gg",
        "ws://gateway.discord.gg",
        "wss://",
        "wss://gateway.discord.gg/?v=9",
        "wss://gateway.discord.gg/#x",
        "ws://127.0.0.1@evil.example/"
    ]) {
        testing.assertThrowsArgs("gatewayTarget", [$url], "discord");
    }
    testing.assertEqual(
        gatewayTarget("wss://gateway.discord.gg"),
        "wss://gateway.discord.gg/" + GATEWAY_QUERY);
    testing.assertEqual(gatewayTarget("ws://[::1]:9/gw"), "ws://[::1]:9/gw" + GATEWAY_QUERY);
    testing.assertThrowsArgs(
        "gatewayWith",
        [Client{token: "", baseUrl: DEFAULT_API}, gatewayOptions(1)],
        "discord");
}

# A sent payload over 4096 bytes is refused before it is sent.
func testOversizedPayloadIsRefused() {
    def ws as websocket.Conn;
    testing.assertThrowsArgs("sendGateway", [$ws, strings.replicate("x", 4097)], "discord");
}

# The reconnect delay: none for the first resume, then doubling to a minute.
func testRetryDelay() {
    testing.assertEqual(retryDelay(1, true, 1000), 0);
    testing.assertEqual(retryDelay(1, false, 1000), 1000);
    testing.assertEqual(retryDelay(2, true, 1000), 2000);
    testing.assertEqual(retryDelay(4, true, 1000), 8000);
    testing.assertEqual(retryDelay(30, true, 1000), 60000);
}

# --- typed events, decoded directly ---

func decoded(name as string, d as string) {
    return decodeEvent(
        $name,
        7,
        json.decode("\{\"op\":0,\"s\":7,\"t\":\"{$name}\",\"d\":" + $d + "\}"));
}

func testMessageCreateDecodes() {
    def ev as Event init decoded("MESSAGE_CREATE", MSG_D);
    match ($ev) {
        when MessageCreate(e) {
            def m as GatewayMessage init $e.message;
            testing.assertEqual($m.id, "100");
            testing.assertEqual($m.channelId, "200");
            testing.assertEqual($m.guildId, "20");
            testing.assertEqual($m.author.id, "11");
            testing.assertEqual($m.author.username, "ada");
            testing.assertEqual($m.author.globalName, "Ada");
            testing.assertFalse($m.author.bot);
            testing.assertEqual($m.content, "hello <@10>");
            testing.assertEqual($m.timestamp, "2026-12-13T10:00:00.000000+00:00");
            testing.assertEqual($m.editedTimestamp, "");
            testing.assertEqual($m.kind, 0);
            testing.assertEqual($m.mentionIds, ["10"]);
            testing.assertEqual(json.asBool(json.decode($m.raw), "/pinned"), false);
        }
        else { testing.assertEqual(eventName($ev), "MessageCreate"); }
    }
}

# An update may carry only the id and channel.
func testMessageUpdateDecodes() {
    def ev as Event init decoded(
        "MESSAGE_UPDATE",
        '{"id":"100","channel_id":"200","edited_timestamp":"2026-12-13T10:05:00+00:00",' +
            '"content":"edited"}');
    match ($ev) {
        when MessageUpdate(e) {
            testing.assertEqual($e.message.id, "100");
            testing.assertEqual($e.message.content, "edited");
            testing.assertEqual($e.message.editedTimestamp, "2026-12-13T10:05:00+00:00");
            testing.assertEqual($e.message.author.id, "");
            testing.assertEqual($e.message.guildId, "");
        }
        else { testing.assertEqual(eventName($ev), "MessageUpdate"); }
    }
    testing.assertEqual(eventName(decoded("MESSAGE_UPDATE", MSG_D)), "MessageUpdate 100");
}

func testMessageDeleteDecodes() {
    def ev as Event init decoded(
        "MESSAGE_DELETE",
        '{"id":"100","channel_id":"200","guild_id":"20"}');
    match ($ev) {
        when MessageDelete(e) {
            testing.assertEqual($e.id, "100");
            testing.assertEqual($e.channelId, "200");
            testing.assertEqual($e.guildId, "20");
        }
        else { testing.assertEqual(eventName($ev), "MessageDelete"); }
    }
}

def const REACTION_D as string init '{"user_id":"11","channel_id":"200","message_id":"100",' +
    '"guild_id":"20","message_author_id":"10","member":{"roles":[]},"emoji":{"id":"300",' +
    '"name":"jen","animated":true},"burst":false,"burst_colors":[],"type":0}';

func testReactionsDecode() {
    def add as Event init decoded("MESSAGE_REACTION_ADD", REACTION_D);
    match ($add) {
        when ReactionAdd(e) {
            def r as Reaction init $e.reaction;
            testing.assertEqual($r.userId, "11");
            testing.assertEqual($r.channelId, "200");
            testing.assertEqual($r.messageId, "100");
            testing.assertEqual($r.guildId, "20");
            testing.assertEqual($r.messageAuthorId, "10");
            testing.assertEqual($r.emojiId, "300");
            testing.assertEqual($r.emojiName, "jen");
            testing.assertTrue($r.animated);
            testing.assertFalse($r.burst);
        }
        else { testing.assertEqual(eventName($add), "ReactionAdd"); }
    }
    def remove as Event init decoded(
        "MESSAGE_REACTION_REMOVE",
        '{"user_id":"11","channel_id":"200","message_id":"100","emoji":{"id":null,"name":"❤"},' +
            '"burst":true,"type":1}');
    match ($remove) {
        when ReactionRemove(e) {
            testing.assertEqual($e.reaction.emojiId, "");
            testing.assertEqual($e.reaction.emojiName, "❤");
            testing.assertEqual($e.reaction.guildId, "");
            testing.assertTrue($e.reaction.burst);
        }
        else { testing.assertEqual(eventName($remove), "ReactionRemove"); }
    }
}

def const MEMBER_D as string init '{"guild_id":"20","user":{"id":"12","username":"bob",' +
    '"discriminator":"0","global_name":null},"nick":"Bobby","roles":["400","401"],' +
    '"joined_at":"2026-12-01T09:00:00+00:00","deaf":false,"mute":false,"flags":0,"pending":true}';

func testMembersDecode() {
    def add as Event init decoded("GUILD_MEMBER_ADD", MEMBER_D);
    match ($add) {
        when MemberAdd(e) {
            def m as Member init $e.member;
            testing.assertEqual($m.guildId, "20");
            testing.assertEqual($m.user.id, "12");
            testing.assertEqual($m.user.username, "bob");
            testing.assertEqual($m.nick, "Bobby");
            testing.assertEqual($m.roles, ["400", "401"]);
            testing.assertEqual($m.joinedAt, "2026-12-01T09:00:00+00:00");
            testing.assertTrue($m.pending);
        }
        else { testing.assertEqual(eventName($add), "MemberAdd"); }
    }
    def update as Event init decoded(
        "GUILD_MEMBER_UPDATE",
        '{"guild_id":"20","user":{"id":"12","username":"bob","discriminator":"0",' +
            '"global_name":"Bob"},"nick":null,"roles":[],"joined_at":null}');
    match ($update) {
        when MemberUpdate(e) {
            testing.assertEqual($e.member.nick, "");
            testing.assertEqual($e.member.joinedAt, "");
            testing.assertEqual($e.member.user.globalName, "Bob");
            testing.assertEqual($e.member.roles, []);
            testing.assertFalse($e.member.pending);
        }
        else { testing.assertEqual(eventName($update), "MemberUpdate"); }
    }
    def remove as Event init decoded(
        "GUILD_MEMBER_REMOVE",
        '{"guild_id":"20","user":{"id":"12","username":"bob","discriminator":"0",' +
            '"global_name":null}}');
    match ($remove) {
        when MemberRemove(e) {
            testing.assertEqual($e.guildId, "20");
            testing.assertEqual($e.user.id, "12");
        }
        else { testing.assertEqual(eventName($remove), "MemberRemove"); }
    }
}

# READY, RESUMED and any other dispatch.
func testSessionAndOtherEventsDecode() {
    testing.assertEqual(eventName(decoded("READY", READY_D)), "Ready sess1");
    testing.assertEqual(eventName(decoded("RESUMED", "null")), "Resumed");
    def other as Event init decoded("TYPING_START", '{"channel_id":"200","user_id":"11"}');
    match ($other) {
        when Dispatch(e) {
            testing.assertEqual($e.name, "TYPING_START");
            testing.assertEqual($e.seq, 7);
            testing.assertEqual(json.asString(json.decode($e.data), "/user_id"), "11");
        }
        else { testing.assertEqual(eventName($other), "Dispatch"); }
    }
}

# A typed event missing a field Discord always sends is a DiscordError.
func testMalformedEventsAreRefused() {
    for (def bad in [
        [
            "MESSAGE_CREATE",
            '{"id":"1","channel_id":"2","content":"x","timestamp":"t","type":0,"mentions":[]}'
        ],
        ["MESSAGE_CREATE", '{"id":1,"channel_id":"2"}'],
        ["MESSAGE_UPDATE", '{"channel_id":"2"}'],
        ["MESSAGE_DELETE", '{"id":"1"}'],
        ["MESSAGE_REACTION_ADD", '{"user_id":"1","channel_id":"2","message_id":"3"}'],
        [
            "MESSAGE_REACTION_REMOVE",
            '{"user_id":"1","channel_id":"2","message_id":"3","emoji":{"id":null,"name":"x"},' +
                '"burst":"no"}'
        ],
        ["GUILD_MEMBER_ADD", '{"guild_id":"20","user":{"id":"12","username":"bob"}}'],
        ["GUILD_MEMBER_UPDATE", '{"guild_id":"20","roles":[]}'],
        ["GUILD_MEMBER_REMOVE", '{"user":{"id":"12","username":"bob"}}'],
        ["READY", '{"session_id":"s","user":{"id":"1","username":"b"}}']
    ]) {
        testing.assertThrowsArgs(
            "decodeEvent",
            [$bad[0], 1, json.decode("\{\"d\":" + $bad[1] + "\}")],
            "discord");
    }
}

# answerLatin1 answers one request with a page that is not UTF-8, as a proxy
# in front of the API may.
func answerLatin1(srv as httpd.Server, status as int) {
    def page as bytes init encoding.encode("utf-8", "Zugriff verweigert f");
    $page[] = 0xfc;
    httpd.respond(httpd.accept($srv), $status, $page);
}

func testAReplyThatIsNotUtf8KeepsItsStatus() {
    for (def status in [200, 502]) {
        def srv as httpd.Server init httpd.listen("127.0.0.1:0");
        def t as task of null init spawn {
            answerLatin1($srv, $status);
            answerLatin1($srv, $status);
        };
        def r as http.Response init send("http://" + httpd.address($srv) + "/webhook", "x");
        def got as DiscordError;
        try {
            createMessage(localBot($srv), "3000000000000000003", content(message(), "hi"));
        } catch (e) {
            $got = $e;
        }
        task.wait($t);
        httpd.shutdown($srv);
        testing.assertEqual($r.status, $status);
        testing.assertEqual($got.kind, "discord");
        testing.assertEqual($got.status, $status);
    }
}

func testHugeNumbersInAnApiErrorKeepItsStatus() {
    for (def extra in [
        '"code":99999999999999999999999',
        '"retry_after":1e300',
        '"retry_after":99999999999999999999999'
    ]) {
        def got as DiscordError;
        try {
            apiError(http.Response{
                status: 429,
                statusText: "",
                headers: {},
                body: '{"message":"slow",' + $extra + '}'
            });
        } catch (e) {
            $got = $e;
        }
        testing.assertEqual($got.kind, "discord");
        testing.assertEqual($got.status, 429);
        testing.assertEqual($got.code, 0);
        testing.assertFalse(waitForRetry($got, 1000));
    }
}

# garbled answers one request with these bytes and closes once the client has.
func garbled(listener as net.Listener, reply as string) {
    def c as net.Conn init net.accept($listener);
    net.readBytes($c, 65536);
    net.writeBytes($c, encoding.encode("utf-8", $reply));
    net.readAll($c);
    net.close($c);
}

# An answer that is no HTTP keeps http's kind: the request may have arrived, so
# it is no DiscordError.
func testMalformedFramingKeepsKindHttp() {
    def listener as net.Listener init net.listen("127.0.0.1:0");
    def c as Client init botWith("t0k3n", "http://" + net.address($listener));
    def badLength as string init "HTTP/1.1 200 OK\r\nContent-Length: x\r\n\r\n";
    for (def reply in ["NOT-HTTP nonsense\r\n\r\n", $badLength]) {
        def t as task of null init spawn {
            garbled($listener, $reply);
        };
        try {
            createMessage($c, "3000000000000000003", content(message(), "hi"));
            throw Error{kind: "missed", message: "a garbled answer"};
        } catch (e) {
            testing.assertEqual($e.kind, "http");
            testing.assertTrue(strings.startsWith($e.message, "discord: "));
        }
        task.wait($t);
    }
    net.close($listener);
}
