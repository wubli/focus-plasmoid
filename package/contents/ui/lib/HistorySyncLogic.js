.pragma library
.import "timer.js" as TimerLogic
.import "HistoryTransfer.js" as HistoryTransfer

// The decisions behind background history sync, kept apart from HistorySync.qml so they
// can be tested without a network or Plasma. Nothing here talks to anything: it checks the
// configuration, reads and writes the wire shapes, and tells the caller what to do next.
//
// The endpoint is one resource, GET and PUT on the same URL:
//
//     GET  /v1/history  ->  200 {"revision": <n>, "history": <envelope>}
//     PUT  /v1/history      {"revision": <n read last>, "history": <merged envelope>}
//                       ->  200 {"revision": <n + 1>, "history": <envelope as stored>}
//                       ->  409 somebody wrote since <n>; read again and retry
//
// <envelope> is exactly HistoryTransfer's file - {"format":"fokus-history","version":1,
// "entries":[...]} - so the server stores what a manual export would have written and the
// same validation applies to both. A fresh server answers revision 0 and no entries.
//
// Only finished-session history travels. The running session, the task list and the
// settings never leave the machine: they are per machine, and a stale running timer arriving
// from somewhere else would be worse than none.
//
// The baseline. History has no entry IDs, so renaming a task on one machine rewrites
// entries the other machine already has; merged naively that looks like two sessions in the
// same millisecond and prepareSync() refuses it as a conflict - forever, after an ordinary
// rename. Passing it the last history both ends agreed on lets it see which side changed.
// That baseline is stored per widget in history_sync_base as {url, revision, history}:
// scoped to the endpoint, so a different server never inherits it, and to the revision, so
// a server that went backwards (restored, reset) is not treated as a descendant of it. The
// token is deliberately not part of it - the caller clears the baseline when the token
// changes instead of keeping a second copy of a secret. A missing or unusable baseline is
// "", which prepareSync() reads as a first sync: union, and refuse anything it cannot tell.

var PATH = "/v1/history";
var SCHEME = "https://";
// The same bounds the helper and the Worker check, so a token this side accepts is never
// refused there for its shape.
var MIN_TOKEN_LENGTH = 32;
var MAX_TOKEN_LENGTH = 1024;
var MAX_URL_LENGTH = 2048;
// The response wraps an envelope HistoryTransfer caps at MAX_FILE_LENGTH; the wrapper is
// a revision number and two keys.
var MAX_RESPONSE_LENGTH = HistoryTransfer.MAX_FILE_LENGTH + 64;

// Retry timing. A failure waits RETRY_BASE_MS, doubling each time, up to RETRY_MAX_MS, with
// +/-20% jitter so two machines that collided (409) do not collide again in lockstep.
var RETRY_BASE_MS = 15 * 1000;
var RETRY_MAX_MS = 30 * 60 * 1000;

function isPlainObject(value) {
    return value !== null && typeof value === "object" && !Array.isArray(value);
}

// A full https URL whose path is exactly /v1/history - the path the Worker serves and the
// helper checks: no credentials in it, no query, no fragment, no whitespace. http is
// refused outright - the bearer token and the history would cross the network in the clear.
function checkEndpoint(url) {
    if (typeof url !== "string" || url.length === 0 || url.length > MAX_URL_LENGTH)
        return false;
    if (url.indexOf(SCHEME) !== 0)
        return false;
    if (/[\s\u0000-\u001f\u007f?#\\]/.test(url))
        return false;
    var rest = url.substring(SCHEME.length);
    var slash = rest.indexOf("/");
    if (slash <= 0)
        return false;
    var authority = rest.substring(0, slash);
    var path = rest.substring(slash);
    if (authority.indexOf("@") !== -1 || !/^[A-Za-z0-9.-]+(:[0-9]{1,5})?$/.test(authority))
        return false;
    return path === PATH;
}

// Sent as "Authorization: Bearer <token>", so it must be one header-safe word: 32 to 1024
// visible ASCII characters - no spaces, nothing that could end the header line.
function checkToken(token) {
    return typeof token === "string" && token.length >= MIN_TOKEN_LENGTH
        && token.length <= MAX_TOKEN_LENGTH && /^[\x21-\x7e]+$/.test(token);
}

function configured(url, token) {
    return checkEndpoint(url) && checkToken(token);
}

// A response body as { ok, revision, file } - file being the envelope re-serialized for
// prepareSync() - or { ok: false, reason }. Exactly the two keys of the contract: anything
// else did not come from this API, and guessing at it is how a wrong server gets written to.
// The envelope itself is checked by prepareSync().
function parseSnapshot(text) {
    if (typeof text !== "string" || text === "")
        return { "ok": false, "reason": "malformed" };
    if (text.length > MAX_RESPONSE_LENGTH)
        return { "ok": false, "reason": "too-large" };
    var parsed;
    try {
        parsed = JSON.parse(text);
    } catch (e) {
        return { "ok": false, "reason": "malformed" };
    }
    if (!isPlainObject(parsed) || Object.keys(parsed).length !== 2)
        return { "ok": false, "reason": "malformed" };
    if (!isRevision(parsed.revision) || !isPlainObject(parsed.history))
        return { "ok": false, "reason": "malformed" };
    return { "ok": true, "revision": parsed.revision, "file": JSON.stringify(parsed.history) };
}

function isRevision(value) {
    return typeof value === "number" && isFinite(value) && Math.floor(value) === value
        && value >= 0 && value <= 9007199254740991;
}

// The baseline to merge against, or "" when there is none usable: none stored, stored for
// another endpoint, unreadable, or newer than what the server now says it has.
function baseFor(stored, endpoint, remoteRevision) {
    if (typeof stored !== "string" || stored === "")
        return "";
    var parsed;
    try {
        parsed = JSON.parse(stored);
    } catch (e) {
        return "";
    }
    if (!isPlainObject(parsed) || parsed.url !== endpoint || typeof parsed.history !== "string")
        return "";
    if (!isRevision(parsed.revision) || parsed.revision > remoteRevision)
        return "";
    return parsed.history;
}

function makeBase(endpoint, revision, historyJson) {
    return JSON.stringify({ "url": endpoint, "revision": revision, "history": historyJson });
}

// The entries an envelope file holds, as a history string, or null if it is not one.
function entriesOf(fileJson) {
    try {
        var parsed = JSON.parse(fileJson);
        if (isPlainObject(parsed) && Array.isArray(parsed.entries))
            return JSON.stringify(parsed.entries);
    } catch (e) {
    }
    return null;
}

// Whether two stored histories hold the same entries within the retention window,
// regardless of order or the order of keys within an entry.
function sameHistory(leftJson, rightJson, now) {
    return canonicalKeys(leftJson, now) === canonicalKeys(rightJson, now);
}

function canonicalKeys(json, now) {
    var entries = TimerLogic.pruneHistory(TimerLogic.parseHistory(json).filter(function(e) {
        return e !== null && typeof e === "object";
    }), now);
    return keysForEntries(entries);
}

function keysForEntries(entries) {
    var keys = [];
    for (var i = 0; i < entries.length; i++)
        keys.push(TimerLogic.historyEntryKey(entries[i]));
    keys.sort();
    return keys.join("\n");
}

// The PUT body, or "" when the history cannot be sent (not a valid history, or larger than
// the file limit). The envelope string is spliced in as it is, so what is sent is
// byte-for-byte what exportHistory() makes.
function putBody(revision, historyJson) {
    var envelope = HistoryTransfer.exportHistory(historyJson);
    if (envelope === "" || !isRevision(revision))
        return "";
    return "{\"revision\":" + revision + ",\"history\":" + envelope + "}";
}

// What to do with a GET. local is the shared history read when the sync began; snapshot is
// parseSnapshot()'s result. Returns one of:
//
//   { action: "halt", reason }              nothing may be written; reason is prepareSync()'s
//                                           ("conflict", "local-invalid", ...) or "too-large"
//   { action: "accept", history, revision } the server already holds the merge: nothing to
//                                           send, only (maybe) the local copy to update
//   { action: "put", history, revision, body }  send body; history is what it holds
function planAfterGet(local, snapshot, storedBase, endpoint, now) {
    var base = baseFor(storedBase, endpoint, snapshot.revision);
    var result = HistoryTransfer.prepareSync(local, snapshot.file, base, now);
    if (!result.ok)
        return { "action": "halt", "reason": result.reason };
    var remote = entriesOf(snapshot.file);
    // A server still holding entries past the retention window is sent the pruned history
    // even when the two agree on everything newer, so it does not keep sessions every client
    // has already dropped. Expired entries are never taken back locally either way: the
    // merge prunes them.
    if (remote !== null && sameHistory(result.history, remote, now) && !holdsExpired(remote, now))
        return { "action": "accept", "history": result.history, "revision": snapshot.revision };
    var body = putBody(snapshot.revision, result.history);
    if (body === "")
        return { "action": "halt", "reason": "too-large" };
    return { "action": "put", "history": result.history, "revision": snapshot.revision, "body": body };
}

// Whether a history holds anything retention would drop as of now.
function holdsExpired(json, now) {
    var entries = TimerLogic.parseHistory(json);
    return TimerLogic.pruneHistory(entries, now).length !== entries.length;
}

// Checks a PUT's 200 answer against what was sent: a well-formed snapshot one revision on
// from the one the PUT was made against, holding the same entries. Anything else - a
// server that skipped a revision (another write slipped in) or answered with some other
// history - is not a confirmation of this write, and the baseline must not move on it.
function confirmPut(sentHistory, sentRevision, responseText, now) {
    var snapshot = parseSnapshot(responseText);
    if (!snapshot.ok)
        return snapshot;
    if (!isRevision(sentRevision) || snapshot.revision !== sentRevision + 1)
        return { "ok": false, "reason": "mismatch" };
    var valid = HistoryTransfer.prepareSync("", snapshot.file, "", now);
    if (!valid.ok)
        return valid;
    // This acknowledges an exact upload, not a local view of the retention
    // window. An entry may have aged out during the request itself.
    var remote = TimerLogic.parseHistory(entriesOf(snapshot.file));
    if (keysForEntries(TimerLogic.parseHistory(sentHistory)) !== keysForEntries(remote))
        return { "ok": false, "reason": "mismatch" };
    return snapshot;
}

// The last step, once the server is known to hold agreed. originalLocal is the shared
// history the sync started from, currentLocal what it is now. Returns
//
//   { ok: true, commit, retry }   commit: the history to write locally, or null if the
//                                 local copy already matches; the baseline may move to
//                                 agreed. retry: local holds work the server does not yet
//                                 have, so sync again straight away.
//   { ok: false, reason }         local changed underneath and the change cannot be folded
//                                 in safely: write nothing, keep the old baseline, retry.
//
// A session recorded, or a task renamed, while the request was in flight is the case this
// exists for. That edit is newer than anything the server sent, so it is merged on top with
// originalLocal as the common base - exactly what changed locally since the request left -
// and never simply overwritten by agreed.
function settle(originalLocal, currentLocal, agreed, now) {
    if (currentLocal === originalLocal) {
        return { "ok": true, "commit": sameHistory(agreed, currentLocal, now) ? null : agreed, "retry": false };
    }
    var file = HistoryTransfer.exportHistory(agreed);
    if (file === "")
        return { "ok": false, "reason": "too-large" };
    var result = HistoryTransfer.prepareSync(currentLocal, file, originalLocal, now);
    if (!result.ok)
        return { "ok": false, "reason": result.reason };
    var unchanged = sameHistory(result.history, currentLocal, now);
    return {
        "ok": true,
        "commit": unchanged ? null : result.history,
        "retry": !sameHistory(result.history, agreed, now)
    };
}

// What an HTTP status means for the schedule.
//
//   "ok"            200
//   "offline"       0: no connection, DNS, TLS failure, timeout, abort
//   "unauthorized"  401, 403
//   "busy"          409 (on PUT: somebody wrote first), 429
//   "redirected"    any 3xx: the helper never follows one, and neither does the sync
//   "error"         anything else
function classifyStatus(status) {
    if (status === 200)
        return "ok";
    if (!status)
        return "offline";
    if (status === 401 || status === 403)
        return "unauthorized";
    if (status === 409 || status === 429)
        return "busy";
    if (status >= 300 && status < 400)
        return "redirected";
    return "error";
}

// What a transport result means for the schedule: classifyStatus() for an HTTP answer, and
// for a request that never got one, the helper's error code - "offline" (no connection,
// DNS, TLS, timeout), "unavailable" (no python3, no helper, no spool), anything else
// "error".
function classifyResult(result) {
    if (!isPlainObject(result))
        return "error";
    if (result.status === 0) {
        if (result.error === "offline" || result.error === "unavailable")
            return result.error;
        return "error";
    }
    return classifyStatus(result.status);
}

// --- the private spool (see HistorySyncTransport.qml) ---------------------------------
//
// Nothing secret goes on a command line: every local user can read another's process
// arguments, and one argument is capped at 128 KiB besides. The request - method, URL,
// token, body - is written instead to a file in a fresh 0700 directory, as the hex of its
// UTF-8 so the INI writer has nothing to escape, and only the directory's path is passed to
// the helper.

var HELPER_ERRORS = ["offline", "invalid", "too-large", "unavailable"];

// The hex of the UTF-8 of method \n url \n token \n body, or "" if any part is not a
// string, a header line contains a line break, or the body is not valid UTF-16 (a lone
// surrogate, which has no UTF-8 form).
function encodeRequest(method, url, token, body) {
    var head = [method, url, token];
    for (var i = 0; i < head.length; i++) {
        if (typeof head[i] !== "string" || /[\r\n]/.test(head[i]))
            return "";
    }
    if (typeof body !== "string")
        return "";
    var encoded;
    try {
        encoded = encodeURIComponent(head.join("\n") + "\n" + body);
    } catch (e) {
        return "";
    }
    var out = [];
    for (var k = 0; k < encoded.length;) {
        if (encoded.charAt(k) === "%") {
            out.push(encoded.substr(k + 1, 2).toLowerCase());
            k += 3;
        } else {
            var code = encoded.charCodeAt(k);
            out.push((code < 16 ? "0" : "") + code.toString(16));
            k++;
        }
    }
    return out.join("");
}

// Whether path is what the spool allocation (mktemp -d .../fokus-sync.XXXXXX) prints: an
// absolute path of plain characters, with no "." or ".." segment, ending in a fokus-sync.
// directory. Nothing is ever written to or removed from anything else.
function isSpoolDir(path) {
    if (typeof path !== "string" || path.length > 512)
        return false;
    if (!/^(\/[A-Za-z0-9._-]+)*\/fokus-sync\.[A-Za-z0-9]{6,}$/.test(path))
        return false;
    var parts = path.split("/");
    for (var i = 1; i < parts.length; i++) {
        if (parts[i] === "." || parts[i] === "..")
            return false;
    }
    return true;
}

// One shell word. Only ever given the helper's path and a checked spool directory.
function shellQuote(word) {
    return "'" + ("" + word).replace(/'/g, "'\"'\"'") + "'";
}

// The helper includes the body only on HTTP 200. Other HTTP answers carry just the
// status (redirects are reported, never followed). Transport errors carry status 0.
function parseReply(exitCode, stdout) {
    var text = typeof stdout === "string" ? stdout.trim() : "";
    if (text === "" || text.length > MAX_RESPONSE_LENGTH * 7 + 64)
        return { "status": 0, "error": "unavailable" };
    var parsed;
    try {
        parsed = JSON.parse(text);
    } catch (e) {
        return { "status": 0, "error": "unavailable" };
    }
    if (!isPlainObject(parsed) || typeof parsed.status !== "number")
        return { "status": 0, "error": "unavailable" };
    if (parsed.status === 0) {
        var error = HELPER_ERRORS.indexOf(parsed.error) === -1 ? "unavailable" : parsed.error;
        return { "status": 0, "error": error };
    }
    if (exitCode !== 0 || Math.floor(parsed.status) !== parsed.status
        || parsed.status < 100 || parsed.status > 599)
        return { "status": 0, "error": "unavailable" };
    if (parsed.status !== 200)
        return { "status": parsed.status, "body": "" };
    if (typeof parsed.body !== "string")
        return { "status": 0, "error": "unavailable" };
    return { "status": 200, "body": parsed.body };
}

// Delay before retry number failures (1 = first retry). random is Math.random or a stub.
function backoffMs(failures, random) {
    var n = Math.max(1, Math.min(failures, 20));
    var delay = Math.min(RETRY_MAX_MS, RETRY_BASE_MS * Math.pow(2, n - 1));
    var r = typeof random === "function" ? random() : 0.5;
    return Math.round(delay * (0.8 + 0.4 * r));
}
