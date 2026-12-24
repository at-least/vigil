import Foundation

/// The variables of the tests' own process, which the commands they run are given.
func ofThisProcess() -> [String: String] { ProcessInfo.processInfo.environment }
