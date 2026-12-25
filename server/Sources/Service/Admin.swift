public import Blobs
public import Domain
import Foundation
import Store
import VigilWire

/// A refused admin command, worded once by the CLI.
public enum AdminRefusal: Error, Equatable, Sendable {
  case projectExists(slug: String)
  case noProject(slug: String)
  /// A folder of the project's files is a link (`FolderIsALink`'s words): nothing of the project was deleted.
  case projectFolderIsALink(slug: String, String)
  /// A copy of a lost database lies beside the database, and may name files of the project by its rows, or of another that had
  /// the same id in it: nothing of the project was deleted.
  case projectMayBeInACopy(slug: String, copy: String)
  /// A file or the database failed as the project was deleted: the project is there, with what is left of its bodies, keys
  /// and rows, and the same command run again ends the deletion.
  case projectNotDeleted(slug: String, String)
  /// The project is deleted, but a file failed as its symbol files were: the next start of serve deletes what it can of the
  /// rest.
  case symbolFilesLeft(slug: String, String)
  case noKey(length: Int)
  case tokenExists(name: String)
  case noToken(name: String)
  /// What was given to name a new project or token is no name (Domain's `isName`).
  case notAName(String)
  /// A token was to be named as the author of what vigil itself writes in a finding's log.
  case vigilsOwnName
  /// What was given to name a binary is no file name (Domain's `isBinaryName`).
  case notABinaryName(String)
  case binaryDeclared(project: String, name: String)
  case binaryNotDeclared(project: String, name: String)
  /// No record or registration named a service of the name in the project yet.
  case noService(project: String, name: String)
  /// `service set` would have left the service more time budgets than it may have, `count` of them, of `jsonBytes` in an
  /// answer: nothing was set.
  case tooManyBudgets(project: String, service: String, count: Int, jsonBytes: Int)
  /// `service set` was to take away a time budget that the service does not have: nothing was set.
  case noBudget(project: String, service: String, operation: String)
  /// `service set` was given nothing to set.
  case nothingToSet(project: String, service: String)
  /// The database or a file failed: the server's fault, its error said.
  case storage(String)
  /// A file of the database was found lost, as the project `deleting` was deleted where it names one.
  case databaseLost(DatabaseLost, deleting: String?)
}

/// Runs `body`, a failure other than a refusal the storage's, or a loss of the database, told with the project `deleting`.
private func admin<T>(deleting: String? = nil, _ body: () async throws -> T)
  async throws(AdminRefusal) -> T
{
  do {
    return try await body()
  } catch let refusal as AdminRefusal {
    throw refusal
  } catch let lost as DatabaseLost {
    throw .databaseLost(lost, deleting: deleting)
  } catch {
    throw .storage(String(describing: error))
  }
}

/// A service's settings with its project's slug: what serve journals the changes of.
public struct ProjectServiceSettings: Equatable, Sendable {
  public var project: String
  public var service: String
  public var settings: ServiceSettings
}

/// The most bytes that a service's time budgets take of an answer, as JSON with each character counted as it is written
/// there: every answer to a batch or a settings call of its SDK carries them all. It leaves an answer under 32 KB, what
/// Caddy and the sockets hold of one between them, 8 KiB for the rest: a batch's id, the rate and the threshold, and in a
/// server's the rates of each service of the project, some hundred bytes for one.
public let maxBudgetsJSONBytes = 24 << 10

/// What `service set` changes: the rate and the threshold where not nil, each budget given, and first the budgets of the
/// operations named to have none.
public struct SettingsChange: Equatable, Sendable {
  public var rate: SamplingRate?
  public var threshold: Severity?
  public var budgets: [OperationBudget]
  public var budgetsTakenAway: [String]

  public init(
    rate: SamplingRate?, threshold: Severity?, budgets: [OperationBudget],
    budgetsTakenAway: [String]
  ) {
    self.rate = rate
    self.threshold = threshold
    self.budgets = budgets
    self.budgetsTakenAway = budgetsTakenAway
  }

  var isEmpty: Bool {
    rate == nil && threshold == nil && budgets.isEmpty && budgetsTakenAway.isEmpty
  }
}

/// A declared symbol-less binary with its project's slug.
public struct DeclaredBinary: Equatable, Sendable {
  public var project: String
  public var name: String
  public var reason: String
}

extension Service {
  /// Creates the project with its first ingest key.
  public func createProject(slug: String, now: Timestamp) async throws(AdminRefusal) -> (
    Project, key: String
  ) {
    try await admin {
      guard isName(slug) else { throw AdminRefusal.notAName(slug) }
      let key = makeSecret()
      let created = try await store.write { tx -> Project? in
        guard let id = try tx.insertProject(slug: slug) else { return nil }
        try tx.insertIngestKey(key, project: id, kind: .app, at: now)
        return Project(id: id, slug: slug)
      }
      guard let created else { throw AdminRefusal.projectExists(slug: slug) }
      return (created, key)
    }
  }

  /// Deletes the project's files, keys and rows. The dated bodies go first, then the rows, `rowsAPage` at a time, and the
  /// project's own row last, so the project is there until all of those are gone, and a deletion that failed or was killed
  /// before that is ended by the same command run again. The symbol files go after the rows, as every other of theirs does
  /// (`storeSymbolFile`): what a kill leaves of them no row names, and a start deletes it.
  public func deleteProject(slug: String) async throws(AdminRefusal) -> Deletion {
    try await admin(deleting: slug) {
      let project = try await existing(slug)
      // or bodies go whose rows the copy of a lost database keeps
      try await lookForTheDatabasesFiles()
      if let copy = try savedCopy(besideDatabase: databasePath, orAnUnfinishedOne: true) {
        throw AdminRefusal.projectMayBeInACopy(slug: slug, copy: copy)
      }
      var deletion = Deletion()
      let clock = ContinuousClock()
      do {
        try blobs.checkForLinks(of: project.id)
      } catch let link as FolderIsALink {
        throw AdminRefusal.projectFolderIsALink(slug: slug, link.description)
      }
      do {
        // most of them before the last transaction, which holds the writer and comes to each folder that stays again
        _ = try blobs.deleteDatedBodies(of: project.id)
        var began = clock.now
        func ended() { deletion.longestPage = max(deletion.longestPage, clock.now - began) }
        while true {
          began = clock.now
          let page = try await store.write { tx in
            try tx.deletePage(of: project.id, rows: rowsAPage)
          }
          ended()
          guard page > 0 else { break }
          deletion.rows += page
          deletion.pages += 1
          try await Task.sleep(for: pauseBetweenPages)
        }
        let blobs = self.blobs
        began = clock.now
        // the bodies are gone whatever becomes of the write, while the copy of a lost database keeps their rows
        deletion.foldersLeft = try await store.write(lookingFirst: true) { tx in
          // and those that came since: a batch writes its bodies before its transaction, and one whose transaction comes after
          // this one finds its project gone, fails and discards them
          let left = try blobs.deleteDatedBodies(of: project.id)
          try tx.deleteProject(project.id)
          return left
        }
        ended()
      } catch let lost as DatabaseLost {
        throw lost
      } catch {
        throw AdminRefusal.projectNotDeleted(slug: slug, String(describing: error))
      }
      do {
        deletion.foldersLeft += try blobs.deleteSymbolFiles(of: project.id)
      } catch {
        throw AdminRefusal.symbolFilesLeft(slug: slug, String(describing: error))
      }
      return deletion
    }
  }

  /// Declares the project's binary symbol-less: errors read from now on take its frames as a platform's.
  public func declareSymbolless(
    binary name: String, slug: String, reason: String, now: Timestamp
  ) async throws(AdminRefusal) {
    try await admin {
      guard isBinaryName(name) else { throw AdminRefusal.notABinaryName(name) }
      let project = try await existing(slug)
      let isNew = try await store.write { tx in
        try tx.declareSymbolless(name, project: project.id, reason: reason, at: now)
      }
      guard isNew else { throw AdminRefusal.binaryDeclared(project: slug, name: name) }
    }
  }

  public func undeclareSymbolless(binary name: String, slug: String) async throws(AdminRefusal) {
    try await admin {
      let project = try await existing(slug)
      let wasDeclared = try await store.write { tx in
        try tx.undeclareSymbolless(name, project: project.id)
      }
      guard wasDeclared else { throw AdminRefusal.binaryNotDeclared(project: slug, name: name) }
    }
  }

  /// The project's declared symbol-less binaries, by name.
  public func symbollessBinaries(slug: String) async throws(AdminRefusal) -> [SymbollessBinary] {
    try await admin {
      let project = try await existing(slug)
      return try await store.read { tx in try tx.symbollessBinaries(project: project.id) }
    }
  }

  /// Every project's declared symbol-less binaries, by project and name: what serve journals the changes of.
  public func symbollessBinaries() async throws -> [DeclaredBinary] {
    try await store.read { tx in
      try tx.projects().flatMap { project in
        try tx.symbollessBinaries(project: project.id).map {
          DeclaredBinary(project: project.slug, name: $0.name, reason: $0.reason)
        }
      }
    }
  }

  public func createKey(slug: String, kind: IngestKeyKind, now: Timestamp)
    async throws(AdminRefusal) -> String
  {
    try await admin {
      let project = try await existing(slug)
      let key = makeSecret()
      try await store.write { tx in
        try tx.insertIngestKey(key, project: project.id, kind: kind, at: now)
      }
      return key
    }
  }

  /// The project's services, by name.
  public func services(slug: String) async throws(AdminRefusal) -> [StoredService] {
    try await admin {
      let project = try await existing(slug)
      return try await store.read { tx in try tx.services(project: project.id) }
    }
  }

  /// Sets what `change` names of the service's settings, a rate changed at `now`; answers the settings it then has. One that
  /// leaves more budgets than a service may have sets nothing, whatever it names: a service that a database holds with
  /// more is read as it is, and is brought within the bound by its next set.
  public func setService(
    _ name: String, of slug: String, changing change: SettingsChange, now: Timestamp
  ) async throws(AdminRefusal) -> ServiceSettings {
    try await admin {
      guard !change.isEmpty else {
        throw AdminRefusal.nothingToSet(project: slug, service: name)
      }
      let project = try await existing(slug)
      let set = try await store.write { tx -> ServiceSettings? in
        guard let service = try tx.read.service(project: project.id, name: name) else {
          return nil
        }
        var settings = service.settings
        if let rate = change.rate {
          settings = settings.settingRate(rate, at: now)
        }
        if let threshold = change.threshold {
          settings.threshold = threshold
        }
        for operation in change.budgetsTakenAway {
          guard settings.budget(of: operation) != nil else {
            throw AdminRefusal.noBudget(project: slug, service: name, operation: operation)
          }
          settings.budgets.removeAll { $0.operation == operation }
        }
        for budget in change.budgets {
          settings = settings.settingBudget(budget)
        }
        let jsonBytes = try jsonBytes(of: settings.budgets)
        guard settings.budgets.count <= maxOperationNames, jsonBytes <= maxBudgetsJSONBytes else {
          throw AdminRefusal.tooManyBudgets(
            project: slug, service: name, count: settings.budgets.count, jsonBytes: jsonBytes)
        }
        try tx.setSettings(settings, of: service.id)
        return settings
      }
      guard let set else { throw AdminRefusal.noService(project: slug, name: name) }
      return set
    }
  }

  /// Every project's services' settings, by project and name: what serve journals the changes of.
  public func serviceSettings() async throws -> [ProjectServiceSettings] {
    try await store.read { tx in
      try tx.projects().flatMap { project in
        try tx.services(project: project.id).map {
          ProjectServiceSettings(project: project.slug, service: $0.name, settings: $0.settings)
        }
      }
    }
  }

  /// The project's keys, oldest first.
  public func keys(slug: String) async throws(AdminRefusal) -> [IngestKey] {
    try await admin {
      let project = try await existing(slug)
      return try await store.read { tx in try tx.ingestKeys(of: project.id) }
    }
  }

  public func revokeKey(_ key: String) async throws(AdminRefusal) {
    try await admin {
      guard try await store.write({ tx in try tx.deleteIngestKey(key) }) else {
        throw AdminRefusal.noKey(length: key.count)
      }
    }
  }

  /// Creates a token and answers it: the only time it is seen, as only its hash is stored.
  public func createToken(name: TokenName, scope: TokenScope, now: Timestamp)
    async throws(AdminRefusal) -> String
  {
    try await admin {
      guard isName(name.rawValue) else { throw AdminRefusal.notAName(name.rawValue) }
      guard name.rawValue != vigil else { throw AdminRefusal.vigilsOwnName }
      let secret = makeSecret()
      let hash = tokenHash(secret)
      guard
        try await store.write({ tx in
          try tx.insertAPIToken(name: name, hash: hash, scope: scope, at: now)
        })
      else { throw AdminRefusal.tokenExists(name: name.rawValue) }
      return secret
    }
  }

  public func tokens() async throws(AdminRefusal) -> [APIToken] {
    try await admin {
      try await store.read { tx in try tx.apiTokens() }
    }
  }

  public func revokeToken(name: TokenName) async throws(AdminRefusal) {
    try await admin {
      guard try await store.write({ tx in try tx.deleteAPIToken(name: name) }) else {
        throw AdminRefusal.noToken(name: name.rawValue)
      }
    }
  }

  /// Each tool's calls by token over the last `days` days, today included.
  public func toolCalls(days: Int, now: Timestamp) async throws(AdminRefusal) -> [ToolCallCount] {
    try await admin {
      let first = now.day - Int64(days) + 1
      return try await store.read { tx in try tx.toolCalls(fromDay: first) }
    }
  }

  private func existing(_ slug: String) async throws -> Project {
    guard let project = try await store.read({ tx in try tx.project(slug: slug) }) else {
      throw AdminRefusal.noProject(slug: slug)
    }
    return project
  }
}

/// How long a project's deletion leaves the writer free between two pages: the command is a process of its own beside
/// `serve`, whose write waits by asking again, at most 100 ms apart (OneSQLite's `BusyWait`), so one that waited while a
/// page was deleted has the writer before the next. Of the 5 min 29 s that the deletion of a project of a million groups and 4
/// million rows took, 3 min 40 s were these.
let pauseBetweenPages: Duration = .milliseconds(110)

/// What the deletion of a project deleted, but for its own row and what went with that.
public struct Deletion: Sendable {
  public var rows = 0
  /// The transactions that deleted `rows`.
  public var pages = 0
  /// The longest of its transactions, the last with the project's own row among them, with its wait for the writer and the
  /// checkpoint that its commit ran. In that `serve` can write: SQLite copies the log into the database once it has given the
  /// write lock back.
  public var longestPage = Duration.zero
  /// The folders of its files that could not be deleted once they were empty: nobody needs them gone.
  public var foldersLeft: [FolderNotDeleted] = []
}

/// What the budgets take of an answer, an app's or a server's, whose budgets have the same two keys.
private func jsonBytes(of budgets: [OperationBudget]) throws(OneRPCMisfit) -> Int {
  try OneRPCWire.json(
    of: budgets.map {
      API.OperationBudget(operation: $0.operation, milliseconds: $0.milliseconds)
    }, nameOfTheWhole: "a service's time budgets"
  ).count
}
