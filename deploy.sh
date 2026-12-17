#!/usr/bin/env bash
# Deploys the latest default branches of this stack, the backend, the frontend and
# the algorithms service on the HTWG VM. If the build fails, nothing changes; if the
# new version does not become healthy, the previous images and commits come back.
#
# Runs in the GitHub Actions workflow "Deploy to VM" on the self-hosted runner of the
# VM, and can be run by hand on the VM: ./deploy.sh  (FORCE=1 also rebuilds without
# new commits). Docs: vm-deployment.md in the documentation repository (see README).

set -Eeuo pipefail

STACK_DIR=${STACK_DIR:-/opt/teamable/teamable-dev-stack}
BACKUP_DIR=${BACKUP_DIR:-/opt/teamable/backups}
KEEP_BACKUPS=${KEEP_BACKUPS:-10}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-300}
FORCE=${FORCE:-0}

# Checkout (relative to STACK_DIR) and the branch that is deployed
REPOS=(".:main" "teamable-backend:master" "teamable-frontend:main" "algorithms:main")
# Services built from the checkouts; their images are kept for a rollback
BUILT=(web frontend algorithms)
# Services that must be running and answering after a deployment
CHECKED=(gateway web frontend algorithms)

log()   { echo "==> $*"; }
warn()  { echo "::warning::$*"; }
error() { echo "::error::$*"; }

summary() {
    # Shown on the run page in GitHub; no-op when run by hand
    [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && echo "$*" >> "$GITHUB_STEP_SUMMARY"
    return 0
}

cd "$STACK_DIR"

# A deployment by hand and one from GitHub must not run at the same time
exec 9>/tmp/teamable-deploy.lock
flock -w 900 9 || { error "Another deployment has been running for 15 minutes; giving up."; exit 1; }

dc() { docker compose "$@"; }

# A value from .env (compose syntax, so it is read, not sourced)
env_get() { sed -n "s/^$1=//p" .env | tail -n 1 | sed "s/^[\"']//; s/[\"']\$//"; }

if ! project=$(dc config | sed -n 's/^name: //p' | head -n 1) || [[ -z $project ]]; then
    error "docker compose config failed in $STACK_DIR (missing or broken .env?). Nothing was deployed."
    exit 1
fi
TEAMABLE_HOST=$(env_get TEAMABLE_HOST)
TEAMABLE_PORT=$(env_get TEAMABLE_PORT)

# Images of the services that are not built here (Postgres, MariaDB, Moodle, nginx).
# A change of one of them can migrate a database, so it is never done automatically.
external_images() {
    dc config --format json | python3 -c '
import json, sys
services = json.load(sys.stdin)["services"]
for name, svc in sorted(services.items()):
    if name not in sys.argv[1:]:
        print(name, svc.get("image", ""))
' "${BUILT[@]}"
}

# Commits before the deployment, in the order of REPOS
PREV=()
for entry in "${REPOS[@]}"; do
    PREV+=("$(git -C "${entry%%:*}" rev-parse HEAD)")
done
prev() {
    local i
    for i in "${!REPOS[@]}"; do
        [[ ${REPOS[$i]%%:*} == "$1" ]] && { echo "${PREV[$i]}"; return 0; }
    done
    return 1
}
images_before=$(external_images)

restore_git() {
    local i dir
    for i in "${!REPOS[@]}"; do
        dir=${REPOS[$i]%%:*}
        if [[ $(git -C "$dir" rev-parse HEAD) != "${PREV[$i]}" ]]; then
            git -C "$dir" reset --quiet --hard "${PREV[$i]}" || error "Could not reset $dir to ${PREV[$i]}"
        fi
    done
}

# Marks a deployment that has started but not finished: its phase and the commits before it.
# A cancelled run (or a reboot) cannot clean up. The checkouts are then on commits that do
# not run, and the next run would find nothing new. In .git, so that it is never committed.
MARKER=$(git rev-parse --absolute-git-dir)/deploy-unfinished
interrupted_switch=0
mark() { printf '%s\n' "$1" "${PREV[@]}" > "$MARKER"; }
# After a failure in phase 1 the old version runs, unless an earlier run was cancelled while
# switching. Then the mark stays, so that the next run rebuilds.
unmark_prepare() { [[ $interrupted_switch == 1 ]] || rm -f "$MARKER"; }

# --- Phase 1: prepare. Nothing running is changed; on an error the old commits come back.
phase=prepare
on_error() {
    local rc=$? cmd=$1
    trap - ERR
    set +e
    if [[ $phase == prepare ]]; then
        restore_git
        unmark_prepare
        if [[ $interrupted_switch == 1 ]]; then
            error "Deployment failed (exit $rc of: $cmd). An earlier run was cancelled while switching, so check which version the VM runs, and deploy again."
        else
            error "Deployment failed before the running stack was touched (exit $rc of: $cmd). The VM still runs the previous version."
        fi
    else
        error "Unexpected error while switching (exit $rc of: $cmd). Rolling back."
        rollback
    fi
    exit 1
}
trap 'on_error "$BASH_COMMAND"' ERR

# Check all checkouts before the first one is updated. Otherwise a stop would leave some
# of them on new commits that were never built, and the next run would find nothing new.
log "Checking the checkouts"
for entry in "${REPOS[@]}"; do
    dir=${entry%%:*} branch=${entry#*:}
    current=$(git -C "$dir" rev-parse --abbrev-ref HEAD)
    if [[ $current != "$branch" ]]; then
        error "$dir is on '$current', not on '$branch'. Someone is testing a branch on the VM. Switch back with: git -C $STACK_DIR/$dir switch $branch"
        exit 1
    fi
    if [[ -n $(git -C "$dir" status --porcelain --untracked-files=no) ]]; then
        error "$dir has local changes to tracked files (git -C $STACK_DIR/$dir status). Commit them in a pull request or discard them."
        exit 1
    fi
done

if [[ -f $MARKER ]]; then
    warn "The last deployment was cancelled before it finished. Starting again from the commits before it."
    saved=()
    while IFS= read -r line; do saved+=("$line"); done < "$MARKER"
    if [[ ${#saved[@]} -eq $((${#REPOS[@]} + 1)) ]]; then
        [[ ${saved[0]} == switch ]] && interrupted_switch=1
        PREV=("${saved[@]:1}")
        restore_git
        images_before=$(external_images)
    fi
    FORCE=1
fi
if [[ $interrupted_switch == 1 ]]; then mark switch; else mark prepare; fi

log "Updating the checkouts"
for entry in "${REPOS[@]}"; do
    dir=${entry%%:*} branch=${entry#*:}
    git -C "$dir" fetch --quiet origin "$branch"
    git -C "$dir" merge --quiet --ff-only "origin/$branch"
done

changed=0
summary "| Repository | Before | Now |"
summary "|---|---|---|"
for i in "${!REPOS[@]}"; do
    dir=${REPOS[$i]%%:*} before=${PREV[$i]}
    now=$(git -C "$dir" rev-parse HEAD)
    name=$([[ $dir == . ]] && echo teamable-dev-stack || echo "$dir")
    [[ $now != "$before" ]] && changed=1
    log "$name: ${before:0:7} -> ${now:0:7} $(git -C "$dir" log -1 --format=%s)"
    summary "| $name | \`${before:0:7}\` | \`${now:0:7}\` $(git -C "$dir" log -1 --format=%s) |"
done

if [[ $changed == 0 && $FORCE != 1 ]]; then
    log "No new commits, nothing to deploy."
    summary ""
    summary "No new commits, nothing deployed."
    unmark_prepare
    exit 0
fi

dc config --quiet    # fails on a variable that is required but missing in .env
for key in $(sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' .env.example); do
    grep -q "^$key=" .env || warn "$key is in .env.example but not in .env on the VM (vm-setup.md, 15.4)."
done

if [[ "$(external_images)" != "$images_before" ]]; then
    error "The image of a database, Moodle or nginx changed. That can migrate data and is done by hand (vm-setup.md, 15.4 and 15.5). Nothing was deployed."
    diff <(echo "$images_before") <(external_images) || true
    restore_git
    unmark_prepare
    exit 1
fi

if ! git diff --quiet "$(prev .)" HEAD -- host-nginx.conf teamable-proxy.conf; then
    warn "host-nginx.conf or teamable-proxy.conf changed. Copy them to the host nginx by hand (vm-setup.md, section 6)."
fi

# Keep the images that run now, so that a rollback does not need a rebuild. This has to
# happen before the build: the build moves :latest to the new image, and with the
# containerd image store the old image is then no longer reachable by its ID.
# Without a :rollback image, a rollback rebuilds the service from the previous commit.
# After a run that was cancelled while switching, the containers can already be the new
# version; the :rollback images of that run are then the right ones and stay.
for svc in "${BUILT[@]}"; do
    [[ $interrupted_switch == 1 ]] && break
    docker rmi "$project-$svc:rollback" >/dev/null 2>&1 || true
    id=$(dc ps -q "$svc" | head -n 1)
    if [[ -z $id ]]; then
        warn "$svc is not running; a rollback would rebuild it from the previous commit."
    elif ! docker tag "$(docker inspect --format '{{.Image}}' "$id")" "$project-$svc:rollback" 2>/dev/null; then
        warn "The image of the running $svc container is gone; a rollback would rebuild it from the previous commit."
    fi
done

log "Building the images (the old version keeps running)"
dc build "${BUILT[@]}"

log "Backing up the Teamable database"
mkdir -p "$BACKUP_DIR"
backup="$BACKUP_DIR/teamable-db-$(date +%Y%m%d-%H%M%S)-$(git -C teamable-backend rev-parse --short "$(prev teamable-backend)").sql.gz"
dc exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' | gzip > "$backup"
ls -1t "$BACKUP_DIR"/teamable-db-*.sql.gz | tail -n +$((KEEP_BACKUPS + 1)) | xargs -r rm --
log "Backup: $backup"

# --- Phase 2: switch
phase=switch
mark switch

health() {
    local svc state
    for svc in "${CHECKED[@]}"; do
        state=$(dc ps --format '{{.State}}' "$svc" 2>/dev/null | head -n 1)
        [[ $state == running ]] || { echo "  $svc: ${state:-missing}"; return 1; }
    done
    local base="http://127.0.0.1:${TEAMABLE_PORT:-8080}"
    local hdr=(-H "Host: $TEAMABLE_HOST" -H "X-Forwarded-Proto: https")
    local code
    code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "${hdr[@]}" "$base/admin/login/") || true
    [[ $code == 200 ]] || { echo "  backend /admin/login/: $code"; return 1; }
    code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "${hdr[@]}" "$base/") || true
    [[ $code =~ ^[23] ]] || { echo "  frontend /: $code"; return 1; }
    # algorithms has no port: ask from web. Any answer below 500 means it is up.
    dc exec -T web python -c '
import os, sys, urllib.request, urllib.error
try:
    code = urllib.request.urlopen(os.environ["TEAM_GENERATION_API_URL"], timeout=10).status
except urllib.error.HTTPError as e:
    code = e.code
sys.exit(0 if code < 500 else 1)
' >/dev/null 2>&1 || { echo "  algorithms: no answer from web"; return 1; }
}

wait_healthy() {
    local deadline=$((SECONDS + HEALTH_TIMEOUT))
    while ((SECONDS < deadline)); do
        if health; then
            # Once more after a pause, to catch containers that crash right after the start
            sleep 20
            health && return 0
        fi
        sleep 10
    done
    return 1
}

show_state() {
    dc ps
    for svc in "${CHECKED[@]}"; do
        echo "::group::Last log lines of $svc"
        dc logs --no-color --tail 80 "$svc" || true
        echo "::endgroup::"
    done
}

rollback() {
    trap - ERR
    set +e
    log "Rolling back"
    restore_git
    local svc can_reuse=1
    for svc in "${BUILT[@]}"; do
        if docker image inspect "$project-$svc:rollback" >/dev/null 2>&1; then
            docker tag "$project-$svc:rollback" "$project-$svc:latest"
        else
            can_reuse=0
        fi
    done
    if [[ $can_reuse == 1 ]]; then
        dc up -d --no-build
    else
        dc up -d --build
    fi
    dc restart gateway
    if wait_healthy; then
        error "The new version did not become healthy and was rolled back. The VM runs the previous version again. Logs: see above."
        summary ""
        summary "**Failed, rolled back.** The VM runs the previous version again."
    else
        error "The new version did not become healthy, and the previous version does not either. Manual action needed on the VM (vm-deployment.md, 'If a deployment fails')."
        summary ""
        summary "**Failed, rollback unhealthy too.** Manual action needed."
        show_state
    fi
    rm -f "$MARKER"
}

log "Starting the new version"
dc up -d
# The gateway resolves web and frontend only on start (vm-setup.md, 15.3)
dc restart gateway

log "Waiting until the new version is healthy (up to ${HEALTH_TIMEOUT}s)"
if ! wait_healthy; then
    error "The new version is not healthy after ${HEALTH_TIMEOUT}s."
    show_state
    rollback
    exit 1
fi

trap - ERR
rm -f "$MARKER"
docker image prune -f >/dev/null || true
log "Deployed."
summary ""
summary "**Deployed.** Backup of the database before the deployment: \`$backup\`"
