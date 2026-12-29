public import Domain

/// What was judged beside the writer, with all that the judging rested on and that another may change before it is written. It is written by
/// `WriteTx.carryOut` alone, which asks whether that is still as it was read: a type that conforms has no question of its own beside it.
public protocol Judged: Sendable {
  /// What the basis is read of.
  associatedtype Subject
  associatedtype Basis: Equatable
  var subject: Subject { get }
  /// The basis as the judging read it.
  var basis: Basis { get }
  /// The one way in which the basis is read: by the judging, and once more by the write.
  static func basis(of subject: Subject, readBy tx: ReadTx) throws -> Basis
  /// Writes what it was judged to be, and answers what is told of it.
  func write(by writer: inout WriterOfWhatStands) throws -> [ProblemNews]
}

/// The writer as `WriteTx.carryOut` gives it to what still stands: nobody else can make one.
public struct WriterOfWhatStands {
  let tx: WriteTx
  /// What the facts of the transaction's new problems are shares of.
  var wholes: WholesReadOnce
  var now: Timestamp { wholes.now }

  fileprivate init(_ tx: WriteTx, at now: Timestamp) {
    self.tx = tx
    wholes = WholesReadOnce(at: now)
  }
}

extension WriteTx {
  /// Writes what was judged beside the writer, each where its whole basis is as the judging read it. Of one whose basis moved nothing is
  /// written, and `moved` counts it: the next look judges it anew.
  public func carryOut<One: Judged>(_ judged: some Sequence<One>, at now: Timestamp) throws -> (
    news: [ProblemNews], moved: Int
  ) {
    var writer = WriterOfWhatStands(self, at: now)
    var news: [ProblemNews] = []
    var moved = 0
    for one in judged {
      guard try One.basis(of: one.subject, readBy: read) == one.basis else {
        moved += 1
        continue
      }
      news += try one.write(by: &writer)
    }
    return (news, moved)
  }
}
