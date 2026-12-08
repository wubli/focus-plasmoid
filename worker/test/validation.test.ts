import { reset } from "cloudflare:test";
import { beforeEach, describe, expect, it } from "vitest";
import { MAX_BODY_BYTES, MAX_ENTRIES } from "../src/history";
import { entry, envelope, get, put, putRaw, snapshot, T0 } from "./helpers";

// What a PUT may carry. Every refusal must leave the stored history exactly as it was, so
// each test ends by checking the revision is still 0.

beforeEach(async () => {
    await reset();
});

async function expectRefused(response: Response, status: number, code: string): Promise<void> {
    expect(response.status).toBe(status);
    expect(await response.json()).toEqual({ error: code });
    const current = await snapshot(await get());
    expect(current.revision).toBe(0);
    expect(current.history.entries).toEqual([]);
}

describe("request envelope", () => {
    it("requires a JSON content type", async () => {
        const body = JSON.stringify({ revision: 0, history: envelope([]) });
        await expectRefused(await putRaw(body, { "Content-Type": "text/plain" }), 415, "unsupported-media-type");
        // Parameters are fine.
        expect((await putRaw(body, { "Content-Type": "application/json; charset=utf-8" })).status).toBe(200);
    });

    it("refuses text that is not JSON, and bytes that are not UTF-8", async () => {
        await expectRefused(await putRaw("{"), 400, "malformed");
        await expectRefused(await putRaw(""), 400, "malformed");
        await expectRefused(await putRaw(new Uint8Array([0x7b, 0xff, 0xfe, 0x7d])), 400, "malformed");
    });

    it("refuses a body that is not exactly {revision, history}", async () => {
        const history = envelope([]);
        for (const body of [[], null, 5, { revision: 0 }, { history }, { revision: 0, history, extra: 1 }]) {
            await expectRefused(await putRaw(JSON.stringify(body)), 400, "malformed");
        }
    });

    it("refuses a revision that is not a non-negative safe integer", async () => {
        for (const revision of [-1, 0.5, "0", null, true, 2 ** 53, 1e300]) {
            await expectRefused(await put(revision, []), 400, "malformed");
        }
    });

    it("refuses a history that is not the fokus-history envelope", async () => {
        const bad = [
            null,
            [],
            { version: 1, entries: [] },
            { format: "other", version: 1, entries: [] },
            { format: "fokus-history", version: 1 },
            { format: "fokus-history", version: 1, entries: {} },
            { format: "fokus-history", version: 1, entries: [], exportedAt: 1 },
        ];
        for (const history of bad) {
            await expectRefused(await putRaw(JSON.stringify({ revision: 0, history })), 400, "malformed");
        }
    });

    it("says so when the version is not 1", async () => {
        for (const version of [2, 0, "1", undefined]) {
            const history = { format: "fokus-history", version, entries: [] };
            await expectRefused(await putRaw(JSON.stringify({ revision: 0, history })), 422, "unsupported-version");
        }
    });
});

describe("entries (mirroring HistoryTransfer.js isValidEntry)", () => {
    const good = entry(T0);

    it("accepts every kind makeEntry() writes, zero lengths and an empty task", async () => {
        const entries = ["focus", "flow", "shortBreak", "longBreak", "flowBreak"].map((kind, i) => entry(T0 + i, "", kind));
        entries.push({ ...good, at: T0 + 10, planned: 0, actual: 0 });
        const response = await put(0, entries);
        expect(response.status).toBe(200);
        expect((await snapshot(response)).history.entries).toEqual(entries);
    });

    it("refuses anything that is not exactly an entry", async () => {
        const { task: _task, ...missing } = good;
        const bad: unknown[] = [
            null,
            [],
            "focus",
            missing,
            { ...good, extra: 1 },
            { ...good, kind: "nap" },
            { ...good, kind: 1 },
            { ...good, day: "2026-02-30" },
            { ...good, day: "2026-2-03" },
            { ...good, day: "2026-11-02T00:00" },
            { ...good, day: 20261102 },
            { ...good, at: 0 },
            { ...good, at: -5 },
            { ...good, at: 1.5 },
            { ...good, at: "1785232800000" },
            { ...good, planned: -1 },
            { ...good, planned: 1.25 },
            { ...good, actual: null },
            { ...good, task: 5 },
            { ...good, task: null },
        ];
        for (const item of bad) {
            await expectRefused(await put(0, [good, item]), 422, "invalid-entry");
        }
    });

    it("refuses an entry finishing more than a day ahead of the server clock", async () => {
        const ahead = Date.now() + 25 * 60 * 60 * 1000;
        await expectRefused(await put(0, [entry(ahead)]), 422, "invalid-entry");
        expect((await put(0, [entry(Date.now() + 60 * 60 * 1000)])).status).toBe(200);
    });

    it("keeps repeated entries and upload order, and stores entries canonically", async () => {
        const reordered = { task: "b", actual: 60, planned: 60, at: T0, day: "2026-11-02", kind: "flow" };
        const response = await put(0, [good, good, reordered]);
        expect(response.status).toBe(200);
        const text = await response.text();
        expect(text).toContain(
            '"entries":[{"kind":"focus","day":"2026-11-02","at":' + T0 +
                ',"planned":1500,"actual":1500,"task":"writing"},' +
                '{"kind":"focus","day":"2026-11-02","at":' + T0 +
                ',"planned":1500,"actual":1500,"task":"writing"},' +
                '{"kind":"flow","day":"2026-11-02","at":' + T0 + ',"planned":60,"actual":60,"task":"b"}]',
        );
    });

    it("round-trips non-ASCII task titles", async () => {
        const entries = [entry(T0, "pisanie — zażółć gęślą jaźń 🍅")];
        expect((await put(0, entries)).status).toBe(200);
        expect((await snapshot(await get())).history.entries).toEqual(entries);
    });
});

describe("size bounds", () => {
    it(`refuses more than ${MAX_ENTRIES} entries`, async () => {
        const entries = Array.from({ length: MAX_ENTRIES + 1 }, (_, i) => entry(T0 + i));
        await expectRefused(await put(0, entries), 413, "too-large");
    });

    it(`accepts exactly ${MAX_ENTRIES} entries`, async () => {
        const entries = Array.from({ length: MAX_ENTRIES }, (_, i) => entry(T0 + i));
        const response = await put(0, entries);
        expect(response.status).toBe(200);
        expect((await snapshot(response)).history.entries.length).toBe(MAX_ENTRIES);
    });

    it("refuses a declared body over the limit", async () => {
        const body = JSON.stringify({ revision: 0, history: envelope([]) }).padEnd(MAX_BODY_BYTES + 1, " ");
        await expectRefused(await putRaw(body), 413, "too-large");
    });

    it("refuses a streamed body (no Content-Length) once it passes the limit", async () => {
        const chunk = new TextEncoder().encode(" ".repeat(64 * 1024));
        let sent = 0;
        const stream = new ReadableStream<Uint8Array>({
            pull(controller) {
                if (sent > 3 * MAX_BODY_BYTES) {
                    controller.close();
                    return;
                }
                sent += chunk.byteLength;
                controller.enqueue(chunk);
            },
        });
        await expectRefused(await putRaw(stream), 413, "too-large");
    });

    it("accepts a valid body just under the limit", async () => {
        // 40 entries with ~50 KiB task titles: about 2 MB, under 2 MiB.
        const title = "t".repeat(50 * 1024);
        const entries = Array.from({ length: 40 }, (_, i) => entry(T0 + i, title));
        const body = JSON.stringify({ revision: 0, history: envelope(entries) });
        expect(body.length).toBeGreaterThan(MAX_BODY_BYTES - 64 * 1024);
        expect(body.length).toBeLessThanOrEqual(MAX_BODY_BYTES);
        const response = await putRaw(body);
        expect(response.status).toBe(200);
        expect((await snapshot(await get())).history.entries).toEqual(entries);
    });

    it("refuses one entry whose JSON is over 64 KiB", async () => {
        await expectRefused(await put(0, [entry(T0, "x".repeat(64 * 1024))]), 413, "too-large");
    });
});
