import QtQuick
import QtTest
import "../package/contents/ui/lib"
import "../package/contents/ui/lib/timer.js" as TimerLogic
import "../package/contents/ui/lib/HistorySyncLogic.js" as SyncLogic

// HistorySync's schedule and state, against a fake transport the test answers by hand. The
// policy itself is tst_history_sync_logic.qml; the real transport tst_history_sync_transport.
TestCase {
    id: testCase

    name: "HistorySync"

    readonly property string url: "https://fokus-sync.example.workers.dev/v1/history"
    readonly property string token: "0123456789abcdef0123456789abcdef"

    Component {
        id: syncComponent

        HistorySync {
            // Nothing runs by itself in these tests: every attempt is syncNow().
            startDelayMs: 1000000
            debounceMs: 1000000
            pollMs: 1000000
            requestTimeoutMs: 1000000
            random: function() {
                return 0.5;
            }
        }
    }

    function minutesAgo(n) {
        return new Date(Date.now() - n * 60 * 1000);
    }

    function entry(actual, date, task) {
        return TimerLogic.makeEntry("focus", 1500, actual, date, task);
    }

    function snapshotText(revision, entries) {
        return JSON.stringify({ "revision": revision,
                                "history": { "format": "fokus-history", "version": 1, "entries": entries } });
    }

    function ok(revision, entries) {
        return { "status": 200, "body": snapshotText(revision, entries) };
    }

    // The local side: the shared history and the stored baseline, plus every call made.
    function makeStore(history) {
        return { "history": history, "base": "", "commits": 0, "baseWrites": 0 };
    }

    function makeTransport() {
        var fake = { "calls": [] };
        fake.send = function(method, endpoint, bearer, body, done) {
            var call = { "method": method, "url": endpoint, "token": bearer, "body": body,
                         "done": done, "cancelled": false };
            call.cancel = function() {
                call.cancelled = true;
            };
            fake.calls.push(call);
            return call;
        };
        fake.last = function() {
            return fake.calls[fake.calls.length - 1];
        };
        return fake;
    }

    function makeSync(store, fake, extra) {
        var props = {
            "endpoint": url,
            "token": token,
            "owner": true,
            "transport": fake,
            "readHistory": function() {
                return store.history;
            },
            "commitHistory": function(json) {
                store.commits++;
                var changed = store.history !== json;
                store.history = json;
                return changed;
            },
            "readBase": function() {
                return store.base;
            },
            "writeBase": function(value) {
                store.baseWrites++;
                store.base = value;
            }
        };
        for (var key in extra)
            props[key] = extra[key];
        var sync = createTemporaryObject(syncComponent, testCase, props);
        verify(sync);
        return sync;
    }

    function baseOf(store) {
        return JSON.parse(store.base);
    }

    function test_disabledWithoutValidSettings() {
        var fake = makeTransport();
        var sync = makeSync(makeStore(""), fake, { "token": "short" });
        compare(sync.status, "disabled");
        sync.syncNow();
        compare(fake.calls.length, 0);
        sync.token = token;
        compare(sync.status, "idle");
        sync.endpoint = "https://fokus-sync.example.workers.dev/other/v1/history";
        compare(sync.status, "disabled");
    }

    function test_inactiveWhenNotOwner() {
        var fake = makeTransport();
        var sync = makeSync(makeStore(""), fake, { "owner": false });
        compare(sync.status, "inactive");
        sync.syncNow();
        sync.refresh();
        sync.localChanged();
        compare(fake.calls.length, 0);
    }

    function test_unavailableWithoutTransport() {
        var sync = makeSync(makeStore(""), null, {});
        compare(sync.status, "unavailable");
        verify(sync.needsAttention);
    }

    function test_firstSyncPutsLocalAndRecordsBaseline() {
        var mine = entry(1500, minutesAgo(30), "a");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        compare(sync.status, "syncing");
        compare(fake.calls.length, 1);
        var get = fake.last();
        compare(get.method, "GET");
        compare(get.url, url);
        compare(get.token, token);
        compare(get.body, "");
        get.done(ok(0, []));
        compare(fake.calls.length, 2);
        var put = fake.last();
        compare(put.method, "PUT");
        var body = JSON.parse(put.body);
        compare(body.revision, 0);
        compare(body.history.entries, [mine]);
        put.done(ok(1, [mine]));
        compare(sync.status, "ok");
        compare(store.commits, 0);
        compare(baseOf(store).revision, 1);
        compare(baseOf(store).url, url);
        compare(JSON.parse(baseOf(store).history), [mine]);
        verify(store.base.indexOf(token) === -1, "the token is never stored in the baseline");
        verify(sync.lastSyncedAt > 0);
    }

    function test_remoteSessionsAreMergedAndPushed() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done(ok(3, [theirs]));
        var put = fake.last();
        compare(put.method, "PUT");
        compare(JSON.parse(put.body).revision, 3);
        put.done(ok(4, [theirs, mine]));
        compare(sync.status, "ok");
        compare(JSON.parse(store.history), [theirs, mine]);
        compare(baseOf(store).revision, 4);
    }

    function test_remoteAlreadyCompleteIsTakenWithoutPut() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done(ok(7, [theirs, mine]));
        compare(fake.calls.length, 1, "no PUT when the server already has everything");
        compare(sync.status, "ok");
        compare(JSON.parse(store.history), [theirs, mine]);
        compare(baseOf(store).revision, 7);
    }

    function test_putConfirmationMustBeTheNextRevision() {
        var mine = entry(1500, minutesAgo(30), "a");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done(ok(2, []));
        fake.last().done(ok(4, [mine]));
        compare(sync.status, "error");
        compare(store.baseWrites, 0);
        compare(store.commits, 0);
    }

    function test_conflictOnPutRetriesWithBackoffAndWritesNothing() {
        var mine = entry(1500, minutesAgo(30), "a");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done(ok(0, []));
        fake.last().done({ "status": 409, "body": "" });
        compare(sync.status, "retrying");
        compare(sync.nextDelayMs, SyncLogic.RETRY_BASE_MS);
        compare(store.baseWrites, 0);
        compare(store.commits, 0);
        // A backoff is not cut short by a local edit or opening the popup.
        store.history = JSON.stringify([mine, entry(300, minutesAgo(1), "a")]);
        sync.localChanged();
        sync.refresh();
        compare(sync.nextDelayMs, SyncLogic.RETRY_BASE_MS);
    }

    function test_unmergeableHistoriesHaltWithoutWriting() {
        var at = minutesAgo(50);
        var store = makeStore(JSON.stringify([entry(1200, at, "final")]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done(ok(2, [entry(1200, at, "draft")]));
        compare(sync.status, "conflict");
        compare(sync.reason, "conflict");
        verify(sync.needsAttention);
        compare(fake.calls.length, 1, "no PUT on a conflict");
        compare(store.commits, 0);
        compare(store.baseWrites, 0);
        compare(sync.nextDelayMs, sync.pollMs, "keeps polling, read-only");
    }

    function test_malformedRemoteIsInvalid() {
        var store = makeStore("");
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done({ "status": 200, "body": "<html>" });
        compare(sync.status, "invalid");
        compare(sync.reason, "remote-malformed");
        compare(store.commits, 0);
        compare(store.baseWrites, 0);
    }

    function test_redirectStopsUntilSettingsChange() {
        var store = makeStore("");
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done({ "status": 307, "body": "" });
        compare(sync.status, "redirected");
        compare(sync.nextDelayMs, -1);
        compare(fake.calls.length, 1, "the redirect is not followed");
        sync.syncNow();
        sync.refresh();
        sync.localChanged();
        compare(fake.calls.length, 1, "nothing more is sent to that endpoint");
        // Becoming the owner again is not a settings change.
        sync.owner = false;
        sync.owner = true;
        compare(sync.status, "redirected");
        sync.token = "fedcba9876543210fedcba9876543210";
        compare(sync.status, "idle");
        sync.syncNow();
        compare(fake.calls.length, 2);
    }

    function test_transportErrorsAreClassified() {
        var fake = makeTransport();
        var sync = makeSync(makeStore(""), fake, {});
        sync.syncNow();
        fake.last().done({ "status": 0, "error": "offline" });
        compare(sync.status, "offline");
        sync.syncNow();
        fake.last().done({ "status": 0, "error": "unavailable" });
        compare(sync.status, "unavailable");
        sync.syncNow();
        fake.last().done({ "status": 401, "body": "" });
        compare(sync.status, "unauthorized");
        verify(sync.needsAttention);
    }

    function test_localWorkRecordedInFlightIsKept() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var fresh = entry(300, minutesAgo(1), "a");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done(ok(3, [theirs]));
        // A session finishes while the PUT is out.
        store.history = JSON.stringify([mine, fresh]);
        sync.localChanged();
        fake.last().done(ok(4, [theirs, mine]));
        compare(JSON.parse(store.history), [theirs, mine, fresh]);
        // The baseline is what the server confirmed, not the newer local history.
        compare(JSON.parse(baseOf(store).history), [theirs, mine]);
        compare(baseOf(store).revision, 4);
        compare(sync.nextDelayMs, 0, "the new session goes out straight away");
        tryCompare(fake.calls, "length", 3);
        compare(fake.last().method, "GET");
    }

    function test_ownerLostInFlightIgnoresTheAnswer() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        var get = fake.last();
        sync.owner = false;
        verify(get.cancelled);
        compare(sync.status, "inactive");
        get.done(ok(5, [theirs, mine]));
        compare(store.commits, 0);
        compare(store.baseWrites, 0);
        compare(fake.calls.length, 1);
        compare(sync.status, "inactive");
    }

    function test_settingsChangeInFlightIgnoresTheAnswer() {
        var store = makeStore("");
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        var get = fake.last();
        sync.endpoint = "https://other.example.com/v1/history";
        verify(get.cancelled);
        get.done(ok(0, []));
        compare(fake.calls.length, 1);
        compare(store.baseWrites, 0);
        compare(sync.status, "idle");
    }

    function test_shutdownIgnoresTheAnswer() {
        var store = makeStore("");
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        var get = fake.last();
        sync.shutdown();
        verify(get.cancelled);
        get.done(ok(0, []));
        compare(store.baseWrites, 0);
        compare(fake.calls.length, 1);
    }

    function test_watchdogCancelsAHungRequest() {
        var store = makeStore("");
        var fake = makeTransport();
        var sync = makeSync(store, fake, { "requestTimeoutMs": 50 });
        sync.syncNow();
        var get = fake.last();
        tryCompare(sync, "status", "offline");
        verify(get.cancelled);
        get.done(ok(0, []));
        compare(store.baseWrites, 0);
        compare(fake.calls.length, 1);
    }

    function test_ownCommitIsNotALocalChange() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        var sync = makeSync(store, fake, {});
        sync.syncNow();
        fake.last().done(ok(7, [theirs, mine]));
        compare(sync.nextDelayMs, sync.pollMs);
        sync.localChanged();
        compare(sync.nextDelayMs, sync.pollMs, "the sync's own write does not schedule another");
        store.history = JSON.stringify([theirs, mine, entry(300, minutesAgo(1), "")]);
        sync.localChanged();
        compare(sync.nextDelayMs, sync.debounceMs);
    }

    function test_refusedCommitDoesNotMoveTheBaseline() {
        var mine = entry(1500, minutesAgo(30), "a");
        var theirs = entry(1200, minutesAgo(90), "b");
        var store = makeStore(JSON.stringify([mine]));
        var fake = makeTransport();
        // The owner's write path refuses (main.qml's guard: no longer the primary).
        var sync = makeSync(store, fake, { "commitHistory": function() {
            return false;
        } });
        sync.syncNow();
        fake.last().done(ok(7, [theirs, mine]));
        compare(store.baseWrites, 0);
        compare(sync.status, "retrying");
    }
}
