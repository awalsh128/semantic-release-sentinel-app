#!/usr/bin/env bash
# Deploy the app to Cloudflare Containers and set its secrets.
# See docs/cloudflare-deploy.md.
#
# Secrets are read with hidden input (or from a file), passed to wrangler on stdin, and never
# printed, logged, put in argv or written to disk. A generated webhook secret goes to the
# clipboard, not the screen.
#
# Usage: scripts/cloudflare-setup.sh

set -euo pipefail
set +x # a trace would print the secrets

# shellcheck source=vendor/scripts-common/all.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/vendor/scripts-common/all.sh"

cd "$(path_script_dir)/../cloudflare"
CONFIG="wrangler.jsonc"

# Pinned so every run uses the version this was tested with; npx fetches it on first use.
# Bump it by hand when you want a newer wrangler.
WRANGLER_VERSION="4.166.0"
wrangler() { npx --yes "wrangler@$WRANGLER_VERSION" "$@"; }

# copy_to_clipboard: copies stdin to the clipboard; fails when no clipboard tool is installed.
copy_to_clipboard() {
  local tool
  tool="$(cmd_first_of wl-copy xclip pbcopy clip.exe)" || return 1
  case "$tool" in
    xclip) xclip -selection clipboard ;;
    *) "$tool" ;;
  esac
}

# put_secret NAME: reads the value from stdin; sends it to wrangler without echoing.
put_secret() {
  wrangler secret put "$1" --config "$CONFIG" >/dev/null || console_die "could not set $1"
  printf '  set %s\n' "$1"
}

# already_set NAME: succeeds if the Worker has a secret by that name.
already_set() { printf '%s' "$SECRETS" | grep -q "\"name\": *\"$1\""; }

# keep_existing NAME: true if the secret exists and the user doesn't want to replace it.
keep_existing() {
  already_set "$1" || return 1
  ! prompt_confirm "  $1 is already set. Replace it?"
}

[[ -t 0 ]] || console_die "run this in an interactive terminal: it prompts for secrets and a browser login, and there is no terminal attached here"
cmd_require npx "Install node and npm."
docker info >/dev/null 2>&1 || console_die "Docker isn't running; wrangler needs it to build the image"
if ! docker buildx version >/dev/null 2>&1; then
  case "$(uname -s)" in
    Darwin) hint="brew install docker-buildx" ;;
    *) hint="sudo apt install docker-buildx (or docker-buildx-plugin, from Docker's apt repository)" ;;
  esac
  console_die "the Docker buildx plugin is missing and wrangler needs it to build the image. Install it with: $hint"
fi

echo "1/4 Cloudflare login"
if ! wrangler whoami >/dev/null 2>&1; then
  wrangler login || console_die "Cloudflare login failed"
  wrangler whoami >/dev/null 2>&1 || console_die "still not logged in to Cloudflare"
fi

echo "2/4 Deploy (builds the image; this takes a few minutes)"
tempdir_make_file DEPLOY_LOG
wrangler deploy --config "$CONFIG" 2>&1 | tee "$DEPLOY_LOG"
WORKER_URL=$(grep -Eo 'https://[A-Za-z0-9.-]+\.workers\.dev' "$DEPLOY_LOG" | head -n1 || true)

echo "3/4 Secrets"
SECRETS=$(wrangler secret list --config "$CONFIG" 2>/dev/null || true)

if ! keep_existing APP_ID; then
  read -r -p "  GitHub App ID (not secret): " app_id
  [[ "$app_id" =~ ^[0-9]+$ ]] || console_die "the App ID is a number"
  printf '%s' "$app_id" | put_secret APP_ID
fi

if ! keep_existing WEBHOOK_SECRET; then
  generated=""
  if cmd_exists openssl && prompt_confirm "  Generate a webhook secret and copy it to the clipboard?" y; then
    generated=$(openssl rand -hex 32)
    if printf '%s' "$generated" | copy_to_clipboard; then
      prompt_pause '  Copied. Paste it into the GitHub App'\''s "Webhook secret" field now, then press Enter.'
      printf '%s' "$generated" | put_secret WEBHOOK_SECRET
    else
      generated=""
      echo "  No clipboard tool found, so enter your own secret instead."
    fi
  fi
  if [[ -z "$generated" ]]; then
    read -rs -p "  Webhook secret (hidden; must match the GitHub App): " webhook_secret
    printf '\n'
    [[ -n "$webhook_secret" ]] || console_die "the webhook secret can't be empty"
    printf '%s' "$webhook_secret" | put_secret WEBHOOK_SECRET
    unset webhook_secret
  fi
  unset generated
fi

if ! keep_existing PRIVATE_KEY; then
  read -r -e -p "  Path to the GitHub App private key (.pem): " key_path
  key_path="${key_path/#\~/$HOME}"
  [[ -f "$key_path" ]] || console_die "no such file: $key_path"
  head -n1 "$key_path" | grep -q -- '-----BEGIN' || console_die "that doesn't look like a PEM private key"
  put_secret PRIVATE_KEY < "$key_path"
fi

echo "4/4 Finish in GitHub"
if [[ -n "$WORKER_URL" ]]; then
  echo "  Set the App's Webhook URL to: $WORKER_URL/api/github/webhooks"
else
  echo "  Set the App's Webhook URL to: https://<your-worker-url>/api/github/webhooks"
fi
echo "  Then check Recent Deliveries on the App's Advanced tab, and run: npx wrangler tail"
echo "  A running container keeps the secrets it started with; the first request after a"
echo "  restart picks up new values."
