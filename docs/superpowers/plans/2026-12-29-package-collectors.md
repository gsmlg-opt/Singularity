# Public package subscriptions

Create one source per package. Enter a public name or module path and choose an interval. The default is six hours. Each registry has its own rate-limited queue. Only the fixed public registry receives the request. Do not submit private names or private Go module paths.

| Source | Example | Metadata collected |
| --- | --- | --- |
| Hex | `plug` | Package and selected stable release requirements, falling back to the latest release |
| npm | `@types/node` | Registry metadata, latest tag, normal, peer and optional dependencies |
| PyPI | `sampleproject` | Normalized project name, release metadata when available, Requires-Dist markers |
| crates.io | `itoa` | Crate, default version and that version's dependencies |
| Go module | `rsc.io/quote` | Go proxy latest version, list of tags and selected go.mod require directives |
| pub.dev | `path` | Dart package, latest pubspec, dependencies and SDK references |

A subscription yields one searchable package entry keyed by registry and canonical package name. Multiple subscriptions to that identity share the entry. Registry pages remain separate in the source archive. Each metadata request is limited to 16 MiB. Oversized or invalid responses fail without replacing the previous package. Multi-page sources commit the entry only after the last successful page. A resumed sync can therefore skip already completed discovery requests.

The searchable projection keeps the selected version plus version history up to 128 versions or a 3 KiB budget, and up to 200 dependency names. Counts and truncation flags cover the valid names returned by the registry. Read dependencies as published constraints for the selected version, without transitive resolution or installation. Go replacement directives are never followed. No tarballs, modules, package scripts or external documentation pages are downloaded. HTTP links in metadata are informational.

Verify with the offline collector tests and package sync integration test. The example data are reduced from [Hex](https://hex.pm/api/packages/plug), [crates.io](https://crates.io/api/v1/crates/itoa), [pub.dev](https://pub.dev/api/packages/path), [npm registry examples](https://github.com/npm/registry/blob/main/docs/responses/package-metadata.md), [PyPI JSON API examples](https://docs.pypi.org/api/json/) and [the Go quote example](https://github.com/rsc/quote/blob/v1.5.2/go.mod). Synthetic variations cover broken releases, conditional HTTP responses, rate limits, unknown fields and duplicate observations.
