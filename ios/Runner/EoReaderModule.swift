import Foundation
import SwiftUI
import UIKit
import ImageIO
import AVKit
import UniformTypeIdentifiers
import LocalAuthentication
import PhotosUI
import Photos
import Vision
#if canImport(Translation)
import Translation
#endif

// MARK: - Models & Bridge Entry Point (iOS 15+ safe)

struct EoModuleVaultPackage: Codable {
    let category: String
    let title: String
    let pages: [EoModuleVaultPage]
}

struct EoModuleVaultPage: Codable {
    let name: String
    let data: String
}

@available(iOS 16.0, *)
struct EoModuleVideoTransferFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)_\(received.file.lastPathComponent)")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}

private struct EoIdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

enum EoReaderBridge {
    static let videoExtensions = ["mp4", "mov", "m4v", "3gp", "ts", "mkv", "avi", "flv", "webm"]
    static let imageExtensions = ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp", "tiff", "avif"]

    static func vaultRootURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let root = appSupport.appendingPathComponent("PrivateVault", isDirectory: true).standardizedFileURL
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        var mutableRoot = root
        try? mutableRoot.setResourceValues(rv)
        for defaultCat in ["漫画", "插画", "学习资料"] {
            try? FileManager.default.createDirectory(
                at: root.appendingPathComponent(defaultCat, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        return root
    }

    static func sanitizeName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned.isEmpty || cleaned == ".") ? "未命名" : cleaned
    }

    @discardableResult
    static func saveImageData(_ data: Data, originalName: String?, into folder: URL) -> Bool {
        let safeRaw = (originalName?.isEmpty == false) ? sanitizeName(originalName!) : "\(Int(Date().timeIntervalSince1970))_0.jpg"
        var targetURL = folder.appendingPathComponent(safeRaw)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            let stem = targetURL.deletingPathExtension().lastPathComponent
            let ext = targetURL.pathExtension
            let suffix = String(UUID().uuidString.prefix(4))
            targetURL = folder.appendingPathComponent(ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)")
        }
        do {
            try data.write(to: targetURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    static func saveFile(from sourceURL: URL, preferredName: String, into folder: URL) -> Bool {
        let safeRaw = sanitizeName(preferredName)
        var targetURL = folder.appendingPathComponent(safeRaw)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            let stem = targetURL.deletingPathExtension().lastPathComponent
            let ext = targetURL.pathExtension
            let suffix = String(UUID().uuidString.prefix(4))
            targetURL = folder.appendingPathComponent(ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)")
        }
        do {
            try FileManager.default.copyItem(at: sourceURL, to: targetURL)
            return true
        } catch {
            return false
        }
    }

    static func importPackage(_ pkg: EoModuleVaultPackage, into rootURL: URL) -> Bool {
        let safeCat = sanitizeName(pkg.category.isEmpty ? "插画" : pkg.category)
        let safeTitle = sanitizeName(pkg.title.isEmpty ? "未命名作品" : pkg.title)
        let stdRootPrefix = rootURL.standardizedFileURL.path + "/"
        let targetDir = rootURL
            .appendingPathComponent(safeCat, isDirectory: true)
            .appendingPathComponent(safeTitle, isDirectory: true)
            .standardizedFileURL
        guard targetDir.path.hasPrefix(stdRootPrefix) else { return false }
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } catch {
            return false
        }

        var wroteAny = false
        for page in pkg.pages {
            if let imgData = Data(base64Encoded: page.data) {
                if saveImageData(imgData, originalName: page.name, into: targetDir) {
                    wroteAny = true
                }
            }
        }
        return wroteAny || pkg.pages.isEmpty
    }

    /// 直接从磁盘路径无损导入 .eovault 队列文件到内置 PrivateVault（无需跨 App 或本地 HTTP）
    static func importEoVaultFiles(paths: [String]) -> (imported: [String], failed: [String]) {
        let root = vaultRootURL()
        var imported: [String] = []
        var failed: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard let raw = try? Data(contentsOf: url) else {
                failed.append(path)
                continue
            }
            var ok = false
            if let pkg = try? JSONDecoder().decode(EoModuleVaultPackage.self, from: raw) {
                ok = importPackage(pkg, into: root)
            } else if let batch = try? JSONDecoder().decode([EoModuleVaultPackage].self, from: raw) {
                ok = !batch.isEmpty
                for pkg in batch {
                    if !importPackage(pkg, into: root) { ok = false }
                }
            }
            if ok {
                imported.append(path)
            } else {
                failed.append(path)
            }
        }
        return (imported, failed)
    }

    /// 处理通过「文件」/ AirDrop / eoreader:// 传入整合版 App 的数据
    static func handleIncomingURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        let ext = url.pathExtension.lowercased()
        let isEoFile = (ext == "eobak" || ext == "eovault")
        guard scheme == "eoreader" || isEoFile else { return false }

        if scheme == "eoreader" {
            presentWhenReady()
            return true
        }

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let isInboxFile = url.standardizedFileURL.path.contains("/Documents/Inbox/")

        if ext == "eobak" {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("incoming_\(UUID().uuidString).eobak")
            try? FileManager.default.removeItem(at: tmp)
            let copied = (try? FileManager.default.copyItem(at: url, to: tmp)) != nil
            if copied && isInboxFile {
                try? FileManager.default.removeItem(at: url)
            }
            let target = copied ? tmp : url
            presentWhenReady(incomingBackupURL: target)
            return true
        }

        if ext == "eovault", let raw = try? Data(contentsOf: url) {
            let root = vaultRootURL()
            if let batch = try? JSONDecoder().decode([EoModuleVaultPackage].self, from: raw) {
                for pkg in batch { _ = importPackage(pkg, into: root) }
            } else if let pkg = try? JSONDecoder().decode(EoModuleVaultPackage.self, from: raw) {
                _ = importPackage(pkg, into: root)
            }
            if isInboxFile {
                try? FileManager.default.removeItem(at: url)
            }
            presentWhenReady()
            return true
        }

        return false
    }

    private static func presentWhenReady(
        openBackupImport: Bool = false,
        incomingBackupURL: URL? = nil,
        retriesLeft: Int = 10
    ) {
        DispatchQueue.main.async {
            if let presenter = topViewController() {
                present(from: presenter, openBackupImport: openBackupImport, incomingBackupURL: incomingBackupURL)
            } else if retriesLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    presentWhenReady(
                        openBackupImport: openBackupImport,
                        incomingBackupURL: incomingBackupURL,
                        retriesLeft: retriesLeft - 1
                    )
                }
            }
        }
    }

    static func present(
        from presenter: UIViewController,
        openBackupImport: Bool = false,
        incomingBackupURL: URL? = nil
    ) {
        if #available(iOS 16.0, *) {
            weak var weakHost: UIHostingController<EoReaderRootContainerView>?
            let rootView = EoReaderRootContainerView(
                openBackupOnLaunch: openBackupImport,
                initialBackupURL: incomingBackupURL,
                onDismiss: {
                    weakHost?.dismiss(animated: true)
                }
            )
            let host = UIHostingController(rootView: rootView)
            weakHost = host
            host.modalPresentationStyle = .fullScreen
            presenter.present(host, animated: true)
        } else {
            let alert = UIAlertController(
                title: "暂不支持",
                message: "内置 Eo阅读器需要 iOS 16.0 或更高版本。",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "确定", style: .default))
            presenter.present(alert, animated: true)
        }
    }

    private static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var vc = window?.rootViewController
        while let current = vc {
            if let nav = current as? UINavigationController, let top = nav.visibleViewController {
                vc = top
            } else if let tab = current as? UITabBarController, let sel = tab.selectedViewController {
                vc = sel
            } else if let presented = current.presentedViewController {
                vc = presented
            } else {
                break
            }
        }
        return vc
    }
}

// MARK: - Image & Memory Utilities

enum EoImageHelper {
    static let thumbCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 120
        c.totalCostLimit = 40 * 1024 * 1024
        return c
    }()

    static let decodeQueue = DispatchQueue(label: "com.eo.reader.embedded.decode", qos: .userInitiated, attributes: .concurrent)

    static func aspectRatio(for url: URL) -> CGFloat {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
              w > 0, h > 0 else {
            return 1.4
        }
        let orientation = props[kCGImagePropertyOrientation] as? UInt32 ?? 1
        let isRotated = (orientation >= 5 && orientation <= 8)
        return isRotated ? (w / h) : (h / w)
    }

    static func downsample(url: URL, maxPixel: CGFloat) -> UIImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImg)
    }

    static func clearCache() {
        thumbCache.removeAllObjects()
    }

    static func currentRAMUsageMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}

struct EoAsyncThumbView: View {
    let url: URL
    let maxPixel: CGFloat
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let img = image {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Rectangle().fill(Color(.tertiarySystemFill))
            }
        }
        .onAppear(perform: load)
        .onChange(of: url) { _ in load() }
    }

    private func load() {
        let targetURL = url
        let key = "\(targetURL.path)_\(Int(maxPixel))" as NSString
        if let cached = EoImageHelper.thumbCache.object(forKey: key) {
            self.image = cached
            return
        }
        EoImageHelper.decodeQueue.async {
            if let decoded = EoImageHelper.downsample(url: targetURL, maxPixel: maxPixel) {
                let cost = Int(decoded.size.width * decoded.size.height * 4)
                EoImageHelper.thumbCache.setObject(decoded, forKey: key, cost: cost)
                DispatchQueue.main.async {
                    if self.url == targetURL {
                        self.image = decoded
                    }
                }
            }
        }
    }
}

// MARK: - Vault Manager

final class EoVaultManager: ObservableObject {
    @Published var categories: [URL] = []
    @Published var recentReads: [EoBackupProgressItem] = []
    let rootURL: URL
    private let progressKey = EoBackupCodec.progressUserDefaultsKey

    init() {
        rootURL = EoReaderBridge.vaultRootURL()
        migrateOldVideoFolder()
        loadProgress()
        reloadCategories()
    }

    private func migrateOldVideoFolder() {
        let oldDir = rootURL.appendingPathComponent("私密视频", isDirectory: true)
        let newDir = rootURL.appendingPathComponent("学习资料", isDirectory: true)
        guard FileManager.default.fileExists(atPath: oldDir.path) else { return }
        let items = (try? FileManager.default.contentsOfDirectory(at: oldDir, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            let dest = newDir.appendingPathComponent(item.lastPathComponent)
            try? FileManager.default.moveItem(at: item, to: dest)
        }
        try? FileManager.default.removeItem(at: oldDir)
    }

    func reloadCategories() {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: rootURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        categories = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func createFolder(named name: String, in parent: URL? = nil) {
        let clean = EoReaderBridge.sanitizeName(name)
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let base = (parent ?? rootURL).standardizedFileURL
        let target = base.appendingPathComponent(clean, isDirectory: true).standardizedFileURL
        guard target.path.hasPrefix(rootURL.standardizedFileURL.path + "/") else { return }
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        reloadCategories()
    }

    func itemCount(in categoryName: String) -> Int {
        let dir = rootURL.appendingPathComponent(categoryName, isDirectory: true)
        let res = listItems(in: dir)
        return res.folders.count + res.images.count + res.videos.count
    }

    func saveProgress(folderURL: URL, pageIndex: Int, totalPages: Int) {
        let stdFolder = folderURL.standardizedFileURL.path
        let stdRoot = rootURL.standardizedFileURL.path + "/"
        let rel = stdFolder.hasPrefix(stdRoot) ? String(stdFolder.dropFirst(stdRoot.count)) : folderURL.lastPathComponent
        let progress = EoBackupProgressItem(
            relativeFolderPath: rel,
            title: folderURL.lastPathComponent,
            pageIndex: pageIndex,
            totalPages: totalPages
        )
        DispatchQueue.main.async {
            var updated = self.recentReads.filter { $0.relativeFolderPath != rel }
            updated.insert(progress, at: 0)
            if updated.count > 10 { updated = Array(updated.prefix(10)) }
            self.recentReads = updated
            if let encoded = try? JSONEncoder().encode(updated) {
                UserDefaults.standard.set(encoded, forKey: self.progressKey)
            }
        }
    }

    func loadProgress() {
        guard let data = UserDefaults.standard.data(forKey: progressKey),
              let decoded = try? JSONDecoder().decode([EoBackupProgressItem].self, from: data) else { return }
        recentReads = Array(decoded.prefix(10))
    }

    func applyRestoredBackup(progress: [EoBackupProgressItem], settings: EoBackupSettingsPayload?) {
        recentReads = Array(progress.prefix(10))
        if let encoded = try? JSONEncoder().encode(recentReads) {
            UserDefaults.standard.set(encoded, forKey: progressKey)
        }
        if let s = settings {
            let defaults = UserDefaults.standard
            defaults.set(s.requireAuth, forKey: "eo_require_auth")
            defaults.set(s.blurInBackground, forKey: "eo_blur_in_background")
            defaults.set(s.recentLimit, forKey: "eo_recent_limit")
            defaults.set(s.showZoomSlider, forKey: "eo_show_zoom_slider")
        }
        reloadCategories()
    }

    func resolveRecentReads(limit: Int) -> [(folderURL: URL, images: [URL], pageIndex: Int)] {
        guard limit > 0 else { return [] }
        var results: [(folderURL: URL, images: [URL], pageIndex: Int)] = []
        for p in recentReads {
            if results.count >= limit { break }
            let dir = rootURL.appendingPathComponent(p.relativeFolderPath, isDirectory: true)
            let imgs = listItems(in: dir).images
            if !imgs.isEmpty {
                let safeIdx = min(max(0, p.pageIndex), imgs.count - 1)
                results.append((dir, imgs, safeIdx))
            }
        }
        return results
    }

    func calculateStorageStats() -> (totalBytes: Int64, fileCount: Int) {
        var total: Int64 = 0
        var count = 0
        if let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   vals.isRegularFile == true {
                    total += Int64(vals.fileSize ?? 0)
                    count += 1
                }
            }
        }
        return (total, count)
    }

    private func trailingNumber(of url: URL) -> Int? {
        let stem = url.deletingPathExtension().lastPathComponent
        var digits = ""
        for ch in stem.reversed() {
            if ch.isNumber { digits.insert(ch, at: digits.startIndex) }
            else { break }
        }
        return Int(digits)
    }

    func listItems(in folder: URL) -> (folders: [URL], images: [URL], videos: [URL]) {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        let images = urls.filter {
            EoReaderBridge.imageExtensions.contains($0.pathExtension.lowercased())
        }.sorted { a, b in
            switch (trailingNumber(of: a), trailingNumber(of: b)) {
            case let (na?, nb?) where na != nb:
                return na < nb
            default:
                return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
            }
        }

        let videos = urls.filter {
            EoReaderBridge.videoExtensions.contains($0.pathExtension.lowercased())
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        return (folders, images, videos)
    }
}

// MARK: - Root Container (Embedded inside PixEz iOS)

@available(iOS 16.0, *)
struct EoReaderRootContainerView: View {
    var openBackupOnLaunch: Bool = false
    var initialBackupURL: URL? = nil
    let onDismiss: () -> Void

    @StateObject private var vault = EoVaultManager()
    @AppStorage("eo_require_auth") private var requireAuth = true
    @AppStorage("eo_blur_in_background") private var blurInBackground = true

    @State private var isUnlocked = false
    @State private var isBlurShieldActive = false
    @State private var pendingBackupURL: URL?
    @State private var shouldOpenSettings = false

    var body: some View {
        ZStack {
            EoCategoryListView(
                vault: vault,
                openSettingsOnLaunch: shouldOpenSettings,
                onLock: { if requireAuth { isUnlocked = false } },
                onDismiss: onDismiss
            )

            if requireAuth && !isUnlocked {
                EoLockScreenView(onUnlock: authenticate, onDismiss: onDismiss)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemBackground).ignoresSafeArea())
            }

            if blurInBackground && isBlurShieldActive {
                Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                    .overlay(Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary))
            }
        }
        .onAppear {
            if let incoming = initialBackupURL {
                pendingBackupURL = incoming
            } else if openBackupOnLaunch {
                shouldOpenSettings = true
            }
            if requireAuth { authenticate() }
            else { isUnlocked = true }
        }
        .onChange(of: requireAuth) { needed in
            if !needed { isUnlocked = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if blurInBackground { isBlurShieldActive = true }
            if requireAuth { isUnlocked = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            isBlurShieldActive = false
        }
        .sheet(item: Binding(
            get: { pendingBackupURL.map { EoIdentifiableURL(url: $0) } },
            set: { if $0 == nil { pendingBackupURL = nil } }
        )) { item in
            EoBackupImportSheet(
                archiveURL: item.url,
                rootURL: vault.rootURL,
                existingProgress: vault.recentReads
            ) { merged, settings in
                vault.applyRestoredBackup(progress: merged, settings: settings)
                if item.url.path.hasPrefix(FileManager.default.temporaryDirectory.path) {
                    try? FileManager.default.removeItem(at: item.url)
                }
            }
        }
    }

    private func authenticate() {
        let context = LAContext()
        var error: NSError?
        let policy: LAPolicy = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication
        context.evaluatePolicy(policy, localizedReason: "验证身份以打开内置 Eo阅读器") { success, _ in
            DispatchQueue.main.async { if success { isUnlocked = true } }
        }
    }
}

struct EoLockScreenView: View {
    let onUnlock: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield.fill").font(.system(size: 64)).foregroundStyle(.blue)
            Text("Eo阅读器已锁定").font(.title2.bold())
            Button("点击验证解锁", action: onUnlock).buttonStyle(.borderedProminent)
            Button("返回 PixEz", action: onDismiss).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Settings & Backup

@available(iOS 16.0, *)
struct EoSettingsView: View {
    @ObservedObject var vault: EoVaultManager
    @AppStorage("eo_require_auth") private var requireAuth = true
    @AppStorage("eo_blur_in_background") private var blurInBackground = true
    @AppStorage("eo_recent_limit") private var recentLimit = 3
    @AppStorage("eo_show_zoom_slider") private var showZoomSlider = false

    @State private var ramMB: Double = 0
    @State private var diskBytes: Int64 = 0
    @State private var fileCount: Int = 0
    @State private var cacheClearedNotice = false
    @State private var showExportSheet = false
    @State private var showImportPicker = false
    @State private var importArchiveURL: URL?

    var body: some View {
        Form {
            Section("隐私与安全") {
                Toggle("打开时需要面容 / 指纹 / 密码验证", isOn: $requireAuth)
                Toggle("切入后台时自动模糊画面", isOn: $blurInBackground)
            }

            Section("首页显示") {
                Stepper(value: $recentLimit, in: 0...10) {
                    HStack {
                        Text("最近浏览展示数量")
                        Spacer()
                        Text(recentLimit == 0 ? "隐藏" : "\(recentLimit) 条")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section(header: Text("加密备份与恢复（无损）"), footer: Text("与独立版 Eo阅读器完全兼容：可导入从旧版导出的 .eobak 加密备份，逐字节还原原图/漫画/视频画质及阅读进度，无需保留独立版自签名应用。")) {
                Button {
                    showImportPicker = true
                } label: {
                    Label("导入加密备份 (.eobak)", systemImage: "arrow.down.doc")
                }
                Button {
                    showExportSheet = true
                } label: {
                    Label("导出加密备份 (.eobak)", systemImage: "lock.doc")
                }
            }

            Section("内存与存储占用") {
                HStack {
                    Text("当前运行内存 (RAM)")
                    Spacer()
                    Text(String(format: "%.1f MB", ramMB))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("私密库存储占用")
                    Spacer()
                    Text("\(ByteCountFormatter.string(fromByteCount: diskBytes, countStyle: .file)) (\(fileCount) 个文件)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Button("立即清理图片内存缓存") {
                    EoImageHelper.clearCache()
                    refreshStats()
                    cacheClearedNotice = true
                }
                if cacheClearedNotice {
                    Text("已释放缩略图缓存").font(.caption).foregroundStyle(.green)
                }
            }
        }
        .navigationTitle("Eo 设置与备份")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refreshStats)
        .sheet(isPresented: $showExportSheet) {
            EoBackupExportSheet(
                rootURL: vault.rootURL,
                progressItems: vault.recentReads,
                currentSettings: EoBackupSettingsPayload(
                    requireAuth: requireAuth,
                    blurInBackground: blurInBackground,
                    recentLimit: recentLimit,
                    showZoomSlider: showZoomSlider
                )
            )
        }
        .fileImporter(
            isPresented: $showImportPicker,
            allowedContentTypes: [.eoBackup, .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let picked = urls.first {
                importArchiveURL = picked
            }
        }
        .sheet(item: Binding(
            get: { importArchiveURL.map { EoIdentifiableURL(url: $0) } },
            set: { if $0 == nil { importArchiveURL = nil } }
        )) { item in
            EoBackupImportSheet(
                archiveURL: item.url,
                rootURL: vault.rootURL,
                existingProgress: vault.recentReads
            ) { merged, settings in
                vault.applyRestoredBackup(progress: merged, settings: settings)
                refreshStats()
            }
        }
    }

    private func refreshStats() {
        ramMB = EoImageHelper.currentRAMUsageMB()
        DispatchQueue.global(qos: .utility).async {
            let stats = vault.calculateStorageStats()
            DispatchQueue.main.async {
                diskBytes = stats.totalBytes
                fileCount = stats.fileCount
                ramMB = EoImageHelper.currentRAMUsageMB()
            }
        }
    }
}

// MARK: - Home / Categories

@available(iOS 16.0, *)
struct EoCategoryListView: View {
    @ObservedObject var vault: EoVaultManager
    var openSettingsOnLaunch: Bool = false
    let onLock: () -> Void
    let onDismiss: () -> Void

    @AppStorage("eo_recent_limit") private var recentLimit = 3
    @AppStorage("eo_require_auth") private var requireAuth = true
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var navigateToSettings = false

    private var extraCategories: [URL] {
        vault.categories.filter { !["漫画", "插画", "学习资料"].contains($0.lastPathComponent) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    HStack(spacing: 16) {
                        NavigationLink(destination: EoFolderDetailView(
                            folderURL: vault.rootURL.appendingPathComponent("漫画", isDirectory: true),
                            vault: vault
                        )) {
                            EoCategoryCard(title: "漫画", count: vault.itemCount(in: "漫画"), icon: "books.vertical.fill", color: .blue)
                        }
                        .buttonStyle(.plain)

                        NavigationLink(destination: EoFolderDetailView(
                            folderURL: vault.rootURL.appendingPathComponent("插画", isDirectory: true),
                            vault: vault
                        )) {
                            EoCategoryCard(title: "插画", count: vault.itemCount(in: "插画"), icon: "photo.stack.fill", color: .purple)
                        }
                        .buttonStyle(.plain)
                    }

                    NavigationLink(destination: EoFolderDetailView(
                        folderURL: vault.rootURL.appendingPathComponent("学习资料", isDirectory: true),
                        vault: vault
                    )) {
                        HStack {
                            Image(systemName: "play.rectangle.fill")
                                .font(.title2).foregroundStyle(.white)
                                .frame(width: 44, height: 44).background(Color.teal.gradient).cornerRadius(12)
                            Text("学习资料").font(.title3.bold())
                            Spacer()
                            Text("\(vault.itemCount(in: "学习资料")) 项")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(16)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(18)
                    }
                    .buttonStyle(.plain)

                    if recentLimit > 0 {
                        let recents = vault.resolveRecentReads(limit: recentLimit)
                        if !recents.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("最近阅读（最多展示 \(recentLimit) 条）", systemImage: "clock.arrow.circlepath")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.secondary)
                                ForEach(Array(recents.enumerated()), id: \.offset) { _, resume in
                                    NavigationLink(destination: EoMangaReaderView(
                                        folderURL: resume.folderURL,
                                        images: resume.images,
                                        startIndex: resume.pageIndex,
                                        vault: vault
                                    )) {
                                        EoLastReadLargeCard(
                                            title: resume.folderURL.lastPathComponent,
                                            pageIndex: resume.pageIndex,
                                            totalPages: resume.images.count,
                                            previewURL: resume.images[resume.pageIndex]
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        } else {
                            RoundedRectangle(cornerRadius: 18)
                                .fill(Color(.secondarySystemBackground))
                                .frame(height: 140)
                                .overlay(
                                    VStack(spacing: 8) {
                                        Image(systemName: "book.pages").font(.largeTitle).foregroundStyle(.secondary)
                                        Text("暂无上次阅读记录").font(.headline).foregroundStyle(.secondary)
                                    }
                                )
                        }
                    }

                    if !extraCategories.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("其他分类").font(.subheadline.bold()).foregroundStyle(.secondary).padding(.top, 8)
                            ForEach(extraCategories, id: \.self) { folder in
                                NavigationLink(destination: EoFolderDetailView(folderURL: folder, vault: vault)) {
                                    HStack {
                                        Label(folder.lastPathComponent, systemImage: "folder.fill")
                                        Spacer()
                                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                    }
                                    .padding().background(Color(.secondarySystemBackground)).cornerRadius(12)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    NavigationLink(destination: EoSettingsView(vault: vault), isActive: $navigateToSettings) {
                        EmptyView()
                    }
                    .hidden()
                }
                .padding()
            }
            .navigationTitle("Eo阅读器")
            .onAppear {
                vault.loadProgress()
                vault.reloadCategories()
                if openSettingsOnLaunch {
                    navigateToSettings = true
                }
            }
            .onChange(of: openSettingsOnLaunch) { want in
                if want { navigateToSettings = true }
            }
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarLeading) {
                    Button(action: onDismiss) {
                        Label("返回", systemImage: "chevron.left")
                    }
                    if requireAuth {
                        Button(action: onLock) { Image(systemName: "lock.fill") }
                    }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button(action: { showNewFolderAlert = true }) { Image(systemName: "folder.badge.plus") }
                    NavigationLink(destination: EoSettingsView(vault: vault)) {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .alert("新建大类文件夹", isPresented: $showNewFolderAlert) {
                TextField("输入分类名称", text: $newFolderName)
                Button("创建") { vault.createFolder(named: newFolderName); newFolderName = "" }
                Button("取消", role: .cancel) {}
            }
        }
    }
}

@available(iOS 16.0, *)
struct EoCategoryCard: View {
    let title: String
    let count: Int
    let icon: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon)
                    .font(.title2).foregroundStyle(.white)
                    .frame(width: 44, height: 44).background(color.gradient).cornerRadius(12)
                Spacer()
                Text("\(count) 项").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(title).font(.title3.bold())
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground)).cornerRadius(18)
    }
}

struct EoLastReadLargeCard: View {
    let title: String
    let pageIndex: Int
    let totalPages: Int
    let previewURL: URL

    var body: some View {
        HStack(spacing: 16) {
            EoAsyncThumbView(url: previewURL, maxPixel: 260)
                .frame(width: 96, height: 128)
                .blur(radius: 8)
                .clipped()
                .cornerRadius(12)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline).lineLimit(2)
                Spacer()
                ProgressView(value: Double(pageIndex + 1), total: Double(max(totalPages, 1)))
                Text("已读至第 \(pageIndex + 1) / \(totalPages) 页").font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
            Spacer()
        }
        .padding(14).frame(maxWidth: .infinity)
        .background(Color(.secondarySystemBackground)).cornerRadius(18)
    }
}

// MARK: - Folder Browser & Importers

@available(iOS 16.0, *)
struct EoFolderDetailView: View {
    let folderURL: URL
    @ObservedObject var vault: EoVaultManager
    @State private var subfolders: [URL] = []
    @State private var images: [URL] = []
    @State private var videos: [URL] = []
    @State private var selectedItems: [PhotosPickerItem] = []
    @State private var showNewSubfolder = false
    @State private var showFileImporter = false
    @State private var subName = ""

    var body: some View {
        List {
            if !subfolders.isEmpty {
                Section("子文件夹（共 \(subfolders.count) 个）") {
                    ForEach(subfolders, id: \.self) { sub in
                        NavigationLink(destination: EoFolderDetailView(folderURL: sub, vault: vault)) {
                            Label(sub.lastPathComponent, systemImage: "book.closed.fill")
                        }
                    }
                    .onDelete { idx in
                        for i in idx { try? FileManager.default.removeItem(at: subfolders[i]) }
                        refresh()
                    }
                }
            }
            if !videos.isEmpty {
                Section("视频（共 \(videos.count) 个）") {
                    ForEach(videos, id: \.self) { vidURL in
                        NavigationLink(destination: EoPrivateVideoPlayerView(videoURL: vidURL)) {
                            Label(vidURL.lastPathComponent, systemImage: "play.circle.fill")
                        }
                    }
                    .onDelete { idx in
                        for i in idx { try? FileManager.default.removeItem(at: videos[i]) }
                        refresh()
                    }
                }
            }
            if !images.isEmpty {
                Section("图片（共 \(images.count) 张，按后缀编号排序）") {
                    NavigationLink(destination: EoMangaReaderView(folderURL: folderURL, images: images, vault: vault)) {
                        Label("从头连续阅读", systemImage: "play.rectangle.fill").foregroundStyle(.blue)
                    }
                    ForEach(Array(images.enumerated()), id: \.element) { idx, imgURL in
                        NavigationLink(destination: EoMangaReaderView(folderURL: folderURL, images: images, startIndex: idx, vault: vault)) {
                            HStack {
                                EoAsyncThumbView(url: imgURL, maxPixel: 160)
                                    .frame(width: 56, height: 56).clipped().cornerRadius(6)
                                Text(imgURL.lastPathComponent).font(.subheadline).lineLimit(1)
                            }
                        }
                    }
                    .onDelete { idx in
                        for i in idx { try? FileManager.default.removeItem(at: images[i]) }
                        refresh()
                    }
                }
            }
        }
        .navigationTitle(folderURL.lastPathComponent)
        .onAppear(perform: refresh)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                EditButton()
                Button(action: { showFileImporter = true }) { Image(systemName: "folder.badge.gearshape") }
                PhotosPicker(selection: $selectedItems, matching: .any(of: [.images, .videos]), photoLibrary: .shared()) {
                    Image(systemName: "photo.badge.plus")
                }
                Button(action: { showNewSubfolder = true }) { Image(systemName: "folder.badge.plus") }
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.image, .movie, .data], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                for url in urls {
                    guard url.startAccessingSecurityScopedResource() else { continue }
                    defer { url.stopAccessingSecurityScopedResource() }
                    _ = EoReaderBridge.saveFile(from: url, preferredName: url.lastPathComponent, into: folderURL)
                }
                refresh()
            }
        }
        .onChange(of: selectedItems) { items in
            guard !items.isEmpty else { return }
            Task {
                let ids = items.compactMap { $0.itemIdentifier }
                var nameMap: [String: String] = [:]
                if !ids.isEmpty {
                    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
                    fetched.enumerateObjects { asset, _, _ in
                        if let name = PHAssetResource.assetResources(for: asset).first?.originalFilename {
                            nameMap[asset.localIdentifier] = name
                        }
                    }
                }
                var succeededIds: [String] = []
                for item in items {
                    let origName = item.itemIdentifier.flatMap { nameMap[$0] }
                    var saved = false
                    if let video = try? await item.loadTransferable(type: EoModuleVideoTransferFile.self) {
                        saved = EoReaderBridge.saveFile(from: video.url, preferredName: origName ?? video.url.lastPathComponent, into: folderURL)
                        try? FileManager.default.removeItem(at: video.url)
                    } else if let data = try? await item.loadTransferable(type: Data.self) {
                        saved = EoReaderBridge.saveImageData(data, originalName: origName, into: folderURL)
                    }
                    if saved, let id = item.itemIdentifier {
                        succeededIds.append(id)
                    }
                }
                if !succeededIds.isEmpty {
                    let assets = PHAsset.fetchAssets(withLocalIdentifiers: succeededIds, options: nil)
                    try? await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
                }
                await MainActor.run { selectedItems = []; refresh() }
            }
        }
        .alert("新建子文件夹", isPresented: $showNewSubfolder) {
            TextField("输入名称", text: $subName)
            Button("创建") { vault.createFolder(named: subName, in: folderURL); subName = ""; refresh() }
            Button("取消", role: .cancel) {}
        }
    }

    private func refresh() {
        let res = vault.listItems(in: folderURL)
        subfolders = res.folders
        images = res.images
        videos = res.videos
    }
}

// MARK: - Video Player

struct EoPrivateVideoPlayerView: View {
    let videoURL: URL
    @State private var player: AVPlayer?
    @State private var isSpeeding = false

    var body: some View {
        ZStack(alignment: .top) {
            VideoPlayer(player: player)
                .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 50, perform: {}, onPressingChanged: { pressing in
                    isSpeeding = pressing
                    player?.rate = pressing ? 2.0 : 1.0
                })

            if isSpeeding {
                Label("2.0× 倍速播放中", systemImage: "forward.fill")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial)
                    .cornerRadius(16)
                    .padding(.top, 16)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(videoURL.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let p = AVPlayer(url: videoURL)
            player = p
            p.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

// MARK: - Dual-Mode Reader

struct EoZoomableWebtoonView: UIViewRepresentable {
    let images: [URL]
    let startIndex: Int
    @Binding var currentPage: Int
    @Binding var zoomScale: CGFloat
    var onPageChanged: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.backgroundColor = .black

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        scrollView.addSubview(container)

        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            container.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            container.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        var imageViews: [UIImageView] = []
        for url in images {
            let iv = UIImageView()
            iv.contentMode = .scaleAspectFit
            iv.backgroundColor = UIColor(white: 0.08, alpha: 1.0)
            iv.translatesAutoresizingMaskIntoConstraints = false
            let ratio = EoImageHelper.aspectRatio(for: url)
            iv.heightAnchor.constraint(equalTo: iv.widthAnchor, multiplier: ratio).isActive = true
            stack.addArrangedSubview(iv)
            imageViews.append(iv)
        }

        context.coordinator.contentView = container
        context.coordinator.imageViews = imageViews
        context.coordinator.urls = images
        context.coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let safeStart = min(max(0, startIndex), max(0, imageViews.count - 1))
        context.coordinator.updateVisibleWindow(around: safeStart)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            if safeStart < imageViews.count {
                let targetY = imageViews[safeStart].frame.minY
                scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
            }
        }
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        if abs(scrollView.zoomScale - zoomScale) > 0.05 && !context.coordinator.isPinching {
            scrollView.setZoomScale(zoomScale, animated: false)
        }
    }

    static func dismantleUIView(_ uiView: UIScrollView, coordinator: Coordinator) {
        coordinator.releaseAllImages()
    }

    class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: EoZoomableWebtoonView
        weak var contentView: UIView?
        weak var scrollView: UIScrollView?
        var imageViews: [UIImageView] = []
        var urls: [URL] = []
        var loadingIndices = Set<Int>()
        var isPinching = false

        init(_ parent: EoZoomableWebtoonView) { self.parent = parent }

        func releaseAllImages() {
            loadingIndices.removeAll()
            for iv in imageViews { iv.image = nil }
        }

        func updateVisibleWindow(around center: Int) {
            guard !imageViews.isEmpty else { return }
            let loadRange = max(0, center - 2)...min(imageViews.count - 1, center + 3)
            let keepRange = max(0, center - 3)...min(imageViews.count - 1, center + 4)

            for idx in 0..<imageViews.count {
                if !keepRange.contains(idx) {
                    if imageViews[idx].image != nil {
                        imageViews[idx].image = nil
                    }
                    loadingIndices.remove(idx)
                }
            }

            for idx in loadRange {
                if imageViews[idx].image == nil && !loadingIndices.contains(idx) {
                    loadingIndices.insert(idx)
                    let targetURL = urls[idx]
                    EoImageHelper.decodeQueue.async { [weak self] in
                        let decoded = EoImageHelper.downsample(url: targetURL, maxPixel: 2400)
                        DispatchQueue.main.async {
                            guard let self = self, idx < self.imageViews.count else { return }
                            if self.loadingIndices.contains(idx) {
                                self.imageViews[idx].image = decoded
                                self.loadingIndices.remove(idx)
                            }
                        }
                    }
                }
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { contentView }
        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) { isPinching = true }
        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            isPinching = false
            DispatchQueue.main.async { self.parent.zoomScale = scale }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !imageViews.isEmpty else { return }
            let probeY = (scrollView.contentOffset.y + scrollView.bounds.height * 0.35) / max(scrollView.zoomScale, 1.0)
            for (idx, iv) in imageViews.enumerated() {
                if probeY >= iv.frame.minY && probeY <= iv.frame.maxY {
                    if parent.currentPage != idx {
                        updateVisibleWindow(around: idx)
                        DispatchQueue.main.async {
                            self.parent.currentPage = idx
                            self.parent.onPageChanged(idx)
                        }
                    }
                    break
                }
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let sv = scrollView else { return }
            let targetScale: CGFloat = sv.zoomScale > 1.2 ? 1.0 : 2.2
            sv.setZoomScale(targetScale, animated: true)
            DispatchQueue.main.async { self.parent.zoomScale = targetScale }
        }
    }
}

class EoZoomableSinglePageVC: UIViewController, UIScrollViewDelegate {
    let pageIndex: Int
    let imageURL: URL
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()

    init(pageIndex: Int, imageURL: URL) {
        self.pageIndex = pageIndex
        self.imageURL = imageURL
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        view.addSubview(scrollView)

        imageView.frame = scrollView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.contentMode = .scaleAspectFit
        scrollView.addSubview(imageView)

        let url = imageURL
        EoImageHelper.decodeQueue.async { [weak self] in
            let img = EoImageHelper.downsample(url: url, maxPixel: 2600)
            DispatchQueue.main.async { self?.imageView.image = img }
        }

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    @objc private func handleDoubleTap() {
        let target: CGFloat = scrollView.zoomScale > 1.2 ? 1.0 : 2.2
        scrollView.setZoomScale(target, animated: true)
    }
}

struct EoZoomablePageView: UIViewControllerRepresentable {
    let images: [URL]
    let startIndex: Int
    @Binding var currentPage: Int
    var onPageChanged: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pageVC = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        pageVC.dataSource = context.coordinator
        pageVC.delegate = context.coordinator
        if !images.isEmpty {
            let safeIdx = min(max(0, startIndex), images.count - 1)
            let initialVC = EoZoomableSinglePageVC(pageIndex: safeIdx, imageURL: images[safeIdx])
            pageVC.setViewControllers([initialVC], direction: .forward, animated: false)
        }
        return pageVC
    }

    func updateUIViewController(_ uiViewController: UIPageViewController, context: Context) {}

    class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: EoZoomablePageView
        init(_ parent: EoZoomablePageView) { self.parent = parent }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let vc = viewController as? EoZoomableSinglePageVC, vc.pageIndex > 0 else { return nil }
            let idx = vc.pageIndex - 1
            return EoZoomableSinglePageVC(pageIndex: idx, imageURL: parent.images[idx])
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let vc = viewController as? EoZoomableSinglePageVC, vc.pageIndex < parent.images.count - 1 else { return nil }
            let idx = vc.pageIndex + 1
            return EoZoomableSinglePageVC(pageIndex: idx, imageURL: parent.images[idx])
        }

        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let vc = pageViewController.viewControllers?.first as? EoZoomableSinglePageVC else { return }
            DispatchQueue.main.async {
                self.parent.currentPage = vc.pageIndex
                self.parent.onPageChanged(vc.pageIndex)
            }
        }
    }
}

struct EoTranslatedLine: Identifiable {
    let id = UUID()
    let original: String
    let translated: String
}

@available(iOS 16.0, *)
struct EoMangaReaderView: View {
    let folderURL: URL
    let images: [URL]
    var startIndex: Int = 0
    @ObservedObject var vault: EoVaultManager

    @AppStorage("eo_show_zoom_slider") private var showZoomSlider = false
    @State private var verticalMode = true
    @State private var currentPage = 0
    @State private var hasInitializedPage = false
    @State private var zoomScale: CGFloat = 1.0

    var body: some View {
        ZStack(alignment: .bottom) {
            if verticalMode {
                EoZoomableWebtoonView(
                    images: images,
                    startIndex: hasInitializedPage ? currentPage : startIndex,
                    currentPage: $currentPage,
                    zoomScale: $zoomScale,
                    onPageChanged: { idx in
                        vault.saveProgress(folderURL: folderURL, pageIndex: idx, totalPages: images.count)
                    }
                )
                .ignoresSafeArea(edges: .bottom)
            } else {
                EoZoomablePageView(
                    images: images,
                    startIndex: hasInitializedPage ? currentPage : startIndex,
                    currentPage: $currentPage,
                    onPageChanged: { idx in
                        vault.saveProgress(folderURL: folderURL, pageIndex: idx, totalPages: images.count)
                    }
                )
                .ignoresSafeArea(edges: .bottom)
            }

            if verticalMode && showZoomSlider {
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                    Slider(value: $zoomScale, in: 1.0...4.0, step: 0.1)
                    Text(String(format: "%.1f×", zoomScale)).font(.caption.monospacedDigit()).frame(width: 38)
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(.ultraThinMaterial).cornerRadius(20)
                .padding(.horizontal, 24).padding(.bottom, 12)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("\(currentPage + 1) / \(images.count)")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !hasInitializedPage {
                hasInitializedPage = true
                currentPage = startIndex
            }
            if !images.isEmpty {
                vault.saveProgress(folderURL: folderURL, pageIndex: currentPage, totalPages: images.count)
            }
        }
        .onDisappear {
            if !images.isEmpty {
                vault.saveProgress(folderURL: folderURL, pageIndex: currentPage, totalPages: images.count)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                #if canImport(Translation)
                if #available(iOS 18.0, *), images.indices.contains(currentPage) {
                    EoTranslateToolbarButton(imageURL: images[currentPage], pageNumber: currentPage + 1)
                }
                #endif
                if verticalMode {
                    Button(action: { withAnimation { showZoomSlider.toggle() } }) {
                        Image(systemName: showZoomSlider ? "magnifyingglass.circle.fill" : "magnifyingglass.circle")
                    }
                }
                Button(verticalMode ? "切换翻页" : "切换条漫") { verticalMode.toggle() }
            }
        }
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
struct EoTranslateToolbarButton: View {
    let imageURL: URL
    let pageNumber: Int

    @State private var isTranslating = false
    @State private var translatedPageNumber = 1
    @State private var recognizedLines: [String] = []
    @State private var translatedPairs: [EoTranslatedLine] = []
    @State private var showTranslationSheet = false
    @State private var translationConfig: TranslationSession.Configuration?

    var body: some View {
        Button(action: startOfflineTranslate) {
            if isTranslating { ProgressView() }
            else { Image(systemName: "character.bubble") }
        }
        .disabled(isTranslating)
        .translationTask(translationConfig) { session in
            guard !recognizedLines.isEmpty else { return }
            let requests = recognizedLines.enumerated().map { idx, text in
                TranslationSession.Request(sourceText: text, clientIdentifier: "\(idx)")
            }
            do {
                let responses = try await session.translations(from: requests)
                let pairs = responses.map {
                    EoTranslatedLine(original: $0.sourceText, translated: $0.targetText)
                }
                await MainActor.run {
                    translatedPairs = pairs
                    isTranslating = false
                    showTranslationSheet = true
                }
            } catch {
                await MainActor.run { isTranslating = false }
            }
        }
        .sheet(isPresented: $showTranslationSheet) {
            NavigationStack {
                List(translatedPairs) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.original).font(.caption).foregroundStyle(.secondary)
                        Text(item.translated).font(.body)
                    }
                    .padding(.vertical, 4)
                }
                .navigationTitle("第 \(translatedPageNumber) 页日漫译文")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("关闭") { showTranslationSheet = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func startOfflineTranslate() {
        let url = imageURL
        translatedPageNumber = pageNumber
        isTranslating = true
        Task.detached(priority: .userInitiated) {
            guard let uiImg = EoImageHelper.downsample(url: url, maxPixel: 2400),
                  let cgImage = uiImg.cgImage else {
                await MainActor.run { isTranslating = false }
                return
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["ja-JP"]
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([request])
            let lines = (request.results ?? [])
                .compactMap { $0.topCandidates(1).first?.string }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

            await MainActor.run {
                if lines.isEmpty {
                    isTranslating = false
                    translatedPairs = [EoTranslatedLine(original: "未识别到文字", translated: "当前页未检测到清晰的日语对话气泡")]
                    showTranslationSheet = true
                } else {
                    recognizedLines = lines
                    if translationConfig == nil {
                        translationConfig = TranslationSession.Configuration(
                            source: Locale.Language(identifier: "ja"),
                            target: Locale.Language(identifier: "zh-Hans")
                        )
                    } else {
                        translationConfig?.invalidate()
                    }
                }
            }
        }
    }
}
#endif
