/// A group's first reports in each release keep their bodies: new_error and the brief's first sample read them.
public let keepFirstPerRelease = 3
/// Past those, this many of each hour keep theirs: the brief's newest samples.
public let keepPerHour = 2

/// The most bodies that `keepsBody` keeps of one group's errors that come together, of one release and in one hour: the first
/// of them, as the rule keeps none past one that it did not.
public let mostKeptTogether = max(keepFirstPerRelease, keepPerHour)

/// Whether an error's body is kept, from the counts with it counted: `reportsInRelease` is its group's events in
/// its release, those a server only counted among them, and `keptThisHour` its group's bodies kept this hour; for an unsymbolicated error, which has no
/// group, they count its release's unsymbolicated errors. A problem operation from outside the sample is kept by the same,
/// its row for a body: both count its name's rows kept of its release, this one added to the first.
public func keepsBody(reportsInRelease: Int, keptThisHour: Int) -> Bool {
  reportsInRelease <= keepFirstPerRelease || keptThisHour < keepPerHour
}
