import Domain
import Testing

private let minute: Int64 = 60_000_000

/// Of many spans that overlap, touch or lie apart, given by their ends, vigil heard each minute once that is in any of them and in no
/// absence, nor in the minute after one.
@Test func eachMinuteOfManySpansIsHeardOnce() {
  let minutes = 60
  // so many shapes, each of other spans and absences, by a step that meets every place
  for shape in 1...200 {
    func made(_ count: Int, of salt: Int, longest: Int) -> [Range<Int>] {
      (0..<count).map { number in
        let from = (shape * 7 + number * (shape % 13 + 5) + salt) % minutes
        return from..<min(minutes, from + (shape + number * 3 + salt) % (longest + 1))
      }
    }
    let absences = made(shape % 5, of: 11, longest: 6)
    let spans = made(shape % 9, of: 3, longest: 12).sorted { $0.upperBound > $1.upperBound }
    var time = TimeHeard(
      Heard(
        but: absences.map {
          Absence(
            from: Timestamp(rawValue: Int64($0.lowerBound) * minute),
            to: Timestamp(rawValue: Int64($0.upperBound) * minute))
        }))
    for span in spans {
      time.add(
        from: Timestamp(rawValue: Int64(span.lowerBound) * minute),
        to: Timestamp(rawValue: Int64(span.upperBound) * minute))
    }
    let heard = (0..<minutes).count { place in
      spans.contains { $0.contains(place) }
        && !absences.contains { ($0.lowerBound..<$0.upperBound + 1).contains(place) }
    }
    #expect(time.length == Int64(heard) * minute, "\(spans) without \(absences)")
  }
}
