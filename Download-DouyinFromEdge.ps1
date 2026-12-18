[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri]$Url,

    [Parameter(Mandatory)]
    [string]$Destination,

    [string]$EdgeProfile,

    [uri]$PreviouslyDetectedMp4,

    [string]$DirectMdmCli,

    [switch]$PreferEmbeddedPlayer
)

$ErrorActionPreference = 'Stop'
if ($Url.Scheme -ne 'https' -or $Url.Host -notin @('www.douyin.com', 'douyin.com') -or
    $Url.AbsolutePath -notmatch '^/video/([0-9]+)/?$') {
    throw 'Enter a full HTTPS Douyin video address.'
}
$videoId = [regex]::Match($Url.AbsolutePath, '^/video/([0-9]+)').Groups[1].Value
$clip = "https://www.douyin.com/video/$videoId"
if ($PreviouslyDetectedMp4) {
    if ($PreferEmbeddedPlayer) { throw 'Choose either the embedded player or a previously detected MP4.' }
    if ($PreviouslyDetectedMp4.Scheme -ne 'https' -or $PreviouslyDetectedMp4.UserInfo) {
        throw 'The previously detected MP4 must use an HTTPS address without credentials.'
    }
    $clip = $PreviouslyDetectedMp4.AbsoluteUri
}
if ($EdgeProfile -and $EdgeProfile -notmatch '^(Default|Profile [0-9]+)$') {
    throw 'Use the Edge profile folder name, such as Default or Profile 1.'
}
if ($DirectMdmCli) {
    if ($PreviouslyDetectedMp4 -or -not (Test-Path -LiteralPath $DirectMdmCli -PathType Leaf)) {
        throw 'Direct MDM transfer requires an available MDM CLI and media detected from the open clip.'
    }
    $DirectMdmCli = (Resolve-Path -LiteralPath $DirectMdmCli).Path
}

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
if (-not ('MdmEdgeWindow' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class MdmEdgeWindow {
    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll")]
    private static extern bool ShowWindowAsync(IntPtr window, int command);
    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr window);
    public static bool Activate(int handle) {
        var window = new IntPtr(handle);
        if (IsIconic(window)) ShowWindowAsync(window, 9);
        return SetForegroundWindow(window);
    }
}
'@
}

$root = [System.Windows.Automation.AutomationElement]::RootElement
$descendants = [System.Windows.Automation.TreeScope]::Descendants
$children = [System.Windows.Automation.TreeScope]::Children
$any = [System.Windows.Automation.Condition]::TrueCondition
$buttonCondition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Button
)
$addressCondition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'view_1017'
)
$listCondition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'media-list'
)
$pageTabCondition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'tab-page'
)
$pagePanelCondition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'panel-page'
)
$edgeTabCondition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'view_24'
)

function Wait-MdmValue([scriptblock]$Read, [int]$Seconds, [string]$Failure) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { $value = & $Read } catch [System.Windows.Automation.ElementNotAvailableException] { $value = $null }
        if ($value) { return $value }
        Start-Sleep -Milliseconds 500
    } while ($timer.Elapsed.TotalSeconds -lt $Seconds)
    if ($Failure) { throw $Failure }
}

function Get-AppWindows([string]$ProcessName) {
    $ids = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    if (-not $ids.Count) { return }
    foreach ($window in $root.FindAll($children, $any)) {
        try {
            if ($window.Current.ProcessId -in $ids) { $window }
        } catch [System.Windows.Automation.ElementNotAvailableException] {}
    }
}

function Get-ClipWindow([switch]$Embedded, [int[]]$ExcludeHandles, [int]$WindowHandle) {
    foreach ($window in Get-AppWindows 'msedge') {
        if ($window.Current.Name -match 'InPrivate') { continue }
        $handle = $window.Current.NativeWindowHandle
        if (!$handle -or $handle -in $ExcludeHandles -or ($WindowHandle -and $handle -ne $WindowHandle)) { continue }
        $address = $window.FindFirst($descendants, $addressCondition)
        if (-not $address) { continue }
        $pattern = $null
        if (!$address.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
            continue
        }
        $addressValue = $pattern.Current.Value
        $addressPattern = if ($Embedded) {
            "^(https://)?open\.douyin\.com/player/video\?(?:[^#]*&)?vid=$videoId(&|#|$)"
        } else {
            "^(https://)?(www\.)?douyin\.com/(video/$videoId([/?#]|$)|jingxuan\?[^#]*\bmodal_id=$videoId(&|$))"
        }
        if ($addressValue -match $addressPattern) {
            return $window
        }
    }
}

function Invoke-MdmControl($Element) {
    $pattern = $null
    if ($Element.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
        $pattern.Invoke()
        return
    }
    $Element.SetFocus()
    $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
    if (-not $focused -or -not [System.Windows.Automation.Automation]::Compare($Element, $focused)) {
        throw 'Windows could not focus the requested browser control.'
    }
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
}

function Find-Button($Container, [string]$NamePattern) {
    foreach ($button in $Container.FindAll($descendants, $buttonCondition)) {
        if ($button.Current.IsEnabled -and $button.Current.Name -match $NamePattern) { $button }
    }
}

function Get-MediaRows($Window) {
    $list = $Window.FindFirst($descendants, $listCondition)
    if (-not $list) { return }
    foreach ($row in $list.FindAll($children, $any)) {
        $label = $row.Current.Name
        if ($label -notmatch '^\s*(MP4|M4A|AAC|MP3|OPUS|AUDIO|OGG|WAV|FLAC)' -or
            $label -match 'uuu_265\.mp4') { continue }
        $format = $Matches[1]
        $kind = if ($format -eq 'MP4') { 'video' } else { 'audio' }
        $buttons = @(Find-Button $row '^(Download|ดาวน์โหลด)(\s|$)')
        if ($buttons.Count -ne 1) { continue }
        $cells = $row.FindAll($descendants, $any)
        $mediaAddress = $cells |
            ForEach-Object { $_.Current.HelpText } |
            Where-Object { $_ -match '^https://\S+$' } |
            Select-Object -First 1
        $mediaUri = $null
        if (-not $mediaAddress -or -not [uri]::TryCreate($mediaAddress, [UriKind]::Absolute, [ref]$mediaUri) -or
            $mediaUri.UserInfo) { continue }

        # Edge joins the badge, filename, and metadata without separators.
        $metadata = $label.TrimStart().Substring($format.Length)
        $filename = $cells |
            Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Text -and $_.Current.Name } |
            Select-Object -First 1
        if ($filename) {
            $namePrefix = '^(?:' + [regex]::Escape($filename.Current.Name) + '){1,2}'
            $metadata = $metadata -replace $namePrefix, ''
        }
        $metadata = $metadata -replace '^.*…', ''

        # The extension presents duration for MP4 files attached to a player on the page.
        $seconds = 0
        if ($metadata -match '(?<!\d)(?:(\d+):)?(\d+):(\d{2})(?!\d)') {
            $seconds = 3600 * [int]$Matches[1] + 60 * [int]$Matches[2] + [int]$Matches[3]
        }
        $width = $height = 0
        if ($metadata -match '(\d+)[×x](\d+)') {
            $width = [int]$Matches[1]
            $height = [int]$Matches[2]
        }
        $bytes = 0
        if ($metadata -match '(\d+(?:[.,]\d+)?)\s*(GB|MB|KB|bytes?|กิกะไบต์|เมกะไบต์|กิโลไบต์|ไบต์)\s*(?:Download|ดาวน์โหลด)\s*$') {
            $number = [double]::Parse(($Matches[1] -replace ',', '.'), [Globalization.CultureInfo]::InvariantCulture)
            $unitBytes = switch -Regex ($Matches[2]) {
                'GB|กิกะไบต์' { 1GB }
                'MB|เมกะไบต์' { 1MB }
                'KB|กิโลไบต์' { 1KB }
                default { 1 }
            }
            $bytes = $number * $unitBytes
        }
        [pscustomobject]@{ Uri = $mediaUri; Button = $buttons[0]; Seconds = $seconds; Kind = $kind
            Width = $width; Height = $height; Size = $bytes }
    }
}

function Find-FullMp4($Window, [switch]$AllowSizeFallback) {
    $rows = @(Get-MediaRows $Window | Where-Object Kind -eq 'video')
    $fromPlayer = @($rows | Where-Object Seconds -gt 0 |
        Sort-Object Seconds, @{ Expression = { $_.Width * $_.Height } }, Size -Descending)
    if ($fromPlayer.Count) { return $fromPlayer[0] }
    if ($AllowSizeFallback) {
        $sized = @($rows | Where-Object Size -ge 1MB | Sort-Object Size -Descending)
        if ($sized.Count -eq 1 -and ($rows | Where-Object Size -eq 0 | Measure-Object).Count -eq 0) {
            return $sized[0]
        }
    }
}

function Find-ExtensionButton($Window) {
    @(Find-Button $Window '^(?:(?:Connected to|Update) )?Mister Download Manager(\b|$)') |
        Select-Object -First 1
}

function Show-MdmPageMedia($Window) {
    $tab = $Window.FindFirst($descendants, $pageTabCondition)
    if ($tab -and -not $Window.FindFirst($descendants, $pagePanelCondition)) {
        $selection = $null
        if ($tab.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
            $selection.Select()
        } else {
            Invoke-MdmControl $tab
        }
    }
    if ($tab -or $Window.FindFirst($descendants, $listCondition)) { return $true }
    return $false
}

function Open-MdmPopup($Window) {
    $extension = Find-ExtensionButton $Window
    if (-not $extension) {
        $extensions = @(Find-Button $Window '^(Extensions|ส่วนขยาย)(\s|$)') | Select-Object -First 1
        if (-not $extensions) { throw 'The Extensions toolbar control was not found in Edge.' }
        Invoke-MdmControl $extensions
        $browserPid = $Window.Current.ProcessId
        $extension = Wait-MdmValue {
            foreach ($popup in Get-AppWindows 'msedge') {
                if ($popup.Current.ProcessId -eq $browserPid) {
                    $item = Find-ExtensionButton $popup
                    if ($item) { return $item }
                }
            }
        } 10 'Mister Download Manager was not found in the Extensions menu of this Edge profile.'
    }
    Invoke-MdmControl $extension
}

function Get-MdmItems {
    $list = Join-Path $env:APPDATA 'misterdownloadmanager\downloads.json'
    if (Test-Path -LiteralPath $list -PathType Leaf) {
        try {
            (Get-Content -LiteralPath $list -Raw -Encoding UTF8 | ConvertFrom-Json).items
        } catch [System.Management.Automation.RuntimeException] {}
    }
}

function Get-MdmDialogs {
    foreach ($candidate in Get-AppWindows 'misterdownloadmanager') {
        if ($candidate.Current.Name -match '^(Download File Info|ข้อมูลไฟล์ดาวน์โหลด|Duplicate download link|ลิงก์ดาวน์โหลดซ้ำ)(\s|$)') {
            $candidate
        }
    }
}

function Close-TrackedWindow($Window) {
    $pattern = $null
    if ($Window.TryGetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern, [ref]$pattern)) {
        $pattern.Close()
        return $true
    }
    $buttons = @(Find-Button $Window '^(Close|ปิด)$')
    if ($buttons.Count) {
        Invoke-MdmControl $buttons[-1]
        return $true
    }
    return $false
}

function Close-MdmCompletion([uri]$SelectedUri, [string]$CompletedPath) {
    try {
        $closed = Wait-MdmValue {
            foreach ($dialog in Get-AppWindows 'misterdownloadmanager') {
                if ($dialog.Current.Name -notmatch '^(Download complete|ดาวน์โหลดเสร็จสมบูรณ์)(\s|$)' -or
                    -not (Test-DialogDownload $dialog $SelectedUri $CompletedPath)) { continue }
                if (Close-TrackedWindow $dialog) { return $true }
            }
        } 3 ''
        if ($closed) { Write-Host 'Closed the MDM completion dialog for this file.' }
    } catch {
        Write-Verbose "Could not close the MDM completion dialog: $($_.Exception.Message)"
    }
}

function Test-MdmMediaAddress([uri]$Address, [uri]$SelectedUri) {
    if ($Address -eq $SelectedUri) { return $true }
    if ($Address.GetLeftPart([UriPartial]::Path) -cne $SelectedUri.GetLeftPart([UriPartial]::Path)) {
        return $false
    }
    # The current extension can append its page video ID when handing off to MDM.
    $marker = "__vid=$videoId"
    $actual = $Address.Query.TrimStart('?').Split('&')
    $expected = $SelectedUri.Query.TrimStart('?').Split('&')
    if ($marker -notin $actual -and $marker -notin $expected) { return $false }
    return (($actual.Where({ $_ -cne $marker }) -join '&') -ceq
        ($expected.Where({ $_ -cne $marker }) -join '&'))
}

function Test-DialogDownload($Dialog, [uri]$SelectedUri, [string]$CompletedPath) {
    if ($Dialog.Current.Name -match '^(Duplicate download link|ลิงก์ดาวน์โหลดซ้ำ)') { return $true }
    $resourceMatches = $false
    $filenameMatches = $false
    $expectedName = if ($CompletedPath) { [IO.Path]::GetFileName($CompletedPath) }
    foreach ($field in $Dialog.FindAll($descendants, $any)) {
        $values = @($field.Current.Name)
        $pattern = $null
        if ($field.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
            $values += $pattern.Current.Value
        }
        if ($field.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$pattern)) {
            $values += $pattern.DocumentRange.GetText(-1)
        }
        foreach ($value in $values) {
            $value = ([string]$value).Trim()
            if ($value -notmatch '^https://') {
                if ($expectedName -and $value -match '[\\/]' -and
                    ($value -split '[/\\]')[-1] -ieq $expectedName) { $filenameMatches = $true }
                continue
            }
            $address = $null
            if ([uri]::TryCreate($value, [UriKind]::Absolute, [ref]$address)) {
                if (Test-MdmMediaAddress $address $SelectedUri) { return $true }
                if ($expectedName -and $SelectedUri.AbsolutePath.Length -gt 30 -and
                    $address.Authority -eq $SelectedUri.Authority -and
                    $address.AbsolutePath -ceq $SelectedUri.AbsolutePath) { $resourceMatches = $true }
            }
        }
    }
    return ($resourceMatches -and $filenameMatches)
}

function Get-NumberedDuplicateChoice($Dialog) {
    $radio = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::RadioButton
    )
    foreach ($choice in $Dialog.FindAll($descendants, $radio)) {
        if ($choice.Current.Name -match '^(Add the duplicate with a numbered file name|เพิ่มรายการที่ซ้ำกันด้วยชื่อไฟล์ที่มีหมายเลข)$') {
            return $choice
        }
    }
}

function Set-MdmSavePath($Dialog, [string]$SavePath) {
    $inputs = @($Dialog.FindAll($descendants, $any) | Where-Object {
        $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::Edit -and
        $_.Current.Name -match '^(Save As|บันทึกเป็น)\s*:?$'
    })
    $pattern = $null
    if ($inputs.Count -ne 1 -or
        -not $inputs[0].TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern) -or
        $pattern.Current.IsReadOnly) {
        throw 'The Save As field in the MDM download dialog could not be edited.'
    }
    if ($pattern.Current.Value -ne $SavePath) {
        $pattern.SetValue($SavePath)
        [void](Wait-MdmValue { $pattern.Current.Value -eq $SavePath } 3 'MDM did not accept the project path in Save As.')
    }
    foreach ($box in $Dialog.FindAll($descendants, $any)) {
        if ($box.Current.Name -notmatch '^(Remember this path|จดจำเส้นทางนี้สำหรับหมวดหมู่)') { continue }
        $toggle = $null
        if ($box.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$toggle) -and
            $toggle.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
            $toggle.Toggle()
        }
    }
}

function Confirm-MdmDialog($Dialog, [string]$SavePath) {
    $duplicate = $Dialog.Current.Name -match '^(Duplicate download link|ลิงก์ดาวน์โหลดซ้ำ)'
    if ($duplicate) {
        $choice = Get-NumberedDuplicateChoice $Dialog
        if (-not $choice) { throw 'MDM asked about a duplicate but the numbered-copy option was not found.' }
        $selection = $null
        if ($choice.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
            if (-not $selection.Current.IsSelected) { $selection.Select() }
        } else {
            Invoke-MdmControl $choice
        }
        $buttons = @(Find-Button $Dialog '^(OK|ตกลง)$')
    } else {
        $buttons = @(Find-Button $Dialog '^(Start Download|เริ่มการดาวน์โหลด|เริ่มดาวน์โหลด)$')
    }
    if ($buttons.Count -eq 1) {
        if (-not $duplicate -and $SavePath) { Set-MdmSavePath $Dialog $SavePath }
        Invoke-MdmControl $buttons[0]
        return $true
    }
    return $false
}

function Read-Media([string]$Source, [switch]$Remote) {
    $networkArgs = @()
    if ($Remote) { $networkArgs = @('-rw_timeout', '7000000', '-referer', $pageReferer) }
    $raw = & $ffprobe.Source -v quiet @networkArgs -show_entries 'format=duration:stream=codec_type,codec_name' -of json $Source
    if ($LASTEXITCODE -ne 0 -or -not $raw) { return }
    try { $info = ($raw -join "`n") | ConvertFrom-Json } catch { return }
    [double]$duration = 0
    [void][double]::TryParse($info.format.duration, [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture, [ref]$duration)
    [pscustomobject]@{
        Duration = $duration
        Video = $info.streams | Where-Object codec_type -eq 'video' | Select-Object -First 1
        Audio = $info.streams | Where-Object codec_type -eq 'audio' | Select-Object -First 1
    }
}

function Join-DouyinTracks([string]$VideoPath, [string]$AudioPath, [string]$OutputPath) {
    $ffmpeg = Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $ffmpeg) { throw 'ffmpeg is required to combine the separate video and audio tracks.' }
    $videoInfo = Read-Media $VideoPath
    $audioInfo = Read-Media $AudioPath
    if (-not $videoInfo.Video -or -not $audioInfo.Audio -or $audioInfo.Video -or
        $videoInfo.Duration -le 0 -or $audioInfo.Duration -le 0 -or
        [math]::Abs($audioInfo.Duration - $videoInfo.Duration) -gt 2) {
        throw 'The downloaded audio did not match the selected video.'
    }
    $audioCodec = if ($audioInfo.Audio.codec_name -eq 'aac') { 'copy' } else { 'aac' }
    & $ffmpeg.Source -v error -nostdin -n -i $VideoPath -i $AudioPath -map '0:v:0' -map '1:a:0' -c:v copy -c:a $audioCodec -movflags '+faststart' $OutputPath
    if ($LASTEXITCODE -ne 0) { throw 'FFmpeg could not combine the source tracks.' }
}

function Save-MdmDirectMedia([uri]$Media, [string]$SavePath, [string]$Label) {
    if ($Media.Scheme -ne 'https' -or $Media.UserInfo) {
        throw 'The selected source must be HTTPS and contain no credentials.'
    }
    Write-Host "Downloading the verified $Label track with MDM CLI."
    $lines = & $DirectMdmCli get --direct --json -o $SavePath -H "Referer: $pageReferer" $Media.AbsoluteUri 2>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $SavePath -PathType Leaf)) {
        $reason = $lines | Select-Object -Last 1
        $safeReason = ([string]$reason) -replace 'https?://[^\s"<>]+', '[URL]'
        throw "MDM CLI could not complete the $Label download (exit $exitCode). $safeReason"
    }
    Get-Item -LiteralPath $SavePath
}

function Select-EdgeMedia($Window, $Primary) {
    $rows = @(Get-MediaRows $Window)
    $audio = @()
    $primaryDuration = $Primary.Seconds
    $ordered = @($Primary) + @($rows | Where-Object {$_.Uri -ne $Primary.Uri})
    foreach ($item in $ordered) {
        if ($item.Kind -eq 'video' -and $item.Seconds -gt 0 -and $primaryDuration -gt 0 -and
            [math]::Abs($item.Seconds - $primaryDuration) -gt 2) { continue }
        $media = Read-Media $item.Uri.AbsoluteUri -Remote
        if ($item.Uri -eq $Primary.Uri -and (-not $media -or -not $media.Video -or $media.Duration -le 0)) {
            # The extension can show an audio-only MP4 under the video badge.
            # Use the embedded player if the selected primary item has no verified picture.
            return
        }
        if (-not $media -or $media.Duration -le 0) { continue }
        if ($item.Uri -eq $Primary.Uri) { $primaryDuration = $media.Duration }
        if ($media.Video -and $media.Audio -and $primaryDuration -gt 0 -and
            [math]::Abs($media.Duration - $primaryDuration) -le 2) {
            return [pscustomobject]@{ Video = $item; Audio = $null; Expected = $primaryDuration; HasAudio = $true }
        }
        if (-not $media.Video -and $media.Audio) {
            $audio += [pscustomobject]@{ Row = $item; Duration = $media.Duration }
        }
    }
    $matchedAudio = @($audio | Where-Object {
        $primaryDuration -gt 0 -and [math]::Abs($_.Duration - $primaryDuration) -le 2
    })
    $audioRow = if ($matchedAudio.Count -eq 1) { $matchedAudio[0].Row }
    [pscustomobject]@{ Video = $Primary; Audio = $audioRow; Expected = $primaryDuration; HasAudio = [bool]$audioRow }
}

function Wait-MdmDownload([uri]$Uri, $PreviousIds, [string]$Label, [string]$SavePath, [scriptblock]$OnAccepted) {
    $monitor = @{ Status = ''; Handled = @{}; Accepted = $false }
    Wait-MdmValue {
        foreach ($dialog in Get-MdmDialogs) {
            $key = "$($dialog.Current.NativeWindowHandle):$($dialog.Current.Name)"
            if (!$monitor.Handled.ContainsKey($key) -and (Test-DialogDownload $dialog $Uri) -and
                (Confirm-MdmDialog $dialog $SavePath)) {
                $monitor.Handled[$key] = $true
                Write-Host "Confirmed the MDM $Label download."
            }
        }
        $job = Get-MdmItems | Where-Object {
            $_.id -notin $PreviousIds -and $_.url -and (Test-MdmMediaAddress ([uri]$_.url) $Uri)
        } | Select-Object -First 1
        if (-not $job) { return }
        if ($job.status -ne $monitor.Status) {
            $monitor.Status = $job.status
            Write-Host "MDM status ($Label): $($job.status)"
        }
        if ($job.status -match 'Error|Failed|Cancelled') { throw "MDM stopped the $Label download: $($job.status)." }
        if ($OnAccepted -and -not $monitor.Accepted) {
            $monitor.Accepted = $true
            & $OnAccepted
        }
        if ($job.status -eq 'Complete') {
            $file = Get-Item -LiteralPath $job.dest -ErrorAction SilentlyContinue
            if ($file -and -not $file.PSIsContainer -and $file.Length -gt 0 -and
                (!$job.size -or $file.Length -eq $job.size)) {
                Close-MdmCompletion $Uri $file.FullName
                if ($SavePath -and $file.FullName -ne $SavePath) {
                    $staged = "$SavePath.$([guid]::NewGuid().ToString('N')).partial"
                    try {
                        [IO.File]::Copy($file.FullName, $staged)
                        [IO.File]::Move($staged, $SavePath)
                    } finally {
                        if ([IO.File]::Exists($staged)) { [IO.File]::Delete($staged) }
                    }
                    Write-Host "Copied the completed MDM $Label download to the project."
                    return Get-Item -LiteralPath $SavePath
                }
                return $file
            }
        }
    } 240 "Timed out waiting for the selected $Label to finish in MDM."
}

function Receive-EdgeAudio($Window, $AudioRow, [string]$SavePath, [switch]$Embedded, [scriptblock]$OnAccepted) {
    $confirmed = Get-ClipWindow -Embedded:$Embedded
    if (-not $confirmed -or $confirmed.Current.NativeWindowHandle -ne $Window.Current.NativeWindowHandle) {
        throw 'The active Edge tab changed before the source audio could be sent.'
    }
    [void][MdmEdgeWindow]::Activate($Window.Current.NativeWindowHandle)
    if (-not (Show-MdmPageMedia $Window)) { Open-MdmPopup $Window }
    $current = Wait-MdmValue {
        [void](Show-MdmPageMedia $Window)
        Get-MediaRows $Window | Where-Object Uri -eq $AudioRow.Uri | Select-Object -First 1
    } 12 'Edge stopped listing the matching source audio track.'
    $oldIds = @(Get-MdmItems | Select-Object -ExpandProperty id)
    Invoke-MdmControl $current.Button
    Write-Host 'Sent the matching source audio to Mister Download Manager.'
    Wait-MdmDownload $AudioRow.Uri $oldIds 'audio' $SavePath $OnAccepted
}

function Open-EdgeUrl([string]$Address, [switch]$SeparateWindow) {
    $edgePaths = @(${env:ProgramFiles(x86)}, $env:ProgramFiles, $env:LOCALAPPDATA) |
        Where-Object { $_ } | ForEach-Object { Join-Path $_ 'Microsoft\Edge\Application\msedge.exe' }
    $edge = $edgePaths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $edge) { throw 'Microsoft Edge is not installed.' }
    $launchArgs = @()
    if ($EdgeProfile) { $launchArgs += '--profile-directory="' + $EdgeProfile + '"' }
    if ($SeparateWindow) { $launchArgs += '--new-window' }
    $launchArgs += $Address
    Start-Process -FilePath $edge -ArgumentList $launchArgs -WindowStyle Normal
}

function Open-ScriptEdgePlayer([string]$Address, [switch]$Embedded) {
    $existingHandles = @(Get-AppWindows 'msedge' | ForEach-Object { $_.Current.NativeWindowHandle })
    Open-EdgeUrl $Address -SeparateWindow
    $player = Wait-MdmValue { Get-ClipWindow -Embedded:$Embedded -ExcludeHandles $existingHandles } 35 'The requested video did not open in a separate Edge window.'
    $ownedEdgeWindows.Add(@{ Handle = $player.Current.NativeWindowHandle; Embedded = [bool]$Embedded })
    return $player
}

function Close-ScriptEdgePlayers {
    foreach ($entry in $ownedEdgeWindows) {
        try {
            $player = Get-ClipWindow -Embedded:$entry.Embedded -WindowHandle $entry.Handle
            if (-not $player) { continue }
            $tabs = @($player.FindAll($descendants, $edgeTabCondition) |
                Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::TabItem })
            if ($tabs.Count -eq 1 -and (Close-TrackedWindow $player)) {
                Write-Host 'Closed the Edge window opened by this download.'
            }
        } catch {
            Write-Verbose "Could not close the Edge window for this download: $($_.Exception.Message)"
        }
    }
}

function Complete-EdgeHandoff([int]$ActiveHandle, [switch]$Embedded) {
    if ($ActiveHandle -and $ActiveHandle -notin @($ownedEdgeWindows | ForEach-Object { $_.Handle })) {
        try {
            $player = Get-ClipWindow -Embedded:$Embedded -WindowHandle $ActiveHandle
            if ($player -and $player.FindFirst($descendants, $listCondition)) {
                $extension = Find-ExtensionButton $player
                if ($extension) { Invoke-MdmControl $extension }
            }
        } catch {
            Write-Verbose "Could not dismiss the Edge extension popup: $($_.Exception.Message)"
        }
    }
    Close-ScriptEdgePlayers
}

function Get-PrimaryEdgeMp4($Window, [switch]$Embedded) {
    [void][MdmEdgeWindow]::Activate($Window.Current.NativeWindowHandle)
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        $active = Get-ClipWindow -Embedded:$Embedded
        if (-not $active -or $active.Current.NativeWindowHandle -ne $Window.Current.NativeWindowHandle) { return }
        if (-not (Show-MdmPageMedia $Window)) {
            $play = @(Find-Button $Window '^(Play|播放|เริ่มเล่น)( video)?$' | Where-Object { -not $_.Current.IsOffscreen })
            if ($play.Count -eq 1) { Invoke-MdmControl $play[0] }
            Open-MdmPopup $Window
        }
        if ($attempt -eq 0) { Write-Host 'Opened the MDM extension. Waiting for the full MP4.' }
        $selected = Wait-MdmValue {
            [void](Show-MdmPageMedia $Window)
            Find-FullMp4 $Window
        } 6 ''
        if ($selected) { return $selected }
        if ($attempt -lt 3) {
            $extension = @(Find-ExtensionButton $Window) | Where-Object { $_.Current.AutomationId -eq 'view_1013' }
            if ($extension -and (Show-MdmPageMedia $Window)) { Invoke-MdmControl $extension }
            Start-Sleep -Seconds 2
        }
    }
    Find-FullMp4 $Window -AllowSizeFallback
}

function Get-DouyinEmbeddedPlayer {
    try {
        $result = Invoke-RestMethod -Uri "https://open.douyin.com/api/douyin/v1/video/get_iframe_by_video?video_id=$videoId" -TimeoutSec 12
    } catch { return }
    if ($result.err_no -ne 0 -or $result.data.iframe_code -notmatch "https://open\.douyin\.com/player/video\?vid=$videoId(?:&|[""'])") {
        return
    }
    "https://open.douyin.com/player/video?vid=$videoId&autoplay=1"
}

$ffprobe = Get-Command ffprobe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $ffprobe) { throw 'ffprobe is required to identify video and audio tracks.' }
$folderPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
[void][IO.Directory]::CreateDirectory($folderPath)
for ($suffix = 1; ; $suffix++) {
    $name = if ($suffix -eq 1) { "douyin-$videoId.mp4" } else { "douyin-$videoId ($suffix).mp4" }
    $saved = Join-Path $folderPath $name
    if (-not (Test-Path -LiteralPath $saved)) { break }
}
$trackPrefix = Join-Path $folderPath ('.douyin-' + [guid]::NewGuid().ToString('N'))
$pageReferer = $clip
$knownIds = @(Get-MdmItems | Select-Object -ExpandProperty id)
$selectedUri = $PreviouslyDetectedMp4
$expectedSeconds = 0
$audioRow = $null
$usingEmbed = $false
$activeHandle = 0
$ownedEdgeWindows = [Collections.Generic.List[hashtable]]::new()
if (-not $DirectMdmCli -and @(Get-MdmDialogs).Count) {
    throw 'MDM already has a download confirmation open. Finish or cancel that dialog before starting another.'
}
$window = if ($PreferEmbeddedPlayer) {
    $embed = Get-DouyinEmbeddedPlayer
    if (-not $embed) { throw 'The official Douyin player is not available for this clip.' }
    $usingEmbed = $true
    $pageReferer = $embed
    Write-Host 'Opening the official Douyin player for this clip.'
    $embeddedWindow = Get-ClipWindow -Embedded
    if ($embeddedWindow) { $embeddedWindow } else { Open-ScriptEdgePlayer $embed -Embedded }
} elseif (-not $PreviouslyDetectedMp4) { Get-ClipWindow }
if (-not $window) {
    if ($PreviouslyDetectedMp4) {
        Write-Host 'Opening the previously detected MP4 in a new tab in the regular Edge profile.'
        Open-EdgeUrl $clip
    } else {
        Write-Host 'Opening the requested clip in a separate window in the regular Edge profile.'
        $window = Open-ScriptEdgePlayer $clip
    }
} elseif (-not $usingEmbed) {
    Write-Host 'Using the currently open Douyin tab in the regular Edge profile.'
}
if (-not $PreviouslyDetectedMp4) {
    $primary = Get-PrimaryEdgeMp4 $window -Embedded:$usingEmbed
    $plan = if ($primary) { Select-EdgeMedia $window $primary }
    if (-not $plan.HasAudio -and -not $usingEmbed) {
        $embed = Get-DouyinEmbeddedPlayer
        if ($embed) {
            Write-Host 'The regular clip page did not expose a verified audio track. Opening the official Douyin player for this clip.'
            $window = Get-ClipWindow -Embedded
            if (-not $window) {
                $window = Open-ScriptEdgePlayer $embed -Embedded
            }
            $usingEmbed = $true
            $pageReferer = $embed
            $primary = Get-PrimaryEdgeMp4 $window -Embedded
            $plan = if ($primary) { Select-EdgeMedia $window $primary }
        }
    }
    if (-not $plan) { throw 'The extension did not identify a full MP4 for the requested video.' }
    $selected = $plan.Video
    $audioRow = $plan.Audio
    $selectedUri = $selected.Uri
    $expectedSeconds = $plan.Expected
    $details = @(
        if ($selected.Seconds) { "$($selected.Seconds) seconds" }
        if ($selected.Width -and $selected.Height) { "$($selected.Width)x$($selected.Height)" }
        if ($selected.Size) { "{0:N1} MiB reported by the extension" -f ($selected.Size / 1MB) }
    )
    Write-Host "Selected MP4 from the Douyin tab ($($details -join ', '))."
    $confirmedWindow = Get-ClipWindow -Embedded:$usingEmbed
    if (-not $confirmedWindow -or $confirmedWindow.Current.NativeWindowHandle -ne $window.Current.NativeWindowHandle) {
        throw 'The active Edge tab changed before the MP4 could be sent.'
    }
    $activeHandle = $window.Current.NativeWindowHandle
    if ($DirectMdmCli) {
        if (-not $plan.HasAudio) { throw 'Edge did not expose verified audio for this video.' }
    } else {
        Invoke-MdmControl $selected.Button
        Write-Host 'Sent the selected MP4 to Mister Download Manager.'
    }
}
$closeBrowser = { Complete-EdgeHandoff $activeHandle -Embedded:$usingEmbed }
$onVideoAccepted = if (-not $audioRow) { $closeBrowser }
$videoSavePath = if ($audioRow) { "$trackPrefix.video.mp4" } else { $saved }
$downloadFile = if ($DirectMdmCli) {
    if ($onVideoAccepted) { & $onVideoAccepted }
    Save-MdmDirectMedia $selectedUri "$trackPrefix.video.mp4" 'video'
} else {
    Wait-MdmDownload $selectedUri $knownIds 'video' $videoSavePath $onVideoAccepted
}
$videoInfo = Read-Media $downloadFile.FullName
if (-not $videoInfo -or -not $videoInfo.Video) {
    throw 'The completed download could not be verified as a video.'
}
if ($expectedSeconds -and [math]::Abs($videoInfo.Duration - $expectedSeconds) -gt 2) {
    throw 'The completed file duration is different from the selected video duration.'
}

if (-not $videoInfo.Audio -and -not $audioRow) {
    throw 'The MP4 contains video only and Edge did not list a matching original audio track.'
}
$stagedMp4 = $null
try {
    $outputFile = $downloadFile.FullName
    if (-not $videoInfo.Audio) {
        $audioFile = if ($DirectMdmCli) {
            & $closeBrowser
            Save-MdmDirectMedia $audioRow.Uri "$trackPrefix.audio.m4a" 'audio'
        } else {
            Receive-EdgeAudio $window $audioRow -SavePath "$trackPrefix.audio.m4a" -Embedded:$usingEmbed -OnAccepted $closeBrowser
        }
        $stagedMp4 = "$trackPrefix.merged.mp4"
        Join-DouyinTracks $downloadFile.FullName $audioFile.FullName $stagedMp4
        $outputFile = $stagedMp4
        Write-Host 'Combined the original video and audio tracks.'
    } else {
        if ($audioRow) { & $closeBrowser }
        Write-Host 'The downloaded MP4 already contains audio.'
    }
    $outputInfo = Read-Media $outputFile
    if (-not $outputInfo -or -not $outputInfo.Video -or -not $outputInfo.Audio -or
        [math]::Abs($outputInfo.Duration - $videoInfo.Duration) -gt 2) {
        throw 'The final MP4 did not validate with both picture and audio.'
    }
    if ($outputFile -ne $saved) {
        [IO.File]::Move($outputFile, $saved)
    }
    if ($stagedMp4) {
        foreach ($track in @($downloadFile.FullName, $audioFile.FullName)) {
            if ($track -in @("$trackPrefix.video.mp4", "$trackPrefix.audio.m4a") -and
                (Test-Path -LiteralPath $track -PathType Leaf)) {
                Remove-Item -LiteralPath $track
            }
        }
    }
    $savedFile = Get-Item -LiteralPath $saved
    Write-Host "Saved: $saved ($($savedFile.Length) bytes)"
} finally {
    if ($stagedMp4 -and (Test-Path -LiteralPath $stagedMp4)) {
        Remove-Item -LiteralPath $stagedMp4
    }
}
