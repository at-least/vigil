import Budget
import Domain
import Grouping
import Ingest
import Reports

/// A server's logged error that vigil could not read or group, which every one is, as its site is in the source: a fault of
/// vigil's own. It fails its batch, which its process holds and sends again until a mended vigil stores it, where a row
/// stored with a reason alone would be counted by nothing and told to nobody. What that costs the process, which sends
/// nothing else meanwhile, server/SPEC.md 4 says at `reports`.
struct ServerErrorNotGrouped: Error, Equatable, CustomStringConvertible {
  /// Its site, and never its message, which is the user's text.
  var site: LoggedError.Site
  /// Nil of one that was read and made no group.
  var unread: Unresolved?

  var description: String {
    let place =
      switch site {
      case .swift(let frame): "\(frame.fileID):\(frame.line)"
      case .jvm(let stack): stack.first.map { "\($0.className).\($0.method)" } ?? "no frame"
      }
    let why = unread.map { "was not read (\($0.rawValue))" } ?? "was read and made no group"
    return
      "a fault of vigil's: a server's logged error at \(place) \(why), so its batch is not stored"
  }
}

/// Reads a server's logged error as the worker reads an app's, with no symbol file, and gives the key of its group.
/// `budget` is what an error of its size may take, but in a test.
func readServerError(_ logged: LoggedError, budget: WorkBudget? = nil) throws(ServerErrorNotGrouped)
  -> (read: Resolved, key: GroupKey)
{
  let body = logged.body
  var budget = budget ?? WorkBudget(reading: body.count)
  let read: Resolved
  do throws(Unresolved) {
    read = try readWithNoSymbolFile(.loggedError, body: body, budget: &budget)
  } catch {
    throw ServerErrorNotGrouped(site: logged.site, unread: error)
  }
  guard case .group(let key) = grouped(read, appBinaries: [], symbolless: []) else {
    throw ServerErrorNotGrouped(site: logged.site, unread: nil)
  }
  return (read, key)
}
