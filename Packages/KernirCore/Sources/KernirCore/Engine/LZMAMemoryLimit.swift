import CLibArchive
import Foundation

/// The decoder memory limit for this process (Kernir patches 0026 and 0027): what a liblzma decoder or a 7z PPMd
/// model may take before the read is refused as damage. The iOS app and every app extension (Quick Look,
/// thumbnails) keep libarchive's 257 MiB default, a 256 MiB dictionary plus the decoder state, since jetsam kills
/// them well before a large dictionary fits, so they report a larger, valid archive as `.corrupted` with a message
/// naming the limit. The macOS app takes a quarter of the RAM, at most 1600 MiB (a 1.5 GiB dictionary, the largest
/// dictionary 7-Zip's GUI offers, plus state), never less than 257 MiB.
/// The limit applies to each decoder, not to the whole process: several reads at once may each take it.
func lzmaMemoryLimit(isAppExtension: Bool, isIOS: Bool, physicalMemory: UInt64) -> UInt64 {
    let floor = LZMAMemoryLimit.defaultLimit
    if isIOS || isAppExtension { return floor }
    return max(floor, min(physicalMemory / 4, 1600 << 20))
}

enum LZMAMemoryLimit {
    /// libarchive's default (libarchive/kernir_memlimit.c).
    static let defaultLimit: UInt64 = 257 << 20

    /// Sets the process-wide limit once, before the first read (`ReadSession.configure` touches it).
    static let installed: Void = {
        #if os(macOS)
        let isIOS = false
        #else
        let isIOS = true
        #endif
        set(lzmaMemoryLimit(isAppExtension: Bundle.main.bundlePath.hasSuffix(".appex"), isIOS: isIOS,
                            physicalMemory: ProcessInfo.processInfo.physicalMemory))
    }()

    static var current: UInt64 { kernir_lzma_memlimit_get() }

    static func set(_ limit: UInt64) { kernir_lzma_memlimit_set(limit) }
}
