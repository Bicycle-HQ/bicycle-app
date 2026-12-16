import Foundation

/// Tells server starts and background jobs from ordinary commands; Claude runs refuse these via `NoServeHook`.
/// Patterns must read the same in `grep -E` and `NSRegularExpression`: no `\b`, `\d`, `\s`, lookaround or
/// back-references; `[[:space:]]` for white space; never `&&` in a bracket expression.
public enum ServerCommandMatcher {

    /// Line start, or after `&&`, `&`, `;`, `|`, `||`, `(`, then any `VAR=value ` and an optional path prefix.
    static let lead = #"(^|&&?|;|\|\|?|\()[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*([^[:space:];&|()]*/)?"#
    /// So `pnpm devtools` is not `pnpm dev`.
    static let end = #"([[:space:];&|)]|$)"#

    /// Shared by the Swift matcher and the hook script.
    public static let patterns: [String] = [
        lead + #"(npm|pnpm|yarn|bun)[[:space:]]+(run[[:space:]]+)?(dev|start|serve|preview|storybook)"# + end,
        lead + #"(npx|bunx|pnpm[[:space:]]+dlx|yarn[[:space:]]+dlx)[[:space:]]+(vite|next|astro|serve|http-server|live-server|storybook|open-slide)"# + end,
        lead + #"(vite([[:space:]]+(dev|serve|preview|--[^[:space:]]+)|[[:space:]]*($|[;&|)]))|next[[:space:]]+(dev|start)|astro[[:space:]]+dev|nuxt[[:space:]]+dev|remix[[:space:]]+dev|webpack[[:space:]]+serve|webpack-dev-server|http-server|live-server|serve)"# + end,
        lead + #"(python3?[[:space:]]+-m[[:space:]]+http\.server|php[[:space:]]+-S|ruby[[:space:]]+-run[[:space:]]+-e[[:space:]]+httpd|rails[[:space:]]+s(erver)?|flask[[:space:]]+run|uvicorn|gunicorn|jekyll[[:space:]]+serve|hugo[[:space:]]+server)"# + end,
        lead + #"(nohup|setsid|disown|screen[[:space:]]+-dm[^[:space:]]*|tmux[[:space:]]+new(-session)?[[:space:]].*-d)"# + end,
        // A background job: a lone `&`, not `&&`, `2>&1`, `&>` or `|&`.
        #"(^|[^&>|])&([^&>]|$)"#,
    ]

    public static let refusal = "Bicycle runs servers, watchers and background processes for you. Do not start them. Finish your change and return a `recipe` (kind, command, cwd, port_hint, ready_path, title); Bicycle will start it, show it in a Preview island, keep its log and stop it."

    /// `.anchorsMatchLines` makes `^`/`$` match per line, as `grep` does.
    private static let expressions: [NSRegularExpression] = patterns.map {
        // Constants checked by the test suite.
        try! NSRegularExpression(pattern: $0, options: [.anchorsMatchLines])
    }

    /// Every pattern against the whole command, no splitting into segments.
    public static func refusal(command: String, runInBackground: Bool) -> String? {
        if runInBackground { return refusal }
        let range = NSRange(command.startIndex..., in: command)
        for expression in expressions where expression.firstMatch(in: command, range: range) != nil {
            return refusal
        }
        return nil
    }
}
