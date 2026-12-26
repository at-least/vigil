import Foundation
import VigilServerWire

/// The errors of the minute that runs, by their site and severity: how many each sent whole, and how many more came. The
/// sites are places of the program's source, so its code bounds their number.
struct ErrorMinute: Sendable {
  private struct Subject: Hashable {
    var site: API.ServerSite
    var severity: API.ErrorSeverity
  }

  private struct Count {
    var sentWhole = 0
    /// The first further one's message, cut to `maxValueBytes`, as vigil makes a title of it where it met no error of the site
    /// whole; the last one's time; and how many they are.
    var further: API.MoreErrors?
  }

  // lookup: each is found by its subject, and answered in the order of `subjects`
  private var counts: [Subject: Count] = [:]
  /// The keys of `counts`, in the order each was first met.
  private var subjects: [Subject] = []

  /// Whether this one is sent whole, as one of the first `maxErrorsPerSiteAndMinute` of its site; else it is counted.
  mutating func admit(
    _ line: API.LineBefore, _ severity: API.ErrorSeverity, at site: API.ServerSite
  ) -> Bool {
    let subject = Subject(site: site, severity: severity)
    if counts[subject] == nil { subjects.append(subject) }
    var count = counts[subject] ?? Count()
    defer { counts[subject] = count }
    if count.sentWhole < maxErrorsPerSiteAndMinute {
      count.sentWhole += 1
      return true
    }
    var further =
      count.further
      ?? API.MoreErrors(
        at: line.at, site: site, severity: severity,
        message: bounded(line.message, to: maxValueBytes), count: 0)
    further.at = line.at
    further.count += 1
    count.further = further
    return false
  }

  /// Ends the minute: a count of each site that had more than were sent whole.
  mutating func end() -> [API.MoreErrors] {
    defer { self = ErrorMinute() }
    return subjects.compactMap { counts[$0]?.further }
  }
}
