import CryptoKit
import Foundation
import os

/// Reads and writes one project file. Every write is checked before it replaces the previous one.
actor ProjectDisk {
    static let fileName = "tempo-project.json"
    static let previousName = "tempo-project.previous.json"

    struct Candidate: Identifiable, Equatable {
        let url: URL
        let date: Date
        let project: Project
        var id: URL { url }
    }

    enum Loaded {
        case empty
        case project(Project)
        /// The main file is damaged or gone. Nothing is replaced until the user chooses.
        case damaged(reason: String, candidates: [Candidate])
    }

    enum DiskError: LocalizedError {
        case changedOutside

        var errorDescription: String? { "專案檔已被其他程式或另一台 Mac 更改，Tempo 沒有覆寫它。" }
    }

    private static let snapshotLimit = 5
    private static let snapshotInterval: TimeInterval = 600
    private static let logger = Logger(subsystem: "local.tempo.Tempo", category: "Project")

    private let file: URL
    private let previous: URL
    private let snapshots: URL
    private let manager = FileManager.default
    /// The bytes Tempo last read or wrote. Anything else on disk came from outside.
    private var known: Data?
    private var lastSnapshot = Date.distantPast

    init(folder: URL, support: URL = .applicationSupportDirectory.appending(path: "Tempo/Snapshots")) {
        file = folder.appending(path: Self.fileName)
        previous = folder.appending(path: Self.previousName)
        let key = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).prefix(12)
        snapshots = support.appending(path: key.map { String(format: "%02x", $0) }.joined())
    }

    func load() throws -> Loaded {
        known = nil
        guard manager.fileExists(atPath: file.path) else {
            guard manager.fileExists(atPath: previous.path) else { return .empty }
            return .damaged(reason: "找不到專案檔，但有上一份版本。", candidates: candidates())
        }
        let data = try Data(contentsOf: file)
        do {
            let project = try Project(data: data)
            known = data
            return .project(project)
        } catch let error as Project.FormatError {
            guard case .broken = error else { throw error }
            return .damaged(reason: error.localizedDescription, candidates: candidates())
        } catch {
            return .damaged(reason: "專案檔已損毀，無法讀取。", candidates: candidates())
        }
    }

    /// Sets a damaged file aside, so choosing a version never destroys the evidence.
    func recover(with project: Project) throws {
        if manager.fileExists(atPath: file.path) {
            let stamp = Date.now.formatted(.iso8601.timeSeparator(.omitted))
            try manager.moveItem(at: file, to: file.deletingLastPathComponent()
                .appending(path: "tempo-project.damaged-\(stamp).json"))
        }
        known = nil
        try save(project)
    }

    func save(_ project: Project) throws {
        let data = try project.encoded()
        let current = manager.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
        if data == current {
            known = data
            return
        }
        // A deleted file is safe to recreate. Different content is not ours to replace.
        if let current, current != known { throw DiskError.changedOutside }

        // Same volume as the media, so the final swap is atomic.
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: file, create: true)
        defer { try? manager.removeItem(at: directory) }
        let draft = directory.appending(path: Self.fileName)
        try data.write(to: draft)
        let handle = try FileHandle(forUpdating: draft)
        defer { try? handle.close() }
        try handle.synchronize()
        guard try Data(contentsOf: draft) == data else { throw CocoaError(.fileWriteUnknown) }

        if current == nil {
            try manager.moveItem(at: draft, to: file)
        } else {
            _ = try manager.replaceItemAt(file, withItemAt: draft, backupItemName: Self.previousName,
                                          options: .withoutDeletingBackupItem)
        }
        known = data
        snapshot(data)
    }

    /// A failed snapshot must not turn a good save into a failure.
    private func snapshot(_ data: Data) {
        guard Date.now.timeIntervalSince(lastSnapshot) >= Self.snapshotInterval else { return }
        do {
            try manager.createDirectory(at: snapshots, withIntermediateDirectories: true)
            try data.write(to: snapshots.appending(path: UUID().uuidString + ".json"), options: .atomic)
            lastSnapshot = .now
            for old in snapshotFiles().dropFirst(Self.snapshotLimit) { try manager.removeItem(at: old.url) }
        } catch {
            Self.logger.error("Snapshot failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func snapshotFiles() -> [(url: URL, date: Date)] {
        let urls = (try? manager.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }.map { ($0, modified($0)) }.sorted { $0.1 > $1.1 }
    }

    private func modified(_ url: URL) -> Date {
        // URL caches resource values, so ask the file system.
        (try? manager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
    }

    private func candidates() -> [Candidate] {
        let versions = [(previous, modified(previous))] + snapshotFiles().map { ($0.url, $0.date) }
        var found: [Candidate] = []
        for (url, date) in versions.sorted(by: { $0.1 > $1.1 }) {
            guard let data = try? Data(contentsOf: url), let project = try? Project(data: data),
                  // The previous version and a snapshot are often the same save.
                  !found.contains(where: { $0.project == project }) else { continue }
            found.append(Candidate(url: url, date: date, project: project))
        }
        return found
    }
}
