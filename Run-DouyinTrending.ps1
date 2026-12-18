[CmdletBinding()]
param(
    [ValidateRange(1, 10)]
    [int]$Count = 3,

    [ValidateRange(0, 10)]
    [int]$ViralHogCount = 0,

    [string]$Destination,

    [string]$QueueFile = (Join-Path $PSScriptRoot 'links.txt'),

    [string]$SelectionFile,

    [string]$MdmCli,

    [string]$EdgeProfile,

    [switch]$EdgeDirectCli,

    [switch]$Background,

    [switch]$ListOnly
)

$ErrorActionPreference = 'Stop'
if ($ViralHogCount -gt $Count) { throw '-ViralHogCount must be between zero and the total -Count.' }
if ($Background -and ($EdgeDirectCli -or $EdgeProfile)) { throw 'Choose background mode or the Edge extension.' }
$board = 'https://data.eartip.cn/static/tophub/index.html'
$viralHogBoard = 'https://viralhog.com/watch/category/trending'
$linksFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($QueueFile)
$utf8 = [Text.UTF8Encoding]::new($false)
$mutex = [Threading.Mutex]::new($false, 'Local\MdmDouyinTrendingQueue')
$ownsMutex = $false

function Get-QueuedVideoKeys {
    if (Test-Path -LiteralPath $linksFile -PathType Leaf) {
        foreach ($line in [IO.File]::ReadLines($linksFile)) {
            if ($line -match '^\s*https?://(?:www\.)?douyin\.com/video/([0-9]{16,24})(?:[/?#]|\s*$)') {
                'douyin:' + $Matches[1]
            } elseif ($line -match '^\s*https?://(?:www\.)?viralhog\.com/watch/file/(\d+)(?:[/?#]|\s*$)') {
                'viralhog:' + $Matches[1]
            }
        }
    }
}

function Get-RankedVideos {
    $page = Invoke-WebRequest -Uri $board -UseBasicParsing -TimeoutSec 25
    # TopHub's Douyin overall video ranking card, which includes individual video links.
    $card = [regex]::Match($page.Content,
        '(?s)<div class="cc-cd" id="node-221">(?<body>.*?)(?=<div class="cc-cd" id="node-\d+"|\z)')
    if (-not $card.Success -or $card.Groups['body'].Value -notmatch '/n/DpQvNABoNE') {
        throw 'The public Douyin video ranking card was not found.'
    }

    $rowPattern = @'
(?sx)
<a\s+href="https://(?:www\.)?douyin\.com/video/(?<id>\d{16,24})" [^>]*>
\s*<div\s+class="cc-cd-cb-ll">\s*
<span\s+class="s[^"]*">\s*(?<rank>\d+)\s*</span>\s*
<span\s+class="t">(?<title>.*?)</span>\s*
<span\s+class="e">\s*(?<views>[\d,]+)\s*次播放\s*</span>
'@
    foreach ($row in [regex]::Matches($card.Groups['body'].Value, $rowPattern)) {
        $id = $row.Groups['id'].Value
        $title = [Net.WebUtility]::HtmlDecode($row.Groups['title'].Value) -replace '\s+', ' '
        [pscustomobject]@{
            SourceType = 'douyin'
            Id = $id
            Rank = [int]$row.Groups['rank'].Value
            Title = $title.Trim()
            Views = [long]($row.Groups['views'].Value -replace ',', '')
            Url = "https://www.douyin.com/video/$id"
        }
    }
}

function Get-RankedViralHogVideos {
    $rank = 0
    $seen = [Collections.Generic.HashSet[string]]::new()
    for ($pageNumber = 1; $pageNumber -le 3; $pageNumber++) {
        try {
            $page = Invoke-WebRequest -Uri "${viralHogBoard}?page=$pageNumber" -UseBasicParsing -TimeoutSec 25
        } catch {
            Write-Warning "ViralHog Trending page $pageNumber could not be read: $($_.Exception.Message)"
            break
        }
        $cards = [regex]::Matches($page.Content, '(?is)<a\b[^>]*\bhref\s*=\s*["''](?:https://(?:www\.)?viralhog\.com)?/watch/file/(?<id>\d+)[^"'']*["''][^>]*>(?<card>.*?)</a>')
        if (-not $cards.Count) { break }
        foreach ($card in $cards) {
            $id = $card.Groups['id'].Value
            if (-not $seen.Add($id)) { continue }
            $rank++
            $body = $card.Groups['card'].Value
            $title = [regex]::Match($body, '(?is)<div\b[^>]*class="[^"]*line-clamp-2[^"]*"[^>]*\btitle="(?<title>[^"]+)"')
            if (-not $title.Success -or $body -match '#Amazoncompilation\b') { continue }
            $date = [regex]::Match($body, '>[A-Z][a-z]{2}\s+\d{2},\s+\d{4}</div>')
            [pscustomobject]@{
                SourceType = 'viralhog'
                Id = $id
                Rank = $rank
                Title = [Net.WebUtility]::HtmlDecode($title.Groups['title'].Value).Trim()
                Views = $null
                Published = if ($date.Success) { ($date.Value -replace '^>|</div>$', '') }
                Url = "https://viralhog.com/watch/file/$id"
            }
        }
    }
}

function Test-PublicDouyinVideo([string]$Id) {
    try {
        $result = Invoke-RestMethod -Uri "https://open.douyin.com/api/douyin/v1/video/get_iframe_by_video?video_id=$Id" -TimeoutSec 12
        return (($result.err_no -eq 0) -and
            ($result.data.iframe_code -match "https://open\.douyin\.com/player/video\?vid=$Id(?:&|[""'])"))
    } catch {
        return $false
    }
}

function Test-PublicViralHogVideo($Video) {
    try {
        $node = Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $data = & $node.Source (Join-Path $PSScriptRoot 'Download-VideoBackground.mjs') --url $Video.Url --inspect 2>$null
        if ($LASTEXITCODE -ne 0) { return $false }
        $info = ($data -join "`n") | ConvertFrom-Json
        return ($info.id -eq $Video.Id -and $info.hasVideo -and $info.hasAudio)
    } catch { return $false }
}

function Add-SourceSelection($Candidates, [int]$Limit, $Queued, $Selected) {
    if ($Limit -le 0) { return }
    $added = 0
    foreach ($video in $Candidates) {
        $key = "$($video.SourceType):$($video.Id)"
        if ($Queued.Contains($key)) { continue }
        $playable = if ($video.SourceType -eq 'douyin') { Test-PublicDouyinVideo $video.Id } else { Test-PublicViralHogVideo $video }
        if (-not $playable) { continue }
        [void]$Queued.Add($key)
        $Selected.Add($video)
        $added++
        if ($added -ge $Limit) { break }
    }
}

try {
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw 'Another trending download queue is already running.' }

    $queued = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($key in Get-QueuedVideoKeys) { [void]$queued.Add($key) }
    $selected = [Collections.Generic.List[object]]::new()
    $douyinCount = $Count - $ViralHogCount
    $douyinRanked = @()
    $viralHogRanked = @()
    if ($douyinCount -gt 0) {
        try { $douyinRanked = @(Get-RankedVideos | Sort-Object Rank) } catch { Write-Warning "Douyin ranking failed: $($_.Exception.Message)" }
    }
    if ($ViralHogCount -gt 0) {
        try { $viralHogRanked = @(Get-RankedViralHogVideos) } catch { Write-Warning "ViralHog Trending failed: $($_.Exception.Message)" }
    }
    Add-SourceSelection $douyinRanked $douyinCount $queued $selected
    Add-SourceSelection $viralHogRanked $ViralHogCount $queued $selected
    if ($douyinCount -gt 0 -and $ViralHogCount -gt 0 -and $selected.Count -lt $Count) {
        Write-Warning 'A source could not supply its quota. Filling the remaining slots with the other public ranking.'
        Add-SourceSelection $douyinRanked ($Count - $selected.Count) $queued $selected
        Add-SourceSelection $viralHogRanked ($Count - $selected.Count) $queued $selected
    }
    if ($selected.Count -ne $Count) {
        throw "Only $($selected.Count) new publicly playable video(s) were available. links.txt was not changed."
    }
    if ($ListOnly) {
        $selected.ToArray()
        return
    }

    $latestKeys = @(Get-QueuedVideoKeys)
    if ($selected | Where-Object { "$($_.SourceType):$($_.Id)" -in $latestKeys }) {
        throw 'links.txt changed while collecting the ranking. Run again to select new videos.'
    }
    $prefix = ''
    if (Test-Path -LiteralPath $linksFile -PathType Leaf) {
        $existing = [IO.File]::ReadAllText($linksFile)
        if ($existing.Length -and -not $existing.EndsWith("`n")) { $prefix = [Environment]::NewLine }
    }
    $urlLines = @($selected | ForEach-Object { $_.Url })
    if ($SelectionFile) {
        $selectionPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SelectionFile)
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($selectionPath))
        if (Test-Path -LiteralPath $selectionPath) { throw 'The selection file already exists. Resume that queue before choosing new links.' }
        [IO.File]::WriteAllText($selectionPath, (ConvertTo-Json -InputObject $selected.ToArray() -Depth 5), $utf8)
    }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($linksFile))
    [IO.File]::AppendAllText($linksFile, $prefix + ($urlLines -join [Environment]::NewLine) + [Environment]::NewLine, $utf8)

    Write-Host "Appended $($urlLines.Count) new links to $linksFile"
    foreach ($video in $selected) {
        if ($video.SourceType -eq 'douyin') {
            Write-Host ("Rank {0} | {1:N0} views | {2} | {3}" -f $video.Rank, $video.Views, $video.Url, $video.Title)
        } else {
            Write-Host ("ViralHog Trending #{0} | {1} | {2} | {3}" -f $video.Rank, $video.Published, $video.Url, $video.Title)
        }
    }
    $downloadArgs = @{ Url = $urlLines }
    if ($Destination) { $downloadArgs.Destination = $Destination }
    if ($MdmCli) { $downloadArgs.MdmCli = $MdmCli }
    if ($EdgeProfile) { $downloadArgs.DouyinProfile = $EdgeProfile }
    if ($EdgeDirectCli) { $downloadArgs.EdgeDirectCli = $true } elseif (-not $EdgeProfile) { $downloadArgs.Background = $true }
    & (Join-Path $PSScriptRoot 'Download-MdmFiles.ps1') @downloadArgs
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
} finally {
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
