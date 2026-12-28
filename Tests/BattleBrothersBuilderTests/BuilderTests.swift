import Foundation
import XCTest
@testable import BattleBrothersBuilder

final class BuilderTests: XCTestCase {
    private var temporary: URL!

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("battle-brothers-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporary)
    }

    func testFindsGameRootInsideArchiveFolder() throws {
        let root = temporary.appendingPathComponent("release/game", isDirectory: true)
        try makeGame(at: root)
        XCTAssertEqual(try GameLayout.locateRoot(in: temporary).path, root.path)
    }

    func testRejectsIncompleteGameCopy() throws {
        try FileManager.default.createDirectory(
            at: temporary.appendingPathComponent("win32"),
            withIntermediateDirectories: true
        )
        try Data().write(to: temporary.appendingPathComponent("win32/BattleBrothers.exe"))
        XCTAssertThrowsError(try GameLayout.locateRoot(in: temporary))
    }

    func testRejectsAmbiguousGameCopies() throws {
        try makeGame(at: temporary.appendingPathComponent("one", isDirectory: true))
        try makeGame(at: temporary.appendingPathComponent("two", isDirectory: true))
        XCTAssertThrowsError(try GameLayout.locateRoot(in: temporary))
    }

    func testRejectsArchiveTraversalAndAbsolutePaths() {
        XCTAssertThrowsError(try GameLayout.validateArchiveEntry("../escape/file"))
        XCTAssertThrowsError(try GameLayout.validateArchiveEntry("folder\\..\\escape"))
        XCTAssertThrowsError(try GameLayout.validateArchiveEntry("/tmp/escape"))
        XCTAssertThrowsError(try GameLayout.validateArchiveEntry("C:\\escape"))
        XCTAssertNoThrow(try GameLayout.validateArchiveEntry("game/win32/BattleBrothers.exe"))
    }

    func testSevenZipListingIgnoresHeaderButChecksEntries() {
        let safe = """
        Listing archive: /Users/me/Downloads/BattleBrothers.rar
        --
        Path = /Users/me/Downloads/BattleBrothers.rar
        Type = Rar
        ----------
        Path = game/win32/BattleBrothers.exe
        """
        XCTAssertNoThrow(try GameLayout.validateSevenZipListing(safe))
        XCTAssertThrowsError(try GameLayout.validateSevenZipListing(safe + "\nPath = ../escape\n"))
        XCTAssertThrowsError(try GameLayout.validateSevenZipListing(safe + "\nEncrypted = +\n"))
    }

    func testDetectsFourPartVersion() {
        XCTAssertEqual(
            GameLayout.detectedVersion(from: URL(fileURLWithPath: "/tmp/Battle.Brothers.v1.5.2.3.rar")),
            "1.5.2.3"
        )
        XCTAssertNil(GameLayout.detectedVersion(from: URL(fileURLWithPath: "/tmp/Battle.Brothers.rar")))
    }

    func testLauncherUsesPrivatePrefixFacadeAndWineD3D() {
        let script = Launcher.script(for: .gameFiles(temporary))
        XCTAssertTrue(script.contains("SharedSupport/prefix"))
        XCTAssertTrue(script.contains("/Users/Shared/rgtc_gl.dylib"))
        XCTAssertTrue(script.contains("opengl32=b"))
        XCTAssertTrue(script.contains("BattleBrothers.exe"))
        XCTAssertTrue(script.contains("WINDOWS_USER"))
        XCTAssertFalse(script.contains("DXVK_LOG_LEVEL"))
        XCTAssertFalse(script.contains("D3DMETAL"))
    }

    func testSteamLauncherBootstrapsVerifiedValveClientAndBattleBrothers() {
        let script = Launcher.script(for: .steam)
        XCTAssertTrue(script.contains(LockedDependencies.steamInstaller.url.absoluteString))
        XCTAssertTrue(script.contains(LockedDependencies.steamInstaller.sha256))
        XCTAssertTrue(script.contains("SteamSetup.exe"))
        XCTAssertTrue(script.contains("appmanifest_365360.acf"))
        XCTAssertTrue(script.contains("steam://install/365360"))
        XCTAssertTrue(script.contains("-applaunch 365360"))
        XCTAssertTrue(script.contains("/Users/Shared/rgtc_gl.dylib"))
        XCTAssertTrue(script.contains("opengl32=b"))
        XCTAssertFalse(script.contains("__STEAM_INSTALLER_"))
    }

    func testAppPlistUsesForegroundOpenGLConfiguration() throws {
        let app = temporary.appendingPathComponent("Battle Brothers.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let plistURL = contents.appendingPathComponent("Info.plist")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["NSHighResolutionCapable": true],
            format: .xml,
            options: 0
        ).write(to: plistURL)

        let options = BuildOptions(source: .gameFiles(temporary), outputDirectory: temporary, cacheDirectory: temporary)
        try BattleBrothersBuilder(options: options).configureInfoPlist(in: app, gameVersion: "1.5.2.3")

        let data = try Data(contentsOf: plistURL)
        let output = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertNil(output["NSHighResolutionCapable"])
        XCTAssertEqual(output["DXVK"] as? Int, 0)
        XCTAssertEqual(output["DXMT"] as? Int, 0)
        XCTAssertEqual(output["D3DMETAL"] as? Int, 0)
        XCTAssertEqual(output["CFBundleIconFile"] as? String, "BattleBrothers.icns")
        XCTAssertEqual(output["LSMinimumSystemVersion"] as? String, "13.0")
    }

    func testSteamAppPlistLaunchesItsPrivateSteamClient() throws {
        let app = temporary.appendingPathComponent("Battle Brothers.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let plistURL = contents.appendingPathComponent("Info.plist")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: [:], format: .xml, options: 0).write(to: plistURL)

        let options = BuildOptions(source: .steam, outputDirectory: temporary, cacheDirectory: temporary)
        try BattleBrothersBuilder(options: options).configureInfoPlist(in: app, gameVersion: nil)

        let data = try Data(contentsOf: plistURL)
        let output = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(output["CFBundleIdentifier"] as? String, "io.github.kvyb.BattleBrothersForMacOS.Steam")
        XCTAssertEqual(output["Program Name and Path"] as? String, "/Program Files (x86)/Steam/steam.exe")
    }

    func testBundledCompatibilitySourceAndWinemacPatch() throws {
        XCTAssertTrue(try CompatibilityResources.facadeSource().contains("void glShaderSource"))
        XCTAssertTrue(try CompatibilityResources.facadeSource().contains("void glReadPixels"))
        let original = try Data(contentsOf: CompatibilityResources.winemac)
        let patched = try WinemacPatcher.patch(original)
        XCTAssertNotEqual(original, patched)
        XCTAssertNotNil(patched.range(of: Data(WinemacPatcher.facadePath.utf8)))
        XCTAssertNil(patched.range(of: Data("/System/Library/Frameworks/OpenGL.framework/OpenGL".utf8)))
    }

    func testDependencyLockHasUniqueFilesAndSHA256Values() {
        XCTAssertEqual(Set(LockedDependencies.all.map(\.fileName)).count, LockedDependencies.all.count)
        for dependency in LockedDependencies.all {
            XCTAssertEqual(dependency.sha256.count, 64)
            XCTAssertNotNil(dependency.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression))
            XCTAssertEqual(dependency.url.scheme, "https")
        }
    }

    func testProcessRunnerWorksWithoutCurrentDirectory() throws {
        let result = try ProcessRunner().run("/usr/bin/printf", ["ok"])
        XCTAssertEqual(result.output, "ok")
    }

    private func makeGame(at root: URL) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("win32"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("data"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("win32/BattleBrothers.exe"))
        try Data().write(to: root.appendingPathComponent("win32/CoherentUIGT.dll"))
        try Data().write(to: root.appendingPathComponent("data/data_001.dat"))
    }
}
