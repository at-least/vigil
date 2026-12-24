import Budget
import Domain
import Foundation
import Grouping
import Ingest
import Keep
import Reports
import Store
import Symbolicate

/// Under what a production report was counted.
enum CountedReport {
  case noError
  /// An error whose deciding frames lack a symbol file, or whose group would be one more than its day makes: in no group, and `inRelease` of its release (`countUnsymbolicated`).
  case unsymbolicated(inRelease: Int)
  /// `inRelease` are its group's in its release, this one among them.
  case group(GroupID, inRelease: Int)
}

extension WriteTx {
  /// Counts a production report of an app as it was read: the session that it ended, and its group or, of an unsymbolicated
  /// one, its release.
  func count(_ read: Resolved, of sender: ReportSender, symbolless: [String]) throws
    -> CountedReport
  {
    // an install outside the sample counted no session, so its crash ends none: crash_rate reads the sampled alone
    if read.outcome.crashesItsSession, let rate = sender.launch.sampledAt {
      try countCrashedSession(sender, weight: Estimated(sampledAt: rate))
    }
    switch grouped(
      read, appBinaries: AppBinaries(sender.launch.appBinaries), symbolless: symbolless)
    {
    case .noError:
      return .noError
    case .unsymbolicated(let missing):
      return .unsymbolicated(
        inRelease: try countUnsymbolicated(
          1, of: sender.release, at: sender.receivedAt,
          missing: missing.map(\.withItsNameBounded), enough: keepFirstPerRelease + 1))
    case .group(let key):
      let group = try group(
        service: sender.service, fingerprint: key.fingerprint, title: key.title,
        outcome: key.outcome, release: sender.release, at: sender.receivedAt)
      guard let group else {
        return .unsymbolicated(
          inRelease: try countUnsymbolicated(
            1, of: sender.release, at: sender.receivedAt, missing: [],
            enough: keepFirstPerRelease + 1))
      }
      return .group(
        group,
        inRelease: try countErrors(
          1, in: group, release: sender.release, instance: sender.instance, launch: sender.launch,
          at: sender.receivedAt))
    }
  }
}

/// Reads a report's body by itself, with no symbol file: a frame that has one, uploaded or not, lacks it.
func readWithNoSymbolFile(_ kind: ReportKind, body: Data, budget: inout WorkBudget)
  throws(Unresolved) -> Resolved
{
  let sent = try Reports.read(kind, body: body, budget: &budget)
  return try symbolicate(
    sent, files: [:], budget: &budget, sharing: WorkBudget(bytes: 0, steps: 0)
  ).resolved
}

extension NamedDebugID {
  /// With its binary's name at `maxBinaryNameBytes` at the most, as it is stored.
  var withItsNameBounded: NamedDebugID {
    NamedDebugID(debugID, binary: binary.map { bounded($0, to: maxBinaryNameBytes) })
  }
}
