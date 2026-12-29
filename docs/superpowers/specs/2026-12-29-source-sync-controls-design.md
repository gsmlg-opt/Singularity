# Source sync controls

Use the source detail page to inspect progress and the local archive. A normal collection resumes an interrupted cycle. A backfill requests all pages the configured source currently exposes, without conditional validators. It cannot recover entries that have already disappeared upstream. Replacing an unfinished cycle requires confirmation. Hide these controls for collectors without page support.

Link both source and global run tables to the same run detail page. Show mode, transfer counts, duplicates, conditional responses and a bounded table of page checksums. Exclude response bodies, cursors, validators and private feed URLs. Replay uses the selected run and source from server state and needs confirmation. Offer it only on the latest successful archive for the current source configuration. The collection context checks eligibility again, including source configuration and outstanding work. Replay cannot remove items absent from an older snapshot.

The view refreshes on collection broadcasts. Preserve the active change filter and pagination during updates.
