#!/usr/bin/env bash
#
# n8n: self-hosted workflow automation, as an optional Docker extra.
#
# n8n is fair-code under the Sustainable Use License, which is not an OSI
# licence: self-hosting is free, but resale and hosted-service use are
# restricted. That is why this stays opt-in rather than part of the default
# image.
#
# It is optional for a second reason: unlike the CLI tools in the earlier
# optional-tools block, n8n is a long-running web service with its own account
# system and database. Installing it changes what the host is, so it asks
# first.
#
# n8n 3.x ships only as a container; the npm distribution ended with 3.0. The
# image is pinned by tag and digest because a plain "pull latest" would let an
# unrelated pull silently migrate the database under a running install.
#
# Upstream's "Assistant sandbox" stack is deliberately not deployed: it needs a
# privileged Docker-in-Docker runner plus 4 GB RAM and 2 vCPUs, which is not a
# sensible workload for a Pi.
#
# Sourced by install.sh; relies on section from the installer. Every helper
# prints to stdout and has no side effects, so the test suite can exercise the
# policy without Docker, a network or a real stack.

N8N_STACK_DIR="${SHIPPI_N8N_STACK_DIR:-$HOME/stacks/n8n}"
N8N_IMAGE_REF="docker.n8n.io/n8nio/n8n:3.5.4@sha256:711ef4abc9c40831af146ee4ee462761af299e24b204d05544f1f95acb325da2"
N8N_HOST_PORT="${SHIPPI_N8N_PORT:-5678}"
# Compose project name, used as -p. Pinned so the stack can be inspected from
# any directory and a second checkout cannot accidentally adopt its volumes.
N8N_PROJECT="n8n"

# First IPv4 address Tailscale reports, or nothing.
#
# tailscale may be installed but not running (no tailscaled), so both "absent"
# and "failed" mean "no tailnet address". A loopback-only install is still
# usable, and an optional extra must not fail because the network is down.
_n8n_tailnet_ip() {
  command -v tailscale >/dev/null 2>&1 || return 0
  tailscale ip -4 2>/dev/null | awk 'NF { print; exit }' || true
  return 0
}

# Host timezone from /etc/timezone, falling back to Etc/UTC.
#
# Only the first line is used: the file is normally one line, but a stray blank
# line would otherwise become a broken compose environment value.
_n8n_timezone() {
  local tz=""

  if [ -r /etc/timezone ]; then
    tz="$(head -n 1 /etc/timezone 2>/dev/null || true)"
  fi

  if [ -n "$tz" ]; then
    printf '%s\n' "$tz"
  else
    printf '%s\n' "Etc/UTC"
  fi
}

# The compose file. Policy only: no filesystem or network access.
#
# The port is always published on loopback. When a tailnet address exists it is
# added as a second binding, never 0.0.0.0: n8n has no HTTPS of its own, and a
# LAN-wide plain-HTTP workflow server is not something an installer should
# create by default.
_n8n_compose_yaml() {
  local tailnet_ip="$1"
  local port="$2"
  local ports

  if [ -n "$tailnet_ip" ]; then
    ports="      - \"127.0.0.1:${port}:5678\"
      - \"${tailnet_ip}:${port}:5678\""
  else
    ports="      - \"127.0.0.1:${port}:5678\""
  fi

  printf '%s\n' \
    "services:" \
    "  n8n:" \
    "    image: ${N8N_IMAGE_REF}" \
    "    container_name: n8n" \
    "    restart: unless-stopped" \
    "    ports:" \
    "${ports}" \
    "    environment:" \
    "      N8N_ENCRYPTION_KEY: \${N8N_ENCRYPTION_KEY}" \
    "      TZ: \${TZ}" \
    "      GENERIC_TIMEZONE: \${GENERIC_TIMEZONE}" \
    "      # N8N_SECURE_COOKIE=false is only acceptable because this port is bound" \
    "      # to loopback and the tailnet, never the LAN. Flip it to true the day" \
    "      # n8n goes behind HTTPS." \
    "      N8N_SECURE_COOKIE: \"false\"" \
    "      N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS: \"true\"" \
    "      N8N_DIAGNOSTICS_ENABLED: \"false\"" \
    "      N8N_VERSION_NOTIFICATIONS_ENABLED: \"false\"" \
    "      N8N_PERSONALIZATION_ENABLED: \"false\"" \
    "      N8N_HOST: \${N8N_HOST}" \
    "      N8N_WEBHOOK_URL: \${N8N_WEBHOOK_URL}" \
    "    volumes:" \
    "      - \"n8n-data:/home/node/.n8n\"" \
    "    healthcheck:" \
    "      # The image ships /usr/bin/wget; curl is not guaranteed inside it." \
    "      test: [\"CMD\", \"wget\", \"-q\", \"--spider\", \"http://127.0.0.1:5678/healthz\"]" \
    "      start_period: 30s" \
    "      interval: 30s" \
    "      timeout: 5s" \
    "      retries: 3" \
    "" \
    "volumes:" \
    "  n8n-data:"
}

# The .env file that compose auto-loads from the stack directory.
#
# Values with ':' or '/' are valid unquoted in compose's .env parser. Adding
# quotes here would make them part of the value, so do not "fix" this.
_n8n_env_file() {
  local key="$1"
  local tailnet_ip="$2"
  local port="$3"
  local tz host webhook

  tz="$(_n8n_timezone)"

  if [ -n "$tailnet_ip" ]; then
    host="$tailnet_ip"
    webhook="http://${tailnet_ip}:${port}/"
  else
    host="localhost"
    webhook="http://localhost:${port}/"
  fi

  printf 'N8N_ENCRYPTION_KEY=%s\nTZ=%s\nGENERIC_TIMEZONE=%s\nN8N_HOST=%s\nN8N_WEBHOOK_URL=%s\n' \
    "$key" "$tz" "$tz" "$host" "$webhook"
}

install_optional_n8n() {
  section "Optional n8n..."

  local tailnet_ip port port_canon key compose_tmp env_tmp ready attempt repair preserved

  # Every guard below skips with one clear line and returns 0. An optional web
  # service must never be able to abort a working host's install.
  if ! command -v docker >/dev/null 2>&1; then
    echo "Skipping n8n (docker not found; install docker with the compose plugin)."
    return 0
  fi

  # `docker compose` is a plugin, not part of the docker CLI package on every
  # distro. Without it the stack file is useless.
  if ! docker compose version >/dev/null 2>&1; then
    echo "Skipping n8n (the docker compose plugin is not available)."
    return 0
  fi

  # A non-numeric or privileged port would be pasted straight into the compose
  # "ports" list, where a stray character becomes YAML the daemon cannot parse,
  # and docker cannot bind <1024 as a normal user.
  if ! [[ $N8N_HOST_PORT =~ ^[0-9]+$ ]]; then
    echo "Skipping n8n (SHIPPI_N8N_PORT must be an unprivileged port number, got '$N8N_HOST_PORT')."
    return 0
  fi
  # Strip leading zeros into a canonical string first. Bash wraps an integer
  # that overflows rather than failing, so a huge value would reach the range
  # check as a different (valid) port; rejecting on length avoids that. An
  # all-zero value becomes empty here. Bash reads a leading zero as octal, so
  # 01024 would compare as 532 and 01099 would die on "value too great for
  # base"; the canonical string is converted once, in base 10.
  port_canon="${N8N_HOST_PORT#"${N8N_HOST_PORT%%[!0]*}"}"
  if [ -z "$port_canon" ] || [ "${#port_canon}" -gt 5 ]; then
    echo "Skipping n8n (SHIPPI_N8N_PORT must be an unprivileged port number, got '$N8N_HOST_PORT')."
    return 0
  fi
  port=$((10#$port_canon))
  if (( port < 1024 || port > 65535 )); then
    echo "Skipping n8n (SHIPPI_N8N_PORT must be an unprivileged port number, got '$N8N_HOST_PORT')."
    return 0
  fi

  # A fresh install often has docker installed but the user not yet in the
  # docker group. sudo would create root-owned stack files the user cannot
  # manage afterwards, so skip and let the post-login re-run do it.
  if ! docker info >/dev/null 2>&1; then
    echo "Skipping n8n (cannot reach the Docker daemon; log out and back in, then re-run the installer)."
    return 0
  fi

  # Idempotence: the stack is user-owned after the first install. A reinstall
  # must not undo a machine-side edit, rotate the key or restart the container.
  # Both files must exist: a compose.yaml without .env is a failed install, not
  # a finished one, and must stay repairable.
  if [ -e "$N8N_STACK_DIR/compose.yaml" ] && [ -e "$N8N_STACK_DIR/.env" ]; then
    echo "n8n already installed at $N8N_STACK_DIR; leaving it alone"
    return 0
  fi

  if ! command -v gum >/dev/null 2>&1; then
    echo "Skipping n8n (gum not found)."
    return 0
  fi

  # gum confirm reads /dev/tty. Without one (a piped install, a cron run) the
  # redirect would fail with a raw bash error, so decide "no" up front.
  if ! { : </dev/tty; } 2>/dev/null; then
    echo "Skipping n8n (no tty for the prompt)."
    return 0
  fi

  if ! gum confirm "Install n8n (self-hosted workflow automation, Docker)?" </dev/tty; then
    return 0
  fi

  if ! mkdir -p "$N8N_STACK_DIR"; then
    echo "Error: could not create $N8N_STACK_DIR for n8n" >&2
    return 0
  fi
  if ! chmod 0755 "$N8N_STACK_DIR"; then
    echo "Error: could not set permissions on $N8N_STACK_DIR" >&2
    return 0
  fi

  tailnet_ip="$(_n8n_tailnet_ip)"

  # Repair, do not reinstall: compose.yaml may carry a machine-side edit, so
  # when only .env is missing we write that file and leave compose.yaml alone.
  repair=0
  if [ -e "$N8N_STACK_DIR/compose.yaml" ]; then
    repair=1
    echo "n8n stack at $N8N_STACK_DIR is missing .env; repairing"
    # The preserved file is the source of truth for what is actually published,
    # so .env and the health check must use its port, not the requested default.
    preserved="$(sed -n 's|.*127\.0\.0\.1:\([0-9]\+\):5678.*|\1|p' "$N8N_STACK_DIR/compose.yaml" | head -n 1)"
    if [ -n "$preserved" ]; then
      port="$preserved"
    fi
  fi

  # Write .env before compose.yaml. If a later write fails, the next run can
  # still finish the stack; the reverse order used to leave a compose.yaml that
  # the guard mistook for a finished install.
  #
  # The key is what decrypts credentials already in the data volume, so an
  # existing .env is never rewritten even if only compose.yaml went missing.
  if [ ! -e "$N8N_STACK_DIR/.env" ]; then
    # The key is bound to the settings saved in the data volume: n8n refuses to
    # start when the environment key differs from the one its settings were
    # created with. A missing .env plus an existing volume means the original
    # key is gone, and a freshly generated one cannot decrypt that volume, so
    # stop instead of writing an unrecoverable stack.
    if docker volume inspect "${N8N_PROJECT}_n8n-data" >/dev/null 2>&1; then
      echo "Error: $N8N_STACK_DIR/.env is missing but the data volume ${N8N_PROJECT}_n8n-data exists; a new key cannot decrypt it. Restore .env from backup before re-running the installer." >&2
      return 0
    fi
    if ! command -v openssl >/dev/null 2>&1; then
      echo "Error: openssl not found; cannot generate the n8n encryption key" >&2
      return 0
    fi
    if ! key="$(openssl rand -hex 32)" || [ -z "$key" ]; then
      echo "Error: could not generate the n8n encryption key" >&2
      return 0
    fi

    env_tmp="$N8N_STACK_DIR/.env.tmp.$$"
    # Write to a temp file and rename, so a half-written .env can never pair a
    # new key with an old data volume.
    if ! ( umask 077; _n8n_env_file "$key" "$tailnet_ip" "$port" >"$env_tmp" ); then
      rm -f "$env_tmp"
      echo "Error: could not write $N8N_STACK_DIR/.env" >&2
      return 0
    fi
    if ! chmod 0600 "$env_tmp"; then
      rm -f "$env_tmp"
      echo "Error: could not set permissions on $env_tmp" >&2
      return 0
    fi
    # mv -n: if a concurrent run won the race, abandon our temp file rather
    # than replacing the only key that can decrypt the volume.
    if ! mv -n "$env_tmp" "$N8N_STACK_DIR/.env"; then
      rm -f "$env_tmp"
      echo "Error: could not install $N8N_STACK_DIR/.env" >&2
      return 0
    fi
    rm -f "$env_tmp"
  fi

  # A repair keeps the user's compose.yaml; only a fresh install writes one.
  if [ "$repair" -eq 0 ]; then
    compose_tmp="$N8N_STACK_DIR/.compose.yaml.tmp.$$"
    # umask 022 here, not the caller's: compose.yaml is readable configuration,
    # while .env above holds the encryption key.
    if ! ( umask 022; _n8n_compose_yaml "$tailnet_ip" "$port" >"$compose_tmp" ); then
      rm -f "$compose_tmp"
      echo "Error: could not write $N8N_STACK_DIR/compose.yaml" >&2
      return 0
    fi
    if ! chmod 0644 "$compose_tmp"; then
      rm -f "$compose_tmp"
      echo "Error: could not set permissions on $compose_tmp" >&2
      return 0
    fi
    if ! mv -f "$compose_tmp" "$N8N_STACK_DIR/compose.yaml"; then
      rm -f "$compose_tmp"
      echo "Error: could not install $N8N_STACK_DIR/compose.yaml" >&2
      return 0
    fi
  fi

  if ! ( cd "$N8N_STACK_DIR" && docker compose -p "$N8N_PROJECT" --project-directory "$N8N_STACK_DIR" up -d ); then
    echo "Error: docker compose could not start n8n; files kept in $N8N_STACK_DIR" >&2
    return 0
  fi

  ready=0
  attempt=0
  while [ "$attempt" -lt 30 ]; do
    if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:${port}/healthz" >/dev/null 2>&1; then
      ready=1
      break
    fi
    attempt=$((attempt + 1))
    if [ "$attempt" -lt 30 ]; then
      sleep 2
    fi
  done

  if [ "$ready" -eq 1 ]; then
    echo "✓ n8n ${port} ready - first visit creates the owner account"
  else
    echo "Warning: the n8n container is running, but http://127.0.0.1:${port}/healthz did not answer within 60s; check \`docker compose -p ${N8N_PROJECT} logs n8n\`." >&2
  fi

  if [ -n "$tailnet_ip" ]; then
    printf '%s\n' "http://${tailnet_ip}:${port}/"
  else
    printf '%s\n' "http://localhost:${port}/"
  fi
}
