import { env, exports } from "cloudflare:workers";

// Shared request helpers. Requests go through exports.default.fetch, i.e. the real Worker
// entrypoint with the real (local) Durable Object binding from wrangler.jsonc.

export const ORIGIN = "https://fokus-sync.example.workers.dev";
export const URL_HISTORY = `${ORIGIN}/v1/history`;

export function token(): string {
    return env.FOKUS_SYNC_TOKEN;
}

export function authHeaders(value: string = token()): Record<string, string> {
    return { Authorization: `Bearer ${value}` };
}

export interface Entry {
    kind: string;
    day: string;
    at: number;
    planned: number;
    actual: number;
    task: string;
}

// A finished session as TimerLogic.makeEntry() writes it. Fixed past timestamps, so the
// server's future-skew check never depends on when the tests run.
export function entry(at: number, task = "writing", kind = "focus"): Entry {
    const day = new Date(at).toISOString().slice(0, 10);
    return { kind, day, at, planned: 1500, actual: 1500, task };
}

export const T0 = Date.UTC(2026, 10, 2, 9, 0, 0); // 2026-11-02 09:00 UTC

export function envelope(entries: unknown[]): Record<string, unknown> {
    return { format: "fokus-history", version: 1, entries };
}

export function send(init: RequestInit & { url?: string } = {}): Promise<Response> {
    const { url = URL_HISTORY, ...rest } = init;
    return exports.default.fetch(new Request(url, rest));
}

export function get(headers: Record<string, string> = authHeaders()): Promise<Response> {
    return send({ method: "GET", headers });
}

export function putRaw(body: BodyInit, headers: Record<string, string> = {}): Promise<Response> {
    return send({
        method: "PUT",
        headers: { ...authHeaders(), "Content-Type": "application/json", ...headers },
        body,
    });
}

export function put(revision: unknown, entries: unknown[]): Promise<Response> {
    return putRaw(JSON.stringify({ revision, history: envelope(entries) }));
}

export interface Snapshot {
    revision: number;
    history: { format: string; version: number; entries: Entry[] };
}

export async function snapshot(response: Response): Promise<Snapshot> {
    return (await response.json()) as Snapshot;
}
