#!/usr/bin/env bash
# Static checks of every stack in this repository, run by CI on every change.
# Takes seconds and starts nothing. A stack is a directory with a compose file
# (compose.yaml or compose.yml); a new one is checked without changes here.
#
# Each stack must keep the rules of infra-ansible's "Compose Stacks"
# checklist (pinned images, no build, no container_name, a health check on
# every long-running service, quick stops, no anonymous volumes...), plus the
# runner's hardening, and forgejo-runner's configuration keeps its
# registration out of git and its jobs' images pinned, and its cleanup keeps
# those images.
# ci/smoke-test.sh checks the running containers.
# The filters below are jq programs: their $names are jq variables.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")/.."

status=0
ok()   { printf 'ok:   %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; status=1; }

# Services whose health check is the image's own HEALTHCHECK, which compose
# config does not show. ci/smoke-test.sh checks that each reports healthy.
image_healthcheck=()

# The services that may mount the host's Docker socket, read-write: the
# runner starts containers, the cleanup removes images. Stack/service.
docker_socket=("forgejo-runner/runner" "forgejo-runner/cleanup")

mapfile -t stacks < <(find . -mindepth 2 -maxdepth 2 \( -name compose.yaml -o -name compose.yml \) \
  -not -path './ci/*' -printf '%h\n' | sed 's|^\./||' | sort)
if [ "${#stacks[@]}" -eq 0 ]; then
  fail "no stacks found"
  exit 1
fi

check() { # <stack> <what must hold> <jq filter printing each offender>
  local stack=$1 what=$2 filter=$3 offenders
  offenders=$(jq -r --arg stack "$stack" --argjson image_hc "$image_hc_json" \
    --argjson socket "$socket_json" "$filter" <<<"$config")
  if [ -n "$offenders" ]; then
    fail "$stack: $what. Offending:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$offenders"
  else
    ok "$stack: $what"
  fi
}

image_hc_json=$(jq -n '$ARGS.positional' --args "${image_healthcheck[@]}")
socket_json=$(jq -n '$ARGS.positional' --args "${docker_socket[@]}")

# One-shot services: some service waits for them to finish.
oneshot='([.services | to_entries[] | .value.depends_on // {} | to_entries[]
          | select(.value.condition == "service_completed_successfully") | .key] | unique)'
# A bind of the Docker socket, by a service allowed one.
socket_bind='(.type == "bind" and ((.source // "") | test("/docker\\.sock$")))'

for stack in "${stacks[@]}"; do
  compose_file=$(find "$stack" -maxdepth 1 \( -name compose.yaml -o -name compose.yml \) | head -n1)
  compose=(docker compose --project-directory "$stack" --project-name "$stack" -f "$compose_file")

  # The value infra-ansible writes to .env on the host.
  if ! DOCKER_GID=999 "${compose[@]}" config --quiet 2>/dev/null; then
    fail "$stack: invalid compose file"
    DOCKER_GID=999 "${compose[@]}" config --quiet || true
    continue
  fi
  ok "$stack: valid compose file"

  if grep -qE '^name:' "$compose_file"; then
    fail "$stack: a project name is set (the inventory's stack name is the project name)"
  else
    ok "$stack: no project name (the inventory's stack name is the project name)"
  fi

  config=$(DOCKER_GID=999 "${compose[@]}" config --format json)

  check "$stack" "every image pinned by tag and digest" \
    '.services | to_entries[] | select(.value.image | test("^[^@$]+:[^@$]+@sha256:[0-9a-f]{64}$") | not) | "\(.key): \(.value.image)"'
  check "$stack" "no build: images are pulled before the stop, a build would happen during it" \
    '.services | to_entries[] | select(.value.build) | .key'
  check "$stack" "no container_name: containers are <stack>-<service>-1" \
    '.services | to_entries[] | select(.value.container_name) | .key'
  check "$stack" "one-shot services exit and are waited for (restart \"no\")" \
    "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[])) and .value.restart != "no") | .key'
  check "$stack" "long-running services restart unless-stopped" \
    "$oneshot"' as $o | .services | to_entries[] | select((.key | IN($o[]) | not) and .value.restart != "unless-stopped") | .key'
  check "$stack" "a health check on every long-running service (or the image's, listed in this script)" \
    "$oneshot"' as $o | .services | to_entries[]
       | select((.key | IN($o[]) | not) and (("\($stack)/\(.key)") | IN($image_hc[]) | not)
                and ((.value.healthcheck // {}) | (.test == null or .disable == true))) | .key'
  check "$stack" "every service stops well within 120 seconds of SIGTERM" \
    '.services | to_entries[] | select(((.value.stop_grace_period // "10s") | capture("^((?<m>[0-9]+)m)?((?<s>[0-9]+)s)?$")
       | ((.m // "0" | tonumber) * 60 + (.s // "0" | tonumber))) > 60) | .key'
  check "$stack" "no anonymous volumes (each daily run would start them empty)" \
    '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "volume" and ((.source // "") == "")) | "\($svc): \(.target)"'
  check "$stack" "named volumes are declared at the top level" \
    '(.volumes // {} | keys) as $v | .services | to_entries[] | .key as $svc | .value.volumes[]?
       | select(.type == "volume" and .source != null and (.source | IN($v[]) | not)) | "\($svc): \(.source)"'
  check "$stack" "no state in the stack's directory, which every deployment rewrites (read-only binds only, but the Docker socket)" \
    '.services | to_entries[] | .key as $svc | .value.volumes[]?
       | select(.type == "bind" and .read_only != true and (('"$socket_bind"') | not)) | "\($svc): \(.source)"'
  check "$stack" "the Docker socket only in the services listed in this script" \
    '.services | to_entries[] | .key as $svc | .value.volumes[]? | select('"$socket_bind"')
       | select(("\($stack)/\($svc)") | IN($socket[]) | not) | $svc'
  check "$stack" "read-only root filesystems" \
    '.services | to_entries[] | select(.value.read_only != true) | .key'
  check "$stack" "no capabilities" \
    '.services | to_entries[] | select((.value.cap_drop // []) | index("ALL") | not) | .key'
  check "$stack" "no new privileges" \
    '.services | to_entries[] | select((.value.security_opt // []) | index("no-new-privileges:true") | not) | .key'
  check "$stack" "every service runs as a uid other than root" \
    '.services | to_entries[] | select((.value.user // "0") | test("^0?(:|$)")) | .key'
done

# --- forgejo-runner's configuration -----------------------------------------------
# The runner reads config.yaml; ci/smoke-test.sh runs it. These are the rules a
# working configuration could still break.
runner_config=forgejo-runner/config.yaml
config=$(DOCKER_GID=999 docker compose --project-directory forgejo-runner --project-name forgejo-runner \
  -f forgejo-runner/compose.yaml config --format json)

# A connection in config.yaml holds the UUID and maybe the token: never in
# this public repository.
if grep -nE '^[[:space:]]*(server|connections|uuid|token|token_url):' "$runner_config"; then
  fail "forgejo-runner: config.yaml holds a connection; the registration is secrets/runner.json"
else
  ok "forgejo-runner: no connection in config.yaml; the registration is secrets/runner.json"
fi

registration=$(sed -nE 's/^  file:[[:space:]]*([^[:space:]#]+).*/\1/p' "$runner_config")
target=$(jq -r '.services.runner.secrets[]? | select(.source == "registration") | "/run/secrets/\(.target)"' <<<"$config")
if [ -n "$registration" ] && [ "$registration" = "$target" ]; then
  ok "forgejo-runner: runner.file is the registration's secret ($registration)"
else
  fail "forgejo-runner: runner.file is '$registration', the registration is mounted at '$target'"
fi

images=$(sed -nE 's/^[[:space:]]+image:[[:space:]]*//p' "$runner_config")
if [ -z "$images" ]; then
  fail "forgejo-runner: no job image in config.yaml"
elif bad=$(grep -vE '^[^@ ]+:[^@ ]+@sha256:[0-9a-f]{64}$' <<<"$images"); then
  fail "forgejo-runner: job images not pinned by tag and digest: $bad"
else
  ok "forgejo-runner: job images pinned by tag and digest"
fi

# The cleanup keeps the jobs' images that the runner's config.yaml names, at
# the path image-cleanup.sh reads by default. With a SCOPE, it would remove
# only images the smoke test made.
mounts='.volumes[]? | select(.target == "/etc/forgejo-runner/config.yaml") | .source'
runner_mount=$(jq -r ".services.runner | $mounts" <<<"$config")
cleanup_mount=$(jq -r ".services.cleanup | $mounts" <<<"$config")
if [ -n "$runner_mount" ] && [ "$cleanup_mount" = "$runner_mount" ]; then
  ok "forgejo-runner: the cleanup reads the runner's config.yaml, whose job images it keeps"
else
  fail "forgejo-runner: the cleanup mounts '$cleanup_mount' at /etc/forgejo-runner/config.yaml, the runner '$runner_mount'"
fi
if grep -q '/etc/forgejo-runner/config.yaml' forgejo-runner/image-cleanup.sh; then
  ok "forgejo-runner: image-cleanup.sh reads /etc/forgejo-runner/config.yaml"
else
  fail "forgejo-runner: image-cleanup.sh reads another path than /etc/forgejo-runner/config.yaml"
fi
if jq -e '.services.cleanup.environment.SCOPE // empty' <<<"$config" >/dev/null; then
  fail "forgejo-runner: the cleanup has a SCOPE, the smoke test's alone (ci/compose.test.yaml)"
else
  ok "forgejo-runner: the cleanup has no SCOPE: every image is in reach"
fi

# The tmpfs is the runner's HOME: owned by another uid, the daemon cannot use it.
user=$(jq -r '.services.runner.user' <<<"$config")
tmpfs_owner=$(jq -r '.services.runner.tmpfs[]? | select(startswith("/data:"))
  | capture("uid=(?<u>[0-9]+),gid=(?<g>[0-9]+)") | "\(.u):\(.g)"' <<<"$config")
if [ "$user" = 24182:24182 ] && [ "$tmpfs_owner" = "$user" ]; then
  ok "forgejo-runner: runs as 24182:24182, which owns its HOME"
else
  fail "forgejo-runner: runs as '$user', its HOME is owned by '$tmpfs_owner'; want 24182:24182 for both"
fi

if [ "$status" -ne 0 ]; then
  printf '\nchecks failed\n'
fi
exit "$status"
