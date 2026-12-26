public import Budget
public import Domain
public import Foundation

/// A report as its platform wrote it, read: what happened, and the frames a symbol file may name.
public struct SentReport: Equatable, Sendable {
  public var outcome: Outcome
  /// Why an exit record's trace gave no frames, when it did not.
  public var unreadTrace: UnreadTrace?
  /// The exception thrown, then each cause, nearest first; none for a report that is no error.
  public var exceptions: [SentException]
  /// The frames whose binary's id has the form of none, which stand as those of a binary without one.
  public var debugIDsLeftOut = 0
}

public struct SentException: Equatable, Sendable {
  public var type: String
  public var message: String?
  /// Innermost first.
  public var frames: [SentFrame]
  /// How many more it had, that the app's SDK or a bound of its reader left out or whose line does not read as a frame.
  public var framesLeftOut = 0
  /// How many causes stand between the exception before it and it that are not read.
  public var causesLeftOut = 0
}

public enum SentFrame: Equatable, Sendable {
  case java(SentJavaFrame)
  case native(SentNativeFrame)
  /// A Swift site of a logged error: its names are the source's.
  case source(SourceFrame)
}

public struct SentJavaFrame: Equatable, Sendable {
  public var className: String
  public var method: String
  /// Nil for "Native Method" and "Unknown Source".
  public var file: String?
  public var line: Int?
}

public struct SentNativeFrame: Equatable, Sendable {
  public var binary: String
  /// Nil for a binary that names none (an APK's .vdex).
  public var debugID: DebugID?
  public var offset: UInt64
  /// MetricKit's frames past the innermost hold the address their call returns to; a tombstone's offsets are
  /// adjusted to the call by its unwinder.
  public var isReturnAddress: Bool
  /// The unwinder's name, where the platform gives one.
  public var function: String?
}

/// Reads a stored report's body, the exit record, the logged error or the MetricKit payload, as ingest kept it.
public func read(_ kind: ReportKind, body: Data, budget: inout WorkBudget) throws(Unresolved)
  -> SentReport
{
  switch kind {
  case .androidExit:
    guard let exit = try? JSONDecoder().decode(AndroidExit.self, from: body) else {
      throw .notAnExitRecord
    }
    return try read(exit, budget: &budget)
  case .metricKitDiagnostic:
    return try readDiagnostic(body, budget: &budget)
  case .loggedError:
    guard let logged = try? JSONDecoder().decode(LoggedError.self, from: body) else {
      throw .notALoggedError
    }
    do throws(TooMuchWork) {
      return try read(logged, budget: &budget)
    } catch {
      throw .tooMuchWork
    }
  case .lines:
    fatalError("a phone's kept lines were read as a report, which waits in no queue")
  }
}
