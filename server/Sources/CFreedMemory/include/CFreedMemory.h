/* Gives the system back the memory that was freed and that the C library keeps for the process's next allocations. */
void vigil_give_back_freed_memory(void);
/* Holds what the C library keeps free at the end of each of its heaps to `bytes`, for as long as the process runs. Answers 0 where
   it refused that. */
int vigil_keep_free_at_a_heaps_end(int bytes);
