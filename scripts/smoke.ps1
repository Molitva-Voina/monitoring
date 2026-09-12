# Keep this file encoded as UTF-8 with BOM for Windows PowerShell 5.1.
[CmdletBinding()]
param(
    [ValidateRange(30, 1800)]
    [int]$TimeoutSeconds = 300,

    [ValidateRange(30, 3600)]
    [int]$FreshnessSeconds = 300,

    [switch]$SkipOneShotReplay,
    [switch]$SkipNegativeTokenTest
)

$ErrorActionPreference = 'Stop'
$monitoringRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$backendRoot = (Resolve-Path (Join-Path $monitoringRoot '..')).Path
$results = [System.Collections.Generic.List[object]]::new()
$applicationJobs = @('identity', 'content', 'community', 'prayer', 'notifications')
$prometheusJobs = @(
    'prometheus', 'loki', 'alloy', 'alertmanager', 'node-exporter', 'cadvisor', 'blackbox-exporter',
    'identity', 'content', 'community', 'prayer', 'notifications', 'rabbitmq',
    'identity-minio', 'content-minio', 'community-minio', 'prayer-minio',
    'blackbox-http', 'blackbox-rabbitmq'
)
$expectedServices = [ordered]@{
    monitoring = @('prometheus', 'loki', 'alloy', 'grafana', 'alertmanager', 'node-exporter', 'cadvisor', 'blackbox-exporter')
    identity = @('identity', 'identity-db', 'identity-minio', 'identity-minio-init', 'identity-redis')
    content = @('content', 'content-db', 'content-minio', 'content-minio-init', 'content-clamav')
    community = @('community', 'community-db', 'community-minio', 'community-minio-init', 'community-clamav')
    prayer = @('prayer', 'prayer-worker', 'prayer-migrate', 'prayer-db', 'prayer-minio', 'prayer-minio-init')
    notifications = @('notifications', 'notifications-worker', 'notifications-migrate', 'notifications-db')
    'event-bus' = @('rabbitmq', 'rabbitmq-bootstrap')
    nginx = @('nginx', 'certbot-init', 'certbot-renew')
}
$oneShotServices = @(
    'identity/identity-minio-init', 'content/content-minio-init',
    'community/community-minio-init', 'prayer/prayer-migrate',
    'prayer/prayer-minio-init', 'notifications/notifications-migrate',
    'event-bus/rabbitmq-bootstrap', 'nginx/certbot-init'
)

function Add-SmokeResult([string]$Name, [bool]$Passed, [string]$Detail) {
    $results.Add([pscustomobject]@{ Name = $Name; Passed = $Passed; Detail = $Detail })
    $status = if ($Passed) { 'PASS' } else { 'FAIL' }
    $color = if ($Passed) { 'Green' } else { 'Red' }
    Write-Host "${status}: $Name — $Detail" -ForegroundColor $color
}

function Wait-Condition([scriptblock]$Probe, [int]$Timeout = $TimeoutSeconds, [int]$IntervalSeconds = 5) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Timeout)
    do {
        try {
            if ([bool](& $Probe)) { return $true }
        } catch {
            # Convergence errors are intentionally retried without printing raw responses.
        }
        Start-Sleep -Seconds $IntervalSeconds
    } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}

function Invoke-ApiJson([string]$Uri, [hashtable]$Headers = @{}) {
    return Invoke-RestMethod -Method Get -Uri $Uri -Headers $Headers -TimeoutSec 15
}

function Test-HttpOk([string]$Uri) {
    try {
        $response = Invoke-WebRequest -UseBasicParsing -Method Get -Uri $Uri -TimeoutSec 15
        return ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300)
    } catch { return $false }
}

function Invoke-PrometheusQuery([string]$Expression) {
    $encoded = [Uri]::EscapeDataString($Expression)
    $response = Invoke-ApiJson "http://127.0.0.1:9090/api/v1/query?query=$encoded"
    if ($response.status -ne 'success') { throw 'Prometheus query failed' }
    return @($response.data.result)
}

function Test-PrometheusValue([string]$Expression, [double]$Expected) {
    try {
        $rows = @(Invoke-PrometheusQuery $Expression)
        if ($rows.Count -ne 1) { return $false }
        return ([double]$rows[0].value[1] -eq $Expected)
    } catch { return $false }
}

function Get-LokiRows(
    [string]$Project,
    [string]$Service,
    [int]$WindowSeconds = $FreshnessSeconds,
    [int64]$StartNanoseconds = 0
) {
    $query = "{project=`"molitva-$Project`",service=`"$Service`"}"
    if ($StartNanoseconds -le 0) {
        $startSeconds = [int64](([DateTime]::UtcNow - [DateTime]'1970-01-01T00:00:00Z').TotalSeconds - $WindowSeconds)
        $StartNanoseconds = $startSeconds * [int64]1000000000
    }
    $uri = 'http://127.0.0.1:3100/loki/api/v1/query_range?direction=backward&limit=1&start=' + $StartNanoseconds + '&query=' + [Uri]::EscapeDataString($query)
    $response = Invoke-ApiJson $uri
    if ($response.status -ne 'success') { throw 'Loki query failed' }
    return @($response.data.result)
}

function Test-LokiStream(
    [string]$Project,
    [string]$Service,
    [int]$WindowSeconds = $FreshnessSeconds,
    [int64]$StartNanoseconds = 0
) {
    try {
        $rows = @(Get-LokiRows -Project $Project -Service $Service -WindowSeconds $WindowSeconds -StartNanoseconds $StartNanoseconds)
        if ($rows.Count -lt 1) { return $false }
        $labels = $rows[0].stream
        foreach ($name in @('project', 'service', 'container', 'image', 'stream', 'environment')) {
            if (-not $labels.PSObject.Properties[$name] -or -not [string]$labels.$name) { return $false }
        }
        return $true
    } catch { return $false }
}

function Get-ContainerState([string]$Project, [string]$Service) {
    $composeProject = "molitva-$Project"
    $ids = @(& docker ps -aq --filter "label=com.docker.compose.project=$composeProject" --filter "label=com.docker.compose.service=$Service" 2>$null)
    if ($LASTEXITCODE -ne 0 -or $ids.Count -eq 0) { return $null }
    $raw = (& docker inspect --format '{{json .State}}' $ids[0] 2>$null | Out-String)
    if ($LASTEXITCODE -ne 0 -or -not $raw.Trim()) { return $null }
    return ($raw | ConvertFrom-Json)
}

function Test-ContainerState([string]$Project, [string]$Service) {
    $state = Get-ContainerState -Project $Project -Service $Service
    if ($null -eq $state) { return $false }
    $qualified = "$Project/$Service"
    if ($oneShotServices -contains $qualified) { return ($state.Status -eq 'exited' -and [int]$state.ExitCode -eq 0) }
    return ($state.Status -eq 'running' -and $null -ne $state.Health -and $state.Health.Status -eq 'healthy')
}

function Invoke-OneShot([string]$Project, [string]$Service) {
    $directory = Join-Path $backendRoot $Project
    $compose = Join-Path $directory 'docker-compose.yml'
    $null = & docker compose --project-directory $directory -f $compose up --no-deps --force-recreate $Service 2>&1
    if ($LASTEXITCODE -ne 0) { return $false }
    return (Test-ContainerState -Project $Project -Service $Service)
}

$dockerReady = $false
try {
    $null = & docker info --format '{{.ServerVersion}}' 2>$null
    $dockerReady = ($LASTEXITCODE -eq 0)
} catch { $dockerReady = $false }
Add-SmokeResult 'Docker Engine' $dockerReady 'daemon доступен'
if (-not $dockerReady) { exit 1 }

$containersReady = Wait-Condition {
    foreach ($project in $expectedServices.Keys) {
        foreach ($service in $expectedServices[$project]) {
            if (-not (Test-ContainerState -Project $project -Service $service)) { return $false }
        }
    }
    return $true
}
foreach ($project in $expectedServices.Keys) {
    foreach ($service in $expectedServices[$project]) {
        $state = Get-ContainerState -Project $project -Service $service
        $passed = Test-ContainerState -Project $project -Service $service
        $detail = if ($null -eq $state) { 'container отсутствует' } elseif ($oneShotServices -contains "$project/$service") { "status=$($state.Status), exit=$($state.ExitCode)" } else { "status=$($state.Status), health=$($state.Health.Status)" }
        Add-SmokeResult "Container $project/$service" $passed $detail
    }
}
if (-not $containersReady) { Write-Host 'Container convergence window истёк.' -ForegroundColor Red }

$healthEndpoints = [ordered]@{
    'Identity /health' = 'http://127.0.0.1:3000/health'
    'Identity /ready' = 'http://127.0.0.1:3000/ready'
    'Community /health' = 'http://127.0.0.1:3001/health'
    'Community /ready' = 'http://127.0.0.1:3001/ready'
    'Content /health' = 'http://127.0.0.1:3002/health'
    'Content /ready' = 'http://127.0.0.1:3002/ready'
    'Prayer /health' = 'http://127.0.0.1:3003/health'
    'Prayer /ready' = 'http://127.0.0.1:3003/ready'
    'Notifications /health' = 'http://127.0.0.1:3005/health'
    'Notifications /ready' = 'http://127.0.0.1:3005/ready'
    'Prometheus /-/ready' = 'http://127.0.0.1:9090/-/ready'
    'Loki /ready' = 'http://127.0.0.1:3100/ready'
    'Alloy /-/ready' = 'http://127.0.0.1:12345/-/ready'
    'Grafana /api/health' = 'http://127.0.0.1:3004/api/health'
    'Alertmanager /-/ready' = 'http://127.0.0.1:9093/-/ready'
}
$null = Wait-Condition {
    foreach ($uri in $healthEndpoints.Values) { if (-not (Test-HttpOk $uri)) { return $false } }
    return $true
}
foreach ($entry in $healthEndpoints.GetEnumerator()) { Add-SmokeResult $entry.Key (Test-HttpOk $entry.Value) $entry.Value }

$null = Wait-Condition {
    foreach ($job in $prometheusJobs) { if (-not (Test-PrometheusValue "up{job=`"$job`"}" 1)) { return $false } }
    return $true
}
foreach ($job in $prometheusJobs) { Add-SmokeResult "Prometheus up job=$job" (Test-PrometheusValue "up{job=`"$job`"}" 1) 'expected up=1' }

foreach ($probe in @('notifications-health', 'notifications-ready', 'identity-minio-s3', 'content-minio-s3', 'community-minio-s3', 'prayer-minio-s3', 'rabbitmq-amqp')) {
    Add-SmokeResult "Blackbox probe instance=$probe" (Test-PrometheusValue "probe_success{instance=`"$probe`"}" 1) 'non-destructive probe_success=1'
}

$requiredTargetLabels = @('service', 'environment', 'instance', 'component')
foreach ($job in $prometheusJobs) {
    $rows = @(Invoke-PrometheusQuery "up{job=`"$job`"}")
    $labelsPresent = ($rows.Count -gt 0)
    foreach ($row in $rows) {
        foreach ($label in $requiredTargetLabels) {
            if (-not $row.metric.PSObject.Properties[$label] -or -not [string]$row.metric.$label) { $labelsPresent = $false }
        }
    }
    Add-SmokeResult "Stable target labels job=$job" $labelsPresent ($requiredTargetLabels -join ', ')
}

$null = Wait-Condition {
    foreach ($project in $expectedServices.Keys) {
        foreach ($service in $expectedServices[$project]) { if (-not (Test-LokiStream -Project $project -Service $service)) { return $false } }
    }
    return $true
}
foreach ($project in $expectedServices.Keys) {
    foreach ($service in $expectedServices[$project]) { Add-SmokeResult "Loki molitva-$project/$service" (Test-LokiStream -Project $project -Service $service) "fresh <= ${FreshnessSeconds}s; required labels present" }
}

$grafanaUser = if ($env:GRAFANA_ADMIN_USER) { $env:GRAFANA_ADMIN_USER } else { 'admin' }
$grafanaPassword = if ($env:GRAFANA_ADMIN_PASSWORD) { $env:GRAFANA_ADMIN_PASSWORD } else { 'change-me' }
$basicValue = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${grafanaUser}:${grafanaPassword}"))
$grafanaHeaders = @{ Authorization = "Basic $basicValue" }
foreach ($uid in @('prometheus', 'loki')) {
    $passed = $false
    try {
        $health = Invoke-ApiJson "http://127.0.0.1:3004/api/datasources/uid/$uid/health" $grafanaHeaders
        $passed = ($health.status -eq 'OK')
    } catch { $passed = $false }
    Add-SmokeResult "Grafana datasource $uid" $passed 'expected status=OK'
}
foreach ($uid in @('molitva-system', 'molitva-application', 'molitva-notifications', 'molitva-rabbitmq', 'molitva-storage')) {
    $passed = $false
    try { $dashboard = Invoke-ApiJson "http://127.0.0.1:3004/api/dashboards/uid/$uid" $grafanaHeaders; $passed = ($dashboard.dashboard.uid -eq $uid) } catch { $passed = $false }
    Add-SmokeResult "Grafana dashboard $uid" $passed 'provisioned dashboard доступен'
}

if (-not $SkipOneShotReplay) {
    foreach ($item in @(
        @('identity', 'identity-minio-init'), @('content', 'content-minio-init'),
        @('community', 'community-minio-init'), @('prayer', 'prayer-migrate'),
        @('prayer', 'prayer-minio-init'), @('notifications', 'notifications-migrate'),
        @('event-bus', 'rabbitmq-bootstrap')
    )) {
        $project = $item[0]
        $service = $item[1]
        $replayStartedAtNanoseconds = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * [int64]1000000
        $replayed = Invoke-OneShot -Project $project -Service $service
        Add-SmokeResult "Replay $project/$service" $replayed 'expected exit=0'
        $visible = $false
        if ($replayed) { $visible = Wait-Condition { Test-LokiStream -Project $project -Service $service -StartNanoseconds $replayStartedAtNanoseconds } }
        Add-SmokeResult "Loki replay $project/$service" $visible 'one-shot stream содержит запись не старше начала replay'
    }
}

if (-not $SkipNegativeTokenTest) {
    $configuredPath = if ($env:MOLITVA_METRICS_TOKEN_FILE) { $env:MOLITVA_METRICS_TOKEN_FILE } else { '.\secrets\application_metrics_token' }
    $secretPath = if ([IO.Path]::IsPathRooted($configuredPath)) { $configuredPath } else { [IO.Path]::GetFullPath((Join-Path $monitoringRoot $configuredPath)) }
    if (-not (Test-Path -LiteralPath $secretPath -PathType Leaf)) {
        Add-SmokeResult 'Negative metrics-token test' $false 'secret file не найден'
    } else {
        $originalBytes = [IO.File]::ReadAllBytes($secretPath)
        $rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
        $randomBytes = New-Object byte[] 32
        $rng.GetBytes($randomBytes)
        $rng.Dispose()
        $wrongToken = [Convert]::ToBase64String($randomBytes)
        $failureObserved = $false
        $alertObserved = $false
        try {
            [IO.File]::WriteAllText($secretPath, $wrongToken, [Text.Encoding]::ASCII)
            $failureObserved = Wait-Condition {
                foreach ($job in $applicationJobs) { if (-not (Test-PrometheusValue "up{job=`"$job`"}" 0)) { return $false } }
                return $true
            }
            if ($failureObserved) {
                $alertObserved = Wait-Condition {
                    $alerts = @(Invoke-PrometheusQuery 'ALERTS{alertname="ApplicationTargetDown",alertstate="firing"}')
                    return ($alerts.Count -ge 5)
                }
            }
        } finally {
            [IO.File]::WriteAllBytes($secretPath, $originalBytes)
            $wrongToken = $null
            $randomBytes = $null
        }
        Add-SmokeResult 'Wrong metrics token scrape failure' $failureObserved '5/5 application jobs reached up=0'
        Add-SmokeResult 'Wrong metrics token alert' $alertObserved 'ApplicationTargetDown firing; token not printed'
        $recovered = Wait-Condition {
            foreach ($job in $applicationJobs) { if (-not (Test-PrometheusValue "up{job=`"$job`"}" 1)) { return $false } }
            return $true
        }
        Add-SmokeResult 'Metrics token recovery' $recovered '5/5 application jobs returned to up=1'
    }
}

$failed = @($results | Where-Object { -not $_.Passed })
Write-Host "SMOKE: PASS=$($results.Count - $failed.Count), FAIL=$($failed.Count), TOTAL=$($results.Count)."
if ($failed.Count -gt 0) { exit 1 }
exit 0
