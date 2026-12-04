import AppKit
import Darwin
import MachO
import OSLog

private let updateLog = Logger(subsystem: "ai.still.context", category: "updates")

struct StillUpdateState: Encodable {
    let version: String
    let automatic: Bool
    let phase: String
    let message: String
}

// Relaunch waits for preparation to release any mounted image before AppKit quits.
final class UpdateCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func start(_ child: Process) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try child.run()
            process = child
        }
    }

    func clear() { lock.withLock { process = nil } }

    func cancel() {
        lock.withLock {
            cancelled = true
            if let process, process.isRunning { process.terminate() }
        }
    }
}

struct StillUpdatePackage {
    static let repository = "tanchaowen84/still"
    static let appID = "ai.still.context"
    static let imageID = "ai.still.context.update-image"
    static let directoryPrefix = ".still-update-"
    static let ghPaths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
    #if arch(arm64)
    static let assetName = "Still-arm64.dmg"
    private static let architecture = CPU_TYPE_ARM64
    #else
    static let assetName = "Still-x86_64.dmg"
    private static let architecture = CPU_TYPE_X86_64
    #endif

    struct Release: Decodable {
        struct Asset: Decodable { let name: String }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    struct Version: Comparable {
        let parts: [UInt]
        init?(_ text: String) {
            let fields = text.split(separator: ".", omittingEmptySubsequences: false)
            guard fields.count == 3 else { return nil }
            let numbers = fields.compactMap { field -> UInt? in
                guard !field.isEmpty, field.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return UInt(field)
            }
            guard numbers.count == 3 else { return nil }
            parts = numbers
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.parts.lexicographicallyPrecedes(rhs.parts)
        }
    }

    let app: URL
    let version: String
    var directory: URL { app.deletingLastPathComponent() }

    static func newerRelease(_ release: Release, than installed: String) throws -> String? {
        guard !release.draft, !release.prerelease else { return nil }
        guard release.tag_name.hasPrefix("v"),
              let available = Version(String(release.tag_name.dropFirst())), let current = Version(installed) else {
            throw StillError("无法识别 Still 的发布版本。")
        }
        guard available > current else { return nil }
        guard release.assets.contains(where: { $0.name == assetName }) else {
            throw StillError("新版没有适用于这台 Mac 的更新包。")
        }
        return String(release.tag_name.dropFirst())
    }

    static func command(_ executable: String, _ arguments: [String], failure: String, cancellation: UpdateCancellation? = nil) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        process.environment = environment
        do {
            if let cancellation { try cancellation.start(process) }
            else { try process.run() }
        } catch is CancellationError { throw CancellationError() }
        catch { throw StillError(failure) }
        defer { cancellation?.clear() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if cancellation?.isCancelled == true { throw CancellationError() }
        guard process.terminationStatus == 0 else { throw StillError(failure) }
        return data
    }

    static func verify(_ file: URL, identifier: String) throws {
        let requirement = StillSigningPolicy.requirement.replacingOccurrences(of:"identifier \""+appID+"\"", with:"identifier \""+identifier+"\"")
        _ = try command("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R", "="+requirement, file.path],
                        failure:"更新包的签名校验失败。")
    }

    static func validateApp(_ app: URL, installed: Bundle, expectedVersion: String? = nil) throws -> String {
        try verify(app, identifier: appID)
        guard let candidate = Bundle(url:app), let available = candidate.infoDictionary?["CFBundleShortVersionString"] as? String,
              expectedVersion == nil || expectedVersion == available,
              let newVersion = Version(available),
              let installedText = installed.infoDictionary?["CFBundleShortVersionString"] as? String,
              let oldVersion = Version(installedText), newVersion > oldVersion,
              let buildText = candidate.infoDictionary?["CFBundleVersion"] as? String, let build = UInt(buildText),
              let oldBuildText = installed.infoDictionary?["CFBundleVersion"] as? String, let oldBuild = UInt(oldBuildText),
              build > oldBuild, candidate.executableURL != nil else {
            throw StillError("更新包版本与本机或发布记录不匹配。")
        }
        let fields = (candidate.infoDictionary?["LSMinimumSystemVersion"] as? String ?? "").split(separator: ".",omittingEmptySubsequences:false)
        let minimum = fields.compactMap { Int($0) }
        guard candidate.executableArchitectures?.contains(NSNumber(value:architecture)) == true,
              let major = minimum.first, minimum.count == fields.count, minimum.count <= 3,
              minimum.allSatisfy({ $0 >= 0 }),
              ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
                majorVersion:major, minorVersion:minimum.count > 1 ? minimum[1] : 0, patchVersion:minimum.count > 2 ? minimum[2] : 0)) else {
            throw StillError("这版更新不支持当前的 Mac。")
        }
        return available
    }

    static func fetch(installedURL: URL, cancellation: UpdateCancellation) throws -> Self? {
        guard let installed = Bundle(url:installedURL),
              let version = installed.infoDictionary?["CFBundleShortVersionString"] as? String else {
            throw StillError("无法读取当前 Still 版本。")
        }
        guard let gh = ghPaths.first(where: { FileManager.default.isExecutableFile(atPath:$0) }) else {
            throw StillError("需要已登录私有仓库的 GitHub CLI 才能获取更新。")
        }
        let response = try command(gh, ["api", "--hostname", "github.com", "repos/\(repository)/releases/latest"],
                                   failure:"无法读取私有发布，请检查网络和 GitHub CLI 登录。", cancellation:cancellation)
        let release = try JSONDecoder().decode(Release.self, from:response)
        guard let available = try newerRelease(release, than:version) else { return nil }

        let files = FileManager.default
        let directory = installedURL.deletingLastPathComponent().appendingPathComponent(directoryPrefix+UUID().uuidString)
        do { try files.createDirectory(at:directory, withIntermediateDirectories:false, attributes:[.posixPermissions:0o700]) }
        catch { throw StillError("当前 Still 所在目录不可写，无法安装更新。") }

        let image = directory.appendingPathComponent(assetName)
        let volume = directory.appendingPathComponent("volume")
        let candidate = directory.appendingPathComponent("Still.app")
        var mounted = false
        var prepared = false
        defer {
            if mounted { try? detach(volume) }
            if !prepared { try? files.removeItem(at:directory) }
        }
        _ = try command(gh, ["release", "download", release.tag_name, "--repo", "github.com/"+repository,
                             "--pattern", assetName, "--output", image.path], failure:"未能下载 Still 更新。", cancellation:cancellation)
        try verify(image, identifier:imageID)
        try files.createDirectory(at:volume, withIntermediateDirectories:false)
        _ = try command("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", volume.path, image.path],
                        failure:"无法打开已签名的 Still 更新镜像。")
        mounted = true
        try files.copyItem(at:volume.appendingPathComponent("Still.app"), to:candidate)
        try detach(volume)
        mounted = false
        try files.removeItem(at:image)
        if files.fileExists(atPath:volume.path) { try files.removeItem(at:volume) }
        _ = try validateApp(candidate, installed:installed, expectedVersion:available)
        prepared = true
        return Self(app:candidate, version:available)
    }

    private static func detach(_ volume: URL) throws {
        _ = try command("/usr/bin/hdiutil", ["detach",volume.path], failure:"无法卸载 Still 更新镜像。")
    }

    static func apply(candidate: URL, pid: pid_t, relaunch: Bool) throws {
        let installed = Bundle.main
        let current = installed.bundleURL.resolvingSymlinksInPath()
        guard pid > 1, pid != getpid() else { throw StillError("Still 更新进程无效。") }
        let deadline = Date().addingTimeInterval(15)
        while kill(pid, 0) == 0 && Date() < deadline { Thread.sleep(forTimeInterval:0.1) }
        guard kill(pid, 0) != 0, errno == ESRCH else { throw StillError("Still 尚未退出。") }

        let directory = candidate.deletingLastPathComponent()
        func exchange() throws {
            guard renameatx_np(AT_FDCWD, current.path, AT_FDCWD, candidate.path, UInt32(RENAME_SWAP)) == 0 else {
                throw StillError("无法替换 Still。")
            }
        }

        do {
            let suffix = directory.lastPathComponent.dropFirst(directoryPrefix.count)
            guard candidate.lastPathComponent == "Still.app", candidate.path == candidate.resolvingSymlinksInPath().path,
                  directory.deletingLastPathComponent().path == current.deletingLastPathComponent().path,
                  directory.lastPathComponent.hasPrefix(directoryPrefix), UUID(uuidString:String(suffix)) != nil else {
                throw StillError("Still 更新路径无效。")
            }
            let next = try validateApp(candidate, installed:installed)
            try exchange()
            if relaunch {
                do { _ = try command("/usr/bin/open", ["-n",current.path], failure:"无法重新打开更新后的 Still。") }
                catch {
                    try exchange()
                    throw error
                }
            }
            updateLog.notice("Installed signed Still update \(next, privacy:.public)")
            do { try FileManager.default.removeItem(at:candidate) }
            catch { updateLog.error("Installed Still update, but could not remove the previous bundle") }
            _ = rmdir(directory.path)
        } catch {
            if relaunch { _ = try? command("/usr/bin/open", ["-n",current.path], failure:"无法重新打开 Still。") }
            throw error
        }
    }
}

@MainActor
final class StillUpdater {
    private let preference = "StillAutomaticUpdates"
    private let interval: TimeInterval = 6 * 60 * 60
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var cancellation: UpdateCancellation?
    private var package: StillUpdatePackage?
    private var manuallyRequested = false
    private var installing = false
    private var phase = "idle"
    private var message = "新版下载后将在退出 Still 时安装。"
    var didChange: (() -> Void)?

    private var automatic: Bool { UserDefaults.standard.object(forKey:preference) as? Bool ?? true }
    var state: StillUpdateState {
        StillUpdateState(version:Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                         automatic:automatic, phase:phase, message:message)
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval:interval, repeats:true) { [weak self] _ in
            Task { @MainActor in self?.check(manual:false) }
        }
        check(manual:false)
    }

    func setAutomatic(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey:preference)
        if enabled {
            check(manual:false)
        } else if let package, !manuallyRequested, !installing {
            try? FileManager.default.removeItem(at:package.directory)
            self.package = nil
            phase = "idle"
            message = "自动更新已关闭。"
        }
        didChange?()
    }

    func check(manual: Bool) {
        guard (manual || automatic), task == nil, !installing, package == nil else { return }
        phase = "checking"
        message = "正在检查并下载更新…"
        didChange?()
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let token = UpdateCancellation()
        cancellation = token
        task = Task {
            defer { task = nil; cancellation = nil; didChange?() }
            do {
                let found = try await Task.detached(priority:.utility) {
                    try StillUpdatePackage.fetch(installedURL:app, cancellation:token)
                }.value
                guard let found else {
                    phase = "latest"
                    message = "你已是最新版本。"
                    return
                }
                if token.isCancelled || (!manual && !automatic) {
                    try FileManager.default.removeItem(at:found.directory)
                    phase = "idle"
                    message = "自动更新已关闭。"
                    return
                }
                package = found
                manuallyRequested = manual
                phase = "ready"
                message = "已下载 \(found.version)，退出 Still 时会安装。"
                updateLog.notice("Downloaded signed Still update \(found.version, privacy:.public)")
            } catch is CancellationError {
                phase = "idle"
            } catch {
                phase = "error"
                message = (error as? StillError)?.localizedDescription ?? "暂时无法完成 Still 更新。"
                updateLog.error("Still update check failed")
            }
        }
    }

    func scheduleInstall(relaunch: Bool) throws {
        guard let package, let executable = Bundle.main.executableURL, !installing else { return }
        let helper = Process()
        helper.executableURL = executable
        helper.arguments = ["--apply-still-update", package.app.path, String(getpid()), relaunch ? "restart" : "quit"]
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do { try helper.run() }
        catch { throw StillError("无法启动 Still 更新，请稍后重试。") }
        installing = true
    }

    func deferQuitIfChecking(_ finish: @escaping () -> Void) -> Bool {
        guard let task else { return false }
        cancellation?.cancel()
        Task { await task.value; finish() }
        return true
    }

    func finishOnQuit() {
        timer?.invalidate()
        do { try scheduleInstall(relaunch:false) }
        catch { updateLog.error("Could not start installer while quitting") }
    }
}
