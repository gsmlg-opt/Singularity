# Managed machine credentials

1. Add isolated token and bounded event tables. Keep both out of application snapshots.
2. Accept managed credentials only when explicitly enabled. Preserve the deployment bearer, fail closed and log authorization outcomes without user input.
3. In System → Agent access, show environment status, issue a token once, rotate or revoke it using its generation and inspect recent events.
4. Test disabled mode, origin and duplicate header rejection, stale actions, revocation, managed and deployment credentials, event privacy and bounded retention.
