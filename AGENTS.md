# AGENTS.md

Guidance for coding agents working in this repository. `CLAUDE.md` is a link
to this file. [README.md](README.md) explains what each stack does and how
the runner runs it; read it before changing anything.

## What this is

The public compose stacks of the runner, an OVH VPS outside the LAN that runs
Forgejo's CI jobs: one directory each (`forgejo-runner`), deployed by
infra-ansible's stacks role
([PatrickH298/infra-ansible](https://github.com/PatrickH298/infra-ansible),
`roles/stacks/`) from the runner's inventory, each entry naming its directory
with `path`.

## Rules that must not break

- **This repository is public.** No secrets, no `.env`, no per-host files in
  git. `.gitignore` covers the paths the inventory places; keep it that way.
  Secrets are files infra-ansible writes from infra-private's vault. Never
  name a private stack, repository or dataset from Nexus here (files,
  examples, tests, comments, commit messages, pull request text): use
  generic names (`myapp`, `example`).
- **The registration stays out of git.** `forgejo-runner/config.yaml` has no
  `server.connections`: a connection there needs the runner's UUID inline,
  and the UUID is part of the secret. The runner reads its registration from
  `/run/secrets/runner.json` (`runner.file`). `ci/check-compose.sh` refuses
  a connection in `config.yaml`.
- **Uid 24182 is forgejo-runner's**, reserved on the runner: it owns the
  registration. It appears in `forgejo-runner/compose.yaml` (`user:` and the
  tmpfs), in the runner's inventory (the registration's owner) and in the
  smoke test: change them together, or not at all.
- **A job is root on the runner** (it has the host's Docker socket). Nothing
  here may widen who can run jobs: the runner is registered for one user,
  workflows may mount no volume (`valid_volumes: []`), and jobs are not
  privileged. README.md, "Who can run jobs here".
- **The cleanup removes images.** forgejo-runner's `cleanup` service removes
  every image no container uses, but the jobs' images that `config.yaml`
  names. `SCOPE` is the smoke test's alone (`ci/compose.test.yaml`): it keeps
  the test from removing a developer's images. `ci/check-compose.sh` refuses
  it in `compose.yaml`.
- **No image update merges itself** (`renovate.json`), the jobs' image
  included: a runner that cannot run jobs stops CI everywhere. Only CI
  tooling does.
- **infra-ansible's compose rules** ("Compose Stacks for infra-ansible"; CI
  checks them in `ci/check-compose.sh`): no top-level `name:`, no
  `container_name`, no `build:`, images pinned as `tag@sha256:digest`, a
  health check on every long-running service (or the image's own, listed in
  the script), `restart: unless-stopped`, a stop well within 120 s, no
  anonymous volumes (an image's `VOLUME` included: a tmpfs), secrets as
  files. And the hardening: read-only root filesystems, `cap_drop: [ALL]`,
  `no-new-privileges`, a uid other than root; the Docker socket only in the
  services `ci/check-compose.sh` lists.

## Changing things

- A new stack: README.md, "Adding a stack".
- A new behaviour: a check in `ci/smoke-test.sh` that would fail without it.
- Image versions: Renovate keeps them current. Bump by hand only with tag and
  digest together.
- Docs: plain sentences that say why, not just what. Keep README.md, the
  comments in the compose files and `config.yaml`, and infra-ansible's
  inventory entry consistent.

## Testing

Lint, with the pinned tools:

```bash
python3 -m venv /tmp/lint && /tmp/lint/bin/pip install --require-hashes -r ci/requirements.txt
```

```bash
PATH=/tmp/lint/bin:$PATH sh -c 'yamllint --strict . && shellcheck ci/*.sh forgejo-runner/*.sh && actionlint && zizmor --persona regular .github/workflows'
```

Static compose checks (seconds, starts nothing):

```bash
ci/check-compose.sh
```

End to end, with Docker (deploys the runner as infra-ansible does, with a
Forgejo of its own, runs a job, and removes everything afterwards):

```bash
ci/smoke-test.sh
```

CI runs all three as the required checks `Lint`, `Compose config` and
`Smoke test` (`.github/rulesets/main.json`); keep those job names.
