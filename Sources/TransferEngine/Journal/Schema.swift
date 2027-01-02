extension Journal {
    static let schemaVersion: Int64 = 4

    package static let metaSchema = """
        CREATE TABLE IF NOT EXISTS meta (
            schema_version INTEGER NOT NULL,
            engine_build TEXT NOT NULL,
            clean_shutdown INTEGER NOT NULL,
            last_opened_at REAL NOT NULL
        ) STRICT;
        """

    /// transfers.md section 14.2. BLOB columns hold a UUID or a value encoded as JSON, times are seconds since 2001.
    /// Specs have a table of their own: one can name thousands of files, and SQLite writes the whole row of a job
    /// each time an item changes.
    package static let schema = """
        CREATE TABLE jobs (
            id BLOB PRIMARY KEY NOT NULL,
            priority_class TEXT NOT NULL,
            queue_position INTEGER NOT NULL,
            group_id BLOB,
            state TEXT NOT NULL,
            pause_reason TEXT,
            expansion_complete INTEGER NOT NULL,
            items_total INTEGER NOT NULL,
            items_done INTEGER NOT NULL,
            items_failed INTEGER NOT NULL,
            items_skipped INTEGER NOT NULL,
            bytes_total INTEGER NOT NULL,
            bytes_done INTEGER NOT NULL,
            pending_decisions INTEGER NOT NULL,
            remembered_choices BLOB NOT NULL,
            summary BLOB,
            created_at REAL NOT NULL,
            started_at REAL,
            finished_at REAL,
            expansion_failure BLOB
        ) STRICT;
        CREATE TABLE job_specs (
            job_id BLOB PRIMARY KEY NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
            spec BLOB NOT NULL,
            sync BLOB
        ) STRICT;
        CREATE TABLE items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            job_id BLOB NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
            parent_item_id INTEGER,
            kind TEXT NOT NULL,
            action TEXT NOT NULL,
            source BLOB,
            destination BLOB,
            temp_name BLOB,
            source_snapshot BLOB,
            size INTEGER NOT NULL,
            bytes_done INTEGER NOT NULL,
            state TEXT NOT NULL,
            step TEXT NOT NULL,
            attempts INTEGER NOT NULL,
            remove_source_after INTEGER NOT NULL,
            last_error BLOB,
            conflict BLOB,
            result_path BLOB,
            was_server_side INTEGER NOT NULL,
            verification BLOB NOT NULL,
            warnings BLOB NOT NULL,
            previous_attributes BLOB,
            result_snapshot BLOB,
            direct_partial INTEGER NOT NULL,
            updated_at REAL NOT NULL,
            was_interrupted INTEGER NOT NULL DEFAULT 0,
            distrusts_partial_data INTEGER NOT NULL DEFAULT 0,
            upload_id TEXT,
            expectation BLOB
        ) STRICT;
        CREATE INDEX items_by_job_and_state ON items (job_id, state);
        CREATE INDEX items_by_parent ON items (parent_item_id);
        CREATE TABLE pending_dirs (
            item_id INTEGER PRIMARY KEY REFERENCES items (id) ON DELETE CASCADE,
            job_id BLOB NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
            source BLOB NOT NULL,
            depth INTEGER NOT NULL
        ) STRICT;
        """

    /// What version 2 added.
    static let migrationFromVersion1 = """
        ALTER TABLE jobs ADD COLUMN expansion_failure BLOB;
        ALTER TABLE items ADD COLUMN was_interrupted INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE items ADD COLUMN distrusts_partial_data INTEGER NOT NULL DEFAULT 0;
        """

    /// What version 3 added. An upload of an earlier version has no id, so it cannot be proved to be the item's own.
    static let migrationFromVersion2 = "ALTER TABLE items ADD COLUMN upload_id TEXT;"

    /// What version 4 added. An earlier version had no sync jobs.
    static let migrationFromVersion3 = """
        ALTER TABLE items ADD COLUMN expectation BLOB;
        ALTER TABLE job_specs ADD COLUMN sync BLOB;
        """
}
