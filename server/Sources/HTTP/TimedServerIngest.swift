import Domain
import VigilServerWire
import VigilServerWireServer

extension ServerIngestHandler {
  /// No route leads here yet (`Routes`).
  func sendServerBatch(_ input: API.SendServerBatch.Input, as project: Project)
    async throws(ServerBatchFailure) -> API.SendServerBatch.Output
  {
    throw .refused(APIError(OneRPCUnanswered.noSuchMethod(path: "/" + API.SendServerBatch.path)))
  }
}
