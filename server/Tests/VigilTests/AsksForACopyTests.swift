import Testing

@testable import vigil

/// A person's ask that waits for the copy under way is answered though a read fails meanwhile, by which vigil makes none, and in
/// the other order too. Many that wait are one.
@Test(arguments: [
  ([AsksForACopy.Asker.aPerson, .theLoss], AsksForACopy.Asker.aPerson),
  ([.theLoss, .aPerson], .aPerson), ([.aPerson, .theLoss, .theLoss], .aPerson),
  ([.aPerson, .aPerson], .aPerson), ([.theLoss, .theLoss], .theLoss), ([.theLoss], .theLoss),
])
func aPersonsAskForACopyIsNotLostBehindVigilsOwn(
  _ asked: [AsksForACopy.Asker], _ answered: AsksForACopy.Asker
) async {
  let asks = AsksForACopy()
  for asker in asked { asks.ask(asker) }
  asks.finish()
  var taken: [AsksForACopy.Asker] = []
  for await asker in asks.waiting { taken.append(asker) }
  #expect(taken == [answered])
}
