# runner-pub

The runner's public compose stacks, one directory each. The runner is an OVH
VPS outside the LAN that runs Forgejo's CI jobs, so code from a workflow never
runs at home. infra-ansible deploys these stacks on it from its inventory
(`inventory/host_vars/runner.yml` in
[PatrickH298/infra-ansible](https://github.com/PatrickH298/infra-ansible)).

| Stack | What | Reached at |
| --- | --- | --- |
| [`forgejo-runner`](forgejo-runner/compose.yaml) | [Forgejo's runner](https://code.forgejo.org/forgejo/runner): takes CI jobs from Forgejo at `forgejo.holderhub.net` and runs each in a new container. Removes old images once a day | Nothing: it connects out to Forgejo, and nothing connects to it |

## How the runner runs these stacks

Each stack's entry in the inventory names this repository, a ref (`main`) and
the stack's directory (`path`). On every deployment, Pi copies that directory
to `/opt/stacks/<stack>` on the runner, writes `.env`, places the files the
entry lists, and runs `docker compose up --detach --wait` there under the
stack's name as its Compose project. infra-ansible's `roles/stacks/README.md`
explains every key, and the daily run's steps.

So, for every stack here:

- **The directory is rebuilt from git** on every deployment. Nothing on the
  runner is backed up (`backup_method: none`): a broken runner is
  reinstalled, never restored. Keep no state that matters.
- **The stack's name is its Compose project's name.**
- **No secrets here, and no `.env`.** Secrets come from infra-private's vault
  as files on the runner; `.gitignore` covers the paths the inventory places.
- **A merged change reaches the runner** at the next daily run (05:00
  America/New_York), or at once with `infra-run sync runner` on Pi.

### forgejo-runner

- **Its registration** is private: Forgejo's address, the runner's UUID and
  its token. infra-ansible writes it from the vault to
  `/srv/secrets/forgejo-runner/runner.json`, and the stack reads it through
  `forgejo-runner/secrets/runner.json`, a link the inventory places
  ([`forgejo-runner/secrets/README.md`](forgejo-runner/secrets/README.md)).
  The rest of the configuration is
  [`forgejo-runner/config.yaml`](forgejo-runner/config.yaml).
- **Uid 24182** is reserved for it: the runner runs as 24182:24182, and only
  that uid can read the registration (mode 0400). No account or other
  container on the runner may use 24182.
- **Jobs** ask for the label `ubuntu-24.04` (`runs-on: ubuntu-24.04`), the
  name of GitHub's runner, so a workflow runs unchanged on both. Each runs in
  a new container of catthehacker's act image: Ubuntu 24.04 with Node, for
  JavaScript actions, and the Docker CLI with buildx. Two run at once; one
  still running after an hour is stopped. There is no cache for
  `actions/cache`.
- **Jobs use the host's Docker**, through its socket, to build and push
  images. A job sees only its own container's files, so `docker build .`
  works, but `docker run -v "$PWD":…` mounts a path on the host instead.
- **Health:** the daemon exits if, at start, it cannot read its
  configuration, reach Docker or declare itself to Forgejo, and Docker starts
  it again. Its health check finds it running. Forgejo shows whether it is
  still connected: Settings, then Actions, then Runners.
- **Old images go once a day**, so they do not fill the disk. The stack's
  second service, `cleanup`
  ([`forgejo-runner/image-cleanup.sh`](forgejo-runner/image-cleanup.sh)),
  removes every image no container uses: the runner's and the jobs' images
  from before an update, and whatever jobs pulled or built. It keeps the
  jobs' images that `config.yaml` names, so the next job need not pull them
  again. It waits while a job runs, since a job's new image may be in no
  container yet. Its first pass is at start; its log lists what it removed.
  It has the Docker socket too, and runs as `nobody` (65534). It checks
  Docker every 5 minutes; its health check fails when the last check found
  Docker not answering or a pass failing, or when none has run for 15
  minutes. BuildKit's own garbage collection, on by default, limits the
  build cache.
- **A stop** (the daily run, a sync that changes it) cancels the jobs that
  are running, so the stack stops in seconds. Run them again in Forgejo.

### Who can run jobs here

A job has the host's Docker socket, which makes it root on the runner: it can
read the registration and every other job's containers. That is why the
runner is a VPS of its own, outside the LAN, with nothing worth keeping.

- **The runner takes jobs from one Forgejo user's repositories**: it is
  registered with `--scope` (below). Never register it for the whole instance
  or for an organization other people can create repositories in.
- **A pull request from a fork** runs only once you approve it, unless its
  author is trusted (Forgejo asks on the pull request). Approving runs the
  fork's code as root here: read it first. Never mark someone "always
  trusted" whom you would not give root on the runner.
- **Secrets** a workflow uses reach the job's container, where any other job
  could read them while it runs.

## Registering the runner

Once, and again after the registration is lost or leaked (a new secret
replaces the old one). Forgejo and the vault must hold the same secret.

1. On Nexus, have Forgejo make a secret, and register the runner with it for
   your Forgejo user. The second command prints the runner's UUID.

   ```bash
   sudo docker exec -u git forgejo-server-1 forgejo forgejo-cli actions generate-secret
   ```

   ```bash
   sudo docker exec -u git forgejo-server-1 forgejo forgejo-cli actions register --name runner --scope <your Forgejo user> --secret <secret>
   ```

2. On Pi, put both in the runner's vault (infra-private,
   `inventory/host_vars/runner/vault.yml`):
   `vault_forgejo_runner_token` is the secret, `vault_forgejo_runner_uuid`
   the UUID.
3. On Pi: `infra-run sync runner`. A sync gives a stack whose secrets
   changed new containers, so the runner reads the new registration.
4. In Forgejo, your user's Settings, then Actions, then Runners: `runner` is
   online, with the label `ubuntu-24.04`.

Running `register` again with the same secret changes nothing. To retire a
registration, delete the runner in that list.

## Updates

Renovate ([`renovate.json`](renovate.json)) keeps every image pinned by tag
and digest, the jobs' image in `config.yaml` included, and proposes each
update as a pull request, one per stack. **No image update merges itself**:
a runner that cannot run jobs stops CI everywhere, including the CI of the
fix. Major updates wait for approval on the dependency dashboard. Only CI
tooling (GitHub Actions, the lint tools) merges itself once the checks pass,
major updates excepted: it cannot change the runner.

catthehacker rebuilds the act image under the same tag, so expect a digest
update for it most weeks.

## Adding a stack

1. A directory with its `compose.yaml` (or `compose.yml`), following
   "Compose Stacks for infra-ansible" and the checks in
   [`ci/check-compose.sh`](ci/check-compose.sh), which pick up any directory
   with a compose file.
2. Checks of what it does in [`ci/smoke-test.sh`](ci/smoke-test.sh).
3. Its entry in the runner's inventory, with `path: <directory>`, then
   `infra-run sync runner`. infra-ansible's `docs/firewall.md` gets any new
   connection in the same change.

## CI

Every pull request runs [`.github/workflows/ci.yml`](.github/workflows/ci.yml),
whose jobs are the required checks in
[`.github/rulesets/main.json`](.github/rulesets/main.json):

- **Lint**: yamllint, shellcheck, actionlint and zizmor, at the versions and
  hashes pinned in [`ci/requirements.txt`](ci/requirements.txt).
- **Compose config**: [`ci/check-compose.sh`](ci/check-compose.sh), static
  checks of every stack, and of the runner's configuration: no connection in
  `config.yaml`, the registration where the runner reads it, the jobs'
  images pinned. Seconds; starts nothing.
- **Smoke test**: [`ci/smoke-test.sh`](ci/smoke-test.sh) deploys the runner
  as infra-ansible does, with a Forgejo of its own
  ([`ci/compose.test.yaml`](ci/compose.test.yaml)), registers it as above
  and runs a workflow: its job runs in the label's image, sees the host's
  Docker and builds an image with it. It also checks that the runner runs as
  24182, that no other uid can read the registration, that the cleanup
  removes an image nothing uses, keeps the jobs' image and an image a
  container uses, and waits while a job runs, and that both services stop
  cleanly. A few minutes, most of them pulling the jobs' image.

Locally, with Docker:

```bash
ci/check-compose.sh
```

```bash
ci/smoke-test.sh
```

`KEEP_RUNNING=1` leaves the smoke test's stack running, with its Forgejo on
`http://127.0.0.1:3000`; `SKIP_PULL=1` uses the images already present. The
smoke test refuses to run on a machine with a `forgejo-runner-runner-1`
container, such as the runner. Its cleanup removes only the test's own
images (`SCOPE` in [`ci/compose.test.yaml`](ci/compose.test.yaml)). Its
check that the cleanup waits for jobs needs no other containers running.
