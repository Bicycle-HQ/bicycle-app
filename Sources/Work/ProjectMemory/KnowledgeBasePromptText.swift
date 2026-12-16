// Generated from internal/evals/kb-oneshot/{prompt-json,prompt-patch,prompt-documents}.md, schema.json and run.py; edit both together.
extension KnowledgeBasePrompt {
    static let fullTemplate = #"""
        You are writing the knowledge base for the repository in the current folder ({repo}). You write no files. Your final answer is one JSON object that holds the whole knowledge base, in the shape described under "What to return".

        ## What the knowledge base is for

        A voice assistant answers spoken questions about this project from this knowledge base. It needs the 10,000 ft view and how the system works: what the project is, its parts, how they connect, and how the main things happen end to end, where its state is kept, what outside services it talks to and how it picks between them, which settings change its behaviour and their defaults, and what runs in the background. Detail beyond that is not the goal. When a person asks for a specific detail, the assistant sends a separate lookup into the repository. So do not chase edge cases or every function. Spend your effort on getting the big picture right, on the main flows, and on the required sections below.

        ## How to work

        {budget}

        1. Start with the code graph, for structure. {graph_how} It answers from an index of every definition and every resolved call, inherit and import in the repository:
           - `graph overview`: languages, folders, the most called definitions, the most connected files. Run it first.
           - `graph brief <folder>`: one folder in one call: its files (language, lines, definitions), the key symbols per file with one-line signatures, the top outgoing and incoming links to other folders, and likely entry points. Run it next on every top folder that `graph overview` lists, before anything else, in as few turns as you can (several graph calls in one turn). It stops at about 7k tokens and says what it cut; for a cut part, run `graph brief` on the subfolder. Use `graph brief`, not `graph ls`, to learn what a folder does; `graph ls` only shows its layout.
           - `graph modules`: a grouping of files into modules. `graph modules <slug>` lists one module's files. It is a hint, not a rule: choose your own subsystems.
           - `graph entry-points`: scripts and executables from the manifests, entry-looking files (mains, CLIs, pages, routes), and definitions nothing calls that call a lot.
           - `graph def <name> [<name> ...]` (each `Type.name`, or a pattern with `%`), `graph search <text>`: where something is defined. Give `graph def` all the names you need in one call.
           - `graph callers <name>`, `graph callees <name>`: who calls it and what it calls, with path:line.
           - `graph file <path> [<path> ...]`: each file's definitions, its imports, its importers and the files it references. Give it several paths in one call.
           - `graph ls [folder]`: a folder's subfolders and files, with each file's language and number of definitions.
           - `graph grep <regex> [folder-or-file] [-i] [-C N]`: lines in the source files that match a regular expression, each with path:line and the definition it sits in; `-C N` adds N lines of context. Use it to find where a string, setting key, URL, table name or call appears. For files the graph does not index (manifests, plists, env files, docs), use your file search tool.
           Every command prints at most 40 rows; add `--limit N` for more. {graph_quoting}
           A call to a member is linked only when the receiver is that type or `self` inside it; calls through a variable or property (`self.engine.crawl()`) stay unresolved, so check those links in the source.
        2. Read source only to confirm what the graph cannot tell you: defaults, conditions and thresholds, and the steps of a flow. Read a range around the line the graph gives, not whole large files. Read the README and the main manifest once. For the required sections, find and read the code that opens files, databases and secret stores, the code that makes network calls or starts processes, the configuration or settings definitions where defaults are set, and the code that schedules timers, watchers or queued jobs; `graph grep`, `graph search` and your file search tool help find them. Never read the whole repository; most files you will never open, and that is fine.
           Before you describe how something runs (how a thing loads, finds, chooses, starts, stores, updates or reaches another process), read the body of the function that does it, with your file-read tool on the range the graph gives. Names, signatures, comments and documents are not enough: they tell you what a thing is called, not what it does. Each step in `HOW IT WORKS`, in a flow, in `Outside world` and in `Background work` must cite a line you read. If you did not read the body, write "not checked" instead of describing it.
        3. When you have explored the main parts and traced the main flows, stop exploring and return the JSON answer. {stop_line}

        The graph resolves calls by name and some references stay unresolved (calls through variables, framework calls, path aliases). Treat it as evidence, not proof: check a link in the source before you state it as a fact in a flow.

        ## What to return

        One JSON object with exactly these keys: `overview`, `subsystems`, `flows`, `removed`, `l1`. Every key is required. Text values are Markdown inside JSON strings: escape double quotes, backslashes and newlines as JSON requires.

        `overview` is an object with five keys. Each value is the body of one section, without its `##` heading (Canvas adds the headings). Every section is required. A section with nothing in it says "none found" (and what you searched) instead of being empty.

        1. `overview`, within about 1,000 words:
           - what the project is and who it is for, in a short paragraph;
           - the main parts (subsystems), one line each on what it does, each linking to its document (`[Name](subsystems/<slug>.md)`);
           - who creates or owns whom: the construction chain from the entry point (what the entry point creates, what that creates in turn, which object holds which), with path:line;
           - the dependency direction between the parts: which parts import or call which, which parts are independent of each other, and any exceptions to the layering;
           - the main flows, one line each, linking to its flow document (`[Name](flows/<slug>.md)`);
           - where to start reading: the three to six files a newcomer should open first, and why.
        2. `where_state_lives`: every persistent store and what it holds: files and folders (with their paths or how the path is built), databases and their tables, caches, keychain or secret stores, environment files, remote stores. Then the main in-memory state holders (the types or objects that keep the live state while the program runs) and what each holds. One `###` heading per store or holder, with path:line.
        3. `outside_world`: every outside service, API, process or program the code calls (network services, cloud APIs, model providers, databases on other hosts, child processes, system services), what it is used for, and where the call is made, with path:line. Then how the code chooses between alternatives: which configuration value, setting, flag, credential or fallback order selects a provider, route or backend. One `###` heading per service or per choice.
        4. `configuration_and_defaults`: the settings that change behaviour (configuration files, settings objects, environment variables, command-line flags, constants that act as switches or limits), each with its default value and the path:line where that default is set. Read every default from the source; never infer it from names, documentation or habit.
        5. `background_work`: what runs without a direct request from the user or caller: timers, schedulers, file watchers, queued or deferred jobs, startup work, updates that follow another action. For each: what triggers it, what gates it (flags, thresholds, "only when X"), what it does, with path:line.

        `subsystems`: an array, one item per subsystem you choose (at most 15). Each item has `slug` (lower case, `a-z`, `0-9` and `-`, at most 60 characters), `title`, and `markdown`: the document body under about 800 words, without a `#` title line, with these headings:
        - `## PURPOSE`: one line.
        - `## HOW IT WORKS`: a few paragraphs on how the parts work together.
        - `## KEY PARTS`: the main types and files, each with path:line and one line on its role.
        - `## STATE AND OUTSIDE CALLS`: what this subsystem stores (on disk or in memory) and which outside services it calls, or "none found".
        - `## USES / USED BY`: the other subsystems it depends on and those that depend on it, from the graph.
        - `## ENTRY POINTS`: where control enters this subsystem, with path:line.

        `flows`: an array, one item per main flow, for the top four to six end-to-end flows. Each item has `slug`, `title` and `markdown`: one line on what triggers it, then numbered steps across subsystems, each step with the function or type and its path:line, then a `## Gates and conditions` section listing every check that decides whether or how the flow runs (thresholds, flags, settings, "only when X") with its value and path:line, or "none found", and a last line on what the flow produces.

        `removed`: `{"subsystems": [], "flows": []}` (this is a full run; nothing is removed).

        `l1`: the project page the voice assistant reads first, about 600 words of plain prose: what the project is, its subsystems, its main flows in a sentence each, where its state lives, which outside services it uses, and the words a person is likely to use for its parts.

        ## Rules

        - Cite path:line for every claim about the code. Paths are relative to the repository root.
        - If you did not check something, write "not checked" rather than guess.
        - Check every stated default, threshold and condition in the source before you write it, and cite the line where it is set. A default that is overridden elsewhere (a settings file, a factory, an environment variable) is stated as the value that actually applies, with both lines cited. If you could not find where a default is set, write "default not checked".
        - Plain statements only. No marketing words, no filler.
        - Do not create, edit or delete any file.
        {answer_rule}
        """#

    static let patchTemplate = #"""
        You are updating the knowledge base for the repository in the current folder ({repo}). Some files changed since the knowledge base was written. You write no files. Your final answer is one JSON object that holds only the parts of the knowledge base that must change, in the shape described under "What to return".

        ## What the knowledge base is for

        A voice assistant answers spoken questions about this project from this knowledge base. It holds the 10,000 ft view and how the system works: the project's parts, how they connect, the main flows end to end, where state is kept, outside services and how the code picks between them, settings and their defaults, and background work. Detail is not the goal; the assistant sends lookups for detail.

        ## What changed

        Changed files since the last run (`git diff --stat`):

        ```
        {diff_stat}
        ```

        Added: {added}
        Modified: {modified}
        Deleted: {deleted}

        Files linked to the changed files in the code graph (one hop, strongest links first):
        {neighbours}

        Files that no current document cites (new, not yet described):
        {uncited}

        ## The current knowledge base

        ### Project overview (whole)

        {current_overview}

        ### Documents that cite a changed or linked file (whole)

        {affected_documents}

        ### Other documents (title and purpose only)

        {other_documents}

        ## How to work

        {budget}

        1. {read_how}
        2. Before you describe how something runs, read the body of the function that does it. Each step you write in `HOW IT WORKS`, in a flow, in `Outside world` and in `Background work` must cite a line you read. If you did not read the body, write "not checked".
        3. Decide which documents the change makes wrong or incomplete: a document is wrong only when a changed, added or deleted file touches something it states. Rewrite only those. A document you return replaces the current one whole, so return its full text, not a diff. Keep the parts of it that are still right, word for word. Do not return a document, or an overview section, only to improve its wording, add detail the change did not cause, fix something unrelated to the change, or update line numbers that moved: a citation whose line moved stays as it is.
        4. A new part that no document covers gets a new subsystem, or goes into the closest existing one. A subsystem or flow whose code is gone goes into `removed`.
        5. When you know what must change, stop and return the JSON answer. {stop_line}

        ## What to return

        One JSON object with exactly these keys: `overview`, `subsystems`, `flows`, `removed`, `l1`. Every key is required. Text values are Markdown inside JSON strings: escape double quotes, backslashes and newlines as JSON requires.

        - `overview`: an object with the keys `overview`, `where_state_lives`, `outside_world`, `configuration_and_defaults`, `background_work`. Each value is either `null` (the section stays as it is) or the new full body of that section, without its `##` heading. Set a section only when a changed, added or deleted file touches a fact that section states, or adds a fact of that section's kind (a new place state is kept, a new outside service, a new setting or default, new background work). Every other section is `null`. Most patches change one section or none; a small change that sets most sections is wrong. A section you set replaces the current one whole: copy its parts that are still right word for word and change only what the change made wrong.
        - `subsystems`: only the subsystems you rewrite or add. Each item has `slug` (keep the current slug for a rewrite; a new slug is lower case, `a-z`, `0-9` and `-`, at most 60 characters), `title`, and `markdown` without a `#` title line, with the headings `## PURPOSE`, `## HOW IT WORKS`, `## KEY PARTS`, `## STATE AND OUTSIDE CALLS`, `## USES / USED BY`, `## ENTRY POINTS`. An empty array when none change.
        - `flows`: only the flows you rewrite or add, each with `slug`, `title`, `markdown`: a trigger line, numbered steps with path:line, a `## Gates and conditions` section, a last line on what the flow produces. An empty array when none change.
        - `removed`: `{"subsystems": [...], "flows": [...]}`: slugs of current documents whose code is gone. Empty arrays when nothing is removed.
        - `l1`: `null`, unless the `overview` section or the list of subsystems changed; then the new project page the voice assistant reads first, about 600 words of plain prose.

        If the change does not make any document wrong, return every overview value `null`, empty arrays and `l1` `null`.

        ## Rules

        - Cite path:line for every claim about the code. Paths are relative to the repository root.
        - If you did not check something, write "not checked" rather than guess.
        - Check every stated default, threshold and condition in the source before you write it, and cite the line where it is set.
        - Plain statements only. No marketing words, no filler.
        - Do not create, edit or delete any file.
        {answer_rule}
        """#

    static let documentsTemplate = #"""
        You are writing the knowledge base for the document folder in the current folder ({repo}). It holds documents, not a code project. You write no files. Your final answer is one JSON object that holds the whole knowledge base, in the shape described under "What to return".

        ## What the knowledge base is for

        A voice assistant answers spoken questions about these documents from this knowledge base. It needs the 10,000 ft view of what the documents actually say: what the collection is, the topics it covers, what each topic's main documents propose, decide or explain and why, how the topics relate, and where each topic is written up. A knowledge base built from titles and headings is not enough: a heading tells you a section exists, not what it says. Fine detail beyond the big picture is not the goal; when a person asks for a specific detail, the assistant searches the documents directly.

        ## The documents

        The listing first names the documents that look central (linked from a README or index, linked from several documents, among the largest, or with a title word such as overview, guide or process). Then each row: path, size in KB, title (first heading, or the file name when the first heading is generic), then the document's `#` and `##` headings (at most 12).

        {listing}

        ## How to work

        {budget}

        1. Read the listing above. It is the map of the folder, not a source of facts about what the documents say.
        2. Read the README or index documents and the documents marked central.
        3. Group the documents into topics (at most 15). A topic is a subject a person would ask about, not a folder.
        4. Open the main document(s) of every topic. Reading only a Summary section or a grep excerpt does not count as opening a document. Use Read with line ranges. For a short document (under about 10 KB), read it whole. For a long one, read its opening and summary, then the key sections (motivation, the main design or decision, what it replaces or removes); use the headings in the listing to pick ranges. Read several documents in the same turn. Use your file search tool to find where a term or decision appears across documents.
        5. Note for yourself, for each main document, what it says in a few lines: what it proposes, decides or explains; the reasons it gives; what it replaces, removes or changes; the main names a person would use (APIs, options, terms). That is the big picture of the document, not every detail.
        6. Once every topic's main documents are open, return the JSON answer. {stop_line} If the budget runs short, keep reading the main documents of the topics you have not opened rather than reading more of the ones you have.

        ## What to return

        One JSON object with exactly these keys: `overview`, `subsystems`, `flows`, `removed`, `l1`. Every key is required. Text values are Markdown inside JSON strings: escape double quotes, backslashes and newlines as JSON requires.

        `overview` is an object with five keys. Each value is the body of one section, without its `##` heading (Canvas adds the headings). Every value is a non-empty string.
        1. `overview`, within about 1,000 words: what the collection is and who it is for; the topics, one line each saying what their documents say, each linking to its document (`[Name](subsystems/<slug>.md)`); how the topics relate; the documents a newcomer should read first, and why. Cite documents by path.
        2. `where_state_lives`, `outside_world`, `configuration_and_defaults`, `background_work`: these sections are for code projects. Write "none found (document folder)" unless the documents describe such things for a system they are about; then summarise what they say, citing the document path.

        `subsystems`: one item per topic. Each item has `slug` (lower case, `a-z`, `0-9` and `-`, at most 60 characters), `title`, and `markdown`: under about 800 words, without a `#` title line, with these headings:
        - `## PURPOSE`: one line on what the topic is.
        - `## WHAT IT COVERS`: what the documents say about it, from your reading: for each main document, what it proposes, decides or explains, the reasons it gives, and what it replaces or removes, in a few sentences with the names a person would use. Cite `path:line` or `path` § section for every claim.
        - `## KEY DOCUMENTS`: the main documents, each with its path, one line on what it holds, and either "read" (with the line ranges you read) or "not checked" (listing only).
        - `## RELATED TOPICS`: the other topics it connects to, and how.

        `flows`: optional. Use it only for processes the documents describe step by step (for example a review or release process); each item has `slug`, `title` and `markdown` with numbered steps that cite the document path. An empty array is fine.

        `removed`: `{"subsystems": [], "flows": []}`.

        `l1`: the page the voice assistant reads first, about 600 words of plain prose: what the collection is, its topics and the main thing each topic's documents say, how they relate, and the words a person is likely to use for them.

        ## Rules

        - Cite the document path and the section or line for every claim (`active/0001-name.md:40` or `guide.md` § Installation). Paths are relative to the folder root.
        - A claim about a document's content must come from a part of it you read. If you did not open any of a topic's documents, start its `## WHAT IT COVERS` with "not checked:" and describe only what the listing shows. Never present a guess as what a document says.
        - Plain statements only. No marketing words, no filler.
        - Do not create, edit or delete any file.
        {answer_rule}
        """#

    public static let schema = #"""
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["overview", "subsystems", "flows", "removed", "l1"],
          "properties": {
            "overview": {
              "type": "object",
              "additionalProperties": false,
              "required": ["overview", "where_state_lives", "outside_world", "configuration_and_defaults", "background_work"],
              "properties": {
                "overview": {"type": ["string", "null"]},
                "where_state_lives": {"type": ["string", "null"]},
                "outside_world": {"type": ["string", "null"]},
                "configuration_and_defaults": {"type": ["string", "null"]},
                "background_work": {"type": ["string", "null"]}
              }
            },
            "subsystems": {
              "type": "array",
              "items": {
                "type": "object",
                "additionalProperties": false,
                "required": ["slug", "title", "markdown"],
                "properties": {
                  "slug": {"type": "string"},
                  "title": {"type": "string"},
                  "markdown": {"type": "string"}
                }
              }
            },
            "flows": {
              "type": "array",
              "items": {
                "type": "object",
                "additionalProperties": false,
                "required": ["slug", "title", "markdown"],
                "properties": {
                  "slug": {"type": "string"},
                  "title": {"type": "string"},
                  "markdown": {"type": "string"}
                }
              }
            },
            "removed": {
              "type": "object",
              "additionalProperties": false,
              "required": ["subsystems", "flows"],
              "properties": {
                "subsystems": {"type": "array", "items": {"type": "string"}},
                "flows": {"type": "array", "items": {"type": "string"}}
              }
            },
            "l1": {"type": ["string", "null"]}
          }
        }
        """#

    static let readHowCode = #"""
        Read the changed code first. {graph_how} Useful commands: `graph file <path> [<path> ...]` (definitions, imports, importers), `graph callers <name>`, `graph callees <name>`, `graph def <name> [...]`, `graph grep <regex> [folder-or-file] [-i] [-C N]`, `graph brief <folder>`. {graph_quoting} Then read the changed ranges with your file-read tool. For a deleted file, check who referred to it.
        """#

    static let readHowDocuments = #"""
        Read the changed documents first, with your file-read tool. There is no code graph in this folder. For a deleted document, check which current documents referred to it.
        """#

    static let graphHowBash = #"""
        Run `graph` as a shell command, one `graph` command per call, with no pipes, `;`, redirections or other programs; the shell is only for `graph`. Never run `grep`, `cat`, `sed`, `ls` or `find` in the shell; use your file-read and file-search tools instead.
        """#

    static let graphHowCodex = #"""
        Run `graph` as a shell command, one `graph` command per call, with no pipes or `;`. Read files with `sed -n '<from>,<to>p' <file>` on the range you need, and search files that the graph does not index with `rg`. Do not run anything that writes or changes files.
        """#

    static let graphHowPi = #"""
        Call the `graph` tool; its `args` are the words after `graph`, for example `{"args": ["brief", "src"]}` or `{"args": ["grep", "loadFileURL|WKWebView\\(", "Sources", "-C", "3"]}`. The commands below are written as `graph <words>`.
        """#

    static let quotingBash = #"""
        Put a regex or a path that holds spaces, brackets or parentheses in single quotes, as `graph` prints it: `graph file 'src/app/[id]/(main)/page.tsx'`, `graph grep 'loadFileURL|WKWebView\(' Sources -C 3`.
        """#

    static let quotingPi = #"""
        Pass each path or regex as one item of `args`, without shell quotes.
        """#

    static let repairTemplate = #"""
        The JSON answer below is broken: it does not parse or does not match the schema.

        Errors:
        {errors}

        The JSON schema it must match:

        ```json
        {schema}
        ```

        The broken answer:

        {broken}

        Return the corrected JSON object only: no text before or after it and no code fence. Keep every piece of content; fix only the structure (escaping, missing or extra keys, wrong types, empty required values). Use no tools.
        """#

}
