import Domain
import Service
import Testing

@testable import vigil

/// An admin command that meets a lost database has nothing mended and is not given again at once, as its error's words would
/// have a storage's: the page says what is done first.
@Test(arguments: [
  (nil, "."), ("shop", ", as the copy that vigil saves may still hold shop."),
])
func anAdminCommandThatMeetsALossNamesThePage(_ deleting: String?, _ end: String) {
  let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
  #expect(
    words(AdminRefusal.databaseLost(lost, deleting: deleting)).words + "."
      == "while vigil had its database open, vigil.db was deleted or moved. Move and open nothing: RUNBOOK.md's \"A log "
      + "without its database\" says what is done. Give this command again once the database is back\(end)"
  )
}
