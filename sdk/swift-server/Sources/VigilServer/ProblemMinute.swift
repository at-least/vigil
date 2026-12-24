import VigilServerWire

/// A problem from outside the sample, and what the cap on those sent whole counts it under.
struct Problem {
  enum Subject: Hashable {
    case error(API.ServerSite, API.ServerSeverity)
    case operation(String, origin: String)
    /// The errors of every site past the most a minute tells apart.
    case errorOfAnotherSite
  }

  var subject: Subject
  /// A logged error's, and "" of an operation.
  var message: String
}

/// The problems of the minute that runs, by their subject: how many each sent whole, and how many more came. It tells
/// the first `maxProblemSubjects` operations apart and as many sites, as a caller makes the names of a framework that names a span by
/// its path; the operations past them are one of each origin, `otherOperations`, and the sites past them one more.
struct ProblemMinute: Sendable {
  private struct Count {
    var sentWhole = 0
    /// Those past the cap.
    var counted = 0
    /// The first counted one's, cut: vigil makes a title of it.
    var message = ""
  }

  // lookup: each is found by its subject, and answered in the order of `subjects`
  private var counts: [Problem.Subject: Count] = [:]
  /// The keys of `counts`, in the order each was first met.
  private var subjects: [Problem.Subject] = []
  private var operations = 0
  private var sites = 0

  /// Whether what holds `problems` is sent whole, as one of them is of a subject that sent few this minute: it is then one
  /// more of each. Else each is counted.
  mutating func takesWhole(_ problems: [Problem]) -> Bool {
    let problems = problems.map { Problem(subject: held($0.subject), message: $0.message) }
    guard
      problems.contains(where: {
        counts[$0.subject, default: Count()].sentWhole < problemTracesPerMinute
      })
    else {
      for problem in problems {
        count(problem)
      }
      return false
    }
    for subject in Set(problems.map(\.subject)) {
      counts[subject, default: Count()].sentWhole += 1
    }
    return true
  }

  private mutating func count(_ problem: Problem) {
    var count = counts[problem.subject, default: Count()]
    if count.counted == 0 {
      count.message = cutBytes(problem.message, to: maxValueBytes)
    }
    count.counted += 1
    counts[problem.subject] = count
  }

  /// What `subject` is counted under: itself while there is room, and else what stands for the rest of its kind.
  private mutating func held(_ subject: Problem.Subject) -> Problem.Subject {
    if counts[subject] != nil { return subject }
    let held: Problem.Subject
    switch subject {
    case .operation where operations < maxProblemSubjects:
      operations += 1
      held = subject
    case .operation(_, let origin):
      held = .operation(otherOperations, origin: origin)
    case .error where sites < maxProblemSubjects:
      sites += 1
      held = subject
    case .error, .errorOfAnotherSite:
      held = .errorOfAnotherSite
    }
    if counts[held] == nil {
      counts[held] = Count()
      subjects.append(held)
    }
    return held
  }

  /// Ends the minute: a count of each subject that had more than were sent whole, and the errors of the sites not told
  /// apart, which no count of vigil's API can name.
  mutating func end() -> (counted: [API.CountedProblems], ofOtherSites: Int) {
    var counted: [API.CountedProblems] = []
    var ofOtherSites = 0
    for subject in subjects {
      guard let count = counts[subject], count.counted > 0 else { continue }
      switch subject {
      case .error(let site, let severity):
        let error = API.CountedError(site: site, severity: severity, message: count.message)
        counted.append(API.CountedProblems(of: .loggedError(error), count: count.counted))
      case .operation(let name, let origin):
        let operation = API.CountedOperation(name: name, origin: origin)
        counted.append(API.CountedProblems(of: .operation(operation), count: count.counted))
      case .errorOfAnotherSite:
        ofOtherSites = count.counted
      }
    }
    self = ProblemMinute()
    return (counted, ofOtherSites)
  }
}
