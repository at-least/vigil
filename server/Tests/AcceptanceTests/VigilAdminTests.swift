import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

// deploy/vigil-admin with a systemctl that answers what the test says of the unit, and a systemd-run that prints what it is given.

/// What `systemctl show` answers of a unit as deploy/vigil.service is, but for the memory's bounds and the like, which `changed` has.
private func given(_ changed: [String: String]) throws -> [String] {
  let folder = FileManager.default.temporaryDirectory.appending(
    path: "vigil-admin-\(UUID().uuidString)")
  let programs = folder.appending(path: "bin")
  try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  let properties = [
    "User": "vigil", "Group": "vigil", "StateDirectory": "vigil", "StateDirectoryMode": "0750",
    "EnvironmentFiles": "/etc/vigil/vigil.env (ignore_errors=no)",
    "ExecStart": "{ path=/opt/vigil/bin/vigil ; argv[]=/opt/vigil/bin/vigil serve ; }",
  ].merging(changed) { $1 }
  for (name, value) in properties {
    try Data("\(value)\n".utf8).write(to: folder.appending(path: name))
  }
  for (name, script) in [
    // systemctl show --property=<name> --value <unit>
    ("systemctl", #"exec cat "$(dirname "$0")/../${2#--property=}""#),
    ("systemd-run", #"printf '%s\n' "$@""#),
  ] {
    let program = programs.appending(path: name)
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: program)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
  }
  let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
  return try command(
    ["sh", checkout.appending(path: "deploy/vigil-admin").path, "key", "list", "shop"],
    environment: ["PATH": "\(programs.path):\(path)"]
  ).split(separator: "\n").map(String.init)
}

/// Each command has the bounds of memory that systemd holds of the unit, a drop-in's in the place of the unit's own.
@Test func aCommandOnTheBoxHasTheUnitsBoundsOfMemory() throws {
  let given = try given(["MemoryMax": "1610612736", "MemorySwapMax": "0", "OOMScoreAdjust": "500"])
  for bound in ["MemoryMax=1610612736", "MemorySwapMax=0", "OOMScoreAdjust=500"] {
    #expect(given.contains(bound), "\(given)")
  }
  #expect(given.suffix(4) == ["/opt/vigil/bin/vigil", "key", "list", "shop"], "\(given)")
}

/// A bound that the unit does not set, as systemd says it, is given as nothing: the command has then systemd's own default.
@Test func aBoundOfMemoryThatTheUnitDoesNotSetIsNotGiven() throws {
  let given = try given([
    "MemoryMax": "infinity", "MemorySwapMax": "infinity", "OOMScoreAdjust": "0",
  ])
  #expect(
    !given.contains { $0.hasPrefix("Memory") || $0.hasPrefix("OOM") || $0.isEmpty }, "\(given)")
  #expect(given.suffix(4) == ["/opt/vigil/bin/vigil", "key", "list", "shop"], "\(given)")
}
