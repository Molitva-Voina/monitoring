# Monitoring

Локальный стек наблюдаемости Molitva:

- Prometheus собирает и хранит метрики.
- Alloy обнаруживает Docker-контейнеры, читает их stdout/stderr и отправляет логи в Loki.
- Loki хранит логи семь дней.
- Node Exporter собирает нагрузку Docker-хоста, а cAdvisor — CPU, память, сеть и файловую систему контейнеров.
- Grafana показывает метрики Prometheus и логи Loki; оба источника подключаются автоматически.
- Alertmanager группирует, подавляет и маршрутизирует алерты Prometheus.
- Blackbox Exporter выполняет только безопасные HTTP/TCP probes без upload/delete.

Все семь Compose-проектов целевого v8 (monitoring, четыре application-проекта,
notifications и event-bus) подключаются к одной внешней сети
`${MOLITVA_NETWORK_NAME:-molitva-backend}`. Сеть создаётся отдельной идемпотентной
командой и не принадлежит ни одному проекту, поэтому после её создания Monitoring
и application-проекты можно запускать в любом порядке. `docker compose down`
любого проекта внешнюю сеть не удаляет.

## Запуск

Из каталога `monitoring`:

```powershell
$network = if ($env:MOLITVA_NETWORK_NAME) { $env:MOLITVA_NETWORK_NAME } else { 'molitva-backend' }
docker network inspect $network 2>$null
if ($LASTEXITCODE -ne 0) { docker network create --driver bridge $network }

New-Item -ItemType Directory -Force .\secrets | Out-Null
$bytes = New-Object byte[] 32
$rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
$rng.GetBytes($bytes)
$rng.Dispose()
$token = ([BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
[IO.File]::WriteAllText((Join-Path $PWD 'secrets\application_metrics_token'), $token, [Text.Encoding]::ASCII)
$token = $null
$bytes = $null

docker compose up -d
```

На Linux используется базовый Compose с read-only host mount и propagation
`rslave`:

```powershell
docker compose -f docker-compose.yml up -d
```

На Docker Desktop/Windows обязательный overlay убирает Linux-only propagation:

```powershell
docker compose -f docker-compose.yml -f docker-compose.windows.yml up -d
```

Файл `secrets/application_metrics_token` игнорируется Git и монтируется в
Prometheus read-only как Docker secret. В нём находится отдельный bearer token
только для сбора метрик. Он не должен совпадать с service JWT, пользовательским
JWT или Prayer guest token.

Тот же token необходимо передать application-сервисам через их локальные `.env`
(эти файлы также не коммитятся):

- Identity: `METRICS_BEARER_TOKEN`;
- Content: `METRICS_BEARER_TOKEN`;
- Community: `METRICS_BEARER_TOKEN`;
- Prayer: `METRICS_BEARER_TOKEN`.
- Notifications: `METRICS_BEARER_TOKEN`.

В production одно значение должно поступать во все пять workloads из secret
manager; рабочий token нельзя помещать в Compose, `.env.example` или Git.

Затем сервисы можно запускать из корня `backend` в любом порядке:

```powershell
docker compose -f identity/docker-compose.yml up -d
docker compose -f community/docker-compose.yml up -d
docker compose -f content/docker-compose.yml up -d
docker compose -f prayer/docker-compose.yml up -d
docker compose -f notifications/docker-compose.yml up -d
docker compose -f event-bus/docker-compose.yml up -d
```

Monitoring credential используется только для scrape. Межсервисные business-вызовы
используют отдельные короткоживущие endpoint-scoped RS256 service JWT; их ключи,
audience и rollout-настройки описаны в README соответствующих сервисов.

Путь к monitoring credential можно переопределить без раскрытия его содержимого:

```powershell
$env:MOLITVA_METRICS_TOKEN_FILE = 'C:\secure\molitva\application_metrics_token'
docker compose up -d
```

Остановка:

```powershell
docker compose down
```

Перед запуском можно проверить согласованность всех compose-файлов:

```powershell
.\scripts\validate.ps1
```

Команда поддерживается в Windows PowerShell 5.1 и PowerShell 7.

## Локальные адреса

- Prometheus: http://localhost:9090
- Loki API: http://localhost:3100
- Alloy UI: http://localhost:12345
- Grafana: http://localhost:3004
- Alertmanager: http://localhost:9093
- Blackbox Exporter: http://localhost:9115

Данные для первого входа в Grafana берутся из `GRAFANA_ADMIN_USER` и `GRAFANA_ADMIN_PASSWORD`. Значения для локальной разработки приведены в `.env.example`; пароль нужно поменять перед использованием не только на локальной машине.

Alloy получает доступ к Docker API через read-only mount `/var/run/docker.sock`.
Это необходимо для обнаружения контейнеров и чтения логов, но сам Docker socket
остаётся чувствительным системным ресурсом. Node Exporter получает read-only mount
корня host/VM, а cAdvisor запускается privileged и читает Docker/runtime paths.
Эти права дают monitoring-компонентам широкий обзор host metadata; стек следует
запускать только на доверенном host и не публиковать его API наружу.

Все контейнеры Molitva используют драйвер `json-file` с ротацией и метку
`logging.molitva.enabled=true`. Alloy выбирает контейнеры по этой метке и добавляет
к каждой записи Loki метки `project`, `service`, `component`, `instance`,
`container`, `image`, `stream` и `environment`. Discovery обновляется каждую секунду; one-shot jobs сохраняют
`LOG_DISCOVERY_GRACE_SECONDS=10`. Общие JSON/Pino fields разбираются и сохраняются
как structured metadata, но user ID, email, IP, token и raw path не становятся
Loki labels.
Например, в Grafana Explore можно выполнить запрос `{service="identity"}`.
Dashboard `Molitva / System overview` подготавливается автоматически и назначается
домашней страницей Grafana.

Второй provisioned dashboard `Molitva / Application overview` показывает scrape
status Identity, Content, Community, Prayer и Notifications, HTTP rate/latency/errors, service-auth
ошибки Identity, а также guest admission, capacity и cleanup Prayer. Prometheus
обращается только к DNS-именам общей Docker-сети:

- `identity:3000/metrics`;
- `content:3002/internal/metrics`;
- `community:3001/metrics`;
- `prayer:3003/metrics`.
- `notifications:3005/metrics`.

Host-порты для scrape не используются. Endpoint без monitoring credential, с
user JWT или guest token должен отвечать `401`; публикация `/metrics` через внешний
ingress запрещена.

Отдельно provisioned:

- `Molitva / Notifications` — delivery state/rate, pending age, delivery/SMTP
  latency, безопасные SMTP error classes, renderer failures, stuck/recovered jobs
  и dependency availability;
- `Molitva / RabbitMQ` — node/cluster, connections/channels/consumers, queue
  ready/unacked, publish/deliver/ack/redelivery, confirms, retry/DLQ, resource
  pressure, alarms и blocked connections;
- `Molitva / Storage` — четыре различимых MinIO по owner/instance, capacity/growth,
  S3 traffic/errors/latency, object counts, owner-side storage failures/backlogs и
  Content/Community scan/quarantine.

## Канонический inventory и target map

`inventory.json` — единственный monitoring inventory. `requiredNow` фиксирует
фактически присутствующий baseline, `requiredV8` — обязательные компоненты
переходного rollout. Обычный validator допускает только перечисленные staged
компоненты; `-RequireV8Inventory` требует полный v8 без пропусков.

| Job | Endpoint | Auth | Stable identity |
| --- | --- | --- | --- |
| identity/content/community/prayer/notifications | private metrics route | общий deployment bearer только для metrics | `service`, `environment`, `instance=*-api`, `component=api` |
| rabbitmq | `rabbitmq:15692/metrics` | basic user `monitoring`, только read/metrics | `event-bus/rabbitmq/broker` |
| `*-minio` | `/minio/v2/metrics/cluster` | отдельный generated bearer для каждого MinIO | owner service, точный `*-minio`, `object-storage` |
| blackbox-http | Notifications health/ready и MinIO S3 readiness | endpoint не требует admin credential | точный probe instance |
| blackbox-rabbitmq | внутренний AMQP TCP diagnostic | без Management UI | `rabbitmq-amqp` |

MinIO administrative credentials и RabbitMQ administrator не монтируются в
Monitoring. Для RabbitMQ создайте password file пользователя `monitoring` с
read/metrics permissions. Для каждого MinIO создайте независимый bearer командой
`mc admin prometheus generate <alias>` и сохраните его в соответствующий путь из
`.env.example`. Console/Management UI и monitoring API bindятся только на localhost;
production публикует их только через защищённый административный доступ.

Alloy до JSON parsing маскирует Authorization/cookies, SMTP credentials,
password/secret/token fields, email, JWT, recipient/template body и чувствительные
`X-Amz-*` query parameters. `correlationId` сохраняется как structured metadata
для поиска цепочек HTTP command → notification delivery и domain transaction →
outbox → Rabbit publish, но не становится label.

## Метрики v8 и пороги

Notifications экспортирует `notifications_deliveries_accepted_total{requested_by}`,
`notifications_delivery_outcomes_total{status}`, `notifications_queue_size`,
`notifications_oldest_pending_age_seconds`, delivery/SMTP histograms,
`notifications_smtp_errors_total{error_class}`,
`notifications_render_errors_total{error_class}`,
`notifications_recovered_stale_deliveries_total` и
`notifications_smtp_available`. Worker/DB aggregate readiness проверяется
безопасным `/ready` probe. RabbitMQ age/confirm-failure,
которые не предоставляет базовый exporter, приходят от adapters как
`molitva_rabbitmq_queue_oldest_message_age_seconds` и
`molitva_rabbitmq_publisher_confirm_failures_total`.

Пороги находятся в `prometheus/alerts.yml` и меняются как deployment
configuration вместе с runbook review:

| Signal | Default | Обоснование |
| --- | ---: | --- |
| pending/retry age | 900 s | три типичных 5-минутных retry окна без немедленного page |
| Notifications queue | 10 000 | раннее предупреждение до hard queue limit |
| SMTP errors | 0.05/s за 15 min | отсекает одиночный provider/network failure |
| redelivery | 5 msg/s за 10 min | выявляет sustained retry loop |
| MinIO free space | 15% | оставляет окно для cleanup/capacity action |
| MinIO 5xx ratio | 5% за 10 min | sustained storage failure, не единичный ответ |
| deletion/orphan backlog | 100 за 15 min | фиксирует остановившийся cleanup |
| lifecycle age | 24 h | daily cleanup не должен пропускать полный цикл |

## Контракт метрик для dashboard и alerts

Application-сервисы v3 публикуют counters
`<service>_http_requests_total{method,route,status_class}` и histogram
`<service>_http_request_duration_seconds_bucket{method,route,...,le}`.
`route` — нормализованный route template без ID, email, IP, user/session/guest ID
и токенов. Набор labels latency может включать дополнительные низкокардинальные
измерения конкретного сервиса; общая панель агрегирует их по `job` и `le`.
Dashboard также использует:

- `identity_introspection_failures_total` и `identity_service_auth_failures_total`;
- обязательные `prayer_guest_*` метрики из `tz_v2.md`;
- `prayer_guest_admission_transaction_duration_seconds_bucket`;
- `prayer_guest_capacity_limit` (конфигурационная gauge, значение по умолчанию 30);
- `prayer_guest_session_connections_max` — агрегированный максимум по LIVE-сессиям
  без `sessionId` label, используемый только для проверки инварианта;
- `prayer_database_errors_total`/`prayer_dependency_errors_total{dependency}`.

Порог `PrayerGuestCleanupLag` равен 120 секундам. При изменении TTL/интервала
cleanup Prayer этот порог нужно синхронно скорректировать так, чтобы он не превышал
безопасный интервал. Один `409 GUEST_CAPACITY_REACHED` остаётся нормальным business
outcome; alert давления срабатывает только при устойчивых отказах и имеет severity
`info`.

Runbooks находятся в `docs/runbooks.md`. Они используют только агрегированные
service-level данные и не требуют помещать чувствительные идентификаторы в alert.

## Валидация

`scripts/validate.ps1` проверяет переходный либо строгий v8 inventory,
`external=true`, общий network name, healthchecks, logging/rotation, отсутствие
legacy `METRICS_TOKEN`, canonical `METRICS_BEARER_TOKEN`, базовый Compose и Windows
overlay. Дополнительно запускаются `promtool`, `alloy validate` и Blackbox config
check, проверяются alerts, provisioning directories и пять dashboard JSON. Для `credentials_file` Docker
fallback монтирует временный нерабочий placeholder; настоящий secret валидатор не
читает и не выводит.
Application-контейнеры запускать не требуется.

Строгая приёмка inventory после rollout:

```powershell
.\scripts\validate.ps1 -RequireV8Inventory
```

Оба PowerShell-скрипта хранятся в UTF-8 с BOM и поддерживают Windows PowerShell 5.1
и PowerShell 7.

## Full-stack smoke

После запуска всех семи проектов выполните:

```powershell
.\scripts\smoke.ps1
```

Smoke — строгий v8 gate. Он проверяет 35 workloads, application `/health` и
`/ready`, все 19 Prometheus jobs, non-destructive Notifications/MinIO/RabbitMQ
probes, четыре стабильных target labels, свежие Loki streams, Grafana datasources
и пять dashboards. Затем он идемпотентно повторяет migration/init jobs и проверяет
появление их логов строго после
начала каждого replay и выполняет controlled
wrong-token test: временно подменяет содержимое локального metrics secret, ожидает
scrape failure и alert, в `finally` восстанавливает исходные байты и ждёт `up=1`.
Значение token не печатается.

Для диагностического сокращённого прогона (не является полной приёмкой) доступны
`-SkipOneShotReplay` и `-SkipNegativeTokenTest`. Таймаут convergence настраивается
через `-TimeoutSeconds`, окно свежести логов — через `-FreshnessSeconds`.

На Docker Desktop метрики Node Exporter описывают Linux VM Docker Engine, а не
Windows kernel host. Метрики отдельных контейнеров при этом собираются cAdvisor.
