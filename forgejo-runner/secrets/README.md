# forgejo-runner/secrets

Nothing here is committed but this file (`.gitignore`). On the runner,
infra-ansible places one file in this directory:

- `runner.json`: a link to `/srv/secrets/forgejo-runner/runner.json`, which
  it writes from the vault (`vault_forgejo_runner_uuid` and
  `vault_forgejo_runner_token`, in infra-private), owned by uid and gid 24182
  with mode 0400. Compose mounts it into the container at
  `/run/secrets/runner.json`, where `config.yaml` points the runner
  (`runner.file`).

The file is the runner's registration, in the format of the `.runner` file
that `forgejo-runner register` writes:

```json
{"name": "runner", "address": "https://forgejo.holderhub.net", "uuid": "<uuid>", "token": "<secret>"}
```

The token is the 40-character secret Forgejo registered the runner with
(`forgejo-cli actions register --secret`). The UUID is what that command
prints: the secret's first 16 characters, encoded. Anyone with both can take
this runner's jobs, and the secrets the jobs get.

Why not a connection in `config.yaml`: there, only the token can come from a
file. The UUID must be written in the file itself, and this repository is
public.
