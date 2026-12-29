# Linked items and text history

A typed knowledge item can reference any other item. Store directed edges once, display both links and backlinks and retain both endpoints as curated knowledge. Removing a link does not revoke that retention. Deleting a source has no effect on the edge. Self-links are invalid.

Keep immutable snapshots of the previous title, summary, body, instructions, README and bibliographic author/ISBN when any of these change. Rank, timestamps, label edits and operational fields do not copy text. Versioning starts with the migration, not retroactively. History lives as long as its item. Restoring text uses an expected revision, makes a new revision and keeps the source, original bytes, cover, labels and relationships. Upstream refreshes may subsequently update automatic fields. Expose revision-pinned reads to agents.
