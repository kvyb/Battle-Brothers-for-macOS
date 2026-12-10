import CryptoKit
import Darwin
import Foundation

public enum BuilderFailure: LocalizedError, Equatable {
    case message(String)

    public var errorDescription: String? {
        switch self {
        case let .message(message): message
        }
    }
}

public struct LockedDependency: Equatable, Sendable {
    public let name: String
    public let fileName: String
    public let version: String
    public let url: URL
    public let sha256: String

    public init(name: String, fileName: String, version: String, url: URL, sha256: String) {
        self.name = name
        self.fileName = fileName
        self.version = version
        self.url = url
        self.sha256 = sha256
    }
}

public enum LockedDependencies {
    public static let template = LockedDependency(
        name: "Sikarugir wrapper template",
        fileName: "Template-1.0.30.tar.xz",
        version: "1.0.30",
        url: URL(string: "https://github.com/Sikarugir-App/Template/releases/download/v1.0/Template-1.0.30.tar.xz")!,
        sha256: "addfb59e7eebf19a8a5cd119f968c73c6ab81ef0b3f6b47d4ebc74383e920eca"
    )

    public static let engine = LockedDependency(
        name: "Sikarugir Wine engine",
        fileName: "WS12WineSikarugir10.0_6.tar.xz",
        version: "WS12WineSikarugir10.0_6",
        url: URL(string: "https://github.com/Sikarugir-App/Engines/releases/download/v1.0/WS12WineSikarugir10.0_6.tar.xz")!,
        sha256: "9da7ee0cbf386522f3a9906943726d9c3c125dbbd9ab120e3cde80e88d6091b2"
    )

    public static let sevenZip = LockedDependency(
        name: "7-Zip archive helper",
        fileName: "7z2602-mac.tar.xz",
        version: "26.02",
        url: URL(string: "https://github.com/ip7z/7zip/releases/download/26.02/7z2602-mac.tar.xz")!,
        sha256: "1cf6760579502f87e591ff5c73a005ec50b3e4d6f507e8b038382d563c3175b9"
    )

    public static let steamInstaller = LockedDependency(
        name: "Valve Steam installer",
        fileName: "SteamSetup.exe",
        version: "2026-08-19",
        url: URL(string: "https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe")!,
        sha256: "7d3654531c32d941b8cae81c4137fc542172bfa9635f169cb392f245a0a12bcb"
    )

    public static let all = [template, engine, sevenZip, steamInstaller]
}

public enum BuildSource: Equatable, Sendable {
    case gameFiles(URL)
    case steam
}

public struct BuildOptions: Sendable {
    public var source: BuildSource
    public var outputDirectory: URL
    public var cacheDirectory: URL
    public var dependencyDirectory: URL?
    public var createDMG: Bool
    public var keepWorkDirectory: Bool
    public var force: Bool
    public var offline: Bool
    public var verbose: Bool

    public init(
        source: BuildSource,
        outputDirectory: URL,
        cacheDirectory: URL,
        dependencyDirectory: URL? = nil,
        createDMG: Bool = true,
        keepWorkDirectory: Bool = false,
        force: Bool = false,
        offline: Bool = false,
        verbose: Bool = false
    ) {
        self.source = source
        self.outputDirectory = outputDirectory
        self.cacheDirectory = cacheDirectory
        self.dependencyDirectory = dependencyDirectory
        self.createDMG = createDMG
        self.keepWorkDirectory = keepWorkDirectory
        self.force = force
        self.offline = offline
        self.verbose = verbose
    }
}

public struct BuildResult: Sendable {
    public let app: URL
    public let dmg: URL?
    public let report: URL
}

public struct CommandResult: Sendable {
    public let output: String
    public let status: Int32
}

public struct ProcessRunner: Sendable {
    public let verbose: Bool

    public init(verbose: Bool = false) {
        self.verbose = verbose
    }

    @discardableResult
    public func run(
        _ executable: String,
        _ arguments: [String] = [],
        environment: [String: String] = [:],
        currentDirectory: URL? = nil
    ) throws -> CommandResult {
        if verbose {
            print("  $ \(([executable] + arguments).map(shellQuoted).joined(separator: " "))")
        }

        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        process.standardOutput = pipe
        process.standardError = pipe
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }

        do {
            try process.run()
        } catch {
            throw BuilderFailure.message("Could not run \(executable): \(error.localizedDescription)")
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""

        guard process.terminationStatus == 0 else {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw BuilderFailure.message(
                "Command failed (\(process.terminationStatus)): \(executable)" +
                    (detail.isEmpty ? "" : "\n\(detail)")
            )
        }
        return CommandResult(output: output, status: process.terminationStatus)
    }
}

private func shellQuoted(_ value: String) -> String {
    if value.allSatisfy({ $0.isLetter || $0.isNumber || "-_./:".contains($0) }) {
        return value
    }
    return "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
}

public enum HostChecks {
    public static var isSupportedMacOS: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 13
    }

    public static var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
        #endif
    }

    public static var hasRosetta: Bool {
        guard isAppleSilicon else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/arch")
        process.arguments = ["-x86_64", "/usr/bin/true"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    public static var hasClang: Bool {
        FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun")
    }
}

public enum GameLayout {
    private static let requiredPaths = [
        "win32/BattleBrothers.exe",
        "win32/CoherentUIGT.dll",
        "data/data_001.dat"
    ]

    public static func locateRoot(in searchRoot: URL) throws -> URL {
        let root = searchRoot.standardizedFileURL
        var candidates: [URL] = []
        if isValidRoot(root) { candidates.append(root) }

        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        if let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            for case let item as URL in enumerator {
                let values = try item.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true {
                    enumerator.skipDescendants()
                    continue
                }
                guard values.isDirectory == true else { continue }
                if isValidRoot(item) {
                    candidates.append(item)
                    enumerator.skipDescendants()
                }
            }
        }

        let unique = Array(Set(candidates.map(\.standardizedFileURL.path))).sorted()
        guard unique.count == 1 else {
            if unique.isEmpty {
                throw BuilderFailure.message(
                    "No Battle Brothers game folder found. Expected win32/BattleBrothers.exe and the data folder together."
                )
            }
            throw BuilderFailure.message("More than one Battle Brothers game folder was found. Select the correct folder directly.")
        }
        return URL(fileURLWithPath: unique[0], isDirectory: true)
    }

    public static func validateNoSymlinks(in root: URL) throws {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }

        for case let item as URL in enumerator {
            if try item.resourceValues(forKeys: keys).isSymbolicLink == true {
                throw BuilderFailure.message("The game copy contains a symbolic link and was rejected for safety: \(item.lastPathComponent)")
            }
        }
    }

    public static func validateArchiveEntry(_ rawPath: String) throws {
        let path = rawPath.replacingOccurrences(of: "\\", with: "/")
        let lower = path.lowercased()
        let components = path.split(separator: "/", omittingEmptySubsequences: false)

        if path.hasPrefix("/") || path.hasPrefix("~") || lower.hasPrefix("file:") {
            throw BuilderFailure.message("Archive contains an unsafe absolute path: \(rawPath)")
        }
        if path.range(of: "^[A-Za-z]:", options: .regularExpression) != nil {
            throw BuilderFailure.message("Archive contains an unsafe Windows drive path: \(rawPath)")
        }
        if components.contains("..") {
            throw BuilderFailure.message("Archive contains an unsafe parent path: \(rawPath)")
        }
    }

    public static func validateSevenZipListing(_ listing: String) throws {
        var readingEntries = false
        for line in listing.split(separator: "\n") {
            if line == "----------" {
                readingEntries = true
                continue
            }
            if readingEntries, line == "Encrypted = +" {
                throw BuilderFailure.message("Password-protected archives are not supported. Extract it first, then select the game folder.")
            }
            guard readingEntries, line.hasPrefix("Path = ") else { continue }
            try validateArchiveEntry(String(line.dropFirst("Path = ".count)))
        }
        guard readingEntries else {
            throw BuilderFailure.message("Could not read the archive file list.")
        }
    }

    public static func detectedVersion(from source: URL) -> String? {
        let name = source.deletingPathExtension().lastPathComponent
        let pattern = #"(?i)(?:^|[^0-9])v?(\d+(?:\.\d+){1,3})(?:[^0-9]|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let range = Range(match.range(at: 1), in: name)
        else { return nil }
        return String(name[range])
    }

    private static func isValidRoot(_ directory: URL) -> Bool {
        requiredPaths.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }
}

enum CompatibilityResources {
    private static func resource(named name: String) throws -> URL {
        guard let base = Bundle.module.resourceURL else {
            throw BuilderFailure.message("The CLI resource bundle is missing.")
        }
        let candidates = [
            base.appendingPathComponent("Resources/\(name)"),
            base.appendingPathComponent(name)
        ]
        guard let result = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw BuilderFailure.message("The CLI resource bundle is missing \(name).")
        }
        return result
    }

    static var winemac: URL {
        get throws { try resource(named: "winemac-sikarugir10-original.so") }
    }

    static var icon: URL {
        get throws { try resource(named: "BattleBrothers.icns") }
    }

    static func facadeSource() throws -> String {
        let script = try String(
            contentsOf: resource(named: "patch-battle-brothers-macos.sh"),
            encoding: .utf8
        )
        let start = "cat > \"$TMP/rgtc_gl.c\" <<'RGTC_GL_SOURCE_EOF'\n"
        let end = "\nRGTC_GL_SOURCE_EOF"
        guard let startRange = script.range(of: start),
              let endRange = script.range(of: end, range: startRange.upperBound..<script.endIndex)
        else {
            throw BuilderFailure.message("The OpenGL compatibility source is malformed.")
        }
        return String(script[startRange.upperBound..<endRange.lowerBound]) + "\n"
    }
}

enum WinemacPatcher {
    static let facadePath = "/Users/Shared/rgtc_gl.dylib"

    static func patch(_ input: Data) throws -> Data {
        var data = input
        let profileSequences = [
            ("41bc0100000031dbbf01000000", "41bc0300000031dbbf01000000"),
            ("41bc010000004531ff", "41bc030000004531ff")
        ]
        var profileForced = false
        for (legacyHex, coreHex) in profileSequences {
            let legacy = try hexData(legacyHex)
            let core = try hexData(coreHex)
            if uniqueRange(of: legacy, in: data) != nil {
                try replaceUnique(legacy, with: core, in: &data)
                profileForced = true
                break
            }
            if uniqueRange(of: core, in: data) != nil {
                profileForced = true
                break
            }
        }

        for conditionalHex in ["4183fc03722689c8", "4183fc03722789c8", "4183fe03722889c8"] {
            let conditional = try hexData(conditionalHex)
            var forced = conditional
            forced.replaceSubrange(4..<6, with: [0x90, 0x90])
            if uniqueRange(of: conditional, in: data) != nil {
                try replaceUnique(conditional, with: forced, in: &data)
                profileForced = true
                break
            }
            if uniqueRange(of: forced, in: data) != nil {
                profileForced = true
                break
            }
        }
        guard profileForced else {
            throw BuilderFailure.message("The bundled winemac driver did not contain the expected OpenGL profile sequence.")
        }

        let originalPath = Data("/System/Library/Frameworks/OpenGL.framework/OpenGL".utf8)
        var replacementPath = Data(facadePath.utf8)
        guard replacementPath.count <= originalPath.count else {
            throw BuilderFailure.message("The OpenGL facade path is too long for the winemac driver.")
        }
        replacementPath.append(contentsOf: repeatElement(0, count: originalPath.count - replacementPath.count))
        if uniqueRange(of: originalPath, in: data) != nil {
            try replaceUnique(originalPath, with: replacementPath, in: &data)
        } else if uniqueRange(of: replacementPath, in: data) == nil {
            throw BuilderFailure.message("The bundled winemac driver did not contain the expected OpenGL framework path.")
        }

        let noLoad = try hexData("be15000000e8")
        let load = try hexData("be05000000e8")
        if uniqueRange(of: noLoad, in: data) != nil {
            try replaceUnique(noLoad, with: load, in: &data)
        } else if uniqueRange(of: load, in: data) == nil {
            throw BuilderFailure.message("The bundled winemac driver did not contain the expected OpenGL loader flags.")
        }
        return data
    }

    private static func replaceUnique(_ needle: Data, with replacement: Data, in data: inout Data) throws {
        guard let range = uniqueRange(of: needle, in: data) else {
            throw BuilderFailure.message("A winemac patch sequence was missing or ambiguous.")
        }
        data.replaceSubrange(range, with: replacement)
    }

    private static func uniqueRange(of needle: Data, in data: Data) -> Range<Data.Index>? {
        guard let first = data.range(of: needle) else { return nil }
        let remainingStart = first.upperBound
        if remainingStart < data.endIndex,
           data.range(of: needle, in: remainingStart..<data.endIndex) != nil {
            return nil
        }
        return first
    }

    private static func hexData(_ value: String) throws -> Data {
        guard value.count.isMultiple(of: 2) else {
            throw BuilderFailure.message("Invalid internal winemac patch data.")
        }
        var output = Data()
        var index = value.startIndex
        while index < value.endIndex {
            let end = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<end], radix: 16) else {
                throw BuilderFailure.message("Invalid internal winemac patch data.")
            }
            output.append(byte)
            index = end
        }
        return output
    }
}

public final class BattleBrothersBuilder {
    public static let version = "0.2.1"

    private let fileManager = FileManager.default
    private let options: BuildOptions
    private let runner: ProcessRunner

    public init(options: BuildOptions) {
        self.options = options
        runner = ProcessRunner(verbose: options.verbose)
    }

    public func build() throws -> BuildResult {
        try preflight()
        try fileManager.createDirectory(at: options.outputDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: options.cacheDirectory, withIntermediateDirectories: true)

        let work = fileManager.temporaryDirectory
            .appendingPathComponent("battle-brothers-macos-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        if options.verbose { print("  Work directory: \(work.path)") }
        defer {
            if options.keepWorkDirectory {
                print("  Kept work directory: \(work.path)")
            } else {
                try? fileManager.removeItem(at: work)
            }
        }

        let dependencies = DependencyStore(
            cache: options.cacheDirectory,
            overrideDirectory: options.dependencyDirectory,
            offline: options.offline,
            runner: runner
        )

        let gameRoot: URL?
        let gameVersion: String?
        switch options.source {
        case let .gameFiles(source):
            print("[1/8] Reading your game copy")
            let root = try prepareGameSource(source, in: work, dependencies: dependencies)
            try GameLayout.validateNoSymlinks(in: root)
            gameRoot = root
            gameVersion = GameLayout.detectedVersion(from: source)
        case .steam:
            print("[1/8] Preparing the Steam edition")
            gameRoot = nil
            gameVersion = nil
        }

        print("[2/8] Getting verified macOS runtime")
        let templateArchive = try dependencies.file(for: LockedDependencies.template)
        let engineArchive = try dependencies.file(for: LockedDependencies.engine)

        print("[3/8] Assembling Battle Brothers.app")
        let app = try assembleApp(
            work: work,
            gameVersion: gameVersion,
            templateArchive: templateArchive,
            engineArchive: engineArchive
        )

        print("[4/8] Initializing private Wine data")
        try initializePrefix(in: app)

        print("[5/8] Installing the OpenGL compatibility layer")
        try installCompatibility(in: app, work: work)

        print("[6/8] Adding your game or Steam bootstrap and locking file access")
        try hardenPrefix(in: app)
        if let gameRoot {
            try copyGame(from: gameRoot, into: app)
        }

        print("[7/8] Signing and verifying the app")
        try signAndVerify(app)

        print("[8/8] Writing the app and DMG")
        let result = try publish(app: app, gameVersion: gameVersion, work: work)
        print("\nBuilt successfully:")
        print("  App: \(result.app.path)")
        if let dmg = result.dmg { print("  DMG: \(dmg.path)") }
        print("  Report: \(result.report.path)")
        return result
    }

    private func preflight() throws {
        guard HostChecks.isSupportedMacOS else {
            throw BuilderFailure.message("macOS 13 or newer is required.")
        }
        guard HostChecks.isAppleSilicon else {
            throw BuilderFailure.message("This first release supports Apple Silicon Macs only.")
        }
        guard HostChecks.hasRosetta else {
            throw BuilderFailure.message(
                "Rosetta 2 is required. Install it with:\n/usr/sbin/softwareupdate --install-rosetta --agree-to-license"
            )
        }
        guard HostChecks.hasClang else {
            throw BuilderFailure.message("Xcode Command Line Tools are required. Install them with: xcode-select --install")
        }

        if case let .gameFiles(source) = options.source {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
                throw BuilderFailure.message("Game copy not found: \(source.path)")
            }
        }

        let capacity = try? fileManager.homeDirectoryForCurrentUser
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        let requiredCapacity: Int64 = switch options.source {
        case .gameFiles: 8_000_000_000
        case .steam: 12_000_000_000
        }
        if let capacity, capacity > 0, capacity < requiredCapacity {
            throw BuilderFailure.message(
                "At least \(requiredCapacity / 1_000_000_000) GB of free disk space is required for this build."
            )
        }
    }

    private func prepareGameSource(_ source: URL, in work: URL, dependencies: DependencyStore) throws -> URL {
        var isDirectory: ObjCBool = false
        fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            return try GameLayout.locateRoot(in: source)
        }

        if source.pathExtension.lowercased() == "exe" {
            guard source.lastPathComponent.lowercased() == "battlebrothers.exe" else {
                throw BuilderFailure.message("Select BattleBrothers.exe itself, not a Windows installer.")
            }
            return try GameLayout.locateRoot(in: source.deletingLastPathComponent().deletingLastPathComponent())
        }

        let supported = ["rar", "7z", "zip", "tar", "xz", "gz"]
        guard supported.contains(source.pathExtension.lowercased()) else {
            throw BuilderFailure.message("Unsupported input. Use a RAR, 7Z, ZIP, extracted folder, or BattleBrothers.exe.")
        }

        let sevenZip = try dependencies.sevenZipExecutable()
        let listing = try runner.run(sevenZip.path, ["l", "-slt", source.path]).output
        try GameLayout.validateSevenZipListing(listing)

        let extraction = work.appendingPathComponent("game", isDirectory: true)
        try fileManager.createDirectory(at: extraction, withIntermediateDirectories: true)
        try runner.run(sevenZip.path, ["x", "-y", "-bb0", "-o\(extraction.path)", source.path])
        return try GameLayout.locateRoot(in: extraction)
    }

    private func assembleApp(
        work: URL,
        gameVersion: String?,
        templateArchive: URL,
        engineArchive: URL
    ) throws -> URL {
        let templateRoot = work.appendingPathComponent("template", isDirectory: true)
        let engineRoot = work.appendingPathComponent("engine", isDirectory: true)
        try fileManager.createDirectory(at: templateRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: engineRoot, withIntermediateDirectories: true)
        try runner.run("/usr/bin/tar", ["-xf", templateArchive.path, "-C", templateRoot.path])
        try runner.run("/usr/bin/tar", ["-xf", engineArchive.path, "-C", engineRoot.path])

        let templateAppName = "Template-\(LockedDependencies.template.version).app"
        let originalApp = templateRoot.appendingPathComponent(templateAppName, isDirectory: true)
        let app = work.appendingPathComponent("Battle Brothers.app", isDirectory: true)
        let engine = engineRoot.appendingPathComponent("wswine.bundle", isDirectory: true)
        let installedEngine = app.appendingPathComponent("Contents/SharedSupport/wswine", isDirectory: true)
        guard fileManager.fileExists(atPath: originalApp.path) else {
            throw BuilderFailure.message("Verified template did not contain \(templateAppName).")
        }
        guard fileManager.fileExists(atPath: engine.appendingPathComponent("bin/wine").path) else {
            throw BuilderFailure.message("Verified engine archive did not contain wswine.bundle.")
        }

        try fileManager.moveItem(at: originalApp, to: app)
        try runner.run("/usr/bin/ditto", [engine.path, installedEngine.path])
        try removeWineDebugger(in: app)
        try configureInfoPlist(in: app, gameVersion: gameVersion)
        try installLauncher(in: app)
        try installIcon(in: app)
        return app
    }

    func configureInfoPlist(in app: URL, gameVersion: String?) throws {
        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        let data = try Data(contentsOf: plistURL)
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw BuilderFailure.message("The wrapper Info.plist is invalid.")
        }

        plist["CFBundleExecutable"] = "launcher"
        plist["CFBundleIdentifier"] = switch options.source {
        case .gameFiles: "io.github.kvyb.BattleBrothersForMacOS"
        case .steam: "io.github.kvyb.BattleBrothersForMacOS.Steam"
        }
        plist["CFBundleName"] = "Battle Brothers"
        plist["CFBundleDisplayName"] = "Battle Brothers"
        plist["CFBundleShortVersionString"] = gameVersion ?? Self.version
        plist["CFBundleVersion"] = "1"
        plist["CFBundleIconFile"] = "BattleBrothers.icns"
        plist["LSMinimumSystemVersion"] = "13.0"
        plist["Program Name and Path"] = switch options.source {
        case .gameFiles: "/BattleBrothers/win32/BattleBrothers.exe"
        case .steam: "/Program Files (x86)/Steam/steam.exe"
        }
        plist["DXMT"] = 0
        plist["DXVK"] = 0
        plist["D3DMETAL"] = 0
        plist["MOLTENVKCX"] = 0
        plist["Symlinks In User Folder"] = 0
        plist["WINEDEBUG"] = "-all"

        let removedKeys = [
            "NSBGOnly", "LSBackgroundOnly", "LSUIElement", "NSHighResolutionCapable",
            "Associations", "CFBundleDocumentTypes", "CLI Custom Commands",
            "NSAppTransportSecurity", "NSMainNibFile", "NSPrincipalClass",
            "NSBluetoothAlwaysUsageDescription", "NSBluetoothPeripheralUsageDescription",
            "NSCameraUsageDescription", "NSDesktopFolderUsageDescription",
            "NSDocumentsFolderUsageDescription", "NSDownloadsFolderUsageDescription",
            "NSMicrophoneUsageDescription", "NSNetworkVolumesUsageDescription",
            "NSRemovableVolumesUsageDescription", "Symlink Desktop", "Symlink Downloads",
            "Symlink My Documents", "Symlink My Music", "Symlink My Pictures",
            "Symlink My Videos", "Symlink Templates"
        ]
        for key in removedKeys { plist.removeValue(forKey: key) }

        let output = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try output.write(to: plistURL, options: .atomic)
    }

    private func installLauncher(in app: URL) throws {
        let launcher = app.appendingPathComponent("Contents/MacOS/launcher")
        if fileManager.fileExists(atPath: launcher.path) ||
            (try? launcher.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            try fileManager.removeItem(at: launcher)
        }
        try Launcher.script(for: options.source).write(to: launcher, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
    }

    private func installIcon(in app: URL) throws {
        let destination = app.appendingPathComponent("Contents/Resources/BattleBrothers.icns")
        try? fileManager.removeItem(at: destination)
        try fileManager.copyItem(at: CompatibilityResources.icon, to: destination)
    }

    private func initializePrefix(in app: URL) throws {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let prefix = contents.appendingPathComponent("SharedSupport/prefix", isDirectory: true)
        try fileManager.createDirectory(at: prefix, withIntermediateDirectories: true)
        let wine = contents.appendingPathComponent("SharedSupport/wswine/bin/wine")
        let wineserver = contents.appendingPathComponent("SharedSupport/wswine/bin/wineserver")
        let environment = wineEnvironment(contents: contents)
        try runner.run(wine.path, ["wineboot", "-u"], environment: environment)
        try runner.run(wine.path, [
            "reg", "add", "HKCU\\Software\\Wine\\Mac Driver",
            "/v", "RetinaMode", "/t", "REG_SZ", "/d", "N", "/f"
        ], environment: environment)
        for key in [
            "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AeDebug",
            "HKLM\\Software\\Wow6432Node\\Microsoft\\Windows NT\\CurrentVersion\\AeDebug"
        ] {
            try runner.run(wine.path, ["reg", "delete", key, "/v", "Debugger", "/f"], environment: environment)
            try runner.run(wine.path, [
                "reg", "add", key, "/v", "Auto", "/t", "REG_SZ", "/d", "0", "/f"
            ], environment: environment)
        }
        try runner.run(wineserver.path, ["-w"], environment: environment)
    }

    private func removeWineDebugger(in app: URL) throws {
        for path in [
            "Contents/SharedSupport/wswine/lib/wine/i386-windows/winedbg.exe",
            "Contents/SharedSupport/wswine/lib/wine/x86_64-windows/winedbg.exe"
        ] {
            let debugger = app.appendingPathComponent(path)
            if fileManager.fileExists(atPath: debugger.path) {
                try fileManager.removeItem(at: debugger)
            }
        }
    }

    private func installCompatibility(in app: URL, work: URL) throws {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let source = work.appendingPathComponent("rgtc_gl.c")
        let facade = contents.appendingPathComponent("SharedSupport/rgtc_gl.dylib")
        try CompatibilityResources.facadeSource().write(to: source, atomically: true, encoding: .utf8)
        try runner.run("/usr/bin/xcrun", [
            "clang", "-O2", "-Wall", "-Wno-deprecated-declarations",
            "-arch", "x86_64", "-arch", "arm64", "-dynamiclib",
            "-install_name", WinemacPatcher.facadePath,
            "-reexport_framework", "OpenGL",
            "-o", facade.path, source.path
        ])

        let winemac = contents.appendingPathComponent("SharedSupport/wswine/lib/wine/x86_64-unix/winemac.so")
        try WinemacPatcher.patch(Data(contentsOf: winemac)).write(to: winemac, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: winemac.path)
        _ = try? runner.run("/usr/bin/codesign", ["--remove-signature", winemac.path])
        try runner.run("/usr/bin/codesign", ["--force", "--sign", "-", winemac.path])
    }

    private func hardenPrefix(in app: URL) throws {
        let prefix = app.appendingPathComponent("Contents/SharedSupport/prefix", isDirectory: true)
        let dosDevices = prefix.appendingPathComponent("dosdevices", isDirectory: true)
        try fileManager.createDirectory(at: dosDevices, withIntermediateDirectories: true)

        for item in try fileManager.contentsOfDirectory(at: dosDevices, includingPropertiesForKeys: nil) {
            if item.lastPathComponent.lowercased() != "c:" {
                try fileManager.removeItem(at: item)
            }
        }

        let cDrive = dosDevices.appendingPathComponent("c:")
        if fileManager.fileExists(atPath: cDrive.path) ||
            (try? cDrive.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            try fileManager.removeItem(at: cDrive)
        }
        try fileManager.createSymbolicLink(atPath: cDrive.path, withDestinationPath: "../drive_c")

        let users = prefix.appendingPathComponent("drive_c/users", isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: users,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for case let item as URL in enumerator {
            if try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                enumerator.skipDescendants()
                try fileManager.removeItem(at: item)
                try fileManager.createDirectory(at: item, withIntermediateDirectories: true)
            }
        }
    }

    private func copyGame(from gameRoot: URL, into app: URL) throws {
        let destination = app.appendingPathComponent(
            "Contents/SharedSupport/prefix/drive_c/BattleBrothers",
            isDirectory: true
        )
        try runner.run("/usr/bin/ditto", [gameRoot.path, destination.path])
    }

    private func signAndVerify(_ app: URL) throws {
        let signature = app.appendingPathComponent("Contents/_CodeSignature")
        if fileManager.fileExists(atPath: signature.path) {
            try fileManager.removeItem(at: signature)
        }
        try runner.run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path])
        try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])

        var required = [
            "Contents/SharedSupport/rgtc_gl.dylib",
            "Contents/Resources/BattleBrothers.icns"
        ]
        if case .gameFiles = options.source {
            required.append("Contents/SharedSupport/prefix/drive_c/BattleBrothers/win32/BattleBrothers.exe")
            required.append("Contents/SharedSupport/prefix/drive_c/BattleBrothers/data/data_001.dat")
        }
        for path in required where !fileManager.fileExists(atPath: app.appendingPathComponent(path).path) {
            throw BuilderFailure.message("Verification failed: \(path) is missing.")
        }

        let winemac = app.appendingPathComponent("Contents/SharedSupport/wswine/lib/wine/x86_64-unix/winemac.so")
        let winemacData = try Data(contentsOf: winemac)
        guard winemacData.range(of: Data(WinemacPatcher.facadePath.utf8)) != nil else {
            throw BuilderFailure.message("Verification failed: the OpenGL compatibility driver is not patched.")
        }
        let dosDevices = app.appendingPathComponent("Contents/SharedSupport/prefix/dosdevices")
        let mappings = try fileManager.contentsOfDirectory(atPath: dosDevices.path)
        guard mappings == ["c:"] else {
            throw BuilderFailure.message("Verification failed: unexpected host drive mappings remain.")
        }
        let debuggerPaths = [
            "Contents/SharedSupport/wswine/lib/wine/i386-windows/winedbg.exe",
            "Contents/SharedSupport/wswine/lib/wine/x86_64-windows/winedbg.exe"
        ]
        guard debuggerPaths.allSatisfy({ !fileManager.fileExists(atPath: app.appendingPathComponent($0).path) }) else {
            throw BuilderFailure.message("Verification failed: the Wine crash debugger is still present.")
        }
        let systemRegistry = try String(
            contentsOf: app.appendingPathComponent("Contents/SharedSupport/prefix/system.reg"),
            encoding: .utf8
        )
        guard !systemRegistry.contains("\"Debugger\"=\"winedbg") else {
            throw BuilderFailure.message("Verification failed: automatic Wine crash debugging is still registered.")
        }
    }

    private func publish(app: URL, gameVersion: String?, work: URL) throws -> BuildResult {
        let outputApp = options.outputDirectory.appendingPathComponent("Battle Brothers.app", isDirectory: true)
        let dmgName: String
        if case .steam = options.source {
            dmgName = "Battle-Brothers-Steam-macOS.dmg"
        } else {
            dmgName = gameVersion.map { "Battle-Brothers-macOS-v\($0).dmg" } ?? "Battle-Brothers-macOS.dmg"
        }
        let outputDMG = options.outputDirectory.appendingPathComponent(dmgName)
        let reportURL = options.outputDirectory.appendingPathComponent("BUILD-REPORT.txt")

        try prepareOutput(outputApp)
        if options.createDMG { try prepareOutput(outputDMG) }
        if fileManager.fileExists(atPath: reportURL.path), !options.force {
            throw BuilderFailure.message("Output already exists: \(reportURL.path). Use --force to replace it.")
        }
        try? fileManager.removeItem(at: reportURL)

        try runner.run("/usr/bin/ditto", [app.path, outputApp.path])
        var report = buildReport(gameVersion: gameVersion, dmgSHA: nil)
        try report.write(to: reportURL, atomically: true, encoding: .utf8)

        var dmg: URL?
        if options.createDMG {
            let dmgRoot = work.appendingPathComponent("dmg", isDirectory: true)
            try fileManager.createDirectory(at: dmgRoot, withIntermediateDirectories: true)
            try runner.run("/usr/bin/ditto", [outputApp.path, dmgRoot.appendingPathComponent("Battle Brothers.app").path])
            try DmgReadme.text(for: options.source)
                .write(to: dmgRoot.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
            try report.write(to: dmgRoot.appendingPathComponent("BUILD-REPORT.txt"), atomically: true, encoding: .utf8)
            try fileManager.createSymbolicLink(
                at: dmgRoot.appendingPathComponent("Applications"),
                withDestinationURL: URL(fileURLWithPath: "/Applications", isDirectory: true)
            )
            try runner.run("/usr/bin/hdiutil", [
                "create", "-volname", "Battle Brothers macOS", "-srcfolder", dmgRoot.path,
                "-ov", "-format", "UDZO", outputDMG.path
            ])
            let dmgSHA = try sha256(of: outputDMG)
            report = buildReport(gameVersion: gameVersion, dmgSHA: dmgSHA)
            try report.write(to: reportURL, atomically: true, encoding: .utf8)
            dmg = outputDMG
        }
        return BuildResult(app: outputApp, dmg: dmg, report: reportURL)
    }

    private func prepareOutput(_ url: URL) throws {
        if fileManager.fileExists(atPath: url.path) {
            guard options.force else {
                throw BuilderFailure.message("Output already exists: \(url.path). Use --force to replace it.")
            }
            try fileManager.removeItem(at: url)
        }
    }

    private func buildReport(gameVersion: String?, dmgSHA: String?) -> String {
        var lines = [
            "Battle Brothers for macOS - local build report",
            "",
            "Builder: \(Self.version)",
            "Game version label: \(gameVersion ?? "not detected")",
            "Input: \(sourceReportLabel)",
            "Template: \(LockedDependencies.template.version)",
            "Template SHA-256: \(LockedDependencies.template.sha256)",
            "Wine runtime: \(LockedDependencies.engine.version)",
            "Wine SHA-256: \(LockedDependencies.engine.sha256)",
            "Renderer: WineD3D / Apple OpenGL compatibility facade",
            "Wine crash debugger: removed",
            "Host drive mappings: C: only",
            "Code signature: ad hoc, verified",
            "Game launched during build: no"
        ]
        if let dmgSHA { lines.append("DMG SHA-256: \(dmgSHA)") }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private var sourceReportLabel: String {
        switch options.source {
        case .gameFiles: "local user-provided copy (path intentionally omitted)"
        case .steam: "Steam client bootstrap (game downloaded from the user's Steam account)"
        }
    }

    private func wineEnvironment(contents: URL) -> [String: String] {
        [
            "WINEPREFIX": contents.appendingPathComponent("SharedSupport/prefix").path,
            "PATH": contents.appendingPathComponent("SharedSupport/wswine/bin").path + ":/usr/bin:/bin",
            "DYLD_FALLBACK_LIBRARY_PATH": contents.appendingPathComponent("SharedSupport/wswine/lib").path + ":" + contents.appendingPathComponent("Frameworks").path,
            "WINEDLLOVERRIDES": "opengl32=b;mscoree,mshtml=",
            "WINEARCH": "win64",
            "WINEESYNC": "1",
            "WINEMSYNC": "1",
            "WINEDEBUG": "-all"
        ]
    }
}

private final class DependencyStore {
    private let cache: URL
    private let overrideDirectory: URL?
    private let offline: Bool
    private let runner: ProcessRunner
    private let fileManager = FileManager.default

    init(cache: URL, overrideDirectory: URL?, offline: Bool, runner: ProcessRunner) {
        self.cache = cache
        self.overrideDirectory = overrideDirectory
        self.offline = offline
        self.runner = runner
    }

    func file(for dependency: LockedDependency) throws -> URL {
        if let overrideDirectory {
            let override = overrideDirectory.appendingPathComponent(dependency.fileName)
            if fileManager.fileExists(atPath: override.path) {
                try verify(override, dependency: dependency)
                return override
            }
        }

        let cached = cache.appendingPathComponent(dependency.fileName)
        if fileManager.fileExists(atPath: cached.path) {
            do {
                try verify(cached, dependency: dependency)
                return cached
            } catch {
                guard !offline else { throw error }
                try fileManager.removeItem(at: cached)
            }
        }

        guard !offline else {
            throw BuilderFailure.message("Missing offline dependency: \(dependency.fileName)")
        }

        print("  Downloading \(dependency.name) \(dependency.version)")
        let temporary = cache.appendingPathComponent(".\(dependency.fileName).download")
        try? fileManager.removeItem(at: temporary)
        do {
            try runner.run("/usr/bin/curl", [
                "--fail", "--location", "--progress-bar",
                "--output", temporary.path, dependency.url.absoluteString
            ])
            try verify(temporary, dependency: dependency)
            try fileManager.moveItem(at: temporary, to: cached)
            return cached
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    func sevenZipExecutable() throws -> URL {
        let archive = try file(for: LockedDependencies.sevenZip)
        let toolRoot = cache.appendingPathComponent("7zip-\(LockedDependencies.sevenZip.version)", isDirectory: true)
        let executable = toolRoot.appendingPathComponent("7zz")
        if fileManager.isExecutableFile(atPath: executable.path) { return executable }

        try? fileManager.removeItem(at: toolRoot)
        try fileManager.createDirectory(at: toolRoot, withIntermediateDirectories: true)
        try runner.run("/usr/bin/tar", ["-xf", archive.path, "-C", toolRoot.path])
        guard fileManager.fileExists(atPath: executable.path) else {
            throw BuilderFailure.message("7-Zip archive did not contain 7zz.")
        }
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return executable
    }

    private func verify(_ file: URL, dependency: LockedDependency) throws {
        let actual = try sha256(of: file)
        guard actual == dependency.sha256 else {
            throw BuilderFailure.message(
                "Checksum mismatch for \(dependency.fileName).\nExpected: \(dependency.sha256)\nActual:   \(actual)"
            )
        }
    }
}

public enum Launcher {
    public static func script(for source: BuildSource) -> String {
        switch source {
        case .gameFiles: gameFilesScript
        case .steam: steamScript
        }
    }

    public static let gameFilesScript = #"""
#!/bin/sh

CONTENTS_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PREFIX="$CONTENTS_DIR/SharedSupport/prefix"
WINDOWS_USER=""
for USER_DIR in "$PREFIX"/drive_c/users/*; do
  [ -d "$USER_DIR" ] || continue
  [ "$(basename "$USER_DIR")" = "Public" ] && continue
  WINDOWS_USER="$(basename "$USER_DIR")"
  break
done
[ -n "$WINDOWS_USER" ] || WINDOWS_USER="$(id -un)"

LOG_DIR="$PREFIX/drive_c/users/$WINDOWS_USER/AppData/Roaming/Battle Brothers/macOS-wrapper"
BUNDLED_FACADE="$CONTENTS_DIR/SharedSupport/rgtc_gl.dylib"
SYSTEM_FACADE="/Users/Shared/rgtc_gl.dylib"
mkdir -p "$LOG_DIR"

if [ ! -f "$SYSTEM_FACADE" ] || ! /usr/bin/cmp -s "$BUNDLED_FACADE" "$SYSTEM_FACADE"; then
  /usr/bin/ditto "$BUNDLED_FACADE" "$SYSTEM_FACADE" || exit 1
fi

export WINEPREFIX="$PREFIX"
export PATH="$CONTENTS_DIR/SharedSupport/wswine/bin:/usr/bin:/bin"
export DYLD_FALLBACK_LIBRARY_PATH="$CONTENTS_DIR/SharedSupport/wswine/lib:$CONTENTS_DIR/Frameworks"
export WINEDLLOVERRIDES="opengl32=b;mscoree,mshtml="
export WINEESYNC=1
export WINEMSYNC=1
export WINEDEBUG=-all
unset GALLIUM_DRIVER MESA_LOADER_DRIVER_OVERRIDE LIBGL_ALWAYS_SOFTWARE
unset DXMT_LOG_LEVEL DXMT_LOG_PATH

cd "$PREFIX/drive_c/BattleBrothers/win32" || exit 1
exec "$CONTENTS_DIR/SharedSupport/wswine/bin/wine" \
  'C:\BattleBrothers\win32\BattleBrothers.exe' \
  "$@" >> "$LOG_DIR/launcher.log" 2>&1
"""#

    public static var steamScript: String {
        steamScriptTemplate
            .replacingOccurrences(of: "__STEAM_INSTALLER_URL__", with: LockedDependencies.steamInstaller.url.absoluteString)
            .replacingOccurrences(of: "__STEAM_INSTALLER_SHA256__", with: LockedDependencies.steamInstaller.sha256)
    }

    private static let steamScriptTemplate = #"""
#!/bin/sh

CONTENTS_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PREFIX="$CONTENTS_DIR/SharedSupport/prefix"
WINE="$CONTENTS_DIR/SharedSupport/wswine/bin/wine"
WINDOWS_USER=""
for USER_DIR in "$PREFIX"/drive_c/users/*; do
  [ -d "$USER_DIR" ] || continue
  [ "$(basename "$USER_DIR")" = "Public" ] && continue
  WINDOWS_USER="$(basename "$USER_DIR")"
  break
done
[ -n "$WINDOWS_USER" ] || WINDOWS_USER="$(id -un)"

LOG_DIR="$PREFIX/drive_c/users/$WINDOWS_USER/AppData/Roaming/Battle Brothers/macOS-wrapper"
BUNDLED_FACADE="$CONTENTS_DIR/SharedSupport/rgtc_gl.dylib"
SYSTEM_FACADE="/Users/Shared/rgtc_gl.dylib"
STEAM_DIR="$PREFIX/drive_c/Program Files (x86)/Steam"
STEAM_EXE="$STEAM_DIR/steam.exe"
APP_MANIFEST="$STEAM_DIR/steamapps/appmanifest_365360.acf"
SETUP_DIR="$PREFIX/drive_c/users/$WINDOWS_USER/AppData/Local/Temp"
SETUP="$SETUP_DIR/SteamSetup.exe"

mkdir -p "$LOG_DIR"
if [ ! -f "$SYSTEM_FACADE" ] || ! /usr/bin/cmp -s "$BUNDLED_FACADE" "$SYSTEM_FACADE"; then
  /usr/bin/ditto "$BUNDLED_FACADE" "$SYSTEM_FACADE" || exit 1
fi

export WINEPREFIX="$PREFIX"
export PATH="$CONTENTS_DIR/SharedSupport/wswine/bin:/usr/bin:/bin"
export DYLD_FALLBACK_LIBRARY_PATH="$CONTENTS_DIR/SharedSupport/wswine/lib:$CONTENTS_DIR/Frameworks"
export WINEDLLOVERRIDES="opengl32=b;mscoree,mshtml="
export WINEESYNC=1
export WINEMSYNC=1
export WINEDEBUG=-all
unset GALLIUM_DRIVER MESA_LOADER_DRIVER_OVERRIDE LIBGL_ALWAYS_SOFTWARE
unset DXMT_LOG_LEVEL DXMT_LOG_PATH

show_message() {
  /usr/bin/osascript - "$1" <<'APPLESCRIPT'
on run argv
  display dialog (item 1 of argv) with title "Battle Brothers for macOS" buttons {"OK"} default button "OK"
end run
APPLESCRIPT
}

if [ ! -f "$STEAM_EXE" ]; then
  show_message "First launch will install Valve's official Steam client. Sign in to the account that owns Battle Brothers when Steam opens."
  mkdir -p "$SETUP_DIR"

  if ! /usr/bin/curl --fail --location --retry 3 --retry-all-errors --progress-bar --output "$SETUP" \
    '__STEAM_INSTALLER_URL__'; then
    show_message "Steam could not be downloaded. Check your internet connection and open Battle Brothers again."
    exit 1
  fi

  ACTUAL_SHA="$(/usr/bin/shasum -a 256 "$SETUP" | /usr/bin/awk '{print $1}')"
  if [ "$ACTUAL_SHA" != '__STEAM_INSTALLER_SHA256__' ]; then
    rm -f "$SETUP"
    show_message "Valve changed the Steam installer. For safety, update Battle Brothers for macOS before trying again."
    exit 1
  fi

  if ! "$WINE" "$SETUP" /S >> "$LOG_DIR/launcher.log" 2>&1; then
    show_message "Steam installation failed. Open Battle Brothers again to retry."
    exit 1
  fi
  rm -f "$SETUP"

  if [ ! -f "$STEAM_EXE" ]; then
    show_message "Steam installation did not finish. Open Battle Brothers again to retry."
    exit 1
  fi
fi

cd "$STEAM_DIR" || exit 1

if [ ! -f "$APP_MANIFEST" ]; then
  show_message "Steam will open the Battle Brothers install screen. Sign in, install the game, then open this app again to play."
  exec "$WINE" "$STEAM_EXE" 'steam://install/365360' >> "$LOG_DIR/launcher.log" 2>&1
fi

exec "$WINE" "$STEAM_EXE" -applaunch 365360 "$@" >> "$LOG_DIR/launcher.log" 2>&1
"""#
}

private enum DmgReadme {
    static func text(for source: BuildSource) -> String {
        switch source {
        case .gameFiles:
            """
            BATTLE BROTHERS FOR MACOS

            1. Drag Battle Brothers.app to Applications.
            2. Open it.
            3. If macOS blocks the first launch, right-click the app and choose Open.

            Back up saves before replacing this app. They are stored under:
            Contents/SharedSupport/prefix/drive_c/users/<user>/AppData/Roaming/Battle Brothers/

            This is an unofficial compatibility wrapper built from your own Windows copy.
            Do not redistribute this DMG because it contains your copy of the game.
            """
        case .steam:
            """
            BATTLE BROTHERS FOR MACOS - STEAM

            1. Drag Battle Brothers.app to Applications.
            2. Open it.
            3. Steam installs. Sign in and install Battle Brothers when prompted.
            4. Open Battle Brothers.app again to play.

            Your password and Steam Guard stay inside Valve's Steam client.
            This is an unofficial compatibility wrapper. No game files are included.
            """
        }
    }
}

public func sha256(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
        hasher.update(data: data)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}
