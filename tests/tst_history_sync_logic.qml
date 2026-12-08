import QtQuick
import QtTest
import "../package/contents/ui/lib/timer.js" as TimerLogic
import "../package/contents/ui/lib/HistoryTransfer.js" as HistoryTransfer
import "../package/contents/ui/lib/HistorySyncLogic.js" as SyncLogic

TestCase {
    name: "HistorySyncLogic"

    readonly property string url: "https://fokus-sync.example.workers.dev/v1/history"

    function now() {
        return new Date(2026, 6, 28, 12, 0, 0);
    }

    function minutesAgo(n) {
        return new Date(now().getTime() - n * 60 * 1000);
    }

    function entry(actual, date, task) {
        return TimerLogic.makeEntry("focus", 1500, actual, date, task);
    }

    function envelope(entries) {
        return { "format": "fokus-history", "version": 1, "entries": entries };
    }

    function snapshotText(revision, entries) {
        return JSON.stringify({ "revision": revision, "history": envelope(entries) });
    }

    function snapshot(revision, entries) {
        var parsed = SyncLogic.parseSnapshot(snapshotText(revision, entries));
        verify(parsed.ok);
        return parsed;
    }

    function test_endpoint_acceptsHttpsHistoryUrls() {
        verify(SyncLogic.checkEndpoint(url));
        verify(SyncLogic.checkEndpoint("https://sync.example.com:8443/v1/history"));
        verify(SyncLogic.checkEndpoint("https://Sync.Example.com/v1/history"));
    }

    function test_endpoint_refusesAnythingElse() {
        var bad = ["", "http://sync.example.com/v1/history", "https://sync.example.com/v1/history/",
                   // The path is exactly /v1/history, the one the Worker serves.
                   "https://sync.example.com/fokus/v1/history", "https://sync.example.com/x/v1/history",
                   "https://sync.example.com/v1/history?x=1", "https://sync.example.com/v1/history#a",
                   "https://user:pw@sync.example.com/v1/history", " https://sync.example.com/v1/history",
                   "https://sync.example.com/v1/hist ory", "https:///v1/history", "https://sync.example.com",
                   "ftp://sync.example.com/v1/history", "https://sync.example.com\\@evil/v1/history"];
        for (var i = 0; i < bad.length; i++)
            verify(!SyncLogic.checkEndpoint(bad[i]), bad[i]);
        verify(!SyncLogic.checkEndpoint(null));
    }

    function repeat(text, n) {
        return new Array(n + 1).join(text);
    }

    readonly property string token: "abc.DEF-123_~+/=" + "0123456789abcdef"

    function test_token_isOneHeaderSafeWordOf32To1024() {
        compare(token.length, 32);
        verify(SyncLogic.checkToken(token));
        verify(SyncLogic.checkToken(repeat("a", 1024)));
        verify(!SyncLogic.checkToken(repeat("a", 31)));
        verify(!SyncLogic.checkToken(repeat("a", 1025)));
        verify(!SyncLogic.checkToken(""));
        verify(!SyncLogic.checkToken(repeat("a", 20) + " " + repeat("b", 20)));
        verify(!SyncLogic.checkToken(repeat("a", 32) + "\r\nX-Evil: 1"));
        verify(!SyncLogic.checkToken(repeat("a", 30) + "zażółć"));
        verify(!SyncLogic.configured(url, ""));
        verify(!SyncLogic.configured("", token));
        verify(SyncLogic.configured(url, token));
    }

    function test_snapshot_parsesTheContract() {
        var parsed = SyncLogic.parseSnapshot(snapshotText(0, []));
        verify(parsed.ok);
        compare(parsed.revision, 0);
        compare(JSON.parse(parsed.file), envelope([]));
    }

    function test_snapshot_refusesOtherShapes() {
        var bad = ["", "nope", "[]", "{}", JSON.stringify({ "revision": 1 }),
                   JSON.stringify({ "revision": -1, "history": envelope([]) }),
                   JSON.stringify({ "revision": 1.5, "history": envelope([]) }),
                   JSON.stringify({ "revision": "1", "history": envelope([]) }),
                   JSON.stringify({ "revision": 1, "history": [] }),
                   JSON.stringify({ "revision": 1, "history": envelope([]), "extra": true })];
        for (var i = 0; i < bad.length; i++) {
            var parsed = SyncLogic.parseSnapshot(bad[i]);
            compare(parsed.ok, false, bad[i]);
            compare(parsed.reason, "malformed", bad[i]);
        }
        var huge = SyncLogic.parseSnapshot(new Array(SyncLogic.MAX_RESPONSE_LENGTH + 2).join("x"));
        compare(huge.reason, "too-large");
    }

    function test_base_isScopedToEndpointAndRevision() {
        var history = JSON.stringify([entry(1500, minutesAgo(30), "a")]);
        var stored = SyncLogic.makeBase(url, 4, history);
        compare(SyncLogic.baseFor(stored, url, 4), history);
        compare(SyncLogic.baseFor(stored, url, 9), history);
        compare(SyncLogic.baseFor(stored, "https://other.example.com/v1/history", 4), "");
        // The server went backwards (restored or reset): not a descendant of this baseline.
        compare(SyncLogic.baseFor(stored, url, 3), "");
        compare(SyncLogic.baseFor("", url, 4), "");
        compare(SyncLogic.baseFor("{broken", url, 4), "");
        verify(stored.indexOf("token") === -1);
    }

    function test_putBody_isTheExportEnvelopeVerbatim() {
        var history = JSON.stringify([entry(1500, minutesAgo(30), "a")]);
        compare(SyncLogic.putBody(3, history),
                "{\"revision\":3,\"history\":" + HistoryTransfer.exportHistory(history) + "}");
        compare(SyncLogic.putBody(3, "{corrupt"), "");
        compare(SyncLogic.putBody(-1, history), "");
    }

    function test_plan_firstSyncToEmptyServerPutsLocal() {
        var local = JSON.stringify([entry(1500, minutesAgo(30), "a")]);
        var plan = SyncLogic.planAfterGet(local, snapshot(0, []), "", url, now());
        compare(plan.action, "put");
        compare(plan.revision, 0);
        var body = JSON.parse(plan.body);
        compare(body.revision, 0);
        compare(body.history, envelope(JSON.parse(local)));
    }

    function test_plan_remoteAlreadyHasEverythingIsAccepted() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var plan = SyncLogic.planAfterGet(JSON.stringify([mine]), snapshot(7, [mine, theirs]), "", url, now());
        compare(plan.action, "accept");
        compare(plan.revision, 7);
        verify(SyncLogic.sameHistory(plan.history, JSON.stringify([theirs, mine]), now()));
    }

    function test_plan_emptyEverywhereIsAccepted() {
        var plan = SyncLogic.planAfterGet("", snapshot(0, []), "", url, now());
        compare(plan.action, "accept");
        compare(JSON.parse(plan.history), []);
    }

    function test_plan_renameAgainstBaselineIsPushed() {
        var at = minutesAgo(50);
        var old = entry(1200, at, "draft");
        var renamed = entry(1200, at, "final");
        var base = SyncLogic.makeBase(url, 2, JSON.stringify([old]));
        var plan = SyncLogic.planAfterGet(JSON.stringify([renamed]), snapshot(2, [old]), base, url, now());
        compare(plan.action, "put");
        compare(JSON.parse(plan.history), [renamed]);
    }

    function test_plan_renameWithoutUsableBaselineHalts() {
        var at = minutesAgo(50);
        var old = entry(1200, at, "draft");
        var renamed = entry(1200, at, "final");
        // The same baseline, but recorded for a different server.
        var foreign = SyncLogic.makeBase("https://other.example.com/v1/history", 2, JSON.stringify([old]));
        var plan = SyncLogic.planAfterGet(JSON.stringify([renamed]), snapshot(2, [old]), foreign, url, now());
        compare(plan.action, "halt");
        compare(plan.reason, "conflict");
    }

    function test_plan_corruptLocalHalts() {
        var plan = SyncLogic.planAfterGet("{corrupt", snapshot(0, []), "", url, now());
        compare(plan.action, "halt");
        compare(plan.reason, "local-invalid");
    }

    function test_plan_neverResurrectsPrunedEntries() {
        var ancient = entry(1500, new Date(now().getTime() - 40 * 24 * 60 * 60 * 1000), "old");
        var recent = entry(1500, minutesAgo(10), "new");
        var plan = SyncLogic.planAfterGet(JSON.stringify([recent]), snapshot(5, [ancient, recent]), "", url, now());
        // The server still holds what retention dropped here. The two agree on everything
        // newer, but the server is sent the pruned history so it lets go of the old entry -
        // and this machine never takes it back.
        compare(plan.action, "put");
        compare(JSON.parse(plan.history), [recent]);
        compare(JSON.parse(plan.body).history.entries, [recent]);
        // Expired entries alone, with nothing local: the server is emptied, not copied.
        var empty = SyncLogic.planAfterGet("", snapshot(5, [ancient]), "", url, now());
        compare(empty.action, "put");
        compare(JSON.parse(empty.body).history.entries, []);
        // Once it holds nothing expired, the same histories are simply in agreement.
        compare(SyncLogic.planAfterGet(JSON.stringify([recent]), snapshot(6, [recent]), "", url, now()).action, "accept");
    }

    function test_holdsExpired() {
        var ancient = entry(1500, new Date(now().getTime() - 40 * 24 * 60 * 60 * 1000), "old");
        verify(SyncLogic.holdsExpired(JSON.stringify([ancient]), now()));
        verify(!SyncLogic.holdsExpired(JSON.stringify([entry(1500, minutesAgo(5), "")]), now()));
        verify(!SyncLogic.holdsExpired("", now()));
    }

    function test_confirmPut_requiresTheNextRevisionAndTheSameEntries() {
        var sent = JSON.stringify([entry(1500, minutesAgo(30), "a")]);
        var ok = SyncLogic.confirmPut(sent, 3, snapshotText(4, JSON.parse(sent)), now());
        verify(ok.ok);
        compare(ok.revision, 4);
        var other = SyncLogic.confirmPut(sent, 3, snapshotText(4, []), now());
        compare(other.ok, false);
        compare(other.reason, "mismatch");
        // Not exactly one on: some other write is in between, or the server went back.
        compare(SyncLogic.confirmPut(sent, 3, snapshotText(5, JSON.parse(sent)), now()).reason, "mismatch");
        compare(SyncLogic.confirmPut(sent, 3, snapshotText(3, JSON.parse(sent)), now()).reason, "mismatch");
        compare(SyncLogic.confirmPut(sent, -1, snapshotText(0, JSON.parse(sent)), now()).ok, false);
        compare(SyncLogic.confirmPut(sent, 3, "nope", now()).ok, false);
    }

    function test_confirmPut_refusesInvalidEnvelopeOrExtraEntry() {
        var good = entry(1500, minutesAgo(30), "a");
        var sent = JSON.stringify([good]);
        var invalid = JSON.parse(snapshotText(4, [good, null]));
        var confirm = body => SyncLogic.confirmPut(sent, 3, JSON.stringify(body), now());
        compare(confirm(invalid).reason, "invalid-entry");
        invalid.history.entries = [good];
        invalid.history.version = 999;
        compare(confirm(invalid).reason, "unsupported-version");
        invalid.history.format = "wrong";
        compare(confirm(invalid).reason, "malformed");
        var ancient = entry(1500, new Date(now().getTime() - 40 * 24 * 60 * 60 * 1000), "");
        compare(SyncLogic.confirmPut(sent, 3, snapshotText(4, [good, ancient]), now()).reason, "mismatch");
    }

    function test_settle_unchangedLocalTakesAgreed() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var local = JSON.stringify([mine]);
        var agreed = JSON.stringify([theirs, mine]);
        var settled = SyncLogic.settle(local, local, agreed, now());
        verify(settled.ok);
        compare(settled.commit, agreed);
        compare(settled.retry, false);
        var same = SyncLogic.settle(agreed, agreed, agreed, now());
        compare(same.commit, null);
    }

    function test_settle_keepsWorkRecordedInFlight() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var fresh = entry(300, minutesAgo(1), "a");
        var original = JSON.stringify([mine]);
        var current = JSON.stringify([mine, fresh]);
        var agreed = JSON.stringify([theirs, mine]);
        var settled = SyncLogic.settle(original, current, agreed, now());
        verify(settled.ok);
        compare(JSON.parse(settled.commit), [theirs, mine, fresh]);
        compare(settled.retry, true);
    }

    function test_settle_keepsRenameMadeInFlight() {
        var at = minutesAgo(30);
        var mine = entry(1500, at, "draft");
        var renamed = entry(1500, at, "final");
        var theirs = entry(1200, minutesAgo(90), "b");
        var settled = SyncLogic.settle(JSON.stringify([mine]), JSON.stringify([renamed]),
                                       JSON.stringify([theirs, mine]), now());
        verify(settled.ok);
        compare(JSON.parse(settled.commit), [theirs, renamed]);
        compare(settled.retry, true);
    }

    function test_settle_refusesWhatItCannotFold() {
        var at = minutesAgo(30);
        var original = JSON.stringify([entry(1500, at, "draft")]);
        var current = JSON.stringify([entry(1500, at, "left")]);
        var agreed = JSON.stringify([entry(1500, at, "right")]);
        var settled = SyncLogic.settle(original, current, agreed, now());
        compare(settled.ok, false);
        compare(settled.reason, "conflict");
        verify(settled.commit === undefined);
    }

    function test_status_classification() {
        compare(SyncLogic.classifyStatus(200), "ok");
        compare(SyncLogic.classifyStatus(0), "offline");
        compare(SyncLogic.classifyStatus(401), "unauthorized");
        compare(SyncLogic.classifyStatus(403), "unauthorized");
        compare(SyncLogic.classifyStatus(409), "busy");
        compare(SyncLogic.classifyStatus(429), "busy");
        compare(SyncLogic.classifyStatus(302), "redirected");
        compare(SyncLogic.classifyStatus(500), "error");
        compare(SyncLogic.classifyStatus(404), "error");
    }

    function test_backoff_growsAndIsBounded() {
        var half = function() { return 0.5; };
        compare(SyncLogic.backoffMs(1, half), SyncLogic.RETRY_BASE_MS);
        compare(SyncLogic.backoffMs(2, half), SyncLogic.RETRY_BASE_MS * 2);
        compare(SyncLogic.backoffMs(100, half), SyncLogic.RETRY_MAX_MS);
        verify(SyncLogic.backoffMs(100, function() { return 1; }) <= SyncLogic.RETRY_MAX_MS * 1.2);
        verify(SyncLogic.backoffMs(1, function() { return 0; }) >= SyncLogic.RETRY_BASE_MS * 0.8);
    }

    function test_result_classification() {
        compare(SyncLogic.classifyResult({ "status": 200, "body": "" }), "ok");
        compare(SyncLogic.classifyResult({ "status": 307, "body": "" }), "redirected");
        compare(SyncLogic.classifyResult({ "status": 409, "body": "" }), "busy");
        compare(SyncLogic.classifyResult({ "status": 0, "error": "offline" }), "offline");
        compare(SyncLogic.classifyResult({ "status": 0, "error": "unavailable" }), "unavailable");
        compare(SyncLogic.classifyResult({ "status": 0, "error": "invalid" }), "error");
        compare(SyncLogic.classifyResult({ "status": 0, "error": "too-large" }), "error");
        compare(SyncLogic.classifyResult(null), "error");
    }

    function hexToText(hex) {
        var escaped = "";
        for (var i = 0; i < hex.length; i += 2)
            escaped += "%" + hex.substr(i, 2);
        return decodeURIComponent(escaped);
    }

    function test_encodeRequest_isHexOfUtf8Lines() {
        var hex = SyncLogic.encodeRequest("PUT", url, token, "{\"task\":\"zażółć\"}");
        verify(/^[0-9a-f]*$/.test(hex));
        compare(hex.length % 2, 0);
        compare(hexToText(hex), "PUT\n" + url + "\n" + token + "\n{\"task\":\"zażółć\"}");
        // "ż" is two bytes of UTF-8, c5 bc.
        verify(hex.indexOf("c5bc") !== -1);
        compare(hexToText(SyncLogic.encodeRequest("GET", url, token, "")), "GET\n" + url + "\n" + token + "\n");
        // A body may hold line breaks; it is the last part, read to the end.
        compare(hexToText(SyncLogic.encodeRequest("PUT", url, token, "a\nb")), "PUT\n" + url + "\n" + token + "\na\nb");
    }

    function test_encodeRequest_refusesWhatCannotBeFramed() {
        compare(SyncLogic.encodeRequest("GET", url, token + "\nX", ""), "");
        compare(SyncLogic.encodeRequest("GET", url + "\r", token, ""), "");
        compare(SyncLogic.encodeRequest("GET", url, token, null), "");
        compare(SyncLogic.encodeRequest("GET", url, token, "\ud800"), "");
    }

    function test_spoolDir_onlyWhatMktempPrints() {
        verify(SyncLogic.isSpoolDir("/run/user/1000/fokus-sync.Ab12Cd"));
        verify(SyncLogic.isSpoolDir("/tmp/fokus-sync.ZZZZZZ"));
        var bad = ["", "fokus-sync.Ab12Cd", "/", "/tmp", "/tmp/", "/tmp/fokus-sync.", "/tmp/fokus-sync.ab",
                   "/tmp/other.Ab12Cd", "/tmp/fokus-sync.Ab12Cd/", "/tmp/../etc/fokus-sync.Ab12Cd",
                   "/tmp/./fokus-sync.Ab12Cd", "/tmp/fokus-sync.Ab12Cd\n/home", "/tmp/fokus-sync.Ab*",
                   "/tmp/a b/fokus-sync.Ab12Cd", "/tmp/'x'/fokus-sync.Ab12Cd", "/tmp/fokus-sync.Ab12Cd/request.ini"];
        for (var i = 0; i < bad.length; i++)
            verify(!SyncLogic.isSpoolDir(bad[i]), JSON.stringify(bad[i]));
        verify(!SyncLogic.isSpoolDir(null));
    }

    function test_shellQuote() {
        compare(SyncLogic.shellQuote("/a b/c"), "'/a b/c'");
        compare(SyncLogic.shellQuote("it's"), "'it'\"'\"'s'");
    }

    function test_parseReply() {
        compare(SyncLogic.parseReply(0, "{\"status\":200,\"body\":\"{}\"}\n"), { "status": 200, "body": "{}" });
        for (var status of [307, 401, 409, 429, 500])
            compare(SyncLogic.parseReply(0, JSON.stringify({ "status": status })), { "status": status, "body": "" });
        compare(SyncLogic.parseReply(1, "{\"status\":0,\"error\":\"offline\"}"), { "status": 0, "error": "offline" });
        compare(SyncLogic.parseReply(1, "{\"status\":0,\"error\":\"too-large\"}"), { "status": 0, "error": "too-large" });
        var unavailable = { "status": 0, "error": "unavailable" };
        // No python3, a crash, or a helper of some other version.
        compare(SyncLogic.parseReply(127, ""), unavailable);
        compare(SyncLogic.parseReply(1, "Traceback (most recent call last):"), unavailable);
        compare(SyncLogic.parseReply(0, "{\"status\":0,\"error\":\"something\"}"), unavailable);
        compare(SyncLogic.parseReply(0, "{\"status\":200}"), unavailable);
        compare(SyncLogic.parseReply(0, "{\"status\":99,\"body\":\"\"}"), unavailable);
        compare(SyncLogic.parseReply(0, "{\"status\":200.5,\"body\":\"\"}"), unavailable);
        compare(SyncLogic.parseReply(0, "[]"), unavailable);
        compare(SyncLogic.parseReply(0, undefined), unavailable);
    }
}
