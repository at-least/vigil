import VigilServerWire

/// The newest lines of a request or of the process, oldest first: at most `maxLinesBefore`, in `maxBytesBefore`. An error
/// takes them all with it, and no other line leaves the process.
struct LastLines: Sendable {
  private(set) var lines: [API.LineBefore] = []
  private var sizes: [Int] = []
  private(set) var bytes = 0

  mutating func add(_ line: API.LineBefore, bytes size: Int) {
    lines.append(line)
    sizes.append(size)
    bytes += size
    while lines.count > maxLinesBefore || bytes > maxBytesBefore {
      lines.removeFirst()
      bytes -= sizes.removeFirst()
    }
  }
}

/// The last lines of each request that runs, within one bound of bytes: past it the lines of the request that has held them
/// longest go, all of them, so requests that never end take no more than that. What it is asked at each line, the sum of the
/// bytes and the request that held longest, is at hand however many requests run.
struct HeldLines: Sendable {
  private struct Held {
    var last = LastLines()
    /// Its place among all that ever held lines here, by when each began to.
    var number: Int
  }

  let limit: Int
  // lookup: by the request's number
  private var requests: [Int: Held] = [:]
  // lookup: the request that holds lines under the number of its `Held`
  private var order: [Int: Int] = [:]
  /// No request that holds lines has a number under it.
  private var firstNumber = 0
  private var nextNumber = 0
  private(set) var bytes = 0

  init(limit: Int) {
    self.limit = limit
  }

  var count: Int { requests.count }

  func lines(of request: Int) -> [API.LineBefore] { requests[request]?.last.lines ?? [] }

  mutating func add(_ line: API.LineBefore, bytes size: Int, to request: Int) {
    // taken out while it changes, so that its arrays are not copied
    var held: Held
    if let known = requests.removeValue(forKey: request) {
      held = known
    } else {
      held = Held(number: nextNumber)
      order[nextNumber] = request
      nextNumber += 1
    }
    bytes -= held.last.bytes
    held.last.add(line, bytes: size)
    bytes += held.last.bytes
    requests[request] = held
    while bytes > limit, firstNumber < nextNumber {
      if let oldest = order[firstNumber] { forget(oldest) }
      firstNumber += 1
    }
  }

  /// The request is over, or its lines make room.
  mutating func forget(_ request: Int) {
    guard let held = requests.removeValue(forKey: request) else { return }
    order[held.number] = nil
    bytes -= held.last.bytes
  }
}
