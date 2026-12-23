import Testing
@testable import MacSmartCore

@Test func asksForReportsOnlyWhereNoRealDriveHasBeenRead() {
    for major in 12...14 {
        let notice = SystemSupport.untestedNotice(macOS: major)
        #expect(notice?.contains("macOS \(major)") == true)
        #expect(notice?.contains("issues/new?template=hardware-report.yml") == true)
        #expect(notice?.contains("\n") == false)
    }
    for major in [15, 26, 27, 28] {
        #expect(SystemSupport.untestedNotice(macOS: major) == nil)
    }
}
