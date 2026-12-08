.pragma library
.import "timer.js" as TimerLogic
.import "tasks.js" as Tasks
.import "HistoryTransfer.js" as HistoryTransfer

// One timer for every copy of the widget in the same plasmashell.
//
// Two Fokus widgets - one on each panel, say - used to be two independent timers with two
// histories: starting one left the other idle, and the stats page of each showed half the
// day. A plasmashell runs every applet in one QQmlEngine (libplasma 6.7), and a
// `.pragma library` script is instantiated once per engine and shared by everything that
// imports it, so this file is the one place every copy can see. It is a registry and a
// switchboard, nothing more: it owns no timer and runs no side effect.
//
// The rules, which main.qml relies on:
//
//   * Exactly one registered copy is the primary. It alone runs the countdown, ends
//     sessions, records history, saves the session, raises notifications, plays sounds,
//     runs scripts, holds the do-not-disturb inhibitor and puts up the break overlay -
//     so none of that ever happens twice.
//   * Every other copy is a follower. It shows what the primary publishes and sends every
//     action the user takes - start, skip, a task switch, a task list edit - to the primary
//     through send(). It never runs one itself.
//   * The primary publishes the shared data (history, task list, current task, the saved
//     session) and a compact view snapshot. Each follower writes the shared data into its
//     own configuration as well, so removing the primary, or restarting plasmashell, loses
//     nothing: any copy can carry on from what it has.
//   * When the primary goes, the next copy in registration order is promoted. It is told
//     through hubPromote() and picks the session up from the last saved checkpoint, the
//     way a plasmashell restart would - no start notification, no start script, no
//     autostart. A session in progress keeps the mode and session count it was running
//     under, adopted into the promoted copy's settings if they differed (checkpointPlan()).
//
// A sink - normally the applet's root item - is anything with these methods:
//
//   hubReceive(fields)      shared data changed; fields holds only what changed, from
//                           history, tasks, taskLabel, session and view - and syncBase:
//                           true when the history sync baseline may have changed, which
//                           the sink then asks claimSyncBase() for (see below)
//   hubCommand(name, args)  primary only: a follower's action to carry out
//   hubPromote()            this copy is now the primary
//
// Calls into a sink are guarded, so one copy throwing cannot stop the others hearing.

var clients = [];
var primaryId = -1;
var nextClientId = 1;
var shared = emptyShared();

function emptyShared() {
    return {
        "history": "",
        "tasks": "",
        "taskLabel": "",
        "session": "",
        "view": null
    };
}

// The fields a primary may publish and a sink may receive, in delivery order. History and
// tasks go before the view, so a follower that redraws on the view already has them.
var SHARED_KEYS = ["history", "tasks", "taskLabel", "session", "view"];

function resetForTests() {
    clients = [];
    primaryId = -1;
    nextClientId = 1;
    shared = emptyShared();
    syncBase = emptySyncBase();
}

function indexOfClient(id) {
    for (var i = 0; i < clients.length; i++) {
        if (clients[i].id === id)
            return i;
    }
    return -1;
}

function clientById(id) {
    var index = indexOfClient(id);
    return index < 0 ? null : clients[index];
}

function call(client, method, args) {
    if (!client || !client.sink)
        return false;
    try {
        var fn = client.sink[method];
        if (typeof fn !== "function")
            return false;
        fn.apply(client.sink, args || []);
        return true;
    } catch (e) {
        console.warn("Fokus: hub call " + method + " failed: " + e);
        return false;
    }
}

// mergeHistory() prunes against a Date; callers here may pass a Date or milliseconds.
function asDate(now) {
    if (now && typeof now.getTime === "function")
        return now;
    return new Date(typeof now === "number" ? now : Date.now());
}

function hasEntries(historyJson) {
    return TimerLogic.parseHistory(historyJson).length > 0;
}

// Set, but not a JSON array: what parseHistory() quietly reads as no history at all.
function isUnreadableHistory(historyJson) {
    if (typeof historyJson !== "string" || historyJson === "")
        return false;
    try {
        return !Array.isArray(JSON.parse(historyJson));
    } catch (e) {
        return true;
    }
}

// Folds another copy's task list into this one, for the same migration mergeHistory()
// serves: two widgets that kept lists of their own. A task is matched by title, because
// history names its task by title and two rows with one title would compete for the same
// sessions (see Tasks.addTask). Rows only the other side has are appended with fresh ids;
// a title on both sides keeps this side's row as it is. Returns baseJson itself when
// nothing was added, so the caller can tell nothing changed.
function mergeTasks(baseJson, otherJson) {
    var other = Tasks.parseTasks(otherJson);
    if (other.length === 0)
        return baseJson || "";
    var base = Tasks.parseTasks(baseJson);
    var titles = {};
    for (var i = 0; i < base.length; i++)
        titles[base[i].title] = true;
    var added = false;
    for (var k = 0; k < other.length; k++) {
        if (titles[other[k].title])
            continue;
        base.push({
            "id": Tasks.nextId(base),
            "title": other[k].title,
            "done": other[k].done,
            "archived": other[k].archived
        });
        titles[other[k].title] = true;
        added = true;
    }
    return added ? Tasks.serializeTasks(base) : (baseJson || "");
}

function copyShared(onlyKeys) {
    var out = {};
    var keys = onlyKeys || SHARED_KEYS;
    for (var i = 0; i < keys.length; i++)
        out[keys[i]] = shared[keys[i]];
    return out;
}

// Delivers fields to every client except exceptId. A primary hears shared-data changes it
// did not make itself (a registration merge, an import); view and session are its own, so
// it is never sent those.
function broadcast(fields, exceptId) {
    var forPrimary = {};
    var anyForPrimary = false;
    for (var key in fields) {
        if (key !== "view" && key !== "session") {
            forPrimary[key] = fields[key];
            anyForPrimary = true;
        }
    }
    // A copy, so a sink that unregisters while being told does not shift the loop.
    var targets = clients.slice();
    for (var i = 0; i < targets.length; i++) {
        if (targets[i].id === exceptId)
            continue;
        if (targets[i].id === primaryId) {
            if (anyForPrimary)
                call(targets[i], "hubReceive", [forPrimary]);
        } else {
            call(targets[i], "hubReceive", [fields]);
        }
    }
}

// Adds a copy. stored is what that copy has in its own configuration -
// { history, tasks, taskLabel, session } - and seeds the shared state when it is the
// first; a later copy's history and tasks are merged in once, here, so two widgets that
// kept separate records end up with one. Only once: merging again on every update would
// bring a renamed task's old title back from a stale copy (mergeHistory cannot tell a
// rename from a different session). With cloud history in play even that one merge is
// reconciled against the sync baseline instead - see "a late copy's history" below.
//
// stored may also carry the copy's history sync settings and baseline - syncEndpoint,
// syncToken, syncBase - which seed the shared baseline for the first copy and are offered
// for a later one (see "the history sync baseline" below).
//
// now is a Date or milliseconds. Returns the client id. Nothing is delivered to the new
// copy yet: it first has to learn its role (isPrimary) so it knows what to do with what
// it is sent, then calls sync().
function register(sink, stored, now) {
    var id = nextClientId++;
    stored = stored || {};
    clients.push({ "id": id, "sink": sink });
    if (primaryId < 0) {
        primaryId = id;
        // The primary's record is the record.
        shared.history = stored.history || "";
        shared.tasks = stored.tasks || "";
        shared.taskLabel = stored.taskLabel || "";
        shared.session = stored.session || "";
        syncBase = seedSyncBase(stored.syncEndpoint, stored.syncToken, stored.syncBase);
        return id;
    }
    var changed = {};
    var anyChange = false;
    // Merged against the baseline as it stood before this copy's own is offered below.
    if (isUnreadableHistory(stored.history)) {
        // Read as empty, it would be replaced by the shared history without a trace.
        clients[clients.length - 1].joinConflict = true;
    } else if (hasEntries(stored.history)) {
        var joined = joinHistory(shared.history, stored, asDate(now));
        if (joined.conflict)
            clients[clients.length - 1].joinConflict = true;
        if (joined.history !== shared.history) {
            shared.history = joined.history;
            changed.history = joined.history;
            anyChange = true;
        }
    }
    if (offerSyncBase(stored.syncEndpoint, stored.syncToken, stored.syncBase)) {
        changed.syncBase = true;
        anyChange = true;
    }
    var tasks = mergeTasks(shared.tasks, stored.tasks);
    if (tasks !== shared.tasks) {
        shared.tasks = tasks;
        changed.tasks = tasks;
        anyChange = true;
    }
    if (anyChange)
        broadcast(changed, id);
    return id;
}

// Hands a newly registered follower everything there is to show. Every owned field is
// sent, empty or not: an empty one is the primary's actual value - no task, no history, no
// session saved yet - and must replace whatever the follower kept from before it joined.
// Skipping them left a follower's old task selected under a primary set to "No task", and a
// promotion then made that stale task the shared one and filed sessions under it; an old
// session of its own would likewise be resumed in place of the primary's. Only the view is
// different: null means the primary has not published one, not that there is nothing to
// show, so it is left out until there is one.
function sync(id) {
    var client = clientById(id);
    if (!client || id === primaryId)
        return false;
    var fields = {
        "history": shared.history,
        "tasks": shared.tasks,
        "taskLabel": shared.taskLabel,
        "session": shared.session
    };
    if (shared.view !== null)
        fields.view = shared.view;
    // Only a prompt to ask claimSyncBase(), which hands the baseline to matching copies.
    if (syncBase.key !== "")
        fields.syncBase = true;
    return call(client, "hubReceive", [fields]);
}

// Removes a copy. When it was the primary, the oldest remaining widget is promoted and
// told so; returns the promoted id, or -1. With no widget left the shared state is
// dropped, so a widget added later starts from its own configuration again.
function unregister(id) {
    var index = indexOfClient(id);
    if (index < 0)
        return -1;
    clients.splice(index, 1);
    if (id !== primaryId)
        return -1;
    primaryId = clients.length ? clients[0].id : -1;
    if (primaryId < 0) {
        shared = emptyShared();
        syncBase = emptySyncBase();
        return -1;
    }
    var promoted = primaryId;
    call(clients[indexOfClient(promoted)], "hubPromote", []);
    return promoted;
}

function isPrimary(id) {
    return id >= 0 && id === primaryId;
}

function hasPrimary() {
    return primaryId >= 0;
}

function clientCount() {
    return clients.length;
}

// Whether anyone besides the primary is listening, so a lone widget can skip building
// view snapshots nobody reads.
function hasListeners() {
    return clients.length > (primaryId >= 0 ? 1 : 0);
}

// The primary records what changed; everyone else is told. Anything else calling this is
// refused, which is what keeps a follower from writing over the record.
function publish(id, fields) {
    if (!isPrimary(id) || !fields)
        return false;
    var delivered = {};
    var any = false;
    for (var i = 0; i < SHARED_KEYS.length; i++) {
        var key = SHARED_KEYS[i];
        if (fields.hasOwnProperty(key)) {
            shared[key] = fields[key];
            delivered[key] = fields[key];
            any = true;
        }
    }
    if (any)
        broadcast(delivered, id);
    return any;
}

// A follower's action, carried out by the primary. Returns false when there is no primary
// to do it, or the sender is the primary - which should simply act.
function send(id, name, args) {
    if (primaryId < 0 || id === primaryId)
        return false;
    return call(clientById(primaryId), "hubCommand", [name, args || []]);
}

// A copy of the shared state: { history, tasks, taskLabel, session, view }.
function snapshot() {
    return copyShared();
}

// Sets the record to exactly historyJson - for a caller that has already merged and
// validated it against snapshot().history in the same event, so nothing can have been
// recorded in between and merging again would only undo its choices (an entry it dropped
// coming back). Every copy is told, the primary included, which writes it to its
// configuration. Refused with no primary, since there is then no copy to keep it; returns
// whether the record changed.
function replaceHistory(historyJson) {
    if (primaryId < 0 || typeof historyJson !== "string")
        return false;
    if (historyJson === shared.history)
        return false;
    shared.history = historyJson;
    broadcast({ "history": historyJson }, -1);
    return true;
}

// --- the history sync baseline ---------------------------------------------------------
//
// History sync (HistorySync.qml) merges against a baseline: the last history this machine
// and the server agreed on, at a server revision, stored per widget in history_sync_base as
// {url, revision, history}. Only the primary syncs, so only the primary's baseline moves -
// and every other copy kept the one it had. When one of those later became the owner (a
// promotion, or simply loading first after a restart) it synced with the history the old
// primary had shared with it and a baseline from before that, and read the difference as
// its own edit: a task renamed X -> Y by the old owner, then back Y -> X on another
// computer, looked like "remote unchanged since base X, local Y" and Y went back over the
// newer rename. With no baseline at all, an ordinary rename after a promotion was refused
// as a conflict instead.
//
// So the baseline is mirrored like the history, but only between copies configured for the
// same sync: same endpoint AND same token. Another token on the same URL may be another
// account, whose history that baseline says nothing about, so a copy with other credentials
// is never sent one and never has its own touched. The token is compared here, in memory,
// and is not stored anywhere new: the hub holds it only to compare, sinks are only told
// that something changed (fields.syncBase === true) and ask claimSyncBase() for their own.
//
// The record:
//
//   key        endpoint + "\n" + token of the copy that set it ("" for none)
//   base       a baseline valid for that endpoint, or ""
//   revision   its revision, -1 for none
//   confirmed  whether the primary's sync confirmed it in this plasmashell
//
// Where it comes from, in order of authority:
//
//   1. publishSyncBase(): the primary's sync just agreed it with the server. Always taken.
//   2. the primary's own persisted baseline, at registration, promotion or a settings
//      change (setSyncCredentials()).
//   3. a follower's persisted baseline, offered at registration or on a settings change,
//      taken only while nothing has been confirmed yet and only at a strictly higher
//      revision: a copy that last synced later than the primary did knows more, but one
//      that missed a confirmation must never write over it.
//
// Every copy whose credentials match is then given the record (claimSyncBase()), the
// primary included, and stores it; an empty record is never handed out, so nothing is ever
// cleared this way.

var syncBase = emptySyncBase();

function emptySyncBase() {
    return { "key": "", "base": "", "revision": -1, "confirmed": false };
}

function syncKey(endpoint, token) {
    if (typeof endpoint !== "string" || endpoint === "" || typeof token !== "string" || token === "")
        return "";
    return endpoint + "\n" + token;
}

// The revision of a stored baseline that belongs to endpoint, or -1 if it is empty,
// unreadable, or recorded for another endpoint.
function baseRevision(base, endpoint) {
    if (typeof base !== "string" || base === "")
        return -1;
    var parsed;
    try {
        parsed = JSON.parse(base);
    } catch (e) {
        return -1;
    }
    if (parsed === null || typeof parsed !== "object" || parsed.url !== endpoint
        || typeof parsed.history !== "string")
        return -1;
    var revision = parsed.revision;
    if (typeof revision !== "number" || !isFinite(revision) || Math.floor(revision) !== revision || revision < 0)
        return -1;
    return revision;
}

function seedSyncBase(endpoint, token, base) {
    var key = syncKey(endpoint, token);
    var revision = key === "" ? -1 : baseRevision(base, endpoint);
    return {
        "key": key,
        "base": revision >= 0 ? base : "",
        "revision": revision,
        "confirmed": false
    };
}

// Takes a follower's baseline if rule 3 above allows; returns whether it did.
function offerSyncBase(endpoint, token, base) {
    var key = syncKey(endpoint, token);
    if (key === "" || key !== syncBase.key || syncBase.confirmed)
        return false;
    var revision = baseRevision(base, endpoint);
    if (revision < 0 || revision <= syncBase.revision)
        return false;
    syncBase = { "key": key, "base": base, "revision": revision, "confirmed": false };
    return true;
}

// The shared baseline for these credentials, or "" if there is none for them.
function syncBaseFor(endpoint, token) {
    var key = syncKey(endpoint, token);
    return key !== "" && key === syncBase.key ? syncBase.base : "";
}

// Primary only: the sync agreed base with the server under these credentials. Every
// follower configured the same way is told; returns whether it was taken.
function publishSyncBase(id, endpoint, token, base) {
    if (!isPrimary(id))
        return false;
    var key = syncKey(endpoint, token);
    var revision = key === "" ? -1 : baseRevision(base, endpoint);
    if (revision < 0)
        return false;
    syncBase = { "key": key, "base": base, "revision": revision, "confirmed": true };
    broadcast({ "syncBase": true }, id);
    return true;
}

// Primary only: its sync credentials are these now - at a promotion, or after its settings
// changed. The record stays as it is for the same credentials (a confirmed one included);
// for others it starts again from this copy's own baseline, and the followers are told so
// that any configured the same way can offer theirs.
function setSyncCredentials(id, endpoint, token, ownBase) {
    if (!isPrimary(id))
        return false;
    var key = syncKey(endpoint, token);
    if (key !== "" && key === syncBase.key) {
        offerSyncBase(endpoint, token, ownBase);
        return true;
    }
    syncBase = seedSyncBase(endpoint, token, ownBase);
    if (key !== "")
        broadcast({ "syncBase": true }, id);
    return true;
}

// What a copy should store as its baseline: the shared one, or null to leave its own as it
// is - because its credentials are not the record's, there is no shared one, or it already
// has it. A follower first offers its own (rule 3), and a successful offer is passed on to
// everyone else. Never returns "".
function claimSyncBase(id, endpoint, token, ownBase) {
    if (!clientById(id))
        return null;
    var key = syncKey(endpoint, token);
    if (key === "" || key !== syncBase.key)
        return null;
    if (!isPrimary(id) && offerSyncBase(endpoint, token, ownBase))
        broadcast({ "syncBase": true }, id);
    if (syncBase.base === "" || syncBase.base === ownBase)
        return null;
    return syncBase.base;
}

// Whether a follower about to take a different shared history must drop its own baseline
// first. The primary syncs under other credentials, so what it shares can hold another
// sync's renames and merges, which this copy's baseline knows nothing about: kept, it
// would one day read them as this copy's own edits and push them over newer remote ones.
// Without a baseline its next sync can only merge what is clearly mergeable and refuses
// the rest as a conflict - fail closed. A primary that does not sync at all is not a
// reason: everything it shares was recorded on this machine, which is exactly what a
// baseline expects to find changed.
function mustForgetSyncBase(endpoint, token, ownBase) {
    return typeof ownBase === "string" && ownBase !== "" && syncBase.key !== ""
        && syncKey(endpoint, token) !== syncBase.key;
}

// --- a late copy's history -------------------------------------------------------------
//
// A copy that joins with history of its own has it merged in once, at registration.
// Without sync that is a plain union (mergeHistory()), the migration two widgets with
// separate records always had. With cloud history in play - the hub holds a baseline, or
// the joining copy has one for its own endpoint - a union is no longer safe: a copy that
// was not loaded while a session was renamed X -> Y still holds X, the union keeps both,
// and the next sync sends that duplicate to every machine. So then the two are reconciled
// the way a sync reconciles them, by HistoryTransfer.prepareSync():
//
//   * distinct sessions on either side are all kept (offline or legacy records);
//   * a moment changed on one side only since the common baseline takes that side - the
//     shared rename above wins, and so does a correction only the joining copy made;
//   * a moment both sides changed differently is a real conflict. The shared history is
//     the canonical one and keeps its version; the joining copy's entries at those moments
//     are dropped from the shared record, and the rest of what it brings is still merged
//     in. Nothing is lost: the copy is flagged (takeJoinConflict()), and main.qml backs its
//     raw history up (appendJoinBackup()) before giving it the shared one, and tells the user.
//
// The common baseline is the older of the two copies' baselines when both are for the same
// endpoint and token: each history descends from its own baseline, and both baselines from
// the older one. Otherwise there is none, and only same-moment containment is accepted.

function baseHistory(base) {
    try {
        return JSON.parse(base).history;
    } catch (e) {
        return "";
    }
}

// Returns { history, conflict }: history is the shared history to keep, always safe to
// store; conflict says that some of the joining copy's history is NOT in it - a moment that
// conflicted, or a history that could not be read at all. The caller must then preserve
// the joining copy's raw history before anything replaces it (see takeJoinConflict()).
function joinHistory(sharedJson, stored, now) {
    var key = syncKey(stored.syncEndpoint, stored.syncToken);
    var ownRevision = key === "" ? -1 : baseRevision(stored.syncBase, stored.syncEndpoint);
    if (syncBase.base === "" && ownRevision < 0)
        return { "history": TimerLogic.mergeHistory(sharedJson, stored.history, now), "conflict": false };
    var ancestor = "";
    if (ownRevision >= 0 && key === syncBase.key && syncBase.revision >= 0)
        ancestor = baseHistory(ownRevision <= syncBase.revision ? stored.syncBase : syncBase.base);
    return reconcileJoin(sharedJson, stored.history, ancestor, now);
}

function groupByTime(entries) {
    var out = {};
    for (var i = 0; i < entries.length; i++) {
        var at = String(entries[i].at);
        if (!out[at])
            out[at] = [];
        out[at].push(entries[i]);
    }
    return out;
}

// The shared history with the joining one reconciled in, or the shared history unchanged
// when either cannot be read or nothing could be merged safely; as joinHistory() returns.
function reconcileJoin(sharedJson, joinerJson, ancestorJson, now) {
    var unmerged = { "history": sharedJson, "conflict": true };
    var file = HistoryTransfer.exportHistory(joinerJson);
    if (file === "")
        return unmerged;
    var whole = HistoryTransfer.prepareSync(sharedJson, file, ancestorJson, now);
    if (whole.ok)
        return { "history": whole.history, "conflict": false };
    if (whole.reason !== "conflict")
        return unmerged;
    // Drop the joining copy's entries at each moment that conflicts on its own, keep the
    // rest, and reconcile again.
    var theirs = groupByTime(TimerLogic.parseHistory(sharedJson));
    var mine = groupByTime(TimerLogic.parseHistory(joinerJson));
    var base = groupByTime(TimerLogic.parseHistory(ancestorJson));
    var kept = [];
    for (var at in mine) {
        if (!mine.hasOwnProperty(at))
            continue;
        if (theirs[at]) {
            var one = HistoryTransfer.prepareSync(JSON.stringify(theirs[at]),
                                                  HistoryTransfer.exportHistory(JSON.stringify(mine[at])),
                                                  JSON.stringify(base[at] || []), now);
            if (!one.ok)
                continue;
        }
        kept = kept.concat(mine[at]);
    }
    var retry = HistoryTransfer.prepareSync(sharedJson, HistoryTransfer.exportHistory(JSON.stringify(kept)),
                                            ancestorJson, now);
    return { "history": retry.ok ? retry.history : sharedJson, "conflict": true };
}

// Whether this copy's history conflicted when it joined, once: the flag is cleared by
// asking. main.qml asks straight after register() and, if so, backs the raw history up
// (appendJoinBackup()) before sync() hands it the shared one.
function takeJoinConflict(id) {
    var client = clientById(id);
    if (!client || client.joinConflict !== true)
        return false;
    client.joinConflict = false;
    return true;
}

// --- the join backup ---------------------------------------------------------------------
//
// history_sync_join_backup keeps the raw history of each copy whose join conflicted, so no
// session is lost to the shared record winning: {"version":1,"snapshots":[{"savedAt":<ms>,
// "history":<raw string>}]}. Only conflicting joins create a backup, exact repeats do not
// grow it, and neither a previous snapshot nor an unreadable previous archive is discarded.

// Returns { stored, archive, reason }: stored says the raw history is kept (just now or
// already); archive is the new value to write, or null to leave the stored one alone;
// reason is "stored" or "already".
function appendJoinBackup(archiveJson, rawHistory, nowMs) {
    var archive = { "version": 1, "snapshots": [] };
    if (typeof archiveJson === "string" && archiveJson !== "") {
        try {
            archive = JSON.parse(archiveJson);
        } catch (e) {
            archive = null;
        }
        if (archive === null || typeof archive !== "object" || archive.version !== 1
            || !Array.isArray(archive.snapshots))
            archive = { "version": 1, "snapshots": [], "previousArchive": archiveJson };
    }
    var raw = typeof rawHistory === "string" ? rawHistory : "";
    for (var i = 0; i < archive.snapshots.length; i++) {
        if (archive.snapshots[i] && archive.snapshots[i].history === raw)
            return { "stored": true, "archive": null, "reason": "already" };
    }
    archive.snapshots.push({ "savedAt": nowMs, "history": raw });
    return { "stored": true, "archive": JSON.stringify(archive), "reason": "stored" };
}

// --- pure decisions main.qml takes, here so they can be tested without Plasma ---------

// Whether this copy may run a side effect - a script, a notification, a sound, the
// do-not-disturb inhibitor, a media pause - right now. Not before construction has ended:
// the config handlers fire stop() while each widget is still loading, and that stop() used
// to run the stop script once per widget on every login. Its reset of the state still
// happens; only the side effects wait for a real transition. And never on a follower.
// constructed is set only after the copy has registered, so it also means "knows its role".
function mayRunSideEffects(constructed, follower) {
    return constructed === true && follower !== true;
}

// Whether a saved session holds anything worth carrying over: running, overrunning, past
// the first session, or paused part-way. An untouched first session is not, and there is
// nothing for a newly promoted copy to keep from it.
function sessionInProgress(session) {
    if (!session)
        return false;
    if (session.running || session.breakOvertime || session.stateVal !== 1)
        return true;
    var remaining = session.remainingMs || 0;
    if (session.countingUp)
        return remaining > 0;
    return remaining < session.initialSeconds * 1000;
}

// What a copy that is about to restore a checkpoint does with it - a copy promoted to
// primary, picking up from the old one, and a primary at a cold start, picking up from its
// own configuration after a plasmashell restart. Both may hold settings that are not the
// ones the session was running under: the promoted copy has whatever it had set before it
// ever followed, and the first copy to load after a restart is not necessarily the one
// that was the primary before it.
//
//   { resume, flowmodoro, sessions, adoptMode, adoptSessions }
//
//   resume         whether restoring the checkpoint makes sense. Promotion acts on it
//                  (restoreSession(); no start notification, script or autostart) rather
//                  than keep the fresh idle session it starts from; a cold start keeps its
//                  long-standing restoreSession() call either way.
//   flowmodoro     the mode the timer runs in from now on
//   sessions       the number of sessions in the cycle from now on
//   adoptMode      whether those differ from the copy's own settings (own is
//   adoptSessions  { flowmodoro, sessions }), which then have to be written to its
//                  configuration before restoring, so the session it resumes means the same
//                  thing under the settings it runs on
//
// A session in progress keeps the settings it was running under: stateVal and the
// direction of the count mean nothing without them. State 2 of a one-session cycle is a
// long break and of a four-session cycle a short one; a countdown is a pomodoro or a flow's
// break. Taking the copy's own settings would turn one into the other, or force the session
// to be thrown away - exactly the loss restoring exists to avoid. Where they come from, in
// order:
//
//   1. the checkpoint itself, which records both since they were added to it;
//   2. the shared view (promotion only), the mode and count every copy was showing;
//   3. the checkpoint's own shape: counting up is a flow, a focus session counting down a
//      pomodoro. A break is a break in both modes, so it - and the session count, which
//      nothing else records - falls back to the copy's own.
//
// A legacy checkpoint with no view therefore reads exactly as it always did, apart from a
// counting direction that already settles the mode.
//
// Nothing in progress - no checkpoint, a stale one, or an untouched first session - has
// nothing to keep: the copy's own settings stand and nothing is adopted, so a setting is
// never rewritten for no reason. A checkpoint that contradicts the mode it would be resumed
// under - which only a hand-edited or corrupt value can - is not resumed, and adopts nothing.
function checkpointPlan(view, sessionJson, own, nowMs, bootId) {
    own = own || {};
    var ownMode = own.flowmodoro === true;
    var ownSessions = TimerLogic.isSessionCount(own.sessions) ? own.sessions : 1;
    var keep = { "resume": false, "flowmodoro": ownMode, "sessions": ownSessions,
                 "adoptMode": false, "adoptSessions": false };
    var session = TimerLogic.parseSession(sessionJson);
    if (!session || TimerLogic.sessionIsStale(session, nowMs, bootId))
        return keep;
    var mode = ownMode;
    var sessions = ownSessions;
    if (sessionInProgress(session)) {
        if (typeof session.flowmodoro === "boolean")
            mode = session.flowmodoro;
        else if (view && typeof view.flowmodoro === "boolean")
            mode = view.flowmodoro;
        else if (session.countingUp)
            mode = true;
        else if (!TimerLogic.isBreak(session.stateVal))
            mode = false;
        if (TimerLogic.isSessionCount(session.sessions))
            sessions = session.sessions;
        else if (view && TimerLogic.isSessionCount(view.sessions))
            sessions = view.sessions;
    }
    var consistent = session.countingUp === (mode && !TimerLogic.isBreak(session.stateVal));
    if (!consistent)
        return keep;
    return {
        "resume": true,
        "flowmodoro": mode,
        "sessions": sessions,
        "adoptMode": mode !== ownMode,
        "adoptSessions": sessions !== ownSessions
    };
}
