import Domain
import Ingest
import Testing

/// Every cause is kept with its type and its message before a frame is, and each exception's innermost frames before any
/// has more: a short one keeps all of its own, and the long ones share what is left.
@Test func everyExceptionOfAReportIsKeptBeforeAnyHasAllItsFrames() {
  func thrown(_ type: String, frames: Int) -> Thrown {
    Thrown(
      type: type, message: String(repeating: "m", count: 1_000),
      frames: (0..<frames).map {
        .source(SourceFrame(fileID: "F.swift", function: type, line: $0))
      })
  }
  var read = Resolved(
    outcome: .crash, unreadTrace: nil,
    exceptions: [
      thrown("Thrown", frames: maxFramesPerException), thrown("Short", frames: 3),
      thrown("Longer", frames: maxFramesPerException), thrown("Root", frames: 600),
    ])
  // what its reader left out
  read.exceptions[1].framesLeftOut = 7
  read.exceptions[3].causesLeftOut = 2
  let stored = kept(read).resolved
  #expect(stored.exceptions.map(\.type) == ["Thrown", "Short", "Longer", "Root"])
  #expect(stored.exceptions[1].framesLeftOut == 7)
  #expect(stored.causesLeftOut == 2)
  #expect(stored.exceptions.map(\.message) == read.exceptions.map(\.message))
  let counts = stored.exceptions.map(\.frames.count)
  #expect(counts[1] == 3)
  #expect(counts[3] == 600)
  #expect(counts[0] - counts[2] <= 1)
  #expect(counts[2] > 600)
  #expect(stored.frameCount == read.frameCount)
  #expect(stored.framesLeftOut == read.frameCount - counts.reduce(0, +))
  #expect(stored.framesLeftOut > 0)
  let innermost = zip(stored.exceptions, read.exceptions).map { $1.frames.starts(with: $0.frames) }
  #expect(innermost == [true, true, true, true])
}

/// Each method that a frame may be is held to the bounds of a frame of its own.
@Test func eachChoiceOfAFrameIsKeptToTheBoundsOfAFrame() throws {
  let long = String(repeating: "n", count: maxSourceNameBytes + 1)
  func read(methods: Int, name: String) -> Resolved {
    Resolved(
      outcome: .crash, unreadTrace: nil,
      exceptions: [
        Thrown(
          type: "E", message: nil,
          frames: Array(
            repeating: .javaChoice(
              JavaChoice(
                methods: Array(
                  repeating: JavaChoice.Method(
                    className: name, method: name, file: name, lines: [1], linesLeftOut: 0),
                  count: methods), methodsLeftOut: 7, mayBeNone: true, naming: .asSent)),
            count: 1_000))
      ])
  }
  let stored = try #require(kept(read(methods: 4, name: long)).resolved.exceptions.first)
  guard case .javaChoice(let choice)? = stored.frames.first else {
    Issue.record("no choice is kept: \(stored.frames.count) frames")
    return
  }
  #expect(choice.methods.count == 4)
  #expect(choice.methodsLeftOut == 7)
  #expect(choice.mayBeNone)
  for method in choice.methods {
    for name in [method.className, method.method, method.file] {
      #expect(name == bounded(long, to: maxSourceNameBytes))
    }
    #expect(method.lines == [1])
  }
  // four methods take the room of four frames
  let counts = [1, 4].map {
    kept(read(methods: $0, name: long)).resolved.exceptions[0].frames.count
  }
  #expect(counts[0] == maxReadReportBytes / (3 * choice.methods[0].file.utf8.count + 256))
  #expect(counts[1] == counts[0] / 4)
  #expect(stored.framesLeftOut == 1_000 - counts[1])
}
