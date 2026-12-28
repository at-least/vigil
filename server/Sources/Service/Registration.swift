public import Domain
import Foundation
import Store

/// A registration refused, worded once by HTTP.
public enum RegistrationRefusal: Error, Equatable, Sendable {
  case noProject(slug: String)
  /// A line of the body is no commit's whole SHA; `line` counts from 1.
  case notACommit(line: Int, text: String)
  case noCommits
  /// More than `commitsOfARelease`, each counted once.
  case tooManyCommits
  case databaseLost(DatabaseLost)
  case storage(String)
}

extension Service {
  /// Registers a release's commits, newest first; answers how many there are, each once.
  public func register(
    slug: String, service name: String, version: String, build: String, commits text: String,
    now: Timestamp
  ) async throws(RegistrationRefusal) -> Int {
    let commits = try parseCommits(text)
    do {
      try await store.write { tx in
        guard let project = try tx.read.project(slug: slug) else {
          throw RegistrationRefusal.noProject(slug: slug)
        }
        let service = try tx.ensureService(project: project.id, name: name).id
        _ = try tx.register(
          service: service, version: version, build: build, commits: commits, at: now)
      }
      return commits.count
    } catch let refusal as RegistrationRefusal {
      throw refusal
    } catch let lost as DatabaseLost {
      throw .databaseLost(lost)
    } catch {
      throw .storage(String(describing: error))
    }
  }
}

/// One SHA a line, newest first, as `git log --format=%H` prints them; blank lines are left out, and a commit that stands
/// twice counts once.
func parseCommits(_ text: String) throws(RegistrationRefusal) -> [CommitSHA] {
  var commits: [CommitSHA] = []
  // lookup: whether a commit stood in a line before
  var isListed: Set<CommitSHA> = []
  // by bytes: "\r\n" is one Character, so a CRLF body would not split by Character
  let lines = text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
  for (index, line) in lines.enumerated() {
    let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { continue }
    guard let commit = CommitSHA(sha: text) else {
      throw .notACommit(line: index + 1, text: String(text.prefix(80)))
    }
    guard isListed.insert(commit).inserted else { continue }
    guard commits.count < commitsOfARelease else { throw .tooManyCommits }
    commits.append(commit)
  }
  guard !commits.isEmpty else { throw .noCommits }
  return commits
}
