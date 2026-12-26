import Budget
import CraftedInputs
import Domain
import Foundation
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures
@testable import HTTP
@testable import Service

// RUNBOOK.md ("Memory:") says what vigil takes of a box, and deploy/vigil.service holds it to that.

private let root = URL(filePath: #filePath).appending(path: "../../../..").standardized

private func text(_ path: String) throws -> String {
  try String(contentsOf: root.appending(path: path), encoding: .utf8)
}

/// All that `serve` may hold at once, by its parts. A part that code bounds is computed from that bound. The others were measured, as the
/// growth of the process's resident memory past what it had idle, with a release build on Linux and 24 processors, whose threads each
/// have a heap of their own: a small box's are fewer.
private struct MemorySum {
  struct Part {
    var name: String
    var bytes: Int
    var how: String
  }

  /// The symbol files of the one report that is read, or the one upload, with what is made of them.
  static let reading = Part(
    name: "one reading of symbol files", bytes: maxBytes,
    how: "maxBytes, by the budget's count: a native file of 83 MB grew the process by 414 MiB")

  /// Its body is decoded before it has a turn, and then its lookups are made beside the files.
  static let report = Part(
    name: "the report that the worker reads",
    bytes: max(
      batchLimitBytes * bytesPerJSONByteDecoded, baseBytes + bytesOfOneText * batchLimitBytes),
    how: "a body of batchLimitBytes as JSONDecoder holds it, or that body and baseBytes")

  static let payload = Part(
    name: "one MetricKit payload that ingest decodes",
    bytes: batchLimitBytes * bytesPerJSONByteDecoded,
    how: "batchLimitBytes by bytesPerJSONByteDecoded: one of 4.3 MB grew the process by 67 MiB")

  static let bodies = Part(
    name: "the bodies of every share",
    bytes: bytesOfTheSmallestRecords * (appBytesHeld + keyedBytesHeld) + oldFormatBytesHeld,
    how: "the shares by the comment on appBytesHeld: 18 full batches at once grew it by 225 MiB")

  static let idle = Part(name: "the idle process", bytes: 48 << 20, how: "43 MiB measured")

  static let connections = Part(
    name: "the connections", bytes: 32 << 20, how: "23 MiB measured, of 760 that each had an answer"
  )

  static let calls = Part(
    name: "the calls that are no large body", bytes: 32 << 20,
    how:
      "20 MiB measured of 64 callers' small batches with keys of apps and of servers, 26 of /v1/batches, 6 of agents' calls"
  )

  static let passes = Part(
    name: "the daily pass and SQLite's caches", bytes: 16 << 20,
    how: "0 MiB measured of a sweep of 368,000 runs, and 2 MiB a connection of the store's five")

  static let heaps = Part(
    name: "what the heaps keep of what was freed", bytes: 144 << 20,
    how: "130 MiB measured after 28 full batches with no reading after them, which gives it back")

  static let all = [
    reading, report, payload, bodies, idle, connections, calls, passes, heaps,
  ]

  static let total = all.reduce(0) { $0 + $1.bytes }

  // by the comment on `appBytesHeld`
  static let bytesOfTheSmallestRecords = 11
  private static let bytesOfOneText = 3
}

/// What the kernel counts to the unit beside the process: its sockets' buffers, of which 500 bodies that came at once had 9 MiB, its
/// page tables, 1 MiB, and what it holds of files, which it gives back before it ends a process.
private let kernelsPart = 64 << 20

/// The value of the unit's one line `name=`, in bytes.
private func bytes(of name: String, in unit: String) throws -> Int {
  let lines = unit.split(separator: "\n").filter { $0.hasPrefix("\(name)=") }
  try #require(lines.count == 1, "\(lines)")
  let value = lines[0].dropFirst(name.count + 1)
  try #require(value.last == "M", "\(value) is not in mebibytes")
  return try #require(Int(value.dropLast())) << 20
}

@Test func whatServeMayHoldFitsTheMemoryThatTheRunbookAsks() throws {
  let most = try bytes(of: "MemoryMax", in: try text("deploy/vigil.service"))
  for part in MemorySum.all { print("\(part.bytes >> 20) MiB: \(part.name) (\(part.how))") }
  print(
    "\(MemorySum.total >> 20) MiB in all, and \(kernelsPart >> 20) for the kernel, of MemoryMax=\(most >> 20)M"
  )
  #expect(MemorySum.total + kernelsPart <= most)
  // the box holds the unit at its bound, and a command of vigil-admin's beside it
  #expect(try text("RUNBOOK.md").contains("\nMemory: 2 GiB available for vigil"))
  #expect(most < 2 << 30)
}

#if os(Linux)
  // macOS tells no one the memory of a process that still runs, and gives freed pages back by itself

  private let mebibyte = 1 << 20

  /// An R8 mapping of `size` bytes at the most: classes of long names, which a build of the tests reads in seconds.
  private func mapping(_ id: String, atMost size: Int) -> Data {
    let name = String(repeating: "N", count: 2_000)
    var text = "# compiler: R8\n# pg_map_id: \(id)\n"
    text.reserveCapacity(size)
    var number = 0
    while text.utf8.count + 2_100 <= size {
      text += "com.example.C\(number)\(name) -> c\(number):\n    1:4:void run():1:4 -> a\n"
      number += 1
    }
    return Data(text.utf8)
  }

  /// A native file with the build id of `byte` in place of the one that every crafted file has.
  private func native(_ file: [UInt8], buildID byte: UInt8) throws -> Data {
    var file = Data(file)
    let id = try #require(file.range(of: Data(repeating: 0xeb, count: 20), options: .backwards))
    file.replaceSubrange(id, with: Data(repeating: byte, count: 20))
    return file
  }

  private func hex(_ byte: UInt8) -> String {
    String(repeating: String(byte, radix: 16), count: 20)
  }

  /// One frame of a class of the mapping `id`.
  private func javaCrash(_ id: String, pid: Int) -> API.AndroidExit {
    exit(reason: 4, pid: pid, javaStackTrace: "java.lang.Error: x\n\tat c1.a(r8-map-id-\(id):1)\n")
  }

  private func exit(
    reason: Int, pid: Int, trace: [UInt8]? = nil, javaStackTrace: String? = nil
  ) -> API.AndroidExit {
    API.AndroidExit(
      reason: reason, status: 0, importance: 100, pssKB: 0, rssKB: 0, at: at(runStartMilliseconds),
      processName: "app.shop", pid: pid, traceBase64: trace.map { Data($0).base64EncodedString() },
      javaStackTrace: javaStackTrace)
  }

  /// How many of the full batches come at once.
  private let batchesAtOnce = 2

  /// How much more than it had idle the process may hold once all is read. It held 15 MiB more, 59 with no `giveBackFreedMemory` and
  /// 124 with no `keepLittleFreedMemory`.
  private let staysAtTheMost = 32 << 20

  /// The largest files with uploads as large beside them, then many ordinary ones and their crashes, full batches among them all: the
  /// process holds no more at any time than one reading and the batches, and once all is read what they held is given back. One of
  /// the largest is a native file that passes `maxBytes` with what is made of it: its crash can be read, without names, and the journal says why.
  @Test func readingsAndBatchesTogetherStayWithinTheSumAndGiveTheirMemoryBack() async throws {
    let limitID = String(repeating: "a1", count: 32)
    let atTheLimit = mapping(limitID, atMost: symbolFileLimitBytes)
    // its three strings are of no UTF-8, and hold three times their bytes each
    let swelling = try native(
      Crafted.elfOriginsWithStringsOfNoUTF8(length: 50 * mebibyte), buildID: 0xc1)
    let ordinary = (0..<4).map { number in
      let id = String(repeating: "b\(number)", count: 32)
      return (id: id, file: mapping(id, atMost: 4 * mebibyte))
    }
    let batch = try appBatch((0..<20_000).map { appRun(start: runStartMilliseconds + Int64($0)) })
    #expect((batchLimitBytes / 2...batchLimitBytes).contains(batch.count))
    try await withServer { server in
      let key = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      try await waitForTheStartPasses(server)
      let idle = try server.residentMemory()
      func upload(_ file: Data) async throws {
        let answer = try await uploadSymbolFile(server, ci: ci, project: "shop", file)
        #expect(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
      }
      func crash(_ exit: API.AndroidExit) async throws {
        #expect(
          try await sendAppBatch(server, key: key, appBatch([appExit(exit)])).status == 200)
      }
      try await upload(atTheLimit)
      try await upload(swelling)
      let isAllRead = Mutex(false)
      try await withThrowingTaskGroup(of: Void.self) { batches in
        for _ in 0..<batchesAtOnce {
          batches.addTask {
            // the same one again: it is decoded whole, and found stored
            while !isAllRead.withLock({ $0 }) {
              let answer = try await sendAppBatch(server, key: key, batch)
              #expect(answer.status == 200)
            }
          }
        }
        batches.addTask {
          defer { isAllRead.withLock { $0 = true } }
          try await crash(
            exit(reason: 5, pid: 1, trace: Crafted.tombstone(at: [0x10], buildID: hex(0xc1))))
          try await crash(javaCrash(limitID, pid: 2))
          try await withThrowingTaskGroup(of: Void.self) { uploads in
            for _ in 0..<4 { uploads.addTask { try await upload(atTheLimit) } }
            try await uploads.waitForAll()
          }
          for round in 0..<6 {
            for (number, one) in ordinary.enumerated() {
              async let uploaded: Void = upload(one.file)
              try await crash(javaCrash(one.id, pid: 10 * round + number + 10))
              try await uploaded
            }
          }
          try await waitForTheWorker(server)
        }
        try await batches.waitForAll()
      }
      let peak = try server.peakMemory()
      // it grew by 437 MiB, and by 807 where the readings took no turns
      let mayHold =
        MemorySum.reading.bytes + batchesAtOnce * MemorySum.bytesOfTheSmallestRecords
        * batchLimitBytes
      #expect(peak - idle < mayHold, "\(idle) then \(peak)")
      // a reading after the last batch
      try await upload(ordinary[0].file)
      let after = try server.residentMemory()
      print(
        "idle \(idle / mebibyte) MiB, at its most \(peak / mebibyte), once all was read \(after / mebibyte)"
      )
      #expect(after - idle < staysAtTheMost, "\(idle) then \(after)")

      let said = try server.journal().filter { $0.contains(#""msg":"worker: symbolicated""#) }
      let lineOfTheSwelling = said.first { $0.contains(hex(0xc1)) }
      let ofTheSwelling = try #require(lineOfTheSwelling, "\(said)")
      #expect(ofTheSwelling.contains(#""outcome":"crash""#), "\(ofTheSwelling)")
      #expect(ofTheSwelling.contains(#""named":0,"#), "\(ofTheSwelling)")
      #expect(
        ofTheSwelling.contains(
          "past its budget: this file's \(swelling.count) bytes and what is made of them pass the \(maxBytes) bytes"
        ),
        "\(ofTheSwelling)")
      let named = said.count { $0.contains(#""named":1,"#) }
      #expect(named > 1, "\(said)")
    }
  }
#endif
