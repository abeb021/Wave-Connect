#!/usr/bin/env bash
# Прогон стратегий деплоя для записи видео.
#
#   ./app/gateway/demo.sh            # все стратегии
#   ./app/gateway/demo.sh rolling    # одна: rolling|bluegreen|canary|ab|shadow|baseline
#
# Требует: kubectl, curl, работающий Envoy Gateway (release eg), применённый app/k8s (kubectl apply -k app).
# Пишет доказательства в stdout; для лога:  ./app/gateway/demo.sh | tee monitoring/demo/gateway-demo.log
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
STR="$ROOT/routes"
B=${B:-http://127.0.0.1:8888}
N=${N:-40}                    # запросов на замер
SETTLE_MAX=${SETTLE_MAX:-30}  # максимум ожидания применения маршрута, сек
ROLL_STEP=${ROLL_STEP:-0.7}   # интервал опроса при rolling, сек
LOG_PROBES=${LOG_PROBES:-10}  # запросов для замера по логам
LOGGED_PATH=${LOGGED_PATH:-/api/auth/login}
MODE=${1:-all}

say() { printf '\n===== %s =====\n' "$*"; }

hits() { # hits COUNT [PATH] [curl args...]
  local n=$1 path=${2:-/health}
  shift; [ $# -gt 0 ] && shift
  local i
  for ((i = 0; i < n; i++)); do
    curl -s -m 3 -w '\n' "$@" "$B$path" || echo "curl-error"
    sleep "${STEP:-0}"
  done | sort | uniq -c
}

codes() { # codes COUNT PATH [curl args...] — только HTTP-коды
  local n=$1 path=$2
  shift 2
  local i
  for ((i = 0; i < n; i++)); do
    curl -s -m 3 -o /dev/null -w '%{http_code}\n' "$@" "$B$path" || echo "curl-error"
  done | sort | uniq -c
}

apply() { kubectl apply -f "$STR/$1.yaml" >/dev/null; sleep 1; }

# Ждём, пока Envoy реально начнёт отдавать нужную версию. Envoy Gateway
# применяет маршрут не мгновенно и с разбросом по времени, поэтому
# фиксированный sleep ненадёжен.
wait_version() { # wait_version VERSION [curl args...]
  local want=$1; shift
  local i body
  for ((i = 0; i < SETTLE_MAX; i++)); do
    body=$(curl -s -m 2 "$@" "$B/health" || true)
    if [[ "$body" == "ok $want" ]]; then return 0; fi
    sleep 1
  done
  echo "  ! маршрут не отдал '$want' за ${SETTLE_MAX}s" >&2
  return 1
}

log_total() { # всего записей про LOGGED_PATH в логах выбранного лейбла
  kubectl logs -l "$1" --since=15m --tail=-1 2>/dev/null \
    | grep -c "\"path\":\"$LOGGED_PATH\"" || true
}

envoy_deploy() {
  kubectl -n envoy-gateway-system get deploy \
    -l gateway.envoyproxy.io/owning-gateway-name=wave \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null
}

# Дельта логов приложения за шаг. Считаем до/после по --since=15m,
# поэтому записи предыдущих шагов не мешают. Envoy access-log для подсчёта
# не используем: kubelet отдаёт его с задержкой, счётчики врут.
probe_logs() {
  local before1 before2 i n after1 after2 dep
  n=$LOG_PROBES
  before1=$(log_total app=auth-service)
  before2=$(log_total app=auth-v2)
  for ((i = 0; i < n; i++)); do
    curl -s -m 3 -o /dev/null -X POST -H 'Content-Type: application/json' \
      -d '{}' "$B$LOGGED_PATH" || true
  done
  sleep 3
  after1=$(log_total app=auth-service)
  after2=$(log_total app=auth-v2)
  echo "  логи этого шага: v1 +$((after1 - before1)), v2 +$((after2 - before2))"
  echo "  IP -> под:"
  kubectl get pods -l app=auth-service \
    -o custom-columns=IP:.status.podIP,POD:.metadata.name --no-headers | sed 's/^/    v1 /'
  kubectl get pods -l app=auth-v2 \
    -o custom-columns=IP:.status.podIP,POD:.metadata.name --no-headers | sed 's/^/    v2 /'
}

# --- порт-форвард к Envoy ---
PF_PID=""
cleanup() { [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null || true; }
trap cleanup EXIT

ensure_port_forward() {
  if curl -s -m 1 -o /dev/null "$B/" 2>/dev/null; then return; fi
  local svc
  svc=$(kubectl -n envoy-gateway-system get svc \
    -l gateway.envoyproxy.io/owning-gateway-name=wave \
    -o jsonpath='{.items[0].metadata.name}')
  if [ -z "$svc" ]; then
    echo "Gateway 'wave' не найден. Сначала: kubectl apply -f app/gateway/gateway.yaml" >&2
    exit 1
  fi
  kubectl -n envoy-gateway-system port-forward "svc/$svc" 8888:80 >/dev/null 2>&1 &
  PF_PID=$!
  local i
  for ((i = 0; i < 20; i++)); do
    if curl -s -m 1 -o /dev/null "$B/" 2>/dev/null; then return; fi
    sleep 0.5
  done
  echo "Не удалось открыть port-forward к Envoy" >&2
  exit 1
}

# --- стратегии ---
rolling() {
  say "ROLLING: v1 -> v1.1"
  local n=${ROLL_N:-30}
  apply baseline
  wait_version v1
  echo "поды до выкатки:"
  kubectl get pods -l app=auth-service \
    -o custom-columns=NAME:.metadata.name,IP:.status.podIP,REPLICASET:.metadata.ownerReferences[0].name
  kubectl set env deployment/auth-service APP_VERSION=v1.1 >/dev/null
  echo "ответы во время выкатки ($n, шаг ${ROLL_STEP}s):"
  STEP="$ROLL_STEP" hits "$n"
  kubectl rollout status deployment/auth-service --timeout=180s
  echo "поды после выкатки:"
  kubectl get pods -l app=auth-service \
    -o custom-columns=NAME:.metadata.name,IP:.status.podIP,REPLICASET:.metadata.ownerReferences[0].name
  echo "откат на v1:"
  kubectl set env deployment/auth-service APP_VERSION=v1 >/dev/null
  kubectl rollout status deployment/auth-service --timeout=180s
  hits 10
  probe_logs
}

bluegreen() {
  say "BLUE/GREEN: v1 -> v2 -> v1"
  apply baseline
  wait_version v1
  echo "до переключения:"; hits 10
  apply bluegreen-v2
  wait_version v2
  echo "после переключения на v2:"; hits 10
  probe_logs
  apply baseline
  wait_version v1
  echo "после отката:"; hits 10
  probe_logs
}

canary() {
  say "CANARY: 90/10 -> 50/50 -> 0/100"
  apply baseline
  wait_version v1
  local f w
  for f in canary-90-10 canary-50-50 canary-0-100; do
    echo "-- $f ($N запросов)"
    apply "$f"
    wait_version v2
    hits "$N"
    probe_logs
  done
  apply baseline
  wait_version v1
}

ab() {
  say "A/B: заголовок X-User-Group: beta"
  apply ab-header
  wait_version v2 -H 'X-User-Group: beta'
  wait_version v1
  echo "beta:"; hits 10 /health -H 'X-User-Group: beta'
  echo "обычный:"; hits 10
  probe_logs
  apply baseline
  wait_version v1
}

shadow() {
  say "SHADOW: ответ от v1, копия в v2"
  local before1 before2 i seen
  apply shadow
  wait_version v1
  before1=$(log_total app=auth-service)
  before2=$(log_total app=auth-v2)
  seen=0
  for ((i = 0; i < SETTLE_MAX; i++)); do
    curl -s -m 2 -o /dev/null -X POST -H 'Content-Type: application/json' \
      -d '{}' "$B$LOGGED_PATH" || true
    sleep 1
    if [ "$(log_total app=auth-v2)" -gt "$before2" ]; then seen=1; break; fi
  done
  if [ "$seen" -eq 0 ]; then echo "  ! mirror не подтвердился" >&2; fi
  echo "клиенту (HTTP-коды):"
  codes 5 "$LOGGED_PATH" -X POST -H 'Content-Type: application/json' -d '{}'
  sleep 3
  echo "  логи этого шага: v1 +$(($(log_total app=auth-service) - before1)), v2 +$(($(log_total app=auth-v2) - before2))"
  apply baseline
  wait_version v1
}

say "Проверка окружения"
kubectl get gateway wave >/dev/null
ensure_port_forward
echo "B=$B  N=$N  SETTLE_MAX=${SETTLE_MAX}s"

case "$MODE" in
  rolling) rolling ;;
  bluegreen) bluegreen ;;
  canary) canary ;;
  ab) ab ;;
  shadow) shadow ;;
  baseline) apply baseline; wait_version v1; hits 10 ;;
  all) rolling; bluegreen; canary; ab; shadow ;;
  *)
    echo "Использование: $0 [all|rolling|bluegreen|canary|ab|shadow|baseline]" >&2
    exit 2
    ;;
esac

say "ГОТОВО"
kubectl get httproute auth -o jsonpath='route accepted={.status.parents[0].conditions[?(@.type=="Accepted")].status}{"\n"}'
kubectl get pods -l app=auth-service -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready
