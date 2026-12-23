# 3. Release each built image once, only when it changed

Status: Accepted (2026-10); how "differs" is decided is superseded by [0013](0013-release-identity-from-store-paths.md)

## Context

The image is published as `ghcr.io/lhns/ceph-nix:v<ver>-<n>`. `dockerTools` output is reproducible, so unchanged
inputs yield an unchanged digest. Consumers pin digests and must not see tags move.

## Decision

A release tag `v<ver>-<n>` is pushed only when the built image differs from the newest `v<ver>-*` release. [Clarified when implemented: "differs" is decided by the image config digest (it holds the layer content hashes, not how a registry compresses them), computed without the `org.opencontainers.image.revision` label, which changes with every commit; the manifest digest is not compared.] Tags
are never overwritten. Each GitHub release records the image digest (manifest and config) and the `flake.lock` revisions.

## Consequences

- Scheduled bumps are cheap: no change in digest, no release.
- A rebuild with a new nixpkgs (e.g. a security fix) gets the next `<n>`.
- Two tracks are released: `v20.2.4-<n>` (Tentacle) and `v21.2.0-<n>` (Umbrella). Tentacle lets a cephadm
  cluster on upstream 20.2.4 switch to our image at the same version (`ceph orch upgrade`), then upgrade to
  Umbrella. Both must pass the same parity and functional tests before release.

## Amendment (2026-12): no "skip ci" marker in branch commits

The release gate counts only push runs of `ceph` and `vm-tests` on main. A squash merge keeps the branch's commit
messages in its body, and GitHub skips push workflows when the pushed commit's message contains such a marker
anywhere, so one branch commit with it left main without push runs (#83) and the release had to wait for another
merge. Keep the marker out of branch commits, or give the squash commit a clean body.

## Amendment (2026-11)

Tentacle follows upstream's patch releases before anything is published: the first release is `v20.2.5-<n>`, and the
migration starts from upstream 20.2.5. The source is overridden until nixpkgs reaches that version.

## Amendment (2026-12): Umbrella follows upstream's point releases

Umbrella moves to upstream's newest 21.2.x as Tentacle follows 20.2.x: 21.2.2 (2026-12) after 21.2.0, so its
releases continue as `v21.2.2-<n>` from `-1`. The move drops the carried patches the release contains and keeps the
rest (ADR 0015); the upstream pin of `tests/upstream-images.json` (parity, CPU control, migration control) moves with
it. Existing `v21.2.0-<n>` tags stay.
