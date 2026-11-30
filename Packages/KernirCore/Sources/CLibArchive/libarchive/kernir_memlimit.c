/* Kernir-local: the process-wide decoder memory limit of patches 0026 and 0027 (include/kernir_memlimit.h). */
#include <stdatomic.h>

#include "kernir_memlimit.h"

static _Atomic uint64_t kernir_lzma_memlimit = (uint64_t)257 << 20;

uint64_t
kernir_lzma_memlimit_get(void)
{
	return atomic_load_explicit(&kernir_lzma_memlimit, memory_order_relaxed);
}

void
kernir_lzma_memlimit_set(uint64_t limit)
{
	atomic_store_explicit(&kernir_lzma_memlimit, limit, memory_order_relaxed);
}
