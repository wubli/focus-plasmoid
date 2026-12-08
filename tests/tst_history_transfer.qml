import QtQuick
import QtTest
import "../package/contents/ui/lib/timer.js" as TimerLogic
import "../package/contents/ui/lib/HistoryTransfer.js" as HistoryTransfer

TestCase {
    name: "HistoryTransfer"

    // A fixed reference point, so nothing here depends on the wall clock.
    function now() {
        return new Date(2026, 6, 28, 12, 0, 0);
    }

    function minutesAgo(n) {
        return new Date(now().getTime() - n * 60 * 1000);
    }

    function daysAgo(n) {
        return new Date(now().getTime() - n * 24 * 60 * 60 * 1000);
    }

    function entry(kind, actual, date, task) {
        return TimerLogic.makeEntry(kind, 1500, actual, date, task);
    }

    function file(entries) {
        return JSON.stringify({ "format": "fokus-history", "version": 1, "entries": entries });
    }

    function imported(local, fileJson) {
        return HistoryTransfer.prepareImport(JSON.stringify(local), fileJson, now());
    }

    function expectFailure(result, reason) {
        compare(result.ok, false);
        compare(result.reason, reason);
        verify(result.history === undefined, "a refused import must carry no history to write");
    }

    function test_sync_propagatesTaskRename() {
        var old = entry("focus", 1200, minutesAgo(50), "draft");
        var renamed = entry("focus", 1200, minutesAgo(50), "final");
        var next = entry("focus", 600, minutesAgo(10), "");
        var base = JSON.stringify([old]);
        var local = HistoryTransfer.prepareSync(JSON.stringify([renamed]), file([old, next]), base, now());
        var remote = HistoryTransfer.prepareSync(JSON.stringify([old, next]), file([renamed]), base, now());
        verify(local.ok);
        compare(remote, local);
        compare(JSON.parse(local.history), [renamed, next]);
    }

    function test_sync_refusesCompetingRenamesAndChangedDuration() {
        var date = minutesAgo(50);
        var old = entry("focus", 1200, date, "draft");
        var left = entry("focus", 1200, date, "left");
        var right = entry("focus", 1200, date, "right");
        var changed = entry("focus", 1100, date, "draft");
        var base = JSON.stringify([old]);
        expectFailure(HistoryTransfer.prepareSync(JSON.stringify([left]), file([right]), base, now()), "conflict");
        expectFailure(HistoryTransfer.prepareSync(base, file([changed]), base, now()), "conflict");
    }

    function test_sync_doesNotInferDeletionFromMissingSnapshot() {
        var old = entry("focus", 1200, minutesAgo(50), "draft");
        var base = JSON.stringify([old]);
        var result = HistoryTransfer.prepareSync(base, file([]), base, now());
        verify(result.ok);
        compare(JSON.parse(result.history), [old]);
    }

    // --- export -------------------------------------------------------------------------

    function test_export_wrapsEntriesInEnvelope() {
        var a = entry("focus", 1500, minutesAgo(90), "writing");
        var b = entry("shortBreak", 300, minutesAgo(60), "");
        var out = HistoryTransfer.exportHistory(JSON.stringify([a, b]));
        verify(out.length > 0);
        var parsed = JSON.parse(out);
        compare(parsed.format, "fokus-history");
        compare(parsed.version, 1);
        compare(parsed.entries, [a, b]);
        compare(Object.keys(parsed).length, 3);
    }

    function test_export_emptyHistoryIsAValidFile_data() {
        return [
            { tag: "unset", json: "" },
            { tag: "undefined", json: undefined },
            { tag: "empty array", json: "[]" }
        ];
    }

    function test_export_emptyHistoryIsAValidFile(data) {
        var out = HistoryTransfer.exportHistory(data.json);
        compare(out, file([]));
    }

    function test_export_isDeterministic() {
        var json = JSON.stringify([entry("focus", 1500, minutesAgo(30), "x")]);
        compare(HistoryTransfer.exportHistory(json), HistoryTransfer.exportHistory(json));
    }

    function test_export_refusesInvalidStoredInput_data() {
        var good = entry("focus", 1500, minutesAgo(30), "x");
        var extra = JSON.parse(JSON.stringify(good));
        extra.host = "dell";
        var noTask = JSON.parse(JSON.stringify(good));
        delete noTask.task;
        return [
            { tag: "truncated json", json: '[{"kind":"foc' },
            { tag: "not json", json: "nonsense" },
            { tag: "object not array", json: '{"kind":"focus"}' },
            { tag: "number", json: "42" },
            { tag: "null entry", json: "[null]" },
            { tag: "unknown kind", json: JSON.stringify([{ kind: "nap", day: "2026-07-28", at: 1, planned: 0, actual: 0, task: "" }]) },
            { tag: "extra field", json: JSON.stringify([good, extra]) },
            { tag: "missing field", json: JSON.stringify([noTask]) }
        ];
    }

    function test_export_refusesInvalidStoredInput(data) {
        compare(HistoryTransfer.exportHistory(data.json), "");
    }

    // --- round trip and repetition -----------------------------------------------------

    function test_roundTrip_intoEmptyMachine() {
        var a = entry("focus", 1500, minutesAgo(90), "writing");
        var b = entry("flow", 2400, minutesAgo(30), "email");
        var result = HistoryTransfer.prepareImport("", HistoryTransfer.exportHistory(JSON.stringify([a, b])), now());
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), [a, b]);
    }

    function test_roundTrip_backAndForthChangesNothing() {
        var shared = entry("focus", 1500, minutesAgo(120), "writing");
        var here = [shared, entry("focus", 1200, minutesAgo(60), "writing")];
        var there = [shared, entry("shortBreak", 300, minutesAgo(30), "")];

        var first = imported(here, HistoryTransfer.exportHistory(JSON.stringify(there)));
        compare(first.ok, true);
        compare(TimerLogic.parseHistory(first.history).length, 3);

        // The other machine takes the merged result back: it ends up identical.
        var back = HistoryTransfer.prepareImport(JSON.stringify(there), HistoryTransfer.exportHistory(first.history), now());
        compare(back.ok, true);
        compare(back.history, first.history);
    }

    function test_secondImport_isIdempotent() {
        var local = [entry("focus", 1500, minutesAgo(90), "writing")];
        var remoteFile = file([entry("focus", 900, minutesAgo(45), "email"), entry("shortBreak", 300, minutesAgo(30), "")]);
        var once = imported(local, remoteFile);
        compare(once.ok, true);
        var twice = HistoryTransfer.prepareImport(once.history, remoteFile, now());
        compare(twice.ok, true);
        compare(twice.history, once.history);
        var thrice = HistoryTransfer.prepareImport(twice.history, remoteFile, now());
        compare(thrice.history, once.history);
    }

    function test_importOwnExport_changesNothing() {
        var local = [entry("focus", 1500, minutesAgo(90), "writing"), entry("shortBreak", 300, minutesAgo(60), "")];
        var json = JSON.stringify(local);
        var result = HistoryTransfer.prepareImport(json, HistoryTransfer.exportHistory(json), now());
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), local);
    }

    // --- one-sided and shared entries ---------------------------------------------------

    function test_localOnlyEntriesKept() {
        var a = entry("focus", 1500, minutesAgo(90), "writing");
        var b = entry("focus", 600, minutesAgo(30), "");
        var result = imported([a, b], file([]));
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), [a, b]);
    }

    function test_remoteOnlyEntriesAdded() {
        var a = entry("focus", 1500, minutesAgo(90), "writing");
        var b = entry("focus", 600, minutesAgo(30), "");
        var result = imported([], file([a, b]));
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), [a, b]);
    }

    function test_distinctEntriesInterleaved() {
        var a = entry("focus", 1500, minutesAgo(90), "writing");
        var b = entry("shortBreak", 300, minutesAgo(60), "");
        var c = entry("focus", 1500, minutesAgo(30), "email");
        var result = imported([a, c], file([b]));
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), [a, b, c]);
    }

    function test_identicalEntryNotDoubleCounted() {
        var a = entry("focus", 1500, minutesAgo(90), "writing");
        var result = imported([a], file([a]));
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), [a]);
    }

    function test_repeatsWithinOneSideKeepTheirCount() {
        var a = entry("focus", 300, minutesAgo(30), "");
        compare(TimerLogic.parseHistory(imported([a, a], file([a])).history).length, 2);
        compare(TimerLogic.parseHistory(imported([a], file([a, a])).history).length, 2);
    }

    // --- same-millisecond entries -------------------------------------------------------

    function test_sameTimeSubset_isNotAConflict() {
        // A task switch's segment and the session's remainder landing in one millisecond:
        // one machine has both, the other copied only one of them before.
        var at = minutesAgo(30);
        var segment = TimerLogic.makeEntry("focus", 1500, 600, at, "writing");
        var remainder = TimerLogic.makeEntry("focus", 1500, 900, at, "email");
        var bigger = imported([segment, remainder], file([segment]));
        compare(bigger.ok, true);
        compare(TimerLogic.parseHistory(bigger.history).length, 2);
        var smaller = imported([segment], file([segment, remainder]));
        compare(smaller.ok, true);
        compare(smaller.history, bigger.history);
    }

    function test_sameTimeDivergence_isAConflict_data() {
        var at = minutesAgo(30);
        var original = TimerLogic.makeEntry("focus", 1500, 1500, at, "writing");
        var renamed = TimerLogic.makeEntry("focus", 1500, 1500, at, "report");
        var other = TimerLogic.makeEntry("focus", 1500, 600, at, "email");
        var otherDay = JSON.parse(JSON.stringify(original));
        otherDay.day = "2026-07-27";
        return [
            // Renamed on one machine: without the guard this would count twice.
            { tag: "renamed", local: [renamed], remote: [original] },
            // Each side holds an entry at that moment the other lacks.
            { tag: "both add", local: [original, renamed], remote: [original, other] },
            { tag: "other day", local: [original], remote: [otherDay] },
            // As sets {A} is inside {A, B}, but counted with repeats neither side contains
            // the other: merging would invent a third record, [A, A, B].
            { tag: "repeat vs other", local: [original, original], remote: [original, other] }
        ];
    }

    function test_sameTimeRepeatContainment_isNotAConflict_data() {
        var at = minutesAgo(30);
        var a = TimerLogic.makeEntry("focus", 1500, 600, at, "writing");
        var b = TimerLogic.makeEntry("focus", 1500, 900, at, "email");
        return [
            { tag: "exact repeats", local: [a, a], remote: [a, a], expected: 2 },
            { tag: "fewer repeats", local: [a], remote: [a, a], expected: 2 },
            { tag: "repeats plus another", local: [a, a], remote: [a, a, b], expected: 3 }
        ];
    }

    function test_sameTimeRepeatContainment_isNotAConflict(data) {
        var forward = imported(data.local, file(data.remote));
        var backward = imported(data.remote, file(data.local));
        compare(forward.ok, true);
        compare(backward.ok, true);
        compare(TimerLogic.parseHistory(forward.history).length, data.expected);
        compare(backward.history, forward.history);
        // And again: the merged result contains the file, so a repeat changes nothing.
        compare(HistoryTransfer.prepareImport(forward.history, file(data.remote), now()).history, forward.history);
    }

    function test_sameTimeDivergence_isAConflict(data) {
        expectFailure(imported(data.local, file(data.remote)), "conflict");
        expectFailure(imported(data.remote, file(data.local)), "conflict");
    }

    function test_conflictOutsideRetention_isIgnored() {
        var old = daysAgo(40);
        var original = TimerLogic.makeEntry("focus", 1500, 1500, old, "writing");
        var renamed = TimerLogic.makeEntry("focus", 1500, 1500, old, "report");
        var recent = entry("focus", 1500, minutesAgo(30), "");
        var result = imported([renamed, recent], file([original]));
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), [recent]);
    }

    // --- retention ----------------------------------------------------------------------

    function test_retentionApplied() {
        var old = entry("focus", 1500, daysAgo(40), "");
        var recent = entry("focus", 1500, daysAgo(5), "");
        var localRecent = entry("shortBreak", 300, daysAgo(1), "");
        var result = imported([localRecent], file([old, recent]));
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), [recent, localRecent]);
    }

    // --- refusals -----------------------------------------------------------------------

    function test_malformedFile_data() {
        var good = entry("focus", 1500, minutesAgo(30), "x");
        return [
            { tag: "empty", json: "" },
            { tag: "undefined", json: undefined },
            { tag: "not json", json: "nonsense" },
            { tag: "truncated", json: file([good]).slice(0, 40) },
            { tag: "bare history array", json: JSON.stringify([good]) },
            { tag: "null", json: "null" },
            { tag: "wrong format tag", json: JSON.stringify({ format: "other", version: 1, entries: [] }) },
            { tag: "no format tag", json: JSON.stringify({ version: 1, entries: [] }) },
            { tag: "entries not array", json: JSON.stringify({ format: "fokus-history", version: 1, entries: {} }) },
            { tag: "no entries", json: JSON.stringify({ format: "fokus-history", version: 1 }) },
            { tag: "extra envelope field", json: JSON.stringify({ format: "fokus-history", version: 1, entries: [], host: "dell" }) }
        ];
    }

    function test_malformedFile(data) {
        var local = [entry("focus", 1500, minutesAgo(30), "x")];
        expectFailure(imported(local, data.json), "malformed");
    }

    function test_unsupportedVersion_data() {
        return [
            { tag: "newer", version: 2 },
            { tag: "zero", version: 0 },
            { tag: "string", version: "1" },
            { tag: "missing", version: undefined }
        ];
    }

    function test_unsupportedVersion(data) {
        var envelope = { "format": "fokus-history", "entries": [] };
        if (data.version !== undefined)
            envelope.version = data.version;
        expectFailure(imported([], JSON.stringify(envelope)), "unsupported-version");
    }

    function test_invalidEntry_data() {
        var good = entry("focus", 1500, minutesAgo(30), "x");
        function variant(field, value) {
            var copy = JSON.parse(JSON.stringify(good));
            if (value === undefined)
                delete copy[field];
            else
                copy[field] = value;
            return copy;
        }
        return [
            { tag: "null", bad: null },
            { tag: "number", bad: 7 },
            { tag: "array", bad: [good] },
            { tag: "unknown kind", bad: variant("kind", "nap") },
            { tag: "missing kind", bad: variant("kind", undefined) },
            { tag: "bad day", bad: variant("day", "28.07.2026") },
            { tag: "impossible day", bad: variant("day", "2026-02-30") },
            { tag: "string at", bad: variant("at", "" + good.at) },
            { tag: "fractional at", bad: variant("at", good.at + 0.5) },
            { tag: "negative actual", bad: variant("actual", -1) },
            { tag: "fractional planned", bad: variant("planned", 1.5) },
            { tag: "non-string task", bad: variant("task", 3) },
            { tag: "missing task", bad: variant("task", undefined) },
            { tag: "extra field", bad: variant("host", "dell") },
            { tag: "far future", bad: variant("at", now().getTime() + 2 * 24 * 60 * 60 * 1000) }
        ];
    }

    function test_invalidEntry(data) {
        var good = entry("focus", 1500, minutesAgo(30), "x");
        expectFailure(imported([], file([good, data.bad])), "invalid-entry");
    }

    function test_slightClockSkewAccepted() {
        var ahead = entry("focus", 1500, new Date(now().getTime() + 5 * 60 * 1000), "");
        var result = imported([], file([ahead]));
        compare(result.ok, true);
        compare(TimerLogic.parseHistory(result.history), [ahead]);
    }

    function test_tooLarge() {
        var padding = new Array(HistoryTransfer.MAX_FILE_LENGTH + 2).join("x");
        var big = file([entry("focus", 1500, minutesAgo(30), padding)]);
        expectFailure(imported([], big), "too-large");

        var many = [];
        var e = entry("focus", 60, minutesAgo(30), "");
        for (var i = 0; i <= HistoryTransfer.MAX_ENTRIES; i++)
            many.push(e);
        expectFailure(imported([], file(many)), "too-large");
    }

    function test_invalidLocal_isNotOverwritten_data() {
        return [
            { tag: "truncated json", json: '[{"kind":"foc' },
            { tag: "object not array", json: '{"kind":"focus"}' },
            { tag: "rubbish entry", json: '[null]' },
            { tag: "unknown kind", json: JSON.stringify([{ kind: "nap", day: "2026-07-28", at: 1, planned: 0, actual: 0, task: "" }]) }
        ];
    }

    function test_invalidLocal_isNotOverwritten(data) {
        // parseHistory() would read these as empty and the file would replace them.
        var remote = file([entry("focus", 1500, minutesAgo(30), "x")]);
        expectFailure(HistoryTransfer.prepareImport(data.json, remote, now()), "local-invalid");
    }

    function test_invalidNow() {
        expectFailure(HistoryTransfer.prepareImport("", file([]), undefined), "invalid-now");
        expectFailure(HistoryTransfer.prepareImport("", file([]), new Date(NaN)), "invalid-now");
    }
}
