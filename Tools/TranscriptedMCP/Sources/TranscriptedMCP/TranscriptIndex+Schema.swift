import Foundation
import SQLite3

// MARK: - Schema / Migration DDL
//
// Table, FTS5 virtual table, trigger, and index definitions for the local
// TranscriptIndex sqlite database. Split out of TranscriptIndex.swift because
// this block is pure declarative DDL with no query logic — moving it here
// keeps the query/reconciliation code in the main file free of ~190 lines of
// SQL string literals. `exec` is `internal` (not `private`) on TranscriptIndex
// specifically so this cross-file extension can call it.

extension TranscriptIndex {
    func createTables() {
        exec("""
            CREATE TABLE IF NOT EXISTS meetings (
                filename TEXT PRIMARY KEY,
                date TEXT NOT NULL,
                datetime TEXT NOT NULL,
                duration_seconds INTEGER NOT NULL,
                speaker_count INTEGER NOT NULL,
                word_count INTEGER NOT NULL,
                json_modified_at REAL NOT NULL
            )
        """)

        exec("""
            CREATE TABLE IF NOT EXISTS meeting_speakers (
                filename TEXT NOT NULL,
                speaker_name TEXT NOT NULL,
                persistent_speaker_id TEXT,
                word_count INTEGER NOT NULL DEFAULT 0,
                speaking_seconds REAL NOT NULL DEFAULT 0,
                PRIMARY KEY (filename, speaker_name)
            )
        """)

        exec("""
            CREATE TABLE IF NOT EXISTS utterances (
                rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL,
                speaker_name TEXT NOT NULL,
                utterance_start REAL NOT NULL,
                utterance_end REAL NOT NULL,
                text TEXT NOT NULL
            )
        """)

        exec("""
            CREATE TABLE IF NOT EXISTS dictation_days (
                filename TEXT PRIMARY KEY,
                date TEXT NOT NULL,
                datetime TEXT NOT NULL,
                markdown_filename TEXT NOT NULL,
                entry_count INTEGER NOT NULL,
                word_count INTEGER NOT NULL,
                json_modified_at REAL NOT NULL
            )
        """)

        exec("""
            CREATE TABLE IF NOT EXISTS dictation_entries (
                rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL,
                entry_id TEXT NOT NULL,
                title TEXT NOT NULL,
                created_at TEXT NOT NULL,
                source_app_name TEXT NOT NULL,
                source_app_bundle_id TEXT,
                delivery TEXT NOT NULL,
                word_count INTEGER NOT NULL,
                character_count INTEGER NOT NULL,
                text TEXT NOT NULL
            )
        """)

        exec("""
            CREATE VIRTUAL TABLE IF NOT EXISTS dictation_entries_fts USING fts5(
                text, title, source_app_name,
                content='dictation_entries', content_rowid='rowid',
                tokenize='porter unicode61'
            )
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS dictation_entries_ai AFTER INSERT ON dictation_entries BEGIN
                INSERT INTO dictation_entries_fts(rowid, text, title, source_app_name)
                VALUES (new.rowid, new.text, new.title, new.source_app_name);
            END
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS dictation_entries_ad AFTER DELETE ON dictation_entries BEGIN
                INSERT INTO dictation_entries_fts(dictation_entries_fts, rowid, text, title, source_app_name)
                VALUES ('delete', old.rowid, old.text, old.title, old.source_app_name);
            END
        """)

        // Writing day files (`Writing_<date>.md`), shaped like the dictation
        // tables above: one row per day file, one row per entry, plus FTS5 over
        // the entry text/title/app so unified search can reach writing.
        exec("""
            CREATE TABLE IF NOT EXISTS writing_days (
                filename TEXT PRIMARY KEY,
                date TEXT NOT NULL,
                datetime TEXT NOT NULL,
                markdown_filename TEXT NOT NULL,
                entry_count INTEGER NOT NULL,
                word_count INTEGER NOT NULL,
                accepted_word_count INTEGER NOT NULL DEFAULT 0,
                json_modified_at REAL NOT NULL
            )
        """)

        exec("""
            CREATE TABLE IF NOT EXISTS writing_entries (
                rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL,
                entry_id TEXT NOT NULL,
                title TEXT NOT NULL,
                created_at TEXT NOT NULL,
                source_app_name TEXT NOT NULL,
                source_app_bundle_id TEXT,
                word_count INTEGER NOT NULL,
                character_count INTEGER NOT NULL,
                accepted_word_count INTEGER NOT NULL DEFAULT 0,
                text TEXT NOT NULL
            )
        """)

        exec("""
            CREATE VIRTUAL TABLE IF NOT EXISTS writing_entries_fts USING fts5(
                text, title, source_app_name,
                content='writing_entries', content_rowid='rowid',
                tokenize='porter unicode61'
            )
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS writing_entries_ai AFTER INSERT ON writing_entries BEGIN
                INSERT INTO writing_entries_fts(rowid, text, title, source_app_name)
                VALUES (new.rowid, new.text, new.title, new.source_app_name);
            END
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS writing_entries_ad AFTER DELETE ON writing_entries BEGIN
                INSERT INTO writing_entries_fts(writing_entries_fts, rowid, text, title, source_app_name)
                VALUES ('delete', old.rowid, old.text, old.title, old.source_app_name);
            END
        """)

        exec("""
            CREATE VIRTUAL TABLE IF NOT EXISTS utterances_fts USING fts5(
                text, speaker_name,
                content='utterances', content_rowid='rowid',
                tokenize='porter unicode61'
            )
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS utterances_ai AFTER INSERT ON utterances BEGIN
                INSERT INTO utterances_fts(rowid, text, speaker_name)
                VALUES (new.rowid, new.text, new.speaker_name);
            END
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS utterances_ad AFTER DELETE ON utterances BEGIN
                INSERT INTO utterances_fts(utterances_fts, rowid, text, speaker_name)
                VALUES ('delete', old.rowid, old.text, old.speaker_name);
            END
        """)

        // Legacy v10 table retained in DDL and kept populated on meeting writes
        // (and cleaned up in deleteIndexedRows) so keeping schemaVersion at 10
        // preserves user embeddings on upgrade and keeps live older v10 helpers
        // sharing this index seeing fresh summary items after a reindex.
        exec("""
            CREATE TABLE IF NOT EXISTS meeting_summary_items (
                rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL,
                kind TEXT NOT NULL,
                position INTEGER NOT NULL,
                owner TEXT,
                text TEXT NOT NULL,
                status TEXT,
                due TEXT
            )
        """)

        exec("""
            CREATE VIRTUAL TABLE IF NOT EXISTS meeting_summary_items_fts USING fts5(
                text, owner, status, due,
                content='meeting_summary_items', content_rowid='rowid',
                tokenize='porter unicode61'
            )
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS meeting_summary_items_ai AFTER INSERT ON meeting_summary_items BEGIN
                INSERT INTO meeting_summary_items_fts(rowid, text, owner, status, due)
                VALUES (new.rowid, new.text, new.owner, new.status, new.due);
            END
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS meeting_summary_items_ad AFTER DELETE ON meeting_summary_items BEGIN
                INSERT INTO meeting_summary_items_fts(meeting_summary_items_fts, rowid, text, owner, status, due)
                VALUES ('delete', old.rowid, old.text, old.owner, old.status, old.due);
            END
        """)

        // Meeting summary search document (title, attendees, decisions, action
        // items, open questions) so unified search finds summary hits alongside
        // raw transcript utterances.
        exec("""
            CREATE TABLE IF NOT EXISTS meeting_summary_documents (
                rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL DEFAULT '',
                attendees TEXT NOT NULL DEFAULT '',
                decisions TEXT NOT NULL DEFAULT '',
                action_items TEXT NOT NULL DEFAULT '',
                open_questions TEXT NOT NULL DEFAULT ''
            )
        """)

        exec("""
            CREATE VIRTUAL TABLE IF NOT EXISTS meeting_summary_documents_fts USING fts5(
                title, attendees, decisions, action_items, open_questions,
                content='meeting_summary_documents', content_rowid='rowid',
                tokenize='porter unicode61'
            )
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS meeting_summary_documents_ai AFTER INSERT ON meeting_summary_documents BEGIN
                INSERT INTO meeting_summary_documents_fts(rowid, title, attendees, decisions, action_items, open_questions)
                VALUES (new.rowid, new.title, new.attendees, new.decisions, new.action_items, new.open_questions);
            END
        """)

        exec("""
            CREATE TRIGGER IF NOT EXISTS meeting_summary_documents_ad AFTER DELETE ON meeting_summary_documents BEGIN
                INSERT INTO meeting_summary_documents_fts(meeting_summary_documents_fts, rowid, title, attendees, decisions, action_items, open_questions)
                VALUES ('delete', old.rowid, old.title, old.attendees, old.decisions, old.action_items, old.open_questions);
            END
        """)

        exec("CREATE INDEX IF NOT EXISTS idx_meetings_date ON meetings(date)")
        exec("CREATE INDEX IF NOT EXISTS idx_meeting_speakers_name ON meeting_speakers(speaker_name COLLATE NOCASE)")
        exec("CREATE INDEX IF NOT EXISTS idx_meeting_speakers_persistent_id ON meeting_speakers(persistent_speaker_id)")
        exec("CREATE INDEX IF NOT EXISTS idx_utterances_filename ON utterances(filename)")
        exec("CREATE INDEX IF NOT EXISTS idx_dictation_days_date ON dictation_days(date)")
        exec("CREATE INDEX IF NOT EXISTS idx_dictation_entries_filename ON dictation_entries(filename)")
        exec("CREATE INDEX IF NOT EXISTS idx_dictation_entries_created_at ON dictation_entries(created_at)")
        exec("CREATE INDEX IF NOT EXISTS idx_writing_days_date ON writing_days(date)")
        exec("CREATE INDEX IF NOT EXISTS idx_writing_entries_filename ON writing_entries(filename)")
        exec("CREATE INDEX IF NOT EXISTS idx_writing_entries_created_at ON writing_entries(created_at)")
        exec("CREATE INDEX IF NOT EXISTS idx_summary_items_filename ON meeting_summary_items(filename)")
        exec("CREATE INDEX IF NOT EXISTS idx_summary_items_kind ON meeting_summary_items(kind)")
        exec("CREATE INDEX IF NOT EXISTS idx_summary_items_owner ON meeting_summary_items(owner COLLATE NOCASE)")
        exec("CREATE INDEX IF NOT EXISTS idx_summary_documents_filename ON meeting_summary_documents(filename)")
    }
}

// MARK: - In-place reset
//
// Used by the schema gate and corruption recovery in TranscriptIndex.swift.
// Both empty the index in place so other servers' open connections keep
// working (deleting the file under them failed every query).

extension TranscriptIndex {
    /// `PRAGMA quick_check`'s first row, or nil when it couldn't run.
    func quickCheck() -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }

    /// Drops every table of the index in one transaction, in place.
    func dropAllTables() throws {
        try sqlExecOrThrow(db: db, sql: "BEGIN IMMEDIATE")
        do {
            // Virtual tables first: dropping one drops its shadow tables,
            // which must never be dropped on their own.
            for name in schemaObjectNames(virtualTablesOnly: true) {
                try sqlExecOrThrow(db: db, sql: "DROP TABLE IF EXISTS \(Self.quotedIdentifier(name))")
            }
            for name in schemaObjectNames(virtualTablesOnly: false) {
                try sqlExecOrThrow(db: db, sql: "DROP TABLE IF EXISTS \(Self.quotedIdentifier(name))")
            }
            try sqlExecOrThrow(db: db, sql: "COMMIT")
        } catch {
            sqlExec(db: db, sql: "ROLLBACK")
            throw error
        }
    }

    /// The index's own tables (triggers and indexes go with them).
    private func schemaObjectNames(virtualTablesOnly: Bool) -> [String] {
        let filter = virtualTablesOnly ? " AND sql LIKE 'CREATE VIRTUAL TABLE%'" : ""
        let sql = "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'\(filter)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var names: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            names.append(colText(stmt, 0))
        }
        return names
    }

    private static func quotedIdentifier(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
