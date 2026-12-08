import { env } from "cloudflare:workers";
import { afterEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";
import { ORIGIN, URL_HISTORY, authHeaders, entry, get, put, putRaw, send, T0, token } from "./helpers";

// Access control and the "say nothing" rule: who gets in, in what order the checks run,
// and that neither the token nor any history data reaches a log line.

afterEach(() => {
    vi.restoreAllMocks();
});

async function expectError(response: Response, status: number, code: string): Promise<void> {
    expect(response.status).toBe(status);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
    expect(await response.json()).toEqual({ error: code });
}

describe("authentication", () => {
    it("refuses a request without Authorization", async () => {
        const response = await get({});
        expect(response.headers.get("WWW-Authenticate")).toBe('Bearer realm="fokus-sync"');
        await expectError(response, 401, "unauthorized");
    });

    it("refuses a wrong token, including one that only differs at the end or in length", async () => {
        const right = token();
        for (const wrong of ["nope", right.slice(0, -1), right + "x", right.slice(0, -1) + "_", right.toUpperCase()]) {
            await expectError(await get(authHeaders(wrong)), 401, "unauthorized");
        }
    });

    it("refuses other schemes and malformed Bearer headers", async () => {
        for (const header of [`Basic ${token()}`, token(), `Bearer  ${token()}`, `Bearer ${token()} extra`, "Bearer "]) {
            await expectError(await get({ Authorization: header }), 401, "unauthorized");
        }
    });

    it("accepts the right token, scheme name in any case", async () => {
        expect((await get()).status).toBe(200);
        expect((await get({ Authorization: `bearer ${token()}` })).status).toBe(200);
    });

    it("checks the token before revealing paths or methods", async () => {
        await expectError(await send({ url: `${ORIGIN}/elsewhere` }), 401, "unauthorized");
        await expectError(await send({ method: "DELETE" }), 401, "unauthorized");
        await expectError(await send({ url: `${ORIGIN}/elsewhere`, headers: authHeaders() }), 404, "not-found");
        await expectError(await send({ url: `${URL_HISTORY}?x=1`, headers: authHeaders() }), 404, "not-found");
        const post = await send({ method: "POST", headers: authHeaders() });
        expect(post.headers.get("Allow")).toBe("GET, PUT");
        await expectError(post, 405, "method-not-allowed");
    });

    it("refuses an unauthenticated PUT without storing anything", async () => {
        const response = await putRaw(JSON.stringify({ revision: 0, history: { format: "fokus-history", version: 1, entries: [] } }), {
            Authorization: "Bearer wrong-token",
        });
        await expectError(response, 401, "unauthorized");
        const current = await (await get()).json();
        expect(current).toMatchObject({ revision: 0 });
    });
});

describe("transport", () => {
    it("refuses plain http even with the right token", async () => {
        await expectError(await send({ url: "http://fokus-sync.example.workers.dev/v1/history", headers: authHeaders() }), 400, "https-required");
    });
});

describe("fails closed when the secret is not configured", () => {
    function callWith(configured: unknown, authorization: string): Promise<Response> {
        return worker.fetch(
            new Request(URL_HISTORY, { headers: { Authorization: authorization } }),
            { ...env, FOKUS_SYNC_TOKEN: configured } as Env,
        );
    }

    it("refuses everything when the token is missing, empty or short", async () => {
        vi.spyOn(console, "error").mockImplementation(() => {});
        await expectError(await callWith(undefined, "Bearer "), 500, "not-configured");
        await expectError(await callWith("", "Bearer "), 500, "not-configured");
        await expectError(await callWith("short-token", "Bearer short-token"), 500, "not-configured");
        const almost = "a".repeat(31);
        await expectError(await callWith(almost, `Bearer ${almost}`), 500, "not-configured");
    });
});

describe("logging", () => {
    it("never logs the token, a header or history data", async () => {
        const lines: string[] = [];
        for (const level of ["log", "info", "warn", "error", "debug"] as const) {
            vi.spyOn(console, level).mockImplementation((...args: unknown[]) => {
                lines.push(args.map((a) => (typeof a === "string" ? a : JSON.stringify(a))).join(" "));
            });
        }
        const secretTask = "TASK-THAT-MUST-NOT-BE-LOGGED";
        await get(authHeaders("wrong-" + token()));
        await get();
        await put(0, [entry(T0, secretTask)]);
        await put(0, [entry(T0, secretTask)]); // stale
        await put(1, [{ ...entry(T0, secretTask), extra: true }]); // invalid
        await putRaw(`{"revision":1,"history":${secretTask}`); // not JSON

        await worker.fetch(new Request(URL_HISTORY, { headers: authHeaders() }), { ...env, FOKUS_SYNC_TOKEN: "" } as Env);

        const all = lines.join("\n");
        expect(all).not.toContain(token());
        expect(all).not.toContain(secretTask);
        expect(all).not.toContain("Bearer");
        // The one line expected is the fixed not-configured event.
        expect(lines).toEqual([JSON.stringify({ event: "token-not-configured" })]);
    });
});
