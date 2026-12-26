import Domain
import VigilWire
import VigilWireServer

extension IngestHandler {
  /// No route leads here yet (`Routes`).
  func sendBatch(_ input: API.SendBatch.Input, as project: Project) async throws(BatchFailure)
    -> API.SendBatch.Output
  {
    throw .refused(APIError(OneRPCUnanswered.noSuchMethod(path: "/" + API.SendBatch.path)))
  }
}
