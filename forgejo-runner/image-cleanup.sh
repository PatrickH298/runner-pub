#!/bin/sh
# The cleanup service of forgejo-runner (compose.yaml). Once a day it removes
# the images no container uses, so they do not fill the runner's disk: the
# runner's and the jobs' images from before an update, and whatever jobs
# pulled or built. It keeps the jobs' images that config.yaml names, so the
# next job need not pull them again. Docker itself refuses to remove an image
# a container uses, running or stopped.
#
# A pass waits while a job runs: a job may have built or pulled an image that
# no container uses yet. A job is any running container outside this stack.
#
#   image-cleanup.sh          every 5 minutes, check that Docker answers; once
#                             a day, a pass (the first at start)
#   image-cleanup.sh once     a pass now, unless a job runs (the smoke test)
#   image-cleanup.sh health   the health check: the last check succeeded, at
#                             most 15 minutes ago
#
# Environment:
#   PROJECT  this stack's Compose project: its containers are not jobs
#   CONFIG   the runner's configuration (default /etc/forgejo-runner/config.yaml)
#   SCOPE    the smoke test's alone: a filter for `docker image ls`, so it
#            removes its own images and no others. Unset, every image.
set -eu

config=${CONFIG:-/etc/forgejo-runner/config.yaml}
# Written after every check that succeeds. A tmpfs: the root is read-only.
stamp=/tmp/last-check
check_every=300
pass_every=86400
stale_after=900

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

# Prints the running containers outside this stack, one per line.
jobs_running() {
  # Names have no spaces; a container started outside Compose has no label.
  running=$(docker ps --format '{{.Names}} {{.Label "com.docker.compose.project"}}') || return 1
  printf '%s\n' "$running" | awk -v p="$PROJECT" 'NF && $2 != p { print $1 }'
}

# Removes every image no container uses, but the jobs' images.
pass() {
  images=$(sed -nE 's/^[[:space:]]+image:[[:space:]]*//p' "$config") || return 1
  if [ -z "$images" ]; then
    log "no job image in $config: removing nothing"
    return 1
  fi
  keep=''
  for ref in $images; do
    # Pinned as name:tag@digest. Docker knows a pulled image by name@digest.
    case $ref in
      *@*)
        name=${ref%%@*}
        ref=${name%:*}@${ref#*@}
        ;;
    esac
    # Not pulled yet: nothing to keep.
    if id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null); then
      keep="$keep $id"
    fi
  done

  set --
  if [ -n "${SCOPE:-}" ]; then set -- --filter "$SCOPE"; fi
  list=$(docker image ls --no-trunc "$@" --format '{{.ID}} {{.Repository}} {{.Tag}} {{.Digest}}') || return 1

  removed=0 kept=0
  while read -r id repo tag digest; do
    [ -n "$id" ] || continue
    case " $keep " in *" $id "*) kept=$((kept + 1)); continue ;; esac
    if [ "$repo" = '<none>' ]; then ref=$id
    elif [ "$tag" != '<none>' ]; then ref=$repo:$tag
    elif [ "$digest" != '<none>' ]; then ref=$repo@$digest
    else ref=$id
    fi
    # No --force: Docker refuses while a container uses the image.
    if docker image rm "$ref" >/dev/null 2>&1; then
      log "removed $ref"
      removed=$((removed + 1))
    else
      kept=$((kept + 1))
    fi
  done <<EOF
$list
EOF
  log "pass done: removed $removed, kept $kept (in use, or the jobs' images)"
}

# A pass, unless a job runs. Returns 0 after a pass, 1 on an error, 2 while
# a job runs.
attempt() {
  others=$(jobs_running) || return 1
  if [ -n "$others" ]; then
    log "the pass waits for jobs: $(printf '%s' "$others" | tr '\n' ' ')"
    return 2
  fi
  pass
}

main() {
  # Stops at once on SIGTERM: sleep runs in the background, so the shell
  # takes the signal while it waits.
  trap 'exit 0' TERM INT
  last=0
  while :; do
    if ! docker version >/dev/null 2>&1; then
      log "Docker does not answer"
      rm -f "$stamp"
    elif [ $(($(date +%s) - last)) -lt "$pass_every" ]; then
      touch "$stamp"
    else
      rc=0
      attempt || rc=$?
      case $rc in
        0) last=$(date +%s); touch "$stamp" ;;
        2) touch "$stamp" ;;
        *) rm -f "$stamp" ;;
      esac
    fi
    sleep "$check_every" &
    wait $!
  done
}

health() {
  [ -f "$stamp" ] || exit 1
  [ $(($(date +%s) - $(stat -c %Y "$stamp"))) -lt "$stale_after" ]
}

: "${PROJECT:?set PROJECT to the Compose project of this stack}"
case ${1:-} in
  '') main ;;
  once) attempt ;;
  health) health ;;
  *) echo "usage: $0 [once|health]" >&2; exit 64 ;;
esac
