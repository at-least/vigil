/// The most bytes a batch holds: ingest refuses a body past it, so an SDK writes none.
public let batchLimitBytes = 5 << 20
