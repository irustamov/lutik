#if DEBUG
import Foundation
import Testing
@testable import Kernir

/// The DEBUG-only Probe Folder spike's pure part: the report text and the temp-path rule.
struct ProbeFolderIntentTests {
    @Test func reportIsOneKeyValuePerLine() {
        let text = ProbeFolderReport.format([("fileURL", "nil"), ("mkdir", "ok")])
        #expect(text == "fileURL: nil\nmkdir: ok")
    }

    @Test func headlineNamesTheTwoMainSteps() {
        #expect(ProbeFolderReport.headline([("mkdir", "ok"), ("writeTop", "NSCocoaErrorDomain 513: no")])
                == "Probe Folder: mkdir ok, writeTop failed")
        #expect(ProbeFolderReport.headline([("mkdir", "skipped")]) == "Probe Folder: mkdir skipped, writeTop n/a")
    }

    @Test func tempAndCopyPathsAreRecognised() {
        let temp = "/var/folders/ab/cd/T/"
        let container = "/Users/me/Library/Containers/app.kernir"
        func hit(_ p: String) -> Bool { ProbeFolderReport.isInTempOrCopy(path: p, tempDirectory: temp, containerDirectory: container) }
        #expect(hit("/private/var/folders/ab/cd/T/abc/Folder"))
        #expect(hit("/var/folders/zz/yy/C/x"))
        #expect(hit("/Users/me/Library/Containers/app.kernir/Data/tmp/f"))
        #expect(hit("/Users/me/Library/Group Containers/g/TemporaryItems/f"))
        #expect(hit("/Users/me/Library/Caches/f"))
        #expect(hit("/tmp/f"))
        #expect(hit("/private/tmp/f"))
        #expect(!hit("/Users/me/Documents/Folder"))
        #expect(!hit("/Users/me/MyCachesBackup/f"))
        #expect(!hit("/Users/me/NotTemporaryItems2/f"))
        #expect(!hit("/Users/me/tmp/f"))
        #expect(!hit("/Users/me/Library/Containers/app.kernir.other/f"))
        #expect(!ProbeFolderReport.isInTempOrCopy(path: "/Users/me/Documents", tempDirectory: temp, containerDirectory: nil))
    }
}
#endif
