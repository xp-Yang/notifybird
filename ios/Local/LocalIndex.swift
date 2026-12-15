import Foundation
import SQLite3

// The ciphertext tables remain the source of truth. All other tables are
// derived from authenticated rows. Triggers cover every deletion path (including
// expiry, reset, and the short-lived self-test rows) in the writer transaction.
extension LocalVault {
    func installIndexes() throws {
        try transaction {
            var version = -1
            try execute("PRAGMA user_version") { version = Int(sqlite3_column_int($0, 0)) }
            if version == 2 { return }
            if version == 1 { try installFeatures(); return }
            guard version == 0 else { throw LocalIssue.storage }
            // No replacement database, no re-encryption, no expiry during the
            // upgrade. Failure or interruption rolls back the DDL and backfill.
            for sql in Self.schema { try execute(sql) }
            try execute("SELECT id,data,day FROM entry") { [self] row in
                let e: Entry = try decode(row, "entry", cache: false)
                guard let id = sqlite3_column_text(row, 0), String(cString: id) == e.id,
                      sqlite3_column_int64(row, 2) == e.day else { throw LocalIssue.storage }
                try index(e)
            }
            // Use rowid to recover insertion order even if two readings
            // have the same wall clock. Preserve it in an explicit integer key.
            try execute("SELECT id,data,day FROM reading ORDER BY rowid") { [self] row in
                let saved: SavedReading = try decode(row, "reading", cache: false)
                guard let id = sqlite3_column_text(row, 0), String(cString: id) == readingKey(saved),
                      sqlite3_column_int64(row, 2) == saved.day else { throw LocalIssue.storage }
                try index(saved, id: String(cString: id))
            }
            try execute("PRAGMA foreign_key_check") { _ in throw LocalIssue.storage }
            try installFeatures()
        }
    }

    private func installFeatures() throws {
        // seq is commit order, not wall time. Collapse only superseded results;
        // deleting the ciphertext also cascades its source links and counters.
        // Never prune good results based on a missing or unreadable head.
        try execute("""
            SELECT h.grp FROM report_head h LEFT JOIN version_ix v ON h.seq=v.seq AND h.grp=v.grp
            WHERE v.id IS NULL OR EXISTS (SELECT 1 FROM version_ix x WHERE x.grp=h.grp AND x.seq>h.seq)
            """) { _ in throw LocalIssue.storage }
        try execute("""
            SELECT r.id,r.data FROM report_head h JOIN version_ix v ON h.seq=v.seq
            JOIN reading r ON r.id=v.id WHERE h.qty>1
            """) { row in
            let saved: SavedReading = try self.decode(row, "reading", cache: false)
            guard let text = sqlite3_column_text(row,0), String(cString: text) == self.readingKey(saved) else {
                throw LocalIssue.storage
            }
        }
        try execute("""
            DELETE FROM reading WHERE id IN (SELECT v.id FROM version_ix v
            JOIN report_head h ON h.grp=v.grp WHERE v.seq<>h.seq)
            """)
        try execute("CREATE UNIQUE INDEX one_reading ON version_ix(grp)")
        try execute("CREATE TABLE watched(token BLOB PRIMARY KEY) WITHOUT ROWID")
        try execute("CREATE TRIGGER stop_watching AFTER DELETE ON head WHEN OLD.scope=0 BEGIN DELETE FROM watched WHERE token=OLD.token; END")
        // Opaque group token + source reference only. Neither request nor
        // response/error text is needed to offer retry after a restart.
        try execute("CREATE TABLE retry(grp BLOB PRIMARY KEY, eid TEXT NOT NULL REFERENCES entry(id) ON DELETE CASCADE) WITHOUT ROWID")
        try execute("CREATE INDEX retry_source ON retry(eid)")
        try execute("CREATE TABLE usage_log(day INTEGER PRIMARY KEY, attempts INTEGER, successes INTEGER, probes INTEGER, tokens INTEGER, metered INTEGER, last REAL)")
        try execute("PRAGMA foreign_key_check") { _ in throw LocalIssue.storage }
        try execute("PRAGMA user_version=2")
    }

    func index(_ e: Entry) throws {
        let key = token("kind", e.hidden ? "" : e.kind.rawValue)
        try execute("INSERT INTO entry_ix(id,stamp,app,thread,kind,auto) VALUES(?,?,?,?,?,?)", [
            .text(e.id), .real(e.date.timeIntervalSinceReferenceDate), .blob(token("app", e.app)),
            .blob(token("thread", e.thread)), .blob(key), .integer(e.source.automatic ? 1 : 0)
        ])
    }
    func index(_ reading: SavedReading, id: String) throws {
        try execute("INSERT INTO version_ix(id,grp,stamp) VALUES(?,?,?)", [
            .text(id), .blob(token("report", reading.group)), .real(reading.created.timeIntervalSinceReferenceDate)
        ])
        for eid in reading.basis {
            try execute("INSERT INTO basis(rid,eid) VALUES(?,?)", [.text(id), .text(eid)])
        }
    }

    private static let schema = [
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
        "CREATE TABLE totals(n INTEGER PRIMARY KEY CHECK(n=1), messages INTEGER, threads INTEGER, apps INTEGER, reports INTEGER, versions INTEGER, generation INTEGER)",
        "INSERT INTO totals VALUES(1,0,0,0,0,0,0)",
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
        CREATE TABLE version_ix(seq INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL REFERENCES reading(id) ON DELETE CASCADE,
                                grp BLOB NOT NULL, stamp REAL NOT NULL)
        """,
        "CREATE INDEX ix_version ON version_ix(grp,seq DESC)",
        """
        CREATE TABLE basis(rid TEXT NOT NULL REFERENCES reading(id) ON DELETE CASCADE,
                           eid TEXT NOT NULL REFERENCES entry(id) ON DELETE RESTRICT,
                           PRIMARY KEY(rid,eid)) WITHOUT ROWID
        """,
        "CREATE INDEX basis_source ON basis(eid,rid)",
        "CREATE TABLE report_head(grp BLOB PRIMARY KEY, qty INTEGER NOT NULL, seq INTEGER NOT NULL, stamp REAL NOT NULL) WITHOUT ROWID",
        "CREATE INDEX report_order ON report_head(stamp DESC,seq DESC)",
        """
        CREATE TRIGGER add_version AFTER INSERT ON version_ix BEGIN
            UPDATE totals SET generation=generation+1,versions=versions+1,reports=reports+(NOT EXISTS(SELECT 1 FROM report_head WHERE grp=NEW.grp));
            INSERT INTO report_head VALUES(NEW.grp,1,NEW.seq,NEW.stamp)
                ON CONFLICT(grp) DO UPDATE SET qty=qty+1,seq=NEW.seq,stamp=NEW.stamp;
        END
        """,
        """
        CREATE TRIGGER remove_version AFTER DELETE ON version_ix BEGIN
            UPDATE report_head SET qty=qty-1 WHERE grp=OLD.grp;
            DELETE FROM report_head WHERE grp=OLD.grp AND qty=0;
            UPDATE report_head SET (seq,stamp)=(SELECT seq,stamp FROM version_ix WHERE grp=OLD.grp ORDER BY seq DESC LIMIT 1)
                WHERE grp=OLD.grp AND seq=OLD.seq;
            UPDATE totals SET generation=generation+1,versions=versions-1,reports=reports-(NOT EXISTS(SELECT 1 FROM report_head WHERE grp=OLD.grp));
        END
        """
    ]
}
