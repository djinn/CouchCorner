# ADR 0020: Three images, built by the repository, published on tags

- Status: accepted
- Date: 2026-03-06
- Author: Supreet Sethi <supreet.sethi@gmail.com>
- Layer: L13 (packaging)

## Context

The deployment guide says a deployment is two things: this release and a PostgreSQL database.
Telling an operator that, and then asking them to install an Erlang toolchain, clone a
repository, run `mix deps.get` and tune PostgreSQL from a document, is not the same as shipping
the two things.

By the time this was written there was one Dockerfile: the gateway. It built and ran, and the
guide's §8.7 showed a container answering a client. Three gaps remained.

The database was the operator's problem. `deployment/postgres/99-couchcorner.conf` is sized for
an 8 GB host (`shared_buffers=2GB`, `max_connections=300`), which is right for a VM and wrong for
a container that might be given 2 GB — PostgreSQL refuses to start rather than silently ignore an
allocation it cannot get. A stock `postgres:17` container, meanwhile, has `max_connections=100`
and `synchronous_commit=on` but none of the other settings the gateway's failure modes want.

Evaluating the thing required a PostgreSQL, a role, a database, an image build and an environment
file before the first `GET /pools`. That is a fine afternoon and a bad first five minutes.

And nothing built the images at all. A Dockerfile in a repository is a claim that it works today.
Nothing detected the day it stopped.

## Decisions

### 1. Three images, one per deployment shape

`couchcorner` (the gateway) is the production shape: your database is elsewhere. `couchcorner-postgres`
is for operators who want to run the database themselves without hand-tuning. `couchcorner-allinone`
runs both in one container for evaluation.

They are separate rather than one image with modes because the gateway image is the one that has
to be minimal — no compiler, no client libraries, an unprivileged user — and the database image is
the one that has to be someone else's carefully maintained base. Fusing them would put a `postgres`
user and an `initdb` into every production gateway.

### 2. The container tuning file is separate from the host one

`00-couchcorner-container.conf` (200 connections, 256 MB shared buffers) is baked into the images;
`99-couchcorner.conf` (300 connections, 2 GB) stays the host recipe and ships inside the database
image as a sample. A tuning file that refuses to start on a small container is worse than no
tuning file, because the failure looks like a broken image.

The container file is a starting point, not a tuned system, and says so: `include_dir` means
`-c shared_buffers=2GB` at run time overrides it without rebuilding.

### 3. The all-in-one is for evaluation, and the entrypoint says so by behaving

Two server processes in one container is a deployment anti-pattern; it is also the shortest path
from `podman run` to a working cluster, which is what an evaluation image is for. So it exists,
it is documented as evaluation-only in the same paragraph that describes it, and its entrypoint
takes the trouble to be well-behaved anyway: PostgreSQL starts first and `pg_isready` is waited
on, `DATABASE_URL` is derived rather than typed twice, and `SIGTERM` stops the gateway and then
PostgreSQL with a fast shutdown so `podman stop` exits `0` instead of reporting `130`.

That last one is not cosmetic. A container that logs an error and exits non-zero on a normal stop
teaches operators to ignore its exit code, which is where real failures hide.

### 4. Every image is smoke-tested, and "green" means "served a client"

The workflow does not stop at a successful build. Each image is started and four things are
asserted in order: the gateway's own health probe, a KV write and read over the binary protocol
(byte-exact), a SQL++ projection of the same document, and an authenticated management read. A
build that produces an image which cannot authenticate is the failure mode worth catching, and
only a client can catch it.

The same script (`deployment/docker/smoke-test.sh`) is what a human runs; CI does not get its own
private definition of "works".

### 5. Publish from `main` and from tags; never from a pull request

`main` publishes `0.13.x`, `sha-<12>`, `main` and `latest`. A `v*` tag publishes the version, the
SHA and the tag name, on `linux/amd64` and `linux/arm64`. A pull request builds and smoke-tests
everything and publishes nothing — a fork's token could not push anyway, and an image in a public
registry is a promise that outlives the pull request that produced it.

The version in the tag comes from `@version` in `mix.exs`, so the image and the release cannot
disagree without someone editing two files in one commit.

Arm64 is deliberately not on every push. Emulated BEAM builds are slow, and the common path —
review a pull request, merge it — should not pay for a platform that only matters at release time.

### 6. `--format docker`, because `HEALTHCHECK` is the point

`podman build` defaults to the OCI image format, which has nowhere to put `HEALTHCHECK`; the
instruction is dropped with a warning. An image whose health check silently vanished is worse than
an image that never had one, because the orchestration that depends on it now has nothing to
observe and no error to report. Every build in the workflow passes `--format docker`, and the
result is checked (`podman inspect … {{.Config.Healthcheck.Test}}`).

### 7. Credentials: `GITHUB_TOKEN` and nothing else

No Docker Hub account, no long-lived registry secret. GHCR accepts the workflow token with
`packages: write`, and the token is scoped to the repository that produced the image.

### 8. The workflow is executed before it is trusted

A 300-line YAML file with shell in it is a program, and this one shipped broken in its first
draft: it passed the tags as one comma-joined string to `podman build`, and its smoke-test steps
depended on a `CC_MULTI` value that only existed because an earlier step had written it to
`GITHUB_ENV`. Both were found by running the file's own `run:` blocks locally with `${{ … }}`
interpolated and `pull_request` as the event — no registry, no push, the real commands.

What that does not cover is stated rather than implied: the `podman push` and
`podman manifest push` legs, and the arm64 leg, have not run. They are recorded as unexercised in
§8.10 rather than described as working.

## Consequences

- The two things a deployment needs are now two `podman run` commands, and the evaluation path is
  one.
- Four images' worth of build time exists in CI (gateway, PostgreSQL, all-in-one, plus a
  host-platform rebuild when a manifest list is produced). Layer cache makes the repeat builds
  short; the first one is not.
- The images are a second place where the release's runtime contract is expressed. When the
  health endpoint or the seeding variables change, `deployment/docker/` changes with them — the
  smoke test is what notices if that is forgotten.
- An operator on RDS, RHEL or Ubuntu still installs from a release tarball and a systemd unit;
  nothing here replaces §3–§5. It only removes the requirement to build to try.
