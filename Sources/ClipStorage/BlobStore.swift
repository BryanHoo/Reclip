import ClipCore
import Compression
import CryptoKit
import Foundation

public final class BlobStore: Sendable {
    // 沿用 Clio 1.4.4 的文件头，后接 8 字节大端原始长度和 LZFSE 数据。
    private static let compressedMagic = Data("CLIOZ1\0\0".utf8)
    private static let headerSize = compressedMagic.count + MemoryLayout<UInt64>.size

    public let baseDirectory: URL
    public let blobsDirectory: URL
    public let thumbnailsDirectory: URL

    public init(baseDirectory: URL) throws {
        self.baseDirectory = baseDirectory
        self.blobsDirectory = baseDirectory.appendingPathComponent("Blobs", isDirectory: true)
        self.thumbnailsDirectory = baseDirectory.appendingPathComponent("Thumbnails", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
    }

    public static func sha256Hex(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func blobURL(for hash: String) -> URL {
        let prefix = String(hash.prefix(2))
        return blobsDirectory
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent("\(hash).bin", isDirectory: false)
    }

    public func writeBlob(_ data: Data) throws -> String {
        let hash = Self.sha256Hex(for: data)
        let url = blobURL(for: hash)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoded(data).write(to: url, options: .atomic)
        }
        return hash
    }

    private static func encoded(_ data: Data) -> Data {
        // 已压缩的图片无需再次编码。只在含文件头仍能节省至少 10% 时采用压缩结果。
        guard data.count > ClioConstants.inlineDataThresholdBytes,
              data.count <= ClioConstants.maxSingleRepresentationBytes,
              !data.starts(with: [0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]),
              !data.starts(with: [0xFF, 0xD8, 0xFF]),
              !data.starts(with: "GIF8".utf8),
              !data.dropFirst(4).starts(with: "ftyp".utf8),
              !data.dropFirst(8).starts(with: "WEBP".utf8),
              let compressed = try? (data as NSData).compressed(using: .lzfse),
              (compressed.length + headerSize) * 10 <= data.count * 9 else { return data }
        var result = compressedMagic
        withUnsafeBytes(of: UInt64(data.count).bigEndian) { result.append(contentsOf: $0) }
        result.append(compressed as Data)
        return result
    }

    public func readBlob(hash: String) throws -> Data? {
        let url = blobURL(for: hash)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let blob = Self.decoded(try Data(contentsOf: url), hash: hash) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return blob.data
    }

    private static func decoded(_ raw: Data, hash: String) -> (data: Data, compressed: Bool)? {
        // 哈希始终对应原始内容。先匹配旧文件，避免误解码碰巧带有相同前缀的剪贴板数据。
        if sha256Hex(for: raw) == hash { return (raw, false) }
        guard raw.count > headerSize, raw.starts(with: compressedMagic) else { return nil }
        let length = raw.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: compressedMagic.count, as: UInt64.self).bigEndian
        }
        // 长度可能来自外部备份。先限界再转 Int，多留一个字节以识别输出被截断的情况。
        guard length > raw.count, length <= ClioConstants.maxSingleRepresentationBytes else { return nil }
        var data = Data(count: Int(length) + 1)
        let decoded = data.withUnsafeMutableBytes { output in
            raw.withUnsafeBytes { input -> Int in
                guard let dst = output.bindMemory(to: UInt8.self).baseAddress,
                      let src = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, output.count, src + headerSize,
                                                 input.count - headerSize, nil, COMPRESSION_LZFSE)
            }
        }
        guard decoded == length else { return nil }
        data.removeLast()
        guard sha256Hex(for: data) == hash else { return nil }
        return (data, true)
    }

    enum BackupAction { case validateOnly, expandForExport, compressForImport }

    func validateBlob(hash: String, action: BackupAction = .validateOnly) throws {
        let url = blobURL(for: hash)
        // 哈希来自备份数据库。只允许本目录内的内容寻址文件，不能沿符号链接读取其他文件。
        let root = baseDirectory.resolvingSymlinksInPath()
        guard hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit),
              url.resolvingSymlinksInPath().path == root.appendingPathComponent("Blobs/\(hash.prefix(2))/\(hash).bin").path,
              FileManager.default.fileExists(atPath: url.path),
              let blob = Self.decoded(try Data(contentsOf: url), hash: hash) else {
            throw NSError(domain: "ClioBackup", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "剪贴板原始文件缺失或校验失败，无法完成备份操作。"
            ])
        }
        // 仅改写校验通过的临时快照。ZIP 保留原始字节，恢复到本地时复用新采集的压缩规则。
        if action == .expandForExport && blob.compressed {
            try blob.data.write(to: url, options: .atomic)
        } else if action == .compressForImport && !blob.compressed {
            let encoded = Self.encoded(blob.data)
            if encoded.count < blob.data.count {
                try encoded.write(to: url, options: .atomic)
            }
        }
    }

    public func thumbnailURL(for relativePath: String) -> URL {
        thumbnailsDirectory.appendingPathComponent(relativePath, isDirectory: false)
    }

    public func writeThumbnail(_ data: Data, filename: String) throws -> String {
        let url = thumbnailURL(for: filename)
        try FileManager.default.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return filename
    }

    public func deleteBlobs(excluding referencedHashes: Set<String>) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: blobsDirectory.path) else { return 0 }
        var deletedCount = 0

        let subdirs = try fm.contentsOfDirectory(at: blobsDirectory, includingPropertiesForKeys: nil)
        for subdir in subdirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: subdir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let files = try fm.contentsOfDirectory(at: subdir, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "bin" {
                let hash = file.deletingPathExtension().lastPathComponent
                if !referencedHashes.contains(hash) {
                    try? fm.removeItem(at: file)
                    deletedCount += 1
                }
            }
            if let remaining = try? fm.contentsOfDirectory(at: subdir, includingPropertiesForKeys: nil), remaining.isEmpty {
                try? fm.removeItem(at: subdir)
            }
        }
        return deletedCount
    }

    public func deleteThumbnails(excluding referencedPaths: Set<String>) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: thumbnailsDirectory.path) else { return 0 }
        var deletedCount = 0

        let files = try fm.contentsOfDirectory(at: thumbnailsDirectory, includingPropertiesForKeys: nil)
        for file in files {
            let name = file.lastPathComponent
            if !referencedPaths.contains(name) {
                try? fm.removeItem(at: file)
                deletedCount += 1
            }
        }
        return deletedCount
    }
}
