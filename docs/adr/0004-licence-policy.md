# ADR 0004: Licence policy

- Status: Accepted
- Date: 2026-11-06

## Context

The project is fully open source under Apache 2.0. It ships configuration,
SQL, a Collector build manifest, dashboards, alert rules and possibly small
amounts of Go; it also runs third-party services in its labs.

## Decision

1. Everything in this repository is Apache-2.0 (`LICENSE`), documentation
   included.
2. What the project ships or builds (Collector distribution, any Go code and
   its dependency closure) contains no GPL or AGPL components. Permissive
   licences (Apache-2.0, MIT, BSD, ISC, PostgreSQL, UPL) are allowed; anything
   else needs a recorded decision.
3. Services the lab and the reference backend run as separate, unmodified
   processes may be under other OSI licences. Grafana OSS (AGPL-3.0) is
   accepted on that basis. Source-available licences (SSPL, BSL, Elastic) are
   not used.
4. SQL or configuration copied from another project keeps its origin: the
   source file, the upstream licence and the commit are recorded next to it,
   and the upstream licence must be compatible with Apache 2.0. Ideas and
   designs are reimplemented rather than copied when the licence is unclear.
   The owner's own unpublished code needs only a statement of its origin.
5. Every dependency of what the project ships or builds is listed in a table
   in the repository, `licences.toml`, from the first such dependency on.
   There is none yet. An entry has the package name, the SPDX licence, where
   the licence was read (a URL at a tag, or package metadata with its
   version) and the date; native libraries bundled in a binary package have
   their own entries. The first such dependency comes with a CI check that
   compares the table with the lock file and fails on a dependency without an entry, an entry without a dependency, a licence that
   disagrees with the package metadata, an unverified source, and a licence
   this ADR does not allow. Development tools (`mise.toml`) and workflow
   actions are not shipped; Renovate keeps them current.

## Consequences

- Before a query pack borrows SQL from pg_exporter, pgMonitor, sql_exporter,
  postgres_exporter or Oracle's exporter, that project's licence is read from
  its `LICENSE` file, not assumed.
- A licence protects the code, not the name; the project name is checked
  separately before any public release.
