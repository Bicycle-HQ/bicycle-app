import Base
import Foundation
import Perceive
import Stage

extension AppModel {

    func openPaste(_ item: PastedItem, boardID: UUID) {
        guard let coordinator = canvasRegistry.coordinator(for: boardID) else {
            showRefusal("Open this board first.")
            return
        }
        if coordinator.revealIsland(item.islandID) {
            Trace.line("paste chip: focused kind=\(item.kind.rawValue) island=\(item.islandID)")
            return
        }
        do {
            switch item.kind {
            case .image:
                guard let image = AppKitSurfaces.readImageFile(at: URL(fileURLWithPath: item.text)) else {
                    showRefusal("Couldn’t read that image any more.")
                    return
                }
                try coordinator.addImage(data: image.data, filename: item.chipLabel, size: image.size,
                                         id: item.islandID)
            case .text:
                try coordinator.addPastedText(item.text, title: item.chipLabel, id: item.islandID)
            case .link:
                let trust = try PreviewTrust.forUserEnteredURL(item.text)
                let url = try trust.validatedURL(item.text)
                try pastedLinkRouter.open(url, trust: trust, islandID: item.islandID, on: coordinator)
            }
            Trace.line("paste chip: opened kind=\(item.kind.rawValue) island=\(item.islandID)")
        } catch {
            Trace.line("paste chip: open failed kind=\(item.kind.rawValue) error=\(error)")
            showRefusal("Couldn’t open that paste on the board.")
        }
    }

    /// The island belongs to the chip, so it goes too.
    func removePaste(_ item: PastedItem, boardID: UUID) {
        canvasRegistry.removePastedItem(id: item.id, for: boardID)
        if let coordinator = canvasRegistry.coordinator(for: boardID),
           coordinator.document[item.islandID] != nil {
            coordinator.removeIsland(islandID: item.islandID)
        }
        // The paste that brought the board's document removes it too, as Clear does.
        if let document = DocumentSourceStore.shared.document(board: boardID), item.carries(document: document.ref) {
            DocumentSourceStore.shared.remove(board: boardID)
            SourceRecordStore.shared.remove(board: boardID)
            Trace.line("document: removed with its paste ref=\(document.ref)")
        }
        Trace.line("paste chip: removed kind=\(item.kind.rawValue) island=\(item.islandID)")
    }
}
