// Run from the repository's root with each target the server takes from another package as `<target>=<package folder>`,
// whose manifest this reads, as it does server/'s, with `swift package dump-package`: prints each finding of GateChecks
// over the server's manifest, the server's targets and those, each target's files checked against its own package's
// manifest, and the repository's files as git lists them, then how much it read, and exits 1 when there is a finding, and
// 2 where it could not read what it checks.
import Foundation
import GateChecks
import ProcessRunner

let manifestPath = "server/Package.swift"

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("RunGateChecks: \(message)\n".utf8))
  exit(2)
}

let manifest: Manifest
do {
  manifest = try JSONDecoder().decode(
    Manifest.self,
    from: Data(try answer(["swift", "package", "--package-path", "server", "dump-package"]).utf8))
} catch {
  fail("cannot read the manifest of server by swift package dump-package: \(error)")
}

if manifest.dependencies.isEmpty {
  fail("server/Package.swift names no package: the check of the server's packages reads none")
}

/// The findings over the repository's files, and how many files were read.
func checkRepository() async -> (filesRead: Int, findings: [Finding]) {
  do {
    let files = try repositoryFiles(in: ".")
    return (files.count, await check(files))
  } catch {
    fail("\(error)")
  }
}

async let repository = checkRepository()

/// A folder of a target's sources, with the manifest of the package that declares the target and that manifest's path.
struct TargetFolder {
  var target: String
  var folder: String
  var isTest: Bool
  var manifest: Manifest
  var manifestPath: String
}

var folders = manifest.targets.filter { $0.type != .system }.map {
  TargetFolder(
    target: $0.name, folder: "server/\($0.folder)", isTest: $0.type == .test, manifest: manifest,
    manifestPath: manifestPath)
}
// read once for each package the arguments name
var otherManifests: [(package: String, manifest: Manifest)] = []
for argument in CommandLine.arguments.dropFirst() {
  let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
  guard parts.count == 2 else { fail("\(argument) is not <target>=<package folder>") }
  let (name, package) = (parts[0], parts[1])
  if !otherManifests.contains(where: { $0.package == package }) {
    do {
      let dump = try answer(["swift", "package", "--package-path", package, "dump-package"])
      otherManifests.append(
        (package, try JSONDecoder().decode(Manifest.self, from: Data(dump.utf8))))
    } catch {
      fail("cannot read the manifest of \(package) by swift package dump-package: \(error)")
    }
  }
  guard let other = otherManifests.first(where: { $0.package == package })?.manifest,
    let target = other.targets.first(where: { $0.name == name })
  else {
    fail("\(package)/Package.swift declares no target \(name): correct the argument \(argument)")
  }
  folders.append(
    TargetFolder(
      target: name, folder: "\(package)/\(target.folder)", isTest: target.type == .test,
      manifest: other, manifestPath: "\(package)/Package.swift"))
}

var files: [(file: SourceFile, folder: TargetFolder)] = []
for folder in folders {
  let names: [String]
  do {
    // throws where the folder, or one in it, cannot be read, as an enumerator by path does not
    names = try FileManager.default.subpathsOfDirectory(atPath: folder.folder)
  } catch {
    fail("cannot read the folder \(folder.folder) of the target \(folder.target): \(error)")
  }
  for name in names where name.hasSuffix(".swift") {
    let path = "\(folder.folder)/\(name)"
    do {
      let text = try String(contentsOfFile: path, encoding: .utf8)
      files.append(
        (SourceFile(path: path, target: folder.target, isTest: folder.isTest, text: text), folder))
    } catch {
      fail("cannot read \(path): \(error)")
    }
  }
}
files.sort { $0.file.path < $1.file.path }

// side by side: one after another the files took 2.3 s of the gate, side by side 0.6 s
let perFile = await withTaskGroup(of: (Int, [Finding]).self) { group in
  for (index, (file, folder)) in files.enumerated() {
    group.addTask { (index, check(file, in: folder.manifest, at: folder.manifestPath)) }
  }
  var perFile = [[Finding]](repeating: [], count: files.count)
  for await (index, findings) in group {
    perFile[index] = findings
  }
  return perFile
}
let findings =
  check(manifest, path: manifestPath) + perFile.flatMap { $0 } + (await repository.findings)
for finding in findings {
  print(finding)
}
print(
  "RunGateChecks: read \(await repository.filesRead) files of the repository and \(folders.count) targets, "
    + "findings: \(findings.count)")
if !findings.isEmpty {
  exit(1)
}
