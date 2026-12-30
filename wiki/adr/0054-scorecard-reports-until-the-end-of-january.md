# ADR-0054: Scorecard reports on main until the end of January 2027

## Status

Accepted.

## Date

2026-12-30

## Context

With the profile `production` the shared CI blocks main when OpenSSF Scorecard gives less than 10 for
`Vulnerabilities`. Two advisories came out at the end of December 2026, and both count there:

- **`GHSA-fjhj-hvgg-j937`** (`otlptrace`, in the Astro frontend's server) has no fixed version. The server starts this
  package only when it is set to send metrics or traces, and its configuration sets neither.
- **`GHSA-p9q2-3w37-w9wr`** (`minimatch`, only in the code checking tools) has a fixed version, which waits for the
  seven days every update waits here.

OSV-Scanner reads the exceptions in [`infra/security/config.yaml`](../../infra/security/config.yaml). Scorecard does
not. So main stays red, and with it every deploy and every release, for as long as nobody publishes a fix.

## Decision

[`.github/gate-overrides.yaml`](../../.github/gate-overrides.yaml) sets the gate `scorecard` to `advisory` in the
context `main`. It ends by itself on 2027-01-31, the first day it no longer holds. It is removed earlier, together with
the exception, when `otlptrace` has a fixed version and is updated.

## Consequences

- Good: main can deploy and release again, and other security fixes reach the environments.
- Bad: until then nothing of Scorecard blocks main, also not a lower total or a drop in `Token-Permissions`,
  `Dangerous-Workflow` or `Binary-Artifacts`. The result is still in each run's summary: read it after each merge.
- What still blocks: the dependency review of a pull request that brings a package with a high advisory, and the
  vulnerability scan of every finished image. OSV-Scanner reports, as before.

## Alternatives considered

- **Wait for a fix.** Nobody can say when it comes, and no other fix could be released before it.
- **Lower the limit for `Vulnerabilities`.** It is a limit of the shared CI for every repository, and it would not end by
  itself.
- **Take the package out.** It comes with the core of the web server (Caddy), not with a module this build chose.

## Links

- [`.github/gate-overrides.yaml`](../../.github/gate-overrides.yaml)
- [`infra/security/config.yaml`](../../infra/security/config.yaml)
