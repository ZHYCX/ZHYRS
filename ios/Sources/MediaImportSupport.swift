import Foundation

/// 相册与文件导入的统一存储：尽量“移动”代替“复制”，避免多 GB 素材重复拷贝两次
enum MediaStorage {
    static func documentsDir() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func folder(_ name: String) -> URL {
        let d = documentsDir().appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func isInside(_ url: URL, folder folderURL: URL) -> Bool {
        let p = url.standardizedFileURL.path
        let base = folderURL.standardizedFileURL.path
        return p.hasPrefix(base + "/")
    }

    /// PhotosPicker 的 FileRepresentation 导入回调内调用：received.file 在回调返回后会被系统清理，
    /// 因此直接 move 到沙盒持久目录（同卷 rename，几乎零耗时），失败再退化 copy。
    static func storeTransferredFile(_ src: URL, folderName: String, prefix: String, defaultExt: String, preferredDisplayName: String? = nil) throws -> URL {
        let dir = folder(folderName)
        let rawExt = src.pathExtension.lowercased()
        let ext = (rawExt.isEmpty ? defaultExt : rawExt).filter { $0.isLetter || $0.isNumber }.prefix(5).description
        let finalExt = ext.isEmpty ? defaultExt : ext
        let dst: URL
        if let pref = preferredDisplayName, !pref.isEmpty {
            let base = ((pref as NSString).deletingPathExtension as NSString).lastPathComponent
                .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: "_")
            let cleanBase = String(base.prefix(40))
            let shortID = UUID().uuidString.prefix(6).lowercased()
            let stem = cleanBase.isEmpty ? prefix : "\(prefix)_\(cleanBase)"
            dst = dir.appendingPathComponent("\(stem)_\(shortID).\(finalExt)")
        } else {
            dst = dir.appendingPathComponent("\(prefix)_\(UUID().uuidString).\(finalExt)")
        }
        let fm = FileManager.default
        let accessing = src.startAccessingSecurityScopedResource()
        defer { if accessing { src.stopAccessingSecurityScopedResource() } }
        do {
            try fm.moveItem(at: src, to: dst)
        } catch {
            try fm.copyItem(at: src, to: dst)
        }
        return dst
    }

    /// 文件选择器（fileImporter）的外部 URL：后台线程安全域访问 + 单次原子拷贝到沙盒。
    /// 若源文件已在目标目录中则直接复用，不再二次复制。
    static func importExternalFile(_ src: URL, folderName: String, stableBaseName: String? = nil) async throws -> URL {
        let dir = folder(folderName)
        if isInside(src, folder: dir) { return src }

        return try await Task.detached(priority: .userInitiated) {
            let accessing = src.startAccessingSecurityScopedResource()
            defer { if accessing { src.stopAccessingSecurityScopedResource() } }
            let ext = src.pathExtension.isEmpty ? "dat" : src.pathExtension.lowercased()
            let base = stableBaseName ?? "import_\(UUID().uuidString)"
            let dst = dir.appendingPathComponent("\(base).\(ext)")
            let tmp = dir.appendingPathComponent(".\(UUID().uuidString).partial.\(ext)")
            let fm = FileManager.default
            try? fm.removeItem(at: tmp)
            do {
                try fm.copyItem(at: src, to: tmp)
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.moveItem(at: tmp, to: dst)
            } catch {
                try? fm.removeItem(at: tmp)
                throw error
            }
            return dst
        }.value
    }

    /// 清理旧的临时导入副本，跳过当前正在使用的文件，避免旧逻辑误删刚选的新文件
    static func cleanupOldPickedFiles(folderName: String, keeping current: URL) {
        Task.detached(priority: .utility) {
            let dir = folder(folderName)
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { return }
            let now = Date()
            let currentPath = current.standardizedFileURL.path
            for item in items where item.lastPathComponent.hasPrefix("picked_") {
                guard item.standardizedFileURL.path != currentPath else { continue }
                let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
                if now.timeIntervalSince(date) > 24 * 3600 {
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }
    }
}
