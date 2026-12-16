# Research method: why

Use this method to learn why the code is the way it is.
Code shows what the system does. The reason is usually in a commit, a ticket, a document or a meeting.

## Steps

1. Build a code anchor first.
   1. Run blame on the lines in question. Record the commits.
   2. Read the commit log for those files. Record each commit message.
   3. Find the pull request number for each commit. Read each pull request body.
2. Search each source that is available. Use the names, the commits and the pull request numbers from the anchor as search terms.
   1. Git history and the Entire checkpoint for each commit. A checkpoint holds the prompt and the decisions of the session that wrote the code.
   2. The issue tracker, for example Linear. Read the ticket and its comments.
   3. Documents, for example Notion and Google Drive.
   4. Meetings, for example Granola notes and transcripts.
   5. Analytics, for example PostHog and Mixpanel, when the reason is about how people use the product.
   6. Logs and error reports, when the reason is a failure.
3. Record each search, including a search that found nothing. Write the source, the terms and the result.
4. Label each claim with one level:
   1. Direct. A source says it in words.
   2. Supported. Two or more sources agree, but none says it in words.
   3. Inferred. You reason from the code or the history. No source says it.
   4. Unknown. You found nothing.
5. List the competing explanations. For each one, say which evidence supports it and which evidence is against it.
6. Choose the explanation that the evidence supports best. Say how sure you are and why.
7. When the question comes before a change, end with four lists:
   1. Preserve. What the change must keep, and why.
   2. Change. What the change can safely alter.
   3. Avoid. What earlier work tried and stopped, and why.
   4. Risk. What can break if the reason is wrong.

## Output

1. The code anchor: the commits and the pull requests.
2. The answer, with a level on each claim.
3. The searches, including empty ones.
4. The competing explanations.
5. Preserve, Change, Avoid and Risk, when they apply.

When the skill has a contract, put each source in `sources` with what it says. Use the answer for `background`.
