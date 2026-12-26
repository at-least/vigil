import Domain
import OneSQLite
import Testing

@testable import Store

/// What a service's names and a name's parts and words are is read once a batch, and each new one is decided from that: rows that
/// come into the tables after the first one was met change nothing for the batch, and all for the next. By a read for each new
/// one, which goes through all that are there, a batch of thousands would hold the writer for seconds.
@Test func whatANameHasIsReadOnceABatch() async throws {
  try await withStore { store, _ in
    try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let service = try tx.ensureService(project: project, name: "shop-api").id
      var first = RunEnds(of: service, sender: .server, counts: true)
      let name = try first.name("a", kind: .work, in: tx)
      func end(_ text: String, in ends: inout RunEnds) throws {
        _ = try ends.end(of: name, part: text, outcome: .failed, word: text, in: tx)
      }
      try end("first", in: &first)
      for number in 1...maxRunNames {
        try tx.db.execute(
          ofATest(
            """
            INSERT INTO run_names (service_id, name, kind, counts)
            VALUES (\(service.rawValue), \("other \(number)"), 'work', 1)
            """))
      }
      for number in 1...maxWordsPerName {
        let text = "other \(number)"
        try tx.db.execute(
          ofATest(
            """
            INSERT INTO run_ends (name_id, part, outcome, word, counts)
            VALUES (\(name.rawValue), \(text), 'failed', \(text), 1)
            """))
      }
      try end("second", in: &first)
      _ = try first.name("second", kind: .work, in: tx)
      #expect(first.others == PastTheBounds())

      var next = RunEnds(of: service, sender: .server, counts: true)
      try end("third", in: &next)
      _ = try next.name("third", kind: .work, in: tx)
      #expect([next.others.names, next.others.parts, next.others.words] == [1, 1, 1])
    }
  }
}
