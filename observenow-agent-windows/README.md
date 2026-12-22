# StackGen ObserveNow - Windows Agent

Installs the StackGen ObserveNow agent (built on Grafana Alloy) as a single
Windows service, `ObserveNowAgent`. The base install collects **Windows system
metrics** and **Application event logs** only; everything else is added on
demand with `install-exporter.ps1`.

Compatible with Windows PowerShell 5.1+ (Windows Server 2016 and newer).
All scripts must be run from an elevated (Administrator) PowerShell.

## Contents

```
installation.ps1                        Agent installer
install-exporter.ps1                    Add/remove monitoring components
config.alloy                            Base configuration template
observenow-agent-installer.zip.part1/2  Agent installer (split zip, reassembled at install)
exporter-configs\*.alloy                Per-component configuration templates
healthcheck\agents-health-check.ps1     Restarts the service if it stops
```

## Install the agent

```powershell
.\installation.ps1 -Hostname "server-001" `
    -MetricsUrl "metrics.example.com" `
    -LogsUrl "logs.example.com" `
    -Password "<observenow-password>"
```

URLs may be given with or without scheme/path - they are normalized to
`https://<host>/api/v1/write` (metrics) and `https://<host>/loki/api/v1/push`
(logs). Any legacy Grafana Agent / opsverse-windows-exporter install is
removed automatically. Re-running upgrades in place; a changed `-Hostname`
propagates to all installed components automatically (the hostname is stored
once, in `C:\ProgramData\StackGen\ObserveNow\hostname.txt`, and every config
references it).

After install, verify: `Invoke-WebRequest http://localhost:12345/-/healthy -UseBasicParsing`

## Add monitoring components

```powershell
.\install-exporter.ps1 -Exporter mssql -ConnectionString "sqlserver://monitor_user:pass@localhost:1433"
.\install-exporter.ps1 -Exporter nginx
.\install-exporter.ps1 -Exporter applogs -Job snaplogic -LogPath "C:\snaplogic\run\log\*.json"
.\install-exporter.ps1 -Exporter metriclabels -Labels "application=snaplogic,envtype=slc-vm"
.\install-exporter.ps1 -Exporter otel -TracesUrl "https://traces.example.com"
.\install-exporter.ps1 -Exporter collectors -Collectors "iis,dns"
.\install-exporter.ps1 -Exporter mssql -Remove
```

| Exporter    | What it does                                                        | Required parameter |
|-------------|---------------------------------------------------------------------|--------------------|
| `mssql`     | SQL Server metrics (built-in exporter)                              | `-ConnectionString` (defaults to localhost) |
| `mysql`     | MySQL metrics (built-in)                                            | `-ConnectionString` (defaults to localhost) |
| `postgres`  | PostgreSQL metrics (built-in)                                       | `-ConnectionString` (defaults to localhost) |
| `redis`     | Redis metrics (built-in)                                            | `-ConnectionString` (defaults to localhost) |
| `kafka`     | Kafka metrics (built-in)                                            | `-ConnectionString` (defaults to localhost) |
| `blackbox`  | HTTP/TCP endpoint probing (built-in)                                | - (edit targets in the .alloy file) |
| `nginx`     | nginx metrics; downloads nginx-prometheus-exporter, runs as scheduled task | - (requires stub_status in nginx) |
| `jmx`       | JVM metrics; downloads the Prometheus JMX javaagent jar             | - (attach jar to Java services, instructions printed) |
| `applogs`   | Tails application log files to Loki, one `job` label per app (see below) | `-Job` + `-LogPath`, or edit `log-jobs.yaml` |
| `javalogs`  | Old name of `applogs`; `-Job` defaults to `java-services`           | `-LogPath` |
| `metriclabels` | Custom labels on Windows host metrics + Application event logs   | `-Labels "a=b,c=d"` |
| `otel`      | OTLP trace receiver on 127.0.0.1:4317 (gRPC) / 4318 (HTTP)          | `-TracesUrl` |
| `sysevents` | Ships the Windows "System" event log channel                        | - |
| `collectors`| Extra windows_exporter collectors on top of the base set            | `-Collectors "iis,dns"` |

## Add labels on host metrics

Stock install only sets `instance` / `node` (from hostname). To add filters like
`application` or `envtype` on Windows metrics and Application event logs:

```powershell
.\install-exporter.ps1 -Exporter metriclabels -Labels "application=snaplogic,envtype=slc-vm"
.\install-exporter.ps1 -Exporter metriclabels -Remove
```

Labels are stored in `C:\ProgramData\StackGen\ObserveNow\metric-labels.yaml` and
written into `conf.d\config.alloy` (relabel rules + windowsevent labels). Re-run
after `installation.ps1` (that file rewrites `config.alloy`). Reserved names
`instance`, `node`, `job`, `host` cannot be set this way.

Query: `up{job="integrations/windows-exporter", application="snaplogic"}`

## Collect application log files

Log jobs live in one file, `C:\ProgramData\StackGen\ObserveNow\log-jobs.yaml`
(the Windows equivalent of adding log jobs to the old `agent.yaml`). Each
entry tails the files matching `path` and labels every line with `job`,
`host` (automatic) and any extra keys you add:

```yaml
jobs:
  - job: snaplogic
    path: C:\snaplogic\run\log\scheduler_logs.json
  - job: snaplogic                       # same job, another location
    path: D:\snaplogic\logs\*.log
  - job: billing-api
    path: E:\apps\billing\logs\**\*.log   # ** = include subfolders
    team: payments                       # extra label
```

Two ways to manage it - they edit the same file, so mix them freely:

```powershell
# 1. Edit log-jobs.yaml by hand, then apply it:
.\install-exporter.ps1 -Exporter applogs

# 2. Or add / replace / remove a job from the command line:
.\install-exporter.ps1 -Exporter applogs -Job snaplogic -LogPath "C:\snaplogic\run\log\*.json,D:\snaplogic\logs\*.log"
.\install-exporter.ps1 -Exporter applogs -Job billing-api -LogPath "E:\apps\billing\logs\**\*.log" -Labels "team=payments"
.\install-exporter.ps1 -Exporter applogs -Job snaplogic -Remove
.\install-exporter.ps1 -Exporter applogs -Remove     # stop all app logs (log-jobs.yaml is kept)
```

- `-LogPath` for an existing job replaces that job's paths; other jobs are untouched.
- Applying validates first. A mistake in the YAML is reported with its line
  number and the running configuration is kept - a bad edit cannot stop the agent.
- The YAML is not read live: hand edits take effect when you run
  `-Exporter applogs`. (`conf.d\applogs.alloy` is generated - do not edit it.)
- Files not modified in the last 48h are skipped. `host` and `filename` are
  set automatically and cannot be used as label names.
- Existing `javalogs` installs are migrated automatically the first time
  `applogs` (or `javalogs`) runs: their paths become `job: java-services`
  entries, so existing queries and dashboards keep working and already-read
  files are not re-sent.

Query: `{job="snaplogic", host="<hostname>"}`

## How components are loaded

Each component is a `<name>.alloy` file in
`C:\ProgramData\StackGen\ObserveNow\conf.d`. The agent loads every `.alloy`
file in that directory as one configuration. Configs are validated before the
agent is live-reloaded; a failed validation is rolled back automatically.

Connection-string defaults are placeholders - edit the `.alloy` file with real
credentials, then reload:

```powershell
Invoke-WebRequest -Method POST -Uri http://localhost:12345/-/reload -UseBasicParsing
```

## Operational notes

- Exclude `C:\ProgramData\GrafanaLabs\Alloy` from antivirus real-time
  scanning - the agent writes bookmark/WAL files there constantly.
- Base metric collectors: cpu, os, process, system, net, time, memory,
  logical_disk, service. Add role-specific ones (iis, dns, ...) via the
  `collectors` exporter above.
- Troubleshooting: agent UI at `http://localhost:12345`, validate configs with
  `& "C:\Program Files\GrafanaLabs\Alloy\alloy-windows-amd64.exe" validate "C:\ProgramData\StackGen\ObserveNow\conf.d"`.
- A scheduled task (`agents-health-check`) restarts the service if it stops.

## Validate telemetry

In ObserveNow Grafana Explore (metrics):

```promql
up{job="integrations/windows-exporter", instance="<hostname>"}
windows_os_info{instance="<hostname>"}
```

In ObserveNow Grafana Explore (logs):

```logql
{job="windows-events", host="<hostname>"}
```
