import Foundation
import Base
import Stage

public struct CapabilitySet: Sendable {
    /// Also the voice reply when `voice` is `nil`.
    public var models: any ModelCalling
    public var http: any HTTPClient
    /// `nil`: the reply goes through `models`, one whole reply per turn.
    public var voice: (any VoiceStreaming)?
    public var sockets: (any WebSocketConnecting)?
    /// `nil`: every final call is answered by the voice-model fallback.
    public var jev: (any JevAsking)?
    public var blobs: any BlobStore
    /// `nil`: boards are kept in `blobs`.
    public var boards: (any BoardStorage)?
    public var sessions: any SessionHosting
    public var embeddings: (any Embedding)?
    public var retrieval: (any RetrievalIndex)?
    public var sources: [any Source]
    public var agents: (any AgentRunner)?
    /// Set where boards own their runs; then `agents` is not used.
    public var runHost: (any BoardRunHost)?
    public var events: any ProductEventSink
    public var hostFlags: CapabilityFlags

    public init(models: any ModelCalling, http: any HTTPClient, voice: (any VoiceStreaming)? = nil,
                sockets: (any WebSocketConnecting)? = nil, jev: (any JevAsking)? = nil, blobs: any BlobStore,
                boards: (any BoardStorage)? = nil,
                sessions: any SessionHosting,
                embeddings: (any Embedding)? = nil, retrieval: (any RetrievalIndex)? = nil,
                sources: [any Source] = [], agents: (any AgentRunner)? = nil, runHost: (any BoardRunHost)? = nil,
                events: any ProductEventSink = NoProductEvents(), hostFlags: CapabilityFlags = .webV1) {
        self.models = models
        self.http = http
        self.voice = voice
        self.sockets = sockets
        self.jev = jev
        self.blobs = blobs
        self.boards = boards
        self.sessions = sessions
        self.embeddings = embeddings
        self.retrieval = retrieval
        self.sources = sources
        self.agents = agents
        self.runHost = runHost
        self.events = events
        self.hostFlags = hostFlags
    }

    /// Embeddings, sources and agents derive from the wired ports, so nothing absent is offered.
    public var flags: CapabilityFlags {
        var flags = hostFlags
        flags.hasEmbeddings = embeddings != nil
        flags.hasSources = !sources.isEmpty
        flags.hasAgents = agents != nil || runHost != nil
        return flags
    }
}

public struct NoProductEvents: ProductEventSink {
    public init() {}
    public func capture(_ event: String, properties: [String: ProductEventValue]) {}
}
