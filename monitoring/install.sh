#!/usr/bin/env bash
# Поднимает весь стек алертов декларативно.
#
#   ./monitoring/install.sh
#
# Порядок важен: TSDB -> сбор -> правила -> vmalert -> Alertmanager -> приёмник.
# Секрет Alertmanager создаётся из monitoring/config/alertmanager.yml (единственный источник
# правды), чтобы не дублировать конфиг в манифесте.
#
# Токен Telegram в Git не хранится — см. monitoring/config/alertmanager.yml, там только webhook.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
NS=monitoring

command -v helm >/dev/null || { echo "helm не найден" >&2; exit 1; }
command -v kubectl >/dev/null || { echo "kubectl не найден" >&2; exit 1; }

echo "== helm repos"
helm repo add vm https://victoriametrics.github.io/helm-charts >/dev/null 2>&1 || true
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo add grafana-community https://grafana-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update >/dev/null

echo "== namespace $NS"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -

echo "== vm-single (TSDB)"
helm upgrade --install vm-single vm/victoria-metrics-single -n "$NS" -f "$ROOT/values/vm-single.yaml"

echo "== vmagent (сбор по аннотациям prometheus.io/*)"
helm upgrade --install vmagent vm/victoria-metrics-agent -n "$NS" -f "$ROOT/values/vmagent.yaml"

echo "== правила vmalert"
kubectl apply -f "$ROOT/config/vmalert-rules.yaml"

echo "== секрет Alertmanager из monitoring/config/alertmanager.yml"
kubectl -n "$NS" create secret generic alertmanager-config \
  --from-file=alertmanager.yml="$ROOT/config/alertmanager.yml" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "== vmalert"
helm upgrade --install vmalert vm/victoria-metrics-alert -n "$NS" -f "$ROOT/values/vmalert.yaml"

echo "== alertmanager"
helm upgrade --install alertmanager prometheus-community/alertmanager -n "$NS" \
  -f "$ROOT/values/alertmanager.yaml"

echo "== приёмник уведомлений"
kubectl apply -f "$ROOT/config/webhook-sink.yaml"

echo "== grafana"
helm upgrade --install grafana grafana-community/grafana -n "$NS" \
  -f "$ROOT/values/grafana.yaml"

echo "== ожидание подов"
kubectl -n "$NS" wait --for=condition=Ready pod --all --timeout=180s || true

echo
echo "Готово. Проверка:"
echo "  kubectl -n $NS get pods"
echo "  kubectl -n $NS port-forward deploy/alertmanager 9093:9093"
echo "  kubectl -n $NS logs deploy/webhook-sink -f"
