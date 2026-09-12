# Keep this file encoded as UTF-8 with BOM: Windows PowerShell 5.1 otherwise
# parses the Cyrillic diagnostics using the active legacy code page.
[CmdletBinding()]
param(
    [switch]$RequireV8Inventory
)

$ErrorActionPreference = 'Stop'

$backendRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$monitoringRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$inventoryFile = Join-Path $monitoringRoot 'inventory.json'
$inventory = Get-Content -LiteralPath $inventoryFile -Raw | ConvertFrom-Json
$projects = @($inventory.projects.PSObject.Properties.Name)
$expectedNetwork = if ($env:MOLITVA_NETWORK_NAME) { $env:MOLITVA_NETWORK_NAME } else { 'molitva-backend' }
$deploymentEnvironment = if ($env:MOLITVA_ENVIRONMENT) { $env:MOLITVA_ENVIRONMENT } else { 'development' }
if ($deploymentEnvironment -ne 'production') {
    foreach ($name in @(
        'RABBITMQ_ADMIN_USER', 'RABBITMQ_ADMIN_PASSWORD', 'RABBITMQ_ERLANG_COOKIE',
        'RABBITMQ_IDENTITY_PASSWORD', 'RABBITMQ_CONTENT_PASSWORD', 'RABBITMQ_COMMUNITY_PASSWORD',
        'RABBITMQ_PRAYER_PASSWORD', 'RABBITMQ_NOTIFICATIONS_PASSWORD', 'RABBITMQ_MONITORING_PASSWORD'
    )) {
        if (-not [Environment]::GetEnvironmentVariable($name)) {
            [Environment]::SetEnvironmentVariable($name, "validation-placeholder-$($name.ToLowerInvariant())")
        }
    }
}
$oneShotServices = @(
    'identity/identity-minio-init', 'content/content-minio-init',
    'community/community-minio-init', 'prayer/prayer-migrate',
    'prayer/prayer-minio-init', 'notifications/notifications-migrate',
    'event-bus/rabbitmq-bootstrap', 'nginx/certbot-init'
)
$metricsServices = @('identity/identity', 'community/community', 'content/content', 'prayer/prayer', 'prayer/prayer-worker', 'notifications/notifications')
$serviceNames = @{}
$publishedPorts = @{}
$configs = @{}
$errors = [System.Collections.Generic.List[string]]::new()
$checks = [System.Collections.Generic.List[string]]::new()

function Add-ValidationError([string]$Message) { $errors.Add($Message) }
function Add-ValidationCheck([string]$Message) { $checks.Add($Message) }

function Invoke-ComposeConfig([string]$Project, [string[]]$Files) {
    $projectDirectory = Join-Path $backendRoot $Project
    $arguments = @('compose', '--project-directory', $projectDirectory)
    foreach ($file in $Files) { $arguments += @('-f', $file) }
    $arguments += @('config', '--format', 'json')
    $json = (& docker @arguments | Out-String)
    if ($LASTEXITCODE -ne 0) { throw 'docker compose config завершился с ошибкой' }
    return ($json | ConvertFrom-Json)
}

foreach ($project in $projects) {
    $projectDirectory = Join-Path $backendRoot $project
    $composeFile = Join-Path $projectDirectory 'docker-compose.yml'
    $projectInventory = $inventory.projects.$project
    $requiredNow = @($projectInventory.requiredNow)
    $requiredV8 = @($projectInventory.requiredV8)
    $allowedServices = @($requiredNow + $requiredV8 | Sort-Object -Unique)
    if (-not (Test-Path -LiteralPath $composeFile -PathType Leaf)) {
        if ($requiredNow.Count -gt 0 -or $RequireV8Inventory) {
            Add-ValidationError "[$project] отсутствует docker-compose.yml"
        } else {
            Add-ValidationCheck "Staged inventory: $project ожидает rollout"
        }
        continue
    }
    try {
        $config = Invoke-ComposeConfig -Project $project -Files @($composeFile)
        $configs[$project] = $config
        Add-ValidationCheck "Compose: $project"
    } catch {
        Add-ValidationError "[$project] $($_.Exception.Message)"
        continue
    }

    $network = $config.networks.molitva
    if ($null -eq $network) {
        Add-ValidationError "[$project] отсутствует сеть molitva"
    } else {
        if ($network.name -ne $expectedNetwork) { Add-ValidationError "[$project] имя сети '$($network.name)' не совпадает с '$expectedNetwork'" }
        if (-not [bool]$network.external) { Add-ValidationError "[$project] сеть molitva должна иметь external=true" }
    }

    $actualServices = @($config.services.PSObject.Properties.Name | Sort-Object)
    $missingNow = @($requiredNow | Where-Object { $actualServices -notcontains $_ })
    $unexpected = @($actualServices | Where-Object { $allowedServices -notcontains $_ })
    $missingV8 = @($requiredV8 | Where-Object { $actualServices -notcontains $_ })
    if ($missingNow.Count -gt 0) { Add-ValidationError "[$project] отсутствуют обязательные service: $($missingNow -join ', ')" }
    if ($unexpected.Count -gt 0) { Add-ValidationError "[$project] service отсутствуют в canonical inventory: $($unexpected -join ', ')" }
    if ($RequireV8Inventory -and $missingV8.Count -gt 0) { Add-ValidationError "[$project] v8 inventory не завершён: $($missingV8 -join ', ')" }

    foreach ($serviceProperty in $config.services.PSObject.Properties) {
        $serviceName = $serviceProperty.Name
        $service = $serviceProperty.Value
        $qualifiedService = "$project/$serviceName"
        if ($serviceNames.ContainsKey($serviceName)) {
            Add-ValidationError "DNS-имя сервиса '$serviceName' дублируется в $($serviceNames[$serviceName]) и $project"
        } else { $serviceNames[$serviceName] = $project }
        if ($service.networks.PSObject.Properties.Name -notcontains 'molitva') { Add-ValidationError "[$qualifiedService] не подключён к сети molitva" }
        if ($service.logging.driver -ne 'json-file') { Add-ValidationError "[$qualifiedService] logging.driver должен быть json-file" }
        if (-not $service.logging.options.'max-size') { Add-ValidationError "[$qualifiedService] отсутствует max-size ротации логов" }
        if (-not $service.logging.options.'max-file') { Add-ValidationError "[$qualifiedService] отсутствует max-file ротации логов" }
        if ($service.labels.'logging.molitva.enabled' -ne 'true') { Add-ValidationError "[$qualifiedService] отсутствует метка logging.molitva.enabled=true" }
        if ($oneShotServices -notcontains $qualifiedService -and $null -eq $service.healthcheck) { Add-ValidationError "[$qualifiedService] отсутствует healthcheck" }

        $environmentNames = @()
        if ($null -ne $service.environment) { $environmentNames = @($service.environment.PSObject.Properties.Name) }
        if ($environmentNames -contains 'METRICS_TOKEN') { Add-ValidationError "[$qualifiedService] устаревшее имя METRICS_TOKEN запрещено" }
        if ($metricsServices -contains $qualifiedService -and $environmentNames -notcontains 'METRICS_BEARER_TOKEN') { Add-ValidationError "[$qualifiedService] отсутствует METRICS_BEARER_TOKEN" }

        foreach ($port in @($service.ports)) {
            if ($null -eq $port.published) { continue }
            $hostIp = if ($port.host_ip) { $port.host_ip } else { '0.0.0.0' }
            $protocol = if ($port.protocol) { $port.protocol } else { 'tcp' }
            $key = "${hostIp}:$($port.published)/$protocol"
            if ($publishedPorts.ContainsKey($key)) { Add-ValidationError "Host-порт $key занят $($publishedPorts[$key]) и $qualifiedService" } else { $publishedPorts[$key] = $qualifiedService }
        }
    }
}

$monitoringCompose = Join-Path $monitoringRoot 'docker-compose.yml'
$windowsOverlay = Join-Path $monitoringRoot 'docker-compose.windows.yml'
if (-not (Test-Path -LiteralPath $windowsOverlay -PathType Leaf)) {
    Add-ValidationError '[monitoring] отсутствует docker-compose.windows.yml'
} else {
    try {
        $windowsConfig = Invoke-ComposeConfig -Project 'monitoring' -Files @($monitoringCompose, $windowsOverlay)
        $hostMount = @($windowsConfig.services.'node-exporter'.volumes | Where-Object { $_.target -eq '/host' })
        if ($hostMount.Count -ne 1 -or -not [bool]$hostMount[0].read_only) {
            Add-ValidationError '[monitoring/windows] node-exporter должен иметь ровно один read-only mount /host'
        } elseif ($null -ne $hostMount[0].bind.propagation) {
            Add-ValidationError '[monitoring/windows] mount /host не должен задавать Linux-only propagation'
        } else { Add-ValidationCheck 'Compose: monitoring Windows overlay' }
    } catch { Add-ValidationError "[monitoring/windows] $($_.Exception.Message)" }
}

if ($configs.ContainsKey('monitoring')) {
    $nodeImage = [string]$configs.monitoring.services.'node-exporter'.image
    if ($nodeImage -notmatch '^prom/node-exporter:v\d+\.\d+\.\d+$') { Add-ValidationError "[monitoring/node-exporter] требуется exact prom/node-exporter image, получено '$nodeImage'" }
}

try {
    if ([int]$inventory.schemaVersion -ne 1 -or @($inventory.scrapeTargets).Count -ne 10) { throw 'ожидались schemaVersion=1 и 10 application/infrastructure targets' }
    $duplicates = @($inventory.scrapeTargets | Group-Object job, instance | Where-Object Count -gt 1)
    if ($duplicates.Count -gt 0) { throw 'job/instance target встречается более одного раза' }
    Add-ValidationCheck 'Canonical inventory'
} catch { Add-ValidationError "[inventory] $($_.Exception.Message)" }

$rabbitConfigFile = Join-Path $backendRoot 'event-bus\rabbitmq\rabbitmq.conf'
if (Test-Path -LiteralPath $rabbitConfigFile -PathType Leaf) {
    $rabbitConfigText = Get-Content -LiteralPath $rabbitConfigFile -Raw
    if ($rabbitConfigText -notmatch '(?m)^\s*prometheus\.authentication\.enabled\s*=\s*true\s*$') {
        Add-ValidationError '[event-bus/rabbitmq] Prometheus endpoint должен требовать monitoring credential'
    }
}

if ($deploymentEnvironment -eq 'production') {
    if (-not $env:GRAFANA_ADMIN_PASSWORD -or $env:GRAFANA_ADMIN_PASSWORD -eq 'change-me') {
        Add-ValidationError '[monitoring/grafana] production требует явный GRAFANA_ADMIN_PASSWORD, отличный от change-me'
    }
    foreach ($project in $configs.Keys) {
        foreach ($serviceProperty in $configs[$project].services.PSObject.Properties) {
            foreach ($environmentProperty in @($serviceProperty.Value.environment.PSObject.Properties)) {
                if ($environmentProperty.Name -notmatch '(PASSWORD|SECRET|TOKEN|COOKIE|PRIVATE_KEY)$') { continue }
                $value = [string]$environmentProperty.Value
                if (-not $value -or $value -match '(?i)change[-_]?me|replace-with|validation-placeholder|^postgres$|^minio-admin$') {
                    Add-ValidationError "[$project/$($serviceProperty.Name)] production secret $($environmentProperty.Name) пустой или стандартный"
                }
            }
        }
    }
}

$prometheusDirectory = Join-Path $monitoringRoot 'prometheus'
$prometheusFile = Join-Path $prometheusDirectory 'prometheus.yml'
$prometheusText = Get-Content -LiteralPath $prometheusFile -Raw
$requiredJobs = @(
    'prometheus', 'loki', 'alloy', 'alertmanager', 'node-exporter', 'cadvisor', 'blackbox-exporter',
    'identity', 'content', 'community', 'prayer', 'notifications', 'rabbitmq',
    'identity-minio', 'content-minio', 'community-minio', 'prayer-minio',
    'blackbox-http', 'blackbox-rabbitmq'
)
foreach ($job in $requiredJobs) {
    if ($prometheusText -notmatch "(?m)^\s*- job_name:\s*$([regex]::Escape($job))\s*$") { Add-ValidationError "[prometheus] отсутствует job '$job'" }
}
if ($prometheusText -notmatch 'credentials_file:\s*/run/secrets/application_metrics_token') { Add-ValidationError '[prometheus] application jobs должны использовать application_metrics_token' }
foreach ($target in @($inventory.scrapeTargets)) {
    foreach ($label in @('service', 'instance', 'component')) {
        $value = [regex]::Escape([string]$target.$label)
        if ($prometheusText -notmatch "\b$label\s*:\s*$value(?:\s*[,}])") { Add-ValidationError "[prometheus/$($target.job)] отсутствует stable label $label=$($target.$label)" }
    }
}

$prometheusVersion = if ($env:PROMETHEUS_VERSION) { $env:PROMETHEUS_VERSION } else { 'v3.13.2' }
$prometheusImage = "prom/prometheus:$prometheusVersion"
$localPromtool = Get-Command promtool -ErrorAction SilentlyContinue
if ($localPromtool) {
    & $localPromtool.Source check config --syntax-only $prometheusFile
} else {
    $validationCredentialFile = New-TemporaryFile
    try {
        Set-Content -LiteralPath $validationCredentialFile.FullName -Value 'validation-placeholder-not-for-runtime' -NoNewline
        $secretTargets = @(
            'application_metrics_token', 'rabbitmq_metrics_password',
            'identity_minio_metrics_token', 'content_minio_metrics_token',
            'community_minio_metrics_token', 'prayer_minio_metrics_token'
        )
        $dockerArguments = @('run', '--rm', '--entrypoint', 'promtool', '--volume', "${prometheusDirectory}:/etc/prometheus:ro")
        foreach ($target in $secretTargets) { $dockerArguments += @('--volume', "$($validationCredentialFile.FullName):/run/secrets/${target}:ro") }
        $dockerArguments += @($prometheusImage, 'check', 'config', '/etc/prometheus/prometheus.yml')
        & docker @dockerArguments
    } finally { Remove-Item -LiteralPath $validationCredentialFile.FullName -Force -ErrorAction SilentlyContinue }
}
if ($LASTEXITCODE -ne 0) { Add-ValidationError '[prometheus] promtool check config завершился с ошибкой' } else { Add-ValidationCheck 'Prometheus config' }

$alertsFile = Join-Path $prometheusDirectory 'alerts.yml'
if ($localPromtool) { & $localPromtool.Source check rules $alertsFile } else { & docker run --rm --entrypoint promtool --volume "${prometheusDirectory}:/etc/prometheus:ro" $prometheusImage check rules /etc/prometheus/alerts.yml }
if ($LASTEXITCODE -ne 0) { Add-ValidationError '[prometheus] promtool check rules завершился с ошибкой' } else { Add-ValidationCheck 'Prometheus rules' }
$alertsText = Get-Content -LiteralPath $alertsFile -Raw
foreach ($alert in @(
    'IdentityTargetMissing', 'ContentTargetMissing', 'CommunityTargetMissing', 'PrayerTargetMissing', 'PrayerWorkerStale',
    'NotificationsApiDown', 'NotificationsWorkerDown', 'NotificationsPendingTooOld', 'NotificationsDeadGrowing',
    'NotificationsSmtpErrorsSustained', 'NotificationsContentRendererDown', 'NotificationsQueueTooLarge',
    'RabbitMqDown', 'RabbitMqQueueWithoutConsumers', 'RabbitMqDlqGrowing', 'RabbitMqMessageTooOld',
    'RabbitMqResourceAlarm', 'RabbitMqBlockedConnection', 'RabbitMqRedeliverySpike', 'RabbitMqConfirmFailures',
    'MinioInstanceDown', 'MinioLowFreeSpace', 'MinioServerErrorsHigh', 'StorageDeletionOrOrphanBacklog',
    'StorageScanWorkerDown', 'StorageLifecycleStale'
)) {
    if ($alertsText -notmatch "(?m)^\s*- alert:\s*$([regex]::Escape($alert))\s*$") { Add-ValidationError "[prometheus] отсутствует alert '$alert'" }
}

$alloyFile = Join-Path $monitoringRoot 'alloy\config.alloy'
$alloyText = Get-Content -LiteralPath $alloyFile -Raw
foreach ($pattern in @('refresh_interval\s*=\s*"1s"', 'target_label\s*=\s*"project"', 'target_label\s*=\s*"service"', 'target_label\s*=\s*"container"', 'target_label\s*=\s*"image"', 'target_label\s*=\s*"stream"', 'environment\s*=\s*sys\.env', 'stage\.json', 'stage\.replace', 'stage\.structured_metadata', 'correlation_id\s*=\s*"correlationId"')) {
    if ($alloyText -notmatch $pattern) { Add-ValidationError "[alloy] обязательный контракт не найден: $pattern" }
}
$alloyVersion = if ($env:ALLOY_VERSION) { $env:ALLOY_VERSION } else { 'v1.18.0' }
& docker run --rm --entrypoint /bin/alloy --env MOLITVA_ENVIRONMENT=validation --volume "${alloyFile}:/etc/alloy/config.alloy:ro" "grafana/alloy:$alloyVersion" validate /etc/alloy/config.alloy
if ($LASTEXITCODE -ne 0) { Add-ValidationError '[alloy] validate завершился с ошибкой' } else { Add-ValidationCheck 'Alloy config' }


$blackboxFile = Join-Path $monitoringRoot 'blackbox\config.yml'
$blackboxText = Get-Content -LiteralPath $blackboxFile -Raw
if ($blackboxText -match '(?im)^\s*method:\s*(POST|PUT|PATCH|DELETE)\s*$') {
    Add-ValidationError '[blackbox] destructive HTTP method запрещён'
}
$blackboxVersion = if ($env:BLACKBOX_EXPORTER_VERSION) { $env:BLACKBOX_EXPORTER_VERSION } else { 'v0.27.0' }
& docker run --rm --entrypoint /bin/blackbox_exporter --volume "${blackboxFile}:/etc/blackbox_exporter/config.yml:ro" "prom/blackbox-exporter:$blackboxVersion" --config.file=/etc/blackbox_exporter/config.yml --config.check
if ($LASTEXITCODE -ne 0) { Add-ValidationError '[blackbox] config check завершился с ошибкой' } else { Add-ValidationCheck 'Blackbox config' }

$dashboardDirectory = Join-Path $monitoringRoot 'grafana\provisioning\dashboards'
$dashboardUids = @{}
foreach ($dashboard in @(Get-ChildItem -LiteralPath $dashboardDirectory -Filter '*.json' -File)) {
    try {
        $parsed = Get-Content -LiteralPath $dashboard.FullName -Raw | ConvertFrom-Json
        if (-not $parsed.uid -or -not $parsed.title -or $null -eq $parsed.panels) { throw 'обязательные поля uid, title или panels отсутствуют' }
        $dashboardUids[$parsed.uid] = $dashboard.Name
        Add-ValidationCheck "Dashboard JSON: $($dashboard.Name)"
    } catch { Add-ValidationError "[grafana/$($dashboard.Name)] невалидный dashboard JSON: $($_.Exception.Message)" }
}
foreach ($uid in @('molitva-system', 'molitva-application', 'molitva-notifications', 'molitva-rabbitmq', 'molitva-storage')) {
    if (-not $dashboardUids.ContainsKey($uid)) { Add-ValidationError "[grafana] отсутствует provisioned dashboard uid=$uid" }
}
foreach ($directory in @('grafana\provisioning\plugins', 'grafana\provisioning\alerting')) {
    if (-not (Test-Path -LiteralPath (Join-Path $monitoringRoot $directory) -PathType Container)) { Add-ValidationError "[grafana] отсутствует directory $directory" }
}
$smokeFile = Join-Path $monitoringRoot 'scripts\smoke.ps1'
if (-not (Test-Path -LiteralPath $smokeFile -PathType Leaf)) {
    Add-ValidationError '[monitoring] отсутствует scripts/smoke.ps1'
} else {
    $smokeErrorCount = $errors.Count
    $smokeText = Get-Content -LiteralPath $smokeFile -Raw
    $requiredReadyEndpoints = [ordered]@{
        Identity = 'http://127.0.0.1:3000/ready'
        Community = 'http://127.0.0.1:3001/ready'
        Content = 'http://127.0.0.1:3002/ready'
        Prayer = 'http://127.0.0.1:3003/ready'
        Notifications = 'http://127.0.0.1:3005/ready'
    }
    foreach ($application in $requiredReadyEndpoints.Keys) {
        $uri = $requiredReadyEndpoints[$application]
        $mappingPattern = "(?m)^\s*'$([regex]::Escape($application)) /ready'\s*=\s*'$([regex]::Escape($uri))'\s*$"
        if ($smokeText -notmatch $mappingPattern) {
            Add-ValidationError "[smoke] отсутствует application readiness endpoint $application /ready"
        }
    }
    if ($smokeText -notmatch '\$replayStartedAtNanoseconds\s*=') {
        Add-ValidationError '[smoke] не фиксируется время начала one-shot replay'
    }
    if ($smokeText -notmatch 'Test-LokiStream[^\r\n]+-StartNanoseconds\s+\$replayStartedAtNanoseconds') {
        Add-ValidationError '[smoke] Loki replay не ограничен временем начала one-shot replay'
    }
    if ($errors.Count -eq $smokeErrorCount) { Add-ValidationCheck 'Smoke contract' }
}

if ($errors.Count -gt 0) {
    $errors | ForEach-Object { Write-Host "ERROR: $_" -ForegroundColor Red }
    Write-Host "FAIL: успешно $($checks.Count) проверок, ошибок $($errors.Count)." -ForegroundColor Red
    exit 1
}
$mode = if ($RequireV8Inventory) { 'strict-v8' } else { 'transition' }
Write-Host "OK: mode=$mode, $($configs.Count) compose-проектов, $($serviceNames.Count) сервисов, сеть $expectedNetwork; успешно $($checks.Count) проверок."
