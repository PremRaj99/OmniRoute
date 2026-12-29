#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

deploy_dir=/opt/omniroute
compose_file=$deploy_dir/compose.yml
pending=$deploy_dir/update-pending
previous=$deploy_dir/update-previous
registry=asia-south1-docker.pkg.dev
image_repo=$registry/project-997f8607-5648-49ca-be8/omniroute/omniroute
git_url=https://github.com/PremRaj99/OmniRoute.git
branch=refs/heads/release/v3.8.57
public_url=https://llm.stratai.live

cd "$deploy_dir"
exec 9>update.lock
flock -n 9 || exit 0

compose() {
  docker compose --project-directory "$deploy_dir" -f "$compose_file" "$@"
}

remote_revision() {
  git ls-remote --exit-code "$git_url" "$branch" | cut -f1
}

check_ready() {
  local status body
  for ((attempt=0; attempt<60; attempt++)); do
    status=$(docker inspect --format '{{.State.Health.Status}}' omniroute 2>/dev/null || true)
    if [[ "$status" == healthy ]]; then
      body=$(curl -fsS --max-time 10 --resolve llm.stratai.live:443:127.0.0.1 \
        "$public_url/api/settings/require-login" || true)
      if printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert all(d.get(k) is True for k in ("requireLogin", "oidcEnabled", "oidcDisablePasswordLogin", "oidcIsGoogle"))' 2>/dev/null; then
        return 0
      fi
    fi
    sleep 5
  done
  return 1
}

rollback() {
  echo 'Recovering the previous OmniRoute deployment.'
  compose stop omniroute || return 1
  if [[ -f "$pending/data.tar" && -f "$pending/snapshot-complete" ]]; then
    # Preserve data written by the failed release before restoring the stopped-volume snapshot.
    if [[ ! -f "$pending/failed-data.tar" ]]; then
      tar -C "$data_dir" -cpf "$pending/failed-data.tar.tmp" . || return 1
      mv "$pending/failed-data.tar.tmp" "$pending/failed-data.tar" || return 1
    fi
    find "$data_dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + || return 1
    tar -C "$data_dir" -xpf "$pending/data.tar" || return 1
  fi
  cp "$pending/compose.yml" "$compose_file" || return 1
  compose up -d --no-deps --pull never omniroute || return 1
  check_ready || return 1
  cp "$pending/revision" "$deploy_dir/failed-revision" || return 1
  # Retain the failed image's data and the verified pre-update snapshot for inspection.
  mv "$pending" "$deploy_dir/update-failed-$(date +%s)" || return 1
  echo 'Previous deployment restored successfully.'
}

data_dir=$(docker volume inspect --format '{{.Mountpoint}}' omniroute-data)
[[ "$data_dir" == /var/lib/docker/volumes/omniroute-data/_data && -d "$data_dir" ]]

auth_dir=''
cleanup() {
  local result=$?
  trap - EXIT
  if [[ -n "$auth_dir" ]]; then
    rm -rf -- "$auth_dir"
  fi
  if [[ $result -ne 0 && -d "$pending" ]]; then
    rollback || echo 'Automatic rollback failed; update snapshot retained for recovery.' >&2
  fi
  exit "$result"
}
trap cleanup EXIT

# Recover a previously interrupted update before processing any new commit.
if [[ -d "$pending" ]]; then
  rollback
  exit 0
fi

revision=$(remote_revision)
[[ "$revision" =~ ^[0-9a-f]{40}$ ]]
current=$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' omniroute)
if [[ "$revision" == "$current" ]]; then
  echo "Already running $revision."
  exit 0
fi
if [[ -f "$deploy_dir/failed-revision" && $(cat "$deploy_dir/failed-revision") == "$revision" ]]; then
  echo "Commit $revision previously failed its deployment checks; waiting for a new commit."
  exit 0
fi

candidate="$image_repo:$revision"
auth_dir=$(mktemp -d)
curl -fsS --max-time 10 -H 'Metadata-Flavor: Google' \
  'http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token' \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])' \
  | docker --config "$auth_dir" login -u oauth2accesstoken --password-stdin "$registry" >/dev/null

# The branch may have advanced while GitHub is still building its image.
if ! docker --config "$auth_dir" manifest inspect "$candidate" >/dev/null 2>&1; then
  echo "Image for $revision is not available yet."
  exit 0
fi
docker --config "$auth_dir" pull "$candidate"
[[ $(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$candidate") == "$revision" ]]
digest=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$candidate" | grep -F "$image_repo@sha256:" | head -n 1)
[[ "$digest" =~ @sha256:[0-9a-f]{64}$ ]]
if [[ $(remote_revision) != "$revision" ]]; then
  echo 'Branch advanced during image download; postponing deployment.'
  exit 0
fi

# Validate the updated Compose configuration before stopping the current release.
candidate_compose=$(mktemp "$deploy_dir/compose-candidate.XXXXXX")
sed "s|^    image: .*|    image: $digest|" "$compose_file" > "$candidate_compose"
docker compose --project-directory "$deploy_dir" -f "$candidate_compose" config --quiet

transaction=$(mktemp -d "$deploy_dir/update-stage.XXXXXX")
cp "$compose_file" "$transaction/compose.yml"
printf '%s\n' "$revision" > "$transaction/revision"
docker inspect --format '{{.Image}}' omniroute > "$transaction/image-id"
mv "$transaction" "$pending"
compose stop omniroute
tar -C "$data_dir" -cpf "$pending/data.tar" .
tar -tf "$pending/data.tar" >/dev/null
touch "$pending/snapshot-complete"
mv "$candidate_compose" "$compose_file"
compose up -d --no-deps --pull never omniroute

check_ready
[[ $(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' omniroute) == "$revision" ]]
password_status=$(curl -sS --max-time 10 --resolve llm.stratai.live:443:127.0.0.1 \
  -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -H "Origin: $public_url" \
  --data '{"password":"deployment-health-probe"}' "$public_url/api/auth/login")
[[ "$password_status" == 403 ]]

# Keep one working rollback snapshot and remove only the image from an older snapshot.
if [[ -d "$previous" ]]; then
  old_image=$(cat "$previous/image-id")
  rm -rf -- "$previous"
  docker image rm "$old_image" >/dev/null 2>&1 || true
fi
mv "$pending" "$previous"
rm -f "$deploy_dir/failed-revision"
echo "Deployed $revision successfully with Google-only authentication."
