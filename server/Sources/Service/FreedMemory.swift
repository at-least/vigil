import CFreedMemory

/// Has glibc give the system back what was freed, once what a reading held is let go and never while it is held. By itself glibc gives
/// back only what lies at the end of a heap, and a row or an answer made meanwhile lies behind what a reading freed: the process
/// kept most of what its largest readings took, for as long as it ran. No threshold of glibc's mends that, as each is for the end of a
/// heap or for one large piece. MEASURED
///
/// On macOS it does nothing: there the system takes freed pages back by itself where it runs short.
func giveBackFreedMemory() {
  vigil_give_back_freed_memory()
}
