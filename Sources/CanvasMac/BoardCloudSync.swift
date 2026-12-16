import Foundation
import Base
import Runtime
import RuntimeCore
import Stage
import Work
import JournalKit
import CanvasAssembly

// Boards on Bicycle Cloud's `/v1/boards` in the web's snapshot shape. Behind hidden `syncBoardsToCloud` (default off); off, none of this is built.
// Board activity pushes snapshots debounced 500 ms, as the web does; opening the board list pulls missing boards.

extension AppModel {
    /// The person's real boards, as the cloud sync and the shared engine both read and write them.
    func makeMacBoardSyncHost() -> MacBoardSyncHost? {
        guard let journal else { return nil }
        let registry = canvasRegistry
        return MacBoardSyncHost(.init(
            boards: { [weak manager] in manager?.boards ?? [] },
            events: { id in (try? journal.events(boardID: id)) ?? [] },
            openObjects: { id in registry.coordinator(for: id).map { Array($0.document.objects.values) } },
            append: { event in try journal.append(event).id },
            adopt: { [weak manager] board in manager?.adoptBoard(board) ?? false },
            fallbackName: { [weak manager] in BoardFunName.make(avoiding: manager?.boards.map(\.name) ?? []) }))
    }

    func makeMacBoardStorage() -> MacBoardStorage? {
        guard let host = makeMacBoardSyncHost() else { return nil }
        return MacBoardStorage(
            host: host,
            rename: { [weak manager] id, name, auto in
                guard let board = manager?.boards.first(where: { $0.id == id }) else { return }
                manager?.rename(board: board, to: name, auto: auto)
            },
            remove: { [weak manager] id in
                guard let board = manager?.boards.first(where: { $0.id == id }) else { return }
                manager?.deleteBoard(board)
            })
    }

    func installBoardCloudSync() {
        guard let host = makeMacBoardSyncHost() else {
            Trace.line("board-sync: no journal; cloud board sync off")
            return
        }
        let books = FileBlobStore(root: SupportDirectories.supportDirectory.appendingPathComponent("board-sync",
                                                                                                    isDirectory: true))
        let folder = SupportDirectories.supportDirectory.appendingPathComponent("board-sync", isDirectory: true)
        let device = BoardDevice(id: Self.boardSyncDeviceID(in: folder), name: "Mac")
        let sync = HostBoardSync(cloud: CloudBoardStore(http: URLSessionHTTPClient(), base: { BicycleGateway.baseURL },
                                                        device: device),
                                 books: books, host: host)
        sync.canSync = { BicycleAuthorization.token != nil }
        boardCloudSyncHost = host
        boardCloudSync = sync
        manager.onBoardActivity = { [weak sync] id in sync?.changed(id) }
        Trace.line("board-sync: on (syncBoardsToCloud)")
    }

    /// Made once and kept in `board-sync/device-id`.
    static func boardSyncDeviceID(in folder: URL) -> String {
        let file = folder.appendingPathComponent("device-id")
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty, id.count <= 128, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
                return id
            }
        }
        let id = "mac-" + UUID().uuidString.lowercased()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data(id.utf8).write(to: file, options: .atomic)
        return id
    }

    func boardListOpened() async {
        guard let boardCloudSync else { return }
        await boardCloudSync.pullMissing()
    }
}
