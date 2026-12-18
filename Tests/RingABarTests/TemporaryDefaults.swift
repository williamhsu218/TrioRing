import Foundation
import Testing

/// Preferences for one test, kept in the temporary folder. A suite with an ordinary name leaves
/// an empty file in ~/Library/Preferences for every test, even after its values are removed.
enum TemporaryDefaults {
    static func newSuite() throws -> String {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrioRingTests." + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("defaults").path
    }

    static func remove(_ suite: String) {
        // Write pending values first, so that they cannot bring the file back later.
        UserDefaults(suiteName: suite)?.synchronize()
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: suite).deletingLastPathComponent())
    }
}

struct TemporaryDefaultsTests {
    @Test func valuesAreSharedWithinATestAndNothingIsLeftAfterwards() throws {
        let suite = try TemporaryDefaults.newSuite()
        let folder = URL(fileURLWithPath: suite).deletingLastPathComponent()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(42, forKey: "answer")
        #expect(UserDefaults(suiteName: suite)?.integer(forKey: "answer") == 42)
        TemporaryDefaults.remove(suite)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let preferences = try FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("Preferences")
        let id = folder.lastPathComponent
        #expect(try !FileManager.default.contentsOfDirectory(atPath: preferences.path).contains { $0.contains(id) })
    }
}
