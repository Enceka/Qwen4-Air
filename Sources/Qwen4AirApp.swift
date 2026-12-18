import AppKit
import Darwin
import SwiftUI

private let contextOptions = [4096, 8192, 16384, 32768, 65536, 131072, 204800, 262144]
private let defaultModelID = "local/qwen4-35b-a3b"

struct SplashStatus: Decodable {
    let ready: Bool
    let maximum_context_tokens: Int?
    let vision: Bool?
    let thermal_state: String?
    let capabilities: Capabilities?
    let streamed_experts: StreamedExperts?

    struct Capabilities: Decodable {
        let max_context_tokens: Int?
    }

    struct StreamedExperts: Decodable {
        let slots: Int?
        let experts: Int?
        let resident: Int?
    }
}

struct LiveServiceInfo: Equatable {
    let ready: Bool
    let maxContext: Int
    let vision: Bool
    let thermalState: String?
    let expertSlots: Int?
    let expertTotal: Int?
}

struct HardwareProfile {
    let memoryGB: Int
    let recommendedContext: Int
    let recommendedMaxMemory: String
    let recommendedKvFormat: String
    let recommendedPleMemory: String

    static func detect() -> HardwareProfile {
        let bytes = ProcessInfo.processInfo.physicalMemory
        let gb = max(8, Int((Double(bytes) / 1_073_741_824.0).rounded()))
        if gb <= 18 {
            return HardwareProfile(
                memoryGB: gb,
                recommendedContext: 65536,
                recommendedMaxMemory: "7680M",
                recommendedKvFormat: "nvfp4",
                recommendedPleMemory: "64M"
            )
        } else if gb <= 28 {
            return HardwareProfile(
                memoryGB: gb,
                recommendedContext: 131072,
                recommendedMaxMemory: "16384M",
                recommendedKvFormat: "nvfp4",
                recommendedPleMemory: "128M"
            )
        } else {
            return HardwareProfile(
                memoryGB: gb,
                recommendedContext: 131072,
                recommendedMaxMemory: "auto",
                recommendedKvFormat: "int8",
                recommendedPleMemory: "auto"
            )
        }
    }
}

enum EngineBadgeKind {
    case optimized
    case stock
    case custom
    case missing
}

@MainActor
final class Qwen4AirSession: ObservableObject {
    let hardware = HardwareProfile.detect()

    // Inference configuration
    @Published var context: Int { didSet { persistIfReady() } }
    @Published var effort: String = "off" { didSet { persistIfReady() } }
    @Published var vision: Bool = true { didSet { persistIfReady() } }
    @Published var maxMemory: String { didSet { persistIfReady() } }
    @Published var kvFormat: String { didSet { persistIfReady() } }
    @Published var pleMemory: String { didSet { persistIfReady() } }
    @Published var diskCache: Bool = false { didSet { persistIfReady() } }
    @Published var openOnStart: Bool = true { didSet { persistIfReady() } }

    // Paths & server configuration
    @Published var modelPath: String = "" { didSet { persistIfReady() } }
    @Published var draftPath: String = "" { didSet { persistIfReady() } }
    @Published var mmprojPath: String = "" { didSet { persistIfReady() } }
    @Published var customEnginePath: String = "" { didSet { persistIfReady() } }
    @Published var portText: String = "18080" { didSet { persistIfReady() } }
    @Published var customAlias: String = "" { didSet { persistIfReady() } }

    // UI & runtime state
    @Published var showAdvanced: Bool = false
    @Published private(set) var launching = false
    @Published private(set) var stopping = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var liveInfo: LiveServiceInfo?
    @Published var copiedAPI = false

    private var readyToPersist = false

    private let appSupportDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Qwen4-Air")
    private let splashLibexec = URL(fileURLWithPath: "/opt/homebrew/opt/splash/libexec")
    private let http = URLSession(configuration: .ephemeral)
    private var child: Process?
    private var lockHandle: FileHandle?
    private var logHandle: FileHandle?
    private var monitorTask: Task<Void, Never>?
    private var openPending = false
    var didStop: (() -> Void)?

    // MARK: - Computed Properties

    var validPort: Int {
        if let parsed = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
           (1024...65535).contains(parsed) {
            return parsed
        }
        return 18080
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(validPort)/")! }
    var apiBaseString: String { "http://127.0.0.1:\(validPort)/v1" }

    var splashPython: URL { splashLibexec.appendingPathComponent("python/bin/python3") }
    var optimizedEngineURL: URL { appSupportDir.appendingPathComponent("engine/splash") }
    var stockEngineURL: URL { splashLibexec.appendingPathComponent("engine/splash") }

    var resolvedEnginePath: String? {
        let fm = FileManager.default
        let trimmed = customEnginePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        if fm.isExecutableFile(atPath: optimizedEngineURL.path) {
            return optimizedEngineURL.path
        }
        if fm.isExecutableFile(atPath: stockEngineURL.path) {
            return stockEngineURL.path
        }
        return nil
    }

    var engineBadge: (kind: EngineBadgeKind, label: String) {
        let fm = FileManager.default
        let trimmed = customEnginePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, fm.isExecutableFile(atPath: trimmed) {
            return (.custom, "自定义引擎")
        }
        if fm.isExecutableFile(atPath: optimizedEngineURL.path) {
            return (.optimized, "优化版 metal-16gb-opt")
        }
        if fm.isExecutableFile(atPath: stockEngineURL.path) {
            return (.stock, "Homebrew 原版")
        }
        return (.missing, "未检测到 Splash")
    }

    var splashRuntimeReady: Bool {
        FileManager.default.isExecutableFile(atPath: splashPython.path) && resolvedEnginePath != nil
    }

    var modelExists: Bool {
        !modelPath.isEmpty && FileManager.default.fileExists(atPath: modelPath)
    }

    var modelIsDirectory: Bool {
        var isDir: ObjCBool = false
        return !modelPath.isEmpty && FileManager.default.fileExists(atPath: modelPath, isDirectory: &isDir) && isDir.boolValue
    }

    var draftExists: Bool {
        guard !draftPath.isEmpty else { return false }
        let dir = URL(fileURLWithPath: draftPath)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path)
    }

    var mmprojExists: Bool {
        !mmprojPath.isEmpty && FileManager.default.fileExists(atPath: mmprojPath)
    }

    var visionSupported: Bool {
        mmprojExists || modelIsDirectory
    }

    var logURL: URL { appSupportDir.appendingPathComponent("server.log") }
    var hasLog: Bool { FileManager.default.fileExists(atPath: logURL.path) }

    var ownsService: Bool { child != nil }
    var isOnline: Bool { liveInfo?.ready == true }
    var canStart: Bool { child == nil && liveInfo == nil && splashRuntimeReady && modelExists }
    var canConfigure: Bool { child == nil }

    var statusText: String {
        if stopping { return "正在停止" }
        if launching { return "正在加载模型…" }
        if isOnline { return ownsService ? "运行中" : "端口 \(validPort) 已有服务运行" }
        if liveInfo != nil { return "正在初始化引擎…" }
        return "已停止"
    }

    // MARK: - Init & Discovery

    init() {
        self.context = hardware.recommendedContext
        self.maxMemory = hardware.recommendedMaxMemory
        self.kvFormat = hardware.recommendedKvFormat
        self.pleMemory = hardware.recommendedPleMemory

        let defaults = UserDefaults.standard
        if let ctx = defaults.object(forKey: "q4air.context") as? Int, contextOptions.contains(ctx) {
            self.context = ctx
        }
        if let eff = defaults.string(forKey: "q4air.effort"), ["off", "low", "high", "xhigh"].contains(eff) {
            self.effort = eff
        }
        if let mem = defaults.string(forKey: "q4air.maxMemory"),
           ["7680M", "8704M", "9728M", "16384M", "auto"].contains(mem) {
            self.maxMemory = mem
        }
        if let kv = defaults.string(forKey: "q4air.kvFormat"), ["nvfp4", "int8", "bf16"].contains(kv) {
            self.kvFormat = kv
        }
        if let ple = defaults.string(forKey: "q4air.pleMemory"), ["64M", "128M", "auto"].contains(ple) {
            self.pleMemory = ple
        }
        self.diskCache = defaults.object(forKey: "q4air.diskCache") as? Bool ?? false
        self.openOnStart = defaults.object(forKey: "q4air.openOnStart") as? Bool ?? true
        self.portText = defaults.string(forKey: "q4air.port") ?? "18080"
        self.customAlias = defaults.string(forKey: "q4air.customAlias") ?? ""
        self.customEnginePath = defaults.string(forKey: "q4air.customEnginePath") ?? ""

        let savedModel = defaults.string(forKey: "q4air.modelPath") ?? ""
        let savedDraft = defaults.string(forKey: "q4air.draftPath") ?? ""
        let savedMmproj = defaults.string(forKey: "q4air.mmprojPath") ?? ""

        self.modelPath = FileManager.default.fileExists(atPath: savedModel) ? savedModel : Self.discoverModelPath()
        self.draftPath = FileManager.default.fileExists(atPath: savedDraft) ? savedDraft : Self.discoverDraftPath()
        self.mmprojPath = FileManager.default.fileExists(atPath: savedMmproj) ? savedMmproj : Self.discoverMmprojPath()

        if let savedVision = defaults.object(forKey: "q4air.vision") as? Bool {
            self.vision = savedVision && (mmprojExists || modelIsDirectory)
        } else {
            self.vision = mmprojExists || modelIsDirectory
        }
        self.showAdvanced = !modelExists || !splashRuntimeReady
        self.readyToPersist = true
    }

    private func persistIfReady() {
        if readyToPersist { savePreferences() }
    }

    private static func searchRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent("Library/Application Support/Qwen4-Air/models"),
            home.appendingPathComponent("Library/Application Support/Qwen4-Air/vision"),
            home.appendingPathComponent("Library/Application Support/Strata SC117 Launcher/models"),
            home.appendingPathComponent("Library/Application Support/Strata SC117 Launcher/vision"),
            home.appendingPathComponent("Models"),
            home.appendingPathComponent("Downloads"),
        ]
    }

    private static func discoverModelPath() -> String {
        let fm = FileManager.default
        var fallback = ""
        for dir in searchRoots() {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent.lowercased()
                guard name.hasSuffix(".gguf"), !name.contains("mmproj"), name.contains("qwen4") else { continue }
                if name.contains("00001-of-") {
                    return url.path
                }
                if fallback.isEmpty {
                    fallback = url.path
                }
            }
        }
        return fallback
    }

    private static func discoverDraftPath() -> String {
        let fm = FileManager.default
        for dir in searchRoots() {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for url in items {
                let name = url.lastPathComponent.lowercased()
                if name.contains("dflash"),
                   fm.fileExists(atPath: url.appendingPathComponent("config.json").path) {
                    return url.path
                }
            }
        }
        // Check Hugging Face cache snapshot for incoai/Qwen4-35B-A3B-DFlash2
        let hfSnapshots = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--incoai--Qwen4-35B-A3B-DFlash2/snapshots")
        if let snaps = try? fm.contentsOfDirectory(at: hfSnapshots, includingPropertiesForKeys: nil) {
            for snap in snaps where fm.fileExists(atPath: snap.appendingPathComponent("config.json").path) {
                return snap.path
            }
        }
        return ""
    }

    private static func discoverMmprojPath() -> String {
        let fm = FileManager.default
        for dir in searchRoots() {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent.lowercased()
                if name.hasSuffix(".gguf") && name.contains("mmproj") {
                    return url.path
                }
            }
        }
        return ""
    }

    func applyRecommendedPreset() {
        context = hardware.recommendedContext
        maxMemory = hardware.recommendedMaxMemory
        kvFormat = hardware.recommendedKvFormat
        pleMemory = hardware.recommendedPleMemory
        diskCache = false
        savePreferences()
    }

    func savePreferences() {
        let defaults = UserDefaults.standard
        defaults.set(context, forKey: "q4air.context")
        defaults.set(effort, forKey: "q4air.effort")
        defaults.set(vision, forKey: "q4air.vision")
        defaults.set(maxMemory, forKey: "q4air.maxMemory")
        defaults.set(kvFormat, forKey: "q4air.kvFormat")
        defaults.set(pleMemory, forKey: "q4air.pleMemory")
        defaults.set(diskCache, forKey: "q4air.diskCache")
        defaults.set(openOnStart, forKey: "q4air.openOnStart")
        defaults.set(portText, forKey: "q4air.port")
        defaults.set(customAlias, forKey: "q4air.customAlias")
        defaults.set(modelPath, forKey: "q4air.modelPath")
        defaults.set(draftPath, forKey: "q4air.draftPath")
        defaults.set(mmprojPath, forKey: "q4air.mmprojPath")
        defaults.set(customEnginePath, forKey: "q4air.customEnginePath")
    }

    // MARK: - Pickers

    func pickModel() {
        let panel = NSOpenPanel()
        panel.title = "选择 Qwen4-35B-A3B 模型文件（GGUF）或 MLX 目录"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            modelPath = url.path
            if visionSupported && !vision {
                vision = true
            }
            savePreferences()
        }
    }

    func pickDraftDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择 Qwen4-35B-A3B-DFlash2 草稿模型目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            draftPath = url.path
            savePreferences()
        }
    }

    func pickMmproj() {
        let panel = NSOpenPanel()
        panel.title = "选择视觉投影权重（mmproj*.gguf）"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            mmprojPath = url.path
            vision = true
            savePreferences()
        }
    }

    func pickCustomEngine() {
        let panel = NSOpenPanel()
        panel.title = "选择自定义 splash 引擎二进制"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            customEnginePath = url.path
            savePreferences()
        }
    }

    // MARK: - Monitoring

    func beginMonitoring() {
        guard monitorTask == nil else { return }
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollStatus()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func pollStatus() async {
        var req = URLRequest(url: baseURL.appendingPathComponent("status"))
        req.timeoutInterval = 1.0
        var next: LiveServiceInfo?
        if let (data, response) = try? await http.data(for: req),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let status = try? JSONDecoder().decode(SplashStatus.self, from: data) {
            let maxCtx = status.maximum_context_tokens ?? status.capabilities?.max_context_tokens ?? context
            next = LiveServiceInfo(
                ready: status.ready,
                maxContext: maxCtx,
                vision: status.vision ?? false,
                thermalState: status.thermal_state,
                expertSlots: status.streamed_experts?.slots,
                expertTotal: status.streamed_experts?.experts
            )
        }
        liveInfo = next
        if launching && isOnline && !stopping {
            launching = false
            if openPending {
                openPending = false
                openChat()
            }
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard canStart else { return }
        errorMessage = nil
        do {
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            try acquireLock()
            try launchSplash()
        } catch {
            releaseResources()
            errorMessage = error.localizedDescription
        }
    }

    private func acquireLock() throws {
        let url = appSupportDir.appendingPathComponent("launch.lock")
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw problem("无法创建运行锁文件：\(url.path)")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw problem("Qwen4 Air 已有正在运行或启动中的实例。")
        }
        lockHandle = handle
    }

    private func launchSplash() throws {
        guard FileManager.default.isExecutableFile(atPath: splashPython.path) else {
            throw problem("未找到 Splash 运行环境，请先执行：brew install incoai/tap/splash")
        }
        guard let enginePath = resolvedEnginePath else {
            throw problem("未找到可执行的 splash 引擎二进制。")
        }
        guard modelExists else {
            throw problem("请选择有效的 Qwen4-35B-A3B 模型文件（GGUF）或 MLX 目录。")
        }
        if vision && !visionSupported {
            throw problem("已开启图片识别，但未选择 mmproj 视觉权重文件。请指定 mmproj 或关闭图片识别。")
        }

        try Data().write(to: logURL, options: .atomic)
        let handle = try FileHandle(forWritingTo: logURL)
        self.logHandle = handle

        let bootstrapPy = """
        import os, sys
        from install.local import prepare_local_model
        model_path, draft_path, mmproj_path, vision_flag = sys.argv[1:5]
        prepared = prepare_local_model(
            model_path,
            draft=draft_path or None,
            mmproj=mmproj_path or None,
            language_only=(vision_flag != '1'),
        )
        os.execv(sys.executable, [sys.executable, '-s', '-u', '-P', '-m', 'server.server', str(prepared), *sys.argv[5:]])
        """

        var args: [String] = [
            "-s", "-u", "-P", "-c", bootstrapPy,
            modelPath,
            draftExists ? draftPath : "",
            (vision && mmprojExists) ? mmprojPath : "",
            vision ? "1" : "0",
            "--model", defaultModelID,
            "--binary", enginePath,
            "--host", "127.0.0.1",
            "--port", String(validPort),
            "--max-context", String(context),
            "--max-concurrent-requests", "1",
            "--kv-format", kvFormat,
            "--state-format", "bf16",
            "--default-reasoning-effort", effort,
            "--request-timeout", "2400s",
        ]

        if maxMemory != "auto" {
            args.append(contentsOf: ["--max-memory", maxMemory])
        }
        if pleMemory != "auto" {
            args.append(contentsOf: ["--ple-memory", pleMemory])
        }
        if diskCache {
            args.append(contentsOf: ["--max-cache-disk", "4G", "--persistent-cache"])
        } else {
            args.append(contentsOf: ["--max-cache-disk", "0"])
        }

        let alias = customAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        if !alias.isEmpty {
            args.append(contentsOf: ["--served-model-name", alias, "--announce-served-name"])
        }

        let process = Process()
        process.executableURL = splashPython
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = splashLibexec.path
        env["PYTHONUNBUFFERED"] = "1"
        env["TRANSFORMERS_VERBOSITY"] = "error"
        process.environment = env
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { @MainActor in self?.handleExit(code: code) }
        }
        try process.run()
        child = process
        launching = true
        openPending = openOnStart
        savePreferences()
    }

    func stop() {
        guard let process = child, process.isRunning, !stopping else { return }
        stopping = true
        openPending = false
        process.interrupt()
        Task { [weak self, weak process] in
            try? await Task.sleep(for: .seconds(8))
            guard let process, self?.child === process, process.isRunning else { return }
            process.terminate()
        }
    }

    private func handleExit(code: Int32) {
        if !stopping && (code != 0 || launching) {
            errorMessage = "Splash 引擎已退出（退出码 \(code)），请点击「查看日志」排查。"
        }
        child = nil
        liveInfo = nil
        launching = false
        stopping = false
        openPending = false
        releaseResources()
        didStop?()
    }

    private func releaseResources() {
        try? logHandle?.close()
        try? lockHandle?.close()
        logHandle = nil
        lockHandle = nil
    }

    func openChat() {
        if isOnline { NSWorkspace.shared.open(baseURL) }
    }

    func openLog() {
        if hasLog { NSWorkspace.shared.open(logURL) }
    }

    func copyAPIEndpoint() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(apiBaseString, forType: .string)
        copiedAPI = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.copiedAPI = false
        }
    }

    private func problem(_ message: String) -> NSError {
        NSError(domain: "Qwen4Air", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var session: Qwen4AirSession?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session, session.ownsService else { return .terminateNow }
        session.didStop = { sender.reply(toApplicationShouldTerminate: true) }
        session.stop()
        return .terminateLater
    }
}

struct ContentView: View {
    @ObservedObject var session: Qwen4AirSession

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection
            mainControlsCard
            advancedSection
            statusSection
            footerActions
        }
        .padding(22)
        .frame(minWidth: 590, idealWidth: 620, maxWidth: 680)
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Qwen4 Air")
                    .font(.system(size: 25, weight: .bold))
                Text("Qwen4-35B-A3B · Splash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                enginePill
            }
            HStack(spacing: 10) {
                Label("\(session.hardware.memoryGB) GB 统一内存", systemImage: "memorychip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("·").foregroundStyle(.tertiary)
                Text(session.apiBaseString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button(session.copiedAPI ? "已复制" : "复制 API") {
                    session.copyAPIEndpoint()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
    }

    private var enginePill: some View {
        let badge = session.engineBadge
        let color: Color = {
            switch badge.kind {
            case .optimized: return .green
            case .custom: return .blue
            case .stock: return .orange
            case .missing: return .red
            }
        }()
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(badge.label).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
    }

    // MARK: - Main Controls

    private var mainControlsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                Text("上下文窗口").font(.subheadline.weight(.semibold))
                Picker("上下文窗口", selection: $session.context) {
                    ForEach(contextOptions, id: \.self) { tokens in
                        Text("\(tokens / 1024)K").tag(tokens)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            HStack(spacing: 16) {
                Picker("推理强度", selection: $session.effort) {
                    Text("关闭").tag("off")
                    Text("低").tag("low")
                    Text("高").tag("high")
                    Text("很高").tag("xhigh")
                }

                Picker("显存上限", selection: $session.maxMemory) {
                    Text("7.5 GB（16GB 推荐）").tag("7680M")
                    Text("8.5 GB").tag("8704M")
                    Text("9.5 GB").tag("9728M")
                    Text("16 GB（24GB 推荐）").tag("16384M")
                    Text("自动").tag("auto")
                }
            }

            HStack(spacing: 16) {
                Picker("KV 精度", selection: $session.kvFormat) {
                    Text("NVFP4（推荐）").tag("nvfp4")
                    Text("INT8").tag("int8")
                    Text("BF16").tag("bf16")
                }

                Picker("PLE 缓存", selection: $session.pleMemory) {
                    Text("64 MB（16GB 推荐）").tag("64M")
                    Text("128 MB（24GB 推荐）").tag("128M")
                    Text("自动").tag("auto")
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Toggle("图片识别（弹性按需加载视觉权重）", isOn: $session.vision)
                    .disabled(!session.visionSupported)
                    .help("使用优化版 Splash 时，视觉编码权重按需加载并在编码完成后释放，归还约 860 MB 给专家缓存。")

                Toggle("SSD 持久化前缀缓存（--max-cache-disk 4G）", isOn: $session.diskCache)
                    .help("Splash 默认已开启内存前缀复用；开启此项可将长前缀持久化到 SSD，跨重启复用。")

                Toggle("启动就绪后自动打开内置聊天页面", isOn: $session.openOnStart)
            }

            Text(configSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
        .disabled(!session.canConfigure)
    }

    private var configSummary: String {
        var parts: [String] = []
        parts.append(session.draftExists ? "DFlash2 推测加速" : "无本地 DFlash2（将尝试 HF 缓存）")
        if session.vision && session.visionSupported {
            parts.append(session.engineBadge.kind == .optimized ? "弹性识图" : "图片识别")
        } else {
            parts.append("纯文本")
        }
        if session.engineBadge.kind == .optimized {
            parts.append("Prefill/专家分时复用")
        }
        parts.append("显存 \(session.maxMemory == "auto" ? "自动" : session.maxMemory)")
        parts.append("KV \(session.kvFormat.uppercased())")
        parts.append(session.diskCache ? "内存+SSD 前缀缓存" : "内存前缀缓存")
        return parts.joined(separator: " · ")
    }

    // MARK: - Paths & Advanced

    private var advancedSection: some View {
        DisclosureGroup("模型路径与高级设置", isExpanded: $session.showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                pathRow(
                    title: "主模型",
                    value: session.modelPath,
                    placeholder: "未选择（请选择 Qwen4-35B-A3B GGUF 或 MLX 目录）",
                    valid: session.modelExists,
                    onChoose: { session.pickModel() },
                    onClear: nil
                )
                pathRow(
                    title: "DFlash2",
                    value: session.draftPath,
                    placeholder: "可选（建议下载 incoai/Qwen4-35B-A3B-DFlash2 提速 2x）",
                    valid: session.draftExists,
                    onChoose: { session.pickDraftDirectory() },
                    onClear: session.draftPath.isEmpty ? nil : {
                        session.draftPath = ""
                        session.savePreferences()
                    }
                )
                pathRow(
                    title: "视觉权重",
                    value: session.mmprojPath,
                    placeholder: "可选（GGUF 需指定 mmproj-BF16.gguf；MLX 目录自带）",
                    valid: session.mmprojExists,
                    onChoose: { session.pickMmproj() },
                    onClear: session.mmprojPath.isEmpty ? nil : {
                        session.mmprojPath = ""
                        if !session.modelIsDirectory { session.vision = false }
                        session.savePreferences()
                    }
                )
                pathRow(
                    title: "Splash 引擎",
                    value: session.customEnginePath.isEmpty
                        ? (session.resolvedEnginePath ?? "")
                        : session.customEnginePath,
                    placeholder: "未检测到（请先 brew install incoai/tap/splash）",
                    valid: session.resolvedEnginePath != nil,
                    onChoose: { session.pickCustomEngine() },
                    onClear: session.customEnginePath.isEmpty ? nil : {
                        session.customEnginePath = ""
                        session.savePreferences()
                    }
                )

                Divider()

                HStack(spacing: 14) {
                    HStack(spacing: 6) {
                        Text("端口").font(.caption).foregroundStyle(.secondary)
                        TextField("18080", text: $session.portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 78)
                    }
                    HStack(spacing: 6) {
                        Text("API 别名").font(.caption).foregroundStyle(.secondary)
                        TextField("留空仅显示 \(defaultModelID)", text: $session.customAlias)
                            .textFieldStyle(.roundedBorder)
                    }
                    Button("恢复本机推荐") {
                        session.applyRecommendedPreset()
                    }
                    .controlSize(.small)
                }
            }
            .padding(.top, 10)
            .disabled(!session.canConfigure)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    private func pathRow(
        title: String,
        value: String,
        placeholder: String,
        valid: Bool,
        onChoose: @escaping () -> Void,
        onClear: (() -> Void)?
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .frame(width: 68, alignment: .leading)
            Text(value.isEmpty ? placeholder : abbreviatePath(value))
                .font(.caption.monospaced())
                .foregroundStyle(valid ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(value.isEmpty ? placeholder : value)
            if let onClear {
                Button("清除", action: onClear).controlSize(.small)
            }
            Button("选择…", action: onChoose).controlSize(.small)
        }
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    // MARK: - Status & Footer

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if session.launching || session.stopping {
                    ProgressView().controlSize(.small)
                } else {
                    Circle()
                        .fill(session.isOnline ? Color.green : Color.secondary)
                        .frame(width: 8, height: 8)
                }
                Text(session.statusText).font(.subheadline.weight(.semibold))

                if let live = session.liveInfo, session.isOnline {
                    Text(liveTelemetryText(live))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if let error = session.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if !session.splashRuntimeReady {
                Text("未检测到 Homebrew Splash 运行时。请先运行 brew install incoai/tap/splash，再运行 scripts/build-optimized-splash.sh 获取 16GB 优化版。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if !session.modelExists {
                Text("请在上方「模型路径与高级设置」中选择本地 Qwen4-35B-A3B GGUF 文件或 MLX 目录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func liveTelemetryText(_ live: LiveServiceInfo) -> String {
        var items: [String] = [
            "\(live.maxContext.formatted()) tok",
            live.vision ? "图文" : "文本",
        ]
        if let slots = live.expertSlots, let total = live.expertTotal, total > 0 {
            items.append("常驻专家 \(slots)/\(total)")
        }
        if let thermal = live.thermalState, !thermal.isEmpty {
            items.append("温控 \(thermal)")
        }
        return items.joined(separator: " · ")
    }

    private var footerActions: some View {
        HStack(spacing: 10) {
            Button("查看日志") { session.openLog() }
                .disabled(!session.hasLog)
            Spacer()
            Button("打开聊天") { session.openChat() }
                .disabled(!session.isOnline)
            if session.ownsService {
                Button("停止") { session.stop() }
                    .disabled(session.stopping)
            } else {
                Button("启动模型") { session.start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!session.canStart)
            }
        }
    }
}

@main
struct Qwen4AirApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var session = Qwen4AirSession()

    var body: some Scene {
        Window("Qwen4 Air", id: "main") {
            ContentView(session: session)
                .onAppear {
                    delegate.session = session
                    session.beginMonitoring()
                }
        }
        .windowResizability(.contentSize)
    }
}
