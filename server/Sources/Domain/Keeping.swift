/// Reports, bodies, lines, batches and their counts are kept this many days, which the apps' privacy labels declare;
/// a question of a window before them is refused.
public let keptDays = 30

/// The hours a question's window reaches back when it names none.
public let defaultWindowHours: Int64 = 24

/// The longest window one `logs` answer reads, in microseconds: its filters are looked for line by line. A guess,
/// measured on no app.
public let maxLogsWindow: Int64 = 24 * 3_600_000_000
