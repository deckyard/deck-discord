# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.27.0

/**
 * White-box tests for discord: jennifer test src/discord_test.j
 *
 * The payload rendering is tested directly. The sends go to an `httpd` server
 * on a loopback port, which answers one request like a Discord webhook does
 * and hands back what it received.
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
        '{"embeds":[{"title":"A","description":"a","color":1},{"title":"B","description":"b","color":2}]}');
}

func testEmbedField() {
    def m as Message init embedField(embed(message(), "T", "D", 1), "CPU", "80%", true);
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"T","description":"D","color":1,"fields":[{"name":"CPU","value":"80%","inline":true}]}]}');
}

func testEmbedFieldMultiple() {
    def m as Message init embedField(
        embedField(embed(message(), "T", "D", 1), "a", "1", true),
        "b",
        "2",
        false);
    testing.assertEqual(
        render($m),
        '{"embeds":[{"title":"T","description":"D","color":1,"fields":[{"name":"a","value":"1","inline":true},{"name":"b","value":"2","inline":false}]}]}');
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
        '{"embeds":[{"title":"T","description":"D","color":1,"fields":[{"name":"k","value":"v","inline":false}],"footer":{"text":"foot"},"author":{"name":"auth"}}]}');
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
        '{"embeds":[{"title":"T","description":"D","color":0,"fields":[{"name":"a \"q\"","value":"line\nnl","inline":true}]}]}');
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
        '{"content":"heads up","embeds":[{"title":"Deploy","description":"live","color":3066993}]}');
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

# --- 0.3.0: bots ---------------------------------------------------------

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

def const SENT as string init '{"id":"2000000000000000002","channel_id":"3000000000000000003","content":"hi"}';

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

def const PING as string init '{"id":"1","application_id":"1000000000000000001","type":1,"token":"tok","version":1}';

func testPingIsAnsweredWithPong() {
    def a as HttpAnswer init answerTo(PING);
    testing.assertEqual($a.status, 200);
    testing.assertEqual($a.body, '{"type":1}');
}

func testCommandIsDispatched() {
    def body as string init '{"id":"5","application_id":"1000000000000000001","type":2,"token":"tok",' +
        '"guild_id":"7","channel_id":"8","member":{"user":{"id":"42","username":"ada"}},' +
        '"data":{"name":"roll","options":[{"name":"dice","type":3,"value":"2d6"}]}}';
    def a as HttpAnswer init answerTo($body);
    testing.assertEqual($a.status, 200);
    testing.assertEqual(
        $a.body,
        '{"type":4,"data":{"content":"rolled 2d6 for ada","allowed_mentions":{"parse":[]}}}');
}

func testButtonPressIsDispatchedByPrefix() {
    def body as string init '{"id":"6","application_id":"1000000000000000001","type":3,"token":"tok",' +
        '"user":{"id":"42","username":"ada"},"message":{"id":"99"},' +
        '"data":{"custom_id":"ack:17","component_type":2}}';
    def a as HttpAnswer init answerTo($body);
    testing.assertEqual(
        $a.body,
        '{"type":7,"data":{"embeds":[],"components":[],"content":"acked ack:17"}}');
}

func testUnknownCommandGetsAnEphemeralNote() {
    def body as string init '{"id":"5","application_id":"1","type":2,"token":"tok","data":{"name":"nope"}}';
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
    testing.assertEqual(
        handleInteraction($ix, signed($junk, $ts), $ts, encoding.encode("utf-8", $junk), NOW).status,
        400);
}

func testSubcommandOptionsAreRead() {
    def i as Interaction init parseInteraction('{"id":"5","application_id":"1","type":2,"token":"t",' +
        '"data":{"name":"config","options":[{"name":"set","type":1,"options":[' +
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

# --- review fixes ---------------------------------------------------------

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
        '{"type":7,"data":{"content":"","components":[],"embeds":[{"title":"T","description":"d","color":1}]}}');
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
    def body as string init '{"id":"5","application_id":"1","type":2,"token":"tok","data":{"name":"roll"}}';
    def ts as string init convert.toString(NOW);
    handleInteraction($ix, signed($body, $ts), $ts, encoding.encode("utf-8", $body), NOW);
}

# A command cannot be answered with a message update; autocomplete without a
# handler gets an empty choice list (type 8).
func testResponseFitsTheInteraction() {
    testing.assertThrows("commandAnsweredWithUpdate", "discord");
    def a as HttpAnswer init answerTo('{"id":"5","application_id":"1","type":4,"token":"tok","data":{"name":"roll"}}');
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
    def body as string init '{"id":"5","application_id":"1","type":2,"token":"tok","data":{"name":"Report Message","type":3}}';
    def ts as string init convert.toString(NOW);
    def a as HttpAnswer init handleInteraction(
        $ix,
        signed($body, $ts),
        $ts,
        encoding.encode("utf-8", $body),
        NOW);
    testing.assertTrue(strings.contains($a.body, "reported Report Message"));
}
