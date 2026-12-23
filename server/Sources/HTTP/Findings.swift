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
      throw words(error)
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
          "commit is \(given), not a whole SHA: give git rev-parse HEAD's 40 hex digits, which the release "
            + "step's registration names")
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
    case .projects, .logs, .event, .groups, .timeline, .events, .deploys, .findings, .brief,
      .status:
      fatalError("the tool \(name.rawValue) was run as a verb on a finding, which it is not")
    }
  }

  func words(_ refusal: VerbRefusal, verb: ToolName) -> APIError {
    switch refusal {
    case .noFinding(let id):
      APIError(
        status: .notFound, code: .notFound,
        detail: "no finding has the id \(id): the findings tool lists them", parameter: "id")
    case .setupItem(let slug):
      APIError(
        status: .conflict, code: .state,
        detail:
          "\(setupPrefix)\(slug) is \(slug)'s setup item, which \(verb.rawValue) does not move: it leaves the "
          + "list when the missing symbol file is uploaded, its binary is declared symbol-less (\(declareCommand(project: slug, binary: "<binary>"))) "
          + "or the missing registration arrives",
        parameter: "id")
    case .refused(let refusal):
      APIError(status: .conflict, code: .state, detail: words(refusal), parameter: "id")
    case .storage(let error):
      .unexpected(cause: error)
    }
  }

  func words(_ refusal: Refusal) -> String {
    switch refusal {
    case .commitAlreadyDeployed(let commit, let deploy):
      "deploy \(deploy.rawValue) already holds \(commit.rawValue), so it fixed nothing the finding saw: "
        + "fix with the commit that changes the code, once it is merged"
    case .reopenOfAFindingNotDismissed:
      "only a dismissed finding is reopened: this one is not dismissed"
    case .fixOfAVerifiedFinding:
      "the finding is verified: its fix shipped and held; a recurrence opens a new finding"
    case .dismissalOfADismissedFinding:
      "the finding is dismissed already: reopen it first to dismiss it with other words"
    }
  }
}

/// A finding's subject as the deploys tool names it: its rule, and its group or its operation's name unless it is a
/// service's crash rate.
func named(_ subject: FindingSubject) -> (rule: String, group: Int64?, operation: String?) {
  switch subject {
  case .group(let group, let rule): (rule.rawValue, group.rawValue, nil)
  case .operation(_, let name, let rule): (rule.rawValue, nil, name)
  case .crashRate: ("crashRate", nil, nil)
  }
}
