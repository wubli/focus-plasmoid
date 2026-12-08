import QtQuick
import QtTest
import "../package/contents/ui/lib/FocusHub.js" as FocusHub
import "../package/contents/ui/lib/timer.js" as TimerLogic
import "../package/contents/ui/lib/tasks.js" as Tasks
import "../package/contents/ui/lib/HistorySyncLogic.js" as SyncLogic

// The hub is shared by every widget in one QQmlEngine, and so by every test in this file:
// each test starts from an empty hub.
TestCase {
    name: "FocusHub"

    // Fixed reference point: nothing here may depend on the wall clock.
    readonly property var now: new Date(2026, 6, 28, 12, 0, 0)
    readonly property real minute: 60 * 1000

    function init() {
        FocusHub.resetForTests();
    }

    // Stands in for main.qml's root: records what it is told and does nothing else.
    function makeSink(name) {
        return {
            "name": name,
            "received": [],
            "commands": [],
            "promoted": 0,
            "hubReceive": function(fields) {
                this.received.push(fields);
            },
            "hubCommand": function(command, args) {
                this.commands.push({ "name": command, "args": args });
            },
            "hubPromote": function() {
                this.promoted++;
            }
        };
    }

    function entry(minutesAgo, task, kind) {
        return TimerLogic.makeEntry(kind || "focus", 1500, 1500,
                                    new Date(now.getTime() - minutesAgo * minute), task || "");
    }

    function history(entries) {
        return JSON.stringify(entries);
    }

    function lastReceived(sink) {
        return sink.received.length ? sink.received[sink.received.length - 1] : null;
    }

    // --- roles ------------------------------------------------------------------------

    function test_firstWidgetIsThePrimary_laterOnesFollow() {
        var a = makeSink("a");
        var b = makeSink("b");
        var idA = FocusHub.register(a, {}, now);
        var idB = FocusHub.register(b, {}, now);
        verify(FocusHub.isPrimary(idA));
        verify(!FocusHub.isPrimary(idB));
        verify(idA !== idB);
        compare(FocusHub.clientCount(), 2);
        verify(FocusHub.hasListeners());
    }

    function test_loneWidget_hasNoListeners_andActsItself() {
        var a = makeSink("a");
        var idA = FocusHub.register(a, {}, now);
        verify(!FocusHub.hasListeners());
        // The primary is never asked to forward to itself: main.qml calls locally.
        verify(!FocusHub.send(idA, "skip", []));
        compare(a.commands.length, 0);
        // Publishing with nobody listening is harmless.
        verify(FocusHub.publish(idA, { "session": "{}" }));
        compare(a.received.length, 0);
    }

    // --- commands ---------------------------------------------------------------------

    function test_followerActions_reachThePrimaryOnly() {
        var a = makeSink("a");
        var b = makeSink("b");
        var c = makeSink("c");
        FocusHub.register(a, {}, now);
        var idB = FocusHub.register(b, {}, now);
        var idC = FocusHub.register(c, {}, now);

        verify(FocusHub.send(idB, "toggleSession", []));
        verify(FocusHub.send(idC, "renameTask", [3, "Write"]));
        compare(a.commands.length, 2);
        compare(a.commands[0].name, "toggleSession");
        compare(a.commands[1].name, "renameTask");
        compare(a.commands[1].args[0], 3);
        compare(a.commands[1].args[1], "Write");
        compare(b.commands.length, 0);
        compare(c.commands.length, 0);
    }

    function test_noPrimary_noDelivery() {
        verify(!FocusHub.send(5, "skip", []));
    }

    // --- publishing -------------------------------------------------------------------

    function test_followerCannotPublish() {
        var a = makeSink("a");
        var b = makeSink("b");
        FocusHub.register(a, { "history": history([entry(10)]) }, now);
        var idB = FocusHub.register(b, {}, now);
        verify(!FocusHub.publish(idB, { "history": "[]", "session": "{}" }));
        compare(FocusHub.snapshot().history, history([entry(10)]));
        compare(a.received.length, 0);
    }

    function test_primaryPublishes_followersHear_primaryDoesNotHearItself() {
        var a = makeSink("a");
        var b = makeSink("b");
        var c = makeSink("c");
        var idA = FocusHub.register(a, {}, now);
        FocusHub.register(b, {}, now);
        FocusHub.register(c, {}, now);

        var view = { "stateVal": 2, "running": true, "counterMs": 299000 };
        verify(FocusHub.publish(idA, { "view": view, "session": "{\"stateVal\":2}" }));
        compare(a.received.length, 0);
        compare(lastReceived(b).view.stateVal, 2);
        compare(lastReceived(b).session, "{\"stateVal\":2}");
        compare(lastReceived(c).view.counterMs, 299000);
        // Only what was published is sent: a view update does not resend the history.
        verify(lastReceived(b).history === undefined);
        compare(FocusHub.snapshot().view.stateVal, 2);
    }

    function test_unknownFieldsAreNotShared() {
        var a = makeSink("a");
        var b = makeSink("b");
        var idA = FocusHub.register(a, {}, now);
        FocusHub.register(b, {}, now);
        verify(!FocusHub.publish(idA, { "bogus": 1 }));
        compare(b.received.length, 0);
    }

    function test_sync_handsTheFollowerTheRecord_emptyFieldsIncluded() {
        var a = makeSink("a");
        var b = makeSink("b");
        var tasks = Tasks.addTask("", "Write");
        var idA = FocusHub.register(a, { "tasks": tasks, "taskLabel": "Write" }, now);
        var idB = FocusHub.register(b, {}, now);
        verify(FocusHub.sync(idB));
        var first = lastReceived(b);
        compare(first.tasks, tasks);
        compare(first.taskLabel, "Write");
        // Empty is the primary's value - nothing saved, no history - and is sent as such.
        compare(first.session, "");
        compare(first.history, "");
        // No view published yet is not an empty view: it is left out.
        verify(first.view === undefined);

        FocusHub.publish(idA, { "session": "{\"stateVal\":1}", "view": { "stateVal": 1 } });
        verify(FocusHub.sync(idB));
        compare(lastReceived(b).session, "{\"stateVal\":1}");
        compare(lastReceived(b).view.stateVal, 1);
        // The primary has nothing to be synced to.
        verify(!FocusHub.sync(idA));
    }

    // A follower that remembers its own old task and session from before it joined. The
    // primary's "No task" and its having nothing saved must win, and keep winning once the
    // follower is promoted - or the next session is filed under the stale task.
    function test_primaryEmptyFields_clearAFollowersStaleOnes_throughPromotion() {
        var a = makeSink("a");
        var b = makeSink("b");
        var stale = checkpoint({ "running": true, "remainingMs": 0,
                                 "deadline": now.getTime() + 10 * minute,
                                 "flowmodoro": false, "sessions": 4 });
        var idA = FocusHub.register(a, { "taskLabel": "", "session": "" }, now);
        var idB = FocusHub.register(b, { "taskLabel": "Old", "session": stale }, now);
        // Joining does not let the follower's values into the record.
        compare(FocusHub.snapshot().taskLabel, "");
        compare(FocusHub.snapshot().session, "");
        FocusHub.sync(idB);
        compare(lastReceived(b).taskLabel, "");
        compare(lastReceived(b).session, "");

        compare(FocusHub.unregister(idA), idB);
        compare(b.promoted, 1);
        // What the promoted copy restores from and publishes: still the primary's.
        compare(FocusHub.snapshot().taskLabel, "");
        compare(FocusHub.snapshot().session, "");
        verify(!FocusHub.checkpointPlan(null, FocusHub.snapshot().session,
                                        { "flowmodoro": false, "sessions": 4 },
                                        now.getTime(), bootId).resume);
    }

    // --- migrating per-widget records -------------------------------------------------

    function test_registration_mergesALegacyHistory_once() {
        var shared = entry(60, "Write");
        var onlyA = entry(30, "Write");
        var onlyB = entry(20, "Read");
        var a = makeSink("a");
        var b = makeSink("b");
        FocusHub.register(a, { "history": history([shared, onlyA]) }, now);
        var idB = FocusHub.register(b, { "history": history([shared, onlyB]) }, now);

        var merged = TimerLogic.parseHistory(FocusHub.snapshot().history);
        // The copy both started from is one session, not two.
        compare(merged.length, 3);
        compare(merged[0].at, shared.at);
        compare(merged[1].at, onlyA.at);
        compare(merged[2].at, onlyB.at);
        // The primary keeps the merged record in its own configuration...
        compare(lastReceived(a).history, FocusHub.snapshot().history);
        // ...and the joining follower gets it from sync(), once it knows its role.
        compare(b.received.length, 0);
        FocusHub.sync(idB);
        compare(lastReceived(b).history, FocusHub.snapshot().history);
    }

    function test_registration_acceptsMillisecondsForNow() {
        var a = makeSink("a");
        var b = makeSink("b");
        FocusHub.register(a, { "history": history([entry(30)]) }, now.getTime());
        FocusHub.register(b, { "history": history([entry(20)]) }, now.getTime());
        compare(TimerLogic.parseHistory(FocusHub.snapshot().history).length, 2);
    }

    function test_registration_withAConvergedCopy_changesNothing() {
        // The state after a plasmashell restart: the follower kept the primary's record.
        var record = history([entry(60), entry(30, "Write")]);
        var a = makeSink("a");
        var b = makeSink("b");
        FocusHub.register(a, { "history": record }, now);
        FocusHub.register(b, { "history": record }, now);
        compare(FocusHub.snapshot().history, record);
        compare(a.received.length, 0);
    }

    function test_registration_withNoHistory_leavesThePrimaryAlone() {
        var record = history([entry(60)]);
        var a = makeSink("a");
        var b = makeSink("b");
        FocusHub.register(a, { "history": record }, now);
        FocusHub.register(b, { "history": "" }, now);
        compare(FocusHub.snapshot().history, record);
        compare(a.received.length, 0);
    }

    function test_renameAfterJoining_isNotUndoneByTheLegacyCopy() {
        var old = entry(30, "Old");
        var a = makeSink("a");
        var b = makeSink("b");
        var idA = FocusHub.register(a, { "history": history([old]) }, now);
        FocusHub.register(b, { "history": history([old]) }, now);
        var renamed = TimerLogic.renameTaskInHistory(FocusHub.snapshot().history, "Old", "New");
        FocusHub.publish(idA, { "history": renamed });
        // Publishing replaces; it does not merge the follower's stale copy back in.
        compare(FocusHub.snapshot().history, renamed);
        var entries = TimerLogic.parseHistory(FocusHub.snapshot().history);
        compare(entries.length, 1);
        compare(entries[0].task, "New");
        compare(lastReceived(b).history, renamed);
    }

    function test_mergeTasks_appendsMissingTitles_withFreshIds() {
        var base = Tasks.addTask(Tasks.addTask("", "Write"), "Read");
        var other = Tasks.setDone(Tasks.addTask(Tasks.addTask("", "Read"), "Cook"), 2, true);
        var merged = Tasks.parseTasks(FocusHub.mergeTasks(base, other));
        compare(merged.length, 3);
        compare(merged[0].title, "Write");
        compare(merged[1].title, "Read");
        compare(merged[2].title, "Cook");
        compare(merged[2].id, 3);
        compare(merged[2].done, true);
    }

    function test_mergeTasks_returnsTheBaseWhenNothingIsNew() {
        var base = Tasks.addTask("", "Write");
        compare(FocusHub.mergeTasks(base, Tasks.addTask("", "Write")), base);
        compare(FocusHub.mergeTasks(base, ""), base);
        compare(FocusHub.mergeTasks("", ""), "");
    }

    function test_registration_mergesTaskLists() {
        var a = makeSink("a");
        var b = makeSink("b");
        FocusHub.register(a, { "tasks": Tasks.addTask("", "Write") }, now);
        FocusHub.register(b, { "tasks": Tasks.addTask("", "Read") }, now);
        var tasks = Tasks.parseTasks(FocusHub.snapshot().tasks);
        compare(tasks.length, 2);
        compare(lastReceived(a).tasks, FocusHub.snapshot().tasks);
    }

    // --- removal and promotion --------------------------------------------------------

    function test_removingAFollower_promotesNobody() {
        var a = makeSink("a");
        var b = makeSink("b");
        var idA = FocusHub.register(a, {}, now);
        var idB = FocusHub.register(b, {}, now);
        compare(FocusHub.unregister(idB), -1);
        verify(FocusHub.isPrimary(idA));
        compare(a.promoted, 0);
        compare(b.promoted, 0);
        verify(!FocusHub.hasListeners());
        // A removed follower no longer hears anything.
        FocusHub.publish(idA, { "view": { "stateVal": 3 } });
        compare(b.received.length, 0);
    }

    function test_removingThePrimary_promotesTheOldestFollower_withTheCheckpoint() {
        var a = makeSink("a");
        var b = makeSink("b");
        var c = makeSink("c");
        var idA = FocusHub.register(a, {}, now);
        var idB = FocusHub.register(b, {}, now);
        var idC = FocusHub.register(c, {}, now);
        // What the primary saves on its way out.
        FocusHub.publish(idA, { "session": "{\"stateVal\":2,\"running\":true}" });

        compare(FocusHub.unregister(idA), idB);
        verify(FocusHub.isPrimary(idB));
        compare(b.promoted, 1);
        compare(c.promoted, 0);
        // The checkpoint outlives the primary that wrote it.
        compare(FocusHub.snapshot().session, "{\"stateVal\":2,\"running\":true}");

        // Actions now reach the new primary.
        verify(FocusHub.send(idC, "skip", []));
        compare(b.commands.length, 1);
        compare(a.commands.length, 0);
        // And only it may publish.
        verify(!FocusHub.publish(idC, { "session": "{}" }));
        verify(FocusHub.publish(idB, { "session": "{\"stateVal\":3}" }));
        compare(lastReceived(c).session, "{\"stateVal\":3}");
    }

    function test_widgetAddedAfterAPromotion_follows() {
        var a = makeSink("a");
        var b = makeSink("b");
        var idA = FocusHub.register(a, {}, now);
        var idB = FocusHub.register(b, {}, now);
        FocusHub.unregister(idA);
        var c = makeSink("c");
        var idC = FocusHub.register(c, {}, now);
        verify(FocusHub.isPrimary(idB));
        verify(!FocusHub.isPrimary(idC));
    }

    function test_lastWidgetLeaving_dropsTheSharedState() {
        var a = makeSink("a");
        var idA = FocusHub.register(a, { "history": history([entry(10)]) }, now);
        compare(FocusHub.unregister(idA), -1);
        verify(!FocusHub.hasPrimary());
        compare(FocusHub.snapshot().history, "");
        // A widget added later starts from its own record, not a ghost of the old one.
        var b = makeSink("b");
        var idB = FocusHub.register(b, { "history": history([entry(5)]) }, now);
        verify(FocusHub.isPrimary(idB));
        compare(FocusHub.snapshot().history, history([entry(5)]));
    }

    function test_unregisteringTwice_isHarmless() {
        var a = makeSink("a");
        var b = makeSink("b");
        var idA = FocusHub.register(a, {}, now);
        FocusHub.register(b, {}, now);
        FocusHub.unregister(idA);
        compare(FocusHub.unregister(idA), -1);
        compare(b.promoted, 1);
    }

    function test_aThrowingSink_doesNotSilenceTheOthers() {
        var a = makeSink("a");
        var broken = makeSink("broken");
        broken.hubReceive = function() {
            throw new Error("gone");
        };
        var c = makeSink("c");
        var idA = FocusHub.register(a, {}, now);
        FocusHub.register(broken, {}, now);
        FocusHub.register(c, {}, now);
        ignoreWarning(/hub call hubReceive failed/);
        FocusHub.publish(idA, { "view": { "stateVal": 5 } });
        compare(lastReceived(c).view.stateVal, 5);
    }

    // --- the cross-host entry point ---------------------------------------------------

    function test_replaceHistory_setsExactly_andReachesThePrimary() {
        var a = makeSink("a");
        var b = makeSink("b");
        FocusHub.register(a, { "history": history([entry(30), entry(20)]) }, now);
        FocusHub.register(b, {}, now);
        // A prepared result that deliberately drops an entry keeps it dropped.
        var prepared = history([entry(30), entry(5, "Remote")]);
        verify(FocusHub.replaceHistory(prepared));
        compare(FocusHub.snapshot().history, prepared);
        compare(lastReceived(a).history, prepared);
        compare(lastReceived(b).history, prepared);
        verify(!FocusHub.replaceHistory(prepared));
        verify(!FocusHub.replaceHistory(null));
    }

    function test_replaceHistory_needsAPrimary() {
        verify(!FocusHub.replaceHistory(history([entry(5)])));
        compare(FocusHub.snapshot().history, "");
    }

    function test_snapshot_isACopy() {
        var a = makeSink("a");
        FocusHub.register(a, { "taskLabel": "Write" }, now);
        var snap = FocusHub.snapshot();
        snap.taskLabel = "Changed";
        compare(FocusHub.snapshot().taskLabel, "Write");
    }

    // --- side effects while loading ---------------------------------------------------

    function test_mayRunSideEffects_data() {
        return [
            // The config handlers' stop() during loading: reset yes, stop script no.
            { tag: "loading primary", constructed: false, follower: false, expected: false },
            { tag: "loading follower", constructed: false, follower: true, expected: false },
            { tag: "loaded primary", constructed: true, follower: false, expected: true },
            { tag: "loaded follower", constructed: true, follower: true, expected: false },
            { tag: "unset", constructed: undefined, follower: undefined, expected: false }
        ];
    }

    function test_mayRunSideEffects(data) {
        compare(FocusHub.mayRunSideEffects(data.constructed, data.follower), data.expected);
    }

    // --- restoring a checkpoint: which settings the session runs under ------------------

    readonly property string bootId: "boot-1"

    function checkpoint(fields) {
        var state = {
            "stateVal": 1,
            "initialSeconds": 1500,
            "running": false,
            "breakOvertime": false,
            "countingUp": false,
            "deadline": 0,
            "remainingMs": 1500 * 1000,
            "startedAt": 0,
            "taskSegmentStart": 0,
            "savedAt": now.getTime(),
            "bootId": bootId
        };
        for (var key in fields)
            state[key] = fields[key];
        return TimerLogic.serializeSession(state);
    }

    function runningFlow() {
        return checkpoint({ "initialSeconds": 0, "running": true, "countingUp": true,
                            "remainingMs": 0, "startedAt": now.getTime() - 20 * minute });
    }

    function runningPomodoro() {
        return checkpoint({ "running": true, "remainingMs": 0, "deadline": now.getTime() + 10 * minute });
    }

    // Checkpoints without the stored settings are legacy ones, so the tests that pass a view
    // here cover a promotion from a checkpoint saved before 3.3; the own count is four.
    function plan(view, session, own) {
        return FocusHub.checkpointPlan(view, session, { "flowmodoro": own, "sessions": 4 },
                                       now.getTime(), bootId);
    }

    function test_runningFlow_underAPomodoroStandby_keepsTheFlow() {
        var p = plan({ "flowmodoro": true }, runningFlow(), false);
        verify(p.resume);
        compare(p.flowmodoro, true);
        verify(p.adoptMode);
    }

    function test_runningPomodoro_underAFlowStandby_keepsThePomodoro() {
        var p = plan({ "flowmodoro": false }, runningPomodoro(), true);
        verify(p.resume);
        compare(p.flowmodoro, false);
        verify(p.adoptMode);
    }

    function test_runningFlowBreak_underAPomodoroStandby_keepsFlowmodoro() {
        // A flow break counts down like any break; only the view can say it is a flow's.
        var session = checkpoint({ "stateVal": 2, "initialSeconds": 300, "running": true,
                                   "remainingMs": 0, "deadline": now.getTime() + 2 * minute });
        var p = plan({ "flowmodoro": true }, session, false);
        verify(p.resume);
        compare(p.flowmodoro, true);
        verify(p.adoptMode);
    }

    function test_pausedPartWay_isInProgress_andKeepsItsMode() {
        var session = checkpoint({ "remainingMs": 600 * 1000 });
        var p = plan({ "flowmodoro": false }, session, true);
        verify(p.resume);
        compare(p.flowmodoro, false);
        verify(p.adoptMode);
    }

    function test_overrunningBreak_isInProgress() {
        var session = checkpoint({ "stateVal": 2, "initialSeconds": 300, "running": true,
                                   "breakOvertime": true, "remainingMs": 0,
                                   "deadline": now.getTime() - minute });
        var p = plan({ "flowmodoro": false }, session, true);
        verify(p.resume);
        compare(p.flowmodoro, false);
        verify(p.adoptMode);
    }

    function test_sameMode_resumesWithoutAdopting() {
        var p = plan({ "flowmodoro": true }, runningFlow(), true);
        verify(p.resume);
        verify(!p.adoptMode);
    }

    function test_untouchedFirstSession_keepsTheOwnMode_andAdoptsNothing() {
        // Nothing to keep, so the promoted copy's setting is not rewritten for it.
        var idle = checkpoint({});
        var p = plan({ "flowmodoro": true }, idle, false);
        compare(p.flowmodoro, false);
        verify(!p.adoptMode);
        // Same direction as the own mode: harmless to restore.
        verify(p.resume);
        // The other direction: left as the fresh idle session the promotion starts from.
        var flowIdle = checkpoint({ "initialSeconds": 0, "countingUp": true, "remainingMs": 0 });
        var q = plan({ "flowmodoro": true }, flowIdle, false);
        verify(!q.resume);
        verify(!q.adoptMode);
    }

    function test_noCheckpoint_resumesNothing() {
        var p = plan({ "flowmodoro": true }, "", false);
        verify(!p.resume);
        verify(!p.adoptMode);
        compare(p.flowmodoro, false);
        verify(!plan(null, "garbage", true).resume);
    }

    function test_staleCheckpoint_resumesNothing_andAdoptsNothing() {
        var otherBoot = TimerLogic.serializeSession(JSON.parse(runningFlow()));
        var parsed = JSON.parse(otherBoot);
        parsed.bootId = "boot-0";
        var p = plan({ "flowmodoro": true }, JSON.stringify(parsed), false);
        verify(!p.resume);
        verify(!p.adoptMode);
        var old = JSON.parse(runningFlow());
        old.savedAt = now.getTime() - 2 * 60 * minute;
        verify(!plan({ "flowmodoro": true }, JSON.stringify(old), false).resume);
    }

    function test_noView_infersTheModeWhereTheCheckpointSaysIt() {
        var flow = plan(null, runningFlow(), false);
        verify(flow.resume);
        compare(flow.flowmodoro, true);
        verify(flow.adoptMode);
        var pomodoro = plan(null, runningPomodoro(), true);
        verify(pomodoro.resume);
        compare(pomodoro.flowmodoro, false);
        verify(pomodoro.adoptMode);
        // A break is a break in both modes: the own setting stands.
        var breakOnly = checkpoint({ "stateVal": 2, "initialSeconds": 300, "running": true,
                                     "remainingMs": 0, "deadline": now.getTime() + minute });
        var b = plan(null, breakOnly, true);
        verify(b.resume);
        compare(b.flowmodoro, true);
        verify(!b.adoptMode);
    }

    function test_contradictoryCheckpoint_isNotResumed() {
        // Only a corrupt value can claim a pomodoro view while counting up.
        var p = plan({ "flowmodoro": false }, runningFlow(), false);
        verify(!p.resume);
        verify(!p.adoptMode);
    }

    function test_sessionInProgress() {
        verify(!FocusHub.sessionInProgress(null));
        verify(!FocusHub.sessionInProgress(JSON.parse(checkpoint({}))));
        verify(FocusHub.sessionInProgress(JSON.parse(checkpoint({ "stateVal": 3 }))));
        verify(FocusHub.sessionInProgress(JSON.parse(runningPomodoro())));
        verify(FocusHub.sessionInProgress(JSON.parse(checkpoint({ "initialSeconds": 0, "countingUp": true,
                                                                   "remainingMs": 5000 }))));
    }

    // --- the settings stored in the checkpoint ----------------------------------------

    function longBreakOfOneSessionCycle() {
        // State 2 with one session to a cycle: the long break, running.
        return checkpoint({ "stateVal": 2, "initialSeconds": 900, "running": true, "remainingMs": 0,
                            "deadline": now.getTime() + 5 * minute,
                            "flowmodoro": false, "sessions": 1 });
    }

    function test_longBreakOfOneSessionCycle_underAFourSessionStandby_staysALongBreak() {
        var p = FocusHub.checkpointPlan({ "flowmodoro": false, "sessions": 1 }, longBreakOfOneSessionCycle(),
                                        { "flowmodoro": false, "sessions": 4 }, now.getTime(), bootId);
        verify(p.resume);
        compare(p.sessions, 1);
        verify(p.adoptSessions);
        verify(!p.adoptMode);
        compare(TimerLogic.sessionKind(2, p.sessions, p.flowmodoro), "longBreak");
        // Without the adoption it would have been read as a short break.
        compare(TimerLogic.sessionKind(2, 4, false), "shortBreak");
    }

    function test_coldStart_withNoView_stillTakesTheStoredCount() {
        // A plasmashell restart where the first copy to load was the old follower.
        var p = FocusHub.checkpointPlan(null, longBreakOfOneSessionCycle(),
                                        { "flowmodoro": true, "sessions": 4 }, now.getTime(), bootId);
        verify(p.resume);
        compare(p.flowmodoro, false);
        compare(p.sessions, 1);
        verify(p.adoptMode);
        verify(p.adoptSessions);
    }

    function test_storedMode_capturesAFlowBreak_withNoView() {
        // A flow's break counts down like any break; only the stored mode tells them apart.
        var flowBreak = checkpoint({ "stateVal": 2, "initialSeconds": 300, "running": true, "remainingMs": 0,
                                     "deadline": now.getTime() + 2 * minute,
                                     "flowmodoro": true, "sessions": 4 });
        var p = FocusHub.checkpointPlan(null, flowBreak, { "flowmodoro": false, "sessions": 4 },
                                        now.getTime(), bootId);
        verify(p.resume);
        compare(p.flowmodoro, true);
        verify(p.adoptMode);
        verify(!p.adoptSessions);
    }

    function test_storedFlow_isKept_underAPomodoroStandby() {
        var flow = checkpoint({ "initialSeconds": 0, "running": true, "countingUp": true, "remainingMs": 0,
                                "startedAt": now.getTime() - 20 * minute,
                                "flowmodoro": true, "sessions": 2 });
        var p = FocusHub.checkpointPlan(null, flow, { "flowmodoro": false, "sessions": 4 },
                                        now.getTime(), bootId);
        verify(p.resume);
        compare(p.flowmodoro, true);
        compare(p.sessions, 2);
        verify(p.adoptMode);
        verify(p.adoptSessions);
    }

    function test_storedSettings_winOverTheView() {
        var p = FocusHub.checkpointPlan({ "flowmodoro": true, "sessions": 3 }, longBreakOfOneSessionCycle(),
                                        { "flowmodoro": true, "sessions": 3 }, now.getTime(), bootId);
        compare(p.flowmodoro, false);
        compare(p.sessions, 1);
    }

    function test_legacyCheckpoint_takesTheViewsCount_atPromotion() {
        var legacy = checkpoint({ "stateVal": 2, "initialSeconds": 900, "running": true, "remainingMs": 0,
                                  "deadline": now.getTime() + 5 * minute });
        var p = FocusHub.checkpointPlan({ "flowmodoro": false, "sessions": 1 }, legacy,
                                        { "flowmodoro": false, "sessions": 4 }, now.getTime(), bootId);
        verify(p.resume);
        compare(p.sessions, 1);
        verify(p.adoptSessions);
    }

    function test_legacyCheckpoint_atColdStart_keepsTheOwnSettings() {
        // A lone widget upgraded mid-session restores exactly as it did before.
        var legacy = checkpoint({ "stateVal": 2, "initialSeconds": 300, "running": true, "remainingMs": 0,
                                  "deadline": now.getTime() + 5 * minute });
        var p = FocusHub.checkpointPlan(null, legacy, { "flowmodoro": false, "sessions": 4 },
                                        now.getTime(), bootId);
        verify(p.resume);
        compare(p.flowmodoro, false);
        compare(p.sessions, 4);
        verify(!p.adoptMode);
        verify(!p.adoptSessions);
    }

    function test_storedSettings_onAStaleOrIdleCheckpoint_areNotAdopted() {
        var stale = JSON.parse(longBreakOfOneSessionCycle());
        stale.bootId = "boot-0";
        var own = { "flowmodoro": true, "sessions": 4 };
        var p = FocusHub.checkpointPlan(null, JSON.stringify(stale), own, now.getTime(), bootId);
        verify(!p.resume);
        verify(!p.adoptMode);
        verify(!p.adoptSessions);
        var old = JSON.parse(longBreakOfOneSessionCycle());
        old.savedAt = now.getTime() - 2 * 60 * minute;
        verify(!FocusHub.checkpointPlan(null, JSON.stringify(old), own, now.getTime(), bootId).adoptSessions);
        // An untouched first session saved under other settings: nothing to keep from it.
        var idle = checkpoint({ "flowmodoro": false, "sessions": 1 });
        var q = FocusHub.checkpointPlan(null, idle, own, now.getTime(), bootId);
        verify(!q.adoptMode);
        verify(!q.adoptSessions);
        compare(q.sessions, 4);
    }

    function test_sameSettings_adoptNothing() {
        var p = FocusHub.checkpointPlan(null, longBreakOfOneSessionCycle(),
                                        { "flowmodoro": false, "sessions": 1 }, now.getTime(), bootId);
        verify(p.resume);
        verify(!p.adoptMode);
        verify(!p.adoptSessions);
    }

    function test_storedModeContradictingTheCount_isNotResumed() {
        // Counting up under a stored pomodoro: only a corrupt value says that.
        var corrupt = checkpoint({ "initialSeconds": 0, "running": true, "countingUp": true, "remainingMs": 0,
                                   "startedAt": now.getTime() - minute, "flowmodoro": false, "sessions": 1 });
        var p = FocusHub.checkpointPlan(null, corrupt, { "flowmodoro": true, "sessions": 4 },
                                        now.getTime(), bootId);
        verify(!p.resume);
        verify(!p.adoptMode);
        verify(!p.adoptSessions);
        compare(p.sessions, 4);
    }

    function test_badOwnCount_fallsBackToOne() {
        var p = FocusHub.checkpointPlan(null, "", { "flowmodoro": false, "sessions": 0 },
                                        now.getTime(), bootId);
        compare(p.sessions, 1);
    }

    // --- the history sync baseline ----------------------------------------------------

    readonly property string syncUrl: "https://fokus-sync.example.workers.dev/v1/history"
    readonly property string otherUrl: "https://elsewhere.example.com/v1/history"
    readonly property string tokenA: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    readonly property string tokenB: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

    // A sink that also does what main.qml does with the baseline: keeps its own persisted
    // value (base), takes the shared one when told (adoptSyncBase()), and on promotion
    // re-announces its settings (announceSyncCredentials()). Histories are mirrored too, so
    // a scenario can follow what each copy would hold in its configuration.
    function makeSyncSink(name, url, token, base, historyJson) {
        var sink = makeSink(name);
        sink.id = -1;
        sink.url = url;
        sink.token = token;
        sink.base = base || "";
        sink.history = historyJson || "";
        sink.adopt = function() {
            var next = FocusHub.claimSyncBase(sink.id, sink.url, sink.token, sink.base);
            if (next !== null && next !== "")
                sink.base = next;
        };
        sink.announce = function() {
            FocusHub.setSyncCredentials(sink.id, sink.url, sink.token, sink.base);
            sink.adopt();
        };
        sink.hubReceive = function(fields) {
            sink.received.push(fields);
            if (fields.history !== undefined && fields.history !== sink.history) {
                if (!FocusHub.isPrimary(sink.id) && FocusHub.mustForgetSyncBase(sink.url, sink.token, sink.base))
                    sink.base = "";
                sink.history = fields.history;
            }
            if (fields.syncBase !== undefined)
                sink.adopt();
        };
        sink.hubPromote = function() {
            sink.promoted++;
            sink.announce();
        };
        return sink;
    }

    // Registers like main.qml's Component.onCompleted, and syncs a follower.
    function join(sink) {
        sink.id = FocusHub.register(sink, {
            "history": sink.history,
            "syncEndpoint": sink.url,
            "syncToken": sink.token,
            "syncBase": sink.base
        }, now);
        if (!FocusHub.isPrimary(sink.id))
            FocusHub.sync(sink.id);
        return sink.id;
    }

    function base(revision, entries, url) {
        return SyncLogic.makeBase(url || syncUrl, revision, history(entries));
    }

    function remote(revision, entries) {
        var parsed = SyncLogic.parseSnapshot(JSON.stringify({ "revision": revision,
            "history": { "format": "fokus-history", "version": 1, "entries": entries } }));
        verify(parsed.ok);
        return parsed;
    }

    // The oracle's sequence. P owned sync and confirmed a session titled X at r1. Later Q
    // owned it and confirmed the rename X -> Y at r2, which reached P as history. While this
    // desktop was off, another computer renamed it back Y -> X at r3. P is next to own sync.
    function test_syncBase_confirmedRenameReachesTheNextOwner() {
        var x = entry(50, "X");
        var y = entry(50, "Y");

        // First plasmashell: P loads first and owns sync; Q follows with nothing synced yet.
        var p = makeSyncSink("p", syncUrl, tokenA, base(1, [x]), history([x]));
        var q = makeSyncSink("q", syncUrl, tokenA, "", history([x]));
        join(p);
        join(q);
        compare(q.base, base(1, [x]), "a follower with no baseline takes the shared one");

        // Next plasmashell: Q happens to load first and owns sync.
        FocusHub.resetForTests();
        join(q);
        join(p);
        verify(FocusHub.isPrimary(q.id));
        // Q renames X -> Y and its sync confirms r2: the history and the baseline both go out.
        FocusHub.publish(q.id, { "history": history([y]) });
        q.base = base(2, [y]);
        verify(FocusHub.publishSyncBase(q.id, syncUrl, tokenA, q.base));
        compare(p.history, history([y]));
        compare(p.base, base(2, [y]), "P's persisted baseline follows the confirmed one");

        // Later P owns sync again, local Y, and the server holds the other computer's r3 X.
        FocusHub.resetForTests();
        join(p);
        verify(FocusHub.isPrimary(p.id));
        var plan = SyncLogic.planAfterGet(p.history, remote(3, [x]), p.base, syncUrl, now);
        compare(plan.action, "accept", "the newer remote rename is taken, nothing is overwritten");
        compare(JSON.parse(plan.history), [x]);

        // What happened before: P still on r1 X pushed Y back over the newer rename.
        var stale = SyncLogic.planAfterGet(p.history, remote(3, [x]), base(1, [x]), syncUrl, now);
        compare(stale.action, "put");
        compare(JSON.parse(stale.history), [y]);
    }

    function test_syncBase_promotedCopyKeepsTheConfirmedBaseline() {
        var x = entry(50, "X");
        var y = entry(50, "Y");
        var p = makeSyncSink("p", syncUrl, tokenA, base(1, [x]), history([x]));
        var q = makeSyncSink("q", syncUrl, tokenA, "", history([x]));
        join(p);
        join(q);
        verify(FocusHub.publishSyncBase(p.id, syncUrl, tokenA, base(2, [x])));
        compare(q.base, base(2, [x]));
        FocusHub.unregister(p.id);
        compare(q.promoted, 1);
        compare(q.base, base(2, [x]));
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), base(2, [x]));
        // An ordinary rename right after the promotion is merged, not refused for want of one.
        var plan = SyncLogic.planAfterGet(history([y]), remote(2, [x]), q.base, syncUrl, now);
        compare(plan.action, "put");
        compare(JSON.parse(plan.history), [y]);
    }

    function test_syncBase_otherCredentialsAreNeverTouched() {
        var p = makeSyncSink("p", syncUrl, tokenA, base(1, [entry(50, "X")]));
        var otherToken = makeSyncSink("token", syncUrl, tokenB, base(1, [entry(70, "own")]));
        var otherUrlSink = makeSyncSink("url", otherUrl, tokenA, base(1, [entry(80, "own")], otherUrl));
        var unset = makeSyncSink("unset", "", "", "");
        join(p);
        join(otherToken);
        join(otherUrlSink);
        join(unset);
        var before = [otherToken.base, otherUrlSink.base, unset.base];

        verify(FocusHub.publishSyncBase(p.id, syncUrl, tokenA, base(5, [entry(50, "Y")])));
        compare([otherToken.base, otherUrlSink.base, unset.base], before);

        // Nor is the record touched by them: a higher revision under other credentials is
        // not an offer for this one.
        otherToken.base = base(9, [entry(70, "own")]);
        compare(FocusHub.claimSyncBase(otherToken.id, syncUrl, tokenB, otherToken.base), null);
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), base(5, [entry(50, "Y")]));
        compare(FocusHub.syncBaseFor(syncUrl, tokenB), "");
        compare(FocusHub.syncBaseFor(otherUrl, tokenA), "");
        compare(FocusHub.syncBaseFor("", ""), "");
    }

    function test_syncBase_followerWithANewerBaselineSeedsThePrimary() {
        var p = makeSyncSink("p", syncUrl, tokenA, base(1, [entry(50, "X")]));
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, [entry(50, "Y")]));
        join(p);
        join(q);
        compare(p.base, base(2, [entry(50, "Y")]), "the primary takes the later confirmation");
        compare(q.base, base(2, [entry(50, "Y")]));
    }

    function test_syncBase_staleFollowerNeverOverwritesIt() {
        var p = makeSyncSink("p", syncUrl, tokenA, base(3, [entry(50, "X")]));
        join(p);
        // Lower than what the primary holds: refused, and the follower is brought up to it.
        var older = makeSyncSink("older", syncUrl, tokenA, base(1, [entry(50, "old")]));
        join(older);
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), base(3, [entry(50, "X")]));
        compare(older.base, base(3, [entry(50, "X")]));

        // Once confirmed in this plasmashell, not even a higher revision replaces it - that
        // copy missed this confirmation, whatever it holds.
        verify(FocusHub.publishSyncBase(p.id, syncUrl, tokenA, base(4, [entry(50, "Y")])));
        var odd = makeSyncSink("odd", syncUrl, tokenA, base(9, [entry(50, "Z")]));
        join(odd);
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), base(4, [entry(50, "Y")]));
        compare(p.base, base(3, [entry(50, "X")]), "p's own write is main.qml's, not the hub's");
        compare(odd.base, base(4, [entry(50, "Y")]));
        compare(FocusHub.claimSyncBase(odd.id, syncUrl, tokenA, base(10, [])), base(4, [entry(50, "Y")]));
    }

    function test_syncBase_onlyThePrimaryConfirms() {
        var p = makeSyncSink("p", syncUrl, tokenA, base(1, [entry(50, "X")]));
        var q = makeSyncSink("q", syncUrl, tokenA, "");
        join(p);
        join(q);
        verify(!FocusHub.publishSyncBase(q.id, syncUrl, tokenA, base(7, [])));
        verify(!FocusHub.setSyncCredentials(q.id, syncUrl, tokenB, ""));
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), base(1, [entry(50, "X")]));
    }

    function test_syncBase_unusableBaselinesAreNeitherSeededNorHandedOut() {
        // Recorded for another endpoint, unreadable, or empty: nothing to share.
        var p = makeSyncSink("p", syncUrl, tokenA, base(4, [], otherUrl));
        join(p);
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), "");
        var q = makeSyncSink("q", syncUrl, tokenA, "{broken");
        join(q);
        compare(q.base, "{broken", "a copy is never handed an empty baseline");
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), "");
        verify(!FocusHub.publishSyncBase(p.id, syncUrl, tokenA, "{broken"));
        verify(!FocusHub.publishSyncBase(p.id, syncUrl, "", base(1, [])));
    }

    function test_syncBase_primarySettingsChangeStartsAgainForTheNewCredentials() {
        var p = makeSyncSink("p", syncUrl, tokenA, base(4, [entry(50, "X")]));
        var q = makeSyncSink("q", syncUrl, tokenB, base(6, [entry(50, "B")]));
        join(p);
        join(q);
        compare(FocusHub.syncBaseFor(syncUrl, tokenB), "");
        // The primary switches to token B; main.qml clears its own baseline first.
        p.token = tokenB;
        p.base = "";
        p.announce();
        compare(FocusHub.syncBaseFor(syncUrl, tokenB), base(6, [entry(50, "B")]));
        compare(p.base, base(6, [entry(50, "B")]), "a follower already on B hands its baseline over");
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), "");
    }

    function test_syncBase_followerSettingsChangeTakesTheMatchingRecord() {
        var p = makeSyncSink("p", syncUrl, tokenA, base(4, [entry(50, "X")]));
        var q = makeSyncSink("q", syncUrl, tokenB, "");
        join(p);
        join(q);
        compare(q.base, "");
        q.token = tokenA;
        q.announce();
        compare(q.base, base(4, [entry(50, "X")]));
    }

    function test_syncBase_lastCopyGoneForgetsIt() {
        var p = makeSyncSink("p", syncUrl, tokenA, base(4, []));
        join(p);
        FocusHub.unregister(p.id);
        compare(FocusHub.syncBaseFor(syncUrl, tokenA), "");
    }

    // --- fail closed: other credentials, late copies ------------------------------------

    function test_syncBase_followerUnderOtherCredentialsForgetsItOnDifferentHistory() {
        var p = makeSyncSink("p", syncUrl, tokenB, base(5, [entry(50, "X")]), history([entry(50, "X")]));
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, [entry(50, "X")]), history([entry(50, "X")]));
        join(p);
        join(q);
        // Joining with the history it already holds is no reason.
        compare(q.base, base(2, [entry(50, "X")]));
        // The same history published again is none either.
        FocusHub.publish(p.id, { "history": history([entry(50, "X")]) });
        compare(q.base, base(2, [entry(50, "X")]));
        // A different one, from a primary syncing elsewhere, is.
        FocusHub.publish(p.id, { "history": history([entry(50, "Y")]) });
        compare(q.base, "");
        compare(q.history, history([entry(50, "Y")]));
    }

    function test_syncBase_keptForAPrimaryThatDoesNotSyncOrMatches() {
        var p = makeSyncSink("p", "", "", "", history([]));
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, []), history([]));
        join(p);
        join(q);
        FocusHub.publish(p.id, { "history": history([entry(5, "local")]) });
        compare(q.base, base(2, []), "sessions recorded on this machine are what a baseline expects");
        verify(!FocusHub.mustForgetSyncBase(syncUrl, tokenA, base(2, [])));
        FocusHub.resetForTests();
        FocusHub.register(makeSink("a"), { "syncEndpoint": syncUrl, "syncToken": tokenA }, now);
        verify(!FocusHub.mustForgetSyncBase(syncUrl, tokenA, base(2, [])));
        verify(FocusHub.mustForgetSyncBase(syncUrl, tokenB, base(2, [])));
        verify(!FocusHub.mustForgetSyncBase(syncUrl, tokenB, ""), "nothing to forget");
    }

    function test_join_staleCopyDoesNotBringARenamedSessionBack() {
        var x = entry(50, "X");
        var y = entry(50, "Y");
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, [y]), history([y]));
        var p = makeSyncSink("p", syncUrl, tokenA, base(1, [x]), history([x]));
        join(q);
        join(p);
        compare(FocusHub.snapshot().history, history([y]));
        compare(p.history, history([y]));
        // So the next sync has nothing to send, rather than the duplicate X + Y.
        var plan = SyncLogic.planAfterGet(FocusHub.snapshot().history, remote(2, [y]), q.base, syncUrl, now);
        compare(plan.action, "accept");
    }

    function test_join_keepsDistinctSessionsAndAOneSidedCorrection() {
        var x = entry(50, "X");
        var corrected = entry(50, "Z");
        var shared = entry(40, "on the primary");
        var offline = entry(30, "only on the late copy");
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, [x]), history([x, shared]));
        var p = makeSyncSink("p", syncUrl, tokenA, base(2, [x]), history([corrected, offline]));
        join(q);
        join(p);
        compare(JSON.parse(FocusHub.snapshot().history), [corrected, shared, offline]);
    }

    function test_join_conflictKeepsTheCanonicalMomentAndTheRest() {
        var x = entry(50, "X");
        var offline = entry(30, "only on the late copy");
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, [x]), history([entry(50, "Y")]));
        var p = makeSyncSink("p", syncUrl, tokenA, base(2, [x]), history([entry(50, "W"), offline]));
        join(q);
        join(p);
        compare(JSON.parse(FocusHub.snapshot().history), [entry(50, "Y"), offline]);
    }

    function test_join_withoutCloudHistoryKeepsTheLocalUnion() {
        var q = makeSyncSink("q", "", "", "", history([entry(50, "X")]));
        var p = makeSyncSink("p", "", "", "", history([entry(50, "Y")]));
        join(q);
        join(p);
        compare(JSON.parse(FocusHub.snapshot().history).length, 2);
    }

    function test_join_knownCloudHistoryRefusesSameMomentAmbiguity() {
        // The primary has synced; the late copy never has, and disagrees about one moment.
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, [entry(50, "X")]), history([entry(50, "X")]));
        var p = makeSyncSink("p", "", "", "", history([entry(50, "Y"), entry(20, "new")]));
        join(q);
        join(p);
        compare(JSON.parse(FocusHub.snapshot().history), [entry(50, "X"), entry(20, "new")]);
    }

    // --- a conflicting join is backed up, never silently dropped --------------------

    function test_join_conflictIsFlaggedOnceAndOnlyForThatCopy() {
        var a = entry(50, "A");
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, [a]), history([entry(50, "Y")]));
        var p = makeSyncSink("p", syncUrl, tokenA, base(2, [a]), history([entry(50, "X")]));
        var r = makeSyncSink("r", syncUrl, tokenA, base(2, [a]), history([entry(10, "distinct")]));
        join(q);
        join(p);
        join(r);
        verify(!FocusHub.takeJoinConflict(q.id), "the primary never joins anything");
        verify(FocusHub.takeJoinConflict(p.id));
        verify(!FocusHub.takeJoinConflict(p.id), "asked once");
        verify(!FocusHub.takeJoinConflict(r.id), "a clean merge is not a conflict");
    }

    function test_join_unreadableHistoryIsFlaggedNotDropped() {
        FocusHub.register(makeSink("q"), { "history": history([entry(50, "Y")]) }, now);
        var id = FocusHub.register(makeSink("p"), { "history": "{not json" }, now);
        verify(FocusHub.takeJoinConflict(id));
        compare(FocusHub.snapshot().history, history([entry(50, "Y")]));
        var empty = FocusHub.register(makeSink("e"), { "history": "" }, now);
        verify(!FocusHub.takeJoinConflict(empty));
    }

    // What main.qml does on a conflicting join, step by step: the raw history is backed up
    // before sync() replaces it. The conflicting X stays out of the shared record and
    // survives, raw, in the backup. Nothing about either is printed on the way.
    function test_join_conflictingSourceSurvivesInTheBackup() {
        failOnWarning(/.*/);
        var a = entry(50, "A");
        var q = makeSyncSink("q", syncUrl, tokenA, base(2, [a]), history([entry(50, "Y")]));
        var p = makeSyncSink("p", syncUrl, tokenA, base(2, [a]), history([entry(50, "X"), entry(10, "kept")]));
        var raw = p.history;
        join(q);
        p.id = FocusHub.register(p, { "history": p.history, "syncEndpoint": p.url,
                                       "syncToken": p.token, "syncBase": p.base }, now);
        verify(FocusHub.takeJoinConflict(p.id));
        var backup = FocusHub.appendJoinBackup("", raw, 1234);
        verify(backup.stored);
        compare(backup.reason, "stored");
        FocusHub.sync(p.id);

        compare(JSON.parse(p.history), [entry(50, "Y"), entry(10, "kept")]);
        var archive = JSON.parse(backup.archive);
        compare(archive.version, 1);
        compare(archive.snapshots.length, 1);
        compare(archive.snapshots[0].savedAt, 1234);
        compare(archive.snapshots[0].history, raw);
        compare(JSON.parse(archive.snapshots[0].history)[0], entry(50, "X"));
        verify(backup.archive.indexOf(tokenA) === -1, "no credentials in the backup");
    }

    function test_joinBackup_neverReplaces() {
        var archive = "";
        for (var i = 0; i < 6; i++) {
            var step = FocusHub.appendJoinBackup(archive, history([entry(i + 1, "s" + i)]), i);
            verify(step.stored);
            archive = step.archive;
        }
        // The same snapshot again is already kept: nothing to write.
        var again = FocusHub.appendJoinBackup(archive, history([entry(1, "s0")]), 99);
        verify(again.stored);
        compare(again.reason, "already");
        compare(again.archive, null);
        compare(JSON.parse(archive).snapshots.length, 6);
        // Even an unreadable old archive is kept verbatim.
        var broken = FocusHub.appendJoinBackup("{oops", history([]), 1);
        verify(broken.stored);
        var saved = JSON.parse(broken.archive);
        compare(saved.previousArchive, "{oops");
        compare(saved.snapshots[0].history, history([]));
    }

    function test_syncBase_syncPromptsOnlyWhenThereIsARecord() {
        var a = makeSink("a");
        var b = makeSink("b");
        FocusHub.register(a, {}, now);
        var idB = FocusHub.register(b, {}, now);
        FocusHub.sync(idB);
        verify(lastReceived(b).syncBase === undefined);
    }
}
