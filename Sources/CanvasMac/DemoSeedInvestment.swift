#if DEBUG
// Demo boards carry paths on the owner's Mac: debug builds only.
import Base
import KnowledgeBase
import Foundation

/// Portfolio numbers are computed from the demo MCP server's `Portfolio`; deal facts are "pending source"; scenario returns are labelled assumptions.
extension DemoSeed {

    // MARK: - The spec

    static var investment: DemoBoardSpec? {
        DemoBoardSpec(key: "investment", owned: [Investment.start, Investment.end],
                      build: Investment.build)
    }

    enum Investment {
        static let start = DemoBoardIdentity(
            boardID: UUID(uuidString: "D5EED001-0000-4000-8000-000000000001")!,
            sessionID: UUID(uuidString: "D5EED001-0000-4000-8000-0000000000A1")!,
            name: "Demo 1 · The 5% bet (start)")
        static let end = DemoBoardIdentity(
            boardID: UUID(uuidString: "D5EED001-0000-4000-8000-000000000002")!,
            sessionID: UUID(uuidString: "D5EED001-0000-4000-8000-0000000000A2")!,
            name: "Demo 1 · The 5% bet (end state)")
        static let boardDirectory = "/Users/marmikpandya/lnt"
        static let server = "/Users/marmikpandya/canvas-mac/demo-investments-mcp/demo_india_investments_mcp.py"

        static func build(now: Date) throws -> [SeedBoard] {
            let overviewText = try callServer(server, tool: "get_portfolio_overview", arguments: [:])
            let equitiesText = try callServer(server, tool: "get_holdings", arguments: ["asset_class": "indian_equities"])
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let content = Content(portfolio: try decoder.decode(Portfolio.self, from: Data(overviewText.utf8)))
            let t0 = now.addingTimeInterval(-20 * 60)

            let startBoard = SeedBoard(
                identity: start, cwd: boardDirectory, createdAt: now.addingTimeInterval(-60),
                orientation: content.orientation, memory: content.contextEntries(at: now))

            let runs = content.runs(t0: t0, overviewText: overviewText, equitiesText: equitiesText)
            let betIslandID = "answer-\(IDs.betJob.uuidString.lowercased())"

            var endBoard = SeedBoard(
                identity: end, cwd: boardDirectory, createdAt: t0.addingTimeInterval(-30),
                orientation: content.orientation,
                memory: content.contextEntries(at: t0) + content.endEntries(runs: runs, betIslandID: betIslandID))
            endBoard.events = turns(Content.beats, from: t0)
            for run in runs {
                let built = DemoSeed.build(run: run, boardID: end.boardID, sessionID: end.sessionID, cwd: boardDirectory)
                endBoard.events += built.events
                endBoard.activity += built.activity
            }
            let betAt = t0.addingTimeInterval(84 + 2.4)
            endBoard.events.append((betAt, .canvasObjectCreated(payload(content.betIsland(id: betIslandID, jobID: IDs.betJob, at: betAt)))))
            endBoard.events.append((t0.addingTimeInterval(110), .conversationEnded(by: .user)))
            endBoard.conversationSummary = content.conversationSummary
            return [startBoard, endBoard]
        }

        enum ServerError: Error, CustomStringConvertible {
            case missing(String)
            case badResponse(String)
            var description: String {
                switch self {
                case let .missing(path): "no MCP server script at \(path)"
                case let .badResponse(text): "unexpected response: \(text.prefix(200))"
                }
            }
        }

        /// One `tools/call` over stdio, returning the tool's text content.
        static func callServer(_ script: String, tool: String, arguments: [String: String]) throws -> String {
            guard FileManager.default.fileExists(atPath: script) else { throw ServerError.missing(script) }
            let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                          "params": ["name": tool, "arguments": arguments]]
            let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self) + "\n"
            let output = try runProcess("/usr/bin/python3", [script], input: line)
            guard let first = output.split(separator: "\n").first,
                  let object = try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any],
                  let result = object["result"] as? [String: Any],
                  let content = result["content"] as? [[String: Any]],
                  let text = content.first?["text"] as? String
            else { throw ServerError.badResponse(output) }
            return text
        }
    }

    enum IDs {
        static let portfolioRun = UUID(uuidString: "D5EED001-0000-4000-8000-00000000B001")!
        static let dealRun = UUID(uuidString: "D5EED001-0000-4000-8000-00000000B002")!
        static let supplyRun = UUID(uuidString: "D5EED001-0000-4000-8000-00000000B003")!
        static let betJob = UUID(uuidString: "D5EED001-0000-4000-8000-00000000C001")!
    }

    struct Content {
        let p: Portfolio

        init(portfolio: Portfolio) { p = portfolio }

        // MARK: - Figures

        func lakh(_ value: Int) -> String { String(format: "₹%.1f L", Double(value) / 100_000) }
        func crore(_ value: Int) -> String { String(format: "₹%.2f cr", Double(value) / 10_000_000) }
        func pct(_ value: Int) -> String { String(format: "%.1f%%", Double(value) / Double(p.totalInr) * 100) }
        func pct(_ weight: Double) -> String { String(format: "%.1f%%", weight) }

        func allocation(_ fragment: String) -> Portfolio.Allocation? {
            p.allocation.first { $0.assetClass.localizedCaseInsensitiveContains(fragment) }
        }

        var total: String { crore(p.totalInr) }
        var banks: [Portfolio.Equity] { p.holdings.indianEquities.filter { $0.sector == "Private bank" } }
        var bankValue: Int { banks.reduce(0) { $0 + $1.valueInr } }
        var lt: Portfolio.Equity? { p.holdings.indianEquities.first { $0.ticker == "LT" } }
        var ltValue: Int { lt?.valueInr ?? 0 }
        var btc: Portfolio.Crypto? { p.holdings.cryptoassets.first { $0.symbol == "BTC" } }
        var cryptoValue: Int { p.holdings.cryptoassets.reduce(0) { $0 + $1.valueInr } }
        var cash: Portfolio.Allocation? { allocation("Cash") }
        var funds: Portfolio.Allocation? { allocation("mutual funds") }
        var stocks: Portfolio.Allocation? { allocation("listed equities") }
        var fixedIncome: Portfolio.Allocation? { allocation("fixed income") }
        var fundsAndStocksWeight: Double { (funds?.weightPct ?? 0) + (stocks?.weightPct ?? 0) }
        var sleeve: Int { p.totalInr * 5 / 100 }
        var sleeveLakh: Double { Double(sleeve) / 100_000 }
        var totalLakh: Double { Double(p.totalInr) / 100_000 }
        var ltLakh: Double { Double(ltValue) / 100_000 }

        // MARK: - The 5% bet's assumptions

        /// Amounts in ₹ L. The returns are demo assumptions, not forecasts.
        static let sleeves: [(id: String, name: String, start: Double, miss: Double, base: Double, win: Double)] = [
            ("lt", "Add to L&T", 3.0, -0.25, 0.08, 0.45),
            ("power", "Power and cooling names", 3.5, -0.10, 0.06, 0.30),
            ("dc", "Data-centre build peers", 2.5, -0.18, 0.06, 0.35),
            ("etf", "Broad AI index ETF", 2.8, 0.05, 0.08, 0.15),
        ]

        static func outcome(_ scenario: KeyPath<(miss: Double, base: Double, win: Double), Double>) -> Double {
            sleeves.reduce(0) { total, s in
                total + s.start * (miss: s.miss, base: s.base, win: s.win)[keyPath: scenario]
            }
        }

        func signedLakh(_ value: Double) -> String {
            (value >= 0 ? "+" : "−") + String(format: "₹%.1f L", abs(value))
        }

        // MARK: - Orientation (the working memory's disk)

        /// Must stay under `WorkingMemory.maxVoiceDiskCharacters`.
        var orientation: String {
            """
            # What this board is
            A demo board about a fictional investor's portfolio: \(p.profile.label.lowercased()), \(p.profile.experienceYears) years of experience, "\(p.profile.householdContext.lowercased())". The portfolio is \(total) (₹\(String(format: "%.2f", Double(p.totalInr) / 10_000_000)) crore) as of \(p.asOf), from the demo investment-portfolio MCP server. All portfolio figures are illustrative, not live market prices, and nothing on this board is investment advice.

            # The thesis and the question
            The thesis: Larsen & Toubro (L&T) has a deal with Together AI for data-centre compute, and L&T sits in the data-centre build (EPC) layer of the AI supply chain. The question: where should 5% of the portfolio (\(lakh(sleeve))) go if that deal turns out to be a winner?

            # What is real, what is illustrative, what is pending
            - Portfolio figures and holdings: from the demo server. Illustrative.
            - The L&T × Together deal: no verified source. Contract value, capacity, timeline and L&T's scope are all "pending source". Never state deal terms; say they are pending a source.
            - Supply-chain valuation reads (stretched, fair, overlooked): placeholders, not sourced multiples.
            - The 5% bet's scenario returns: assumptions for the demo, not forecasts.

            # Introducing the board to someone new
            Say in two or three sentences what the board is: a fictional investor's \(total) demo portfolio, the L&T × Together data-centre thesis, and the 5% question. Then offer what they can ask, for example: "walk me through my portfolio", "what does the deal mean for L&T", "what if the deal misses", or "move more into the index ETF". Answer from the entries below; they hold every figure on the board.
            """
        }

        // MARK: - Working memory entries shared by both boards

        func contextEntries(at date: Date) -> [WorkingMemory.CacheEntry] {
            [
                .init(id: "demo-01-portfolio", text: portfolioEntry,
                      source: "investment-portfolio server · get_portfolio_overview (demo data, \(p.asOf))", writtenAt: date),
                .init(id: "demo-02-owner-profile", text: ownerEntry,
                      source: "investment-portfolio server profile, with placeholders", writtenAt: date),
                .init(id: "demo-03-deal-brief", text: dealEntry,
                      source: "deal brief · pending source", writtenAt: date),
                .init(id: "demo-04-supply-chain", text: supplyEntry,
                      source: "AI supply-chain layer map · placeholder valuation reads", writtenAt: date),
                .init(id: "demo-05-five-percent-bet", text: betEntry,
                      source: "the 5% bet · assumptions for the demo, not forecasts", writtenAt: date),
            ]
        }

        var portfolioEntry: String {
            var lines = ["# PORTFOLIO (demo data from the investment-portfolio server, as of \(p.asOf); illustrative)"]
            lines.append("Total: \(total) (\(lakh(p.totalInr))). Owner: \(p.profile.label).")
            lines.append("## Allocation")
            for a in p.allocation {
                lines.append("- \(a.assetClass): \(lakh(a.valueInr)), \(pct(a.weightPct))")
            }
            lines.append("## Holdings")
            lines.append("Mutual funds: " + p.holdings.mutualFunds.map { "\($0.name) \(lakh($0.valueInr)) (\($0.role))" }.joined(separator: "; ") + ".")
            lines.append("Indian listed equities: " + p.holdings.indianEquities.map { "\($0.name) [\($0.ticker)] \(lakh($0.valueInr)), \(pct($0.valueInr)) (\($0.sector))" }.joined(separator: "; ") + ".")
            lines.append("EPF, PPF and fixed income: " + p.holdings.fixedIncome.map { "\($0.name) \(lakh($0.valueInr))" }.joined(separator: "; ") + ".")
            lines.append("Cryptoassets: " + p.holdings.cryptoassets.map { "\($0.symbol) \(lakh($0.valueInr))" }.joined(separator: "; ") + ".")
            lines.append("## Worth a look")
            lines.append("- Banks: " + banks.map(\.name).joined(separator: " and ") + " together are \(lakh(bankValue)), \(pct(bankValue)) of everything: the largest single-name exposure.")
            lines.append("- L&T: \(lakh(ltValue)), \(pct(ltValue)). The only capital-goods holding.")
            if let btc {
                lines.append("- Crypto: \(lakh(cryptoValue)), \(pct(cryptoValue)). BTC is \(lakh(btc.valueInr)), \(String(format: "%.0f%%", Double(btc.valueInr) / Double(max(cryptoValue, 1)) * 100)) of the crypto.")
            }
            if let cash { lines.append("- Cash and liquid funds: \(lakh(cash.valueInr)), \(pct(cash.weightPct)).") }
            lines.append("- Mutual funds plus listed equities: \(pct(fundsAndStocksWeight)).")
            lines.append("- 5% of the portfolio is \(lakh(sleeve)).")
            return lines.joined(separator: "\n")
        }

        var ownerEntry: String {
            """
            # OWNER PROFILE (placeholder)
            From the demo server: \(p.profile.label), \(p.profile.experienceYears) years of experience, currency \(p.profile.currency), "\(p.profile.householdContext)". Fictional.
            Not known, placeholders only: age, investment horizon, risk appetite, monthly spend, income, tax situation, goals. If an answer depends on one of these, say it is not on the board and ask.
            """
        }

        var dealEntry: String {
            """
            # L&T × TOGETHER AI DEAL BRIEF (status: PENDING SOURCE)
            No verified source is attached for this deal. Every deal fact is a placeholder:
            - What was agreed: pending source.
            - L&T's scope in the deal: pending source.
            - Contract value: pending source. Capacity (MW): pending source. Timeline: pending source.
            - Announcement link and L&T investor release: pending source.
            What is known from the board, not from the deal: L&T is \(lakh(ltValue)), \(pct(ltValue)) of the portfolio, the only capital-goods holding. On the supply-chain map L&T sits in data-centre build (EPC); Together sits in neoclouds.
            Risks to check once there is a source (questions, not findings): execution (build delays on a new customer type), counterparty (Together's own funding runway), size (how much of L&T's order book this is).
            Never state deal terms. If asked, say the terms are pending a source and offer to look once the announcement link is added.
            """
        }

        static let layers: [(id: String, name: String, read: String, note: String)] = [
            ("chips", "Chips and foundry", "Stretched", ""),
            ("memory", "Memory", "Fair", ""),
            ("network", "Networking and optics", "Fair", ""),
            ("power", "Power and cooling", "Overlooked", ""),
            ("build", "Data-centre build (EPC)", "Overlooked", "L&T sits here"),
            ("neocloud", "Neoclouds", "Stretched", "Together sits here"),
            ("models", "Models", "Stretched", ""),
            ("apps", "Apps", "Fair", ""),
        ]

        var supplyEntry: String {
            var lines = ["# AI SUPPLY CHAIN, EIGHT LAYERS FROM CHIPS TO APPS (valuation reads are PLACEHOLDERS, not sourced multiples)"]
            for (index, layer) in Self.layers.enumerated() {
                lines.append("\(index + 1). \(layer.name): read \(layer.read.lowercased()) (placeholder)" + (layer.note.isEmpty ? "" : ". \(layer.note)."))
            }
            lines.append("L&T sits in data-centre build (EPC): the layer that turns power and cooling into built data-centre halls that neoclouds such as Together rent out. Of the portfolio's holdings, only L&T is placed on this map.")
            return lines.joined(separator: "\n")
        }

        var betEntry: String {
            var lines = ["# THE 5% BET (scenario returns are ASSUMPTIONS FOR THE DEMO, NOT FORECASTS)"]
            lines.append("Question: if the L&T × Together deal is a winner, where should 5% of the portfolio (\(lakh(sleeve)) of \(total)) go?")
            lines.append("Four sleeves, starting amounts, and assumed returns (deal misses / base / deal wins):")
            for s in Self.sleeves {
                lines.append("- \(s.name): ₹\(String(format: "%.1f", s.start)) L; \(Int(s.miss * 100))% / +\(Int(s.base * 100))% / +\(Int(s.win * 100))%")
            }
            let win = Self.outcome(\.win), base = Self.outcome(\.base), miss = Self.outcome(\.miss)
            lines.append("At the starting amounts the sleeve returns \(signedLakh(win)) if the deal wins, \(signedLakh(base)) in the base case and \(signedLakh(miss)) if it misses.")
            lines.append(String(format: "L&T weight goes from %.1f%% to %.1f%% of the portfolio; build-out exposure (L&T, power and cooling, data-centre build) is %.1f%%.",
                                ltLakh / totalLakh * 100, (ltLakh + 3.0) / totalLakh * 100, (ltLakh + 3.0 + 3.5 + 2.5) / totalLakh * 100))
            lines.append("In the miss case most of the loss comes from the L&T top-up. Moving ₹1 L from L&T to the index ETF improves the miss case by ₹0.3 L, costs ₹0.3 L in the win case, and leaves the base case unchanged.")
            lines.append("How to reason about changes: each ₹1 L in a sleeve adds its return rate in rupees lakh to that scenario's result. The sleeves must add up to \(lakh(sleeve)).")
            return lines.joined(separator: "\n")
        }

        // MARK: - The conversation (end-state board)

        /// `firstAudio` is when the reply started after the person stopped speaking.
        static let beats: [Beat] = [
            Beat(at: 0, you: "Can you help me analyse my portfolio?",
                 canvas: "Sure. I'm having an agent go through it now.", firstAudio: 0.42),
            Beat(at: 12, you: "Can you dispatch a background Claude agent to analyse L&T's deal with Together for data-centre compute?",
                 canvas: "Sending that to Claude using Sonnet.", firstAudio: 0.45),
            Beat(at: 34, you: "Analyse the entire AI supply chain and what's undervalued there.",
                 canvas: "Starting a third agent on the supply chain. Your portfolio is back.", firstAudio: 0.46),
            Beat(at: 80, you: "",
                 canvas: "All three are back. The deal brief is from Claude.", firstAudio: 0.9),
            Beat(at: 84, you: "Where should I allocate 5% of my portfolio if the L&T and Together deal is a winner?",
                 canvas: "Here's a way to size it. Drag the sliders. In the miss case your loss is mostly the L&T top-up.", firstAudio: 0.48),
        ]

        var conversationSummary: String {
            """
            The owner asked Canvas to analyse the portfolio; a Codex agent (gpt-5.6-terra) read it from the investment-portfolio server and the Your portfolio island shows \(total) with banks \(pct(bankValue)) and L&T \(lakh(ltValue)) (\(pct(ltValue))). They then sent a Claude agent (Sonnet) to analyse L&T's deal with Together AI for data-centre compute; its brief found no verified source, so every deal term is pending source. A third agent (Codex) mapped the AI supply chain into eight layers with placeholder valuation reads and placed L&T in data-centre build. Finally they asked where to put 5% (\(lakh(sleeve))) if the deal wins, and Canvas drew The 5% bet: four sliders (L&T top-up, power and cooling, data-centre build peers, broad AI index ETF) with win, base and miss outcomes that are assumptions for the demo, not forecasts. In the miss case most of the loss is the L&T top-up.
            """
        }

        // MARK: - The three background runs

        func runs(t0: Date, overviewText: String, equitiesText: String) -> [Run] {
            typealias Step = Run.Step
            let portfolioRun = Run(
                runID: IDs.portfolioRun, verb: .codex, model: codexModel, effort: "Model default",
                brief: "can you help me analyse my portfolio",
                started: t0.addingTimeInterval(0.61), duration: 30,
                steps: [
                    Step(said: "Reading the portfolio from the investment-portfolio server.",
                         tool: "mcp__investment-portfolio__get_portfolio_overview", input: [:],
                         result: overviewText, at: 3),
                    Step(said: "Computing allocation weights by asset class.",
                         tool: "Bash", input: ["command": "python3 -c 'import json; p=json.load(open(\"overview.json\")); [print(a[\"asset_class\"], a[\"weight_pct\"]) for a in p[\"allocation\"]]'"],
                         result: p.allocation.map { "\($0.assetClass) \(pct($0.weightPct))" }.joined(separator: " · "), at: 10),
                    Step(said: "Checking single-name concentration.",
                         tool: "Bash", input: ["command": "python3 -c 'import json; p=json.load(open(\"overview.json\")); e=sorted(p[\"holdings\"][\"indian_equities\"], key=lambda h: -h[\"value_inr\"]); print(e[:3])'"],
                         result: "Private banks (\(banks.map(\.ticker).joined(separator: " + "))) \(lakh(bankValue)), \(pct(bankValue)) · L&T \(lakh(ltValue)), \(pct(ltValue))", at: 17),
                    Step(said: "Comparing cash with monthly spend.",
                         tool: "Bash", input: ["command": "python3 -c 'import json; p=json.load(open(\"overview.json\")); print([a for a in p[\"allocation\"] if a[\"asset_class\"].startswith(\"Cash\")])'"],
                         result: "Cash and liquid funds \(lakh(cash?.valueInr ?? 0)). Monthly spend is not in the portfolio data (owner-profile placeholder), so months of cover were not computed.", at: 23),
                ],
                spoken: "Your portfolio is \(crore(p.totalInr)). The two bank stocks are the biggest single-name exposure, and L&T is \(lakh(ltValue)), \(pct(ltValue)).",
                detail: portfolioEntry,
                authored: portfolioIsland,
                finalLabel: "Your portfolio: \(total)",
                frame: BoardRect(x: 1200, y: 40, width: 600, height: 720))

            let pending = "Demo seed: no verified source is attached for the L&T × Together deal, so nothing was read here. This fact stays pending source."
            let dealRun = Run(
                runID: IDs.dealRun, verb: .claude, model: claudeModel, effort: "Medium",
                brief: "analyse L&T's deal with Together for data-centre compute",
                started: t0.addingTimeInterval(12.62), duration: 40,
                steps: [
                    Step(said: "Looking for the announcement.", tool: "WebSearch",
                         input: ["query": "L&T Together AI data centre compute deal announcement"], result: pending, at: 3),
                    Step(said: nil, tool: "WebSearch",
                         input: ["query": "Larsen & Toubro Together AI agreement"], result: pending, at: 8),
                    Step(said: "Reading L&T's investor release.", tool: "WebFetch",
                         input: ["url": "https://www.larsentoubro.com/", "prompt": "L&T investor release on the Together AI deal"],
                         result: "Placeholder: the investor-release link is pending source. Nothing was read.", at: 14),
                    Step(said: "Reading Together AI's announcement.", tool: "WebFetch",
                         input: ["url": "https://www.together.ai/", "prompt": "Together AI announcement of the L&T deal"],
                         result: "Placeholder: the announcement link is pending source. Nothing was read.", at: 20),
                    Step(said: "Checking the L&T position in the portfolio.",
                         tool: "mcp__investment-portfolio__get_holdings", input: ["asset_class": "indian_equities"],
                         result: equitiesText, at: 26),
                    Step(said: "Comparing against L&T's order book.", tool: "WebSearch",
                         input: ["query": "L&T order book data centre segment"],
                         result: "Placeholder: order-book figures are pending source.", at: 31),
                    Step(said: "Checking the counterparty.", tool: "WebSearch",
                         input: ["query": "Together AI funding runway"],
                         result: "Placeholder: counterparty figures are pending source.", at: 35),
                ],
                spoken: "The deal brief is from Claude. Every term of the deal is still pending a source; what we know is that L&T is \(lakh(ltValue)) of your portfolio.",
                detail: dealEntry,
                authored: dealIsland,
                finalLabel: "L&T × Together AI: data-centre compute",
                frame: BoardRect(x: 1840, y: 40, width: 600, height: 660))

            var supplySteps: [Step] = [
                Step(said: "Mapping the layers from chips to apps.", tool: "WebSearch",
                     input: ["query": "AI data centre capex by layer"],
                     result: "Demo seed placeholder: capex figures are not sourced. Layer map only.", at: 2),
            ]
            for (index, layer) in Self.layers.enumerated() {
                supplySteps.append(Step(
                    said: index == 0 ? "Pulling valuation multiples for each layer." : nil, tool: "WebSearch",
                    input: ["query": "valuation multiples \(layer.name.lowercased())"],
                    result: "Demo seed placeholder: no multiple attached. Read: \(layer.read.lowercased()) (placeholder).",
                    at: 6 + Double(index) * 3.5))
            }
            supplySteps.append(Step(said: "Placing the portfolio's holdings on the map.",
                                    tool: "mcp__investment-portfolio__get_holdings", input: ["asset_class": "indian_equities"],
                                    result: equitiesText, at: 36))
            supplySteps.append(Step(said: nil, tool: "Bash",
                                    input: ["command": "python3 -c 'print({\"LT\": \"Data-centre build (EPC)\"})'"],
                                    result: "LT → Data-centre build (EPC). No other holding placed on the map.", at: 40))
            let supplyRun = Run(
                runID: IDs.supplyRun, verb: .codex, model: codexModel, effort: "Model default",
                brief: "analyse the entire AI supply chain and what is undervalued there",
                started: t0.addingTimeInterval(34.61), duration: 45,
                steps: supplySteps,
                spoken: "Eight layers from chips to apps, and L&T sits in data-centre build. The valuation reads are placeholders until they are sourced.",
                detail: supplyEntry,
                authored: supplyIsland,
                finalLabel: "The AI supply chain, and where it's cheap",
                frame: BoardRect(x: 2480, y: 40, width: 600, height: 820))
            return [portfolioRun, dealRun, supplyRun]
        }

        // MARK: - Working memory entries only the end-state board has

        func endEntries(runs: [Run], betIslandID: String) -> [WorkingMemory.CacheEntry] {
            var entries: [WorkingMemory.CacheEntry] = []
            for run in runs {
                let steps = run.steps.count
                let text = """
                # BACKGROUND RUN: \(run.harness) · \(run.model) · \(run.effort) reasoning, \(steps) tool calls, \(clock(run.duration))
                ## Requested outcome
                \(run.brief)
                ## Answer
                \(run.spoken)
                ## What it did
                \(run.steps.map { "- \(stepLabel($0))" }.joined(separator: "\n"))
                ## Result
                Written onto the board as the island "\(run.finalLabel)" (\(run.islandID)).
                """
                entries.append(.init(id: DispatchMemoryEntry.id(runID: run.runID), text: text,
                                     source: DispatchMemoryEntry.source, writtenAt: run.ended))
            }
            let islands: [(String, String, Date)] = runs.map { ($0.islandID, $0.finalLabel, $0.ended) }
                + [(betIslandID, Self.betTitle, runs.last?.ended.addingTimeInterval(7) ?? Date())]
            let what: [String: String] = [
                runs[0].islandID: "Total \(total), allocation bars by asset class, and four tagged rows: banks \(lakh(bankValue)) (\(pct(bankValue))), L&T \(lakh(ltValue)) (\(pct(ltValue))), crypto \(lakh(cryptoValue)), cash \(lakh(cash?.valueInr ?? 0)). Figures in entry demo-01-portfolio.",
                runs[1].islandID: "A pending-source callout, grey placeholders for what was agreed and L&T's scope, contract value, capacity and timeline all shown as \"—, pending source\", and three risks to check. Details in entry demo-03-deal-brief.",
                runs[2].islandID: "A flow of eight layers from chips to apps with placeholder valuation reads, L&T highlighted in data-centre build. Details in entry demo-04-supply-chain.",
                betIslandID: "The microworld: four sliders for the ₹11.8 L sleeve, a scenario slider (misses, base, wins), readouts for each scenario's result, L&T weight, build-out exposure and unallocated money, and a chart sweeping the L&T top-up. Assumptions in entry demo-05-five-percent-bet.",
            ]
            for (id, title, at) in islands {
                entries.append(.init(id: PainterMemoryEntry.id(islandID: id),
                                     text: "On the board: \(title)\n\(what[id] ?? "")",
                                     source: PainterMemoryEntry.source, writtenAt: at))
            }
            return entries
        }

        func stepLabel(_ step: Run.Step) -> String {
            let input = step.input.values.compactMap { $0 as? String }.first ?? ""
            let tool = step.tool.hasPrefix("mcp__")
                ? step.tool.dropFirst(5).replacingOccurrences(of: "__", with: " · ")
                : step.tool
            let result = step.result.count > 160 ? String(step.result.prefix(160)) + "…" : step.result
            let shown = step.tool.hasPrefix("mcp__") ? "returned the demo portfolio data" : result
            return "\(tool)\(input.isEmpty ? "" : " (\(input.prefix(80)))"): \(shown)"
        }

        // MARK: - Islands (openui-lang, as the author writes them)

        func s(_ text: String) -> String { DemoUI.s(text) }
        func strings(_ items: [String]) -> String { DemoUI.strings(items) }
        func numbers(_ items: [Double]) -> String { DemoUI.numbers(items) }
        func doc(_ lines: [(String, String)]) -> String { DemoUI.doc(lines) }

        var portfolioIsland: String {
            let rows = p.allocation
            return doc([
                ("root", "Card([header, stats, alloc, worthH, worth, evidence, followUps])"),
                ("header", "CardHeader(\(s("Your portfolio: \(total)")), \(s("Demo portfolio from the investment-portfolio server, as of \(p.asOf). Figures are illustrative.")))"),
                ("stats", "Stats([st1, st2, st3, st4])"),
                ("st1", "Stat(\(s("Total")), \(s(total)), \(s("as of \(p.asOf)")))"),
                ("st2", "Stat(\(s("Funds + stocks")), \(s(pct(fundsAndStocksWeight))), \(s("mutual funds and listed equities")))"),
                ("st3", "Stat(\(s("Fixed income")), \(s(pct(fixedIncome?.weightPct ?? 0))), \(s("EPF, PPF, debt")))"),
                ("st4", "Stat(\(s("Cash")), \(s(pct(cash?.weightPct ?? 0))), \(s("\(lakh(cash?.valueInr ?? 0)) liquid")))"),
                ("alloc", "HorizontalBarChart(\(strings(rows.map(\.assetClass))), [series], \(s("grouped")), \(s("")), \(s("% of portfolio")))"),
                ("series", "Series(\(s("Weight %")), \(numbers(rows.map(\.weightPct))))"),
                ("worthH", "TextContent(\(s("Worth a look")), \(s("small-heavy")))"),
                ("worth", "ListBlock([r1, r2, r3, r4])"),
                ("r1", "TaggedItem(\(s("Banks")), \(s(banks.map(\.name).joined(separator: " and ") + " together are \(lakh(bankValue)), \(pct(bankValue)) of everything.")), \(s("warning")))"),
                ("r2", "TaggedItem(\(s("L&T")), \(s("\(lakh(ltValue)), \(pct(ltValue)). Your only capital-goods holding.")), \(s("accent")))"),
                ("r3", "TaggedItem(\(s("Crypto")), \(s("\(lakh(cryptoValue)), \(pct(cryptoValue)). BTC is more than half of it.")))"),
                ("r4", "TaggedItem(\(s("Cash")), \(s("\(lakh(cash?.valueInr ?? 0)) across cash and liquid funds.")), \(s("good")))"),
                ("evidence", "Evidence(\(strings(["investment-portfolio · get_portfolio_overview"])))"),
                ("followUps", "FollowUpBlock([f1, f2, f3])"),
                ("f1", "FollowUpItem(\(s("What happens to this if L&T doubles?")))"),
                ("f2", "FollowUpItem(\(s("How much of this is really in the Nifty 50?")))"),
                ("f3", "FollowUpItem(\(s("Is 8% cash too much?")))"),
            ])
        }

        var dealIsland: String {
            doc([
                ("root", "Card([header, pending, agreedH, agreed, scopeH, scope, stats, risksH, risks, known, evidence, followUps])"),
                ("header", "CardHeader(\(s("L&T × Together AI: data-centre compute")), \(s("What was agreed, what L&T does, and what could go wrong.")))"),
                ("pending", "Callout(\(s("warning")), \(s("Pending source")), \(s("No verified source is attached for this deal yet. Every deal fact below is a placeholder until the announcement link is added.")))"),
                ("agreedH", "TextContent(\(s("What was agreed")), \(s("small-heavy")))"),
                ("agreed", "ListBlock([a1])"),
                ("a1", "TaggedItem(\(s("Pending")), \(s("Deal terms: pending source.")))"),
                ("scopeH", "TextContent(\(s("L&T's scope")), \(s("small-heavy")))"),
                ("scope", "ListBlock([sc1])"),
                ("sc1", "TaggedItem(\(s("Pending")), \(s("What L&T builds or runs for Together: pending source.")))"),
                ("stats", "Stats([v1, v2, v3])"),
                ("v1", "Stat(\(s("Contract value")), \(s("—")), \(s("pending source")))"),
                ("v2", "Stat(\(s("Capacity")), \(s("— MW")), \(s("pending source")))"),
                ("v3", "Stat(\(s("Timeline")), \(s("—")), \(s("pending source")))"),
                ("risksH", "TextContent(\(s("What could go wrong (to check once sourced)")), \(s("small-heavy")))"),
                ("risks", "ListBlock([k1, k2, k3])"),
                ("k1", "TaggedItem(\(s("Execution")), \(s("Build delays on a new customer type")), \(s("warning")))"),
                ("k2", "TaggedItem(\(s("Counterparty")), \(s("Together's own funding runway")), \(s("warning")))"),
                ("k3", "TaggedItem(\(s("Size")), \(s("How much of L&T's order book this is")))"),
                ("known", "Prose(\(s("What the board does know: L&T is \(lakh(ltValue)), \(pct(ltValue)) of your \(total), your only capital-goods holding, and it sits in the data-centre build layer of the AI supply chain.")), [])"),
                ("evidence", "Evidence(\(strings(["announcement (link pending)", "L&T investor release (link pending)", "investment-portfolio · get_holdings"])))"),
                ("followUps", "FollowUpBlock([f1, f2])"),
                ("f1", "FollowUpItem(\(s("Here is the announcement link")))"),
                ("f2", "FollowUpItem(\(s("How big is L&T's order book?")))"),
            ])
        }

        var supplyIsland: String {
            var lines: [(String, String)] = [
                ("root", "Card([header, chain, placeholder, reads, where, evidence])"),
                ("header", "CardHeader(\(s("The AI supply chain, and where it's cheap")), \(s("Eight layers from chips to apps. L&T sits in data-centre build.")))"),
            ]
            let layers = Self.layers
            var nodes: [String] = []
            for layer in layers {
                let id = "n_\(layer.id)"
                nodes.append(id)
                let detail = "read: \(layer.read.lowercased()) (placeholder)" + (layer.note.isEmpty ? "" : " · \(layer.note)")
                let tone = layer.id == "build" ? "accent" : "neutral"
                lines.append((id, "FlowNode(\(s(layer.id)), \(s(layer.name)), \(s(detail)), \(s(tone)))"))
            }
            let carries = ["accelerators to package", "memory for each server", "racks to connect",
                           "power and cooling plant", "built data-centre halls", "GPU hours", "model APIs"]
            var edges: [String] = []
            for index in 0..<(layers.count - 1) {
                let id = "e\(index + 1)"
                edges.append(id)
                lines.append((id, "FlowEdge(\(s(layers[index].id)), \(s(layers[index + 1].id)), \(s(carries[index])))"))
            }
            lines.append(("chain", "Flow(\(OpenUILang.list(nodes)), \(OpenUILang.list(edges)), \(s("Chips to apps")))"))
            lines.append(("placeholder", "Callout(\(s("warning")), \(s("Placeholder reads")), \(s("The valuation reads here are placeholders, not sourced multiples. The report fills them with sourced multiples later.")))"))
            var rows: [String] = []
            for (index, layer) in layers.enumerated() {
                let id = "l\(index + 1)"
                rows.append(id)
                let tone = layer.read == "Overlooked" ? "good" : layer.read == "Stretched" ? "warning" : "neutral"
                lines.append((id, "TaggedItem(\(s(layer.read)), \(s(layer.name + " (placeholder read)" + (layer.note.isEmpty ? "" : ". \(layer.note)."))), \(s(tone)))"))
            }
            lines.append(("reads", "ListBlock(\(OpenUILang.list(rows)))"))
            lines.append(("where", "Prose(\(s("L&T sits in data-centre build (EPC): the layer that turns power and cooling into the halls that neoclouds such as Together rent out. Of your holdings, only L&T is on this map.")), [])"))
            lines.append(("evidence", "Evidence(\(strings(["capex by layer (placeholder)", "multiples by layer (placeholder)", "investment-portfolio · get_holdings"])))"))
            return doc(lines)
        }

        static let betTitle = "If the deal wins: where ₹11.8 L goes"

        func betIsland(id: String, jobID: UUID, at: Date) -> CanvasObject {
            let win = Self.outcome(\.win), base = Self.outcome(\.base), miss = Self.outcome(\.miss)
            let rates = Self.sleeves
            func rateArray(_ key: KeyPath<(miss: Double, base: Double, win: Double), Double>) -> String {
                "[" + rates.map { String(format: "%.2f", (miss: $0.miss, base: $0.base, win: $0.win)[keyPath: key]) }.joined(separator: ", ") + "]"
            }
            let fn = "const a = [i.lt, i.power, i.dc, i.etf]; "
                + "const R = [\(rateArray(\.miss)), \(rateArray(\.base)), \(rateArray(\.win))]; "
                + "const pnl = (k) => a[0] * R[k][0] + a[1] * R[k][1] + a[2] * R[k][2] + a[3] * R[k][3]; "
                + "const k = Math.max(0, Math.min(2, Math.round(i.scenario))); "
                + String(format: "return { chosen: pnl(k), win: pnl(2), base: pnl(1), miss: pnl(0), ltWeight: (%.1f + i.lt) / %.1f * 100, buildOut: (%.1f + i.lt + i.power + i.dc) / %.1f * 100, unallocated: %.1f - (i.lt + i.power + i.dc + i.etf) };",
                         ltLakh, totalLakh, ltLakh, totalLakh, sleeveLakh)
            var lines: [(String, String)] = [
                ("root", "Card([header, note, bet, byScenarioH, byScenario, missNote, evidence, followUps])"),
                ("header", "CardHeader(\(s(Self.betTitle)), \(s("Drag to reallocate. Scenario returns are assumptions for the demo, not forecasts.")))"),
                ("note", "Callout(\(s("warning")), \(s("Assumptions, not forecasts")), \(s("The returns behind each scenario are assumptions for the demo. The deal itself is still pending a source.")))"),
            ]
            var inputs: [String] = []
            for sleeve in rates {
                let id = "in_\(sleeve.id)"
                inputs.append(id)
                lines.append((id, "WorldInput(\(s(sleeve.id)), \(s(sleeve.name)), 0, \(String(format: "%.1f", sleeveLakh)), 0.1, \(String(format: "%.1f", sleeve.start)), \(s("₹ L")))"))
            }
            inputs.append("in_scenario")
            lines.append(("in_scenario", "WorldInput(\(s("scenario")), \(s("Scenario: 0 deal misses · 1 base · 2 deal wins")), 0, 2, 1, 2, \(s("")))"))
            let readouts: [(String, String, String)] = [
                ("chosen", "Sleeve result, chosen scenario", "₹ L"),
                ("win", "If the deal wins", "₹ L"),
                ("base", "Base case", "₹ L"),
                ("miss", "If the deal misses", "₹ L"),
                ("ltWeight", "L&T weight (was \(pct(ltValue)))", "%"),
                ("buildOut", "Build-out exposure (L&T, power, DC build)", "%"),
                ("unallocated", "Unallocated of \(lakh(sleeve))", "₹ L"),
            ]
            for readout in readouts {
                lines.append(("out_\(readout.0)", "WorldReadout(\(s(readout.0)), \(s(readout.1)), \(s(readout.2)))"))
            }
            lines.append(("sweep", "WorldChart(\(s("lt")), \(strings(["miss", "win"])))"))
            let assumptions = rates.map {
                "\($0.name): \(Int($0.miss * 100))% if the deal misses, +\(Int($0.base * 100))% base, +\(Int($0.win * 100))% if it wins."
            } + ["Scenario returns are assumptions for the demo, not forecasts."]
            let summary = "At the starting amounts the \(lakh(sleeve)) sleeve returns \(signedLakh(win)) if the deal wins, \(signedLakh(base)) in the base case and \(signedLakh(miss)) if it misses. Most of the miss-case loss is the L&T top-up."
            lines.append(("bet", "World(\(s("The 5% bet")), \(OpenUILang.list(inputs)), \(OpenUILang.list(readouts.map { "out_\($0.0)" })), \(s(fn)), [], \(s("taxes, fees, timing, correlation between the sleeves, and any sourced deal terms")), \(s("illustrative")), \(strings(["Your portfolio island (investment-portfolio · get_portfolio_overview)", "L&T × Together brief (pending source)", "AI supply chain (placeholder reads)"])), \(strings(assumptions)), \(s(summary)), sweep)"))
            lines.append(("byScenarioH", "TextContent(\(s("The \(lakh(sleeve)) sleeve by scenario, at the starting amounts")), \(s("small-heavy")))"))
            lines.append(("byScenario", "HorizontalBarChart(\(strings(["Deal wins", "Base", "Deal misses"])), [scen], \(s("grouped")), \(s("")), \(s("₹ L")))"))
            lines.append(("scen", "Series(\(s("Sleeve result, ₹ L")), \(numbers([win, base, miss])))"))
            lines.append(("missNote", "Callout(\(s("warning")), \(s("Where the miss comes from")), \(s("In the miss case most of the loss comes from the L&T top-up. Moving ₹1 L from L&T to the index ETF changes the miss case by about ₹0.3 L.")))"))
            lines.append(("evidence", "Evidence(\(strings(["Your portfolio island", "L&T × Together brief", "AI supply chain"])))"))
            lines.append(("followUps", "FollowUpBlock([f1, f2])"))
            lines.append(("f1", "FollowUpItem(\(s("What if the deal misses?")))"))
            lines.append(("f2", "FollowUpItem(\(s("Move more into the index ETF")))"))

            return CanvasObject(
                id: id, kind: .island, frame: BoardRect(x: 1840, y: 740, width: 660, height: 940),
                label: Self.betTitle, revision: 1, author: .model,
                island: .init(minimized: false, islandType: "openui",
                              document: IslandDocument(
                                text: doc(lines), revision: 1, status: .complete,
                                source: .authored(jobID: jobID, model: authorModel),
                                spoken: "Here's a way to size it. Drag the sliders. In the miss case your loss is mostly the L&T top-up.")))
        }
    }
}

// MARK: - The portfolio, as the demo server returns it

struct Portfolio: Decodable {
    struct Profile: Decodable {
        let label: String
        let experienceYears: Int
        let currency: String
        let householdContext: String
    }
    struct Allocation: Decodable {
        let assetClass: String
        let valueInr: Int
        let weightPct: Double
    }
    struct Fund: Decodable {
        let name: String
        let valueInr: Int
        let role: String
    }
    struct Equity: Decodable {
        let ticker: String
        let name: String
        let valueInr: Int
        let sector: String
    }
    struct Fixed: Decodable {
        let name: String
        let valueInr: Int
    }
    struct Crypto: Decodable {
        let symbol: String
        let valueInr: Int
        let role: String
    }
    struct Holdings: Decodable {
        let mutualFunds: [Fund]
        let indianEquities: [Equity]
        let fixedIncome: [Fixed]
        let cryptoassets: [Crypto]
    }

    let profile: Profile
    let asOf: String
    let totalInr: Int
    let allocation: [Allocation]
    let holdings: Holdings
    let demoNotice: String
}
#endif
