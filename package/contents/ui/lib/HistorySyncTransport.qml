import "HistorySyncLogic.js" as SyncLogic
import QtQml

// How history sync reaches the network: a small Python helper shipped with the applet
// (contents/code/history_sync.py), handed the request through a private file. The transport
// HistorySync.qml expects:
//
//   send(method, url, token, body, done) -> { cancel() }
//
// done({ status, body }) or done({ status: 0, error }) is called at most once, never
// synchronously from send(), and never after cancel().
//
// Why not XMLHttpRequest: Qt's follows redirects itself, up to 14 of them, to any scheme and
// host, sending the Authorization header and the request body again each time, and QML has
// no switch for it (qqmlxmlhttprequest.cpp, QQmlXMLHttpRequest::finished(); seen happening
// against a 307 to another origin). A server - or anything able to answer for it - could
// send the token and the history anywhere, over plain http included. The helper uses
// http.client, which follows nothing: a 3xx comes back as an answer, and the sync stops.
//
// Why a file: every local user can read every process's arguments, so neither the token
// nor the history may be on a command line (and one argument is capped at 128 KiB, less
// than a month of history may be). Each request is:
//
//   1. allocate   umask 077 && mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/fokus-sync.XXXXXX"
//                 a fresh directory only this user can enter; its path, printed by mktemp,
//                 is the only thing used from then on (SyncLogic.isSpoolDir() checks it)
//   2. write      <dir>/request.ini, [General] request = hex of the UTF-8 of
//                 method \n url \n token \n body, through QtCore.Settings (HistorySyncSpool)
//   3. run        python3 -I <helper> <dir>; the helper checks the directory's owner and
//                 mode, deletes the request as soon as it has read it, makes the request
//                 and prints one JSON line
//   4. clean up   rm -f the two files this side knows of (request.ini and QSettings'
//                 request.ini.lock), then rmdir. Nothing is globbed, nothing else is
//                 removed, and a directory with anything else in it stays.
//
// Clean-up runs after every request, and after a cancel too: a request cancelled while its
// directory was still being made is cleaned up when mktemp answers; one cancelled while the
// helper runs has its listener dropped (its answer is never read) and its directory
// cleaned at once. A plasmashell that dies mid-request can leave one directory behind,
// in XDG_RUNTIME_DIR, which is emptied at logout.
//
// exec(cmd, callback(cmd, exitCode, exitStatus, stdout, stderr)) and stopExec(cmd) are the
// applet's ExecUtil, passed in, so this file has no Plasma import and runs under the tests
// with a fake. stderr is never read, and nothing is logged.
QtObject {
    id: transport

    property var exec: null
    property var stopExec: null
    // Writes hex as the request into dir/request.ini; returns whether it did. A seam for
    // the tests; null uses HistorySyncSpool.qml.
    property var writeSpool: null

    readonly property string helperPath: localPath(Qt.resolvedUrl("../../code/history_sync.py"))

    property int _serial: 0
    property var _jobs: []
    property var _spoolComponent: null

    Component.onDestruction: {
        var jobs = _jobs.slice();
        for (var i = 0; i < jobs.length; i++)
            jobs[i].cancel();
    }

    function localPath(url) {
        var text = "" + url;
        if (text.indexOf("file://") !== 0)
            return "";
        var path = decodeURIComponent(text.substring(7));
        return /[\r\n\u0000]/.test(path) ? "" : path;
    }

    function _deliver(job, result) {
        if (job.finished || job.cancelled)
            return;
        job.finished = true;
        _forget(job);
        job.done(result);
    }

    // Answers a request that failed before any command ran, still asynchronously.
    function _failLater(job, error) {
        Qt.callLater(function() {
            transport._deliver(job, { "status": 0, "error": error });
        });
    }

    function _forget(job) {
        var index = _jobs.indexOf(job);
        if (index !== -1) {
            var jobs = _jobs.slice();
            jobs.splice(index, 1);
            _jobs = jobs;
        }
    }

    function cleanupCommand(dir) {
        return "rm -f -- " + SyncLogic.shellQuote(dir + "/request.ini") + " "
            + SyncLogic.shellQuote(dir + "/request.ini.lock") + "; rmdir -- " + SyncLogic.shellQuote(dir);
    }

    function _cleanup(job) {
        if (job.cleaned || !SyncLogic.isSpoolDir(job.dir))
            return;
        job.cleaned = true;
        try {
            exec(cleanupCommand(job.dir));
        } catch (e) {
        }
    }

    function _write(dir, hex) {
        if (typeof writeSpool === "function")
            return writeSpool(dir, hex) === true;
        if (!_spoolComponent)
            _spoolComponent = Qt.createComponent(Qt.resolvedUrl("HistorySyncSpool.qml"));
        if (!_spoolComponent || _spoolComponent.status !== Component.Ready)
            return false;
        // The location is given at creation: Settings opens its file once, when complete.
        var spool = _spoolComponent.createObject(null, { "location": "file://" + dir + "/request.ini" });
        if (!spool)
            return false;
        try {
            spool.setValue("request", hex);
            spool.sync();
            return true;
        } catch (e) {
            return false;
        } finally {
            spool.destroy();
        }
    }

    function send(method, url, token, body, done) {
        var job = {
            "done": done,
            "dir": "",
            "allocCmd": "",
            "runCmd": "",
            "finished": false,
            "cancelled": false,
            "cleaned": false
        };
        job.cancel = function() {
            transport._cancel(job);
        };
        _jobs = _jobs.concat([job]);

        var hex = SyncLogic.encodeRequest(method, url, token, body);
        if (hex === "") {
            _failLater(job, "invalid");
            return job;
        }
        if (typeof exec !== "function" || helperPath === "") {
            _failLater(job, "unavailable");
            return job;
        }
        _serial++;
        // Unique, so neither ExecUtil's per-command callbacks nor the shared executable
        // engine ever confuse two requests, from this copy or another.
        job.allocCmd = ": fokus-sync-" + Date.now().toString(36) + "-" + _serial
            + "; umask 077 && mktemp -d \"${XDG_RUNTIME_DIR:-/tmp}/fokus-sync.XXXXXX\"";
        try {
            exec(job.allocCmd, function(cmd, exitCode, exitStatus, stdout) {
                job.allocCmd = "";
                var dir = ("" + (stdout || "")).trim();
                if (exitCode === 0 && SyncLogic.isSpoolDir(dir))
                    job.dir = dir;
                if (job.cancelled) {
                    transport._cleanup(job);
                    return;
                }
                if (job.dir === "") {
                    transport._deliver(job, { "status": 0, "error": "unavailable" });
                    return;
                }
                transport._run(job, hex);
            });
        } catch (e) {
            job.allocCmd = "";
            _failLater(job, "unavailable");
        }
        return job;
    }

    function _run(job, hex) {
        if (!_write(job.dir, hex)) {
            _cleanup(job);
            _deliver(job, { "status": 0, "error": "unavailable" });
            return;
        }
        job.runCmd = "python3 -I " + SyncLogic.shellQuote(helperPath) + " " + SyncLogic.shellQuote(job.dir);
        try {
            exec(job.runCmd, function(cmd, exitCode, exitStatus, stdout) {
                job.runCmd = "";
                transport._cleanup(job);
                transport._deliver(job, SyncLogic.parseReply(exitCode, "" + (stdout || "")));
            });
        } catch (e) {
            job.runCmd = "";
            _cleanup(job);
            _deliver(job, { "status": 0, "error": "unavailable" });
        }
    }

    function _cancel(job) {
        if (job.finished || job.cancelled)
            return;
        job.cancelled = true;
        _forget(job);
        // Still allocating: the callback above stays, so the directory mktemp makes is
        // cleaned up when it answers.
        if (job.runCmd !== "") {
            try {
                if (typeof stopExec === "function")
                    stopExec(job.runCmd);
            } catch (e) {
            }
            job.runCmd = "";
        }
        if (job.dir !== "")
            _cleanup(job);
    }
}
