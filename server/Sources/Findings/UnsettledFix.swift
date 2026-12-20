public import Domain

/// A fix no deploy has settled by then was likely merged under another commit, never merged, or brought by a deploy
/// that could not judge it (`UnsettledFix.Why`).
public let fixStaleAfter: Int64 = 7 * 86_400_000_000

/// Whether a deploy that holds a fix's commit still watches, and may yet settle it.
public func isFixWatched(_ deploys: [FixDeploy]) -> Bool {
  deploys.contains { if case .watching = $0.verification { true } else { false } }
}

/// The decided deploys among those that hold the commit of a fix declared at `declaredAt`, each with why its verdict
/// settled nothing: one that judged the fix, what its window lacked; one decided before the fix was declared, or before
/// its release was registered, that it judged none.
public func unsettledFix(_ deploys: [FixDeploy], declaredAt: Timestamp) -> [UnsettledFix] {
  deploys.compactMap { held in
    guard case .decided(_, let evidence) = held.verification else { return nil }
    let judgedIt =
      evidence.lookedAt >= declaredAt && held.registeredAt.map { $0 <= evidence.lookedAt } ?? false
    let why = judgedIt ? whyItVerifiesNoFix(evidence) ?? .decidedBefore : .decidedBefore
    return UnsettledFix(deploy: held.deploy, why: why)
  }
}
