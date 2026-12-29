# Content location implementation

1. Test per-page PDF matching, physical page gaps, grapheme counts and conservative fallback with a real Xberg fixture.
2. Capture chapter labels in the existing bounded EPUB spine reader and offsets in the joined text.
3. Persist locations atomically with successful book or uploaded PDF text extraction. Keep projections small and expose idempotent backfill through the knowledge context.
4. Exercise extraction, reprocessing and failure preservation with the existing Styx workers.
