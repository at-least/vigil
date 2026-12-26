import SwiftParser
import SwiftSyntax

private let thisFile = "checks/Sources/GateChecks/SharedValues.swift"

/// One value two files must both write, as neither can read the other's: two languages, two build files, a script.
struct SharedValue: Sendable {
  var what: String
  /// What goes wrong when one of them changes alone.
  var why: String
  var places: [Place]

  struct Place: Sendable {
    var path: String
    var written: Written
    /// What to write where the file holds none, given the value another place holds: nil where only a value that moved
    /// leaves it without.
    var whenAbsent: (@Sendable (String) -> String)?
  }

  enum Written: Sendable {
    /// `const val NAME = …` in Kotlin, `let name = …` in Swift: a string, or a product of numbers, shifts and other
    /// such constants of the file. The value times `unit` is compared, so milliseconds and seconds can be.
    case constant(String, unit: Int)
    /// The one group of a regex, at every place it matches in the file.
    case text(String)
    /// The names of the cases of the Swift enum of the name, sorted.
    case enumCases(String)
  }
}

private func constant(_ path: String, _ name: String, unit: Int = 1) -> SharedValue.Place {
  SharedValue.Place(path: path, written: .constant(name, unit: unit))
}

private func text(_ path: String, _ pattern: String) -> SharedValue.Place {
  SharedValue.Place(path: path, written: .text(pattern))
}

private let kotlin = kotlinSDKFolder + "java/vigil/sdk/"
private let swift = swiftSDKFolder
/// The servers' SDK, which keeps to the apps' bounds: its own are in this file.
private let serverSDK = serverSDKFolder + "Limits.swift"
private let domain = "server/Sources/Domain/"

private let oneSDK =
  "the SDKs do one thing on every platform, and what is written of one (server/SPEC.md 5.1) is read as true of "
  + "the others"

/// The server's bounds of a caller's text.
private let bounds = "server/Sources/Ingest/TextBounds.swift"
private func bothSDKs(
  _ what: String, _ kotlinPlace: SharedValue.Place, _ swiftPlace: SharedValue.Place
) -> SharedValue {
  SharedValue(what: what, why: oneSDK, places: [kotlinPlace, swiftPlace])
}

/// The most of a text, in the server and in each SDK.
private func bound(_ what: String, _ kotlinPlace: SharedValue.Place, _ name: String) -> SharedValue
{
  SharedValue(
    what: what,
    why:
      "ingest cuts what an SDK sends past the server's number, and an SDK that cuts at less than another loses what is taken",
    places: [
      kotlinPlace, constant(swift + "Operations.swift", name), constant(serverSDK, name),
      constant(bounds, name),
    ])
}

/// Of the apps' SDKs and the servers'.
private func everySDK(
  _ what: String, _ kotlinPlace: SharedValue.Place, _ swiftPlace: SharedValue.Place,
  _ serverPlace: SharedValue.Place
) -> SharedValue {
  SharedValue(what: what, why: oneSDK, places: [kotlinPlace, swiftPlace, serverPlace])
}

/// A constant of vigil's `isName`, which the servers' SDK has too, as it takes none of vigil's code.
private func serversName(_ what: String, _ name: String) -> SharedValue {
  SharedValue(
    what: what,
    why:
      "the servers' SDK would start with a name vigil refuses every batch of, or refuse one vigil takes",
    places: [constant(domain + "Text.swift", name), constant(serverSDK, name)])
}

/// What DESIGN.md tells a server's builder to have, which the root's package asks for.
private func toldToServers(_ what: String, root: String, design: String) -> SharedValue {
  SharedValue(
    what: what,
    why:
      "DESIGN.md repeats the version the root Package.swift asks for, and SwiftPM refuses a server set up with a lower "
      + "one",
    places: [text(SwiftSDKManifest.root.path, root), text("DESIGN.md", design)])
}

/// A package the servers' SDK and the server both take, by the last part of its URL: the SDK in its own package and in
/// the root's, which a server takes it by.
func sdkFloor(_ package: String) -> SharedValue {
  let floors = [SwiftSDKManifest.servers.path, SwiftSDKManifest.root.path].map { path in
    SharedValue.Place(
      path: path, written: .text(#"/\#(package)\.git", from: "([\d.]+)""#),
      whenAbsent: { version in
        "asks for no \(package) by a floor: write `from: \"\(version)\"` there, the version server/Package.swift pins. An "
          + "`exact:` refuses every server that has another version, and any other range is no floor the server's "
          + "acceptance tests ran the SDK on"
      })
  }
  return SharedValue(
    what: "the oldest \(package) the servers' SDK takes",
    why:
      "the server's acceptance tests run the SDK on the version server/Package.swift pins, so another floor is a "
      + "version nothing ran it on",
    places: [text("server/Package.swift", #"/\#(package)\.git", exact: "([\d.]+)""#)] + floors)
}

/// The least of the rates as the comment of a call's `rate` says them.
private let rateInAComment = #"^\s*///.* from ([\d.]+) \(one in a"#
private let ndk = #"ndk(?:Version = '|=|/|;)([\d.]+)"#
private let dockerfile = "one-gate.Dockerfile"

/// Every value written in more than one place that no compiler compares.
let sharedValues: [SharedValue] =
  [
    SharedValue(
      what: "the most bytes of a batch",
      why: "a batch between the two is refused and its lines are lost",
      places: [
        constant(kotlin + "BatchQueue.kt", "BATCH_LIMIT_BYTES"),
        constant("sdk/swift/Sources/VigilWire/JSON.swift", "batchLimitBytes"),
        constant(serverSDK, "batchLimitBytes"),
      ]),
    SharedValue(
      what: "how long a replaced rate is taken",
      why: "an SDK that samples by older settings sends batches ingest refuses",
      places: [
        constant(swift + "Sampling.swift", "rateHeldFor", unit: 1_000_000),
        constant(serverSDK, "rateHeldFor", unit: 1_000_000),
        constant(domain + "Service.swift", "rateHeldFor"),
      ]),
    SharedValue(
      what: "the least rate a service samples at",
      why:
        "whoever writes an SDK reads the rates there are in the comment of `rate`, and vigil refuses one under its own least",
      places: [
        text(domain + "Service.swift", #"static let least = ([\d.]+)"#),
        text("sdk/swift/Schema/v1/Batches.swift", rateInAComment),
        text("sdk/swift/Schema/server-v1/Batches.swift", rateInAComment),
      ]),
    SharedValue(
      what: "the frames of a logged error's JVM site",
      why: "ingest cuts or refuses the frames an SDK sends past its own number",
      places: [
        constant(kotlin + "Vigil.kt", "MAX_SITE_FRAMES"),
        constant("server/Sources/Reports/LoggedError.swift", "maxSiteFrames"),
      ]),
    SharedValue(
      what: "the Kotlin SDK's package",
      why:
        "grouping drops the SDK's own frames by it, so a logged error's group would be the SDK's",
      places: [
        text("sdk/android/build.gradle", #"namespace '([\w.]+)'"#),
        text("server/Sources/Grouping/Grouping.swift", #"let kotlinSDKPackage = "([\w.]+)\.""#),
      ]),
    SharedValue(
      what: "the most characters of a service's name",
      why:
        "the servers' SDK would start with a name vigil refuses every batch of, or refuse one vigil takes",
      places: [
        constant(domain + "Text.swift", "maxNameLength"), constant(serverSDK, "maxNameLength"),
      ]),
    SharedValue(
      what: "the name of the operations past those that are told apart",
      why:
        "vigil would take the servers' SDK's count of the rest as an operation of that name, and judge it",
      places: [
        constant(domain + "Operations.swift", "otherOperations"),
        constant(serverSDK, "otherOperations"),
      ]),
    serversName("what a service's name begins with", "nameFirst"),
    serversName("what follows in a service's name", "nameRest"),
    SharedValue(
      what: "the apps' services",
      why:
        "the servers' SDK would start under an app's name, and vigil refuse every batch of it, or refuse a name that is "
        + "no app's",
      places: [
        SharedValue.Place(path: domain + "Service.swift", written: .enumCases("AppPlatform")),
        SharedValue.Place(
          path: serverSDKFolder + "Vigil.swift", written: .enumCases("AppPlatform")),
      ]),
    SharedValue(
      what: "the age of settings past which an SDK asks again",
      why: oneSDK,
      places: [
        constant(swift + "Sampling.swift", "maxAge", unit: 1_000),
        constant(serverSDK, "settingsMaxAge", unit: 1_000),
      ]),
    bound(
      "the bytes of a line's message", constant(kotlin + "Recorder.kt", "MAX_MESSAGE_BYTES"),
      "maxMessageBytes"),
    bound(
      "the attributes a line or an operation keeps",
      constant(kotlin + "Operations.kt", "MAX_ATTRIBUTES"), "maxAttributes"),
    bound(
      "the bytes of an operation's name or an attribute's key",
      constant(kotlin + "Operations.kt", "MAX_NAME_BYTES"), "maxNameBytes"),
    bound(
      "the bytes of an attribute's value or a failure's reason",
      constant(kotlin + "Operations.kt", "MAX_VALUE_BYTES"), "maxValueBytes"),
    SharedValue(
      what: "the bytes of a crash's Java stack",
      why:
        "ingest cuts what the SDK sends past the server's number, and the causes there, the root among them, are lost",
      places: [
        constant(kotlin + "JavaStack.kt", "MAX_STACK_BYTES"),
        constant(domain + "Report.swift", "maxStackBytes"),
      ]),
    SharedValue(
      what: "the causes of one exception",
      why:
        "a cause that vigil reads no more of would take the room of the others' frames in a stack that the SDK cuts, or one it reads would not be sent",
      places: [
        constant(kotlin + "JavaStack.kt", "MAX_CAUSES"),
        constant("server/Sources/Reports/JavaStack.swift", "maxCauses"),
      ]),
    SharedValue(
      what:
        "the bytes of an app's version, of an iOS app's build, and of a server's version and host",
      why: "an SDK would start with one vigil refuses every batch of, or refuse one vigil takes",
      places: [
        constant(swift + "Operations.swift", "maxReleaseTextBytes"),
        constant(kotlin + "Vigil.kt", "MAX_RELEASE_TEXT_BYTES"),
        constant(serverSDK, "maxSetUpBytes"), constant(bounds, "maxReleaseTextBytes"),
      ]),
    SharedValue(
      what: "the records of an app's batch",
      why: "ingest leaves the errors past its own number out, and they are lost",
      places: [
        constant(kotlin + "BatchQueue.kt", "MAX_RECORDS_PER_BATCH"),
        constant("server/Sources/Ingest/Plan.swift", "maxReportsPerBatch"),
      ]),
    SharedValue(
      what: "the age past which nothing is taken",
      why:
        "an SDK would send a batch that ingest takes nothing of, or delete one that it takes",
      places: [
        constant(kotlin + "BatchQueue.kt", "OLDEST_TAKEN_MS", unit: 1_000),
        constant(domain + "Runs.swift", "oldestRecordTaken"),
      ]),
    SharedValue(
      what: "the lines before a problem of an app's",
      why: "ingest leaves out the lines that an SDK sends past the server's number",
      places: [
        constant(kotlin + "Ring.kt", "LINES_BEFORE"),
        constant("server/Sources/Ingest/TimedBatch.swift", "maxLinesBeforeOfApp"),
      ]),
    SharedValue(
      what: "the lines a problem outside the sample is sent with",
      why: oneSDK,
      places: [
        constant(swift + "LogQueue.swift", "contextLines"), constant(serverSDK, "contextLines"),
      ]),
    bothSDKs(
      "the batches at their limit that a device keeps",
      text(kotlin + "BatchQueue.kt", #"QUEUE_LIMIT_BYTES = (\d+) \* BATCH_LIMIT_BYTES"#),
      text(swift + "LogQueue.swift", #"queueLimitBytes = (\d+) \* batchLimitBytes"#)),
    bothSDKs(
      "the tick",
      constant(kotlin + "Recorder.kt", "TICK_SECONDS"),
      constant(swift + "Recorder.swift", "tickInterval")),
    bothSDKs(
      "the operations running at once",
      constant(kotlin + "Recorder.kt", "MAX_RUNNING_OPERATIONS"),
      constant(swift + "Recorder.swift", "maxRunningOperations")),
    bothSDKs(
      "the bytes of the app's calls that wait for the disk",
      constant(kotlin + "Recorder.kt", "MAX_WAITING_BYTES"),
      constant(swift + "Recorder.swift", "maxWaitingBytes")),
    bothSDKs(
      "the bytes a call that waits counts beside its texts",
      constant(kotlin + "Recorder.kt", "CALL_BYTES"),
      constant(swift + "Recorder.swift", "callBytes")),
    bothSDKs(
      "the longest wait after a failed send",
      constant(kotlin + "Recorder.kt", "MAX_BACKOFF_MS"),
      constant(swift + "Recorder.swift", "maxBackoff", unit: 1_000)),
    bothSDKs(
      "how long a call may take", constant(kotlin + "Sender.kt", "CALL_TIMEOUT_MS"),
      constant(swift + "Sender.swift", "callTimeout", unit: 1_000)),
    bothSDKs(
      "the doublings of the wait after a failed send",
      constant(kotlin + "Recorder.kt", "BACKOFF_STEPS"),
      constant(swift + "Recorder.swift", "backoffSteps")),
    everySDK(
      "the bytes of a refusal's reason in a line",
      constant(kotlin + "Sender.kt", "MAX_REASON_BYTES"),
      constant(swift + "Sender.swift", "maxReasonBytes"),
      constant(serverSDK, "maxReasonBytes")),
    bothSDKs(
      "the bytes that are read of an answer", constant(kotlin + "Sender.kt", "MAX_ANSWER_BYTES"),
      constant(swift + "Sender.swift", "maxAnswerBytes")),
    SharedValue(
      what: "the platforms of the Swift SDK",
      why:
        "an app takes the root package and the gate builds the SDK's own, so one could need a system the other does "
        + "not say",
      places: [
        text("Package.swift", #"platforms: \[(.+)\],"#),
        text("sdk/swift/Package.swift", #"platforms: \[(.+)\],"#),
      ]),
    SharedValue(
      what: "the Android Gradle plugin's version",
      why:
        "the end-to-end app builds the SDK as a module of its own build, so the gate would test the SDK on another "
        + "plugin than an app's source dependency takes",
      places: [
        text("sdk/android/settings.gradle", #"id 'com\.android\.library' version '([\d.]+)'"#),
        text("sdk/android/settings.gradle", #"the Kotlin AGP ([\d.]+) compiles with"#),
        text("sdk/android/build.gradle", #"with AGP ([\d.]+),"#),
        text("e2e/android/build.gradle", #"id 'com\.android\.application' version '([\d.]+)'"#),
        text("e2e/android/build.gradle", #"the Kotlin AGP ([\d.]+) compiles with"#),
      ]),
    SharedValue(
      what: "the Kotlin serialization plugin's version",
      why: "it must be the Kotlin the Android Gradle plugin compiles with, in both builds",
      places: [
        text("sdk/android/settings.gradle", #"kotlin\.plugin\.serialization' version '([\d.]+)'"#),
        text("e2e/android/build.gradle", #"kotlin\.plugin\.serialization' version '([\d.]+)'"#),
      ]),
    SharedValue(
      what: "Gradle's version",
      why: "the end-to-end app would build the SDK with another Gradle than the SDK's own tests",
      places: [
        text("sdk/android/gradle/wrapper/gradle-wrapper.properties", #"/gradle-([\d.]+)-"#),
        text("sdk/android/build.gradle", #", Gradle ([\d.]+) "#),
        text("e2e/android/gradle/wrapper/gradle-wrapper.properties", #"/gradle-([\d.]+)-"#),
      ]),
    SharedValue(
      what: "the Android API level compiled against",
      why:
        "the end-to-end app would not show what the SDK's own level warns of, and the gate's container would fetch the "
        + "level it has not at each run",
      places: [
        text("sdk/android/build.gradle", #"compileSdk = (\d+)"#),
        text("e2e/android/app/build.gradle", #"compileSdk = (\d+)"#),
        text(dockerfile, #"platforms;android-(\d+)\."#),
        text(dockerfile, #"compileSdk (\d+)"#),
      ]),
    SharedValue(
      what: "the oldest Android the SDK runs on",
      why: "the end-to-end app's build would not refuse what the SDK's oldest Android lacks",
      places: [
        text("sdk/android/build.gradle", #"minSdk (\d+)"#),
        text("e2e/android/app/build.gradle", #"minSdk (\d+)"#),
      ]),
    SharedValue(
      what: "the Android NDK's version",
      why:
        "the fixtures and the answers recorded of them are one NDK's, and a second one has to be installed for one "
        + "script",
      places: [
        text("e2e/android/app/build.gradle", ndk),
        text(dockerfile, ndk),
        text("server/testdata/debuginfo/record-llvm-symbolizer.sh", ndk),
        text("server/testdata/debuginfo/src/names/build-ndk.sh", ndk),
        text("server/testdata/debuginfo/src/shapes/build-ndk.sh", ndk),
      ]),
    SharedValue(
      what: "the umask of what vigil creates",
      why:
        "the admin commands run outside the unit, so a file the one makes could be read by more accounts than the "
        + "other's",
      places: [
        text("deploy/vigil.service", #"^UMask=0*(\d+)"#),
        text("server/Sources/vigil/Main.swift", #"umask\(0o0*(\d+)\)"#),
      ]),
    SharedValue(
      what: "the exit status of a start that found no database",
      why:
        "systemd would start vigil again at a path whose database was lost, and that start could open what is there as "
        + "if nothing was",
      places: [
        text("deploy/vigil.service", #"^RestartPreventExitStatus=(\d+)$"#),
        text("server/Sources/vigil/Main.swift", #"let noDatabaseExitStatus: Int32 = (\d+)"#),
      ]),
    SharedValue(
      what: "the tag of swiftlang/swift the demangler's test names are taken from",
      why:
        "the notice beside the recorded names says where they come from as THIRD_PARTY_NOTICES.md does",
      places: [
        text("THIRD_PARTY_NOTICES.md", #"\| (swift-[\d.]+-RELEASE) \("#),
        text("server/testdata/swiftdemangle/NOTICE", #"at tag (swift-[\d.]+-RELEASE)"#),
      ]),
    SharedValue(
      what: "the commit of getsentry/symbolic the guards and the names are taken from",
      why:
        "the notice beside the recorded names says where they come from as THIRD_PARTY_NOTICES.md does",
      places: [
        text("THIRD_PARTY_NOTICES.md", #"symbolic-demangle.* \| ([0-9a-f]{40}) \|"#),
        text("server/testdata/swiftdemangle/NOTICE", #"^([0-9a-f]{40}) \(MIT\)"#),
      ]),
    SharedValue(
      what: "the threshold of a launch or a process whose service's settings are not known",
      why:
        "such a one would send as logged errors other lines than a service vigil just made asks for",
      places: [
        text("server/Sources/Domain/Service.swift", #"replacedRates: \[\], threshold: \.(\w+)"#),
        text(
          "sdk/swift/Sources/VigilSDK/Sampling.swift",
          #"sampled: false, rate: 1, threshold: \.(\w+)"#
        ),
        text(serverSDKFolder + "Recording.swift", #"settings\?\.threshold \?\? \.(\w+)"#),
      ]),
    SharedValue(
      what: "the version of rust-proguard its ported files and test cases are taken from",
      why: "the notice beside the cases says where they come from as THIRD_PARTY_NOTICES.md does",
      places: [
        text("THIRD_PARTY_NOTICES.md", #"rust-proguard (\d[\d.]+\d) holds"#),
        text("THIRD_PARTY_NOTICES.md", #"`tests/` \| (\d[\d.]+\d) \|"#),
        text("server/testdata/retrace/README.md", #"rust-proguard (\d[\d.]+\d)'s tests"#),
      ]),
    SharedValue(
      what: "the simulator the iOS end-to-end test runs in",
      why: "the command the test prints would run it on another device than the gate does",
      places: [
        text("one-gate.json", #""simulator": "([^"]+)""#),
        text(
          "server/Tests/MacAcceptanceTests/IOSEndToEndTests.swift",
          #"one-gate simulator "([^"]+)" newest"#),
      ]),
  ]
  + [
    toldToServers(
      "the oldest macOS VigilServer is built for", root: #"\.macOS\(\.v(\d+)\)"#,
      design: #"\.macOS\(\.v(\d+)\)"#),
    toldToServers(
      "the oldest Swift the root's package is built by", root: #"swift-tools-version: ([\d.]+)"#,
      design: #"Swift ([\d.]+) or later"#),
  ]
  // each package the servers' SDK takes by its URL
  + serverSDKPackages.filter { $0.source.hasPrefix("https:") }.map { sdkFloor($0.name) }

/// A value written in two files is one value in both: nothing else compares them, and one changed alone fails no test.
func sharedValueChecks(_ files: [RepositoryFile]) -> [Finding] {
  sharedValueChecks(files, values: sharedValues) + sdkLines(files)
}

func sharedValueChecks(_ files: [RepositoryFile], values: [SharedValue]) -> [Finding] {
  var findings: [Finding] = []
  for value in values {
    var all: [(place: String, value: String)] = []
    let perPlace = value.places.map { place in
      files.first { $0.path == place.path }.map { read(place.written, in: $0.text) } ?? []
    }
    let known = perPlace.joined().first?.value
    for (place, found) in zip(value.places, perPlace) {
      let written =
        switch place.written {
        case .constant(let name, _): "constant \(name) of one value"
        case .text(let pattern): "text that matches \(pattern)"
        case .enumCases(let name): "enum \(name) with cases"
        }
      if found.isEmpty, let known, let whenAbsent = place.whenAbsent {
        findings.append(Finding(place: place.path, message: whenAbsent(known)))
      } else if found.isEmpty {
        findings.append(
          Finding(
            place: place.path,
            message:
              "holds no \(written), so \(value.what) is not compared: correct sharedValues in \(thisFile) if it moved"
          ))
      }
      all += found.map { ("\(place.path):\($0.line)", $0.value) }
    }
    if Set(all.map(\.value)).count > 1 {
      findings.append(
        Finding(
          place: all[0].place,
          message:
            "\(value.what) is not one value: "
            + all.map { "\($0.value) in \($0.place)" }.joined(separator: ", ")
            + ". Write one in each, as \(value.why)"))
    }
  }
  return findings
}

/// What the one group of `pattern`, a regex this package's tables write, holds at each place it matches.
func matches(of pattern: String, in line: some StringProtocol) -> [String] {
  let regex: Regex<(Substring, Substring)>
  do {
    regex = try Regex(pattern)
  } catch {
    fatalError("a table's pattern is no regex of one group: \(pattern): \(error)")
  }
  return String(line).matches(of: regex).map { String($0.output.1) }
}

private func read(_ written: SharedValue.Written, in text: String) -> [(
  line: Int, value: String
)] {
  switch written {
  case .text(let pattern):
    return numberedLines(text).flatMap { line in
      matches(of: pattern, in: line.text).map { (line.number, $0) }
    }
  case .enumCases(let name):
    let tree = Parser.parse(source: text)
    let cases = EnumCases(of: name, SourceLocationConverter(fileName: "", tree: tree))
    cases.walk(tree)
    return cases.found
  case .constant(let name, let unit):
    // a local of the same name whose value is no number or string is another thing
    let declared = declarations(of: name, in: text).compactMap {
      one -> (line: Int, value: String)? in
      if one.value.hasPrefix("\"") { return one }
      return number(one.value, in: text, depth: 0).map { (one.line, String($0 * unit)) }
    }
    // two that are: which is meant cannot be told
    return declared.count == 1 ? declared : []
  }
}

/// The cases of each enum of the name, wherever in the enum each stands, as one value.
private final class EnumCases: SyntaxVisitor {
  private let name: String
  private let converter: SourceLocationConverter
  var found: [(line: Int, value: String)] = []

  init(of name: String, _ converter: SourceLocationConverter) {
    self.name = name
    self.converter = converter
    super.init(viewMode: .sourceAccurate)
  }

  override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
    let cases = node.memberBlock.members.compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }
      .flatMap(\.elements).map(\.name.text)
    if node.name.text == name, !cases.isEmpty {
      found.append(
        (node.startLocation(converter: converter).line, cases.sorted().joined(separator: ", ")))
    }
    return .visitChildren
  }
}

private func declarations(of name: String, in text: String) -> [(line: Int, value: String)] {
  let declaration =
    #/\s*(?:(?:public|private|internal|fileprivate|static) )*(?:const val|let) (\w+)(?:: \w+)? = (.+)/#
  return numberedLines(text).compactMap { line in
    guard let match = line.text.wholeMatch(of: declaration), match.output.1 == name else {
      return nil
    }
    return (line.number, String(match.output.2))
  }
}

/// A product, or a shift, of whole numbers and of constants of the same file, as Kotlin and Swift write them, or a
/// `Duration` of so many seconds.
private func number(_ expression: String, in text: String, depth: Int) -> Int? {
  // a constant that names itself through others
  guard depth < 8 else { return nil }
  // a Duration of whole seconds
  if let seconds = expression.wholeMatch(of: #/\.seconds\((.+)\)/#) {
    return number(String(seconds.output.1), in: text, depth: depth + 1)
  }
  let shifted = expression.split(separator: #/ (?:shl|<<) /#)
  if shifted.count == 2 {
    guard let factor = number(String(shifted[0]), in: text, depth: depth + 1),
      let places = number(String(shifted[1]), in: text, depth: depth + 1)
    else { return nil }
    return factor << places
  }
  var product = 1
  for word in expression.split(separator: " * ") {
    let digits = word.replacing("_", with: "")
    if let literal = Int(digits.hasSuffix("L") ? String(digits.dropLast()) : String(digits)) {
      product *= literal
    } else {
      let declared = declarations(of: String(word), in: text)
      guard declared.count == 1,
        let value = number(declared[0].value, in: text, depth: depth + 1)
      else { return nil }
      product *= value
    }
  }
  return product
}

// MARK: - The SDKs' own lines

/// The lines that an SDK logs of itself and the other app's does not, each sorted, `*` for what it puts into one.
struct LinesOfOneSDK: Sendable {
  var android: [String] = []
  var ios: [String] = []
}

/// Android's SDK sends by `SendBatch` and the Swift one by `SendRecords` still (NEXT.md): these differ until it sends by
/// `SendBatch` too, and the lists are then empty.
private let linesOfOneSDK = LinesOfOneSDK(
  android: ["vigil.operation status=refused reason=empty_word"],
  ios: [
    "vigil.queue status=full dropped_lines=* dropped_payloads=* dropped_starts=*",
    "vigil.queue status=too_large dropped_lines=*",
    "vigil.queue status=too_large dropped_logged_error_message_bytes=*",
    "vigil.queue status=too_large dropped_operations=1",
    "vigil.queue status=too_large dropped_payload_bytes=*",
    "vigil.queue status=unreadable dropped_lines=*",
    "vigil.send status=refused reason=the file holds no batch this SDK reads",
    "vigil.settings status=refused reason=*",
  ])

/// Each `vigil.<what> status=…` line an SDK logs of itself is in the same words on both platforms, so one query reads
/// both: `*` stands for what either puts into it. A line of the servers' SDK is one of theirs, or one query would read
/// an app's trims and not a server's.
func sdkLines(_ files: [RepositoryFile]) -> [Finding] { sdkLines(files, alone: linesOfOneSDK) }

func sdkLines(_ files: [RepositoryFile], alone: LinesOfOneSDK) -> [Finding] {
  func lines(_ folder: String, _ end: String) -> Set<String> {
    Set(
      files.filter { $0.path.hasPrefix(folder) && $0.fileExtension == end }
        .flatMap { ownLines($0.text) })
  }
  let android = lines(kotlinSDKFolder, ".kt")
  let ios = lines(swiftSDKFolder, ".swift")
  if android.isEmpty || ios.isEmpty {
    return [
      Finding(
        place: "sdk",
        message:
          "holds \(android.count) `vigil.<what> status=` lines of Android's SDK and \(ios.count) of iOS's, so their "
          + "words are not compared: correct ownLines in \(thisFile) if they are written another way"
      )
    ]
  }
  let servers = lines(serverSDKFolder, ".swift")
  let apps = android.union(ios)
  var findings: [Finding] = []
  if servers.isEmpty || !servers.isSubset(of: apps) {
    findings.append(
      Finding(
        place: "sdk/swift-server",
        message:
          "logs \(servers.count) `vigil.<what> status=` lines of its own, of them \(servers.subtracting(apps).sorted()) "
          + "in no words of the apps' SDKs: write theirs, \(apps.sorted()), as one query reads every SDK's lines, or "
          + "correct ownLines in \(thisFile) if they are written another way"))
  }
  let androidOnly = android.subtracting(ios).sorted()
  let iosOnly = ios.subtracting(android).sorted()
  guard androidOnly != alone.android || iosOnly != alone.ios else { return findings }
  return findings + [
    Finding(
      place: "sdk",
      message:
        "Android's SDK alone logs \(androidOnly) and iOS's alone \(iosOnly), want \(alone.android) and \(alone.ios) "
        + "(linesOfOneSDK in \(thisFile)): write the same words on both, as one query reads both platforms' lines, and "
        + "take a line that both log out of linesOfOneSDK")
  ]
}

private func ownLines(_ text: String) -> [String] {
  // a literal, and those added to it on the lines that follow
  let literal = #/"vigil\.\w+ status=(?:[^"\\]|\\.)*"(?:\s*\+\s*"(?:[^"\\]|\\.)*")*/#
  return text.matches(of: literal).map { match in
    match.output.matches(of: #/"((?:[^"\\]|\\.)*)"/#).map { String($0.output.1) }.joined()
      .replacing(#/\\\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)|\$\{[^}]*\}|\$\w+/#, with: "*")
  }
}

// MARK: - A constant's value in a document

/// The documents that name the code's constants.
private let constantDocuments = ["server/SPEC.md", "RUNBOOK.md", "DESIGN.md", "README.md"]

/// Each `name` of `text` with a number written as its value, by where the pair begins. The path of the file that declares
/// the name may stand between, in parentheses of its own or before the value in the value's: `(server/Sources/A.swift)`.
private func valuesBesideNames(_ text: String) -> [(
  start: String.Index, name: String, value: String
)] {
  // `name` (10 s), `name` (about 30 days), `name` = 3, `name` is 7 days
  let after =
    #/`(\w+)`(?:\s+\([\w.\/\-]+\.[a-z]+\))?\s*(?:\((?:[\w.\/\-]+\.[a-z]+,)?|= |is )\s*(?:(?:about|at most|up to)\s+)?(\d(?:[\d,._]*\d)?)/#
  // `name`, 30 days
  let afterAComma =
    #/`(\w+)`(?:\s+\([\w.\/\-]+\.[a-z]+\))?,\s+(\d(?:[\d,._]*\d)?)\s+(?:ms|s|seconds|minutes|hours|days|bytes|KiB|MiB|GiB)\b/#
  // 50 findings (`name`), over 10 minutes, `name`; a status, or a system's or a format's version, is no value
  let before =
    #/(?:(\w+)\s+)?\b(\d(?:[\d,._]*\d)?)(?:\s+[A-Za-z][\w\-]*){0,6}(?:\s*\(|,\s+)`(\w+)`/#
  let versioned: Set<Substring> = [
    "answer", "answered", "answers", "status", "HTTP", "Android", "iOS", "Swift", "Java", "DWARF",
  ]
  // its 10 s `name`
  let unitBefore =
    #/\b(\d(?:[\d,._]*\d)?)\s+(?:ms|s|seconds|minutes|hours|days|bytes|KiB|MiB|GiB)\s+`(\w+)`/#
  // at most three open (`name`)
  let word =
    #/(?:at most|up to|first|last|past|over|after|than)\s+(two|three|four|five|six|seven|eight|nine|ten)(?:\s+[A-Za-z][\w\-]*){0,6}\s*\(`(\w+)`/#
  var found: [(start: String.Index, name: String, value: String)] = []
  for match in text.matches(of: after) {
    found.append((match.range.lowerBound, String(match.output.1), String(match.output.2)))
  }
  for match in text.matches(of: afterAComma) {
    found.append((match.range.lowerBound, String(match.output.1), String(match.output.2)))
  }
  for match in text.matches(of: before) where !versioned.contains(match.output.1 ?? "") {
    found.append((match.range.lowerBound, String(match.output.3), String(match.output.2)))
  }
  for match in text.matches(of: unitBefore) {
    found.append((match.range.lowerBound, String(match.output.2), String(match.output.1)))
  }
  for match in text.matches(of: word) {
    found.append((match.range.lowerBound, String(match.output.2), String(match.output.1)))
  }
  return found.sorted { $0.start < $1.start }
}

/// A document names a constant of the code and leaves its value to the code: the value beside the name is a second
/// place for it, and nothing fails when one changes alone.
func constantsInDocuments(_ files: [RepositoryFile]) -> [Finding] {
  var names: Set<String> = []
  // at the file's scope, static or Kotlin's const: a local holds an answer. A number, a product or a list of them, or a
  // type's value made of one
  let declaration =
    #/(?m)^(?:(?:(?:public|private|internal|fileprivate) )*let|\s*(?:(?:public|private|internal|fileprivate) )*(?:static let|const val)) (\w+)(?:: [\w\[\]]+)? = (?:(?:[A-Z][\w.]*|\.\w+)\((?:\w+: )?|\[|listOf\()?[\w .,*<>+\-]*\d[\w .,*<>+\-]*[)\]]?\s*(?:\/\/.*)?$/#
  for file in files
  where !file.isUnderTestdata && [".swift", ".kt"].contains(file.fileExtension)
    && ["server/Sources/", "sdk/swift/Sources/", serverSDKFolder, kotlinSDKFolder].contains(where: {
      file.path.hasPrefix($0)
    })
  {
    names.formUnion(file.text.matches(of: declaration).map { String($0.output.1) })
  }
  guard !names.isEmpty else {
    return [
      Finding(
        place: "git ls-files",
        message:
          "names no source that declares a constant of a number, so the check of the documents' values reads none: run "
          + "RunGateChecks from the repository's root")
    ]
  }
  // the numbers of SPEC's sections, as `6.1`, which a name is followed by as often as a value; a chapter's `8` is read as
  // a value
  let sections = Set(
    files.first { $0.path == specPath }?.text.matches(of: #/(?m)^#+ (\d+\.\d+)/#).map {
      String($0.output.1)
    } ?? [])
  var findings: [Finding] = []
  for path in constantDocuments {
    guard let document = files.first(where: { $0.path == path }) else {
      findings.append(
        Finding(
          place: path,
          message:
            "is not among the files read, so the values in it are not looked for: correct constantDocuments in "
            + "\(thisFile) if it moved"))
      continue
    }
    let text = document.text
    for (start, name, value) in valuesBesideNames(text)
    where names.contains(name) && !sections.contains(value) {
      findings.append(
        finding(
          path, text[..<start].count { $0 == "\n" } + 1,
          "gives `\(name)` the value \(value), which the code declares: keep the name, with why the value is what it is, "
            + "and remove the number"))
    }
  }
  return findings
}
