import Domain
import Ingest
import Service
import VigilServerWire

/// The route of `SendServerBatch`, which a project's servers send all that they have to.
let sendServerBatchPath = "/" + API.SendServerBatch.path

extension ServerIngestHandler {
  func sendServerBatch(_ input: API.SendServerBatch.Input, as project: Project)
    async throws(ServerBatchFailure) -> API.SendServerBatch.Output
  {
    let batch: TimedBatch
    do throws(IngestRefusal) {
      batch = try Ingest.plan(input, arrival: time)
    } catch {
      throw .refused(APIError(error))
    }
    let outcome: TimedOutcome
    do throws(IngestFailure) {
      outcome = try await service.ingest(batch, project: project.id, now: time)
    } catch {
      switch error {
      case .refused(let refusal): throw .refused(APIError(refusal))
      case .tooManyNewReleases: throw .refused(tooManyNewReleases(at: time))
      case .unexpected(let error): throw .unexpected(error)
      }
    }
    await lines.say(outcome, of: batch, project: project)
    return API.SendServerBatch.Output(batchID: batch.batchID)
  }
}
