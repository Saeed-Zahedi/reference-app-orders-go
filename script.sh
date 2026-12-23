#!/usr/bin/env bash
# oms.sh - build, start, stop and check the Temporal OMS as separate processes.
#
# Parts it manages:
#   Temporal dev server   localhost:7233 (gRPC), UI on localhost:8080
#   MongoDB container     oms-mongo, localhost:27017
#   7 OMS services        api-order :8082, api-shipment :8083, api-billing :8081, api-fraud :8084,
#                         worker-order, worker-shipment, worker-billing
#
# Usage:
#   ./oms.sh build                 build bin/oms
#   ./oms.sh start                 start Temporal, MongoDB and all 7 services (builds if needed)
#   ./oms.sh stop                  stop everything this script started
#   ./oms.sh status                show what is running, ports, queue stats
#   ./oms.sh restart [service]     restart everything, or one service (e.g. api-order)
#   ./oms.sh logs <name>           follow a log (service name, or "temporal")
#   ./oms.sh test                  run smoke-test.sh (one full order)
#
# Settings (environment variables):
#   TEMPORAL_MODE=dev|external     dev (default): start "temporal server start-dev";
#                                  external: use a Temporal that is already running
#                                  (e.g. the multi-role Docker stack) at TEMPORAL_ADDRESS
#   TEMPORAL_ADDRESS               default localhost:7233
#   TEMPORAL_DB                    dev-server state file (default run/temporal.db; set to "" for in-memory)
#   MONGO_URL                      default mongodb://localhost:27017
#   ENC_KEY                        payload encryption key id (default supersecretkey)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$ROOT/bin/oms"
RUN_DIR="$ROOT/run"
LOG_DIR="$ROOT/logs"

TEMPORAL_MODE="${TEMPORAL_MODE:-dev}"
export TEMPORAL_ADDRESS="${TEMPORAL_ADDRESS:-localhost:7233}"
export MONGO_URL="${MONGO_URL:-mongodb://localhost:27017}"
TEMPORAL_DB="${TEMPORAL_DB-$RUN_DIR/temporal.db}"
ENC_KEY="${ENC_KEY:-supersecretkey}"
MONGO_CONTAINER="oms-mongo"
MONGO_IMAGE="mongo:6"

# name | mode | service | port ("-" = no port)
SERVICES=(
  "api-order|api|order|8082"
  "api-shipment|api|shipment|8083"
  "api-billing|api|billing|8081"
  "api-fraud|api|fraud|8084"
  "worker-order|worker|order|-"
  "worker-shipment|worker|shipment|-"
  "worker-billing|worker|billing|-"
)

if [ -t 1 ]; then G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'; else G=; R=; Y=; B=; N=; fi
info() { echo "${B}==>${N} $*"; }
ok()   { echo "  ${G}OK${N}   $*"; }
bad()  { echo "  ${R}FAIL${N} $*"; }
warn() { echo "  ${Y}WARN${N} $*"; }

SELF="./$(basename "$0")"

port_owner() { # best-effort: "pid/command" listening on a port
  local o; o=$(ss -ltnpH "sport = :$1" 2>/dev/null | sed -n 's/.*users:((\("[^"]*",pid=[0-9]*\).*/\1/p' | head -n1)
  echo "${o:-unknown (try: sudo ss -ltnp 'sport = :$1')}"
}

port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

wait_port() { # port seconds label
  local p=$1 t=$2 label=$3 i
  for ((i = 0; i < t; i++)); do port_open "$p" && return 0; sleep 1; done
  bad "$label did not open port $p within ${t}s"; return 1
}

pid_of()   { [ -f "$RUN_DIR/$1.pid" ] && cat "$RUN_DIR/$1.pid"; }
is_alive() { local pid; pid=$(pid_of "$1") && [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; }

temporal_host_port() { echo "${TEMPORAL_ADDRESS##*:}"; }

# ---------------------------------------------------------------- build
cmd_build() {
  command -v go >/dev/null || { bad "go not found"; exit 1; }
  info "Building $BIN"
  mkdir -p "$ROOT/bin"
  (cd "$ROOT" && go build -o "$BIN" ./cmd/oms) && ok "built $(du -h "$BIN" | cut -f1) binary" || { bad "build failed"; exit 1; }
}

# ---------------------------------------------------------------- temporal
start_temporal() {
  local port; port=$(temporal_host_port)
  if [ "$TEMPORAL_MODE" = "external" ]; then
    info "Temporal (external) at $TEMPORAL_ADDRESS"
    port_open "$port" && ok "reachable" || { bad "nothing listening on $TEMPORAL_ADDRESS"; return 1; }
    return 0
  fi
  info "Temporal dev server"
  if is_alive temporal; then ok "already running (pid $(pid_of temporal))"; return 0; fi
  if port_open "$port"; then warn "port $port already used by $(port_owner "$port"); using it as Temporal (stop it to let this script manage Temporal)"; return 0; fi
  command -v temporal >/dev/null || { bad "temporal CLI not found (install: curl -sSf https://temporal.download/cli.sh | sh)"; return 1; }
  local args=(server start-dev --ui-port 8080)
  [ -n "$TEMPORAL_DB" ] && args+=(--db-filename "$TEMPORAL_DB")
  nohup setsid temporal "${args[@]}" >"$LOG_DIR/temporal.log" 2>&1 &
  echo $! >"$RUN_DIR/temporal.pid"
  wait_port "$port" 60 "Temporal" || return 1
  # wait until the default namespace answers
  local i
  for ((i = 0; i < 30; i++)); do
    temporal operator namespace describe --namespace default --address "$TEMPORAL_ADDRESS" >/dev/null 2>&1 && break
    sleep 1
  done
  ok "running (pid $(pid_of temporal)), UI http://localhost:8080"
}

stop_temporal() {
  [ "$TEMPORAL_MODE" = "external" ] && return 0
  stop_pid temporal
}

# ---------------------------------------------------------------- mongo
start_mongo() {
  info "MongoDB"
  command -v docker >/dev/null || { bad "docker not found"; return 1; }
  if [ "$(docker inspect -f '{{.State.Running}}' "$MONGO_CONTAINER" 2>/dev/null)" = "true" ]; then
    ok "already running ($MONGO_CONTAINER)"
  elif docker inspect "$MONGO_CONTAINER" >/dev/null 2>&1; then
    docker start "$MONGO_CONTAINER" >/dev/null && ok "started existing container $MONGO_CONTAINER"
  else
    docker run -d --name "$MONGO_CONTAINER" -p 27017:27017 "$MONGO_IMAGE" >/dev/null && ok "created $MONGO_CONTAINER"
  fi
  wait_port 27017 30 "MongoDB"
}

stop_mongo() {
  if [ "$(docker inspect -f '{{.State.Running}}' "$MONGO_CONTAINER" 2>/dev/null)" = "true" ]; then
    docker stop "$MONGO_CONTAINER" >/dev/null && ok "stopped $MONGO_CONTAINER (data kept; 'docker rm $MONGO_CONTAINER' to delete)"
  fi
}

# ---------------------------------------------------------------- services
start_service() { # entry
  local name mode svc port
  IFS='|' read -r name mode svc port <<<"$1"
  if is_alive "$name"; then ok "$name already running (pid $(pid_of "$name"))"; return 0; fi
  if [ "$port" != "-" ] && port_open "$port"; then
    bad "$name: port $port is already used by another process: $(port_owner "$port")"
    echo "       stop it first (e.g. pkill -f 'bin/oms'), then run: $SELF start"
    return 1
  fi
  nohup setsid "$BIN" "$mode" -k "$ENC_KEY" -s "$svc" >"$LOG_DIR/$name.log" 2>&1 &
  echo $! >"$RUN_DIR/$name.pid"
  if [ "$port" != "-" ]; then
    wait_port "$port" 20 "$name" || { tail -n 5 "$LOG_DIR/$name.log"; return 1; }
    sleep 0.5
    is_alive "$name" || { bad "$name exited"; tail -n 5 "$LOG_DIR/$name.log"; return 1; }
    ok "$name pid $(pid_of "$name") on :$port"
  else
    sleep 1
    is_alive "$name" && ok "$name pid $(pid_of "$name")" || { bad "$name exited"; tail -n 5 "$LOG_DIR/$name.log"; return 1; }
  fi
}

stop_pid() { # name
  local name=$1 pid i
  pid=$(pid_of "$name") || return 0
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
    for ((i = 0; i < 10; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    kill -0 "$pid" 2>/dev/null && { kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null; }
    ok "stopped $name (pid $pid)"
  fi
  rm -f "$RUN_DIR/$name.pid"
}

find_entry() { local e; for e in "${SERVICES[@]}"; do [ "${e%%|*}" = "$1" ] && { echo "$e"; return 0; }; done; return 1; }

# ---------------------------------------------------------------- commands
cmd_start() {
  mkdir -p "$RUN_DIR" "$LOG_DIR"
  [ -x "$BIN" ] || cmd_build
  start_temporal || exit 1
  start_mongo || exit 1
  info "OMS services (logs in $LOG_DIR)"
  local e failed=0
  for e in "${SERVICES[@]}"; do start_service "$e" || failed=1; done
  echo
  [ $failed -eq 0 ] && info "${G}System is up.${N} Try: $SELF status   or   $SELF test" \
                    || info "${R}Some services failed to start.${N} See $SELF status and logs/"
}

cmd_stop() {
  info "Stopping OMS services"
  local i
  for ((i = ${#SERVICES[@]} - 1; i >= 0; i--)); do stop_pid "${SERVICES[$i]%%|*}"; done
  info "Stopping MongoDB"; stop_mongo
  if [ "$TEMPORAL_MODE" = "dev" ]; then info "Stopping Temporal dev server"; stop_temporal; fi
  info "Stopped."
}

cmd_restart() {
  if [ $# -eq 0 ]; then cmd_stop; echo; cmd_start; return; fi
  local entry; entry=$(find_entry "$1") || { bad "unknown service '$1' (one of: $(printf '%s ' "${SERVICES[@]%%|*}"))"; exit 1; }
  mkdir -p "$RUN_DIR" "$LOG_DIR"
  info "Restarting $1"; stop_pid "$1"; start_service "$entry"
}

cmd_status() {
  local port; port=$(temporal_host_port)
  printf "${B}%-20s %-8s %-8s %s${N}\n" "PART" "PID" "PORT" "STATE"
  # temporal
  local tpid="-" tstate
  if [ "$TEMPORAL_MODE" = "dev" ] && is_alive temporal; then tpid=$(pid_of temporal); fi
  if port_open "$port"; then
    if [ "$TEMPORAL_MODE" = "dev" ] && [ "$tpid" = "-" ]; then tstate="${Y}up, NOT started by this script${N}"; else tstate="${G}up${N}"; fi
  else tstate="${R}down${N}"; fi
  printf "%-20s %-8s %-8s %s\n" "temporal ($TEMPORAL_MODE)" "$tpid" "$port" "$tstate"
  # mongo
  local mstate="${R}down${N}"
  [ "$(docker inspect -f '{{.State.Running}}' "$MONGO_CONTAINER" 2>/dev/null)" = "true" ] && mstate="${G}up${N} (container)"
  printf "%-20s %-8s %-8s %s\n" "mongodb" "-" "27017" "$mstate"
  # services
  local e name mode svc p pid state
  for e in "${SERVICES[@]}"; do
    IFS='|' read -r name mode svc p <<<"$e"
    pid=$(pid_of "$name" 2>/dev/null); pid=${pid:--}
    if is_alive "$name"; then
      if [ "$p" = "-" ] || port_open "$p"; then state="${G}up${N}"; else state="${Y}running, port closed${N}"; fi
    elif [ "$p" != "-" ] && port_open "$p"; then
      state="${Y}down, but port used by another process${N}"; pid="-"
    else
      state="${R}down${N}"; pid="-"
    fi
    printf "%-20s %-8s %-8s %s\n" "$name" "$pid" "$p" "$state"
  done
  # queue stats
  local others
  others=$(pgrep -fa 'bin/oms (api|worker)' | awk -v ours="$(cat "$RUN_DIR"/*.pid 2>/dev/null | tr '\n' ' ')" \
    'BEGIN { n = split(ours, a, " "); for (i = 1; i <= n; i++) m[a[i]] = 1 } !($1 in m)')
  if [ -n "$others" ]; then
    echo; echo "${Y}Other oms processes NOT started by this script (stop them with: pkill -f 'bin/oms'):${N}"
    echo "$others" | sed 's/^/  /'
  fi
  echo
  echo "${B}Task queues (from Temporal via the APIs)${N}"
  local q url
  for q in "orders|8082/orders/stats" "billing|8081/charge/stats" "shipments|8083/shipments/stats"; do
    url="http://localhost:${q#*|}"
    printf "  %-10s %s\n" "${q%%|*}" "$(curl -s --max-time 3 "$url" || echo unavailable)"
  done
  echo
  echo "${B}Fraud settings${N}  $(curl -s --max-time 3 http://localhost:8084/settings || echo unavailable)"
}

cmd_logs() {
  [ $# -ge 1 ] || { echo "usage: $SELF logs <temporal|api-order|api-shipment|api-billing|api-fraud|worker-order|worker-shipment|worker-billing>"; exit 1; }
  [ -f "$LOG_DIR/$1.log" ] || { bad "no log $LOG_DIR/$1.log"; exit 1; }
  tail -n 50 -f "$LOG_DIR/$1.log"
}

cmd_test() {
  [ -x "$ROOT/smoke-test.sh" ] || { bad "smoke-test.sh not found"; exit 1; }
  "$ROOT/smoke-test.sh"
}

usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  build)   cmd_build ;;
  start)   cmd_start ;;
  stop)    cmd_stop ;;
  status)  cmd_status ;;
  restart) shift; cmd_restart "$@" ;;
  logs)    shift; cmd_logs "$@" ;;
  test)    cmd_test ;;
  *)       usage; exit 1 ;;
esac