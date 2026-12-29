# Managed embedding profiles

1. Validate trusted provider configuration and preserve the original endpoint's namespace.
2. Keep saved profiles and active selection in one transactional setting. Enqueue a unique backfill on activation or explicit rebuild.
3. Add a Duskmoon settings page with profile management, a fixed-text connection test, progress and pause.
4. Test authorization boundaries, model changes, stale configuration, vector isolation and LiveView actions using local HTTP fixtures.
