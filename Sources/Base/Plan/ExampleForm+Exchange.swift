import Foundation

// The form decides the surface: a form whose parties send things goes on the pack's island exchange walk.

extension ExampleForm {
    /// Shared by surface selection and exchange compilation. With two parties, a newly sent thing need not start in a holder.
    func exchangeSends(ofStep index: Int, before: Snapshot) -> [(thing: String, from: String, to: String)] {
        let parties = holders.filter(\.party)
        let partyIDs = Set(parties.map(\.id))
        guard partyIDs.count >= 2 else { return [] }
        var sends: [(thing: String, from: String, to: String)] = []
        for op in expandedOps(ofStep: index, before: before) {
            guard case let .put(thing, into, _) = op, partyIDs.contains(into),
                  !sends.contains(where: { $0.thing == thing }) else { continue }
            let was = before.holder(of: thing)
            if let was, partyIDs.contains(was), was != into {
                sends.append((thing, was, into))
            } else if was == nil, parties.count == 2, let other = parties.first(where: { $0.id != into }) {
                sends.append((thing, other.id, into))
            }
        }
        return sends
    }

    /// Call on the `played()` form. One record step per message between parties, proving the step's Statement.
    public func exchangeRecord() -> (record: ExampleRecord?, reason: String) {
        let parties = holders.filter(\.party)
        guard parties.count >= 2 else { return (nil, "fewer than two parties") }
        let states = snapshots
        var notes: [String] = []
        var messages: [ExampleRecord.Message] = []
        var recordSteps: [ExampleRecord.Step] = []
        var carried: [String: String] = [:]
        func stateName(_ party: String, in snapshot: Snapshot) -> String? {
            let values = (snapshot.values[party] ?? [:]).filter { $0.key != Self.mark }
            guard !values.isEmpty else { return nil }
            if values.count == 1, let only = values.first { return only.value }
            return readout(party, in: snapshot)
        }
        for index in steps.indices {
            let before = states[index], after = states[index + 1]
            var labels: [String: String] = [:]
            for party in parties where before.values[party.id] != after.values[party.id] {
                if let name = stateName(party.id, in: after) { labels[party.id] = name }
            }
            let sends = exchangeSends(ofStep: index, before: before)
            for send in sends where before.holder(of: send.thing) == nil {
                notes.append("\(label(send.thing)) enters \(label(send.to)) from no holder; sent by \(label(send.from))")
            }
            guard !sends.isEmpty else {
                carried.merge(labels) { _, new in new }
                continue
            }
            for (offset, send) in sends.enumerated() {
                let id = "m\(messages.count + 1)"
                let fields = (after.values[send.thing] ?? [:]).filter { $0.key != Self.mark }
                    .sorted { $0.key < $1.key }.map { (name: $0.key, value: $0.value) }
                messages.append(ExampleRecord.Message(id: id, from: send.from, to: send.to, label: label(send.thing),
                                                      fields: fields))
                let say = steps[index].say.trimmingCharacters(in: .whitespacesAndNewlines)
                recordSteps.append(ExampleRecord.Step(
                    title: offset == 0 ? steps[index].title : label(send.thing),
                    labels: offset == 0 ? carried.merging(labels) { _, new in new } : [:],
                    send: id, outcome: "delivered",
                    proves: offset == 0 && !say.isEmpty ? say : nil))
                if offset == 0 { carried = [:] }
            }
        }
        guard !recordSteps.isEmpty else { return (nil, "no step sends a thing from one party to another") }
        if !carried.isEmpty, var last = recordSteps.popLast() {
            last.labels.merge(carried) { _, new in new }
            recordSteps.append(last)
        }
        var record = ExampleRecord(items: parties.map { ExampleRecord.Item(id: $0.id, label: $0.label) },
                                   start: opening ?? "", steps: recordSteps,
                                   reason: claim?.reason.isEmpty == false ? claim?.reason : nil,
                                   takeaway: takeaway ?? (claim?.purpose.isEmpty == false ? claim?.purpose : nil))
        record.kind = .exchange
        record.parties = parties.map { ExampleRecord.Party(id: $0.id, label: $0.label) }
        record.messages = messages
        record.opening = opening
        record.primitives = self
        return (record, notes.joined(separator: "; "))
    }
}
