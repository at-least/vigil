import VigilServerWire

/// A problem from outside the sample, and what the cap on those sent whole counts it under.
struct Problem {
  enum Subject: Hashable {
    case error(API.ServerSite, API.ServerSeverity)
    case operation(String, origin: String)
  }

  var subject: Subject
  /// A logged error's, and "" of an operation.
  var message: String
}

/// The problems of the minute that runs, by their subject: how many each sent whole, and how many more came. It tells the
/// first `maxProblemOperations` operations apart, as a caller makes the names of a framework that names a span by its path;
/// those past them are one of each origin, `otherOperations`.
struct ProblemMinute: Sendable {
  private struct Count {
    var sentWhole = 0
    /// Those past the cap.
    var counted = 0
    /// The first counted one's, cut to `maxValueBytes`: vigil makes a title of it. What it says was left out is of the
    /// message as its line has it, which may be a cut one.
    var message = ""
  }

  // lookup: each is found by its subject, and answered in the order of `subjects`. The sites are places of the program's
  // source, so its code bounds their number, and `maxProblemOperations` that of the operations
  private var counts: [Problem.Subject: Count] = [:]
  /// The keys of `counts`, in the order each was first met.
  private var subjects: [Problem.Subject] = []
  private var operations = 0

  /// What becomes of what holds some problems. The minute has counted it by the time `admit` answers.
  enum Admission {
    /// It is sent whole, and is one more of those of each subject that it holds a problem of.
    case sentWhole
    /// It is not sent, and each of its problems is counted.
    case counted
  }

  /// Admits what holds `problems` whole where one of them is of a subject that sent few this minute, and else counts each.
  mutating func admit(_ problems: [Problem]) -> Admission {
    let problems = problems.map { Problem(subject: held($0.subject), message: $0.message) }
    guard
      problems.contains(where: {
        counts[$0.subject, default: Count()].sentWhole < problemTracesPerMinute
      })
    else {
      for problem in problems {
        count(problem)
      }
      return .counted
    }
    // lookup: each subject is counted once, in any order
    for subject in Set(problems.map(\.subject)) {
      counts[subject, default: Count()].sentWhole += 1
    }
    return .sentWhole
  }

  private mutating func count(_ problem: Problem) {
    var count = counts[problem.subject, default: Count()]
    if count.counted == 0 {
      count.message = bounded(problem.message, to: maxValueBytes)
    }
    count.counted += 1
    counts[problem.subject] = count
  }

  /// What `subject` is counted under: itself, but an operation there is no room for.
  private mutating func held(_ subject: Problem.Subject) -> Problem.Subject {
    if counts[subject] != nil { return subject }
    let held: Problem.Subject
    switch subject {
    case .operation where operations < maxProblemOperations:
      operations += 1
      held = subject
    case .operation(_, let origin):
      held = .operation(otherOperations, origin: origin)
    case .error:
      held = subject
    }
    if counts[held] == nil {
      counts[held] = Count()
      subjects.append(held)
    }
    return held
  }

  /// Ends the minute: a count of each subject that had more than were sent whole.
  mutating func end() -> [API.CountedProblems] {
    var counted: [API.CountedProblems] = []
    for subject in subjects {
      guard let count = counts[subject], count.counted > 0 else { continue }
      switch subject {
      case .error(let site, let severity):
        let error = API.CountedError(site: site, severity: severity, message: count.message)
        counted.append(API.CountedProblems(of: .loggedError(error), count: count.counted))
      case .operation(let name, let origin):
        let operation = API.CountedOperation(name: name, origin: origin)
        counted.append(API.CountedProblems(of: .operation(operation), count: count.counted))
      }
    }
    self = ProblemMinute()
    return counted
  }
}
