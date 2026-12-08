import { evictDurableObject, listDurableObjectIds, reset, runInDurableObject } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { beforeEach, describe, expect, it } from "vitest";
import type { HistoryStore } from "../src/store";
import { type Entry, type Snapshot, entry, get, put, snapshot, T0 } from "./helpers";

// The sync contract: revisions, compare-and-swap, concurrency, persistence, and two
// clients handing a history back and forth the way the plasmoid will.

beforeEach(async () => {
    await reset();
});

describe("GET", () => {
    it("starts at revision 0 with an empty history, exactly this shape", async () => {
        const response = await get();
        expect(response.status).toBe(200);
        expect(response.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
        expect(response.headers.get("Cache-Control")).toBe("no-store");
        expect(await response.json()).toEqual({
            revision: 0,
            history: { format: "fokus-history", version: 1, entries: [] },
        });
    });
});

describe("PUT compare-and-swap", () => {
    it("replaces on the current revision and returns the new snapshot", async () => {
        const entries = [entry(T0), entry(T0 + 60_000, "reading", "flow")];
        const response = await put(0, entries);
        expect(response.status).toBe(200);
        const body = await snapshot(response);
        expect(body).toEqual({ revision: 1, history: { format: "fokus-history", version: 1, entries } });
        expect(await snapshot(await get())).toEqual(body);
    });

    it("replaces, not appends: the upload is the whole history", async () => {
        await put(0, [entry(T0), entry(T0 + 1)]);
        const response = await put(1, [entry(T0 + 2)]);
        expect((await snapshot(response)).history.entries).toEqual([entry(T0 + 2)]);
        // An empty upload is a valid whole history too.
        expect(await snapshot(await put(2, []))).toMatchObject({ revision: 3, history: { entries: [] } });
    });

    it("refuses a stale revision with 409 and leaves the stored history alone", async () => {
        await put(0, [entry(T0)]);
        for (const stale of [0, 2, 99]) {
            const response = await put(stale, [entry(T0 + 5, "overwrite")]);
            expect(response.status).toBe(409);
            expect(await response.json()).toEqual({ error: "stale-revision", revision: 1 });
        }
        const current = await snapshot(await get());
        expect(current.revision).toBe(1);
        expect(current.history.entries).toEqual([entry(T0)]);
    });

    it("lets exactly one of many concurrent uploads from the same revision win", async () => {
        await put(0, [entry(T0)]);
        const uploads = Array.from({ length: 12 }, (_, i) => put(1, [entry(T0), entry(T0 + 1000 + i, `client-${i}`)]));
        const responses = await Promise.all(uploads);
        const statuses = responses.map((r) => r.status).sort();
        expect(statuses.filter((s) => s === 200)).toHaveLength(1);
        expect(statuses.filter((s) => s === 409)).toHaveLength(11);

        const winner = responses.find((r) => r.status === 200)!;
        const won = await snapshot(winner);
        expect(won.revision).toBe(2);
        expect(await snapshot(await get())).toEqual(won);
        for (const loser of responses.filter((r) => r.status === 409)) {
            expect(await loser.json()).toEqual({ error: "stale-revision", revision: 2 });
        }
    });

    it("advances by exactly one per accepted upload under interleaved sequential clients", async () => {
        let revision = 0;
        for (let i = 0; i < 20; i++) {
            const response = await put(revision, [entry(T0 + i)]);
            expect(response.status).toBe(200);
            revision = (await snapshot(response)).revision;
            expect(revision).toBe(i + 1);
        }
    });
});

describe("storage", () => {
    it("is one named object with one row, and survives the object being evicted", async () => {
        const entries = [entry(T0, "persisted")];
        await put(0, entries);

        const ids = await listDurableObjectIds(env.HISTORY_STORE);
        expect(ids).toHaveLength(1);

        const stub = env.HISTORY_STORE.getByName("history");
        await runInDurableObject(stub, (_instance: HistoryStore, state) => {
            const rows = state.storage.sql.exec("SELECT id, revision FROM history").toArray();
            expect(rows).toEqual([{ id: 1, revision: 1 }]);
        });

        await evictDurableObject(stub);
        expect(await snapshot(await get())).toEqual({
            revision: 1,
            history: { format: "fokus-history", version: 1, entries },
        });
    });
});

// --- two clients, synthetic -------------------------------------------------------------
//
// A minimal stand-in for the plasmoid's sync loop: GET, merge the local history into what
// came back, PUT with the revision that came back, and on 409 start over. The merge here is
// a plain multiset union (the larger count of each identical entry wins), which is what
// TimerLogic.mergeHistory() does for entries that do not conflict; it is not under test.

function key(e: Entry): string {
    return JSON.stringify([e.kind, e.day, e.at, e.planned, e.actual, e.task]);
}

function merge(a: Entry[], b: Entry[]): Entry[] {
    const counts = new Map<string, { entry: Entry; a: number; b: number }>();
    for (const e of a) {
        const slot = counts.get(key(e)) ?? { entry: e, a: 0, b: 0 };
        slot.a++;
        counts.set(key(e), slot);
    }
    for (const e of b) {
        const slot = counts.get(key(e)) ?? { entry: e, a: 0, b: 0 };
        slot.b++;
        counts.set(key(e), slot);
    }
    const out: Entry[] = [];
    for (const { entry: e, a: ca, b: cb } of counts.values()) {
        for (let i = 0; i < Math.max(ca, cb); i++) out.push(e);
    }
    return out.sort((x, y) => x.at - y.at);
}

class Client {
    local: Entry[] = [];
    seen = 0;
    conflicts = 0;

    record(e: Entry): void {
        this.local.push(e);
    }

    async pull(): Promise<Snapshot> {
        const remote = await snapshot(await get());
        this.local = merge(this.local, remote.history.entries);
        this.seen = remote.revision;
        return remote;
    }

    // Upload from what was last pulled; on a stale revision, pull and retry.
    async sync(): Promise<void> {
        for (let attempt = 0; attempt < 5; attempt++) {
            const response = await put(this.seen, this.local);
            if (response.status === 200) {
                const stored = await snapshot(response);
                this.seen = stored.revision;
                this.local = stored.history.entries;
                return;
            }
            expect(response.status).toBe(409);
            await response.body?.cancel();
            this.conflicts++;
            await this.pull();
        }
        throw new Error("sync did not converge");
    }
}

describe("two clients", () => {
    it("hand sessions back and forth and converge on the union", async () => {
        const laptop = new Client();
        const desktop = new Client();

        // Laptop records two sessions and syncs first.
        laptop.record(entry(T0, "writing"));
        laptop.record(entry(T0 + 30 * 60_000, "", "shortBreak"));
        await laptop.pull();
        await laptop.sync();
        expect(laptop.seen).toBe(1);

        // Desktop has its own session from earlier, pulls, merges, syncs.
        desktop.record(entry(T0 - 3 * 60 * 60_000, "email"));
        await desktop.pull();
        await desktop.sync();
        expect(desktop.seen).toBe(2);
        expect(desktop.local).toHaveLength(3);

        // Laptop records another session without pulling: its upload is stale, it re-pulls,
        // merges and succeeds, and nothing either machine recorded is lost.
        laptop.record(entry(T0 + 60 * 60_000, "writing"));
        await laptop.sync();
        expect(laptop.conflicts).toBe(1);
        expect(laptop.seen).toBe(3);

        await desktop.pull();
        const final = await snapshot(await get());
        expect(final.revision).toBe(3);
        expect(final.history.entries.map((e) => e.task)).toEqual(["email", "writing", "", "writing"]);
        expect(desktop.local).toEqual(final.history.entries);
        expect(laptop.local).toEqual(final.history.entries);
    });

    it("converge when both sync at the same moment", async () => {
        const a = new Client();
        const b = new Client();
        await Promise.all([a.pull(), b.pull()]);
        a.record(entry(T0 + 1, "from-a"));
        b.record(entry(T0 + 2, "from-b"));
        await Promise.all([a.sync(), b.sync()]);
        expect(a.conflicts + b.conflicts).toBe(1);

        const final = await snapshot(await get());
        expect(final.revision).toBe(2);
        expect(final.history.entries.map((e) => e.task)).toEqual(["from-a", "from-b"]);
    });
});
