import "HistorySyncLogic.js" as SyncLogic
import QtQml

// Background sync of finished-session history with one HTTPS endpoint. The policy - what
// may be merged, what is a conflict, what the baseline means - is HistorySyncLogic.js and
// HistoryTransfer.prepareSync(); this file keeps the schedule and the state, and hands each
// request to a transport (HistorySyncTransport.qml in the applet, a fake in the tests).
//
// The owner (main.qml) supplies four functions and decides when this copy is allowed to run
// at all (owner): only the primary copy of the widget, and only once its deferred startup
// is over, so nothing here sits on plasmashell's startup path (#59). Everything is
// asynchronous: no request, failure or timeout ever touches the timer.
//
//   readHistory()        the shared history string, as it is right now
//   commitHistory(json)  replace the shared history; returns whether it changed
//   readBase()           the stored baseline (history_sync_base)
//   writeBase(value)     store a new baseline
//
// The transport is an object with
//
//   send(method, url, token, body, done) -> handle with cancel()
//
// which calls done({ status, body }) for an HTTP answer or done({ status: 0, error }) for
// none, at most once and never after cancel(). It must not follow redirects: Qt's own
// XMLHttpRequest does, to any scheme and host, re-sending the Authorization header and the
// body (qqmlxmlhttprequest.cpp, finished()), which is why it is not used.
//
// What this will not do:
//
//   * write anything, here or remotely, on a conflict or a history it cannot read. It
//     keeps polling (read-only) and reports status "conflict" / "invalid" until the two
//     sides agree again;
//   * overwrite local work done while a request was in flight: when the request comes
//     back, the history is read again and anything new is merged on top (settle());
//   * act on a stale answer: every request carries the attempt generation it was made
//     under, and a config change, an owner change, a timeout or shutdown moves that on -
//     and nothing is written unless this copy still owns sync when the answer arrives;
//   * follow a redirect. A 3xx stops sync for that endpoint and token until either
//     changes, status "redirected". The endpoint must not redirect;
//   * log. No console output at all, so neither the token nor any history reaches the
//     journal.
QtObject {
    id: sync

    property string endpoint: ""
    property string token: ""
    property bool owner: false
    property var transport: null

    property var readHistory: null
    property var commitHistory: null
    property var readBase: null
    property var writeBase: null

    // Seams for the tests.
    property var clock: function() {
        return new Date();
    }
    property var random: Math.random

    // Schedule. pollMs picks up other machines' sessions; a local change goes out after
    // debounceMs so a burst of edits (a task switch records two entries) is one request.
    property int startDelayMs: 2000
    property int debounceMs: 5000
    property int pollMs: 10 * 60 * 1000
    property int refreshMinMs: 60 * 1000
    // Longer than the helper's own 30 s limit, so the helper normally answers "offline"
    // itself; this only catches a helper that never returns at all.
    property int requestTimeoutMs: 45 * 1000

    // For the settings page and the tests. status is one of
    //   "disabled"      not configured (blank or invalid URL / token)
    //   "inactive"      configured, but this copy does not own sync (a follower, or startup
    //                   is not finished)
    //   "idle"          waiting for the first attempt
    //   "syncing"       a request is in flight
    //   "ok"            the last attempt finished in agreement with the server
    //   "offline"       no connection / timeout; retrying with backoff
    //   "retrying"      the server was busy (409, 429) or local changed mid-flight
    //   "error"         an unexpected answer; retrying with backoff
    //   "unavailable"   no transport, no python3 or no helper; retrying with backoff
    //   "unauthorized"  401 / 403; retrying with backoff - fix the token
    //   "conflict"      the histories disagree in a way that cannot be merged safely
    //   "invalid"       local history unreadable, too large, or the remote one malformed
    //   "redirected"    the endpoint redirected; stopped until URL or token changes
    // reason is a short code for "conflict" / "invalid" (never data).
    property string status: "disabled"
    property string reason: ""
    property double lastSyncedAt: 0
    readonly property bool needsAttention: status === "conflict" || status === "invalid"
        || status === "unauthorized" || status === "redirected" || status === "unavailable"
    property int nextDelayMs: -1

    property int _generation: 0
    property var _handle: null
    property var _ticket: null
    property bool _busy: false
    property bool _pending: false
    property int _failures: 0
    property double _dueAt: 0
    property double _lastAttemptAt: 0
    property string _lastLocal: ""
    property bool _lastLocalKnown: false
    property string _haltedKey: ""

    readonly property bool configured: SyncLogic.configured(endpoint, token)

    property Timer _timer: Timer {
        repeat: false
        onTriggered: sync._run()
    }

    property Timer _watchdog: Timer {
        repeat: false
        interval: sync.requestTimeoutMs
        onTriggered: sync._timedOut()
    }

    onEndpointChanged: _restart()
    onTokenChanged: _restart()
    onOwnerChanged: _restart()
    onTransportChanged: _restart()
    Component.onCompleted: _restart()
    Component.onDestruction: shutdown()

    function _key() {
        return endpoint + "\n" + token;
    }

    // Computed afresh rather than read from configured: _restart() runs from the endpoint and
    // token change handlers, which may fire before that binding has caught up.
    function _configured() {
        return SyncLogic.configured(endpoint, token);
    }

    function _active() {
        return owner && _configured() && transport !== null && _haltedKey !== _key();
    }

    // A fresh start: whatever was in flight is dropped and its answer will be ignored.
    function _restart() {
        _generation++;
        _cancelRequest();
        _timer.stop();
        _busy = false;
        _pending = false;
        _failures = 0;
        _lastLocalKnown = false;
        reason = "";
        nextDelayMs = -1;
        if (!_configured()) {
            status = "disabled";
            return;
        }
        if (_haltedKey !== "" && _haltedKey !== _key())
            _haltedKey = "";
        if (_haltedKey === _key()) {
            status = "redirected";
            return;
        }
        if (!owner) {
            status = "inactive";
            return;
        }
        if (transport === null) {
            status = "unavailable";
            return;
        }
        status = "idle";
        _schedule(startDelayMs, true);
    }

    // Stops everything for good; called when the applet goes away.
    function shutdown() {
        _generation++;
        _cancelRequest();
        _timer.stop();
        _busy = false;
        _pending = false;
    }

    function _cancelRequest() {
        _watchdog.stop();
        var handle = _handle;
        _handle = null;
        _ticket = null;
        if (handle && typeof handle.cancel === "function") {
            try {
                handle.cancel();
            } catch (e) {
            }
        }
    }

    function _schedule(ms, force) {
        var due = Date.now() + ms;
        if (!force && _timer.running && _dueAt <= due)
            return;
        _dueAt = due;
        nextDelayMs = ms;
        _timer.interval = Math.max(0, ms);
        _timer.restart();
    }

    // The shared history changed. Our own commit is recognised and ignored; anything else is
    // sent after the debounce - unless a backoff is running, which a local edit must not cut
    // short - or, mid-flight, straight after the current attempt.
    function localChanged() {
        if (!_active() || typeof readHistory !== "function")
            return;
        if (_lastLocalKnown && readHistory() === _lastLocal)
            return;
        if (_busy) {
            _pending = true;
            return;
        }
        if (_failures === 0)
            _schedule(debounceMs, false);
    }

    // The popup was opened: fetch now if the last attempt is old enough, so the stats show
    // the other machines' sessions. Never during a backoff.
    function refresh() {
        if (!_active() || _busy || _failures > 0)
            return;
        if (Date.now() - _lastAttemptAt < refreshMinMs)
            return;
        _schedule(0, false);
    }

    // Runs an attempt now, if one may run. For tests and an explicit "sync now".
    function syncNow() {
        _timer.stop();
        _run();
    }

    function _run() {
        if (!_active())
            return;
        if (_busy) {
            _pending = true;
            return;
        }
        if (typeof readHistory !== "function" || typeof commitHistory !== "function"
            || typeof readBase !== "function" || typeof writeBase !== "function")
            return;
        var generation = _generation;
        var original = readHistory();
        _busy = true;
        _pending = false;
        _lastAttemptAt = Date.now();
        status = "syncing";
        _send("GET", "", generation, function(result) {
            sync._afterGet(original, result);
        });
    }

    // Whether an answer made under generation may still be acted on.
    function _current(generation) {
        return generation === _generation && _active();
    }

    function _send(method, body, generation, done) {
        var ticket = {};
        _ticket = ticket;
        _watchdog.interval = requestTimeoutMs;
        _watchdog.restart();
        var handle = null;
        try {
            handle = transport.send(method, endpoint, token, body, function(result) {
                // Cancelled, timed out or superseded: someone else already moved on.
                if (sync._ticket !== ticket)
                    return;
                sync._ticket = null;
                sync._handle = null;
                sync._watchdog.stop();
                if (!sync._current(generation)) {
                    sync._busy = false;
                    return;
                }
                done(result);
            });
        } catch (e) {
            handle = null;
            if (_ticket === ticket) {
                _ticket = null;
                _watchdog.stop();
                _failed("unavailable", "");
            }
            return;
        }
        // A transport may answer before send() returns; then there is nothing to cancel.
        if (_ticket === ticket)
            _handle = handle;
    }

    function _timedOut() {
        if (!_ticket)
            return;
        // Moved on first, so a late answer is ignored.
        _generation++;
        _cancelRequest();
        _failed("offline", "");
    }

    function _afterGet(original, result) {
        var kind = SyncLogic.classifyResult(result);
        if (kind !== "ok") {
            _failed(kind, "");
            return;
        }
        var snapshot = SyncLogic.parseSnapshot(result.body);
        if (!snapshot.ok) {
            _halt("invalid", "remote-" + snapshot.reason);
            return;
        }
        var plan = SyncLogic.planAfterGet(original, snapshot, readBase(), endpoint, clock());
        if (plan.action === "halt") {
            _halt(plan.reason === "conflict" ? "conflict" : "invalid", plan.reason);
            return;
        }
        if (plan.action === "accept") {
            _finish(original, plan.history, plan.revision);
            return;
        }
        _send("PUT", plan.body, _generation, function(response) {
            sync._afterPut(original, plan, response);
        });
    }

    function _afterPut(original, plan, result) {
        var kind = SyncLogic.classifyResult(result);
        if (kind !== "ok") {
            _failed(kind, "");
            return;
        }
        var confirmed = SyncLogic.confirmPut(plan.history, plan.revision, result.body, clock());
        if (!confirmed.ok) {
            _failed("error", "");
            return;
        }
        _finish(original, plan.history, confirmed.revision);
    }

    // The server holds agreed at revision. Bring the local copy in line without losing what
    // was recorded meanwhile, and only then move the baseline.
    function _finish(original, agreed, revision) {
        var now = clock();
        var current = readHistory();
        var settled = SyncLogic.settle(original, current, agreed, now);
        _busy = false;
        if (!settled.ok) {
            // Local changed in a way that cannot be folded in against this answer. Nothing
            // is written and the baseline stays where it was; the next attempt reads both
            // sides afresh and, if they really disagree, reports the conflict.
            status = "retrying";
            _pending = false;
            _schedule(debounceMs, true);
            return;
        }
        if (settled.commit !== null) {
            _lastLocal = settled.commit;
            _lastLocalKnown = true;
            commitHistory(settled.commit);
            if (!SyncLogic.sameHistory(readHistory(), settled.commit, now)) {
                // Refused (no primary any more) or changed again: do not claim agreement.
                status = "retrying";
                _lastLocalKnown = false;
                _schedule(debounceMs, true);
                return;
            }
        }
        writeBase(SyncLogic.makeBase(endpoint, revision, agreed));
        _lastLocal = readHistory();
        _lastLocalKnown = true;
        _failures = 0;
        reason = "";
        status = "ok";
        lastSyncedAt = now.getTime();
        var again = settled.retry || _pending;
        _pending = false;
        _schedule(again ? 0 : pollMs, true);
    }

    // Nothing may be written until the two sides agree again. Polling continues read-only,
    // at the normal pace, and a local edit (which may resolve it) triggers an attempt too.
    function _halt(newStatus, code) {
        _busy = false;
        _pending = false;
        _failures = 0;
        _lastLocalKnown = false;
        reason = code;
        status = newStatus;
        _schedule(pollMs, true);
    }

    function _failed(kind, code) {
        _busy = false;
        _pending = false;
        reason = code;
        if (kind === "redirected") {
            _haltedKey = _key();
            _timer.stop();
            nextDelayMs = -1;
            status = "redirected";
            return;
        }
        _failures++;
        status = kind === "busy" ? "retrying" : kind;
        _schedule(SyncLogic.backoffMs(_failures, random), true);
    }
}
