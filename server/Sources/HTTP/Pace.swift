/// The span of time by which a pace is counted: what a body brings while a phone's network is lost for a moment is made up
/// for by the span before. A guess, measured on no phone.
let paceSpan: Duration = .seconds(5)

/// What a pace begins with, as though so many bytes had come at once, so one that has just begun is not always the slowest.
/// One whose pace is less brought next to nothing.
let headStart = 4 << 10

/// How many bytes went by lately: those of the `paceSpan` that runs and of the one before it, the spans counted from its
/// beginning.
struct Pace: Equatable {
  let began: ContinuousClock.Instant
  /// The number of the span that `running` is of.
  private var span = 0
  private var running = headStart
  private var before = 0

  init(began: ContinuousClock.Instant) {
    self.began = began
  }

  mutating func count(_ bytes: Int, at now: ContinuousClock.Instant) {
    let span = Self.span(from: began, to: now)
    if span != self.span {
      before = span == self.span + 1 ? running : 0
      running = 0
      self.span = span
    }
    running += bytes
  }

  func lately(at now: ContinuousClock.Instant) -> Int {
    var pace = self
    pace.count(0, at: now)
    return pace.running + pace.before
  }

  func isYoungerThanASpan(at now: ContinuousClock.Instant) -> Bool {
    now - began < paceSpan
  }

  private static func span(from began: ContinuousClock.Instant, to now: ContinuousClock.Instant)
    -> Int
  {
    Int((now - began) / paceSpan)
  }
}
