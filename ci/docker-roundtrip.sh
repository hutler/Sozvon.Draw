#!/usr/bin/env bash
# Disposable GitHub-hosted runner only. Never point this script at a deployment.
set -Eeuo pipefail
trap 'echo "::error::Roundtrip failed in ${phase:-setup} at line $LINENO"' ERR
umask 077
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
[[ $MODE == http || $MODE == https ]]
[[ $GITHUB_RUN_ID =~ ^[0-9]+$ && $GITHUB_RUN_ATTEMPT =~ ^[0-9]+$ ]]
project="draw-ci-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$MODE"
work="$RUNNER_TEMP/$project"
src="$work/src"
base=70ad745fe8fb0780c3522b68376e90c8c510f3a3
upstream=ghcr.io/ufna/sozvon@sha256:b17c1f952ac8e27ff5d9d166bcc189cafb07fddb24171f90e738aa4dccc106ed
before="$project:before"
after="$project:after"
url=http://localhost:18080
if [[ $MODE == https ]]; then url=https://localhost; fi
dc=(docker compose -p "$project" --env-file "$work/stack.env" -f "$src/compose.selfhost.yaml")
summary() { echo "$*" | tee -a "$GITHUB_STEP_SUMMARY"; }
fail() { echo "::error::$*" >&2; exit 1; }
cid() { "${dc[@]}" ps -q sozvon; }
digest() { sha256sum | cut -d' ' -f1; }
image_id() { docker image inspect -f '{{.Id}}' "$1"; }
compose_digest() { "${dc[@]}" "$@" config --format json | jq -cS 'del(.services.sozvon.image)' | digest; }
# Compare runtime properties as well as Compose input. Exclude ephemeral IDs and addresses.
runtime_digest() {
  docker inspect "$1" | jq -ecS '.[0] | {
    mounts: [.Mounts[] | {Type,Name,Source,Destination,RW,Propagation}] | sort_by(.Destination),
    config: (.Config | {Env:(.Env|sort),User,Entrypoint,Cmd,Healthcheck,WorkingDir,ExposedPorts}),
    host: (.HostConfig | {NetworkMode,PortBindings,RestartPolicy,ReadonlyRootfs,Init,
      CapDrop,SecurityOpt,Tmpfs,LogConfig}),
    ports: .NetworkSettings.Ports,
    networks: (.NetworkSettings.Networks | keys)
  }' | digest
}
start() {
  "${dc[@]}" "$@" up -d --no-deps --no-build --pull never --wait --wait-timeout 180 sozvon
}
wait_ready() {
  for i in {1..90}; do
    if [[ $(docker inspect -f '{{.State.Health.Status}}' "$1") == healthy ]]; then return; fi
    sleep 1
  done
  fail "Container did not become healthy"
}
# Only the comparison result reaches the log. No private material or hashes are uploaded.
record() {
  local name=$1 value=$2
  [[ -n $value ]] || fail "No value for $name"
  if [[ $phase == baseline ]]; then
    printf '%s' "$value" > "$work/$name"
  else
    [[ $(<"$work/$name") == "$value" ]] || fail "Unexpected change: $name ($phase)"
  fi
}
verify() {
  local expected=$1 container actual html file
  local -a http=(curl -fsS --noproxy '*' --max-time 10 --retry 5 --retry-connrefused)
  container=$(cid)
  [[ -n $container ]] || fail "Missing container"
  wait_ready "$container"
  actual=$(docker inspect -f '{{.Image}}' "$container")
  [[ $actual == "$(image_id "$expected")" ]] || fail "Unexpected image"
  [[ $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$container") == "$project" ]]
  [[ $(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$container") == "${project}_sozvon-data" ]]
  local runtime
  runtime=$(runtime_digest "$container")
  record runtime "$runtime"
  record inputs "$(sha256sum "$src/compose.selfhost.yaml" "$work/stack.env" | digest)"
  for file in secrets.json livekit.yaml Caddyfile test-marker; do
    docker exec "$container" test -s "/data/$file"
    local fingerprint
    fingerprint=$(docker exec "$container" sha256sum "/data/$file")
    record "$file" "$fingerprint"
  done
  if [[ $MODE == https ]]; then
    # Caddy provisions a local CA for localhost. Trust only this runner's initial CA.
    if [[ $phase == baseline ]]; then
      docker exec "$container" cat /data/caddy/pki/authorities/local/root.crt > "$work/ca.pem"
    fi
    http+=(--cacert "$work/ca.pem")
    local cert
    cert=$(openssl s_client -connect 127.0.0.1:443 -servername localhost -CAfile "$work/ca.pem" \
      -verify_hostname localhost -verify_return_error </dev/null 2>/dev/null | openssl x509 -outform DER | digest)
    record certificate "$cert"
    local tlsfiles
    tlsfiles=$(docker exec "$container" node -e '
      const fs=require("fs"), hash=require("crypto").createHash("sha256"), root="/data/caddy/";
      const files=fs.readdirSync(root,{recursive:true}).filter(x=>/\.(crt|key)$/.test(x)).sort();
      if (!files.some(x=>x.endsWith(".key"))) process.exit(1);
      for (const x of files) hash.update(x).update(fs.readFileSync(root+x));
      console.log(hash.digest("hex"))
    ')
    record tlsfiles "$tlsfiles"
  fi
  "${http[@]}" "$url/api/readyz" | jq -e '.status == "ready"' >/dev/null
  html=$("${http[@]}" "$url/")
  [[ $html == *"$url/og-sozvon.png"* ]] || fail "PUBLIC_URL was not preserved"
  local page
  page=$(printf '%s' "$html" | digest)
  if [[ $phase == baseline || $phase == rollback ]]; then
    record original_html "$page"
    record original_id "$actual"
  else
    [[ $page != "$(<"$work/original_html")" ]] || fail "Still serving original HTML"
    [[ $(docker inspect -f '{{index .Config.Labels "io.github.hutler.sozvon-draw.version"}}' "$container") == 1.1.0 ]]
    if [[ $phase == update ]]; then printf '%s' "$page" > "$work/patched_html"; else record patched_html "$page"; fi
  fi
  summary "- $phase: image, health, HTML, environment, mounts, ports, network, keys, Caddy and LiveKit OK ($MODE)"
  if [[ $MODE == https ]]; then summary "  - Local CA, TLS certificate and private key continuity OK"; fi
}
phase=${1:?phase required}
case "$phase" in
  baseline)
    mkdir "$work"
    git clone --quiet --no-checkout https://github.com/ufna/sozvon.git "$src"
    git -C "$src" checkout --quiet --detach "$base"
    docker pull "$upstream"
    [[ $(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$upstream") == "$base" ]]
    cat > "$work/stack.env" <<EOF
SOZVON_IMAGE=$upstream
PUBLIC_URL=$url
PUBLIC_IP=127.0.0.1
HTTP_BIND=127.0.0.1:18080
HTTPS_BIND=127.0.0.1:443
RTC_TCP_PORT=17891
RTC_UDP_PORT=17892
EOF
    start
    old=$(cid)
    docker image tag "$(docker inspect -f '{{.Image}}' "$old")" "$before"
    printf 'services:\n  sozvon:\n    image: %s\n' "$before" > "$work/rollback.yaml"
    printf 'services:\n  sozvon:\n    image: %s\n' "$after" > "$work/draw.yaml"
    docker exec "$old" node -e 'require("fs").writeFileSync("/data/test-marker",require("crypto").randomUUID(),{flag:"wx"})'
    summary "### Sozvon 0.114 → Draw 1.1.0 → Sozvon 0.114"
    verify "$before"
    touch "$work/ready"
    ;;
  update)
    node install.mjs apply "$src"
    node install.mjs check "$src"
    docker build --pull=false -f Dockerfile.update --build-arg "SOZVON_BASE=$before" -t "$after" "$src/apps/client"
    original=$(compose_digest)
    candidate=$(compose_digest -f "$work/draw.yaml")
    previous=$(compose_digest -f "$work/rollback.yaml")
    [[ $original == "$candidate" && $original == "$previous" ]] || fail "Compose settings changed"
    # Negative control: ensure we actually detect a changed environment.
    printf 'services:\n  sozvon:\n    environment:\n      RTC_TCP_PORT: "17899"\n' > "$work/drift.yaml"
    changed=$(compose_digest -f "$work/drift.yaml")
    [[ $original != "$changed" ]] || fail "Configuration drift went undetected"
    summary "- Only image changes in Compose. Deliberate RTC port drift rejected."
    start -f "$work/draw.yaml"
    verify "$after"
    ;;
  restart)
    docker restart -t 35 "$(cid)" >/dev/null
    verify "$after"
    ;;
  rollback)
    if [[ ! -f $work/ready ]]; then summary "- Rollback not needed: update never started."; exit 0; fi
    start -f "$work/rollback.yaml"
    verify "$before"
    node install.mjs revert "$src"
    [[ -z $(git -C "$src" status --porcelain) ]] || fail "Source tree did not return to baseline"
    summary "- Exact original image ID, served HTML and clean source tree restored."
    ;;
  original-calls|patched-calls|restored-calls)
    cd "$src/apps/client"
    specs=(tests/media.spec.js)
    if [[ $phase == original-calls ]]; then
      npm ci --ignore-scripts --no-audit --no-fund
      npx playwright install chromium
    elif [[ $phase == patched-calls ]]; then
      specs+=(tests/screen-ink.spec.js)
    fi
    TEST_URL="$url" TEST_MEDIA=1 TEST_P2P=1 npx playwright test "${specs[@]}" \
      --project=chromium --workers=1 --trace=off --reporter=list
    summary "- $phase: Chromium passed ${specs[*]} (SFU and P2P)"
    ;;
  cleanup)
    if [[ -f $work/stack.env ]]; then
      "${dc[@]}" down --volumes --timeout 35
      [[ -z $(docker volume ls -q --filter "label=com.docker.compose.project=$project") ]]
      [[ -z $(docker ps -aq --filter "label=com.docker.compose.project=$project") ]]
      summary "- Disposable Compose stack and volume removed."
    fi
    ;;
  *) fail "Unknown phase" ;;
esac
