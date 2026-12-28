/// The seam between the store and CloudKit (security.md section 12.1). `M8-T01` defines its requirements, which
/// need two kinds of deletion: a tombstone, and outright removal when "Sync with iCloud" is turned off.
protocol ConnectionSyncBackend: Sendable {}
