# Operations plan

1. Extend the system facade with job actions, bounded results and storage metrics.
2. Stream integrity checks under fixed data subdirectories. Quarantine selected orphans after explicit confirmation.
3. Verify backup table and asset checksums offline. Record recovery outcomes and refuse occupied restore targets.
4. Exercise duplicate clicks, damaged snapshots, stale scan results and private fields in LiveView and PostgreSQL.
