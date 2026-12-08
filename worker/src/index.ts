import { MAX_BODY_BYTES, type Rejection, parsePutBody, snapshotJson } from "./history";

export { HistoryStore } from "./store";

// Fokus history sync: a private, single-user HTTPS endpoint.
//
//     GET /v1/history   -> 200 {"revision": n, "history": {"format":"fokus-history","version":1,"entries":[...]}}
//     PUT /v1/history   <- {"revision": <the revision last seen>, "history": {...same shape...}}
//                       -> 200 the new snapshot (revision n + 1), or 409 if it was not n
//
// Every request needs "Authorization: Bearer <FOKUS_SYNC_TOKEN>". Refusals are JSON
// {"error": "<code>"}; codes and statuses are listed in README.md. The order of checks is
// fixed and each fails closed: plain http is refused before the token is even looked at,
// a missing or short configured token refuses everything, and only an authenticated
// request learns whether a path or method exists.
//
// Nothing about a request is logged: no header, no body, no entry. The only log line is
// for an unexpected exception, and it carries the error's class name, not its message
// (a JSON or SQL error message can quote the data it choked on).

const HISTORY_PATH = "/v1/history";

// The one Durable Object name. Single user, single history.
const STORE_NAME = "history";

// A configured token shorter than this is treated as not configured. README.md says how
// to generate one (32 random bytes, base64: 44 characters).
const MIN_TOKEN_LENGTH = 32;

const BASE_HEADERS: Record<string, string> = {
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
};

function json(status: number, body: string, extra: Record<string, string> = {}): Response {
    return new Response(body, {
        status,
        headers: { ...BASE_HEADERS, "Content-Type": "application/json; charset=utf-8", ...extra },
    });
}

function error(status: number, code: string, extra: Record<string, string> = {}): Response {
    return json(status, JSON.stringify({ error: code }), extra);
}

const REJECTION_STATUS: Record<Rejection, number> = {
    "malformed": 400,
    "too-large": 413,
    "unsupported-version": 422,
    "invalid-entry": 422,
};

// Constant-time comparison: hash both to a fixed size first so neither the length nor
// the first differing byte shows in the timing (workers-best-practices, Security).
async function tokensMatch(provided: string, expected: string): Promise<boolean> {
    const encoder = new TextEncoder();
    const [a, b] = await Promise.all([
        crypto.subtle.digest("SHA-256", encoder.encode(provided)),
        crypto.subtle.digest("SHA-256", encoder.encode(expected)),
    ]);
    return crypto.subtle.timingSafeEqual(a, b);
}

async function isAuthorized(request: Request, expected: string): Promise<boolean> {
    const header = request.headers.get("Authorization");
    if (header === null) return false;
    const match = /^Bearer ([\x21-\x7e]{1,1024})$/i.exec(header);
    if (!match) return false;
    return tokensMatch(match[1], expected);
}

function isJsonContentType(value: string | null): boolean {
    if (value === null) return false;
    return value.split(";")[0].trim().toLowerCase() === "application/json";
}

// The body as text, or null if it is over MAX_BODY_BYTES. Read as a stream with a running
// count, so an oversized or endless body is cut off at the limit rather than buffered whole
// (workers-best-practices: no unbounded buffering). A declared Content-Length over the
// limit is refused without reading at all. Throws on bytes that are not UTF-8.
async function readBoundedText(request: Request): Promise<string | null> {
    const declared = request.headers.get("Content-Length");
    if (declared !== null && (!/^[0-9]+$/.test(declared) || Number(declared) > MAX_BODY_BYTES)) return null;
    if (request.body === null) return "";

    const reader = request.body.getReader();
    const chunks: Uint8Array[] = [];
    let total = 0;
    for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        total += value.byteLength;
        if (total > MAX_BODY_BYTES) {
            await reader.cancel();
            return null;
        }
        chunks.push(value);
    }
    const bytes = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) {
        bytes.set(chunk, offset);
        offset += chunk.byteLength;
    }
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes);
}

async function handleGet(env: Env): Promise<Response> {
    const stub = env.HISTORY_STORE.getByName(STORE_NAME);
    const { revision, entriesJson } = await stub.read();
    return json(200, snapshotJson(revision, entriesJson));
}

async function handlePut(request: Request, env: Env): Promise<Response> {
    if (!isJsonContentType(request.headers.get("Content-Type"))) return error(415, "unsupported-media-type");

    let text: string | null;
    try {
        text = await readBoundedText(request);
    } catch {
        return error(400, "malformed");
    }
    if (text === null) return error(413, "too-large");

    const parsed = parsePutBody(text, Date.now());
    if (!parsed.ok) return error(REJECTION_STATUS[parsed.reason], parsed.reason);

    const stub = env.HISTORY_STORE.getByName(STORE_NAME);
    const result = await stub.replace(parsed.revision, parsed.entriesJson);
    if (!result.ok) return json(409, JSON.stringify({ error: "stale-revision", revision: result.revision }));
    return json(200, snapshotJson(result.revision, result.entriesJson));
}

async function route(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (url.protocol !== "https:") return error(400, "https-required");

    const expected = env.FOKUS_SYNC_TOKEN;
    if (typeof expected !== "string" || expected.length < MIN_TOKEN_LENGTH) {
        console.error(JSON.stringify({ event: "token-not-configured" }));
        return error(500, "not-configured");
    }
    if (!(await isAuthorized(request, expected)))
        return error(401, "unauthorized", { "WWW-Authenticate": 'Bearer realm="fokus-sync"' });

    if (url.pathname !== HISTORY_PATH || url.search !== "") return error(404, "not-found");
    if (request.method === "GET") return handleGet(env);
    if (request.method === "PUT") return handlePut(request, env);
    return error(405, "method-not-allowed", { Allow: "GET, PUT" });
}

export default {
    async fetch(request, env): Promise<Response> {
        try {
            return await route(request, env);
        } catch (err) {
            const name = err instanceof Error ? err.name : typeof err;
            console.error(JSON.stringify({ event: "unhandled-error", errorName: name }));
            return error(500, "internal");
        }
    },
} satisfies ExportedHandler<Env>;
