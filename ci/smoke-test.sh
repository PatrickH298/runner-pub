#!/usr/bin/env bash
# Deploys forgejo-runner the way infra-ansible does on the runner, registers
# it with a Forgejo of its own, then checks what it is for, end to end:
#  - a copy of the stack's directory, .env with DOCKER_GID, and the
#    registration as infra-ansible writes it: a 0400 file owned by 24182,
#    with a link to it in secrets/;
#  - a Forgejo (ci/compose.test.yaml), a user, and the runner registered for
#    that user with `forgejo-cli actions register`, as on Nexus; Forgejo
#    gives it the UUID the registration has;
#  - `docker compose up --detach --wait`: every container healthy;
#  - the runner is online in Forgejo, with its label;
#  - a workflow's job runs in the label's image, sees the host's Docker and
#    builds an image with it;
#  - the runner runs as 24182, and no other uid can read the registration;
#  - the cleanup removes an image nothing uses, keeps the jobs' image and an
#    image a stopped container uses, and waits while a job runs. Its SCOPE
#    (ci/compose.test.yaml) limits it to the test's own images;
#  - both services stop quickly and cleanly on SIGTERM.
# Runs under its own project name, so the volumes it removes afterwards are
# its own. Refuses to run where the runner's stack runs.
#
#   ci/smoke-test.sh                  every check
#   KEEP_RUNNING=1 ci/smoke-test.sh   leave everything running to inspect
#   SKIP_PULL=1 ci/smoke-test.sh      use the images already present
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD

stack=forgejo-runner
project=smoke-$stack
uid=24182
dir=$(mktemp -d)
work=$dir/stacks/$stack
base=http://127.0.0.1:3000
user=ci
password=$(openssl rand -hex 16)
failures=0
sudo=()
if [ "$(id -u)" != 0 ]; then sudo=(sudo); fi

ok()   { printf 'ok:   %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; failures=$((failures + 1)); }
section() { printf '\n== %s\n' "$*"; }

compose() { # <args...>: Compose in the deployed copy, as infra-ansible runs it
  (cd "$work" && docker compose --project-name "$project" "$@")
}

api() { # <method> <path> [curl args...]: Forgejo's API as the test user
  local method=$1 path=$2; shift 2
  curl -fsS --max-time 30 -u "$user:$password" -X "$method" -H 'Content-Type: application/json' "$@" "$base/api/v1$path"
}

job_logs() { # <run id>: print every job's log
  local id
  for id in $(api GET "/repos/$user/smoke/actions/runs/$1/jobs" | jq -r '.[]?.id // empty' 2>/dev/null || true); do
    printf '\n--- job %s log\n' "$id"
    api GET "/repos/$user/smoke/actions/jobs/$id/logs" || true
  done
}

cleanup() {
  local rc=$?
  if [ "${KEEP_RUNNING:-}" = 1 ]; then
    printf '\nLeft running (KEEP_RUNNING=1). Work directory: %s, Forgejo at %s (%s, password %s)\n' \
      "$work" "$base" "$user" "$password"
    exit "$rc"
  fi
  if [ -d "$work" ]; then
    if [ "$rc" -ne 0 ] || [ "$failures" -ne 0 ]; then
      printf '\n--- logs\n'
      compose logs --no-color --tail 80 || true
    fi
    compose down --volumes --remove-orphans --timeout 30 >/dev/null 2>&1 || true
  fi
  docker rm -f "$project-user" "$project-busy" >/dev/null 2>&1 || true
  # Only the second name of the jobs' image goes, not the image.
  docker image rm "$project-old:unused" "$project-old:used" "$project-keep:job" >/dev/null 2>&1 || true
  "${sudo[@]}" rm -rf "$dir"
  exit "$rc"
}
trap cleanup EXIT

# Not where the runner's stack runs.
if docker ps -a --format '{{.Names}}' | grep -qx "$stack-runner-1"; then
  echo "A container $stack-runner-1 exists: this looks like the runner. Not running here."
  exit 1
fi

# --- Deploy, as infra-ansible does -------------------------------------------------
section deploy
mkdir -p "$work"
(cd "$repo/$stack" && tar --exclude=.git -cf - .) | tar -xf - -C "$work"
cp ci/compose.test.yaml "$work/"
gid=$(getent group docker | cut -d: -f3 || true)
printf 'DOCKER_GID=%s\nCOMPOSE_FILE=compose.yaml:compose.test.yaml\n' "${gid:-999}" >"$work/.env"

# The registration, as infra-ansible writes it from the vault: outside the
# stack's directory, owned by the runner's uid with mode 0400, and a link to
# it here. The UUID is made from the secret as Forgejo makes it.
secret=$(openssl rand -hex 20)
uuid=$(python3 -c 'import sys, uuid; print(uuid.UUID(bytes=sys.argv[1][:16].encode()))' "$secret")
registration=$dir/srv/secrets/$stack/runner.json
"${sudo[@]}" install -d -m 0700 "$(dirname "$registration")"
jq -n --arg uuid "$uuid" --arg token "$secret" \
  '{name: "runner", address: "http://forgejo:3000", uuid: $uuid, token: $token}' \
  | "${sudo[@]}" install -m 0400 -o "$uid" -g "$uid" /dev/stdin "$registration"
ln -s "$registration" "$work/secrets/runner.json"
ok "staged in $work"

if [ "${SKIP_PULL:-}" != 1 ]; then compose pull --quiet; fi

# --- Forgejo, and the runner registered with it -----------------------------------
section forgejo
start=$SECONDS
if compose up --detach --wait --wait-timeout 300 --quiet-pull forgejo; then
  ok "forgejo: up and healthy in $((SECONDS - start)) s"
else
  fail "forgejo: not healthy within 300 s"
  exit 1
fi
compose exec -T -u git forgejo forgejo admin user create --username "$user" --password "$password" \
  --email ci@example.com --must-change-password=false >/dev/null
# As on Nexus (README.md, "Registering the runner"), for the test user. It
# prints the runner's UUID, after any log lines.
registered=$(compose exec -T -u git forgejo forgejo forgejo-cli actions register \
  --secret "$secret" --scope "$user" --name runner | tail -n 1)
if [ "$registered" = "$uuid" ]; then
  ok "forgejo: registered the runner with the UUID the registration has ($uuid)"
else
  fail "forgejo: registered the runner as '$registered', the registration has '$uuid'"
fi

# --- The runner --------------------------------------------------------------------
section runner
start=$SECONDS
if compose up --detach --wait --wait-timeout 300 --remove-orphans --quiet-pull; then
  ok "runner: up and healthy in $((SECONDS - start)) s"
else
  fail "runner: not healthy within 300 s"
  compose ps -a
  exit 1
fi
container=$project-runner-1

runner=''
for _ in $(seq 30); do
  runner=$(api GET /user/actions/runners | jq -c '.[] | select(.name == "runner")' || true)
  if [ -n "$runner" ] && [ "$(jq -r .status <<<"$runner")" != offline ]; then break; fi
  sleep 2
done
if [ -n "$runner" ] && [ "$(jq -r .status <<<"$runner")" != offline ]; then
  ok "runner: online in Forgejo ($(jq -r .status <<<"$runner"))"
else
  fail "runner: not online in Forgejo: '$runner'"
fi
if jq -e '.labels | index("ubuntu-24.04")' <<<"$runner" >/dev/null 2>&1; then
  ok "runner: declares the label ubuntu-24.04"
else
  fail "runner: labels are $(jq -c .labels <<<"$runner" 2>/dev/null || echo none), not ubuntu-24.04"
fi

running_as=$(docker exec "$container" id -u):$(docker exec "$container" id -g)
if [ "$running_as" = "$uid:$uid" ]; then ok "runner: runs as $running_as"
else fail "runner: runs as $running_as, not $uid:$uid"; fi
if docker exec -u 1000:1000 "$container" cat /run/secrets/runner.json >/dev/null 2>&1; then
  fail "runner: another uid can read the registration"
else
  ok "runner: no other uid can read the registration"
fi

# --- A job -------------------------------------------------------------------------
section job
# Each step fails the job if it does not hold. {{.Names}} is Docker's
# template, not an expression: Forgejo's are ${{ }}.
workflow=$(cat <<EOF
on: workflow_dispatch
jobs:
  smoke:
    runs-on: ubuntu-24.04
    steps:
      - name: Runs in the label's image (Ubuntu 24.04)
        run: grep -x 'VERSION_ID="24.04"' /etc/os-release
      - name: Sees the host's Docker, where the runner's own container is
        run: docker ps --format '{{.Names}}' | grep -x '$container'
      - name: Builds an image with it
        run: |
          printf 'FROM scratch\nLABEL smoke=1\n' | docker build --tag $project-build:job -
          docker image rm $project-build:job
EOF
)
api POST /user/repos -d '{"name": "smoke", "auto_init": true, "default_branch": "main"}' >/dev/null
jq -n --arg content "$(base64 -w0 <<<"$workflow")" '{content: $content, message: "Smoke test", branch: "main"}' \
  | api POST "/repos/$user/smoke/contents/.forgejo/workflows/smoke.yml" -d @- >/dev/null
run_id=$(api POST "/repos/$user/smoke/actions/workflows/smoke.yml/dispatches" \
  -d '{"ref": "main", "return_run_info": true}' | jq -r .id)

# The first job pulls the label's image.
status=''
start=$SECONDS
while [ $((SECONDS - start)) -lt 900 ]; do
  status=$(api GET "/repos/$user/smoke/actions/runs/$run_id" | jq -r .status || true)
  case $status in success|failure|cancelled|skipped) break ;; esac
  sleep 5
done
if [ "$status" = success ]; then
  ok "job: ran in the label's image, used the host's Docker and built an image, in $((SECONDS - start)) s"
else
  fail "job: status '$status' after $((SECONDS - start)) s"
  job_logs "$run_id"
fi

# --- Image cleanup -----------------------------------------------------------------
section cleanup
# Images of the test's own, in the cleanup's SCOPE: one nothing uses, one a
# stopped container uses, and the jobs' image under a second name.
image() { # <name:tag>: a new image with no layers, of the test's own
  printf 'FROM scratch\nLABEL smoke=%s\n' "$1" | docker build --quiet --tag "$project-$1" - >/dev/null
}
present() { docker image inspect "$project-$1" >/dev/null 2>&1; }
cleanup_once() { compose exec -T cleanup sh /usr/local/bin/image-cleanup once 2>&1; }
image old:unused
image old:used
docker create --name "$project-user" "$project-old:used" true >/dev/null
# Pinned as name:tag@digest; Docker knows the pulled image as name@digest.
job_image=$(sed -nE 's/^[[:space:]]+image:[[:space:]]*//p' "$work/config.yaml" | head -n1)
job_name=${job_image%%@*}
job_image=${job_name%:*}@${job_image#*@}
docker tag "$job_image" "$project-keep:job"

# The job above may not have left yet: its container is outside the stack.
others() { docker ps --format '{{.Label "com.docker.compose.project"}}' | grep -cvx "$project" || true; }
for _ in $(seq 30); do [ "$(others)" = 0 ] && break; sleep 2; done

# A job running: any container outside the stack. The pass waits for it.
docker run --detach --name "$project-busy" --network none --entrypoint sleep "$job_image" 300 >/dev/null
rc=0
out=$(cleanup_once) || rc=$?
if [ "$rc" = 2 ] && present old:unused; then
  ok "cleanup: waits while a job runs"
else
  fail "cleanup: with a job running, exit code $rc (want 2), old:unused $(present old:unused && echo kept || echo removed): $out"
fi
docker rm -f "$project-busy" >/dev/null

rc=0
out=$(cleanup_once) || rc=$?
printf '%s\n' "$out" | sed 's/^/        /'
if [ "$rc" = 0 ] && ! present old:unused; then
  ok "cleanup: removes an image nothing uses"
else
  fail "cleanup: exit code $rc, old:unused $(present old:unused && echo kept || echo removed)"
fi
if present old:used; then ok "cleanup: keeps an image a stopped container uses"
else fail "cleanup: removed an image a stopped container uses"; fi
if present keep:job; then ok "cleanup: keeps the jobs' image, which config.yaml names"
else fail "cleanup: removed the jobs' image"; fi

# --- Stop --------------------------------------------------------------------------
section stop
for service in runner cleanup; do
  start=$SECONDS
  compose stop --timeout 120 "$service" >/dev/null 2>&1
  took=$((SECONDS - start))
  code=$(docker inspect -f '{{.State.ExitCode}}' "$project-$service-1")
  if [ "$took" -le 15 ] && [ "$code" = 0 ]; then
    ok "$service: stops on SIGTERM in $took s, exit code $code"
  else
    fail "$service: stop took $took s (want at most 15), exit code $code"
  fi
done

if [ "$failures" -ne 0 ]; then
  printf '\n%d check(s) failed\n' "$failures"
  exit 1
fi
printf '\nall checks passed\n'
