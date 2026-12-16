import Foundation
import Base

extension Decide {

    /// Fixed lines Canvas says without calling the voice model. A line that names speaking has a typed form.
    public enum Line {
        public static let stopped = "Stopped."
        /// Said when Jev failed or missed `DecideProcessor.jevFailCap` with no Jev plan.
        public static func sayAgain(typed: Bool) -> String {
            typed ? "Sorry, I lost that one. Could you send it again?"
                : "Sorry, I didn't catch that. Could you say it again?"
        }
        public static let cardClosed = "That card is closed now."
        /// On a project question the reply waits for Jev's coverage answers.
        public static let lookingAtIt = "Let me look at that."
        public static let whichWindow = "Which window should I maximize?"
        public static func served(_ control: ServeControl, title: String) -> String {
            let preview = previewName(title)
            switch control {
            case .start: return "Started \(preview)."
            case .restart: return "Restarted \(preview)."
            case .stop: return "Stopped \(preview)."
            case .retry: return "Trying again."
            case .downloadNode: return "I've opened the Node.js download page."
            case .applyComments: return "Applying the comments."
            case let .page(number): return "Slide \(number)."
            case .next: return "Next slide."
            case .previous: return "Previous slide."
            case .present: return "Presenting."
            case .exitPresent: return "Back to the deck."
            }
        }
        /// Staging asked the person to approve the preview's command and nothing started yet.
        public static func serveNeedsConsent(_ control: ServeControl, title: String) -> String {
            let verb = verb(control)
            return "I need your OK to \(verb) \(previewName(title)). It's on screen."
        }
        public static func serveFailed(_ control: ServeControl, title: String) -> String {
            switch control {
            case .start, .restart, .stop:
                return "Couldn't \(verb(control)) \(previewName(title))."
            default:
                return "Couldn't \(verb(control)) on \(previewName(title))."
            }
        }
        private static func verb(_ control: ServeControl) -> String {
            switch control {
            case .start: "start"
            case .restart: "restart"
            case .stop: "stop"
            case .retry: "try again"
            case .downloadNode: "open the Node.js download"
            case .applyComments: "apply the comments"
            case .page, .next, .previous: "change the slide"
            case .present: "present"
            case .exitPresent: "stop presenting"
            }
        }
        private static func previewName(_ title: String) -> String {
            var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.lowercased().hasSuffix(" preview") { name = String(name.dropLast(" preview".count)) }
            return name.isEmpty ? "the preview" : "the \(name) preview"
        }
        public static let offerAccepted = "Okay, I’ll prepare the brief."
        public static let offerDeclined = "Okay, I won't send it."
        /// The unsure band's question.
        public static let sendAgentOffer = "Want me to prepare a brief for an agent to look into that?"
        /// A spoken request that names no task.
        public static let askTask = "What should the agent do?"
        /// The plan's closing questions (`Decide.closingOffer`).
        public static let walkAgain = "Shall I start the walk again from the top?"
        public static let lookAtIt = "Want me to show it?"
        /// The combined visual score is in its ask band.
        public static let drawOnWhiteboard = "Do you want me to draw that on the whiteboard?"
        /// Said when `on_data_structure` is in the ask band (`OfferKind.drawOnBoard`).
        public static let drawOnBoard = "Do you want me to show this on the whiteboard?"
        /// A reply to a question that paused a walk ends on this.
        public static let continueWalk = "Shall I continue with the walk?"
        /// The project score is in its ask band and the context falls short.
        public static let lookUpInProject = "Should I look that up in the project?"
        public static let lookingItUp = "Okay, I'm checking the project now."
        /// The combined walk score is in its ask band.
        public static func walkOrFresh(_ title: String) -> String {
            "Do you want me to walk \(islandName(title)), or explain it fresh?"
        }
        /// The combined task score is in its ask band.
        public static func addToTaskOrNew(_ task: String) -> String {
            "Should I add this to \(task) or start a new agent?"
        }
        /// Closes a process answer put on a new island.
        public static let walkFlowchart = "Want me to walk you through the flowchart?"
        private static func islandName(_ title: String) -> String {
            var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.lowercased().hasSuffix(" island") { name = String(name.dropLast(" island".count)) }
            return name.isEmpty ? "this island" : "the \(name) island"
        }
        /// A stop in its ask band, or naming no task while one runs.
        public static func stopTask(_ label: String?) -> String {
            let name = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? "Do you want me to stop the agent?" : "Do you want me to stop \(name)?"
        }
        public static func whichTaskToStop(_ labels: [String]) -> String {
            let names = labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard names.count >= 2, names.count <= 3 else { return "Which agent should I stop?" }
            return "Which agent should I stop: " + names.dropLast().joined(separator: ", ")
                + ", or " + names[names.count - 1] + "?"
        }
        public static let stopTaskGone = "That agent has already finished."
        public static let openInBrowser = "Do you want me to open that in a browser tab?"
        /// `agent_can_start` in its ask band.
        public static let brainstormOrOneShot = "Want to brainstorm this on the board, or should I one-shot it?"
        public static let brainstormOrOneShotAgain = "Brainstorm it on the board, or one-shot it?"
        public static func brainstormNotApproval(typed: Bool) -> String {
            (typed ? "Type" : "Say") + " approve, or press Approve on the doc, when it is final."
        }
        public static let decideFork = "This needs evidence, not talk. Hand it to Decide?"
        public static let operateOnWebsite = "Do you want me to do that on the website?"
        /// The voice gave no address; nothing opens.
        public static let whichPage = "Which page should I open?"
        public static func isCombinedAskLine(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasPrefix("Do you want me to walk ") && trimmed.hasSuffix(", or explain it fresh?")
                || trimmed.hasPrefix("Should I add this to ") && trimmed.hasSuffix(" or start a new agent?")
                || trimmed.hasPrefix("Do you want me to stop ") && trimmed.hasSuffix("?")
                || trimmed.hasPrefix("Which agent should I stop") && trimmed.hasSuffix("?")
        }
        public static let alreadyOnBoard = "It's already on the board. Here it is."
        /// A text caret is active and Jev has not said whether the words are text or an instruction.
        public static let addOrChange = "Add that, or change it?"
        public static let added = "Added."
        public static let done = "Done."
        /// Completion shows in the document's status.
        public static let updating = "Updating that."
        public static let adding = "Adding that."
        public static func addingTo(_ section: String) -> String { "Adding to \(section)." }
        public static func isAddingTo(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.count > "Adding to .".count && trimmed.hasPrefix("Adding to ") && trimmed.hasSuffix(".")
        }
        public static let putBack = "Put it back."
        public static let removedImage = "Removed the image."
        public static let editNotStarted = "I couldn't make that change. Try again, or type it."
        public static let nothingUndone = "There was nothing to undo there."
        public static let splitBrief = "Moving that into a new brief."
        public static let briefNotFound = "I can't find a brief for that."
        public static let briefShown = "Here's the brief."
        public static func workflowReady(typed: Bool) -> String {
            "Here's the plan, check it and \(typed ? "type" : "say") run."
        }
        public static func workflowBlocked(_ problem: String) -> String {
            "Here's the plan, but it can't run yet. " + problem
        }
        public static let workflowNotCompiled = "I couldn't turn that into a workflow. Try describing the steps again."
        public static let workflowUnavailable = "I can't plan workflows on this board yet."
        public static let workflowStarted = "Starting the workflow."
        public static let workflowCancelled = "Okay, I won't run it."
        public static let workflowStopped = "Stopped the workflow."
        /// Worded apart from "Got it." so a model's own reply is not filed as it.
        public static let workflowAnswered = "Okay, the workflow has your answer."
        public static func workflowCantRunYet(_ problem: String) -> String {
            "It can't run yet. " + problem
        }
        public static func workflowStepAsks(_ step: String, question: String) -> String {
            "Workflow step \(step) asks: \(question)"
        }
        /// A one-word name gets "workflow" after it: "your lint workflow".
        public static func savedWorkflowReady(_ name: String, typed: Bool) -> String {
            "Here's your \(spokenWorkflowName(name)). \(typed ? "Type" : "Say") run when ready."
        }
        public static func savedWorkflowMissing(_ name: String) -> String {
            "I can't find a saved workflow called \(name)."
        }
        public static func savedWorkflows(_ names: [String]) -> String {
            switch names.count {
            case 0: return "You have no saved workflows yet."
            case 1: return "You have one saved workflow: \(names[0])."
            default:
                let shown = Array(names.prefix(5))
                let more = names.count - shown.count
                let list = more > 0
                    ? shown.joined(separator: ", ") + " and \(more) more"
                    : shown.dropLast().joined(separator: ", ") + " and " + shown[shown.count - 1]
                return "You have \(names.count) saved workflows: \(list)."
            }
        }
        private static func spokenWorkflowName(_ name: String) -> String {
            let words = name.split(whereSeparator: \.isWhitespace)
            if words.count > 1 || name.lowercased().hasSuffix("workflow") { return name }
            return name + " workflow"
        }
        /// `other` is a brief on the board to point at.
        public static func noBriefFor(_ topic: String, other: String?, focused: Bool) -> String {
            let line = "I can't find a brief for \(topic)."
            guard let other else { return line }
            return line + (focused ? " The one you're working on is \(other)." : " The latest is \(other).")
        }
        public static func briefAlreadyOpen(_ title: String) -> String { "It's already open: \(title)." }

        /// Includes `WorkflowRunner.Outcome.sentence`, which may lead the last held step line.
        public static func isWorkflowLine(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("Here's the plan, but it can't run yet. ")
                || trimmed.hasPrefix("It can't run yet. ")
                || trimmed.hasPrefix("I can't find a saved workflow called ")
                || trimmed.hasPrefix("Workflow step ") && trimmed.contains(" asks: ") {
                return true
            }
            if trimmed.hasPrefix("Here's your "), trimmed.hasSuffix(" run when ready.") { return true }
            if trimmed.hasPrefix("You have "), trimmed.contains(" saved workflow") { return true }
            if trimmed.hasPrefix("The workflow ") {
                let endings = [" finished.", " was approved at round ", " reached its cap of ", " was stopped.",
                               " stopped: step "]
                return endings.contains { trimmed.contains($0) }
            }
            return false
        }

        public static func isBriefLine(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasSuffix(".")
                && (trimmed.hasPrefix("I can't find a brief for ") || trimmed.hasPrefix("It's already open: "))
        }

        public static func isAddedTo(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.count > "Added to .".count && trimmed.hasPrefix("Added to ") && trimmed.hasSuffix(".")
        }

        public static func starting(_ kindName: String) -> String {
            let article = kindName.first.map { "aeiou".contains($0.lowercased()) } == true ? "an" : "a"
            return "Starting \(article) \(kindName)."
        }

        public static let notepadDone = "Okay, I've stopped writing in the notepad."
        public static let notepadEmpty = "The notepad is empty. Tell me what to put in it first."

        public static func onDocument(_ kindName: String) -> String { "Okay, I'm on the \(kindName)." }

        public static func isDocumentLine(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let names = DocumentKinds.shipped.all.map(\.displayName) + [Notepad.spokenName]
            return names.contains { name in
                [starting(name.lowercased()), onDocument(name)]
                    .contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
            }
        }

        /// Quotes what was heard or read, so the person knows whether to repeat or rephrase.
        public static func unintelligible(_ utterance: String, typed: Bool = false) -> String {
            let words = utterance.split(whereSeparator: \.isWhitespace)
            let heard = words.prefix(12).joined(separator: " ") + (words.count > 12 ? "…" : "")
            return typed ? "I read “\(heard)” and couldn’t make sense of it. Can you put it another way?"
                : "I heard “\(heard)” and couldn’t make sense of it. Can you say that again?"
        }

        /// Never counts as an unanswered question, and leaves the voice model's messages once an understood turn arrives.
        public static func isRepeatRequest(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed.hasPrefix("I heard “") || trimmed.hasPrefix("I read “"))
                && trimmed.contains("” and couldn’t make sense of it.")
        }
    }
}
