# Демонстрация стратегий деплоя

Приложение: `auth-service` v1 (`APP_VERSION=v1`) и `auth-service-v2`
(`APP_VERSION=v2`). Версия видна в теле `/health` (`ok v1`) и в метрике
`wave_build_info{service="auth",version="v1"} 1`.

## Подготовка

```sh
# 0. Образы уже собраны в docker-env minikube: minikube image build ...
kubectl apply -k app
kubectl rollout status deployment/auth-service

# 1. Envoy Gateway
helm install eg oci://docker.io/envoyproxy/gateway-helm -n envoy-gateway-system --create-namespace
kubectl apply -f app/gateway/gatewayclass.yaml
kubectl apply -f app/gateway/gateway.yaml
minikube tunnel   # отдельный терминал, нужен sudo

# 2. Доступ к Envoy без туннеля (альтернатива)
kubectl -n envoy-gateway-system port-forward \
  svc/$(kubectl -n envoy-gateway-system get svc \
    -l gateway.envoyproxy.io/owning-gateway-name=wave \
    -o jsonpath='{.items[0].metadata.name}') 8888:80
export B=http://localhost:8888

# 3. Базовая линия
kubectl apply -f app/gateway/routes/baseline.yaml
curl $B/health   # ok v1
```

## Скрипт

Всё то же одной командой (сам поднимает port-forward к Envoy на 8888):

```sh
./app/gateway/demo.sh                 # все стратегии
./app/gateway/demo.sh rolling         # по одной: rolling|bluegreen|canary|ab|shadow|baseline
N=40 ./app/gateway/demo.sh canary     # больше запросов на замер
./app/gateway/demo.sh all | tee app/gateway/demo.log   # лог для демонстрации
```

Переменные: `N` — запросов на замер (40), `SETTLE` — пауза на применение
конфига Envoy (6s), `ROLL_STEP` — интервал опроса при rolling (0.7s),
`LOG_PROBES` — запросов для замера по логам (10).

## Логи как доказательство

Скрипт сам показывает логи на каждом шаге:

- **дельты по логам приложения** `v1 +N, v2 +M` — `probe_logs`. Считаются
  записи `"path":"/api/auth/login"` в `kubectl logs -l app=auth-service`
  и `-l app=auth-v2` за шаг. Для canary дельта совпадает с весами,
  для A/B — с заголовком, для shadow — копия видна в логах v2.
- **Envoy access log** — включён по умолчанию, JSON в stdout пода
  `envoy-default-wave-*`. Показывает `method`, `x-envoy-origin-path`,
  `response_code`, `upstream_host` (IP конкретного пода) и `route_name`.

Руками:

```sh
kubectl -n envoy-gateway-system logs deploy/envoy-default-wave-0ed7f2eb --tail=20
kubectl logs -l app=auth-service --tail=30
kubectl logs -l app=auth-v2 --tail=30
kubectl get events --sort-by=.lastTimestamp | tail -20
kubectl rollout history deployment/auth-service
```

## Rolling

```sh
kubectl set env deployment/auth-service APP_VERSION=v1.1
# параллельно:
for i in $(seq 30); do curl -s $B/health; echo; sleep 0.5; done | sort | uniq -c
kubectl rollout status deployment/auth-service
```

Ожидаемо: в процессе выкатки ответы смешаны (`ok v1` и `ok v1.1`), ошибок нет.
Откат: `kubectl set env deployment/auth-service APP_VERSION=v1` или
`kubectl apply -k app`.

## Blue/Green

```sh
kubectl apply -f app/gateway/routes/bluegreen-v2.yaml   # переключение на v2
curl $B/health                                          # ok v2
kubectl apply -f app/gateway/routes/baseline.yaml       # мгновенный откат
curl $B/health                                          # ok v1
```

Оба Deployment'а работают всё время, переключается только `backendRefs`.

## Canary

```sh
for f in canary-90-10 canary-50-50 canary-0-100; do
  kubectl apply -f app/gateway/routes/$f.yaml
  sleep 5
  echo "== $f"
  for i in $(seq 40); do curl -s $B/health; echo; done | sort | uniq -c
done
```

Ожидаемо: ~36/4, ~20/20, 0/40.

## A/B

```sh
kubectl apply -f app/gateway/routes/ab-header.yaml
curl -H 'X-User-Group: beta' $B/health   # ok v2
curl $B/health                           # ok v1
```

## Shadow

```sh
kubectl apply -f app/gateway/routes/shadow.yaml
curl -X POST -d '{}' $B/api/auth/login   # ответ от v1, статус 404 "user not found"
kubectl logs deploy/auth-service-v2 --since=1m | grep 'http request' | tail -3
kubectl logs deploy/auth-service   --since=1m | grep 'http request' | tail -3
```

Ожидаемо: ответ клиенту — от v1, но такая же запись `path=/api/auth/login`
есть в логах v2. В логах v1 её тоже видно (обе копии реальные).

Осторожно: зеркалируются и POST. Для `login` это безопасно (не пишет),
для create/update — нет.

## Доказательства для видео

```sh
kubectl get pods -w
kubectl get httproute auth -o yaml
kubectl get gateway wave
kubectl logs -l app=auth-service --tail=50
kubectl logs -l app=auth-v2 --tail=50
kubectl port-forward deploy/auth-service-v2 19090:9090   # /metrics → wave_build_info
```

## Ограничения

- `chat-service` в 2 репликах, но WS-хаб живёт в памяти пода: сообщение,
  отправленное через под A, не увидят клиенты на поде B. Для полноценного
  горизонтального масштабирования нужен внешний pub/sub (Kafka/Redis).
- Образы тегированы `:v1`; версия различается переменной `APP_VERSION`.
  Для настоящего blue/green нужны неизменяемые теги (`:v1`, `:v2`).
- `chat-service`/`feed-service`/`profile-service` не имеют второй версии:
  стратегии демонстрируются на `auth-service`.
