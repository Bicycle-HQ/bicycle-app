import Base
import Runtime
import Foundation

/// The one route decider: it picks only among routes that can launch.
/// `SimCheck` calls it so the simulator and the app share one rule set.
package enum BackgroundRoutePlan: Sendable, Equatable {
    case clarify(String)
    /// Launch with these locks; `DispatchPolicy` alone decides whether the person is asked first.
    case send(BackgroundRouteRequest)

    package static func verb(preference: BackgroundRoutePreference?,
                     board: LookupVerb?,
                     tool: LookupVerb) -> LookupVerb {
        preference?.request.resolvedHarness?.lookupVerb ?? board ?? tool
    }

    package static func plan(preference: BackgroundRoutePreference?,
                     verb: LookupVerb,
                     facts: (LookupVerb) -> RouteLaunchCheck.Facts) -> BackgroundRoutePlan {
        guard let preference, !preference.isEmpty else {
            return .send(BackgroundRouteRequest())
        }
        // Refuse rather than fall back: "use Astra" must not become a silent Terra run.
        guard !preference.hasUnsupportedModel else {
            return .clarify("I heard a model Bicycle cannot dispatch to on this setup. "
                            + "Which supported model should I use?")
        }
        let request = preference.request
        guard request.harness == nil || request.model == nil
            || request.harness == request.model?.harness
        else {
            return .clarify("That model belongs to a different harness. Which harness should I use?")
        }
        guard request.model == nil || request.effort == nil
            || ReasoningEffort.available(for: verb, model: request.model!.id).contains(request.effort!)
        else {
            return .clarify("That reasoning level is not available for the model you named. "
                            + "Which reasoning level should I use?")
        }
        // A named route that cannot launch is asked about, never replaced.
        if request.resolvedHarness != nil || request.model != nil,
           let failed = RouteLaunchCheck.failure(verb: verb, model: request.model?.id ?? "", facts: facts) {
            Trace.line("route launch check harness=\(verb.rawValue) model=\(request.model?.id ?? "unnamed")"
                       + " result=ask named=true reason=\(RouteLaunchCheck.reason(failed))")
            return .clarify(RouteLaunchCheck.question(failed, verb: verb, account: facts(verb).account))
        }
        return .send(request)
    }

    /// The saved choice with the named model and effort: the manual route, and the router's fallback.
    package static func saved(_ saved: DispatchChoice, keeping route: BackgroundRouteRequest,
                              verb: LookupVerb) -> DispatchChoice {
        var choice = saved
        if let model = route.model { choice.model = model.id }
        if let effort = route.effort {
            choice.effort = effort
        } else if route.model != nil,
                  let efforts = HarnessRegistry.current.adapter(for: verb)?.reasoningEfforts(model: choice.model),
                  !efforts.contains(choice.effort) {
            choice.effort = efforts.contains(.modelDefault) ? .modelDefault : (efforts.first ?? choice.effort)
        }
        return choice
    }

    package enum Launch: Equatable {
        /// `line`, when set, says aloud why the route changed.
        case route(LookupVerb, DispatchChoice, line: String?)
        case ask(String)
    }

    /// The concrete route at choice time. A route the person `named` that cannot launch is asked about;
    /// a saved or Jev route moves to the board's own agent with its defaults, out loud, or asks when that fails too.
    package static func launchable(verb: LookupVerb, choice: DispatchChoice, named: Bool,
                                   board: (verb: LookupVerb, choice: DispatchChoice)?,
                                   facts: (LookupVerb) -> RouteLaunchCheck.Facts) -> Launch {
        guard let failed = RouteLaunchCheck.failure(verb: verb, model: choice.model, facts: facts) else {
            return .route(verb, choice, line: nil)
        }
        let account = facts(verb).account
        let trace = "route launch check harness=\(verb.rawValue) model=\(choice.model) named=\(named)"
            + " reason=\(RouteLaunchCheck.reason(failed))"
        if !named, let board, board.verb != verb || board.choice.model != choice.model,
           RouteLaunchCheck.failure(verb: board.verb, model: board.choice.model, facts: facts) == nil {
            Trace.line(trace + " result=board to=\(board.verb.rawValue)/\(board.choice.model)")
            return .route(board.verb, board.choice, line: "\(RouteLaunchCheck.problem(failed, verb: verb, account: account)),"
                          + " so I'll use \(board.verb.displayName).")
        }
        Trace.line(trace + " result=ask")
        return .ask(RouteLaunchCheck.question(failed, verb: verb, account: account))
    }
}
