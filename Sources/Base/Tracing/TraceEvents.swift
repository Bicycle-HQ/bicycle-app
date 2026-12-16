/// Debugging events for a web session, sent via `ProductEvents`.
/// `decision` events are metadata only; words go in `text`, kept apart and switchable off.
public enum TraceEvents {
    /// Includes branches not taken. `reason` is a fixed label or a count, never turn text.
    public static func decision(_ event: String, _ properties: [String: ProductEventValue] = [:]) {
        ProductEvents.capture(event, properties)
    }

    /// Cut beyond a few thousand characters.
    public static func text(role: String, _ text: String) {
        guard !text.isEmpty else { return }
        ProductEvents.capture("turn_text", ["role": .string(role), "text": .string(String(text.prefix(8_000)))])
    }

    /// Both walk players mark part `walk`, so one hook sees every start, end and skipped branch.
    static func walk(_ state: TurnLedger.State, reason: String?, fields: [String: String]) {
        let label = reason.map { String($0.prefix(80)) }
        switch state {
        case .started:
            var properties: [String: ProductEventValue] = ["by": .string(fields["by"] ?? "island")]
            if let steps = fields["steps"].flatMap(Int.init) { properties["steps"] = .int(steps) }
            if let loops = fields["loops"].flatMap(Int.init) { properties["loops"] = .int(loops) }
            decision("walk_started", properties)
        case .done:
            decision("walk_ended", ["outcome": .string("finished")])
        case .failed, .cancelled, .timedOut:
            let neverStarted = (label ?? "").hasPrefix("not_started") || label == "cut_before_it_started"
                || label == "no_walk_for_root"
            decision(neverStarted ? "walk_skipped" : "walk_ended",
                     ["outcome": .string(state.rawValue), "reason": .string(label ?? "none")])
        case .queued, .firstOutput:
            break
        }
    }

    /// First line, bounded. Never a prompt or a reply.
    public static func reason(_ error: Error) -> String {
        String(String(describing: type(of: error)).prefix(80))
    }
}
