[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Urls')]
    [AllowEmptyString()]
    [string[]]$Url,

    [Parameter(ParameterSetName = 'List')]
    [string]$UrlList,

    [string]$Destination,

    [string]$MdmCli,

    [ValidateSet('firefox', 'chrome', 'edge', 'brave', 'opera', 'vivaldi', 'chromium', 'whale', 'safari')]
    [string]$DouyinBrowser,

    [string]$DouyinProfile,

    [uri]$DouyinMediaUrl,

    [switch]$EdgeDirectCli,

    [switch]$Background,

    [ValidateRange(1, 128)]
    [int]$Connections = 1
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$windowsHost = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$macHost = -not $windowsHost -and $IsMacOS
$browserRequested = $PSBoundParameters.ContainsKey('DouyinBrowser') -or $DouyinProfile -or $DouyinMediaUrl -or $EdgeDirectCli
if ($Background -and $browserRequested) {
    throw '-Background cannot be combined with a browser profile or browser download option.'
}
$backgroundDouyin = $Background -or -not $browserRequested

$logDirectory = Join-Path $PSScriptRoot 'mdm-logs'
[void][IO.Directory]::CreateDirectory($logDirectory)
$runLog = Join-Path $logDirectory ('run-{0:yyyyMMdd-HHmmssfff}-{1}.log' -f (Get-Date), $PID)

function Write-MdmStatus([string]$Message) {
    $text = $Message -replace 'https?://\S+', '[URL]'
    Write-Host $text
    Add-Content -LiteralPath $runLog -Value $text -Encoding UTF8
}

Write-MdmStatus "MDM run started. Log: $runLog"

if (-not $DouyinBrowser) {
    $DouyinBrowser = if ($windowsHost) { 'edge' } elseif ($macHost) { 'safari' } else { 'firefox' }
}
if ($DouyinBrowser -eq 'safari' -and -not $macHost) {
    throw 'Safari browser sessions are available on macOS.'
}

if ($PSCmdlet.ParameterSetName -eq 'List') {
    if (-not $UrlList) {
        $UrlList = Join-Path $PSScriptRoot 'links.txt'
    }
    if (-not (Test-Path -LiteralPath $UrlList -PathType Leaf)) {
        throw "URL list not found: $UrlList"
    }
    $Url = Get-Content -LiteralPath $UrlList -Encoding UTF8
}

$urls = @($Url | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
if ($urls.Count -eq 0) {
    throw 'Add at least one HTTP or HTTPS URL to the list, or pass it with -Url.'
}
if ($DouyinMediaUrl -and (!$windowsHost -or $DouyinBrowser -ne 'edge' -or $urls.Count -ne 1 -or
    $urls[0] -notmatch '^https://(www\.)?douyin\.com/video/[0-9]+/?([?#].*)?$')) {
    throw '-DouyinMediaUrl is available for one Douyin video at a time in Microsoft Edge on Windows.'
}
if ($EdgeDirectCli -and (!$windowsHost -or $DouyinBrowser -ne 'edge' -or $DouyinMediaUrl)) {
    throw '-EdgeDirectCli requires Windows and a Douyin clip detected in Edge.'
}

$videoCli = $MdmCli
$douyinCli = $MdmCli
if (-not $MdmCli -and $windowsHost) {
    $MdmCli = Join-Path $env:LOCALAPPDATA 'Programs\Mister Download Manager\misterdownloadmanager-cli.exe'
    $douyinCli = Join-Path $PSScriptRoot 'mdm-cli-session\misterdownloadmanager-cli.exe'
    $videoCli = Join-Path $PSScriptRoot 'mdm-cli\misterdownloadmanager-cli.exe'
    if (-not (Test-Path -LiteralPath $videoCli -PathType Leaf)) {
        $videoCli = $MdmCli
    }
    if (-not (Test-Path -LiteralPath $douyinCli -PathType Leaf)) {
        $douyinCli = $MdmCli
    }
} elseif (-not $MdmCli) {
    $MdmCli = (Get-Command misterdownloadmanager-cli -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $MdmCli -and $macHost) {
        $MdmCli = '/Applications/Mister Download Manager.app/Contents/MacOS/misterdownloadmanager-cli'
    }
    $douyinCli = Join-Path $PSScriptRoot 'mdm-cli-session/misterdownloadmanager-cli'
    $videoCli = if (Test-Path -LiteralPath $douyinCli -PathType Leaf) { $douyinCli } else { $MdmCli }
    $douyinCli = $videoCli
}
if (-not $Destination) {
    $Destination = Join-Path $PSScriptRoot 'downloads'
}
$outputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
[void][IO.Directory]::CreateDirectory($outputPath)

$completed = 0
$failed = 0
for ($index = 0; $index -lt $urls.Count; $index++) {
    $position = $index + 1
    $address = $null
    if (-not [Uri]::TryCreate($urls[$index], [UriKind]::Absolute, [ref]$address) -or
        $address.Scheme -notin @('http', 'https')) {
        Write-MdmStatus "Item $position is not a valid HTTP or HTTPS URL."
        $failed++
        continue
    }

    $command = 'get'
    $cli = $MdmCli
    $viralHogVideo = $address.Host -in @('viralhog.com', 'www.viralhog.com') -and
        $address.AbsolutePath -match '^/watch/file/[0-9]+$'
    $douyinVideo = $address.Host -in @('douyin.com', 'www.douyin.com') -and
        $address.AbsolutePath -match '^/video/[0-9]+/?$'
    if ($viralHogVideo -or ($douyinVideo -and $backgroundDouyin)) {
        $videoId = ($address.AbsolutePath.TrimEnd('/') -split '/')[-1]
        $provider = if ($viralHogVideo) { 'ViralHog' } else { 'Douyin' }
        Write-MdmStatus "[$position/$($urls.Count)] $provider $videoId. Resolving the public player in the background."
        try {
            $node = Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1
            $backgroundCli = if ($douyinCli -and (Test-Path -LiteralPath $douyinCli -PathType Leaf)) { $douyinCli } else { $MdmCli }
            if (-not $backgroundCli -or -not (Test-Path -LiteralPath $backgroundCli -PathType Leaf)) {
                throw 'Mister Download Manager CLI was not found. Specify its path using -MdmCli.'
            }
            $transferConnections = if ($PSBoundParameters.ContainsKey('Connections')) { $Connections } else { 8 }
            & $node.Source (Join-Path $PSScriptRoot 'Download-VideoBackground.mjs') --url $address.AbsoluteUri `
                --destination $outputPath --mdm-cli (Resolve-Path -LiteralPath $backgroundCli).Path `
                --connections $transferConnections 2>&1 | ForEach-Object { Write-MdmStatus ([string]$_) }
            if ($LASTEXITCODE -ne 0) { throw "Background downloader exited $LASTEXITCODE." }
            $completed++
        } catch {
            Write-MdmStatus "Item $position failed: $($_.Exception.Message)"
            $failed++
            if ($position -lt $urls.Count) {
                Write-MdmStatus "Queue stopped. The remaining $($urls.Count - $position) link(s) were not started."
            }
            break
        }
        continue
    }
    if ($douyinVideo -and $windowsHost -and $DouyinBrowser -eq 'edge') {
        $edgeHelper = Join-Path $PSScriptRoot 'Download-DouyinFromEdge.ps1'
        $videoId = ($address.AbsolutePath.TrimEnd('/') -split '/')[-1]
        Write-MdmStatus "[$position/$($urls.Count)] Douyin $videoId. Looking for the full MP4 in the regular Edge profile."
        try {
            $transfer = @{}
            if ($EdgeDirectCli) { $transfer.DirectMdmCli = $douyinCli }
            & $edgeHelper -Url $address -Destination $outputPath -EdgeProfile $DouyinProfile -PreviouslyDetectedMp4 $DouyinMediaUrl @transfer 6>&1 | ForEach-Object {
                Write-MdmStatus ([string]$_)
            }
            $completed++
        } catch {
            Write-MdmStatus "Item $position failed: $($_.Exception.Message)"
            $failed++
            if ($position -lt $urls.Count) {
                Write-MdmStatus "Queue stopped. The remaining $($urls.Count - $position) link(s) were not opened."
            }
            break
        }
        continue
    }
    if ($viralHogVideo -or $douyinVideo) {
        $command = 'video-get'
        $cli = if ($douyinVideo) { $douyinCli } else { $videoCli }
    }
    if (-not $cli -or -not (Test-Path -LiteralPath $cli -PathType Leaf)) {
        Write-MdmStatus "Item $position could not find misterdownloadmanager-cli.exe. Specify its path with -MdmCli."
        $failed++
        continue
    }

    $cliPath = (Resolve-Path -LiteralPath $cli).ProviderPath
    Write-MdmStatus "[$position/$($urls.Count)] $command $($address.Host)"
    $previousBrowser = [Environment]::GetEnvironmentVariable('MDM_CLI_VIDEO_COOKIE_BROWSER', 'Process')
    $previousProfile = [Environment]::GetEnvironmentVariable('MDM_CLI_VIDEO_COOKIE_PROFILE', 'Process')
    try {
        if ($douyinVideo) {
            Write-MdmStatus "Using the $DouyinBrowser browser session for this Douyin item."
            [Environment]::SetEnvironmentVariable('MDM_CLI_VIDEO_COOKIE_BROWSER', $DouyinBrowser, 'Process')
            [Environment]::SetEnvironmentVariable('MDM_CLI_VIDEO_COOKIE_PROFILE', $DouyinProfile, 'Process')
            & $cliPath --json $command $urls[$index] -o $outputPath -c $Connections | ForEach-Object {
                $message = $_ | ConvertFrom-Json -ErrorAction SilentlyContinue
                if ($message.event -eq 'progress') {
                    Write-Progress -Activity "Downloading Douyin item $position" -Status ('{0:N1} MB' -f ($message.downloaded / 1MB))
                } elseif ($message.error) {
                    Write-MdmStatus $message.error
                } elseif ($message.event -eq 'done') {
                    Write-MdmStatus "Saved $($message.path)"
                } elseif ($message.event -eq 'note' -and $message.text) {
                    Write-MdmStatus $message.text
                }
            }
            $downloadExit = $LASTEXITCODE
            Write-Progress -Activity "Downloading Douyin item $position" -Completed
        } else {
            & $cliPath $command $urls[$index] -o $outputPath -c $Connections
            $downloadExit = $LASTEXITCODE
        }
    } finally {
        if ($douyinVideo) {
            [Environment]::SetEnvironmentVariable('MDM_CLI_VIDEO_COOKIE_BROWSER', $previousBrowser, 'Process')
            [Environment]::SetEnvironmentVariable('MDM_CLI_VIDEO_COOKIE_PROFILE', $previousProfile, 'Process')
        }
    }
    if ($downloadExit -ne 0) {
        Write-MdmStatus "Item $position failed (MDM exit code $downloadExit)."
        $failed++
    } else {
        $completed++
    }
}

Write-MdmStatus "Completed: $completed/$($urls.Count). Output: $outputPath"
if ($failed -gt 0) {
    exit 1
}
