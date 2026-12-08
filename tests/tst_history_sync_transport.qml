import QtQuick
import QtTest
import "../package/contents/ui/lib"

// HistorySyncTransport's commands, answered by a fake exec: what is run, in what order, that
// no secret or history ever appears in one, and that only the request's own directory is
// ever cleaned up. The spool writer is a fake too, so nothing touches the disk.
TestCase {
    id: testCase

    name: "HistorySyncTransport"

    readonly property string url: "https://fokus-sync.example.workers.dev/v1/history"
    readonly property string token: "SECRET0123456789abcdef0123456789"
    readonly property string body: "{\"revision\":0,\"history\":{\"task\":\"PRIVATE-TASK\"}}"
    readonly property string dir: "/run/user/1000/fokus-sync.Ab12Cd"

    Component {
        id: transportComponent

        HistorySyncTransport {
        }
    }

    function makeShell() {
        var shell = { "runs": [], "stopped": [], "writes": [] };
        shell.exec = function(cmd, callback) {
            shell.runs.push({ "cmd": cmd, "callback": callback });
        };
        shell.stopExec = function(cmd) {
            shell.stopped.push(cmd);
        };
        shell.answer = function(index, exitCode, stdout) {
            var run = shell.runs[index];
            run.callback(run.cmd, exitCode, 0, stdout, "");
        };
        return shell;
    }

    function makeTransport(shell, writeOk) {
        var transport = createTemporaryObject(transportComponent, testCase, {
            "exec": shell.exec,
            "stopExec": shell.stopExec,
            "writeSpool": function(path, hex) {
                shell.writes.push({ "dir": path, "hex": hex });
                return writeOk !== false;
            }
        });
        verify(transport);
        return transport;
    }

    function makeDone() {
        var done = { "results": [] };
        done.fn = function(result) {
            done.results.push(result);
        };
        return done;
    }

    function hexToText(hex) {
        var escaped = "";
        for (var i = 0; i < hex.length; i += 2)
            escaped += "%" + hex.substr(i, 2);
        return decodeURIComponent(escaped);
    }

    function cleanup(path) {
        return "rm -f -- '" + path + "/request.ini' '" + path + "/request.ini.lock'; rmdir -- '" + path + "'";
    }

    function verifyNoSecretsIn(shell) {
        for (var i = 0; i < shell.runs.length; i++) {
            var cmd = shell.runs[i].cmd;
            verify(cmd.indexOf(token) === -1, "no token on a command line: " + cmd);
            verify(cmd.indexOf("PRIVATE-TASK") === -1, "no history on a command line: " + cmd);
            verify(cmd.indexOf(url) === -1, "no endpoint on a command line: " + cmd);
        }
    }

    function test_helperPathIsTheShippedScript() {
        var transport = makeTransport(makeShell());
        verify(transport.helperPath.charAt(0) === "/");
        verify(/\/contents\/code\/history_sync\.py$/.test(transport.helperPath), transport.helperPath);
    }

    function test_aRequestAllocatesWritesRunsAndCleansUp() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        var done = makeDone();
        var handle = transport.send("PUT", url, token, body, done.fn);
        verify(typeof handle.cancel === "function");

        compare(shell.runs.length, 1);
        var alloc = shell.runs[0].cmd;
        verify(alloc.indexOf("umask 077 && mktemp -d \"${XDG_RUNTIME_DIR:-/tmp}/fokus-sync.XXXXXX\"") !== -1, alloc);
        compare(shell.writes.length, 0);

        shell.answer(0, 0, dir + "\n");
        compare(shell.writes.length, 1);
        compare(shell.writes[0].dir, dir);
        compare(hexToText(shell.writes[0].hex), "PUT\n" + url + "\n" + token + "\n" + body);

        compare(shell.runs.length, 2);
        compare(shell.runs[1].cmd, "python3 -I '" + transport.helperPath + "' '" + dir + "'");
        compare(done.results.length, 0);

        shell.answer(1, 0, "{\"status\":200,\"body\":\"{\\\"revision\\\":1}\"}\n");
        compare(shell.runs.length, 3);
        compare(shell.runs[2].cmd, cleanup(dir));
        compare(done.results.length, 1);
        compare(done.results[0], { "status": 200, "body": "{\"revision\":1}" });
        verifyNoSecretsIn(shell);
    }

    function test_redirectIsPassedOnAsAnAnswer() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        var done = makeDone();
        transport.send("GET", url, token, "", done.fn);
        shell.answer(0, 0, dir);
        shell.answer(1, 0, "{\"status\":302,\"body\":\"\"}");
        compare(done.results, [{ "status": 302, "body": "" }]);
    }

    function test_allocationsAreDistinctCommands() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        transport.send("GET", url, token, "", makeDone().fn);
        transport.send("GET", url, token, "", makeDone().fn);
        verify(shell.runs[0].cmd !== shell.runs[1].cmd);
    }

    function test_cancelWhileAllocatingCleansUpWhenMktempAnswers() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        var done = makeDone();
        var handle = transport.send("PUT", url, token, body, done.fn);
        handle.cancel();
        compare(shell.stopped.length, 0, "the allocation is left to answer, so its directory is found");
        shell.answer(0, 0, dir + "\n");
        compare(shell.writes.length, 0, "nothing is written for a cancelled request");
        compare(shell.runs.length, 2);
        compare(shell.runs[1].cmd, cleanup(dir));
        wait(0);
        compare(done.results.length, 0);
    }

    function test_cancelWhileRunningStopsAndCleansUp() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        var done = makeDone();
        var handle = transport.send("PUT", url, token, body, done.fn);
        shell.answer(0, 0, dir);
        var run = shell.runs[1].cmd;
        handle.cancel();
        compare(shell.stopped, [run]);
        compare(shell.runs.length, 3);
        compare(shell.runs[2].cmd, cleanup(dir));
        // Even an answer that arrived anyway is dropped, and clean-up is not repeated.
        shell.answer(1, 0, "{\"status\":200,\"body\":\"\"}");
        compare(shell.runs.length, 3);
        compare(done.results.length, 0);
        handle.cancel();
        compare(shell.stopped.length, 1);
    }

    function test_unexpectedMktempOutputIsNeverTouched() {
        var outputs = ["/home/someone", "", "/tmp/fokus-sync.Ab12Cd/../..", "/tmp/fokus-sync.Ab12Cd\n/etc"];
        for (var i = 0; i < outputs.length; i++) {
            var shell = makeShell();
            var transport = makeTransport(shell);
            var done = makeDone();
            transport.send("GET", url, token, "", done.fn);
            shell.answer(0, 0, outputs[i]);
            compare(shell.runs.length, 1, "no command for " + JSON.stringify(outputs[i]));
            compare(shell.writes.length, 0);
            compare(done.results, [{ "status": 0, "error": "unavailable" }]);
        }
    }

    function test_failedMktempIsUnavailable() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        var done = makeDone();
        transport.send("GET", url, token, "", done.fn);
        shell.answer(0, 1, "");
        compare(shell.runs.length, 1);
        compare(done.results, [{ "status": 0, "error": "unavailable" }]);
    }

    function test_failedWriteCleansUpAndRunsNothing() {
        var shell = makeShell();
        var transport = makeTransport(shell, false);
        var done = makeDone();
        transport.send("PUT", url, token, body, done.fn);
        shell.answer(0, 0, dir);
        compare(shell.runs.length, 2);
        compare(shell.runs[1].cmd, cleanup(dir));
        compare(done.results, [{ "status": 0, "error": "unavailable" }]);
    }

    function test_missingPythonIsUnavailable() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        var done = makeDone();
        transport.send("GET", url, token, "", done.fn);
        shell.answer(0, 0, dir);
        shell.answer(1, 127, "");
        compare(shell.runs[2].cmd, cleanup(dir));
        compare(done.results, [{ "status": 0, "error": "unavailable" }]);
    }

    function test_unframeableRequestFailsAsynchronously() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        var done = makeDone();
        transport.send("GET", url, token + "\nX-Evil: 1", "", done.fn);
        compare(done.results.length, 0, "never answered from inside send()");
        compare(shell.runs.length, 0);
        tryCompare(done.results, "length", 1);
        compare(done.results[0], { "status": 0, "error": "invalid" });
    }

    function test_noExecIsUnavailable() {
        var transport = createTemporaryObject(transportComponent, testCase, {});
        var done = makeDone();
        transport.send("GET", url, token, "", done.fn);
        compare(done.results.length, 0);
        tryCompare(done.results, "length", 1);
        compare(done.results[0], { "status": 0, "error": "unavailable" });
    }

    function test_destructionCancelsWhatIsInFlight() {
        var shell = makeShell();
        var transport = makeTransport(shell);
        var done = makeDone();
        transport.send("PUT", url, token, body, done.fn);
        shell.answer(0, 0, dir);
        var run = shell.runs[1].cmd;
        transport.destroy();
        tryVerify(function() { return shell.stopped.length === 1; });
        compare(shell.stopped, [run]);
        compare(shell.runs[2].cmd, cleanup(dir));
        compare(done.results.length, 0);
    }
}
