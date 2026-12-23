import Foundation
import Outbound
import Testing

/// What a call looks for is in its URL's query, so an address that gave no answer is named without it.
@Test func anAddressThatDoesNotAnswerIsNamedWithoutTheCallsArguments() throws {
  let url = try #require(
    URL(string: "https://vigil.example.com/api/v1/logs?project=shop&text=a%20customer#x"))
  for (error, words) in [
    (OutboundError.unreachable(url, reason: "refused"), "did not answer: refused"),
    (.timedOut(url, after: .seconds(30)), "did not answer within 30.0 seconds"),
    (.answerTooLarge(url, limit: 7), "answered more than 7 bytes"),
  ] {
    #expect("\(error)" == "https://vigil.example.com/api/v1/logs \(words)")
  }
}
