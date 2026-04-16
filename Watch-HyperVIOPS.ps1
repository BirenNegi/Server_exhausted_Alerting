#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Monitors Hyper-V VMs for excessive IOPS and sends Discord alerts.

.DESCRIPTION
    Continuously polls per-VM disk I/O performance counters on the local Hyper-V node.
    When any VM exceeds the defined IOPS threshold, a Discord webhook notification is fired
    with the VM name, node name, current IOPS, and a timestamp.

.PARAMETER DiscordWebhookUrl
    Your Discord channel webhook URL.

.PARAMETER IOPSThreshold
    Total IOPS (Read + Write) per VM that triggers an alert. Default: 5000.

.PARAMETER SampleIntervalSeconds
    How often (in seconds) to poll counters. Default: 30.

.PARAMETER AlertCooldownMinutes
    Minimum minutes between repeat alerts for the same VM. Default: 10.

.PARAMETER LogPath
    Path to write the rolling log file. Default: script directory.

.EXAMPLE
    .\Watch-HyperVIOPS.ps1 -DiscordWebhookUrl "https://discord.com/api/webhooks/..." -IOPSThreshold 3000

.EXAMPLE
    # Run silently as a scheduled task
    .\Watch-HyperVIOPS.ps1 -DiscordWebhookUrl "https://discord.com/api/webhooks/..." -IOPSThreshold 5000 -SampleIntervalSeconds 60
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^https://discord(app)?\.com/api/webhooks/.+')]
    [string]$DiscordWebhookUrl,

    [Parameter(Mandatory = $false)]
    [int]$IOPSThreshold = 5000,

    [Parameter(Mandatory = $false)]
    [int]$SampleIntervalSeconds = 30,

    [Parameter(Mandatory = $false)]
    [int]$AlertCooldownMinutes = 10,

    [Parameter(Mandatory = $false)]
    [string]$LogPath = "C:\Scripts\HyperV-IOPS-Monitor.log"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Force TLS 1.2 and IPv4 for all outbound web requests
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
[System.Net.ServicePointManager]::DnsRefreshTimeout = 0

function Resolve-IPv4 {
    param([string]$Hostname)
    try {
        $ipv4 = [System.Net.Dns]::GetHostAddresses($Hostname) |
                Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
                Select-Object -First 1
        if ($ipv4) { return $ipv4.ToString() }
    }
    catch {}
    return $null
}

# --- Helpers --------------------------------------------------------------

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $ts   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts] [$Level] $Message"
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
    switch ($Level) {
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red    }
        default { Write-Host $line -ForegroundColor Cyan   }
    }
}

function Send-DiscordAlert {
    param(
        [string]$VMName,
        [string]$NodeName,
        [double]$ReadIOPS,
        [double]$WriteIOPS,
        [double]$TotalIOPS,
        [double]$ReadMBps,
        [double]$WriteMBps
    )

    $totalMBps    = [math]::Round($ReadMBps + $WriteMBps, 2)
    $totalIOPSStr = [math]::Round($TotalIOPS, 0).ToString()
    $readIOPSStr  = [math]::Round($ReadIOPS, 0).ToString()
    $writeIOPSStr = [math]::Round($WriteIOPS, 0).ToString()
    $detectedAt   = Get-Date -Format 'dd MMM yyyy HH:mm:ss'
    $utcTimestamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')

    # Build JSON manually - avoids ConvertTo-Json boolean/depth issues
    $json = @"
{
  "username": "Hyper-V IOPS Monitor",
  "embeds": [
    {
      "title": "High IOPS Detected",
      "description": "VM **$VMName** has exceeded the **$IOPSThreshold IOPS** threshold on node **$NodeName**.",
      "color": 15158332,
      "fields": [
        { "name": "VM Name",      "value": "$VMName",             "inline": true  },
        { "name": "Node",         "value": "$NodeName",           "inline": true  },
        { "name": "Total IOPS",   "value": "$totalIOPSStr",       "inline": true  },
        { "name": "Read IOPS",    "value": "$readIOPSStr",        "inline": true  },
        { "name": "Write IOPS",   "value": "$writeIOPSStr",       "inline": true  },
        { "name": "Throughput",   "value": "$totalMBps MB/s",     "inline": true  },
        { "name": "Detected At",  "value": "$detectedAt",         "inline": false },
        { "name": "Threshold",    "value": "$IOPSThreshold IOPS", "inline": true  }
      ],
      "footer": { "text": "Hyper-V IOPS Monitor - $NodeName" },
      "timestamp": "$utcTimestamp"
    }
  ]
}
"@

    try {
        # Resolve discord.com to IPv4 to avoid IPv6 timeout issues
        $ipv4 = Resolve-IPv4 -Hostname "discord.com"
        if ($ipv4) {
            $targetUrl = $DiscordWebhookUrl -replace "discord\.com", $ipv4
            Write-Log "Resolved discord.com to IPv4: $ipv4"
        }
        else {
            $targetUrl = $DiscordWebhookUrl
            Write-Log "IPv4 resolution failed, using original URL" -Level WARN
        }

        $response = Invoke-RestMethod -Uri $targetUrl `
                                      -Method Post `
                                      -Body $json `
                                      -ContentType 'application/json; charset=utf-8' `
                                      -Headers @{ Host = "discord.com" } `
                                      -TimeoutSec 15
        Write-Log "Discord alert sent for VM: $VMName (Total IOPS: $totalIOPSStr)"
    }
    catch {
        $statusCode = $null
        $errBody    = $null
        try { $statusCode = $_.Exception.Response.StatusCode.value__ } catch {}
        try {
            $stream  = $_.Exception.Response.GetResponseStream()
            $errBody = (New-Object System.IO.StreamReader($stream)).ReadToEnd()
        } catch {}
        Write-Log "Failed to send Discord alert. HTTP $statusCode | $errBody | $_" -Level ERROR
    }
}

function Get-VMIOPSCounters {
    <#
    Reads Hyper-V per-VM storage counters.
    Counter paths use the Virtual Machine ID (GUID) as the instance name.
    We resolve GUIDs back to friendly VM names via Get-VM.
    #>

    # Build a GUID to VMName lookup table
    $vmMap = @{}
    try {
        Get-VM | ForEach-Object { $vmMap[$_.VMId.ToString().ToUpper()] = $_.Name }
    }
    catch {
        Write-Log "Get-VM failed - is Hyper-V role installed? Error: $_" -Level ERROR
        return $null
    }

    if ($vmMap.Count -eq 0) {
        Write-Log "No running VMs found on this node." -Level WARN
        return $null
    }

    # Counter set: Hyper-V Virtual Storage Device
    $counterPaths = @(
        '\Hyper-V Virtual Storage Device(*)\Read Operations/Sec'
        '\Hyper-V Virtual Storage Device(*)\Write Operations/Sec'
        '\Hyper-V Virtual Storage Device(*)\Read Bytes/Sec'
        '\Hyper-V Virtual Storage Device(*)\Write Bytes/Sec'
    )

    try {
        $samples = Get-Counter -Counter $counterPaths -SampleInterval 2 -MaxSamples 2 -ErrorAction Stop
    }
    catch {
        Write-Log "Get-Counter failed: $_" -Level ERROR
        return $null
    }

    if ($samples.CounterSamples.Count -eq 0) {
        Write-Log "Get-Counter returned no samples." -Level WARN
        return $null
    }

    # Aggregate the last sample set by instance
    $lastSample = $samples.CounterSamples | Where-Object { $_.Timestamp -eq ($samples.CounterSamples.Timestamp | Sort-Object | Select-Object -Last 1) }
    if ($lastSample.Count -eq 0) {
        Write-Log "No latest counter samples were found." -Level WARN
        return $null
    }

    # Group by VM GUID or VM name found in the instance string
    $vmStats = @{}

    foreach ($s in $lastSample) {
        # Instance names look like: "6f3a1b2c-..._Ide Controller 0_0_Hard Disk Image 1"
        # Extract the GUID portion (first 36 chars or first segment)
        $rawInstance = $s.InstanceName
        $vmName      = $null

        if ($rawInstance -match '([0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})') {
            $guidKey = $matches[1].ToUpper()
            if ($vmMap.ContainsKey($guidKey)) {
                $vmName = $vmMap[$guidKey]
            }
        }

        if (-not $vmName) {
            foreach ($possibleVM in $vmMap.Values | Sort-Object Length -Descending) {
                if ($rawInstance -like "*$possibleVM*") {
                    $vmName = $possibleVM
                    break
                }
            }
        }

        if (-not $vmName) { continue }

        if (-not $vmStats.ContainsKey($vmName)) {
            $vmStats[$vmName] = @{ ReadIOPS=0; WriteIOPS=0; ReadBps=0; WriteBps=0 }
        }

        switch -Wildcard ($s.Path) {
            '*Read Operations/Sec'  { $vmStats[$vmName].ReadIOPS  += $s.CookedValue }
            '*Write Operations/Sec' { $vmStats[$vmName].WriteIOPS += $s.CookedValue }
            '*Read Bytes/Sec'       { $vmStats[$vmName].ReadBps   += $s.CookedValue }
            '*Write Bytes/Sec'      { $vmStats[$vmName].WriteBps  += $s.CookedValue }
        }
    }

    return $vmStats
}

# --- Main loop ------------------------------------------------------------

Write-Log "============================================="
Write-Log " Hyper-V IOPS Monitor starting"
Write-Log " Node          : $env:COMPUTERNAME"
Write-Log " IOPS Threshold: $IOPSThreshold"
Write-Log " Poll Interval : ${SampleIntervalSeconds}s"
Write-Log " Alert Cooldown: ${AlertCooldownMinutes}m"
Write-Log " Log File      : $LogPath"
Write-Log "============================================="

# Track last alert time per VM to enforce cooldown
$lastAlertTime = @{}
$nodeName      = $env:COMPUTERNAME

while ($true) {
    try {
        $vmStats = Get-VMIOPSCounters

        if ($null -ne $vmStats) {
            foreach ($vmName in $vmStats.Keys) {
                $stats      = $vmStats[$vmName]
                $totalIOPS  = $stats.ReadIOPS + $stats.WriteIOPS
                $readMBps   = [math]::Round($stats.ReadBps  / 1MB, 2)
                $writeMBps  = [math]::Round($stats.WriteBps / 1MB, 2)

                Write-Log "VM: $vmName | R-IOPS: $([math]::Round($stats.ReadIOPS,0)) | W-IOPS: $([math]::Round($stats.WriteIOPS,0)) | Total: $([math]::Round($totalIOPS,0)) | $readMBps MB/s R / $writeMBps MB/s W"

                if ($totalIOPS -ge $IOPSThreshold) {
                    $now           = Get-Date
                    $lastAlert     = if ($lastAlertTime.ContainsKey($vmName)) { $lastAlertTime[$vmName] } else { [datetime]::MinValue }
                    $cooldownPassed = ($now - $lastAlert).TotalMinutes -ge $AlertCooldownMinutes

                    if ($cooldownPassed) {
                        Write-Log "THRESHOLD EXCEEDED - VM: $vmName | Total IOPS: $([math]::Round($totalIOPS,0)) - Sending Discord alert" -Level WARN
                        Send-DiscordAlert -VMName     $vmName `
                                          -NodeName   $nodeName `
                                          -ReadIOPS   $stats.ReadIOPS `
                                          -WriteIOPS  $stats.WriteIOPS `
                                          -TotalIOPS  $totalIOPS `
                                          -ReadMBps   $readMBps `
                                          -WriteMBps  $writeMBps
                        $lastAlertTime[$vmName] = $now
                    }
                    else {
                        $nextAlert = [math]::Round($AlertCooldownMinutes - ($now - $lastAlert).TotalMinutes, 1)
                        Write-Log "THRESHOLD EXCEEDED - VM: $vmName | Alert suppressed (cooldown, next alert in ${nextAlert}m)" -Level WARN
                    }
                }
            }
        }
    }
    catch {
        Write-Log "Unexpected error in main loop: $_" -Level ERROR
    }

    Start-Sleep -Seconds $SampleIntervalSeconds
}
