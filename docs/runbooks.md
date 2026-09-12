# Monitoring runbooks

## NginxGatewayDown

Check `docker compose ps nginx`, validate the generated configuration with
`docker compose exec nginx nginx -t`, and confirm that the shared
`molitva-backend` network and upstream service DNS names are available. The
probe uses `http://nginx/nginx-health`; it does not require a public DNS lookup.

Runbooks работают только с агрегированными service-level labels. Не копируйте
token, IP-адреса, user/guest/session ID, email или raw paths в alert annotations и
тикеты.

## MonitoringTargetDown

Проверьте контейнер инфраструктуры, его подключение к общей Docker-сети и свежие
логи. Восстановите exporter или monitoring component, затем подтвердите `up == 1`
на двух последовательных scrape.

## HostHighCpuUsage

По системному dashboard определите контейнеры с устойчивым ростом CPU. Перед
изменением resource limits проверьте последние deploy и backlog workers.

## HostHighMemoryUsage

Определите растущий контейнер и отличите ожидаемый рост cache от memory leak. До
перезапуска сохраните необходимые диагностические данные.

## HostLowDiskSpace

Проверьте retention Prometheus/Loki и использование диска Docker. Удаляйте данные
только в рамках действующей retention policy и после этого подтвердите свободное
место.

## ApplicationTargetMissing

Проверьте наличие ожидаемого job в `prometheus/prometheus.yml`, примените валидную
конфигурацию Prometheus и проверьте DNS/сетевое подключение target. Этот alert
отличается от `ApplicationTargetDown`: он ловит target, который ни разу не создал
series `up`.

## ApplicationTargetDown

Проверьте health target-контейнера, сеть `molitva-backend`, metrics route и mount
monitoring credential. `401/403` указывает на credential mismatch; connection
error — на DNS, сеть или состояние процесса. После восстановления подтвердите
`up{job="<service>"} == 1`.

## PrayerWorkerStale

Проверьте health `prayer-worker`, подключение к БД и свежие worker logs. После
восстановления подтвердите наличие
`prayer_worker_last_success_timestamp_seconds` и возраст менее 120 секунд. Не
добавляйте identifiers payload в Prometheus или Loki labels.

## PrayerGuestAdmissionErrors

Сопоставьте агрегированный error rate с ошибками Prayer DB/dependencies и trace ID
в защищённых логах. Не считайте capacity rejection технической ошибкой. После
устранения проверьте admission transactions и capacity invariant.

## PrayerGuestCleanupLag

Проверьте cleanup worker Prayer, DB latency, worker lease и backlog. Порог alert по
умолчанию равен 120 секундам и не должен превышать safe interval Prayer.

## PrayerGuestCapacityInvariantViolation

Считайте событие correctness incident. При необходимости остановите небезопасный
admission traffic, проверьте atomic admission transaction и authoritative DB state
через защищённый admin path, сохраните evidence. Prometheus используется только
для диагностики, не для восстановления guest presence.

## PrayerGuestCapacityPressure

Обычно это business-capacity signal. Убедитесь, что сервис healthy, а accepted и
error rates нормальны. Решение об изменении capacity эскалируйте отдельно;
одиночный `409 GUEST_CAPACITY_REACHED` сам по себе не является incident.

## NotificationsApiDown

Проверьте контейнер API, PostgreSQL, migration state, private metrics credential и
общую сеть. После восстановления подтвердите health, ready и два scrape подряд.

## NotificationsWorkerDown

Остановите рост входной нагрузки, если очередь близка к hard limit. Проверьте
worker lease/heartbeat, DB locks и безопасные error classes; не копируйте recipient
или template variables в incident.

## NotificationsPendingTooOld

Сопоставьте oldest age с queue size, retry schedule, SMTP и Content renderer.
Разрешайте retry/dead replay только по документированной идемпотентной процедуре.

## NotificationsDeadGrowing

Определите безопасный error class и affected template code. Исправьте причину до
replay; recipient, письмо и одноразовые ссылки извлекайте только через защищённый
административный путь.

## NotificationsSmtpErrorsSustained

Проверьте TLS, DNS, provider status, rate limits и credential rotation. Не
переключайтесь на plaintext и не выводите SMTP response с персональными данными.

## NotificationsContentRendererDown

Проверьте Content readiness, service JWT audience/scope и renderer latency. Pending
delivery должна оставаться в durable queue; ручное удаление запрещено.

## NotificationsQueueTooLarge

Сначала установите причину (worker, SMTP, renderer или DB pressure), затем
масштабируйте consumer в пределах locking/prefetch контракта. Hard limit не
повышайте без capacity review.

## RabbitMqDown

Проверьте container health, node/cluster state, disk и memory alarms, TLS и
monitoring-only credential. Management UI не публикуйте ради диагностики.

## RabbitMqQueueWithoutConsumers

Определите владельца queue, проверьте deploy consumer, permissions, bindings,
prefetch и inbox migration. Не запускайте конкурирующий consumer с чужими
credentials.

## RabbitMqDlqGrowing

Зафиксируйте routing key и безопасный error class. Исправьте consumer/schema,
проверьте idempotency, затем выполняйте bounded replay по DLQ runbook; purge
требует отдельного подтверждения.

## RabbitMqMessageTooOld

Проверьте consumer lag, retry TTL, poison-message loop и downstream dependency.
Возраст публикуется adapter/exporter без message ID или payload label.

## RabbitMqResourceAlarm

Для memory alarm уменьшите publishers/prefetch и проверьте queues; для disk alarm
освободите место только по retention/backup policy. Подтвердите снятие alarm до
возврата полной нагрузки.

## RabbitMqBlockedConnection

Найдите сервис-владелец по низкокардинальным connection metadata, устраните
resource alarm/backpressure и подтвердите publisher confirms.

## RabbitMqRedeliverySpike

Проверьте consumer exceptions, ACK после транзакции, retry routing и delivery
limit. Immediate requeue loop запрещён.

## RabbitMqConfirmFailures

Проверьте publisher channel, topology permissions, broker alarms и recovery.
Outbox нельзя помечать отправленным до успешного confirm.

## MinioInstanceDown

Используйте точный owner из `instance`; проверьте только его S3 health, volume,
network и generated metrics token. Отказ одного MinIO не маскируйте агрегатом.

## MinioLowFreeSpace

Проверьте owner backlog, incomplete multipart uploads и lifecycle. Расширение
capacity предпочтительнее ручного удаления; console не публикуйте.

## MinioServerErrorsHigh

Сопоставьте 5xx/timeout с node health, disk latency и owner operation. Presigned
query и object key не помещайте в тикет.

## StorageDeletionOrOrphanBacklog

Проверьте cleanup lease, outbox retry и защиту active object references. Не
удаляйте production bucket обычным synthetic probe.

## StorageScanWorkerDown

Остановите публикацию непроверенных объектов (fail closed), проверьте
Content/Community scanner health, signatures и quarantine backlog.

## StorageLifecycleStale

Проверьте timestamp последнего успешного cleanup/lifecycle, scheduler и lock.
Запускайте job вручную только в bounded режиме и сначала dry-run, если он есть.
