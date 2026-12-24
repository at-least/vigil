public import Domain
import OneSQLite

extension WriteTx {
  /// Has the file at `blobKey` answer for each of `ids`, in place of what was uploaded of it before, and answers the files
  /// that no row names since: one that other ids still name is none of them.
  public func setSymbolFile(
    _ blobKey: String, answersFor ids: [DebugID], project: ProjectID, at now: Timestamp
  ) throws -> [String] {
    var earlier: [String] = []
    for file in try read.symbolFiles(project: project, ids: ids)
    where !earlier.contains(file.blobKey) {
      earlier.append(file.blobKey)
    }
    for id in ids {
      try db.execute(
        """
        INSERT INTO symbol_files (project_id, debug_id, kind, blob_key, uploaded_at)
        VALUES (\(project.rawValue), \(id.id), \(id.kind.rawValue), \(blobKey), \(now.rawValue))
        ON CONFLICT DO UPDATE SET
        blob_key = excluded.blob_key, uploaded_at = excluded.uploaded_at
        """)
    }
    return try earlier.filter { try !read.namesSymbolFile($0) }
  }
}

/// Whether a row names the symbol file at `blobKey`.
func symbolFileNamedQuery(_ blobKey: String) -> SQL {
  "SELECT EXISTS (SELECT 1 FROM symbol_files WHERE blob_key = \(blobKey))"
}

extension ReadTx {
  /// Whether any id's row names the symbol file at `blobKey`.
  public func namesSymbolFile(_ blobKey: String) throws -> Bool {
    try db.value(symbolFileNamedQuery(blobKey)) ?? false
  }
}
