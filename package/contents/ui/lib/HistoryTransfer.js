.pragma library
.import "timer.js" as TimerLogic

// Reconciling finished-session history between two machines.
//
// Pure policy only: no network or Plasma. The caller packages stored history with
// exportHistory(), and reconciles it with prepareSync(). Only completed sessions
// travel, not the running timer, task list, or settings.
//
// --- the file ---------------------------------------------------------------------------
//
// One JSON object, deliberately minimal so it can be read and checked by eye:
//
//     {"format":"fokus-history","version":1,"entries":[ ...entries... ]}
//
// Each entry is exactly what TimerLogic.makeEntry() writes and session_history stores,
// with exactly these six fields and nothing else:
//
//     {"kind":"focus","day":"2026-07-28","at":1785232800000,"planned":1500,"actual":1500,"task":"writing"}
//
//   kind     one of TimerLogic.sessionKind()'s keys: focus, flow, shortBreak, longBreak,
//            flowBreak. These have not changed since history was first recorded (ef8084a),
//            and neither has makeEntry()'s shape, so there is no older entry format to
//            accept: anything else did not come from Fokus.
//   day      the LOCAL calendar day the entry finished on, YYYY-MM-DD, as the writing
//            machine saw it. It is not recomputed from "at" on import - the two machines
//            may not share a timezone, and the stats group by this field.
//   at       when it finished, integer milliseconds since the epoch.
//   planned  whole seconds the session was set to run for, >= 0.
//   actual   whole seconds it really ran, >= 0.
//   task     the task title, "" for none.
//
// There is no exported-at time, host name or entry ID: none of it is needed to merge,
// and leaving it out keeps the same history exporting to the same bytes.
//
// "version" is bumped if the entry shape ever changes; a file with another version, or
// without the format tag, is refused rather than guessed at.
//
// --- what an import does ----------------------------------------------------------------
//
// It refuses rather than half-applies. Every failure returns { ok: false, reason } and no
// history, so the caller has nothing to write and the working local history is left
// exactly as it was. In particular a corrupt local value is NOT read as empty, which is
// what TimerLogic.parseHistory() alone would do and would then overwrite local with the
// file's contents.
//
// On success the two are combined by TimerLogic.mergeHistory(), so the usual rules apply:
// an entry present on both sides is one session and kept once, distinct entries on either
// side are all kept, repeats within one side keep their count, and anything older than
// TimerLogic.HISTORY_DAYS is dropped. Importing the same file again therefore changes
// nothing, and so does exporting the result and importing it back on the other machine.
// The result is ordered by finish time, so it may differ from the stored string as text
// even when no entry was added; the caller can compare and skip the write if it cares.
//
// The one case it will not decide is two sides that disagree about the same moment.
// History has no entry ID, so a session renamed to a different task on one machine (or
// recorded with a different length) looks like a second session that finished in the
// same millisecond, and merging would quietly count it twice. Real same-millisecond
// entries do exist - a task switch records a segment and the session's remainder can land
// in the same millisecond - but they come from one machine, so one side then holds all of
// that moment's entries and the other holds the same ones or fewer. So: for every
// finish time present on both sides, the entries at that time on one side must be
// contained in the other's, COUNTING repeats; otherwise the import is refused with
// "conflict".
//
// Counting matters because identical entries within one history are separate records
// (see TimerLogic.mergeHistory(), which keeps the larger side's count). [A, A] against
// [A, B] at one moment is not one side holding more of the same records: as sets {A} is
// inside {A, B}, but the merge would give [A, A, B], three records where neither machine
// had more than two. Compared as counts, neither side contains the other, so it is a
// conflict. [A, A] against [A, A, B], or [A] against [A, A], is still containment and
// merges to the larger side.
//
// Failure reasons, for the caller to map to its own translated text:
//
//   "invalid-now"          the caller passed no usable current time
//   "local-invalid"        the stored local history is not a valid history
//   "too-large"            the file exceeds MAX_FILE_LENGTH or MAX_ENTRIES
//   "malformed"            not JSON, or not the envelope described above
//   "unsupported-version"  a Fokus history file of a version this code cannot read
//   "invalid-entry"        an entry is not exactly what makeEntry() writes, or finishes
//                          more than MAX_FUTURE_SKEW_MS ahead of now
//   "conflict"             see above

var FORMAT = "fokus-history";
var VERSION = 1;

// Generous for 30 days of history - a day of 25 minute sessions and breaks is a few dozen
// entries of about 110 characters - and small enough that a wrong file picked by mistake
// (a log, a video) is refused before it is parsed.
var MAX_FILE_LENGTH = 2 * 1024 * 1024;
var MAX_ENTRIES = 10000;

// How far ahead of this machine's clock an imported entry may finish. Two machines' clocks
// differ a little; a day ahead is not a clock difference, and such an entry would also
// outlive the retention window.
var MAX_FUTURE_SKEW_MS = 24 * 60 * 60 * 1000;

var ENTRY_FIELDS = ["kind", "day", "at", "planned", "actual", "task"];
var KINDS = ["focus", "flow", "shortBreak", "longBreak", "flowBreak"];
var ENVELOPE_FIELDS = ["format", "version", "entries"];

function isPlainObject(value) {
    return value !== null && typeof value === "object" && !Array.isArray(value);
}

// Own keys are exactly the expected ones: none missing, none extra.
function hasExactFields(obj, fields) {
    var keys = Object.keys(obj);
    if (keys.length !== fields.length)
        return false;
    for (var i = 0; i < fields.length; i++) {
        if (!Object.prototype.hasOwnProperty.call(obj, fields[i]))
            return false;
    }
    return true;
}

function isWholeNumber(value) {
    return typeof value === "number" && isFinite(value) && Math.floor(value) === value && value >= 0;
}

// A real calendar day in the zero-padded form dayKey() writes; "2026-02-30" is not one.
function isDayKey(value) {
    if (typeof value !== "string" || !/^[0-9]{4}-[0-9]{2}-[0-9]{2}$/.test(value))
        return false;
    return TimerLogic.dayKey(TimerLogic.dateFromDayKey(value)) === value;
}

// Whether value is an entry exactly as makeEntry() produces it.
function isValidEntry(value) {
    if (!isPlainObject(value) || !hasExactFields(value, ENTRY_FIELDS))
        return false;
    return KINDS.indexOf(value.kind) !== -1
        && isDayKey(value.day)
        && isWholeNumber(value.at) && value.at > 0
        && isWholeNumber(value.planned)
        && isWholeNumber(value.actual)
        && typeof value.task === "string";
}

// The stored history as an array of valid entries, or null if it is anything else. An
// unset value ("" or undefined) is an empty history, which is valid: a machine that has
// recorded nothing yet can still export, and import.
function readStoredHistory(json) {
    if (json === undefined || json === null || json === "")
        return [];
    if (typeof json !== "string")
        return null;
    var parsed;
    try {
        parsed = JSON.parse(json);
    } catch (e) {
        return null;
    }
    if (!Array.isArray(parsed))
        return null;
    for (var i = 0; i < parsed.length; i++) {
        if (!isValidEntry(parsed[i]))
            return null;
    }
    return parsed;
}

// The stored history as a transfer file, or "" if the stored value is not a valid history
// (corrupt, or holding something makeEntry() did not write) or would make a file that
// prepareImport() refuses as too large. Retention is not applied here; the importing side
// applies it against its own clock.
function exportHistory(historyJson) {
    var entries = readStoredHistory(historyJson);
    if (entries === null || entries.length > MAX_ENTRIES)
        return "";
    var out = JSON.stringify({ "format": FORMAT, "version": VERSION, "entries": entries });
    return out.length > MAX_FILE_LENGTH ? "" : out;
}

function failure(reason) {
    return { "ok": false, "reason": reason };
}

// How many times each entry occurs, grouped by finish time: { at: { key: count } }. A
// count rather than a flag, because repeats within one history are separate records.
function countsByTime(entries) {
    var out = {};
    for (var i = 0; i < entries.length; i++) {
        var at = String(entries[i].at);
        if (!Object.prototype.hasOwnProperty.call(out, at))
            out[at] = {};
        var key = TimerLogic.historyEntryKey(entries[i]);
        out[at][key] = (Object.prototype.hasOwnProperty.call(out[at], key) ? out[at][key] : 0) + 1;
    }
    return out;
}

// Whether every entry in small occurs at least as often in large.
function isContained(small, large) {
    for (var key in small) {
        if (!Object.prototype.hasOwnProperty.call(small, key))
            continue;
        var have = Object.prototype.hasOwnProperty.call(large, key) ? large[key] : 0;
        if (small[key] > have)
            return false;
    }
    return true;
}

// Whether some finish time on both sides holds entries, counted with their repeats, of
// which neither side's contains the other's. See the header for why that is refused
// rather than merged.
function hasConflict(localEntries, fileEntries) {
    var local = countsByTime(localEntries);
    var remote = countsByTime(fileEntries);
    for (var at in remote) {
        if (!Object.prototype.hasOwnProperty.call(remote, at) || !Object.prototype.hasOwnProperty.call(local, at))
            continue;
        if (!isContained(local[at], remote[at]) && !isContained(remote[at], local[at]))
            return true;
    }
    return false;
}

// Combines the local stored history with a transfer file. Returns
// { ok: true, history: <string to store> } or { ok: false, reason: <code> }; the codes
// are listed in the header. now is a Date, used for retention and the future-skew check.
function prepareImport(historyJson, fileJson, now) {
    return prepareSync(historyJson, fileJson, "", now);
}

function entriesByTime(entries) {
    var grouped = {};
    for (var i = 0; i < entries.length; i++) {
        var at = String(entries[i].at);
        if (!grouped[at])
            grouped[at] = [];
        grouped[at].push(entries[i]);
    }
    return grouped;
}

function sameEntries(left, right) {
    return isContained(left, right) && isContained(right, left);
}

function sessionCounts(entries) {
    var counts = {};
    for (var i = 0; i < entries.length; i++) {
        var e = entries[i];
        var key = JSON.stringify([e.kind, e.day, e.at, e.planned, e.actual]);
        counts[key] = (counts[key] || 0) + 1;
    }
    return counts;
}

// History has no stable entry IDs. A previously confirmed common snapshot lets
// us recognize a normal task rename: if one side still has exactly the common
// records at that timestamp, the other side's edited group wins. We never infer
// deletions from missing records, or try to resolve competing edits.
function reconcile(local, remote, base, now) {
    if (base.length === 0) {
        if (hasConflict(local, remote))
            return failure("conflict");
        return { "ok": true, "history": TimerLogic.mergeHistory(JSON.stringify(local), JSON.stringify(remote), now) };
    }
    var left = entriesByTime(local);
    var right = entriesByTime(remote);
    var leftCounts = countsByTime(local);
    var rightCounts = countsByTime(remote);
    var baseCounts = countsByTime(base);
    var times = Object.keys(left);
    Object.keys(right).forEach(function(at) {
        if (!left[at])
            times.push(at);
    });
    var entries = [];
    for (var i = 0; i < times.length; i++) {
        var at = times[i];
        var l = leftCounts[at];
        var r = rightCounts[at];
        var b = baseCounts[at];
        var group;
        if (!l || !r) {
            group = left[at] || right[at];
        } else if (sameEntries(l, r)) {
            group = left[at];
        } else if (b && sameEntries(l, b) && isContained(sessionCounts(left[at]), sessionCounts(right[at]))) {
            group = right[at];
        } else if (b && sameEntries(r, b) && isContained(sessionCounts(right[at]), sessionCounts(left[at]))) {
            group = left[at];
        } else if (isContained(l, r)) {
            group = right[at];
        } else if (isContained(r, l)) {
            group = left[at];
        } else {
            return failure("conflict");
        }
        for (var j = 0; j < group.length; j++)
            entries.push(group[j]);
    }
    // Keep the existing deterministic ordering, pruning and exact multiplicity.
    return { "ok": true, "history": TimerLogic.mergeHistory(JSON.stringify(entries), "", now) };
}

function prepareSync(historyJson, fileJson, baseJson, now) {
    if (!now || typeof now.getTime !== "function" || !isFinite(now.getTime()))
        return failure("invalid-now");

    var localEntries = readStoredHistory(historyJson);
    if (localEntries === null)
        return failure("local-invalid");

    if (typeof fileJson !== "string" || fileJson === "")
        return failure("malformed");
    if (fileJson.length > MAX_FILE_LENGTH)
        return failure("too-large");

    var envelope;
    try {
        envelope = JSON.parse(fileJson);
    } catch (e) {
        return failure("malformed");
    }
    if (!isPlainObject(envelope) || envelope.format !== FORMAT)
        return failure("malformed");
    // Checked before the rest of the shape, so a newer file says so rather than looking
    // broken.
    if (envelope.version !== VERSION)
        return failure("unsupported-version");
    if (!hasExactFields(envelope, ENVELOPE_FIELDS) || !Array.isArray(envelope.entries))
        return failure("malformed");
    if (envelope.entries.length > MAX_ENTRIES)
        return failure("too-large");

    var latest = now.getTime() + MAX_FUTURE_SKEW_MS;
    for (var i = 0; i < envelope.entries.length; i++) {
        var entry = envelope.entries[i];
        if (!isValidEntry(entry) || entry.at > latest)
            return failure("invalid-entry");
    }

    // Compared within the retention window only: an old disagreement is about to
    // be pruned anyway. If a local baseline was lost, fall back to the conservative
    // first-sync merge rather than trusting it as an account of prior history.
    var base = readStoredHistory(baseJson) || [];
    return reconcile(TimerLogic.pruneHistory(localEntries, now),
                     TimerLogic.pruneHistory(envelope.entries, now),
                     TimerLogic.pruneHistory(base, now), now);
}
