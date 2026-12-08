// What a stored history is, and the check every upload has to pass before it is stored.
//
// The shape is the transfer file of the plasmoid's lib/HistoryTransfer.js, unchanged:
//
//     {"format":"fokus-history","version":1,"entries":[ ...entries... ]}
//
// with each entry exactly the six fields TimerLogic.makeEntry() writes:
//
//     {"kind":"focus","day":"2026-07-28","at":1785232800000,"planned":1500,"actual":1500,"task":"writing"}
//
// The rules below mirror HistoryTransfer.js's isValidEntry()/prepareImport() on purpose:
// the server must accept exactly what a Fokus client can produce and nothing else, so that
// whatever it hands back to another client would also pass that client's own import
// checks. If one side changes, change the other. The server does NOT merge, prune or
// dedupe: the client merges (TimerLogic.mergeHistory) and uploads the result, and the
// server only stores it if nothing else was stored in between (see store.ts).
//
// One deliberate addition: an entry whose own JSON is longer than MAX_ENTRY_CHARS is
// refused as too large. HistoryTransfer.js has no per-entry bound because its whole-file
// bound covers it; here it keeps one absurd task title from being most of the stored row.

export const FORMAT = "fokus-history";
export const VERSION = 1;

// Same numbers as HistoryTransfer.js: MAX_ENTRIES and MAX_FUTURE_SKEW_MS.
export const MAX_ENTRIES = 10000;
export const MAX_FUTURE_SKEW_MS = 24 * 60 * 60 * 1000;

// Upper bound on the whole PUT body, in bytes, enforced while it streams in. 2 MiB is
// HistoryTransfer.js's MAX_FILE_LENGTH; a real 30-day history is tens of kilobytes. The
// stored row (one string, well under the 8 MB Durable Object SQLite row limit) is never
// larger than this.
export const MAX_BODY_BYTES = 2 * 1024 * 1024;

export const MAX_ENTRY_CHARS = 64 * 1024;

const ENTRY_FIELDS = ["kind", "day", "at", "planned", "actual", "task"] as const;
const KINDS = ["focus", "flow", "shortBreak", "longBreak", "flowBreak"];
const ENVELOPE_FIELDS = ["format", "version", "entries"];
const REQUEST_FIELDS = ["revision", "history"];

export interface HistoryEntry {
    kind: string;
    day: string;
    at: number;
    planned: number;
    actual: number;
    task: string;
}

// Why an upload was refused. The Worker maps each to an HTTP status (index.ts).
export type Rejection = "malformed" | "unsupported-version" | "invalid-entry" | "too-large";

export type ParsedPut =
    | { ok: true; revision: number; entriesJson: string }
    | { ok: false; reason: Rejection };

function isPlainObject(value: unknown): value is Record<string, unknown> {
    return value !== null && typeof value === "object" && !Array.isArray(value);
}

// Own keys are exactly the expected ones: none missing, none extra.
function hasExactFields(obj: Record<string, unknown>, fields: readonly string[]): boolean {
    const keys = Object.keys(obj);
    if (keys.length !== fields.length) return false;
    return fields.every((field) => Object.prototype.hasOwnProperty.call(obj, field));
}

// HistoryTransfer.js isWholeNumber(): a finite, non-negative integer-valued number.
function isWholeNumber(value: unknown): value is number {
    return typeof value === "number" && Number.isFinite(value) && Math.floor(value) === value && value >= 0;
}

// A real calendar day, zero-padded YYYY-MM-DD; "2026-02-30" is not one. HistoryTransfer.js
// round-trips through the local-time Date; UTC gives the same answer for a pure date and
// does not depend on the server's zone.
export function isDayKey(value: unknown): boolean {
    if (typeof value !== "string") return false;
    const match = /^([0-9]{4})-([0-9]{2})-([0-9]{2})$/.exec(value);
    if (!match) return false;
    const year = Number(match[1]);
    const month = Number(match[2]);
    const day = Number(match[3]);
    const date = new Date(0);
    date.setUTCFullYear(year, month - 1, day);
    return date.getUTCFullYear() === year && date.getUTCMonth() === month - 1 && date.getUTCDate() === day;
}

export function isValidEntry(value: unknown): value is HistoryEntry {
    if (!isPlainObject(value) || !hasExactFields(value, ENTRY_FIELDS)) return false;
    return (
        typeof value.kind === "string" &&
        KINDS.includes(value.kind) &&
        isDayKey(value.day) &&
        isWholeNumber(value.at) &&
        value.at > 0 &&
        isWholeNumber(value.planned) &&
        isWholeNumber(value.actual) &&
        typeof value.task === "string"
    );
}

// The PUT body, already decoded to text and bounded in size: {"revision": n, "history": {...}}.
// On success returns the revision the client last saw and the entries as the canonical JSON
// array text to store: each entry rebuilt with its six fields in makeEntry()'s order, in the
// order uploaded, repeats kept (repeats are separate records; see TimerLogic.mergeHistory).
export function parsePutBody(text: string, nowMs: number): ParsedPut {
    let body: unknown;
    try {
        body = JSON.parse(text);
    } catch {
        return { ok: false, reason: "malformed" };
    }
    if (!isPlainObject(body) || !hasExactFields(body, REQUEST_FIELDS)) return { ok: false, reason: "malformed" };

    const revision = body.revision;
    if (typeof revision !== "number" || !Number.isSafeInteger(revision) || revision < 0)
        return { ok: false, reason: "malformed" };

    const envelope = body.history;
    if (!isPlainObject(envelope) || envelope.format !== FORMAT) return { ok: false, reason: "malformed" };
    // Checked before the rest of the shape, as in HistoryTransfer.js, so a newer client's
    // upload says so rather than looking broken.
    if (envelope.version !== VERSION) return { ok: false, reason: "unsupported-version" };
    if (!hasExactFields(envelope, ENVELOPE_FIELDS) || !Array.isArray(envelope.entries))
        return { ok: false, reason: "malformed" };

    const entries: unknown[] = envelope.entries;
    if (entries.length > MAX_ENTRIES) return { ok: false, reason: "too-large" };

    const latest = nowMs + MAX_FUTURE_SKEW_MS;
    const parts: string[] = [];
    for (const entry of entries) {
        if (!isValidEntry(entry) || entry.at > latest) return { ok: false, reason: "invalid-entry" };
        const canonical = JSON.stringify({
            kind: entry.kind,
            day: entry.day,
            at: entry.at,
            planned: entry.planned,
            actual: entry.actual,
            task: entry.task,
        });
        if (canonical.length > MAX_ENTRY_CHARS) return { ok: false, reason: "too-large" };
        parts.push(canonical);
    }
    return { ok: true, revision, entriesJson: "[" + parts.join(",") + "]" };
}

// The GET/PUT response body, built as text around the stored entries array so a stored
// history is never re-parsed just to be sent back.
export function snapshotJson(revision: number, entriesJson: string): string {
    return `{"revision":${revision},"history":{"format":"${FORMAT}","version":${VERSION},"entries":${entriesJson}}}`;
}
