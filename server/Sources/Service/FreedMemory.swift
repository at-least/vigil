import CFreedMemory

// What was freed goes back to the system, on Linux by glibc's two calls below, of which neither does without the other: after 24
// crashes and 24 uploads of mappings of 24 MB with batches beside them the process held 657 MiB with none of the two, 479 with the
// first alone, 99 with the second alone and 58 with both, of 42 that it had idle. On macOS both do nothing: there the system takes
// freed pages back by itself where it runs short.

/// Has each of glibc's heaps, of which each thread may have its own, keep no more than this at its end. By itself glibc raises that to
/// twice the largest piece that was freed, 64 MiB at the most: each thread that had decoded a MetricKit payload kept 37 MiB, which no
/// `giveBackFreedMemory` gave back. It is glibc's own first value, which holds once it is set. `serve` calls it before all else.
public func keepLittleFreedMemory() {
  guard vigil_keep_free_at_a_heaps_end(128 << 10) != 0 else {
    fatalError(
      "glibc refused M_TRIM_THRESHOLD of 128 KiB: look at what mallopt of this glibc answers 0 for")
  }
}

/// Gives back what a reading of symbol files held, once it is let go and never while it is held. By itself glibc gives back only what
/// lies at the end of a heap, and a row or an answer made meanwhile lies behind what a reading freed.
/// One call took 12 ms as it gave back 134 MiB after a mapping of 100 MB, 54 ms at its longest beside batches that came meanwhile on a busy
/// machine, and under 0.1 ms where it found nothing. It holds each heap in turn, so what another thread allocates there waits as long.
func giveBackFreedMemory() {
  vigil_give_back_freed_memory()
}
