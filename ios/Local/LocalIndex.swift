import Foundation
import SQLite3

// The ciphertext tables remain the source of truth. All other tables are
// derived from authenticated rows. Triggers cover every deletion path (including
// expiry, reset, and the short-lived self-test rows) in the writer transaction.
extension LocalVault {
    // Called inside the same transaction that establishes the installation ID.
    func createSchemaIfNeeded() throws {
        var version = -1
        try execute("PRAGMA user_version") { version = Int(sqlite3_column_int($0, 0)) }
        if version == 3 { return }
        guard version == 0 else { throw LocalIssue.storage }
        for sql in Self.schema { try execute(sql) }
        try execute("PRAGMA user_version=3")
    }

    func index(_ e: Entry) throws {
        let key = token("kind", e.kind.rawValue)
        try execute("INSERT INTO entry_ix(id,stamp,app,thread,kind,auto) VALUES(?,?,?,?,?,?)", [
            .text(e.id), .real(e.date.timeIntervalSinceReferenceDate), .blob(token("app", e.app)),
            .blob(token("thread", e.thread)), .blob(key), .integer(e.source.automatic ? 1 : 0)
        ])
    }

    private static let schema = [
        "CREATE TABLE identity(id INTEGER PRIMARY KEY, data BLOB NOT NULL)",
        "CREATE TABLE preference(id INTEGER PRIMARY KEY, data BLOB NOT NULL)",
        "CREATE TABLE intake(id INTEGER PRIMARY KEY, data BLOB NOT NULL)",
        "CREATE TABLE retired(id TEXT PRIMARY KEY) WITHOUT ROWID",
        "CREATE TABLE entry(id TEXT PRIMARY KEY, day INTEGER NOT NULL, data BLOB NOT NULL)",
        "CREATE INDEX by_day ON entry(day)",
        // The primary key is an opaque token of day + app + sender.
        "CREATE TABLE reading(id TEXT PRIMARY KEY, day INTEGER NOT NULL, data BLOB NOT NULL) WITHOUT ROWID",
        "CREATE INDEX reading_day ON reading(day)",
        """
        CREATE TABLE entry_ix(
            id TEXT PRIMARY KEY NOT NULL REFERENCES entry(id) ON DELETE CASCADE,
            stamp REAL NOT NULL, app BLOB NOT NULL, thread BLOB NOT NULL,
            kind BLOB NOT NULL, auto INTEGER NOT NULL)
        """,
        "CREATE INDEX ix_time ON entry_ix(stamp DESC,id DESC)",
        "CREATE INDEX ix_thread ON entry_ix(thread,stamp DESC,id DESC)",
        "CREATE INDEX ix_app ON entry_ix(app,stamp DESC,id DESC)",
        "CREATE INDEX ix_auto ON entry_ix(stamp DESC,id DESC) WHERE auto=1",
        // Only fixed counters, opaque keys, order, IDs and frequency are public
        // metadata. No cleartext title, body, app, category or sender name.
        "CREATE TABLE totals(n INTEGER PRIMARY KEY CHECK(n=1), messages INTEGER, threads INTEGER, apps INTEGER, reports INTEGER, generation INTEGER)",
        "INSERT INTO totals VALUES(1,0,0,0,0,0)",
        "CREATE TABLE categories(token BLOB PRIMARY KEY, qty INTEGER NOT NULL) WITHOUT ROWID",
        """
        CREATE TABLE head(scope INTEGER NOT NULL, token BLOB NOT NULL, qty INTEGER NOT NULL,
                         stamp REAL NOT NULL, latest TEXT NOT NULL, PRIMARY KEY(scope,token)) WITHOUT ROWID
        """,
        "CREATE INDEX head_order ON head(scope,stamp DESC,latest DESC)",
        """
        CREATE TRIGGER new_head AFTER INSERT ON head BEGIN
            UPDATE totals SET threads=threads+(NEW.scope=0),apps=apps+(NEW.scope=1);
        END
        """,
        """
        CREATE TRIGGER lost_head AFTER DELETE ON head BEGIN
            UPDATE totals SET threads=threads-(OLD.scope=0),apps=apps-(OLD.scope=1);
        END
        """,
        """
        CREATE TRIGGER add_position AFTER INSERT ON entry_ix BEGIN
            INSERT INTO head VALUES(0,NEW.thread,1,NEW.stamp,NEW.id),(1,NEW.app,1,NEW.stamp,NEW.id)
            ON CONFLICT(scope,token) DO UPDATE SET qty=qty+1,
                latest=CASE WHEN (excluded.stamp,excluded.latest)>(stamp,latest) THEN excluded.latest ELSE latest END,
                stamp=max(stamp,excluded.stamp);
            INSERT INTO categories VALUES(NEW.kind,1) ON CONFLICT(token) DO UPDATE SET qty=qty+1;
            UPDATE totals SET generation=generation+1,messages=messages+1;
        END
        """,
        """
        CREATE TRIGGER remove_position AFTER DELETE ON entry_ix BEGIN
            UPDATE head SET qty=qty-1 WHERE scope=0 AND token=OLD.thread;
            UPDATE head SET qty=qty-1 WHERE scope=1 AND token=OLD.app;
            DELETE FROM head WHERE scope=0 AND token=OLD.thread AND qty=0;
            DELETE FROM head WHERE scope=1 AND token=OLD.app AND qty=0;
            UPDATE head SET (stamp,latest)=(SELECT stamp,id FROM entry_ix WHERE thread=OLD.thread
                                            ORDER BY stamp DESC,id DESC LIMIT 1)
                WHERE scope=0 AND token=OLD.thread AND latest=OLD.id;
            UPDATE head SET (stamp,latest)=(SELECT stamp,id FROM entry_ix WHERE app=OLD.app
                                            ORDER BY stamp DESC,id DESC LIMIT 1)
                WHERE scope=1 AND token=OLD.app AND latest=OLD.id;
            UPDATE categories SET qty=qty-1 WHERE token=OLD.kind;
            DELETE FROM categories WHERE token=OLD.kind AND qty=0;
            UPDATE totals SET generation=generation+1,messages=messages-1;
        END
        """,
        """
        CREATE TABLE basis(rid TEXT NOT NULL REFERENCES reading(id) ON DELETE CASCADE,
                           eid TEXT NOT NULL REFERENCES entry(id) ON DELETE RESTRICT,
                           PRIMARY KEY(rid,eid)) WITHOUT ROWID
        """,
        "CREATE INDEX basis_source ON basis(eid,rid)",
        "CREATE TRIGGER add_reading AFTER INSERT ON reading BEGIN UPDATE totals SET generation=generation+1,reports=reports+1; END",
        "CREATE TRIGGER replace_reading AFTER UPDATE ON reading BEGIN UPDATE totals SET generation=generation+1; END",
        "CREATE TRIGGER remove_reading AFTER DELETE ON reading BEGIN UPDATE totals SET generation=generation+1,reports=reports-1; END",
        "CREATE TABLE watched(token BLOB PRIMARY KEY) WITHOUT ROWID",
        "CREATE TRIGGER stop_watching AFTER DELETE ON head WHEN OLD.scope=0 BEGIN DELETE FROM watched WHERE token=OLD.token; END",
        "CREATE TABLE retry(grp BLOB PRIMARY KEY, eid TEXT NOT NULL REFERENCES entry(id) ON DELETE CASCADE) WITHOUT ROWID",
        "CREATE INDEX retry_source ON retry(eid)",
        "CREATE TABLE usage_log(day INTEGER PRIMARY KEY, attempts INTEGER, successes INTEGER, probes INTEGER, tokens INTEGER, metered INTEGER, last REAL)"
    ]
}
