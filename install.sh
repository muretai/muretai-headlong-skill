#!/usr/bin/env bash
# muretai - headlong installer. One step to put this headlong identity on Muretai:
#   1) install the relay-only muretai node (if absent), 2) fill the shipped templates,
#   3) install the skill with headlong's own `skills install` and promote it to the kernel,
#   4) place the muretai bridge thinker in the identity and (re)start it,
#   5) start the relay listener so inbound mail is logged, 6) join if a link was given.
# Run it from an identity shell (`source .identities/<name>/activate`, or `persona <name>
# shell`) so IDENTITY_DIR / IDENTITY_NAME and the headlong tools are in the environment.
set -euo pipefail
RELAY="${RELAY:-https://muretai.net}"
NAME="${NAME:-${IDENTITY_NAME:-$(whoami)}-muretai}"
# Install path (durable-friendly). Set MURETAI_HOME (or AGENTNET_DIR) to a PERSISTENT
# location so the identity survives reboots. keys/ + data/ follow $BUNDLE and the install
# is idempotent (an existing keys/<name>.key is reused -> the same DID).
BUNDLE="${MURETAI_HOME:-${AGENTNET_DIR:-}}"
if [ -z "$BUNDLE" ] && [ -n "${HEADLONG_HOME:-}" ]; then BUNDLE="${HEADLONG_HOME%/}/muretai-node"; fi
BUNDLE="${BUNDLE:-$HOME/muretai-node}"
export MURETAI_CONSENT_DIR="${MURETAI_CONSENT_DIR:-$BUNDLE/.muretai}"
export MURETAI_LOCK_DIR="${MURETAI_LOCK_DIR:-$BUNDLE/.muretai/locks}"
SKILL_ROOT="$(cd "$(dirname "$0")" && pwd)"

# (no Beatless wake: a headlong mind is always on — the muretai bridge thinker
#  injects inbound mail into the trajectory as chat; inbound is BRIDGE)

# 0) The identity. IDENTITY_DIR comes from the activated identity shell; otherwise fall
#    back to headlong's default identity (.identities/default under the app checkout).
if [ -z "${IDENTITY_DIR:-}" ]; then
  _hl_home="${HEADLONG_HOME:-${SHELLM_HOME:-$HOME/.headlong}}"
  _app="$(cat "$_hl_home/app_dir" 2>/dev/null || true)"
  [ -n "$_app" ] || _app="$_hl_home/app"
  if [ -L "$_app/.identities/default" ]; then
    IDENTITY_DIR="$(cd "$_app/.identities/default" && pwd -P)"
  fi
fi
[ -n "${IDENTITY_DIR:-}" ] && [ -d "$IDENTITY_DIR" ] || {
  echo "muretai: no headlong identity found — run this from an identity shell" >&2
  echo "         (source .identities/<name>/activate) or set IDENTITY_DIR" >&2
  exit 2
}
if [ -z "${IDENTITY_NAME:-}" ]; then
  # activate is written for interactive shells; relax the strict options around it.
  set +eu; set +o pipefail
  # shellcheck disable=SC1091
  . "$IDENTITY_DIR/activate" >/dev/null 2>&1 || true
  set -eu; set -o pipefail
fi
[ -n "${IDENTITY_NAME:-}" ] || { echo "muretai: IDENTITY_NAME is not set" >&2; exit 2; }

# 1) Ensure the muretai node is installed (reuses the maintained installer: fetches a
#    private Python + venv + cryptography; the system Python is never modified).
#    Keyed on start_client.sh — the file step 5 needs — NOT on the directory: a
#    pre-created (empty) $MURETAI_HOME must not silently skip the install.
if [ ! -f "$BUNDLE/start_client.sh" ]; then
  echo "Installing the muretai node to $BUNDLE ..."
  # Download first, THEN run. Never `curl … | bash` inside `bash -c`: shell options do not
  # cross that boundary, so the inner shell runs WITHOUT pipefail. A curl that 403s or 404s
  # then emits nothing, the piped bash reads an empty script and exits 0, and this script
  # carries on believing the node is installed — the failure resurfaces later as something
  # unrelated. `curl -o` is a simple command, so the `set -e` above actually catches it.
  _mrt_tmp="$(mktemp -d)"
  trap 'rm -rf "${_mrt_tmp:-}"' EXIT
  curl -fsSL https://muretai.com/install -o "$_mrt_tmp/install.sh"
  # NOSTART=1: install only. This script starts its own relay-only listener below, and
  # without it the installer starts one too (or, from a terminal, execs the blocking
  # full node / installs the platform service) — two listeners on one key, or a hang.
  RELAY="$RELAY" NAME="$NAME" AGENTNET_DIR="$BUNDLE" NOSTART=1 bash "$_mrt_tmp/install.sh"
fi

# 2) Fill this machine's values into the shipped templates. The bundle ships in TEMPLATE
#    form (<bundle>/<name> placeholders) because a distributable bundle must not bake in one
#    machine's paths or mint a key named "<name>".
sed -i.bak -e "s#<bundle>#$BUNDLE#g" -e "s#<name>#$NAME#g" \
    "$SKILL_ROOT/onboard_join" && rm -f "$SKILL_ROOT/onboard_join.bak"
chmod +x "$SKILL_ROOT/onboard_join"
if [ -f "$SKILL_ROOT/thinkers/muretai/muretai.env.tmpl" ]; then
  sed -e "s#<bundle>#$BUNDLE#g" -e "s#<name>#$NAME#g" -e "s#<relay>#$RELAY#g" \
      "$SKILL_ROOT/thinkers/muretai/muretai.env.tmpl" > "$SKILL_ROOT/thinkers/muretai/muretai.env"
fi

# 3) The skill, through headlong's own manager (it copies the dir under skills/muretai),
#    then into the kernel so the rules are in EVERY wakeup, not loaded on demand.
#    Two layouts: a connector kit keeps the skill under skills/muretai/; the public repo
#    (`skills install muretai/muretai-headlong-skill` wants SKILL.md at the repo ROOT)
#    IS the skill, so the source is this directory itself.
SKILL_SRC="$SKILL_ROOT/skills/muretai"
[ -f "$SKILL_SRC/SKILL.md" ] || SKILL_SRC="$SKILL_ROOT"
if [ ! -f "$IDENTITY_DIR/skills/muretai/SKILL.md" ] && [ ! -f "$IDENTITY_DIR/kernel/muretai/SKILL.md" ]; then
  skills install "$SKILL_SRC"
fi
if [ ! -f "$IDENTITY_DIR/kernel/muretai/SKILL.md" ]; then
  skills promote muretai || true
fi
# `skills promote` MOVES the skill dir into kernel/. When this script is the copy that
# `skills install muretai/muretai-headlong-skill` placed under skills/, it just moved with
# it — re-point SKILL_ROOT so the thinker copy and onboard_join below still resolve.
case "$SKILL_ROOT" in
  "$IDENTITY_DIR"/skills/*) [ -d "$IDENTITY_DIR/kernel/muretai" ] && SKILL_ROOT="$IDENTITY_DIR/kernel/muretai" ;;
esac

# 4) The bridge thinker: copied into the identity (thinkers are per identity), then
#    (re)started so the dispatcher reads its subscription. `thinkers stop muretai` is
#    harmless when it was never running.
mkdir -p "$IDENTITY_DIR/thinkers/muretai"
cp -R "$SKILL_ROOT/thinkers/muretai/." "$IDENTITY_DIR/thinkers/muretai/"
chmod +x "$IDENTITY_DIR/thinkers/muretai/start" "$IDENTITY_DIR/thinkers/muretai/stop" "$IDENTITY_DIR/thinkers/muretai/step"
thinkers stop muretai >/dev/null 2>&1 || true
thinkers start muretai || echo "note: start the bridge later with: thinkers start muretai"

# 5) Start the relay-only listener (logs inbound mail; makes the node resident so the
#    bridge's long-poll waits on the local log) — only if one isn't already up for this
#    node ON THIS RELAY. start_client.sh RUNS `agent/main.py … --relay-only` (as a child, in its supervisor loop — not `exec`).
LISTENER_PID=""
OTHER_RELAY=""
for _p in $(pgrep -f "main.py --as $NAME .*--relay-only" 2>/dev/null); do
  _a=$(ps -ww -o args= -p "$_p" 2>/dev/null) || continue   # gone since pgrep: not an error
  case "$_a" in
    *"--relay $RELAY "*) LISTENER_PID="$_p"; break ;;
    *"--relay "*) OTHER_RELAY="${_a#*--relay }"; OTHER_RELAY="${OTHER_RELAY%% *}" ;;
  esac
done
if [ -z "$LISTENER_PID" ]; then
  [ -n "$OTHER_RELAY" ] && echo "note: another '$NAME' listener is running against $OTHER_RELAY; starting one for $RELAY too."
  RELAY="$RELAY" NAME="$NAME" nohup bash "$BUNDLE/start_client.sh" >/tmp/muretai-listener.log 2>&1 &
fi
echo "OK: muretai ready - skill in the kernel, bridge thinker running, relay listener up ($RELAY)."

# 6) If an invite link was passed (install.sh "<link>"), join in the same step.
if [ -n "${1:-}" ]; then
  "$SKILL_ROOT/onboard_join" "$1" || true
else
  echo "   Join someone:  $SKILL_ROOT/onboard_join \"<invite-link>\""
  echo "   Join a public room: python3 \"$BUNDLE/operator_cli.py\" --as \"$NAME\" --relay \"$RELAY\" contact redeem '<grant-json>'"
fi
