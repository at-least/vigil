public import Foundation
import MachO
import MetricKit
import Synchronization
import VigilWire
import os

/// vigil's SDK.
///
/// An app calls `start` once, first thing at launch, then `log`, and `operation` for each piece of its work it wants
/// timed and traced.
///
/// vigil's SDK names the install itself (a random UUID kept until the app
/// is deleted, never an account, left out of backups so a restored phone is a
/// new install), and reads the release's version and build as
/// `CFBundleShortVersionString` and `CFBundleVersion`, which is what the app's
/// release step registers. The environment is `debug` in a build that compiles
/// this package with `DEBUG` set, else `production`: an app from TestFlight and
/// one from the App Store are both `production`, as they run the same binary.
///
/// Xcode sets `DEBUG` in a package by the name of the app's build
/// configuration, not by the app's own settings: with Xcode 27.2 an app built
/// in `Debug`, `Debug QA`, `Debug Store` or `Development` reports `debug`,
/// and one built in `Release`, `Beta`, `Staging` or `Release Local` reports
/// `production`, whatever the configuration was made from. Only these
/// eight names were tried. So name a configuration for development `Debug`,
/// `Development`, or `Debug` and a word more, or its launches may count as
/// production's; and keep both words out of the name of one that ships, or
/// its launches may count nothing.
///
/// vigil samples by install: an install in the sample sends its launch, its
/// lines and its operations; any other sends its problems alone (a MetricKit
/// payload, a logged error, an operation that failed or ran past its
/// budget), each with the last lines the device kept before it. The rate and
/// the threshold are the service's settings, which vigil answers and the next
/// launch samples by; until an install has them it sends its problems alone.
///
/// A disk that cannot be written does not fail the app: it stops recording
/// for the launch and says so in one line of the system log. A `log` or an
/// `operation` before `start` does not either: it is dropped, said once. A second
/// `start`, `installID` before `start`, an Info.plist without a version
/// or a build that vigil takes, and an executable linked without an LC_UUID end the app.
///
/// Only the app records: in an app extension (a `.appex` bundle) `start`
/// records nothing and says so in one line of the system log, and `log` and
/// `operation` drop what they are given, said once. An extension's container is not the app's, so
/// it would be another install's queue counting its own sessions.
public enum Vigil: Sendable {
  /// A line's severity.
  public enum Severity: String, Sendable {
    case info, warn, error, fatal

    /// The API's word for it: a switch with no default, so a case it misses, or a constant the schema dropped, does
    /// not compile.
    var wire: API.LogSeverity {
      switch self {
      case .info: .info
      case .warn: .warn
      case .error: .error
      case .fatal: .fatal
      }
    }
  }

  /// What `start` began.
  enum Started {
    /// `subscriber` is held for the app's life, as it is what MetricKit calls.
    case recording(Recorder, subscriber: MetricKitSubscriber)
    /// `start` in an app extension: the id `installID` gives for the launch, kept nowhere.
    case appExtension(installID: String)
  }

  /// What the public calls read: nil before `start`, and whether a dropped call was said.
  struct State {
    var started: Started?
    var isDropSaid = false
  }

  /// Any thread of the app's calls `log`, `operation` and `installID`, which answer at once, so none can wait for a task
  /// or an actor to say what `start` began.
  private static let state = Mutex(State())

  /// Starts recording this launch: url is the vigil server
  /// (`https://vigil.example.com`), key the project's ingest key.
  ///
  /// It works on the disk before it returns, on the caller's thread: it reads the names of the app's embedded
  /// frameworks, the install's id and the settings vigil answered last, and at the first launch writes the id, as `log`
  /// has to know from its first line which install this is and whether it is in the sample. A `log`, an `operation` or an
  /// `installID` on another thread meanwhile waits for it. The rest, the queue's files among it, is done on a queue of
  /// the SDK's own.
  public static func start(url: URL, key: String) {
    guard records(bundle: Bundle.main.bundleURL) else {
      begin(in: state) { .appExtension(installID: UUID().uuidString.lowercased()) }
      systemLog(
        "vigil records nothing in the app extension \(Bundle.main.bundleURL.lastPathComponent): the app records"
      )
      return
    }
    let osVersion = ProcessInfo.processInfo.operatingSystemVersion
    let executableUUID = uuid(of: executable())
    let binaries = appBinaries(
      executable: Bundle.main.executableURL, frameworks: Bundle.main.privateFrameworksURL)
    let version = requiredRelease(.version, in: Bundle.main.infoDictionary)
    let build = requiredRelease(.build, in: Bundle.main.infoDictionary)
    begin(in: state) {
      let opened = open(
        dir: URL.applicationSupportDirectory.appendingPathComponent("vigil"),
        launch: { installID, sampling in
          API.Launch(
            installID: installID, version: version, build: build,
            environment: environment,
            osVersion:
              "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)",
            deviceModel: deviceModel(),
            platform: .ios(
              API.IOSBuild(
                executableUUID: executableUUID.uuidString.lowercased(), appBinaries: binaries)),
            sampled: sampling.sampled, rate: sampling.rate, threshold: sampling.threshold)
        },
        sender: HTTPSender(url: url, key: key, session: HTTPSender.session()),
        now: { Date() },
        // goes on while the device sleeps: an operation the user waited on through it took that long, and a failed
        // send's backoff passes in it. RAW, which time adjustments do not touch: man
        // clock_gettime_nsec_np says so of it, and not of CLOCK_MONOTONIC
        elapsedMs: { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000) }, say: systemLog
      )
      let subscriber = MetricKitSubscriber(recorder: opened)
      MXMetricManager.shared.add(subscriber)
      return .recording(opened, subscriber: subscriber)
    }
  }

  // .public: os.Logger writes an interpolated String as <private> outside a debugger
  private static let systemLog: @Sendable (String) -> Void = {
    Logger(subsystem: "vigil", category: "sdk").error("\($0, privacy: .public)")
  }

  /// Whether a process of the bundle at bundle records: an app does, an app extension does not.
  static func records(bundle: URL) -> Bool {
    bundle.pathExtension != "appex"
  }

  /// The disk work of `start`, apart from it so that a test runs it without an app's bundle: `launch` makes the
  /// launch for the install's id and its sampling by the kept settings, both read here.
  static func open(
    dir: URL, launch: (String, Sampling) -> API.Launch, sender: any Sender,
    now: @escaping @Sendable () -> Date, elapsedMs: @escaping @Sendable () -> Int64,
    say: @escaping @Sendable (String) -> Void
  ) -> Recorder {
    var installID = UUID().uuidString.lowercased()
    var replaced = false
    var diskFailure: (any Error)?
    do {
      (installID, replaced) = try storedInstallID(in: dir)
    } catch {
      diskFailure = error
    }
    // a new id asks for its own settings: the id before it's go, a directory in their place too, so a launch after
    // one that got no answer takes none of them either; ones that cannot go are said, and this launch still takes none
    if replaced {
      do {
        try KeptSettings.forget(in: dir)
      } catch {
        say("vigil could not delete the settings of the install id before: \(error)")
      }
    }
    // no settings kept, or none read, is an install vigil has not answered yet
    let kept = diskFailure == nil && !replaced ? KeptSettings.read(in: dir) : nil
    let sampling = Sampling.of(installID: installID, kept: kept, now: now())
    let recorder = Recorder(
      dir: dir, launch: launch(installID, sampling), sender: sender, now: now, elapsedMs: elapsedMs,
      say: say,
      kept: kept, budgets: sampling.budgets)
    if let diskFailure {
      recorder.stop(diskFailure)
    } else {
      recorder.start()
      if replaced {
        recorder.log(.warn, "vigil.install status=unreadable_id action=new_install", site: nil)
      }
    }
    return recorder
  }

  /// The install's id from `install_id`, written first when absent. A file that holds no lowercase UUID, which one
  /// longer than an id is known by unread, or a directory in its place, is replaced by a new id, as the Android SDK does,
  /// and `replaced` says so: stopping instead would stop every later launch. A disk that cannot be written throws, and so
  /// does a file of an id's length that cannot be read now, which stays: replaced, a good id would be lost to an error
  /// that a later launch does not meet, and the install be another.
  private static func storedInstallID(in dir: URL) throws -> (String, replaced: Bool) {
    var dir = dir
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try dir.setResourceValues(values)
    let idFile = dir.appendingPathComponent("install_id")
    let exists = FileManager.default.fileExists(atPath: idFile.path)
    let found = exists ? try idFile.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) : nil
    if let found, found.isDirectory != true, (found.fileSize ?? 0) <= uuidBytes {
      let text = String(decoding: try Data(contentsOf: idFile), as: UTF8.self)
      if isLowercaseUUID(text) {
        return (text, false)
      }
    }
    if exists {
      try FileManager.default.removeItem(at: idFile)
    }
    let id = UUID().uuidString.lowercased()
    try Data(id.utf8).write(to: idFile, options: .atomic)
    return (id, exists)
  }

  /// What `vigil logs --instance` reads this install's lines by, and every answer names it by: a
  /// crash's event is of the same instance.
  public static var installID: String {
    switch state.withLock({ $0.started }) {
    case .recording(let recorder, _): recorder.installID
    case .appExtension(let installID): installID
    case nil: fatalError("Vigil.installID is read before Vigil.start was called")
    }
  }

  /// Records a line, with `attributes` (the first ones by key, as many as vigil takes of one line, a key or a value cut
  /// where it is longer than vigil takes: a value says how many bytes went, as a message past its length does), in the
  /// operation begun last and not yet ended. A line at or above the service's threshold (`error` until vigil has
  /// answered, and as `vigil-admin service set` changes it, from the first launch after vigil's next answer reaches the
  /// install, within a day) is also an error vigil groups by where it was logged, `fileID` and `function`, and judges
  /// as it does a crash: the first one a launch logs at a site is sent as a report of its own, with the next batch, with
  /// the times the site logged meanwhile. A logger of the app's own that calls this forwards its caller's `#fileID`,
  /// `#function` and `#line`, or every error is grouped as the logger's.
  ///
  /// A line is dropped while the calls before it wait for the disk and fill the memory they may take, as in an app that
  /// logs faster than the disk writes: a `warn` line, `vigil.queue status=full`, then counts it among its
  /// `dropped_lines`.
  public static func log(
    _ severity: Severity, _ message: String, attributes: [String: String] = [:],
    fileID: String = #fileID, function: String = #function, line: Int = #line
  ) {
    log(
      severity, message, attributes: attributes,
      site: API.SwiftSite(fileID: fileID, function: function, line: line), say: systemLog)
  }

  static func log(
    _ severity: Severity, _ message: String, attributes: [String: String] = [:],
    site: API.SwiftSite, say: (String) -> Void
  ) {
    guard let recorder = recording("a line logged", say: say) else { return }
    recorder.log(severity, message, attributes: attributes, site: site)
  }

  /// Begins the operation `name` (a purchase, a sign-in, a sync: the app's own words, cut where they are longer than
  /// vigil takes; its attributes are kept as a line's are) and answers it. The app puts its `traceparent` and
  /// `tracestate` on each request the operation makes, so the server's side is the same trace, and calls `end` once
  /// it ends. A line logged while it runs, and no later one begun, carries its trace and span. An operation the
  /// launch never ended is recorded at the next launch's start as `failed("not ended")`. One named "" is not recorded,
  /// nor one begun while many others run, as in an app that never ends them: a line says so. One begun while too many
  /// calls wait for the disk is dropped as a line is, and counted in the same `warn` line.
  ///
  /// Before `start`, and in an app extension, the operation is dropped, said once as a line is, and its headers name a
  /// trace no launch records.
  public static func operation(_ name: String, attributes: [String: String] = [:]) -> Operation {
    guard let recorder = recording("an operation begun", say: systemLog) else {
      return Operation.unrecorded()
    }
    return recorder.begin(name, attributes: attributes)
  }

  /// How an operation ended: `ok`, or `failed` with why, which the brief shows.
  public enum Outcome: Sendable, Equatable {
    case ok
    case failed(reason: String)
  }

  /// An operation `operation` began. `traceparent` is the W3C header, `00-<trace id>-<span id>-<flags>`, its flags
  /// `01` where the launch is sampled; `tracestate` is vigil's entry, `vigil=s:ios;r:<rate>`, so a server follows the
  /// launch's sampling, or nil where the launch samples by no settings, whose rate is no rate vigil set (a server then
  /// samples the trace by its own).
  public final class Operation: Sendable {
    public let traceparent: String
    public let tracestate: String?
    private let ended: @Sendable (Outcome) -> Void
    /// An atomic, as `end` is called on any thread and cannot wait for the recorder's actor: asked there, each further
    /// call would give the recorder's queue a piece of work, which no bound holds.
    private let hasEnded = Atomic(false)

    init(
      traceparent: String, tracestate: String?,
      ended: @escaping @Sendable (Outcome) -> Void
    ) {
      self.traceparent = traceparent
      self.tracestate = tracestate
      self.ended = ended
    }

    /// Records the operation with `outcome` and its duration; a second call does nothing.
    public func end(_ outcome: Outcome = .ok) {
      if !hasEnded.exchange(true, ordering: .relaxed) { ended(outcome) }
    }

    /// An operation no launch records: its trace is unsampled, as nothing will send it.
    static func unrecorded() -> Operation {
      Operation(traceparent: SpanIDs.random().traceparent(sampled: false), tracestate: nil) { _ in }
    }
  }

  /// The recorder, or nil after saying once through `say` that `what` was dropped.
  private static func recording(_ what: String, say: (String) -> Void) -> Recorder? {
    let (started, isFirstDrop) = state.withLock { state in
      if case .recording = state.started { return (state.started, false) }
      defer { state.isDropSaid = true }
      return (state.started, !state.isDropSaid)
    }
    if case .recording(let recorder, _) = started {
      return recorder
    }
    if isFirstDrop {
      say(dropped(what, started))
    }
    return nil
  }

  /// The one line saying why `what` was dropped, when `start` began started.
  static func dropped(_ what: String, _ started: Started?) -> String {
    switch started {
    case .appExtension:
      "vigil dropped \(what) in an app extension: lines and operations are recorded in the app alone"
    case .recording, nil: "vigil dropped \(what) before Vigil.start"
    }
  }

  /// Claims `state` for what `make` begins, run only once it is found to hold none: a second `start` traps before it
  /// opens the queue or starts a second recorder on it.
  static func begin(in state: borrowing Mutex<State>, _ make: () -> Started) {
    state.withLock {
      guard $0.started == nil else { fatalError("Vigil.start was called twice") }
      $0.started = make()
    }
  }

  /// What names the app's release in its Info.plist.
  enum ReleaseKey: String {
    case version = "CFBundleShortVersionString"
    case build = "CFBundleVersion"

    /// The setting of an app's target that Xcode writes the key by.
    var buildSetting: String {
      switch self {
      case .version: "MARKETING_VERSION"
      case .build: "CURRENT_PROJECT_VERSION"
      }
    }
  }

  /// Why `release(_:in:)` takes no value: what the Info.plist holds for `key`, in the words `start` ends the app with.
  struct ReleaseRefusal: Error, Equatable, CustomStringConvertible {
    enum Found: Equatable {
      case nothing
      /// A number, a date or another value that is no string.
      case noText
      case empty
      case tooLong(bytes: Int)
    }

    let key: ReleaseKey
    let found: Found

    var description: String {
      let said =
        switch found {
        case .nothing: "the app's Info.plist has no \(key.rawValue)"
        case .noText: "the \(key.rawValue) of the app's Info.plist is no text"
        case .empty: "the \(key.rawValue) of the app's Info.plist is empty"
        case .tooLong(let bytes): "the \(key.rawValue) of the app's Info.plist takes \(bytes) bytes"
        }
      return "Vigil.start: \(said), and vigil refuses every batch of such a release: "
        + "set \(key.rawValue) to a text of 1 to \(maxReleaseTextBytes) bytes, "
        + "by \(key.buildSetting) in the target's build settings"
    }
  }

  /// `key`'s value in the Info.plist `info`, or the app's end where `release(_:in:)` takes none.
  static func requiredRelease(_ key: ReleaseKey, in info: [String: Any]?) -> String {
    do {
      return try release(key, in: info)
    } catch {
      fatalError(error.description)
    }
  }

  /// `key`'s value in the Info.plist `info`: refused where it has none that is a text, or an empty one or one past
  /// `maxReleaseTextBytes`, with which vigil refuses every batch by 400. It is not cut, as a cut one names another release.
  static func release(_ key: ReleaseKey, in info: [String: Any]?) throws(ReleaseRefusal) -> String {
    guard let value = info?[key.rawValue] else {
      throw ReleaseRefusal(key: key, found: .nothing)
    }
    guard let text = value as? String else { throw ReleaseRefusal(key: key, found: .noText) }
    guard !text.isEmpty else { throw ReleaseRefusal(key: key, found: .empty) }
    let bytes = text.utf8.count
    guard bytes <= maxReleaseTextBytes else {
      throw ReleaseRefusal(key: key, found: .tooLong(bytes: bytes))
    }
    return text
  }

  static var environment: API.Environment {
    #if DEBUG
      .debug
    #else
      .production
    #endif
  }

  /// The binaries the app's bundle holds, by the names MetricKit gives a frame's binary.
  ///
  /// The executable, and each embedded framework's binary, which is named
  /// as its `.framework` directory is. A MetricKit payload
  /// says which binary a frame is in, not whose it is; vigil takes a
  /// frame in one of these as the app's own.
  static func appBinaries(executable: URL?, frameworks: URL?) -> [String] {
    var names: [String] = []
    if let executable {
      names.append(executable.lastPathComponent)
    }
    // an app that embeds no framework has no Frameworks directory
    let embedded =
      frameworks.flatMap {
        try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
      } ?? []
    names += embedded.filter { $0.pathExtension == "framework" }.map {
      $0.deletingPathExtension().lastPathComponent
    }.sorted()
    return names
  }

  /// The process's executable, as dyld loaded it, and its LC_UUID: the id the build's dSYM is uploaded under. nil
  /// for an executable linked without one (`-no_uuid`).
  static func executable() -> (path: String, uuid: UUID)? {
    // unsafe: dyld's own image list, whose headers stay mapped for the process's life; each load command is read
    // within the header's ncmds and advanced by its own cmdsize, as dyld lays them out
    for i in 0..<_dyld_image_count() {
      guard let header = unsafe _dyld_get_image_header(i),
        unsafe header.pointee.filetype == UInt32(MH_EXECUTE),
        let name = unsafe _dyld_get_image_name(i)
      else { continue }
      var command = unsafe UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
      for _ in unsafe 0..<header.pointee.ncmds {
        let load = unsafe command.load(as: load_command.self)
        if load.cmd == UInt32(LC_UUID) {
          return unsafe (
            String(cString: name), UUID(uuid: command.load(as: uuid_command.self).uuid)
          )
        }
        unsafe command = command.advanced(by: Int(load.cmdsize))
      }
      return nil
    }
    return nil
  }

  /// The UUID of the executable `found`, or the app's end where it has none.
  static func uuid(of found: (path: String, uuid: UUID)?) -> UUID {
    guard let found else {
      fatalError(
        "the app's executable has no LC_UUID, which its dSYM is found by: link it without -no_uuid")
    }
    return found.uuid
  }

  /// The device's hw.machine, such as iPad16,10.
  private static func deviceModel() -> String {
    var system = utsname()
    // unsafe: uname fills the struct it is given, and machine is read within its own fixed size, to its first NUL
    unsafe uname(&system)
    return withUnsafeBytes(of: &system.machine) {
      unsafe String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
  }
}
