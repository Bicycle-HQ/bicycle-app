import Foundation

/// One `IslandHostModel` per web island, kept so the model that queued a push hears its page's
/// `ready`. Each send carries the island id.
@MainActor
public final class IslandHostRegistry {

    public typealias SendToPage = @MainActor (String, IslandOutbound) -> Void

    private let sendToPage: SendToPage
    private var models: [String: IslandHostModel] = [:]

    public init(sendToPage: @escaping SendToPage) {
        self.sendToPage = sendToPage
    }

    /// Closures are wired once at creation, so a later caller cannot re-point a live island's change sink.
    public func host(
        for islandID: String,
        changeSink: @escaping (IslandChangeBatch) -> Void,
        onInbound: ((IslandInbound) -> Void)?,
        onReady: (() -> Void)?
    ) -> IslandHostModel {
        if let existing = models[islandID] { return existing }
        let model = IslandHostModel(
            sendToPage: { [sendToPage] message in sendToPage(islandID, message) },
            changeSink: changeSink
        )
        model.onInbound = onInbound
        model.onReady = onReady
        models[islandID] = model
        return model
    }

    /// Reads without creating a host.
    public func existingHost(for islandID: String) -> IslandHostModel? {
        models[islandID]
    }

    /// The next `host(for:)` mints a fresh one.
    public func remove(islandID: String) {
        models.removeValue(forKey: islandID)
    }

    public var islandIDs: [String] { Array(models.keys) }
}
