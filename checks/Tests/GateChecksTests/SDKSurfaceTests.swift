import Testing

@testable import GateChecks

private let kotlin = """
  package vigil.sdk

  /** A doc comment with a brace { and `fun hidden()` in it. */
  public object Vigil {
      public const val VERSION: String = "2.0 { fun inAString() }"
      @Volatile private var started: Boolean = false

      @JvmStatic
      public fun start(context: Context, url: String) {
          val local = url.trim()
          fun nested() {}
      }

      internal fun flush() {}

      public var installId: String = ""
          private set

      public enum class Severity(internal val wire: LogSeverity) {
          INFO(LogSeverity.info),
          WARN(LogSeverity.warn),
          ERROR(LogSeverity.error),
          FATAL(LogSeverity.fatal),
      }

      private class Hidden {
          fun unreachable() {}
      }

      public sealed interface Outcome {
          public data object Ok : Outcome

          public data class Failed(public val reason: String) : Outcome
      }

      public class Operation
      internal constructor(
          public val traceparent: String,
          private val ended: () -> Unit,
      ) {
          public fun end() {}

          internal companion object {
              fun unrecorded() {}
          }
      }

      internal enum class Kind {
          LINE,
      }

      public enum class Level {
          LOW,
          HIGH;

          public fun louder(): Level = HIGH
      }

      public companion object {
          public fun shared(): Vigil = this
      }
  }

  public class Options(
      public val url: String,
      private val secret: String,
      val retries: Int = 3,
  ) : Base(),
      Closeable {
      public fun close() {}
  }

  internal class Sender(val url: String) {
      fun send() {}
  }

  public typealias Attributes = Map<String, String>
  """

@Test func theKotlinSurfaceIsWhatAnAppCanName() {
  #expect(
    kotlinSurface(kotlin) == [
      "vigil", "vigil.version", "vigil.start", "vigil.installid",
      "vigil.severity", "vigil.severity.info", "vigil.severity.warn", "vigil.severity.error",
      "vigil.severity.fatal",
      "vigil.outcome", "vigil.outcome.ok", "vigil.outcome.failed", "vigil.outcome.failed.reason",
      "vigil.operation", "vigil.operation.traceparent", "vigil.operation.end",
      "vigil.level", "vigil.level.low", "vigil.level.high", "vigil.level.louder",
      "vigil.shared", "options", "options.url", "options.retries", "options.close",
      "attributes",
    ])
}

@Test func aRawStringEndingInABackslashEndsAtItsQuotes() {
  let source = #"""
    public object Paths {
        public val dir: String = """C:\"""
        public fun extra() {}
    }
    """#
  #expect(kotlinSurface(source) == ["paths", "paths.dir", "paths.extra"])
}

@Test func aCharLiteralInsideAnInterpolationOpensNoString() {
  let source = #"""
    public object Text {
        public fun said(text: String): String = "${text.replace('"', ' ')}"
        public fun extra() {}
    }
    """#
  #expect(kotlinSurface(source) == ["text", "text.said", "text.extra"])
}

@Test func aGenericClassesConstructorPropertiesAreRead() {
  let source = """
    public class Box<T>(public val value: T)
    public class Pair<A : Comparable<A>, B> (public val first: A, private val second: B)
    public class Late constructor(public val at: Long)
    """
  #expect(
    kotlinSurface(source) == [
      "box", "box.value", "pair", "pair.first", "late", "late.at",
    ])
}

/// A declaration whose type parameters hold brackets inside brackets has its name and its constructor after them.
@Test func aNameAfterNestedTypeParametersIsRead() {
  let source = """
    public fun <T : Comparable<T>> largest(of: List<T>): T = of.max()
    public fun <T : Map<String, List<T>>> nested(of: T) {}
    public class Table<K : Comparable<List<K>>>(public val first: K)
    """
  #expect(kotlinSurface(source) == ["largest", "nested", "table", "table.first"])
}

private let swift = """
  import VigilWire

  /// A doc comment with `public func hidden()` in it.
  public enum Vigil {
    public static let version = "2.0 { public func inAString() }"
    private static var started = false
    public private(set) static var installID = ""

    public static func start(url: URL) {
      func nested() {}
    }

    static func flush() {}

    public typealias Severity = Level

    public enum Outcome: Sendable {
      case ok
      case failed(reason: String), skipped(String)
    }

    enum Kind {
      case line
    }
  }

  public struct Options {
    public var url: URL
    var secret: String
    public init(url: URL) {}
    public subscript(key: String) -> String? { nil }
  }

  extension Options {
    public func close() {}
    func hidden() {}
  }

  public extension Options {
    func retries() -> Int { 3 }
    private func alsoHidden() {}
  }

  public protocol Sink {
    func write(_ line: String)
  }

  struct Sender {
    public func send() {}
  }

  func free() {}
  """

@Test func theSwiftSurfaceIsWhatSaysPublic() {
  #expect(
    swiftSurface(swift) == [
      "vigil", "vigil.version", "vigil.installid", "vigil.start",
      "vigil.severity",
      "vigil.outcome", "vigil.outcome.ok", "vigil.outcome.failed", "vigil.outcome.failed.reason",
      "vigil.outcome.skipped",
      "options", "options.url", "options.init", "options.subscript", "options.close",
      "options.retries",
      "sink", "sink.write", "sender.send",
    ])
}

@Test func eachNameOfATupleIsRead() {
  #expect(
    swiftSurface("public struct A {\n  public static let (b, (c, _)) = (1, (2, 3))\n}")
      == ["a", "a.b", "a.c"])
}

@Test func eachSDKsSeveritiesAreRead() {
  #expect(kotlinSeverities(kotlin) == ["info", "warn", "error", "fatal"])
  let wire =
    "public enum Severity: String, Codable, Sendable {\n  case info, warn\n  case error\n  case fatal\n}"
  #expect(swiftSeverities(wire) == ["info", "warn", "error", "fatal"])
  #expect(
    swiftSeverities("public enum Vigil {\n\(wire)\n}") == ["info", "warn", "error", "fatal"])
  #expect(swiftSeverities("enum Level { case info }") == [])
}

/// Two SDKs of one surface: `start` and `log` on Vigil, and the four severities.
private func twoSDKs(
  kotlinExtra: String = "", swiftExtra: String = "",
  swiftCases: String = "info, warn, error, fatal",
  apiVisibility: String = "internal"
)
  -> [RepositoryFile]
{
  let kotlin = """
    public object Vigil {
        public fun start() {}
        public fun log() {}
    \(kotlinExtra)
        public enum class Severity(internal val wire: LogSeverity) {
            INFO(LogSeverity.info),
            WARN(LogSeverity.warn),
            ERROR(LogSeverity.error),
            FATAL(LogSeverity.fatal),
        }
    }
    """
  let swift = """
    public enum Vigil {
      public static func start() {}
      public static func log() {}
    \(swiftExtra)
      public enum Severity: String, Sendable {
        case \(swiftCases)
      }
    }
    """
  return [
    RepositoryFile(path: "sdk/android/src/main/java/vigil/sdk/Vigil.kt", text: kotlin),
    RepositoryFile(
      path: "sdk/android/src/main/java/vigil/sdk/Sender.kt", text: "internal class Sender"),
    RepositoryFile(path: "sdk/swift/Sources/VigilSDK/Vigil.swift", text: swift),
    RepositoryFile(path: "sdk/swift/Sources/VigilSDK/Sender.swift", text: "struct Sender {}"),
    RepositoryFile(
      path: "sdk/android/src/main/java/vigil/sdk/api/Api.generated.kt",
      text: "\(apiVisibility) data class Launch(\n    public val installID: String,\n)\n"),
  ]
}

@Test func aNameOneSDKAloneOffersIsRefused() {
  #expect(sdkSurfaces(twoSDKs()) == [])
  #expect(
    sdkSurfaces(twoSDKs(kotlinExtra: "    public fun flush() {}")) == [
      Finding(
        place: "sdk",
        message:
          "Android's SDK alone offers [\"vigil.flush\"] and iOS's alone [], of 9 and 8 names, want "
          + "the same names on both, vigil.start among them: give the other SDK each name, or keep it from "
          + "an app (Kotlin's internal or private; no public in Swift)")
    ])
  #expect(
    sdkSurfaces(twoSDKs(swiftExtra: "  public static var installID = \"\"")).map(\.message) == [
      "Android's SDK alone offers [] and iOS's alone [\"vigil.installid\"], of 8 and 9 names, want the "
        + "same names on both, vigil.start among them: give the other SDK each name, or keep it from an app "
        + "(Kotlin's internal or private; no public in Swift)"
    ])
  // a case of one SDK's enum, and a property of a constructor that begins the line after its class
  #expect(
    sdkSurfaces(
      twoSDKs(
        kotlinExtra:
          "    public class Operation\n    internal constructor(public val traceparent: String) {}",
        swiftExtra: "  public final class Operation {}")
    ).map(\.message) == [
      "Android's SDK alone offers [\"vigil.operation.traceparent\"] and iOS's alone [], of 10 and 9 names, want "
        + "the same names on both, vigil.start among them: give the other SDK each name, or keep it from an app "
        + "(Kotlin's internal or private; no public in Swift)"
    ])
}

@Test func theGeneratedAPIIsNoNameOfTheSurface() {
  #expect(sdkSurfaces(twoSDKs()) == [])
  #expect(
    sdkSurfaces(twoSDKs(apiVisibility: "public")).map(\.message) == [
      "Android's SDK alone offers [\"launch\", \"launch.installid\"] and iOS's alone [], of 10 and 8 names, want "
        + "the same names on both, vigil.start among them: give the other SDK each name, or keep it from an "
        + "app (Kotlin's internal or private; no public in Swift)"
    ])
}

@Test func aSeverityOneSDKAloneHasIsRefused() {
  #expect(
    sdkSurfaces(twoSDKs(swiftCases: "info, warn, error")).map(\.message) == [
      "Android's SDK alone offers [\"vigil.severity.fatal\"] and iOS's alone [], of 8 and 7 names, want the "
        + "same names on both, vigil.start among them: give the other SDK each name, or keep it from an app "
        + "(Kotlin's internal or private; no public in Swift)",
      "Android's severities are [\"info\", \"warn\", \"error\", \"fatal\"] (enum class Severity in Vigil.kt) "
        + "and iOS's [\"info\", \"warn\", \"error\"] (enum Severity in sdk/swift/Sources/VigilSDK/Vigil.swift), "
        + "want [\"info\", \"warn\", \"error\", \"fatal\"] on both: write the same cases in that order",
    ])
}

@Test func aMacroAndAModuleGivenOnAreNamesOfTheSurface() {
  let source = """
    public import Foundation
    @_exported public import Logging
    @freestanding(expression) public macro said() -> String = #externalMacro(module: "A", type: "B")
    public extension Options { package func hidden() {} }
    """
  #expect(swiftSurface(source) == ["logging", "said"])
}

/// The Swift SDK's tests give limits of their own, so none fails when an app's batch is held to another number.
@Test func aSwiftBatchHeldToAnotherNumberThanTheWiresIsRefused() {
  let queue = "sdk/swift/Sources/VigilSDK/LogQueue.swift"
  let recorder = "sdk/swift/Sources/VigilSDK/Recorder.swift"
  let vigil = "sdk/swift/Sources/VigilSDK/Vigil.swift"
  func findings(
    app: String = "static let app = Limits(batch: batchLimitBytes, queue: 9)",
    queueLimits: String = "limits: Limits = .app",
    recorderLimits: String = "limits: LogQueue.Limits = .app", more: String = "",
    passed: String = "limits: limits", call: String = "Recorder(tick: 2)"
  ) -> [Finding] {
    swiftLimits([
      RepositoryFile(
        path: queue,
        text: """
          final class LogQueue {
            struct Limits {
              let batch: Int
              \(app)
            }
            init(dir: URL, \(queueLimits)) {}
          }
          \(more)
          """),
      RepositoryFile(
        path: recorder,
        text: """
          final class Recorder {
            init(
              \(recorderLimits), tick: Int = 1
            ) {
              items = LogQueue(dir: dir, \(passed))
            }
          }
          """),
      RepositoryFile(path: vigil, text: "enum Vigil {\n  let recorder = \(call)\n}"),
    ])
  }
  func said(_ place: String, _ declared: String, _ wanted: String) -> [Finding] {
    [
      Finding(
        place: place,
        message:
          "declares \(declared), want `\(wanted)`: hold an app's batches to VigilWire's number, which ingest refuses a "
          + "batch past, or correct swiftBatchLimits in checks/Sources/GateChecks/SDKSurface.swift if it moved"
      )
    ]
  }
  #expect(findings() == [])
  // the declaration is read, however its lines are broken
  #expect(
    findings(app: "static let app = Limits(\n  batch: batchLimitBytes,\n  queue: 9)") == [])
  // a line that says it in a comment, beside a declaration that says another
  #expect(
    findings(
      app:
        "// static let app = Limits(batch: batchLimitBytes, queue: 9)\n    static let app = Limits(batch: 1 << 20, queue: 9)"
    )
      == said(
        queue + ":5", "LogQueue.Limits.app with `batch: 1 << 20`", "batch: batchLimitBytes"))
  #expect(
    findings(queueLimits: "/* limits: Limits = .app */ limits: Limits")
      == said(queue + ":6", "LogQueue.init with `limits: Limits`", "limits: Limits = .app"))
  #expect(
    findings(
      recorderLimits:
        "// limits: LogQueue.Limits = .app\n    limits: LogQueue.Limits = LogQueue.Limits(batch: 1, queue: 4)"
    )
      == said(
        recorder + ":4",
        "Recorder.init with `limits: LogQueue.Limits = LogQueue.Limits(batch: 1, queue: 4)`",
        "limits: LogQueue.Limits = .app"))
  // an extension declares it as the type does
  #expect(
    findings(
      app: "",
      more:
        "extension LogQueue.Limits { static let app = Limits(batch: batchLimitBytes, queue: 9) }")
      == [])
  #expect(
    findings(more: "extension LogQueue { convenience init(limits: Limits = Limits(batch: 1)) {} }")
      == said(
        queue + ":8", "LogQueue.init with `limits: Limits = Limits(batch: 1)`",
        "limits: Limits = .app"))
  // in another file of the SDK
  #expect(
    findings(
      call:
        "0\n}\nextension Recorder {\n  convenience init(limits: LogQueue.Limits = .init(batch: 1)) {}"
    )
      == said(
        vigil + ":5", "Recorder.init with `limits: LogQueue.Limits = .init(batch: 1)`",
        "limits: LogQueue.Limits = .app"))
  // a call that gives limits of its own, by whatever name it is made, and one that has none to pass on
  func given(_ place: String, _ argument: String) -> [Finding] {
    [
      Finding(
        place: place,
        message:
          "gives a call `\(argument)`, want no `limits:` there, as an app's batches are held to LogQueue.Limits.app, "
          + "VigilWire's number, which ingest refuses a batch past: leave it out, or, in LogQueue and Recorder, pass "
          + "on the initializer's own by `limits: limits`")
    ]
  }
  #expect(
    findings(passed: "limits: Limits(batch: 1)")
      == given(recorder + ":5", "limits: Limits(batch: 1)"))
  #expect(
    findings(call: ".init(\n  limits: .init(batch: 1, queue: 4), tick: 2)")
      == given(vigil + ":3", "limits: .init(batch: 1, queue: 4)"))
  #expect(findings(call: "Recorder(limits: limits)") == given(vigil + ":2", "limits: limits"))
  // whose own default no row of swiftBatchLimits holds
  #expect(
    findings(
      call:
        "0\n}\nstruct Other {\n  init(limits: LogQueue.Limits = .init(batch: 1)) { LogQueue(limits: limits) }"
    ) == given(vigil + ":5", "limits: limits"))
  // a file that is gone, or declares it no more
  #expect(swiftLimits([]).map(\.place) == [queue, queue, recorder])
  #expect(
    findings(app: "// static let app = Limits(batch: batchLimitBytes, queue: 9)")
      == said(queue, "LogQueue.Limits.app with no `batch:`", "batch: batchLimitBytes"))
}

@Test func theCheckOfTheSurfaceSaysItReadsTooLittle() {
  let files = twoSDKs().filter { $0.fileExtension != ".kt" || $0.path.hasSuffix("/Vigil.kt") }
  #expect(sdkSurfaces(files).map(\.place) == ["git ls-files"])
}

/// A span or a handler of the SDK's own that a server could name is refused, as it is given each as the API's, and so is
/// any other name: a member of a type it has, or of another package's.
@Test func theServersSDKShowsAServerItsSetUpAlone() {
  let folder = "sdk/swift-server/Sources/VigilServer/"
  func findings(_ more: String) -> [Finding] {
    let setUp = """
      public struct Vigil: Sendable {
        public struct Configuration: Sendable {
          public enum Environment: Sendable { case production, debug }
          public var url: URL
          public var key, service, version, host: String
          public var environment: Environment
          public init(url: URL) {}
        }
        public var tracer: some Tracer { VigilTracer() }
        public var logHandler: some LogHandler { VigilLogHandler() }
        public static func run() {}
        public static let stopTimeout: Duration = .seconds(10)
      }
      extension Vigil.Configuration: CustomStringConvertible, CustomDebugStringConvertible,
        CustomReflectable
      {
        public var description: String { "" }
        public var debugDescription: String { "" }
        public var customMirror: Mirror { Mirror(self, children: []) }
      }
      public enum SetUpRefusal: Error, Equatable, CustomStringConvertible {
        public enum Setting: Sendable { case key, version, host }
        case notAURL(String), namesAUser, notAServersName(String), empty(Setting), notAKey
        case tooLong(Setting, bytes: Int, most: Int)
        public var description: String { "" }
      }
      """
    return serverSDKSurface([
      // in the order that git lists them in
      RepositoryFile(path: folder + "Tracer.swift", text: more),
      RepositoryFile(path: folder + "Vigil.swift", text: setUp),
    ])
  }
  /// The line of Tracer.swift and the name of each finding.
  func shown(_ more: String) -> [String] {
    findings(more).map {
      let name = $0.message.dropFirst("shows a server ".count).prefix { $0 != "," }
      return "\($0.place.dropFirst(folder.count)) \(name)"
    }
  }
  #expect(shown("struct VigilTracer: Tracer { func end() {} }") == [])
  // each at its line, by the name its file gives it
  #expect(
    shown("import Tracing\n\npublic struct VigilTracer: Tracer {}\npublic typealias Span = Int")
      == ["Tracer.swift:3 VigilTracer", "Tracer.swift:4 Span"])
  #expect(
    shown("extension Logger {\n  public func vigil() {}\n}") == ["Tracer.swift:2 Logger.vigil"])
  #expect(
    shown("extension Vigil {\n  /// Its words.\n  public var recorder: Int { 1 }\n}")
      == ["Tracer.swift:3 Vigil.recorder"])
  // the name of the set-up, with other parameters, in a file before the one that has the set-up's
  #expect(
    findings("extension Vigil { public static func run(twice: Bool) {} }") == [
      Finding(
        place: folder + "Tracer.swift:1",
        message:
          "shows a server Vigil.run 2 times, at \(folder)Tracer.swift:1 and \(folder)Vigil.swift:11, where its "
          + "set-up names 1: of the rest, take `public` away (a server is given a `some Tracer` and a `some LogHandler`), "
          + "or add it to serverSDKDeclarations in checks/Sources/GateChecks/SDKSurface.swift where a server sets vigil "
          + "up by it")
    ])
  // one that is none of it, declared twice
  #expect(
    shown("public func flush() {}\npublic func flush(now: Bool) {}")
      == ["Tracer.swift:1 flush 2 times"])
  // what a type of it is said to conform to, which gives it public members; another type's is not read
  #expect(
    findings("extension String: Sized {}\nextension Vigil.Configuration: Codable {}") == [
      Finding(
        place: folder + "Tracer.swift:2",
        message:
          "shows a server Vigil.Configuration: Codable, which is none of its set-up: take what stands after the colon away "
          + "from the type, as what a public protocol brings it is public, or add it to serverSDKDeclarations in "
          + "checks/Sources/GateChecks/SDKSurface.swift where a server sets vigil up by it")
    ])
  #expect(
    shown("extension VigilServer.Vigil.Configuration: Codable {}")
      == ["Tracer.swift:1 Vigil.Configuration: Codable"])
  #expect(
    findings("public func flush() {}").map(\.message) == [
      "shows a server flush, which is none of its set-up: take `public` away (a server is given a `some Tracer` and a "
        + "`some LogHandler`), or add it to serverSDKDeclarations in checks/Sources/GateChecks/SDKSurface.swift where "
        + "a server sets vigil up by it"
    ])
  // a name of the set-up that is there no more
  let missing = serverSDKSurface([
    RepositoryFile(path: folder + "Vigil.swift", text: "public struct Vigil {}")
  ])
  #expect(Set(missing.map(\.place)) == [folder])
  #expect(
    missing.map { $0.message.prefix { $0 != "," } }.prefix(2) == [
      "shows a server no Vigil.run", "shows a server no Vigil.stopTimeout",
    ])
  // a check that reads no source says that, and no name that it misses
  #expect(serverSDKSurface([]).map(\.place) == ["git ls-files"])
}
