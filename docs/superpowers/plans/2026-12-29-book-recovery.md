# Book recovery

1. Separate book storage from the Knowledge facade. Stage publication and serialize it with reconciliation.
2. Add unique retries for transient failures, re-import and a user-triggered recovery action.
3. Test missing originals, interrupted jobs, staging rollback and age-gated orphan cleanup.
