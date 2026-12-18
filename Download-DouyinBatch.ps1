[CmdletBinding(DefaultParameterSetName = 'ByUrl')]
param(
    [Parameter(Mandatory, ParameterSetName = 'ByUrl')]
    [string[]]$Url,

    [Parameter(Mandatory, ParameterSetName = 'ByList')]
    [string]$UrlList,

    [string]$Destination = (Join-Path $PSScriptRoot 'downloads'),

    [string]$EdgeProfile,

    [string]$MdmCli
)

$ErrorActionPreference = 'Stop'
if ($PSCmdlet.ParameterSetName -eq 'ByList') {
    $Url = @(Get-Content -LiteralPath $UrlList | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -and -not $_.StartsWith('#') })
}
if (-not $Url.Count) { throw 'No Douyin links were supplied.' }

$arguments = @{ Url = $Url; Destination = $Destination }
if ($MdmCli) { $arguments.MdmCli = $MdmCli }
if ($EdgeProfile) { $arguments.DouyinProfile = $EdgeProfile } else { $arguments.Background = $true }
& (Join-Path $PSScriptRoot 'Download-MdmFiles.ps1') @arguments
if ($LASTEXITCODE) { exit $LASTEXITCODE }
