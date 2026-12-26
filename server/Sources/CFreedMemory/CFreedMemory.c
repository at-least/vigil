#include "CFreedMemory.h"

// __GLIBC__ is defined by glibc's own headers, of which this is one: without it the test below holds nowhere
#include <stdlib.h>

#if defined(__GLIBC__)
#include <malloc.h>

void vigil_give_back_freed_memory(void) { malloc_trim(0); }
#elif defined(__APPLE__)
void vigil_give_back_freed_memory(void) {}
#else
#error "say here how this system's allocator gives back what was freed"
#endif
