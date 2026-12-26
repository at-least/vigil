import Ingest
import Testing

@Test func theWindowAdmitsItsLimitEachSecondAndNamesTheFirstRefusal() {
  var window = RateWindow(second: 10)
  let first = (0..<3).map { _ in window.admit(at: 10, limit: 2) }
  #expect(first == [.admitted, .admitted, .refusedFirst])
  #expect(window.admit(at: 10, limit: 2) == .refused)
  #expect(window.admit(at: 11, limit: 2) == .admitted)
}

@Test func refusalsAreSaidOnceASecondWithTheirCountSinceTheLastLine() {
  var tally = RefusalTally()
  #expect(tally.count(at: 10) == 1)
  #expect(tally.count(at: 10) == nil)
  #expect(tally.count(at: 10) == nil)
  // the two the line of second 10 did not say, and this one
  #expect(tally.count(at: 12) == 3)
  #expect(tally.count(at: 13) == 1)
}
