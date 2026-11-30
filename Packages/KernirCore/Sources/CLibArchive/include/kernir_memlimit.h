/* Kernir patches 0026 (patches/0026-lzma-memlimit.patch) and 0027 (patches/0027-7zip-ppmd-memlimit.patch):
 * decoder memory limits. Over a limit the read fails with ARCHIVE_ERRNO_FILE_FORMAT and one of these messages,
 * which Kernir reports as damage (.corrupted), never as a wrong password. */
#ifndef KERNIR_MEMLIMIT_H
#define KERNIR_MEMLIMIT_H

#include <stdint.h>

/* A liblzma decoder (xz and lzip filters, 7zip LZMA1/LZMA2, zipx xz and lzma, xar xz and lzma) needs more memory
   than the limit. */
#define KERNIR_LZMA_MEMLIMIT_MESSAGE "LZMA dictionary exceeds Kernir memory limit"

/* A 7zip PPMd coder declares a model larger than the limit (the same limit as LZMA). */
#define KERNIR_PPMD_MEMLIMIT_MESSAGE "PPMd model exceeds Kernir memory limit"

/* The process-wide limit, in bytes, read by every decoder set-up (libarchive/kernir_memlimit.c). Default
   257 MiB (a 256 MiB dictionary plus the decoder state); Kernir sets it once per process before its first read
   (LZMAMemoryLimit.swift). Relaxed atomics: a read already set up keeps the limit it was set up with. */
uint64_t kernir_lzma_memlimit_get(void);
void kernir_lzma_memlimit_set(uint64_t limit);

#endif
