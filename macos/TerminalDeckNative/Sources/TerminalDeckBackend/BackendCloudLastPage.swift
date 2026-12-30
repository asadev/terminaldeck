import Darwin
import Foundation
import TerminalDeckNativeCore

/// The Cloud page as it was last shown on this Mac (24 Dec: the page said "Checking…" for a minute after every app
/// start, while its first read waited behind the sync). Kept beside this identity's sync store, read once when the page
/// opens with nothing to show, and replaced by the real read behind it. It holds what a row draws and where its text is
/// on this Mac: never a saved password's value, a Bin, a question, or anything a delete could act on.
public struct BackendCloudLastPage: Codable, Sendable, Equatable {
    static let currentFormat = 1
    struct SavedDevice: Codable, Sendable, Equatable {
        let id: String, name: String, isThisMac: Bool
        let lastSent: Int64?, lastReceived: Int64?, lastSeen: Int64?
        let state: String
    }
    struct SavedItem: Codable, Sendable, Equatable {
        let id: String, kind: String, name: String
        let place: String?
        let changedBy: String, changedAt: Int64
        let presence: [String], onDevices: [String]
        let bytes: Int64?, entries: Int?
        let note: String?
        let isText: Bool, canOpen: Bool
        let localMark: String?, elsewhere: String?, fileName: String?, about: String?
        let folder: [String]
        let value: String?
        // Where its text is read from on this Mac.
        let domain: String?, projectId: String?, relative: String?, home: String?, sourceId: String?, recordId: String?
    }
    let format: Int
    let devices: [SavedDevice]
    let counts: [String: Int]
    let kindLines: [String: String]
    let items: [SavedItem]

    /// What is in the Bin is left out: the Bin is never shown from memory.
    public init(_ page: BackendCloudContents, handles: [String: BackendCloudContentsHandle]) {
        format = Self.currentFormat
        devices = page.devices.map {
            SavedDevice(id: $0.id, name: $0.name, isThisMac: $0.isThisMac, lastSent: $0.lastSent, lastReceived: $0.lastReceived,
                        lastSeen: $0.lastSeen, state: $0.state)
        }
        counts = Dictionary(uniqueKeysWithValues: page.counts.map { ($0.key.rawValue, $0.value) })
        kindLines = Dictionary(uniqueKeysWithValues: page.kindLines.map { ($0.key.rawValue, $0.value) })
        items = page.items.filter { !BackendCloudNoteIdentity.isBin($0.state) }.map { item in
            let handle = handles[item.id]
            return SavedItem(id: item.id, kind: item.kind.rawValue, name: item.name, place: item.place, changedBy: item.changedBy,
                             changedAt: item.changedAt, presence: item.presence, onDevices: item.onDevices, bytes: item.bytes,
                             entries: item.entries, note: item.note, isText: item.isText, canOpen: item.canOpen,
                             localMark: item.localMark?.rawValue, elsewhere: item.elsewhere, fileName: item.fileName, about: item.about,
                             folder: item.folder, value: item.value, domain: handle?.domain, projectId: handle?.projectId,
                             relative: handle?.relative, home: handle?.home?.rawValue, sourceId: handle?.sourceId, recordId: handle?.recordId)
        }
    }

    /// The page again. No row can be deleted, put back or changed from it: those wait for the real read.
    public func page() -> (contents: BackendCloudContents, handles: [String: BackendCloudContentsHandle]) {
        typealias Kind = BackendCloudContents.Kind
        var made: [BackendCloudContents.Item] = []
        var places: [String: BackendCloudContentsHandle] = [:]
        made.reserveCapacity(items.count)
        for saved in items {
            guard let kind = Kind(rawValue: saved.kind) else { continue }
            var item = BackendCloudContents.Item(id: saved.id, kind: kind, name: saved.name, place: saved.place, changedBy: saved.changedBy,
                                                 changedAt: saved.changedAt, presence: saved.presence, onDevices: saved.onDevices, history: [],
                                                 bytes: saved.bytes, entries: saved.entries, note: saved.note, isText: saved.isText)
            item.canOpen = saved.canOpen
            item.localMark = saved.localMark.flatMap(CloudLocalMark.init(rawValue:))
            item.elsewhere = saved.elsewhere
            item.fileName = saved.fileName
            item.about = saved.about
            item.folder = saved.folder
            item.value = saved.value
            made.append(item)
            if let domain = saved.domain {
                places[saved.id] = BackendCloudContentsHandle(domain: domain, projectId: saved.projectId, relative: saved.relative,
                                                              home: saved.home.flatMap(CloudBootFilesPlaceKind.init(rawValue:)),
                                                              sourceId: saved.sourceId, recordId: saved.recordId)
            }
        }
        var contents = BackendCloudContents(
            devices: devices.map {
                .init(id: $0.id, name: $0.name, isThisMac: $0.isThisMac, lastSent: $0.lastSent, lastReceived: $0.lastReceived,
                      lastSeen: $0.lastSeen, state: $0.state, moving: false, needsLook: false)
            },
            counts: Dictionary(counts.compactMap { key, value in Kind(rawValue: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first }),
            items: made, activity: [])
        contents.kindLines = Dictionary(kindLines.compactMap { key, value in Kind(rawValue: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
        contents.memoryChanges = false
        return (contents, places)
    }

    /// nil: nothing kept yet, or a file this version cannot read (the page then waits for its first read, as before).
    public static func load(_ file: URL) -> BackendCloudLastPage? {
        guard let data = try? Data(contentsOf: file), let page = try? PropertyListDecoder().decode(Self.self, from: data),
              page.format == currentFormat else { return nil }
        return page
    }
    /// Written whole, readable by this Mac user only from its first byte, then put in place in one step.
    public func save(_ file: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(self)
        let next = file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + "." + UUID().uuidString)
        guard FileManager.default.createFile(atPath: next.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(next.path, file.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: next)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
