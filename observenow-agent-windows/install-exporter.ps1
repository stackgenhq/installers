#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Adds (or removes) a monitoring component to the StackGen ObserveNow agent.

.DESCRIPTION
    Windows counterpart of the Linux install-exporter.sh. Drops a
    <component>.alloy configuration file into the agent's configuration
    directory (C:\ProgramData\StackGen\ObserveNow\conf.d) and live-reloads the
    agent - no restart needed.

    Most components (mssql, mysql, postgres, redis, kafka, blackbox) use
    exporters built into the agent, so no extra binary is installed.

    nginx additionally downloads nginx-prometheus-exporter and runs it as
    scheduled task "prom-nginx-exporter" (requires stub_status enabled in
    nginx and internet access to github.com during install).

    jmx additionally downloads the Prometheus JMX javaagent jar, which you
    must attach to your Java services (instructions are printed).

    sysevents forwards the Windows "System" event log channel to Loki (the
    base install ships the "Application" channel only).

    applogs tails application log files to Loki. Log jobs are kept in
    C:\ProgramData\StackGen\ObserveNow\log-jobs.yaml, which can be edited by
    hand (then run -Exporter applogs to apply) or through -Job/-LogPath.
    javalogs is an alias of applogs with -Job defaulting to "java-services";
    existing javalogs installs are migrated into log-jobs.yaml automatically.

    metriclabels stamps custom labels onto Windows host metrics (discovery.relabel
    windows_exporter) and Application event logs in config.alloy. Labels are
    stored in C:\ProgramData\StackGen\ObserveNow\metric-labels.yaml. Use -Labels
    to set/replace, plain -Exporter metriclabels to re-apply a hand-edited YAML,
    or -Remove to clear custom labels (instance/node/job/host stay).

    collectors enables additional windows_exporter collectors (iis, dns, tcp,
    smb, ...) on top of the base set. Re-running with a different -Collectors
    list replaces the previous extras; -Remove reverts to the base set.

    Compatible with Windows PowerShell 5.1+.

.EXAMPLE
    .\install-exporter.ps1 -Exporter mssql -ConnectionString "sqlserver://monitor_user:pass@localhost/SQLEXPRESS"

.EXAMPLE
    .\install-exporter.ps1 -Exporter applogs -Job snaplogic -LogPath "C:\snaplogic\run\log\*.json,D:\snaplogic\logs\*.log"

.EXAMPLE
    .\install-exporter.ps1 -Exporter applogs
    Applies hand edits made to log-jobs.yaml.

.EXAMPLE
    .\install-exporter.ps1 -Exporter applogs -Job snaplogic -Remove

.EXAMPLE
    .\install-exporter.ps1 -Exporter metriclabels -Labels "application=snaplogic,envtype=slc-vm"

.EXAMPLE
    .\install-exporter.ps1 -Exporter metriclabels -Remove

.EXAMPLE
    .\install-exporter.ps1 -Exporter nginx

.EXAMPLE
    .\install-exporter.ps1 -Exporter collectors -Collectors "iis,dns"

.EXAMPLE
    .\install-exporter.ps1 -Exporter mssql -Remove
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("mssql", "mysql", "postgres", "redis", "kafka", "blackbox", "nginx", "jmx", "applogs", "javalogs", "metriclabels", "otel", "sysevents", "collectors")]
    [string]$Exporter,

    # Connection details for mssql/mysql/postgres/redis/kafka. If omitted, a
    # localhost default is written that you can edit later in the .alloy file.
    [string]$ConnectionString = "",

    # applogs: log file(s) or glob(s) for -Job, comma-separated for several
    # locations, e.g. "C:\ServiceA\logs\*.log,D:\ServiceA\logs\**\*.log".
    # Replaces that job's previous paths; other jobs are left alone.
    [string]$LogPath = "",

    # applogs: value of the job label for -LogPath / -Remove.
    [string]$Job = "",

    # applogs: extra labels for -Job, e.g. "team=payments,env=prod".
    # metriclabels: host metric + windows-events labels, e.g. "application=snaplogic,envtype=slc-vm".
    [string]$Labels = "",

    # ObserveNow OTLP endpoint for otel, e.g. https://traces.example.com
    [string]$TracesUrl = "",

    # Comma-separated extra windows_exporter collectors for 'collectors',
    # e.g. "iis,dns". Replaces the previous extra list on re-run.
    [string]$Collectors = "",

    [switch]$Remove
)

$ErrorActionPreference = "Stop"

# javalogs is the old name of applogs; its jobs default to job="java-services"
# so existing commands, queries and dashboards keep working.
if ($Exporter -eq "javalogs") {
    $Exporter = "applogs"
    if (-not $Job -and ($LogPath -or $Remove)) { $Job = "java-services" }
}

$dataDir       = Join-Path $env:ProgramData "StackGen\ObserveNow"
$confDir       = Join-Path $dataDir "conf.d"
$exportersDir  = Join-Path $env:ProgramFiles "StackGen\ObserveNow\exporters"
$componentConf = Join-Path $confDir "$Exporter.alloy"
$agentService  = "ObserveNowAgent"
$alloyBinary   = Join-Path $env:ProgramFiles "GrafanaLabs\Alloy\alloy-windows-amd64.exe"

$connectionDefaults = @{
    mssql    = "sqlserver://monitor_user:password@localhost:1433"
    mysql    = "monitor_user:password@(localhost:3306)/"
    postgres = "postgresql://postgres:password@localhost:5432/postgres?sslmode=disable"
    redis    = "localhost:6379"
    kafka    = "localhost:9092"
}

function Reload-Agent {
    try {
        Invoke-WebRequest -Method POST -Uri "http://localhost:12345/-/reload" -UseBasicParsing | Out-Null
        Write-Output "Agent configuration reloaded."
    } catch {
        Write-Warning "Live reload failed ($_); restarting the $agentService service instead."
        Restart-Service -Name $agentService -Force
    }
}

if (-not (Test-Path $confDir)) {
    throw "Agent configuration directory not found at $confDir. Install the agent first with installation.ps1."
}

# ---------- applogs: log jobs from log-jobs.yaml ----------
#
# log-jobs.yaml is the single list of log jobs. -Job/-LogPath/-Remove edit it;
# hand edits are applied by running -Exporter applogs with no other options.
# Either way the YAML is turned into a static applogs.alloy, validated, and
# only then reloaded, so a bad edit never reaches the running agent (Alloy
# refuses to start if a config fails to evaluate, so it must not parse the
# YAML itself).
#
# Supported YAML is deliberately small:
#   jobs:
#     - job: <name>
#       path: <file or glob>
#       <label>: <value>      (optional, any number)

if ($Exporter -eq "applogs") {
    $logJobsFile = Join-Path $dataDir "log-jobs.yaml"
    $legacyConf  = Join-Path $confDir "javalogs.alloy"
    $reserved    = @("host", "filename")

    $defaultLogJobs = @(
        "# StackGen ObserveNow - application log jobs"
        "#"
        "# Each entry tails the file(s) matching 'path' and ships every line to"
        "# ObserveNow with the label job=<job>, plus host=<this server>. Any other"
        "# key becomes an extra label. Repeat a job to collect from several places."
        "#"
        "#   - job: snaplogic"
        "#     path: C:\snaplogic\run\log\scheduler_logs.json"
        "#   - job: snaplogic"
        "#     path: D:\snaplogic\logs\*.log"
        "#   - job: billing-api"
        "#     path: E:\apps\billing\logs\**\*.log"
        "#     team: payments"
        "#"
        "# '*' matches within one folder, '**' also matches all subfolders."
        "# Files not modified in the last 48h are skipped."
        "#"
        "# After editing, apply the change (it is validated first; on an error the"
        "# running configuration is kept):"
        "#   .\install-exporter.ps1 -Exporter applogs"
        ""
        "jobs: []"
    )

    function ConvertFrom-YamlScalar([string]$raw, [int]$lineNo) {
        $v = $raw.Trim()
        if ($v.StartsWith("'")) {
            if ($v -notmatch "^'((?:[^']|'')*)'\s*(#.*)?$") {
                throw "log-jobs.yaml line ${lineNo}: unterminated quoted value: $v"
            }
            return $Matches[1].Replace("''", "'")
        }
        if ($v.StartsWith('"')) {
            if ($v -notmatch '^"((?:[^"\\]|\\.)*)"\s*(#.*)?$') {
                throw "log-jobs.yaml line ${lineNo}: unterminated quoted value: $v"
            }
            return ($Matches[1] -replace '\\(.)', '$1')
        }
        return ($v -replace '\s+#.*$', '').Trim()
    }

    # Parses log-jobs.yaml lines into entries that remember their line range,
    # so -Job edits can rewrite the file while keeping the user's comments.
    function ConvertFrom-LogJobs([string[]]$lines) {
        $entries = New-Object System.Collections.ArrayList
        $current = $null
        $sawJobs = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            $n = $i + 1
            if ($line -match '^\s*(#.*)?$') { continue }
            if ($line -match '^jobs:\s*(\[\s*\])?\s*(#.*)?$') { $sawJobs = $true; continue }
            if (-not $sawJobs) {
                throw "log-jobs.yaml line ${n}: expected 'jobs:' before the first entry."
            }
            if ($line -match '^\s*-\s+([A-Za-z_][A-Za-z0-9_]*)\s*:(.*)$') {
                $key = $Matches[1]; $raw = $Matches[2]
                $current = @{ Start = $i; End = $i; Line = $n; Labels = [ordered]@{} }
                [void]$entries.Add($current)
            } elseif ($current -and $line -match '^\s+([A-Za-z_][A-Za-z0-9_]*)\s*:(.*)$') {
                $key = $Matches[1]; $raw = $Matches[2]
                $current.End = $i
            } else {
                throw "log-jobs.yaml line ${n}: cannot read '$($line.Trim())'. Each entry is '- job: <name>' followed by 'path: <file or glob>' and optional '<label>: <value>' lines."
            }
            if ($current.Labels.Contains($key)) {
                throw "log-jobs.yaml line ${n}: '$key' appears twice in the same entry."
            }
            $current.Labels[$key] = ConvertFrom-YamlScalar $raw $n
        }

        foreach ($e in $entries) {
            if (-not $e.Labels["job"])  { throw "log-jobs.yaml line $($e.Line): entry has no 'job'." }
            if (-not $e.Labels["path"]) { throw "log-jobs.yaml line $($e.Line): entry has no 'path'." }
            foreach ($k in $e.Labels.Keys) {
                if ($k.StartsWith("__")) { throw "log-jobs.yaml line $($e.Line): label '$k' is reserved." }
                if ($reserved -contains $k) { throw "log-jobs.yaml line $($e.Line): label '$k' is set automatically; remove it." }
            }
        }
        return ,$entries
    }

    function Format-YamlValue([string]$v) { return "'" + $v.Replace("'", "''") + "'" }
    function Format-AlloyString([string]$v) { return '"' + $v.Replace('\', '\\').Replace('"', '\"') + '"' }

    # Parse -Labels "a=b,c=d"
    $extraLabels = [ordered]@{}
    foreach ($pair in @($Labels -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        if ($pair -notmatch '^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+)$') {
            throw "-Labels: '$pair' is not name=value."
        }
        $name = $Matches[1]; $value = $Matches[2].Trim()
        if ($name.StartsWith("__") -or $reserved -contains $name -or @("job", "path") -contains $name) {
            throw "-Labels: '$name' cannot be set this way."
        }
        $extraLabels[$name] = $value
    }

    if ($LogPath -and -not $Job) { throw "applogs: -LogPath needs -Job, e.g. -Job snaplogic -LogPath 'C:\snaplogic\run\log\*.json'" }
    if ($Labels -and -not $LogPath) { throw "applogs: -Labels is only used together with -Job and -LogPath." }
    if ($Job -and -not $LogPath -and -not $Remove) {
        throw "applogs: -Job needs -LogPath (to add or replace the job) or -Remove (to delete it)."
    }

    # -Remove without -Job: stop collecting app logs entirely, keep the job list.
    if ($Remove -and -not $Job) {
        foreach ($f in @($componentConf, $legacyConf)) {
            if (Test-Path $f) { Remove-Item $f -Force; Write-Output "Removed $f" }
        }
        Reload-Agent
        if (Test-Path $logJobsFile) {
            Write-Output "Kept $logJobsFile; run -Exporter applogs to enable these jobs again, or delete the file."
        }
        exit 0
    }

    # Load the job list (create it from the template on first use).
    $fileExisted = Test-Path $logJobsFile
    $lines = New-Object System.Collections.Generic.List[string]
    if ($fileExisted) {
        foreach ($l in @(Get-Content -Path $logJobsFile -Encoding UTF8)) { $lines.Add($l) }
    } else {
        foreach ($l in $defaultLogJobs) { $lines.Add($l) }
    }
    $entries = ConvertFrom-LogJobs $lines.ToArray()
    $changed = -not $fileExisted

    function Add-LogJobEntry([string]$jobName, [string]$path, $extra) {
        $idx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^jobs:') { $idx = $i; break } }
        if ($idx -lt 0) { $lines.Add("jobs:") } else { $lines[$idx] = "jobs:" }
        $lines.Add("  - job: " + (Format-YamlValue $jobName))
        $lines.Add("    path: " + (Format-YamlValue $path))
        if ($extra) { foreach ($k in $extra.Keys) { $lines.Add("    ${k}: " + (Format-YamlValue $extra[$k])) } }
    }

    # Migrate an old javalogs install: its paths become job "java-services".
    if (Test-Path $legacyConf) {
        $legacyText = Get-Content -Path $legacyConf -Raw
        $migrated = 0
        foreach ($m in [regex]::Matches($legacyText, '__path__\s*=\s*"((?:[^"\\]|\\.)*)"')) {
            $p = $m.Groups[1].Value -replace '\\(.)', '$1'
            $exists = @($entries | Where-Object { $_.Labels["job"] -eq "java-services" -and $_.Labels["path"] -eq $p }).Count -gt 0
            if (-not $exists) { Add-LogJobEntry "java-services" $p $null; $migrated++ }
        }
        if ($migrated -gt 0) {
            Write-Output "Migrated $migrated path(s) from javalogs.alloy into $logJobsFile as job 'java-services'."
            $changed = $true
        }
        $entries = ConvertFrom-LogJobs $lines.ToArray()
    }

    # -Job with -Remove or -LogPath: drop that job's entries (and re-add for -LogPath).
    if ($Job) {
        $old = @($entries | Where-Object { $_.Labels["job"] -eq $Job } | Sort-Object { $_.Start } -Descending)
        foreach ($e in $old) { $lines.RemoveRange($e.Start, $e.End - $e.Start + 1) }

        if ($Remove) {
            if ($old.Count -eq 0) {
                Write-Output "No job '$Job' in $logJobsFile; nothing to remove."
                if (-not $changed) { exit 0 }
            } else {
                Write-Output "Removed job '$Job' ($($old.Count) path(s))."
                $changed = $true
            }
        } else {
            $paths = @($LogPath -split "," | ForEach-Object { $_.Trim().Trim('"').Trim("'") } | Where-Object { $_ })
            if ($paths.Count -eq 0) { throw "applogs: -LogPath is empty." }
            foreach ($p in $paths) {
                Add-LogJobEntry $Job $p $extraLabels
                if ($p -notmatch '\*\*' -and -not (Test-Path $p)) {
                    Write-Warning "Nothing matches '$p' yet; it will be picked up once it exists."
                }
            }
            $verb = if ($old.Count -gt 0) { "Replaced" } else { "Added" }
            Write-Output "$verb job '$Job' with $($paths.Count) path(s)."
            $changed = $true
        }

        $entries = ConvertFrom-LogJobs $lines.ToArray()
        if ($entries.Count -eq 0) {
            for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^jobs:') { $lines[$i] = "jobs: []"; break } }
        }
    }

    # Build applogs.alloy from the entries.
    $newConf = $null
    if ($entries.Count -gt 0) {
        $template = Get-Content (Join-Path $PSScriptRoot "exporter-configs\applogs.alloy") -Raw
        $targets = foreach ($e in $entries) {
            $parts = @("__path__ = " + (Format-AlloyString $e.Labels["path"]))
            foreach ($k in $e.Labels.Keys) {
                if ($k -ne "path") { $parts += "`"$k`" = " + (Format-AlloyString $e.Labels[$k]) }
            }
            $parts += "host = local.file.hostname.content"
            "    { " + ($parts -join ", ") + " },"
        }
        $newConf = $template.Replace("__PATH_TARGETS__", ($targets -join "`n"))
    }

    # Write everything with backups, validate, then roll back or reload.
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $backups = @{}
    foreach ($f in @($logJobsFile, $componentConf, $legacyConf)) {
        if (Test-Path $f) { Copy-Item $f "$f.bak" -Force; $backups[$f] = "$f.bak" }
    }

    if ($changed) {
        [System.IO.File]::WriteAllLines($logJobsFile, $lines.ToArray(), $utf8)
        Write-Output "Wrote $logJobsFile"
    }
    if ($newConf) {
        [System.IO.File]::WriteAllText($componentConf, $newConf, $utf8)
        Write-Output "Wrote $componentConf"
    } elseif (Test-Path $componentConf) {
        Remove-Item $componentConf -Force
    }
    if (Test-Path $legacyConf) { Remove-Item $legacyConf -Force }

    $valid = $true
    if (Test-Path $alloyBinary) {
        Write-Output "Validating configuration"
        & $alloyBinary validate $confDir
        $valid = ($LASTEXITCODE -eq 0)
    } else {
        Write-Warning "Agent binary not found at $alloyBinary; skipping validation."
    }

    if (-not $valid) {
        foreach ($f in @($logJobsFile, $componentConf, $legacyConf)) {
            if ($backups.ContainsKey($f)) { Move-Item $backups[$f] $f -Force }
            elseif (Test-Path $f) { Remove-Item $f -Force }
        }
        Write-Warning "Validation failed; restored the previous log job configuration. The agent was not reloaded."
        exit 1
    }
    foreach ($b in $backups.Values) { if (Test-Path $b) { Remove-Item $b -Force } }

    Reload-Agent

    if ($entries.Count -eq 0) {
        Write-Output "`nNo log jobs configured. Add jobs to $logJobsFile, then run: .\install-exporter.ps1 -Exporter applogs"
    } else {
        Write-Output "`nApp log collection active:"
        $entries | Group-Object { $_.Labels["job"] } | ForEach-Object {
            Write-Output ("  job={0}  ({1} path(s))" -f $_.Name, $_.Count)
        }
        Write-Output "Query in ObserveNow Grafana: {job=`"<job>`", host=`"<hostname>`"}"
    }
    exit 0
}

# ---------- metriclabels: custom labels on host metrics + windows-events ----------
#
# Stock config.alloy only sets instance/node (and job/host on event logs).
# This stamps extra labels into:
#   - discovery.relabel "windows_exporter" rules
#   - loki.source.windowsevent "application" labels = { ... }
# State is kept in metric-labels.yaml so -Remove knows which keys to strip,
# and plain -Exporter metriclabels can re-apply a hand-edited YAML.
# Re-run installation.ps1 rewrites config.alloy; run metriclabels again after.

if ($Exporter -eq "metriclabels") {
    $configPath   = Join-Path $confDir "config.alloy"
    $labelsFile   = Join-Path $dataDir "metric-labels.yaml"
    $reservedKeys = @("instance", "node", "job", "host", "__address__", "filename")

    if (-not (Test-Path $configPath)) {
        throw "Base config not found at $configPath. Install the agent first with installation.ps1."
    }

    function Format-MetricLabelAlloyString([string]$s) {
        return '"' + ($s -replace '\\', '\\' -replace '"', '\"') + '"'
    }

    function Read-MetricLabelsYaml([string]$path) {
        $map = [ordered]@{}
        if (-not (Test-Path $path)) { return $map }
        $inLabels = $false
        foreach ($line in Get-Content $path) {
            if ($line -match '^\s*#') { continue }
            if ($line -match '^\s*labels\s*:\s*$') { $inLabels = $true; continue }
            if (-not $inLabels) { continue }
            if ($line -match '^\S') { break }
            if ($line -match '^\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+?)\s*$') {
                $map[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
            }
        }
        return $map
    }

    function Write-MetricLabelsYaml([string]$path, $map) {
        $lines = @(
            "# StackGen ObserveNow - host metric / windows-events labels",
            "# Managed by: .\install-exporter.ps1 -Exporter metriclabels",
            "# Edit by hand then run: .\install-exporter.ps1 -Exporter metriclabels",
            "labels:"
        )
        foreach ($k in $map.Keys) {
            $lines += "  ${k}: $($map[$k])"
        }
        Set-Content -Path $path -Value ($lines -join "`r`n") -Encoding ASCII
    }

    function Parse-MetricLabelsParam([string]$raw) {
        $map = [ordered]@{}
        foreach ($pair in @($raw -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            $kv = $pair.Split("=", 2)
            if ($kv.Count -ne 2 -or -not $kv[0].Trim() -or -not $kv[1].Trim()) {
                throw "-Labels: '$pair' is not name=value."
            }
            $name = $kv[0].Trim()
            $value = $kv[1].Trim()
            if ($reservedKeys -contains $name -or $name.StartsWith("__")) {
                throw "-Labels: '$name' is reserved; set via install hostname / stock config."
            }
            if ($map.Contains($name)) {
                throw "-Labels: '$name' appears twice. A label key can only have one value."
            }
            $map[$name] = $value
        }
        return $map
    }

    function Apply-MetricLabelsToConfig([string]$alloyText, $labelMap, [bool]$removeOnly) {
        $text = $alloyText

        $relabelPattern = '(?s)(discovery\.relabel\s+"windows_exporter"\s*\{)(.*?)(\n\})'
        $m = [regex]::Match($text, $relabelPattern)
        if (-not $m.Success) {
            throw "Could not find discovery.relabel `"windows_exporter`" block in config.alloy"
        }
        $blockBody = $m.Groups[2].Value

        foreach ($name in @($labelMap.Keys)) {
            $blockBody = [regex]::Replace(
                $blockBody,
                '(?s)\r?\n\s*rule\s*\{\s*target_label\s*=\s*"' + [regex]::Escape($name) + '"\s*replacement\s*=\s*"[^"]*"\s*\}',
                ''
            )
        }

        if (-not $removeOnly) {
            foreach ($name in $labelMap.Keys) {
                $value = $labelMap[$name]
                $rule = @"

  rule {
    target_label = $(Format-MetricLabelAlloyString $name)
    replacement  = $(Format-MetricLabelAlloyString $value)
  }
"@
                $blockBody = $blockBody.TrimEnd() + $rule
            }
        }

        $text = $text.Remove($m.Index, $m.Length).Insert(
            $m.Index,
            $m.Groups[1].Value + $blockBody + $m.Groups[3].Value
        )

        $winEvtPattern = '(?s)(loki\.source\.windowsevent\s+"application"\s*\{.*?labels\s*=\s*\{)(.*?)(\n\s*\})'
        $wm = [regex]::Match($text, $winEvtPattern)
        if ($wm.Success) {
            $labelsBody = $wm.Groups[2].Value
            foreach ($name in @($labelMap.Keys)) {
                $labelsBody = [regex]::Replace(
                    $labelsBody,
                    '(?m)^\s*' + [regex]::Escape($name) + '\s*=\s*"[^"]*"\s*,?\s*\r?\n',
                    ''
                )
            }
            if (-not $removeOnly) {
                $labelsBody = $labelsBody.TrimEnd()
                if ($labelsBody -and -not $labelsBody.TrimEnd().EndsWith(",")) {
                    $labelsBody = $labelsBody.TrimEnd() + ","
                }
                foreach ($name in $labelMap.Keys) {
                    $value = $labelMap[$name]
                    $labelsBody += "`r`n    $name = $(Format-MetricLabelAlloyString $value),"
                }
                $labelsBody += "`r`n  "
            }
            $text = $text.Remove($wm.Index, $wm.Length).Insert(
                $wm.Index,
                $wm.Groups[1].Value + $labelsBody + $wm.Groups[3].Value
            )
        } else {
            Write-Warning "windowsevent labels block not found; metrics relabel rules were still updated."
        }

        return $text
    }

    $labelMap = [ordered]@{}
    if ($Remove) {
        $labelMap = Read-MetricLabelsYaml $labelsFile
        if ($labelMap.Count -eq 0) {
            Write-Output "No metric labels configured at $labelsFile; nothing to remove."
            exit 0
        }
    } elseif ($Labels) {
        $labelMap = Parse-MetricLabelsParam $Labels
        if ($labelMap.Count -eq 0) { throw "-Labels is empty." }
    } else {
        $labelMap = Read-MetricLabelsYaml $labelsFile
        if ($labelMap.Count -eq 0) {
            throw "metriclabels requires -Labels `"a=b,c=d`", or a non-empty $labelsFile then: .\install-exporter.ps1 -Exporter metriclabels"
        }
        Write-Output "Applying labels from $labelsFile"
    }

    $original = Get-Content -Path $configPath -Raw
    $timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $backup = Join-Path $confDir "config.alloy.bkup.$timestamp"
    Copy-Item $configPath $backup

    try {
        $updated = Apply-MetricLabelsToConfig $original $labelMap -removeOnly:$Remove
        Set-Content -Path $configPath -Value $updated -Encoding ASCII

        if (Test-Path $alloyBinary) {
            Write-Output "Validating configuration"
            & $alloyBinary validate $confDir
            if ($LASTEXITCODE -ne 0) {
                Copy-Item $backup $configPath -Force
                throw "alloy validate failed; restored $configPath from backup."
            }
        } else {
            Write-Warning "Agent binary not found at $alloyBinary; skipping validation."
        }

        if ($Remove) {
            if (Test-Path $labelsFile) { Remove-Item $labelsFile -Force }
            Write-Output "Removed custom metric labels from $configPath"
            Write-Output "Backup: $backup"
        } else {
            Write-MetricLabelsYaml $labelsFile $labelMap
            $summary = ($labelMap.Keys | ForEach-Object { "$_=$($labelMap[$_])" }) -join ", "
            Write-Output "Updated $configPath"
            Write-Output "Wrote $labelsFile"
            Write-Output "Labels: $summary"
            Write-Output "Backup: $backup"
            Write-Output "Query: up{job=`"integrations/windows-exporter`",application=`"<value>`"}"
        }

        Reload-Agent
    } catch {
        if (Test-Path $backup) { Copy-Item $backup $configPath -Force }
        throw
    }
    exit 0
}

# ---------- Remove ----------

if ($Remove) {
    if (Test-Path $componentConf) {
        Remove-Item $componentConf -Force
        Write-Output "Removed $componentConf"
    } else {
        Write-Output "No configuration found for '$Exporter'; nothing to remove from conf.d."
    }

    if ($Exporter -eq "nginx") {
        if (Get-ScheduledTask -TaskName "prom-nginx-exporter" -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName "prom-nginx-exporter" -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName "prom-nginx-exporter" -Confirm:$false
        }
        if (Get-Process -Name "nginx-prometheus-exporter" -ErrorAction SilentlyContinue) {
            Stop-Process -Name "nginx-prometheus-exporter" -Force
        }
        Remove-Item (Join-Path $exportersDir "nginx") -Recurse -Force -ErrorAction SilentlyContinue
    }

    if ($Exporter -eq "jmx") {
        Remove-Item (Join-Path $exportersDir "jmx") -Recurse -Force -ErrorAction SilentlyContinue
        Write-Output "Remember to remove the -javaagent flag from your Java services."
    }

    Reload-Agent
    exit 0
}

# ---------- Install ----------

if ($Exporter -eq "otel" -and -not $TracesUrl) {
    throw "otel requires -TracesUrl, e.g. -TracesUrl 'https://traces.example.com'"
}

if ($Exporter -eq "collectors" -and -not $Collectors) {
    throw "collectors requires -Collectors, e.g. -Collectors 'iis,dns'"
}

# Hostname is not substituted here: templates reference the shared
# local.file.hostname.content component defined in config.alloy.
$template = Get-Content (Join-Path $PSScriptRoot "exporter-configs\$Exporter.alloy") -Raw

if ($connectionDefaults.ContainsKey($Exporter)) {
    $conn = if ($ConnectionString) { $ConnectionString } else { $connectionDefaults[$Exporter] }
    $template = $template.Replace("__CONNECTION_STRING__", $conn.Replace("\", "\\"))
    if (-not $ConnectionString) {
        Write-Warning "No -ConnectionString passed; wrote localhost defaults. Edit $componentConf with real credentials, then reload the agent."
    }
}

if ($Exporter -eq "otel") {
    # The otlphttp exporter appends /v1/traces itself
    $TracesUrl = "https://" + ($TracesUrl -replace "^https?://", "")
    $TracesUrl = $TracesUrl -replace "/v1/traces$", ""
    $template = $template.Replace("__TRACES_URL__", $TracesUrl.TrimEnd("/"))
}

if ($Exporter -eq "collectors") {
    $baseCollectors  = @("cpu", "os", "process", "system", "net", "time", "memory", "logical_disk", "service")
    $extraCollectors = @($Collectors -split "," | ForEach-Object { $_.Trim().ToLower() } | Where-Object { $_ })

    $duplicates = @($extraCollectors | Where-Object { $baseCollectors -contains $_ })
    if ($duplicates.Count -gt 0) {
        Write-Warning "Skipping collector(s) already enabled in the base config: $($duplicates -join ', ')"
        $extraCollectors = @($extraCollectors | Where-Object { $baseCollectors -notcontains $_ })
    }
    if ($extraCollectors.Count -eq 0) {
        throw "No extra collectors left to enable after removing base-config duplicates."
    }

    $collectorList = ($extraCollectors | ForEach-Object { "`"$_`"" }) -join ", "
    $template = $template.Replace("__COLLECTORS__", $collectorList)
}

# ---------- Component-specific binaries ----------

if ($Exporter -eq "nginx") {
    $nginxVersion = "1.5.3"
    $nginxDir     = Join-Path $exportersDir "nginx"
    $nginxExe     = Join-Path $nginxDir "nginx-prometheus-exporter.exe"
    $zipName      = "nginx-prometheus-exporter_${nginxVersion}_windows_amd64.zip"
    $zipPath      = Join-Path $env:TEMP $zipName

    if (-not (Test-Path -PathType Container $nginxDir)) {
        New-Item -ItemType Directory -Path $nginxDir -Force | Out-Null
    }

    Write-Output "Downloading nginx-prometheus-exporter v$nginxVersion"
    Invoke-WebRequest -Uri "https://github.com/nginx/nginx-prometheus-exporter/releases/download/v${nginxVersion}/${zipName}" -OutFile $zipPath -UseBasicParsing
    Expand-Archive -Path $zipPath -DestinationPath $nginxDir -Force
    Remove-Item $zipPath -Force

    $taskName = "prom-nginx-exporter"
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    }
    if (Get-Process -Name "nginx-prometheus-exporter" -ErrorAction SilentlyContinue) {
        Stop-Process -Name "nginx-prometheus-exporter" -Force
    }

    $taskAction    = New-ScheduledTaskAction -Execute $nginxExe -Argument "--nginx.scrape-uri=http://localhost:80/stub_status --web.listen-address=127.0.0.1:9113"
    $taskTrigger   = New-ScheduledTaskTrigger -AtStartup
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest
    $taskSettings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -ExecutionTimeLimit 0 -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

    Register-ScheduledTask -TaskName $taskName -Action $taskAction -Trigger $taskTrigger `
        -Principal $taskPrincipal -Settings $taskSettings `
        -Description "StackGen ObserveNow nginx metrics exporter" | Out-Null
    Start-ScheduledTask -TaskName $taskName

    Write-Output "nginx exporter installed (task '$taskName', listening on 127.0.0.1:9113)."
    Write-Output "Ensure stub_status is enabled in nginx: location = /stub_status { stub_status; }"
    Write-Output "If nginx listens on a different port, edit the task action's --nginx.scrape-uri."
}

if ($Exporter -eq "jmx") {
    $jmxVersion = "1.6.0"
    $jmxDir     = Join-Path $exportersDir "jmx"
    $jmxJar     = Join-Path $jmxDir "jmx_prometheus_javaagent.jar"

    if (-not (Test-Path -PathType Container $jmxDir)) {
        New-Item -ItemType Directory -Path $jmxDir -Force | Out-Null
    }

    Write-Output "Downloading Prometheus JMX javaagent v$jmxVersion"
    Invoke-WebRequest -Uri "https://github.com/prometheus/jmx_exporter/releases/download/${jmxVersion}/jmx_prometheus_javaagent-${jmxVersion}.jar" -OutFile $jmxJar -UseBasicParsing

    $jmxConfig = Join-Path $jmxDir "config.yaml"
    if (-not (Test-Path $jmxConfig)) {
        Set-Content -Path $jmxConfig -Value "rules:`n- pattern: `".*`"" -Encoding ASCII
    }

    Write-Output ""
    Write-Output "JMX javaagent installed at: $jmxJar"
    Write-Output "Attach it to each Java service (one port per service, matching jmx.alloy):"
    Write-Output "  java -javaagent:`"$jmxJar`"=9404:`"$jmxConfig`" -jar service.jar"
}

# ---------- Write component configuration, validate, and reload ----------

# Back up any existing version of this component's config so a failed
# validation can be rolled back cleanly.
$backupConf = $null
if (Test-Path $componentConf) {
    $backupConf = "$componentConf.bak"
    Copy-Item $componentConf $backupConf -Force
}

Set-Content -Path $componentConf -Value $template -Encoding ASCII
Write-Output "Wrote $componentConf"

if (Test-Path $alloyBinary) {
    Write-Output "Validating configuration"
    & $alloyBinary validate $confDir
    if ($LASTEXITCODE -ne 0) {
        if ($backupConf) {
            Move-Item $backupConf $componentConf -Force
            Write-Warning "Validation failed; restored the previous $Exporter.alloy. The agent was not reloaded."
        } else {
            Remove-Item $componentConf -Force
            Write-Warning "Validation failed; removed $componentConf. The agent was not reloaded."
        }
        exit 1
    }
} else {
    Write-Warning "Agent binary not found at $alloyBinary; skipping validation."
}

if ($backupConf -and (Test-Path $backupConf)) {
    Remove-Item $backupConf -Force
}

Reload-Agent

Write-Output "`n'$Exporter' monitoring enabled. Verify metrics in ObserveNow Grafana."
