# Passage search verification

1. Apply the migration to existing item records. Confirm that no user content or links are dropped and that rollback restores the previous embedding key.
2. Test Unicode boundaries, paragraph offsets, a late semantic hit, archived locations, replay after edits, overlapping terms and custom dictionary synonyms.
3. Check that many passages yield one result, exact matches stay pinned across pages, invalid reranker output preserves rank and lexical requests make no outgoing calls.
4. Run the standard suite without pgvector, then the optional PostgreSQL integration suite with PGVECTOR_TEST=1. Validate an installed release against a separate restore target and a local model fixture.
