# Nyaya Setu provisioning helpers (sourced by ./ns and the tests).
# Everything lives under $NS_HOME (default /opt/nyayasetu):
#   src/             the v5-India source (built from here); src/.ns-version names it
#   base.env         secrets shared by every firm (AI keys, SMTP, GCP, backups)
#   secrets/gcp.json Google service account (Type 1/2 only; a Type 3 VM uses its
#                    attached service account instead and has no key file)
#   console/.env     the console's own settings
#   firms/<sub>/.env one firm (mode 600): NS_VERSION, secrets, NS_CONSOLE_KEY
#   versions         built versions, newest first
: "${NS_HOME:=/opt/nyayasetu}"
NS_SRC="$NS_HOME/src"
NS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NS_DOMAIN_ROOT="${NS_DOMAIN_ROOT:-nyayasetu.councilgpt.com}"
TRAEFIK="${NS_TRAEFIK:-councilgpt-traefik-1}"
RESERVED=" www console admin api app pb voice traefik mail smtp status nyayasetu static assets cdn auth login platform help support ns "

die() { echo "ns: $*" >&2; exit 1; }
log() { echo "[ns $(date -u +%H:%M:%S)] $*" >&2; }

validate_sub() {
  local s="$1"
  [[ "$s" =~ ^[a-z][a-z0-9-]{1,30}[a-z0-9]$ ]] || die "'$s': use 3 to 32 lowercase letters, digits or single dashes, starting with a letter"
  [[ "$s" != *--* ]] || die "'$s': no double dashes"
  [[ "$RESERVED" != *" $s "* ]] || die "'$s' is reserved"
  [ ! -e "$NS_HOME/firms/$s" ] || die "'$s' is already in use"
}

gen_secret() { head -c 64 /dev/urandom | base64 | tr -d '/+=\n' | head -c 48; }

firm_env() { echo "$NS_HOME/firms/$1/.env"; }
env_get() { { grep -E "^$2=" "$1" 2>/dev/null || true; } | tail -1 | cut -d= -f2-; }
env_set() {
  local f="$1" k="$2" v="$3"
  if grep -qE "^$k=" "$f"; then sed -i.bak "s|^$k=.*|$k=$v|" "$f" && rm -f "$f.bak"; else echo "$k=$v" >>"$f"; fi
}

free_kb() { df -Pk "$NS_HOME" | awk 'NR==2{print $4}'; }

compose_firm() {
  local sub="$1"; shift
  local files=(-f "$NS_DIR/firm.compose.yml")
  # A Type 3 VM authenticates with its attached service account (ADC) and has
  # no key file. The startup script leaves this marker, so the overlay applies
  # to every command that touches the firm, on the first boot and later.
  if [ -f "$NS_HOME/.gcp-adc" ]; then
    [ -f "$NS_DIR/firm.type3.compose.yml" ] || die "$NS_DIR/firm.type3.compose.yml is missing from the source checkout"
    files+=(-f "$NS_DIR/firm.type3.compose.yml")
  fi
  docker compose -p "ns-$sub" "${files[@]}" --env-file "$NS_HOME/base.env" --env-file "$(firm_env "$sub")" "$@"
}

net_connect() { # network container: idempotent
  docker network inspect "$1" --format '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null | tr ' ' '\n' | grep -qx "$2" || docker network connect "$1" "$2" 2>/dev/null || true
}

wait_healthy() { # container [seconds]
  local c="$1" t="${2:-900}" s
  for ((i = 0; i < t; i += 5)); do
    s=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$c" 2>/dev/null || echo missing)
    [ "$s" = healthy ] && return 0
    [ "$s" = missing ] && [ "$i" -gt 60 ] && return 1
    sleep 5
  done
  return 1
}

wait_app() { # sub [seconds]: the firm's app answers inside its container
  local c="ns-$1-app" t="${2:-900}"
  for ((i = 0; i < t; i += 5)); do
    docker exec "$c" node -e "fetch('http://127.0.0.1:3000/api/version').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null && return 0
    sleep 5
  done
  return 1
}

latest_version() { head -1 "$NS_HOME/versions" 2>/dev/null; }

# Every firm name a command takes: a plain subdomain, never a path.
need_sub() { [[ "${1:-}" =~ ^[a-z][a-z0-9-]{1,30}[a-z0-9]$ ]] && [[ "$1" != *--* ]] || die "'${1:-}' is not a firm name"; }
