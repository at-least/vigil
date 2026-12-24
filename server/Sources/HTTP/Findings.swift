import AgentAnswers
import Domain
import Foundation
import HTTPTypes
import Service
import Setup
import Tools

extension Routes {
  func findings(_ arguments: Arguments, now: Timestamp) async throws -> String {
    do {
      return try await service.workList(
        all: arguments["all"] == "true",
        after: arguments["cursor"].flatMap { Int64($0) }.map(FindingID.init), limit: maxWorkRows,
        now: now
      ).text
    } catch {
      throw words(error, narrower: [])
    }
  }

  func verb(_ name: ToolName, _ arguments: Arguments, token: TokenName, now: Timestamp) async throws
    -> Data
  {
    let id = arguments["id"] ?? ""
    func moved(_ call: () async throws(VerbRefusal) -> Data) async throws(APIError) -> Data {
      do {
        return try await call()
      } catch {
        throw words(error, verb: name)
      }
    }
    @Sendable func answer(_ finding: FindingID, _ state: FindingState) -> Data {
      let answer = Answer(
        name.rawValue, [.own("id", String(finding.rawValue)), .own("state", word(of: state))])
      return Data(answer.text(atMost: maxAnswerBytes).utf8)
    }
    switch name {
    case .fix:
      let given = arguments["commit"] ?? ""
      guard let commit = CommitSHA(sha: given) else {
        throw APIError.parameter(
          .invalid, "commit",
          "commit is \(shownArgument(given)), not a whole SHA: give \(fixCommit)")
      }
      return try await moved { () throws(VerbRefusal) in
        try await service.fix(id, commit: commit, by: token, now: now, answering: answer)
      }
    case .note:
      return try await moved { () throws(VerbRefusal) in
        try await service.note(
          id, text: arguments["text"] ?? "", by: token, now: now, answering: answer)
      }
    case .dismiss:
      return try await moved { () throws(VerbRefusal) in
        try await service.dismiss(
          id, reason: arguments["reason"] ?? "", by: token, now: now, answering: answer)
      }
    case .reopen:
      return try await moved { () throws(VerbRefusal) in
        try await service.reopen(
          id, reason: arguments["reason"] ?? "", by: token, now: now, answering: answer)
      }
    case .status, .findings, .brief, .groups, .operations, .trace, .logs, .report:
      fatalError("the tool \(name.rawValue) was run as a verb on a finding, which it is not")
    }
  }

  func words(_ refusal: VerbRefusal, verb: ToolName) -> APIError {
    switch refusal {
    case .noFinding(let id):
      APIError(
        status: .notFound, code: .notFound,
        detail: "no finding has the id \(shownArgument(id)): the findings tool lists them",
        parameter: "id")
    case .setupItem(let slug):
      APIError(
        status: .conflict, code: .state,
        detail:
          "\(setupPrefix)\(slug) is \(slug)'s setup item, which \(verb.rawValue) does not move: it leaves the "
          + "list when the missing symbol file is uploaded, its binary is declared symbol-less (\(declareCommand(project: slug, binary: "<binary>"))) "
          + "or the missing registration arrives, an app's also at the app's next deploy, or once no call has named its release "
          + "for \(keptDays) days, until one does; register only a release you made, "
          + "as anyone who has the app can send a made-up version, which needs nothing. While a release holds as many debug "
          + "ids as vigil keeps, the item stays until no call has named that release for a week, or sooner where so many "
          + "others come that it is not read for gaps",
        parameter: "id")
    case .refused(let refusal):
      APIError(status: .conflict, code: .state, detail: words(refusal), parameter: "id")
    case .databaseLost(let lost):
      APIError(lost)
    case .storage(let error):
      .unexpected(cause: error)
    }
  }

  func words(_ refusal: Refusal) -> String {
    switch refusal {
    case .commitAlreadyDeployed(let commit, let deploy):
      "deploy \(deploy.rawValue) already holds \(commit.rawValue), so it fixed nothing the finding saw: "
        + "give \(fixCommit)"
    case .reopenOfAFindingNotDismissed:
      "only a dismissed finding is reopened: this one is not dismissed"
    case .fixOfAVerifiedFinding:
      "the finding is verified: its fix shipped and held; a recurrence opens a new finding"
    case .dismissalOfADismissedFinding:
      "the finding is dismissed already: reopen it first to dismiss it with other words"
    }
  }
}
