import Foundation
import SwiftUI
import UIKit
import CryptoKit
import CommonCrypto
import Security
import UniformTypeIdentifiers

extension UTType {
    static let eoBackup = UTType(exportedAs: "com.eo.reader.eobak", conformingTo: .data)
    static let eoVault = UTType(exportedAs: "com.eo.reader.eovault", conformingTo: .data)
}

struct EoBackupProgressItem: Codable, Equatable {
    let relativeFolderPath: String
    let title: String
    let pageIndex: Int
    let totalPages: Int
}

struct EoBackupSettingsPayload: Codable {
    let requireAuth: Bool
    let blurInBackground: Bool
    let recentLimit: Int
    let showZoomSlider: Bool
}

struct EoBackupExportResult {
    let fileURL: URL
    let fileCount: Int
    let totalRawBytes: Int64
    let archiveBytes: Int64
}

struct EoBackupImportResult {
    let importedFiles: Int
    let skippedIdentical: Int
    let renamedConflicts: Int
    let restoredDirs: Int
    let restoredProgressCount: Int
    let restoredSettings: Bool
}

enum EoBackupError: LocalizedError {
    case emptyPassword
    case passwordMismatch
    case invalidFormat(String)
    case wrongPasswordOrCorrupted
    case truncatedArchive
    case checksumMismatch(String)
    case invalidPath(String)
    case cryptoFailure(String)
    case ioFailure(String)

    var errorDescription: String? {
        switch self {
        case .emptyPassword:
            return "请输入备份密码"
        case .passwordMismatch:
            return "两次输入的密码不一致"
        case .invalidFormat(let detail):
            return "备份文件格式无效：\(detail)"
        case .wrongPasswordOrCorrupted:
            return "密码错误或备份文件已损坏（AES-GCM 校验未通过）"
        case .truncatedArchive:
            return "备份文件不完整或被截断"
        case .checksumMismatch(let name):
            return "文件完整性校验失败（SHA-256 不匹配）：\(name)"
        case .invalidPath(let path):
            return "检测到不安全的路径：\(path)"
        case .cryptoFailure(let msg):
            return "加密/解密失败：\(msg)"
        case .ioFailure(let msg):
            return "文件读写失败：\(msg)"
        }
    }
}

/// 无损加密备份格式 EOBAKv01：
/// - 文件头 36 字节: "EOBAKv01"(8B) + salt(16B) + iterations(UInt32 BE, 4B) + noncePrefix(8B)
/// - 密钥派生: PBKDF2-HMAC-SHA256 -> AES-256-GCM
/// - 数据帧（流式逐块加密，零压缩，保持原图/原视频逐字节无损）:
///   [isFinal: 1B][sealedLen: UInt32 BE][ciphertext][GCM tag: 16B]
///   AAD = magic(8B) + frameIndex(UInt64 BE, 8B) + isFinal(1B)
///   Nonce = noncePrefix(8B) + frameIndex(UInt32 BE, 4B)
/// - 明文记录类型:
///   0x01 = 阅读进度 JSON, 0x02 = 设置 JSON, 0x10 = 空目录,
///   0x20 = 文件头(pathLen:u16 + path + fileSize:u64),
///   0x21 = 文件原始字节块(<=1MB), 0x22 = 文件尾(SHA-256 32B), 0xFF = 归档结束
enum EoBackupCodec {
    static let magic = Data("EOBAKv01".utf8)
    static let saltSize = 16
    static let noncePrefixSize = 8
    static let headerSize = 8 + 16 + 4 + 8 // 36 bytes
    static let defaultIterations: UInt32 = 120_000
    static let chunkSize = 1 * 1024 * 1024 // 1 MB raw streaming chunks
    static let maxSealedFrameLen: UInt32 = 4 * 1024 * 1024
    static let gcmTagSize = 16

    static let progressUserDefaultsKey = "eo_recent_reading_progress_v2"

    static func sanitizeRelativePath(_ raw: String) -> String? {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }
        var cleaned: [String] = []
        for part in parts {
            let s = String(part)
                .replacingOccurrences(of: ":", with: "_")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty || s == "." || s == ".." {
                return nil
            }
            if s.unicodeScalars.contains(where: { $0.value < 0x20 }) {
                return nil
            }
            cleaned.append(s)
        }
        return cleaned.joined(separator: "/")
    }

    static func exportVault(
        rootURL: URL,
        password: String,
        progressItems: [EoBackupProgressItem],
        settings: EoBackupSettingsPayload,
        onProgress: @escaping (String, Double) -> Void
    ) throws -> EoBackupExportResult {
        guard !password.isEmpty else { throw EoBackupError.emptyPassword }

        let fm = FileManager.default
        let stdRoot = rootURL.standardizedFileURL
        let stdRootPrefix = stdRoot.path.hasSuffix("/") ? stdRoot.path : stdRoot.path + "/"

        var dirRelPaths: [String] = []
        var fileEntries: [(url: URL, relPath: String, size: Int64)] = []
        var totalRawBytes: Int64 = 0

        if let enumerator = fm.enumerator(
            at: stdRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                let stdURL = url.standardizedFileURL
                guard stdURL.path.hasPrefix(stdRootPrefix) else { continue }
                let relRaw = String(stdURL.path.dropFirst(stdRootPrefix.count))
                guard let rel = sanitizeRelativePath(relRaw) else { continue }
                let values = try? stdURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
                if values?.isDirectory == true {
                    dirRelPaths.append(rel)
                } else if values?.isRegularFile == true {
                    let size = Int64(values?.fileSize ?? 0)
                    fileEntries.append((stdURL, rel, size))
                    totalRawBytes += size
                }
            }
        }
        dirRelPaths.sort()
        fileEntries.sort { $0.relPath < $1.relPath }

        let salt = try randomBytes(count: saltSize)
        let noncePrefix = try randomBytes(count: noncePrefixSize)
        let key = try deriveKey(password: password, salt: salt, iterations: defaultIterations)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let outName = "EoVault_Backup_\(formatter.string(from: Date())).eobak"
        let outURL = fm.temporaryDirectory.appendingPathComponent(outName)
        try? fm.removeItem(at: outURL)
        guard fm.createFile(atPath: outURL.path, contents: nil) else {
            throw EoBackupError.ioFailure("无法创建临时备份文件")
        }

        do {
            let outHandle = try FileHandle(forWritingTo: outURL)
            defer { try? outHandle.close() }

            var header = Data()
            header.append(magic)
            header.append(salt)
            header.append(uint32BE(defaultIterations))
            header.append(noncePrefix)
            try outHandle.write(contentsOf: header)

            var frameIndex: UInt64 = 0
            func writeFrame(isFinal: UInt8, plaintext: Data) throws {
                guard frameIndex < UInt64(UInt32.max) else {
                    throw EoBackupError.cryptoFailure("备份文件帧数超出上限")
                }
                let nonceData = makeNonce(prefix: noncePrefix, index: UInt32(frameIndex))
                let nonce = try AES.GCM.Nonce(data: nonceData)
                let aad = makeAAD(frameIndex: frameIndex, isFinal: isFinal)
                let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
                let combinedLen = UInt32(sealed.ciphertext.count + sealed.tag.count)
                var frameHeader = Data(capacity: 5)
                frameHeader.append(isFinal)
                frameHeader.append(uint32BE(combinedLen))
                try outHandle.write(contentsOf: frameHeader)
                try outHandle.write(contentsOf: sealed.ciphertext)
                try outHandle.write(contentsOf: sealed.tag)
                frameIndex += 1
            }

            if let progData = try? JSONEncoder().encode(progressItems) {
                var rec = Data([0x01])
                rec.append(progData)
                try writeFrame(isFinal: 0x00, plaintext: rec)
            }

            if let settingsData = try? JSONEncoder().encode(settings) {
                var rec = Data([0x02])
                rec.append(settingsData)
                try writeFrame(isFinal: 0x00, plaintext: rec)
            }

            for dirRel in dirRelPaths {
                let pathData = Data(dirRel.utf8)
                var rec = Data([0x10])
                rec.append(pathData)
                try writeFrame(isFinal: 0x00, plaintext: rec)
            }

            var processedBytes: Int64 = 0
            let denom = Double(max(totalRawBytes, 1))
            for (idx, entry) in fileEntries.enumerated() {
                onProgress("正在加密 (\(idx + 1)/\(fileEntries.count))：\(entry.url.lastPathComponent)",
                           Double(processedBytes) / denom)
                let pathData = Data(entry.relPath.utf8)
                guard pathData.count <= Int(UInt16.max) else {
                    throw EoBackupError.invalidPath(entry.relPath)
                }

                var startRec = Data([0x20])
                startRec.append(uint16BE(UInt16(pathData.count)))
                startRec.append(pathData)
                startRec.append(uint64BE(UInt64(max(0, entry.size))))
                try writeFrame(isFinal: 0x00, plaintext: startRec)

                let inHandle = try FileHandle(forReadingFrom: entry.url)
                defer { try? inHandle.close() }
                var hasher = SHA256()

                while true {
                    let shouldBreak: Bool = try autoreleasepool {
                        let chunk = try inHandle.read(upToCount: chunkSize) ?? Data()
                        if chunk.isEmpty { return true }
                        hasher.update(data: chunk)
                        var chunkRec = Data(capacity: 1 + chunk.count)
                        chunkRec.append(0x21)
                        chunkRec.append(chunk)
                        try writeFrame(isFinal: 0x00, plaintext: chunkRec)
                        processedBytes += Int64(chunk.count)
                        onProgress("正在加密 (\(idx + 1)/\(fileEntries.count))：\(entry.url.lastPathComponent)",
                                   min(0.99, Double(processedBytes) / denom))
                        return false
                    }
                    if shouldBreak { break }
                }

                let digest = Data(hasher.finalize())
                var endRec = Data([0x22])
                endRec.append(digest)
                try writeFrame(isFinal: 0x00, plaintext: endRec)
            }

            try writeFrame(isFinal: 0x01, plaintext: Data([0xFF]))
            let attrs = try fm.attributesOfItem(atPath: outURL.path)
            let archiveBytes = (attrs[.size] as? Int64) ?? 0
            onProgress("加密导出完成", 1.0)
            return EoBackupExportResult(
                fileURL: outURL,
                fileCount: fileEntries.count,
                totalRawBytes: totalRawBytes,
                archiveBytes: archiveBytes
            )
        } catch let e as EoBackupError {
            try? fm.removeItem(at: outURL)
            throw e
        } catch {
            try? fm.removeItem(at: outURL)
            throw EoBackupError.ioFailure(error.localizedDescription)
        }
    }

    static func importVault(
        archiveURL: URL,
        rootURL: URL,
        password: String,
        restoreSettings: Bool,
        existingProgress: [EoBackupProgressItem],
        onProgress: @escaping (String, Double) -> Void
    ) throws -> (result: EoBackupImportResult, mergedProgress: [EoBackupProgressItem], settings: EoBackupSettingsPayload?) {
        guard !password.isEmpty else { throw EoBackupError.emptyPassword }

        let fm = FileManager.default
        let stdRoot = rootURL.standardizedFileURL
        try fm.createDirectory(at: stdRoot, withIntermediateDirectories: true)
        let stdRootPrefix = stdRoot.path.hasSuffix("/") ? stdRoot.path : stdRoot.path + "/"

        let archiveAttrs = try fm.attributesOfItem(atPath: archiveURL.path)
        let archiveTotalBytes = max((archiveAttrs[.size] as? Int64) ?? 1, 1)

        let inHandle = try FileHandle(forReadingFrom: archiveURL)
        defer { try? inHandle.close() }

        guard let header = try readExact(from: inHandle, count: headerSize) else {
            throw EoBackupError.invalidFormat("文件过小")
        }
        guard header.subdata(in: 0..<8) == magic else {
            throw EoBackupError.invalidFormat("不是有效的 .eobak 加密备份文件")
        }
        let salt = header.subdata(in: 8..<24)
        let iterations = readUInt32BE(header, offset: 24)
        guard iterations >= 1_000 && iterations <= 10_000_000 else {
            throw EoBackupError.invalidFormat("KDF 迭代参数异常")
        }
        let noncePrefix = header.subdata(in: 28..<36)
        let key = try deriveKey(password: password, salt: salt, iterations: iterations)

        var readBytes: Int64 = Int64(headerSize)
        var frameIndex: UInt64 = 0
        var finished = false

        var currentFileRel: String?
        var currentFileExpectedSize: UInt64 = 0
        var currentFileWritten: UInt64 = 0
        var currentTempURL: URL?
        var currentOutHandle: FileHandle?
        var currentHasher: SHA256?

        func cleanupActiveTemp() {
            try? currentOutHandle?.close()
            currentOutHandle = nil
            if let tmp = currentTempURL {
                try? fm.removeItem(at: tmp)
            }
            currentTempURL = nil
            currentFileRel = nil
            currentHasher = nil
            currentFileExpectedSize = 0
            currentFileWritten = 0
        }

        var importedFiles = 0
        var skippedIdentical = 0
        var renamedConflicts = 0
        var restoredDirs = 0
        var restoredProgressItems: [EoBackupProgressItem] = []
        var restoredSettings: EoBackupSettingsPayload?

        do {
            while true {
                let done: Bool = try autoreleasepool {
                    guard let frameHead = try readExact(from: inHandle, count: 5) else {
                        throw EoBackupError.truncatedArchive
                    }
                    let isFinal = frameHead[frameHead.startIndex]
                    guard isFinal == 0x00 || isFinal == 0x01 else {
                        throw EoBackupError.invalidFormat("非法的帧标记")
                    }
                    let sealedLen = readUInt32BE(frameHead, offset: 1)
                    guard sealedLen >= UInt32(gcmTagSize) && sealedLen <= maxSealedFrameLen else {
                        throw EoBackupError.invalidFormat("非法的帧长度")
                    }
                    guard let sealedBytes = try readExact(from: inHandle, count: Int(sealedLen)) else {
                        throw EoBackupError.truncatedArchive
                    }
                    readBytes += Int64(5) + Int64(sealedLen)

                    guard frameIndex < UInt64(UInt32.max) else {
                        throw EoBackupError.invalidFormat("帧索引溢出")
                    }
                    let nonce = try AES.GCM.Nonce(data: makeNonce(prefix: noncePrefix, index: UInt32(frameIndex)))
                    let aad = makeAAD(frameIndex: frameIndex, isFinal: isFinal)
                    let splitAt = sealedBytes.count - gcmTagSize
                    let ct = sealedBytes.prefix(splitAt)
                    let tag = sealedBytes.suffix(gcmTagSize)
                    let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
                    let plaintext: Data
                    do {
                        plaintext = try AES.GCM.open(sealedBox, using: key, authenticating: aad)
                    } catch {
                        throw EoBackupError.wrongPasswordOrCorrupted
                    }
                    frameIndex += 1

                    guard let recType = plaintext.first else {
                        throw EoBackupError.invalidFormat("空记录帧")
                    }
                    let body = plaintext.dropFirst()

                    if isFinal == 0x01 {
                        guard recType == 0xFF, currentTempURL == nil else {
                            throw EoBackupError.invalidFormat("结束帧状态异常")
                        }
                        finished = true
                        return true
                    }

                    switch recType {
                    case 0x01:
                        if let decoded = try? JSONDecoder().decode([EoBackupProgressItem].self, from: Data(body)) {
                            restoredProgressItems = decoded
                        }
                    case 0x02:
                        if restoreSettings,
                           let decoded = try? JSONDecoder().decode(EoBackupSettingsPayload.self, from: Data(body)) {
                            restoredSettings = decoded
                        }
                    case 0x10:
                        guard let rawPath = String(data: Data(body), encoding: .utf8),
                              let safeRel = sanitizeRelativePath(rawPath) else {
                            throw EoBackupError.invalidPath("(目录路径)")
                        }
                        let targetDir = stdRoot.appendingPathComponent(safeRel, isDirectory: true).standardizedFileURL
                        guard targetDir.path.hasPrefix(stdRootPrefix) else {
                            throw EoBackupError.invalidPath(safeRel)
                        }
                        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
                        restoredDirs += 1
                    case 0x20:
                        guard currentTempURL == nil else {
                            throw EoBackupError.invalidFormat("上一个文件未正常结束")
                        }
                        let b = Data(body)
                        guard b.count >= 10 else { throw EoBackupError.invalidFormat("文件头过短") }
                        let pathLen = Int(readUInt16BE(b, offset: 0))
                        guard b.count == 2 + pathLen + 8 else { throw EoBackupError.invalidFormat("文件头长度不匹配") }
                        let pathData = b.subdata(in: 2..<(2 + pathLen))
                        guard let rawPath = String(data: pathData, encoding: .utf8),
                              let safeRel = sanitizeRelativePath(rawPath) else {
                            throw EoBackupError.invalidPath("(文件路径)")
                        }
                        let targetFile = stdRoot.appendingPathComponent(safeRel, isDirectory: false).standardizedFileURL
                        guard targetFile.path.hasPrefix(stdRootPrefix) else {
                            throw EoBackupError.invalidPath(safeRel)
                        }
                        let expectedSize = readUInt64BE(b, offset: 2 + pathLen)
                        let tmpURL = fm.temporaryDirectory.appendingPathComponent("eobak_\(UUID().uuidString).part")
                        try? fm.removeItem(at: tmpURL)
                        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
                            throw EoBackupError.ioFailure("无法创建临时解密文件")
                        }
                        currentFileRel = safeRel
                        currentFileExpectedSize = expectedSize
                        currentFileWritten = 0
                        currentTempURL = tmpURL
                        currentOutHandle = try FileHandle(forWritingTo: tmpURL)
                        currentHasher = SHA256()
                        onProgress("正在恢复：\(targetFile.lastPathComponent)",
                                   min(0.99, Double(readBytes) / Double(archiveTotalBytes)))
                    case 0x21:
                        guard let outHandle = currentOutHandle, var hasher = currentHasher else {
                            throw EoBackupError.invalidFormat("收到孤立的文件数据块")
                        }
                        let chunk = Data(body)
                        try outHandle.write(contentsOf: chunk)
                        hasher.update(data: chunk)
                        currentHasher = hasher
                        currentFileWritten += UInt64(chunk.count)
                        onProgress("正在恢复：\(currentFileRel.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "")",
                                   min(0.99, Double(readBytes) / Double(archiveTotalBytes)))
                    case 0x22:
                        guard let safeRel = currentFileRel,
                              let tmpURL = currentTempURL,
                              let outHandle = currentOutHandle,
                              let hasher = currentHasher else {
                            throw EoBackupError.invalidFormat("收到孤立的文件结束标记")
                        }
                        let expectedSHA = Data(body)
                        guard expectedSHA.count == 32 else {
                            throw EoBackupError.invalidFormat("SHA-256 长度异常")
                        }
                        try outHandle.close()
                        currentOutHandle = nil
                        let actualSHA = Data(hasher.finalize())
                        guard currentFileWritten == currentFileExpectedSize, actualSHA == expectedSHA else {
                            throw EoBackupError.checksumMismatch(safeRel)
                        }

                        var targetURL = stdRoot.appendingPathComponent(safeRel, isDirectory: false).standardizedFileURL
                        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                        if fm.fileExists(atPath: targetURL.path) {
                            let existingSize = ((try? fm.attributesOfItem(atPath: targetURL.path))?[.size] as? NSNumber)?.uint64Value
                            if existingSize == currentFileExpectedSize,
                               let existingSHA = try? fileSHA256(url: targetURL),
                               existingSHA == actualSHA {
                                skippedIdentical += 1
                                try? fm.removeItem(at: tmpURL)
                            } else {
                                let stem = targetURL.deletingPathExtension().lastPathComponent
                                let ext = targetURL.pathExtension
                                let suffix = String(UUID().uuidString.prefix(4)).lowercased()
                                let newName = ext.isEmpty ? "\(stem)_bak_\(suffix)" : "\(stem)_bak_\(suffix).\(ext)"
                                targetURL = targetURL.deletingLastPathComponent().appendingPathComponent(newName)
                                try fm.moveItem(at: tmpURL, to: targetURL)
                                renamedConflicts += 1
                                importedFiles += 1
                            }
                        } else {
                            try fm.moveItem(at: tmpURL, to: targetURL)
                            importedFiles += 1
                        }

                        currentTempURL = nil
                        currentFileRel = nil
                        currentHasher = nil
                        currentFileExpectedSize = 0
                        currentFileWritten = 0
                    default:
                        throw EoBackupError.invalidFormat("未知记录类型 \(recType)")
                    }
                    return false
                }
                if done { break }
            }

            guard finished else { throw EoBackupError.truncatedArchive }

            // 确认没有未读取的尾部脏数据
            if let trailing = try inHandle.read(upToCount: 1), !trailing.isEmpty {
                throw EoBackupError.invalidFormat("备份文件尾部存在异常数据")
            }

            var mergedProgress = existingProgress
            var seen = Set(existingProgress.map { $0.relativeFolderPath })
            var addedProgress = 0
            for item in restoredProgressItems {
                if let safeRel = sanitizeRelativePath(item.relativeFolderPath), !seen.contains(safeRel) {
                    mergedProgress.append(
                        EoBackupProgressItem(
                            relativeFolderPath: safeRel,
                            title: item.title,
                            pageIndex: item.pageIndex,
                            totalPages: item.totalPages
                        )
                    )
                    seen.insert(safeRel)
                    addedProgress += 1
                }
            }
            if mergedProgress.count > 10 {
                mergedProgress = Array(mergedProgress.prefix(10))
            }

            onProgress("恢复完成", 1.0)
            return (
                EoBackupImportResult(
                    importedFiles: importedFiles,
                    skippedIdentical: skippedIdentical,
                    renamedConflicts: renamedConflicts,
                    restoredDirs: restoredDirs,
                    restoredProgressCount: addedProgress,
                    restoredSettings: restoredSettings != nil
                ),
                mergedProgress,
                restoredSettings
            )
        } catch let e as EoBackupError {
            cleanupActiveTemp()
            throw e
        } catch {
            cleanupActiveTemp()
            throw EoBackupError.ioFailure(error.localizedDescription)
        }
    }

    static func fileSHA256(url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let done: Bool = try autoreleasepool {
                let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { return true }
                hasher.update(data: chunk)
                return false
            }
            if done { break }
        }
        return Data(hasher.finalize())
    }

    private static func deriveKey(password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        let passwordData = Data(password.utf8)
        guard !passwordData.isEmpty else { throw EoBackupError.emptyPassword }
        var derived = Data(count: 32)
        let status: Int32 = derived.withUnsafeMutableBytes { outBuf in
            passwordData.withUnsafeBytes { passBuf in
                salt.withUnsafeBytes { saltBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBuf.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        outBuf.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw EoBackupError.cryptoFailure("PBKDF2 status \(status)")
        }
        return SymmetricKey(data: derived)
    }

    private static func randomBytes(count: Int) throws -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buf -> Int32 in
            guard let ptr = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, ptr)
        }
        guard status == errSecSuccess else {
            throw EoBackupError.cryptoFailure("SecRandomCopyBytes status \(status)")
        }
        return data
    }

    private static func readExact(from handle: FileHandle, count: Int) throws -> Data? {
        var buf = Data()
        buf.reserveCapacity(count)
        while buf.count < count {
            let chunk = try handle.read(upToCount: count - buf.count) ?? Data()
            if chunk.isEmpty {
                return nil
            }
            buf.append(chunk)
        }
        return buf
    }

    private static func makeNonce(prefix: Data, index: UInt32) -> Data {
        var data = Data(capacity: 12)
        data.append(prefix)
        data.append(uint32BE(index))
        return data
    }

    private static func makeAAD(frameIndex: UInt64, isFinal: UInt8) -> Data {
        var data = Data(capacity: 17)
        data.append(magic)
        data.append(uint64BE(frameIndex))
        data.append(isFinal)
        return data
    }

    private static func uint16BE(_ v: UInt16) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 2)
    }

    private static func uint32BE(_ v: UInt32) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 4)
    }

    private static func uint64BE(_ v: UInt64) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 8)
    }

    private static func readUInt16BE(_ data: Data, offset: Int) -> UInt16 {
        let s = data.index(data.startIndex, offsetBy: offset)
        let b0 = UInt16(data[s])
        let b1 = UInt16(data[data.index(after: s)])
        return (b0 << 8) | b1
    }

    private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        let s = data.index(data.startIndex, offsetBy: offset)
        var v: UInt32 = 0
        for i in 0..<4 {
            v = (v << 8) | UInt32(data[data.index(s, offsetBy: i)])
        }
        return v
    }

    private static func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        let s = data.index(data.startIndex, offsetBy: offset)
        var v: UInt64 = 0
        for i in 0..<8 {
            v = (v << 8) | UInt64(data[data.index(s, offsetBy: i)])
        }
        return v
    }
}

struct EoActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onComplete: (() -> Void)?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in
            onComplete?()
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct EoBackupExportSheet: View {
    let rootURL: URL
    let progressItems: [EoBackupProgressItem]
    let currentSettings: EoBackupSettingsPayload
    @Environment(\.dismiss) private var dismiss

    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var isWorking = false
    @State private var statusText = ""
    @State private var progress: Double = 0
    @State private var errorMessage: String?
    @State private var exportResult: EoBackupExportResult?
    @State private var showShareSheet = false

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("设置加密密码"), footer: Text("使用 AES-256-GCM + PBKDF2-SHA256 逐块流式加密，所有图片、漫画、视频按原始字节保存，绝不压缩画质。请妥善牢记密码，忘记后无法恢复。")) {
                    SecureField("输入备份密码", text: $password)
                        .disabled(isWorking)
                    SecureField("再次确认密码", text: $confirmPassword)
                        .disabled(isWorking)
                }

                if isWorking || !statusText.isEmpty {
                    Section("导出进度") {
                        ProgressView(value: progress)
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                if let res = exportResult {
                    Section("备份已生成") {
                        Text("文件数：\(res.fileCount) 个")
                        Text("原始大小：\(ByteCountFormatter.string(fromByteCount: res.totalRawBytes, countStyle: .file))")
                        Text("加密包大小：\(ByteCountFormatter.string(fromByteCount: res.archiveBytes, countStyle: .file))")
                        Button("保存 / 分享备份文件 (.eobak)") {
                            showShareSheet = true
                        }
                    }
                }

                if let err = errorMessage {
                    Section {
                        Text(err).foregroundColor(.red).font(.footnote)
                    }
                }

                Section {
                    Button(action: startExport) {
                        HStack {
                            Spacer()
                            if isWorking {
                                ProgressView().padding(.trailing, 6)
                                Text("正在加密导出...")
                            } else {
                                Text("开始无损加密导出").bold()
                            }
                            Spacer()
                        }
                    }
                    .disabled(isWorking || password.isEmpty || confirmPassword.isEmpty)
                }
            }
            .navigationTitle("导出加密备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                        .disabled(isWorking)
                }
            }
            .sheet(isPresented: $showShareSheet) {
                if let url = exportResult?.fileURL {
                    EoActivityShareSheet(items: [url])
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func startExport() {
        errorMessage = nil
        guard !password.isEmpty else {
            errorMessage = EoBackupError.emptyPassword.localizedDescription
            return
        }
        guard password == confirmPassword else {
            errorMessage = EoBackupError.passwordMismatch.localizedDescription
            return
        }
        isWorking = true
        progress = 0
        statusText = "正在扫描私密库文件..."
        exportResult = nil

        let root = rootURL
        let pwd = password
        let progs = progressItems
        let sets = currentSettings

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let res = try EoBackupCodec.exportVault(
                    rootURL: root,
                    password: pwd,
                    progressItems: progs,
                    settings: sets
                ) { msg, pct in
                    DispatchQueue.main.async {
                        statusText = msg
                        progress = pct
                    }
                }
                DispatchQueue.main.async {
                    exportResult = res
                    isWorking = false
                    showShareSheet = true
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = error.localizedDescription
                    isWorking = false
                }
            }
        }
    }
}

struct EoBackupImportSheet: View {
    let archiveURL: URL
    let rootURL: URL
    let existingProgress: [EoBackupProgressItem]
    let onImported: ([EoBackupProgressItem], EoBackupSettingsPayload?) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var password = ""
    @State private var restoreSettings = true
    @State private var isWorking = false
    @State private var statusText = ""
    @State private var progress: Double = 0
    @State private var errorMessage: String?
    @State private var importResult: EoBackupImportResult?

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("备份文件"), footer: Text("导入采用合并模式：完全相同的文件自动跳过，同名不同内容自动改名保留，绝不覆盖或删除已有数据。")) {
                    Text(archiveURL.lastPathComponent)
                        .font(.subheadline)
                        .lineLimit(2)
                    SecureField("输入解密密码", text: $password)
                        .disabled(isWorking)
                    Toggle("同时恢复阅读器设置", isOn: $restoreSettings)
                        .disabled(isWorking)
                }

                if isWorking || !statusText.isEmpty {
                    Section("导入进度") {
                        ProgressView(value: progress)
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                if let res = importResult {
                    Section("导入完成（无损校验通过）") {
                        Text("新导入文件：\(res.importedFiles) 个")
                        Text("跳过完全相同文件：\(res.skippedIdentical) 个")
                        if res.renamedConflicts > 0 {
                            Text("同名不同内容已改名保留：\(res.renamedConflicts) 个")
                        }
                        Text("恢复阅读记录：\(res.restoredProgressCount) 条")
                        Button("完成") { dismiss() }
                            .font(.headline)
                    }
                }

                if let err = errorMessage {
                    Section {
                        Text(err).foregroundColor(.red).font(.footnote)
                    }
                }

                if importResult == nil {
                    Section {
                        Button(action: startImport) {
                            HStack {
                                Spacer()
                                if isWorking {
                                    ProgressView().padding(.trailing, 6)
                                    Text("正在校验并恢复...")
                                } else {
                                    Text("开始无损解密恢复").bold()
                                }
                                Spacer()
                            }
                        }
                        .disabled(isWorking || password.isEmpty)
                    }
                }
            }
            .navigationTitle("导入加密备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                        .disabled(isWorking)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func startImport() {
        errorMessage = nil
        guard !password.isEmpty else {
            errorMessage = EoBackupError.emptyPassword.localizedDescription
            return
        }
        isWorking = true
        progress = 0
        statusText = "正在打开加密备份..."

        let srcURL = archiveURL
        let root = rootURL
        let pwd = password
        let wantSettings = restoreSettings
        let curProg = existingProgress

        DispatchQueue.global(qos: .userInitiated).async {
            let accessed = srcURL.startAccessingSecurityScopedResource()
            defer { if accessed { srcURL.stopAccessingSecurityScopedResource() } }

            do {
                let outcome = try EoBackupCodec.importVault(
                    archiveURL: srcURL,
                    rootURL: root,
                    password: pwd,
                    restoreSettings: wantSettings,
                    existingProgress: curProg
                ) { msg, pct in
                    DispatchQueue.main.async {
                        statusText = msg
                        progress = pct
                    }
                }
                DispatchQueue.main.async {
                    importResult = outcome.result
                    isWorking = false
                    onImported(outcome.mergedProgress, outcome.settings)
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = error.localizedDescription
                    isWorking = false
                }
            }
        }
    }
}
