import Base
import Decide
import Foundation

/// `CanvasMac replay-decide <decide-….jsonl> [--index n] [--grep text] [--all] [--json]`
/// Re-plans recorded turns with this build's `Decide.plan` and prints the plans that differ; exit 1 when any does.
enum ReplayDecideCheck {
    struct Line: Decodable { let type: String }

    static func run(arguments: [String]) -> Int32 {
        DecideRecording.suspend()
        guard let path = arguments.first(where: { !$0.hasPrefix("--") && !isValue($0, in: arguments) }) else {
            print("usage: CanvasMac replay-decide <decide-….jsonl> [--index n] [--grep text] [--all] [--json]")
            return 2
        }
        let index = value("--index", in: arguments).flatMap(Int.init)
        let grep = value("--grep", in: arguments)?.lowercased()
        let all = arguments.contains("--all")
        let json = arguments.contains("--json")

        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            print("replay-decide: cannot read \(path)")
            return 2
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var boards: [String: Decide.BoardState] = [:]
        var records: [DecideRecording.Record] = []
        var unreadable = 0
        for raw in text.split(separator: "\n") {
            let data = Data(raw.utf8)
            guard let kind = try? decoder.decode(Line.self, from: data) else { unreadable += 1; continue }
            do {
                if kind.type == "board" {
                    let line = try decoder.decode(DecideRecording.BoardLine.self, from: data)
                    boards[line.hash] = line.board
                } else if kind.type == "plan" {
                    records.append(try decoder.decode(DecideRecording.Record.self, from: data))
                }
            } catch {
                unreadable += 1
                FileHandle.standardError.write(Data("replay-decide: line not read: \(error)\n".utf8))
            }
        }

        let shippedChannels = Decide.ChannelRegistry.shipped
        var replayed: [Int: Decide.TurnPlan] = [:]
        var differ = 0, same = 0, skipped = 0, shown = 0
        for record in records {
            guard let board = boards[record.board] else { skipped += 1; continue }
            let previous = record.previous.flatMap { replayed[$0] }
            let input = Decide.DecideInput.turn(record.turn, record.answers, moment: record.moment, previous: previous)
            let plan = Decide.plan(input, board, record.thresholds, channels: shippedChannels)
            replayed[record.index] = plan
            let matches = plan.traceLine == record.plan
            matches ? (same += 1) : (differ += 1)

            let picked = (index.map { $0 == record.index } ?? true)
                && (grep.map { record.turn.text.lowercased().contains($0) } ?? true)
            guard picked, all || !matches || index != nil || grep != nil else { continue }
            shown += 1
            if json {
                let object: [String: Any] = [
                    "index": record.index, "moment": record.moment.rawValue, "words": record.turn.text,
                    "same": matches, "recorded": record.plan, "replayed": plan.traceLine,
                    "recorded_look": record.look ?? NSNull(), "replayed_look": plan.lookDecision ?? NSNull(),
                    "previous": record.previous ?? NSNull(),
                    "previous_missing": record.previous != nil && previous == nil,
                ]
                if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                    print(String(decoding: data, as: UTF8.self))
                }
                continue
            }
            print("#\(record.index) \(record.moment.rawValue) \(matches ? "same" : "DIFFERS")  “\(record.turn.text)”")
            if record.previous != nil && previous == nil {
                print("  (its earlier plan #\(record.previous!) is not in this file; replayed without it)")
            }
            if Set(record.channels) != Set(shippedChannels.channels.map(\.id)) {
                print("  (recorded channels \(record.channels) differ from this build's)")
            }
            print("  recorded: \(record.plan)")
            if !matches { print("  replayed: \(plan.traceLine)") }
            if let look = record.look { print("  recorded look: \(look)") }
            if plan.lookDecision != record.look, let look = plan.lookDecision { print("  replayed look: \(look)") }
        }
        if !json {
            print("replay-decide: \(records.count) plans, \(same) same, \(differ) differ"
                  + (skipped > 0 ? ", \(skipped) without their board" : "")
                  + (unreadable > 0 ? ", \(unreadable) lines not read" : "")
                  + (shown == 0 && differ == 0 ? "" : ""))
        }
        return differ == 0 && skipped == 0 ? 0 : 1
    }

    private static func value(_ flag: String, in arguments: [String]) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }

    private static func isValue(_ argument: String, in arguments: [String]) -> Bool {
        guard let i = arguments.firstIndex(of: argument), i > 0 else { return false }
        return ["--index", "--grep"].contains(arguments[i - 1])
    }
}
