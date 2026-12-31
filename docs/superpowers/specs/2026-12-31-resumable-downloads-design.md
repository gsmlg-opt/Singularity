# Resumable range downloads

The English Wikipedia snapshot remains one immutable object. Split it locally
into 128 MiB byte ranges and run up to four concurrent requests. Group adjacent missing parts
into long HTTP responses to share one signed URL. Renew the address for new
requests after 50 seconds or on a storage authorization failure. Preserve the existing spacing between request
starts and the existing authentication, address pinning and redirect boundary.
No signed URLs or credentials belong in download metadata.

Singularity.Download owns scheduling, retries, aggregate bandwidth, disk
preflight, one positional file writer and durable checkpoints. A transport
receives inclusive offsets and a backpressured sink. Before delivering bytes it
checks the response identity and exact interval. Only the coordinator may
commit a range. Sync data before replacing metadata. Recheck hashes on restart
and migrate matching legacy contiguous partial files. A changed object cannot
inherit ranges. Rename the staging file only after all bytes are accounted for.
The existing gzip, tar and inventory checks still gate encyclopedia publication.

The source owns durable control and sampled progress in PostgreSQL. The
downloader consults it even during stalls. Pausing keeps checkpoints and
suppresses scheduling, resuming schedules an immediate attempt, and cancellation
discards incomplete files without touching the published encyclopedia. Keep
notifications separate from run events. A long network transfer must not hold
an open database transaction. Reuse the snapshot lock for cache ownership.
