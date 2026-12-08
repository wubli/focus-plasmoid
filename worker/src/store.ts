import { DurableObject } from "cloudflare:workers";

// The one stored history, in one SQLite-backed Durable Object.
//
// There is a single user and a single history, so there is exactly one instance (the
// Worker always addresses it by the same name, see index.ts) holding exactly one row:
//
//     history(id = 1, revision, entries)
//
// revision counts accepted uploads, 0 before the first. entries is the JSON array text
// of the entries, already validated and canonicalised by history.ts; it is at most
// MAX_BODY_BYTES, far under the 8 MB SQLite row limit, so one row is enough.
//
// Writes are compare-and-swap on the revision, and the swap is ONE SQL statement:
//
//     UPDATE history SET revision = revision + 1, entries = ? WHERE id = 1 AND revision = ?
//
// so there is no read-then-write window to get wrong, whatever the Durable Object's input
// gates do or do not cover. If the client's revision is not the stored one the statement
// changes no row and the upload is refused as stale; the client then re-reads, merges and
// tries again with the new revision. Two clients uploading from the same revision: the
// first one in wins, the second is stale. Nothing is ever merged here.

export type ReplaceResult = { ok: true; revision: number; entriesJson: string } | { ok: false; revision: number };

export class HistoryStore extends DurableObject<Env> {
    constructor(ctx: DurableObjectState, env: Env) {
        super(ctx, env);
        // Schema only, synchronous, once per instance start (durable-objects skill: no
        // I/O held inside blockConcurrencyWhile).
        ctx.blockConcurrencyWhile(async () => {
            this.ctx.storage.sql.exec(`
                CREATE TABLE IF NOT EXISTS history (
                    id       INTEGER PRIMARY KEY CHECK (id = 1),
                    revision INTEGER NOT NULL CHECK (revision >= 0),
                    entries  TEXT    NOT NULL
                )
            `);
            this.ctx.storage.sql.exec("INSERT OR IGNORE INTO history (id, revision, entries) VALUES (1, 0, '[]')");
        });
    }

    read(): { revision: number; entriesJson: string } {
        const row = this.ctx.storage.sql
            .exec<{ revision: number; entries: string }>("SELECT revision, entries FROM history WHERE id = 1")
            .one();
        return { revision: row.revision, entriesJson: row.entries };
    }

    replace(expectedRevision: number, entriesJson: string): ReplaceResult {
        const updated = this.ctx.storage.sql
            .exec<{ revision: number }>(
                "UPDATE history SET revision = revision + 1, entries = ? WHERE id = 1 AND revision = ? RETURNING revision",
                entriesJson,
                expectedRevision,
            )
            .toArray();
        if (updated.length === 1) return { ok: true, revision: updated[0].revision, entriesJson };
        return { ok: false, revision: this.read().revision };
    }
}
