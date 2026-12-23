import Foundation

/// How many tests may hold a folder at once: those that run servers of their own, and those that write a database or
/// files alone, which hold one for a moment. The test runner starts every test together: on GitHub's Mac of 3 cores some
/// 150 that ran servers shared the cores, and half the tests took over a minute each, near the harness's limit on a wait
/// and on a command (`hangLimit`), which is there to end what hangs.
let testsAtOnce = 2 * ProcessInfo.processInfo.activeProcessorCount

/// Whether this task already holds a slot.
@TaskLocal var isHoldingASlot = false

/// The slots `withFolder` takes: the tests past them wait, in the order they came, before any clock of theirs runs.
let testSlots = TestSlots(count: testsAtOnce)

actor TestSlots {
  private var free: Int
  private var waiting: [CheckedContinuation<Void, Never>] = []

  var waitingCount: Int { waiting.count }

  init(count: Int) {
    free = count
  }

  func take() async {
    if free > 0 {
      free -= 1
    } else {
      await withCheckedContinuation { waiting.append($0) }
    }
  }

  func giveBack() {
    if waiting.isEmpty {
      free += 1
    } else {
      waiting.removeFirst().resume()
    }
  }
}
