import QtQuick
import QtTest
import "../package/contents/ui/lib/timer.js" as TimerLogic

TestCase {
    name: "TimerLogic"

    function test_isBreak_data() {
        return [
            { tag: "first focus", state: 1, expected: false },
            { tag: "first break", state: 2, expected: true },
            { tag: "second focus", state: 3, expected: false },
            { tag: "last break", state: 8, expected: true }
        ];
    }

    function test_isBreak(data) {
        compare(TimerLogic.isBreak(data.state), data.expected);
    }

    function test_isLongBreak() {
        verify(!TimerLogic.isLongBreak(2, 4));
        verify(!TimerLogic.isLongBreak(6, 4));
        verify(TimerLogic.isLongBreak(8, 4));
        // A single-session run has no short break at all.
        verify(TimerLogic.isLongBreak(2, 1));
    }

    function test_sessionKind_data() {
        return [
            { tag: "focus", state: 1, flow: false, expected: "focus" },
            { tag: "short break", state: 2, flow: false, expected: "shortBreak" },
            { tag: "long break", state: 8, flow: false, expected: "longBreak" },
            { tag: "flow", state: 1, flow: true, expected: "flow" },
            { tag: "flow break", state: 2, flow: true, expected: "flowBreak" },
            // Flowmodoro has no long break, even on the state that would be one.
            { tag: "flow ignores long break", state: 8, flow: true, expected: "flowBreak" }
        ];
    }

    function test_sessionKind(data) {
        compare(TimerLogic.sessionKind(data.state, 4, data.flow), data.expected);
    }

    function test_nextState_cycles() {
        var seen = [];
        var s = 1;
        for (var i = 0; i < 8; i++) {
            s = TimerLogic.nextState(s, 4, {});
            seen.push(s);
        }
        compare(seen, [2, 3, 4, 5, 6, 7, 8, 1]);
    }

    function test_nextState_skipsShortBreaks() {
        var opts = { skipShortBreak: true };
        // 1 -> (2 skipped) -> 3
        compare(TimerLogic.nextState(1, 4, opts), 3);
        compare(TimerLogic.nextState(3, 4, opts), 5);
        // The long break is not a short break and must still run.
        compare(TimerLogic.nextState(7, 4, opts), 8);
    }

    function test_nextState_skipsLongBreak() {
        var opts = { skipLongBreak: true };
        // Short breaks are untouched...
        compare(TimerLogic.nextState(1, 4, opts), 2);
        // ...and the long break wraps straight back to the first focus session.
        compare(TimerLogic.nextState(7, 4, opts), 1);
    }

    function test_nextState_skipsBothBreaks() {
        var opts = { skipShortBreak: true, skipLongBreak: true };
        compare(TimerLogic.nextState(1, 4, opts), 3);
        compare(TimerLogic.nextState(7, 4, opts), 1);
        // Must terminate even when every break is disabled.
        compare(TimerLogic.nextState(1, 1, opts), 1);
    }

    function test_nextState_flowmodoroIgnoresBreakSettings() {
        var opts = { flowmodoro: true, skipShortBreak: true, skipLongBreak: true };
        compare(TimerLogic.nextState(1, 4, opts), 2);
        compare(TimerLogic.nextState(7, 4, opts), 8);
    }

    function test_sessionNumber_data() {
        return [
            { tag: "first focus", state: 1, expected: 1 },
            // The break after session 1 still belongs to session 1.
            { tag: "break after first", state: 2, expected: 1 },
            { tag: "second focus", state: 3, expected: 2 },
            { tag: "break after second", state: 4, expected: 2 },
            { tag: "last focus of four", state: 7, expected: 4 },
            { tag: "long break of four", state: 8, expected: 4 }
        ];
    }

    function test_sessionNumber(data) {
        compare(TimerLogic.sessionNumber(data.state), data.expected);
    }

    function test_prevState() {
        compare(TimerLogic.prevState(4), 3);
        compare(TimerLogic.prevState(2), 1);
        // Never runs off the start of the cycle.
        compare(TimerLogic.prevState(1), 1);
    }

    function test_matchPreset_data() {
        return [
            { tag: "classic", f: 25, s: 5, l: 20, expected: 0 },
            { tag: "deep work", f: 50, s: 10, l: 30, expected: 1 },
            { tag: "90/20", f: 90, s: 20, l: 30, expected: 2 },
            // Anything that is not an exact triple match is custom, which is
            // index presets.length.
            { tag: "one value off", f: 25, s: 5, l: 21, expected: 3 },
            { tag: "focus off", f: 30, s: 5, l: 20, expected: 3 },
            { tag: "all custom", f: 13, s: 3, l: 7, expected: 3 },
            // Zero breaks are legal (they mean "skip") and must not match a preset.
            { tag: "skipped breaks", f: 25, s: 0, l: 0, expected: 3 }
        ];
    }

    function test_matchPreset(data) {
        compare(TimerLogic.matchPreset(data.f, data.s, data.l), data.expected);
    }

    function test_presetTable() {
        // The context menu and the config page both index into this list, so its
        // shape is part of the contract.
        compare(TimerLogic.presetCount(), 3);
        compare(TimerLogic.presetAt(0).focus, 25);
        compare(TimerLogic.presetAt(2).focus, 90);
        compare(TimerLogic.presetAt(2).shortBreak, 20);
        compare(TimerLogic.presetAt(2).longBreak, 30);
        // Every preset must round-trip through matchPreset.
        for (var i = 0; i < TimerLogic.presetCount(); i++) {
            var p = TimerLogic.presetAt(i);
            compare(TimerLogic.matchPreset(p.focus, p.shortBreak, p.longBreak), i);
        }
    }

    function test_formatCounter_data() {
        return [
            { tag: "zero", seconds: 0, expected: "00:00" },
            { tag: "seconds", seconds: 9, expected: "00:09" },
            { tag: "minutes", seconds: 25 * 60, expected: "25:00" },
            { tag: "under an hour", seconds: 59 * 60 + 59, expected: "59:59" },
            { tag: "an hour", seconds: 3600, expected: "1:00:00" },
            { tag: "over an hour", seconds: 3600 + 5 * 60 + 3, expected: "1:05:03" },
            // Negative input is a break overrun. Both % and Math.floor misbehave
            // on negative numbers, so these guard the sign handling.
            { tag: "one second over", seconds: -1, expected: "-00:01" },
            { tag: "over by minutes", seconds: -83, expected: "-01:23" },
            { tag: "over by a full minute", seconds: -60, expected: "-01:00" },
            { tag: "over by more than an hour", seconds: -(3600 + 60 + 3), expected: "-1:01:03" }
        ];
    }

    function test_formatCounter(data) {
        compare(TimerLogic.formatCounter(data.seconds), data.expected);
    }

    function test_progressFraction_data() {
        return [
            { tag: "full", left: 300, total: 300, expected: 1 },
            { tag: "half", left: 150, total: 300, expected: 0.5 },
            { tag: "empty", left: 0, total: 300, expected: 0 },
            // A counting-up flow session has no known length.
            { tag: "no length", left: 42, total: 0, expected: 1 },
            // Scrolling can push the counter past either end.
            { tag: "clamped high", left: 400, total: 300, expected: 1 },
            { tag: "clamped low", left: -5, total: 300, expected: 0 }
        ];
    }

    function test_progressFraction(data) {
        compare(TimerLogic.progressFraction(data.left, data.total), data.expected);
    }

    function test_shouldTick_data() {
        return [
            { tag: "inside the window", left: 5, total: 1500, tick: 10, brk: false, expected: true },
            { tag: "on the boundary", left: 10, total: 1500, tick: 10, brk: false, expected: true },
            { tag: "outside the window", left: 11, total: 1500, tick: 10, brk: false, expected: false },
            { tag: "already finished", left: 0, total: 1500, tick: 10, brk: false, expected: false },
            { tag: "breaks are not warned", left: 5, total: 300, tick: 10, brk: true, expected: false },
            // A flowmodoro flow counts up and has no length, so it has no
            // deadline to warn about - it used to tick through its first
            // tickingSeconds instead.
            { tag: "counting-up flow", left: 5, total: 0, tick: 10, brk: false, expected: false },
            { tag: "ticking disabled by zero window", left: 5, total: 1500, tick: 0, brk: false, expected: false },
            // A break overrun counts negative and must stay silent.
            { tag: "break overrun", left: -12, total: 300, tick: 10, brk: true, expected: false }
        ];
    }

    function test_shouldTick(data) {
        compare(TimerLogic.shouldTick(data.left, data.total, data.tick, data.brk), data.expected);
    }

    function test_tickVolume_rampsUpToFull() {
        // First tick must be audible, last tick must be full volume.
        var first = TimerLogic.tickVolume(10, 10);
        var last = TimerLogic.tickVolume(1, 10);
        verify(first > 0, "the first tick must not be silent");
        compare(last, 1);
        verify(last > first);
        // Monotonic as the deadline approaches.
        for (var s = 10; s > 1; s--)
            verify(TimerLogic.tickVolume(s - 1, 10) > TimerLogic.tickVolume(s, 10));
    }

    function test_tickVolume_edgeWindows() {
        // A one-second window has only one tick, which is the last one.
        compare(TimerLogic.tickVolume(1, 1), 1);
        // A long window must still start audible rather than near zero.
        verify(TimerLogic.tickVolume(60, 60) >= 0.3);
        compare(TimerLogic.tickVolume(1, 60), 1);
    }

    function test_overrunReminderMs() {
        compare(TimerLogic.overrunReminderMs(60), 60000);
        // A hand-edited or unset value must not turn the reminder into a machine gun.
        compare(TimerLogic.overrunReminderMs(0), 60000);
        compare(TimerLogic.overrunReminderMs(undefined), 60000);
        compare(TimerLogic.overrunReminderMs(-5), 60000);
        compare(TimerLogic.overrunReminderMs(1), 10000);
    }

    function test_flowReminderMs() {
        compare(TimerLogic.flowReminderMs(30), 30 * 60000);
        compare(TimerLogic.flowReminderMs(1), 60000);
        // Same guard as the overrun reminder: an unset or hand-edited value falls back
        // rather than nagging every few seconds.
        compare(TimerLogic.flowReminderMs(0), 30 * 60000);
        compare(TimerLogic.flowReminderMs(undefined), 30 * 60000);
        compare(TimerLogic.flowReminderMs(-5), 30 * 60000);
    }

    function test_elapsedSeconds() {
        // Countdown: elapsed is what has been used up.
        compare(TimerLogic.elapsedSeconds(1500, 1500, false), 0);
        compare(TimerLogic.elapsedSeconds(1500, 900, false), 600);
        // A break overrun has run longer than its length, which is not an error.
        compare(TimerLogic.elapsedSeconds(300, -60, false), 360);
        // A flow counts up, so its counter already IS the elapsed time.
        compare(TimerLogic.elapsedSeconds(0, 742, true), 742);
    }

    function test_segmentSeconds() {
        // No switch yet: the whole session so far belongs to one task.
        compare(TimerLogic.segmentSeconds(600, 0), 600);
        compare(TimerLogic.segmentSeconds(600, undefined), 600);
        // Switched at 600: the second task owns only what came after.
        compare(TimerLogic.segmentSeconds(900, 600), 300);
        // Never negative, however the state was restored.
        compare(TimerLogic.segmentSeconds(100, 600), 0);
    }

    function test_formatDurationCompact() {
        // Stats figures: no seconds, because a total is a length and not a clock time.
        compare(TimerLogic.formatDurationCompact(0), "0m");
        compare(TimerLogic.formatDurationCompact(45), "1m");
        compare(TimerLogic.formatDurationCompact(1500), "25m");
        compare(TimerLogic.formatDurationCompact(3600), "1h");
        compare(TimerLogic.formatDurationCompact(3900), "1h05");
        compare(TimerLogic.formatDurationCompact(8 * 3600), "8h");
        compare(TimerLogic.formatDurationCompact(49800), "13h50");
        // Rounding up the minutes must not leave "4h60".
        compare(TimerLogic.formatDurationCompact(3599), "1h");
        compare(TimerLogic.formatDurationCompact(-30), "0m");
    }

    function test_formatCounterPanel_neverGrowsAnHoursField() {
        // A vertical panel is about five glyphs wide, so the panel format has no hours
        // field: past an hour the minutes simply keep counting.
        compare(TimerLogic.formatCounterPanel(1500), "25:00");
        compare(TimerLogic.formatCounterPanel(59), "00:59");
        compare(TimerLogic.formatCounterPanel(0), "00:00");
        compare(TimerLogic.formatCounterPanel(3900), "65:00");
        compare(TimerLogic.formatCounterPanel(7500), "125:00");
        // A break overrun keeps its minus, as in formatCounter().
        compare(TimerLogic.formatCounterPanel(-300), "-05:00");
        compare(TimerLogic.formatCounterPanel(-59), "-00:59");

        // The popup and tooltip are untouched: there the hours field is wanted.
        compare(TimerLogic.formatCounter(3900), "1:05:00");
        compare(TimerLogic.formatCounter(1500), "25:00");
    }

    function test_canDiscardSession_data() {
        return [
            { tag: "focus counting", onBreak: false, overrunning: false, running: true, paused: false, expected: true },
            { tag: "focus paused part-way", onBreak: false, overrunning: false, running: false, paused: true, expected: true },
            { tag: "focus not started", onBreak: false, overrunning: false, running: false, paused: false, expected: false },
            { tag: "break counting", onBreak: true, overrunning: false, running: true, paused: false, expected: false },
            { tag: "break paused", onBreak: true, overrunning: false, running: false, paused: true, expected: false },
            { tag: "break overrun", onBreak: true, overrunning: true, running: true, paused: false, expected: false }
        ];
    }

    function test_canDiscardSession(data) {
        compare(TimerLogic.canDiscardSession(data.onBreak, data.overrunning, data.running, data.paused), data.expected);
    }

    function test_isTimeGap() {
        // A normal tick, and a slow one.
        verify(!TimerLogic.isTimeGap(250));
        verify(!TimerLogic.isTimeGap(2000));
        verify(!TimerLogic.isTimeGap(60 * 1000));
        // The boundary itself is not a gap; a hair past it is.
        verify(!TimerLogic.isTimeGap(5 * 60 * 1000));
        verify(TimerLogic.isTimeGap(5 * 60 * 1000 + 1));
        // A suspend.
        verify(TimerLogic.isTimeGap(9 * 60 * 60 * 1000));
        // A clock correction backwards is not a gap.
        verify(!TimerLogic.isTimeGap(-3600 * 1000));
    }
}
