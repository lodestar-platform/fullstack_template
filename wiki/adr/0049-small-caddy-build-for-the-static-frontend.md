# ADR-0049: Our own small Caddy build serves the static frontend and its CSP header

## Status

Accepted.

## Date

2026-12-19

## Context

The template gets a second frontend, a static Astro site ([ADR-0009](./0009-retire-nginx-one-routes-list.md) rules out nginx). Something
has to serve its files with the same response headers as Next.js, from an image without a shell or a package manager,
with a read-only root file system and no outgoing connection.

Two things make this harder than it looks:

- **A rolling update.** A browser that holds the new page can ask an old Pod for a new asset. If that 404 may be cached
  for a year, as a hashed asset may, the page stays broken for this visitor.
- **The Content-Security-Policy.** A static page has no per-request nonce, so every inline block needs its hash in the
  header. Astro's own CSP support writes a `<meta>` tag, which can't hold `frame-ancestors` or a report address.

Two servers were run in `distroless/static` as the chart would run them, with 48 checks each (2026-12-19):

| | static-web-server 2.44.4 | Caddy 2.11.9 |
|---|---|---|
| 404 of a missing hashed asset | cached for a year: header rules know no status before 3.0 (beta) | `no-store` |
| Other spellings of a path | every answer has the headers; `//items` redirects to `//items/`, which a browser reads as a host name | every answer has the headers, except 400 for a malformed `%`, which Go's parser sends before any configuration applies |
| SIGTERM during a download | finishes it | finishes it |
| Memory at rest | 14 MiB | 13 MiB |
| Size of the binary | 8 MB | 51 MB |
| What our scanner and SBOM see in it | nothing: the binary carries no dependency list | all 149 Go modules |
| The release binary at our gate (high, with a fix) | passes, but unseen | refused: built with an older Go and older modules |

## Decision

- **Caddy, built by us.** `Dockerfile.frontend-astro` compiles it from a `go.mod` and `go.sum` in this repository, with
  the file server, headers, rewrite, precompressed files and logging only. The proxy and PHP modules are not in the
  binary, so this server cannot proxy. It passes the same checks as the release binary, and the scan finds nothing that
  has a fix.
- **The configuration is JSON, written by the site's build.** The build reads the finished pages, takes the hash of every
  inline block from a named list, and writes the CSP into the server's configuration. A block that isn't in the list, or
  a listed block that no page uses, fails the build.
- **Two cache rules:** a year and `immutable` for hashed assets that exist, `no-cache` for pages, `no-store` for errors.
- **The image carries a pruned lockfile,** with only the npm packages that end up in the pages, so the SBOM and the scan
  see them.

## Consequences

- Good: a missing asset is never cached, and a reload repairs the page after a rolling update.
- Good: a fixed Go module reaches the image through Renovate, without waiting for a Caddy release.
- Good: the SBOM lists what is in the image: the Go modules of the server and the npm packages of the pages.
- Bad: the image is about 45 MB larger than with static-web-server, and it needs a Go build stage (about 30 seconds
  of compiling).
- Bad: Caddy's TLS code stays in the binary although the server speaks plain HTTP, with one high finding in `go-jose` v3
  that has no fix yet. The gate reports it once a fix exists.
- Bad: we build the server, so we lose the project's own signature. `go.sum` and Go's checksum database take its place.
- Bad: the 400 for a malformed path has none of our headers. It is 15 bytes of plain text with nothing of the site in
  it; the header test names it as the only exception.

## Alternatives considered

- static-web-server 2: rejected, because of the cached 404 and because our scanner can't see into it. Worth another look
  when version 3 is stable: it can limit a header rule to a status.
- Caddy's release binary: rejected, our own image gate refuses it whenever Go or a module has a fix that Caddy hasn't
  shipped yet.
- Astro's CSP `<meta>` tag: rejected, it can't hold `frame-ancestors`, and it would be a second source for one header
  ([ADR-0010](./0010-one-source-per-security-header.md)).

## Links

- static-web-server/static-web-server#756 and #758
