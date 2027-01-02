param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('install', 'uninstall', 'status')]
    [string]$Action,

    [Parameter(Mandatory = $true)]
    [string]$GameDir,

    [string]$PayloadDir = '',

    [string]$BackupDir = '',

    [switch]$Voice,

    [scriptblock]$OnProgress = $null
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:SentryDllName = 'libsentry.windows.release.x86_64.dll'
$script:SentryOrigName = 'libsentry_orig.dll'
$script:OverrideName = 'override.cfg'
$script:AutoloadKey = 'NeoLocRu'
$script:AutoloadVal = '"*res://neoru_loc/ru_patch.gd"'
$script:LoaderMarkerBytes = [System.Text.Encoding]::ASCII.GetBytes('[neoru_loader]')
$script:StateFileName = 'defilade_loader_state.json'
$script:Version = '1.5.5'
$script:ExpectedWinmmSha = 'f203f67e278f091e96b4a0771351e55b8c1e135ca07ada07b13c87c346665bc3'
$script:ExpectedWinmmJsonSha = '2d85b4d89205c362a520f74ef7f959fc968225be5c10bddacc7a64e9dce9fdf1'
$script:ExpectedSentryLoaderSha = 'caf5d2313f3223b369ae8715423fe5a64ac5651fad6fa0eabbcd985073108c41'
$hashes = @{
    'winmm.dll' = $script:ExpectedWinmmSha
    'winmm.json' = $script:ExpectedWinmmJsonSha
}

if ([string]::IsNullOrWhiteSpace($PayloadDir)) {
    $PayloadDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if ([string]::IsNullOrWhiteSpace($BackupDir)) {
    $BackupDir = Join-Path $GameDir 'ru_backup_orig'
}

function Get-Sha256Hex {
    param([byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
        return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Clear-FileReadOnly {
    param([string]$Path)
    if ([System.IO.File]::Exists($Path)) {
        try {
            $attr = [System.IO.File]::GetAttributes($Path)
            if (($attr -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                [System.IO.File]::SetAttributes($Path, ($attr -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
            }
        } catch { }
    }
}

function Test-IsReparsePoint {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not [System.IO.Directory]::Exists($Path) -and -not [System.IO.File]::Exists($Path)) {
        try {
            $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
            if ($null -eq $item) { return $false }
            $lt = $item.PSObject.Properties['LinkType']
            return ($null -ne $lt -and -not [string]::IsNullOrWhiteSpace([string]$lt.Value))
        } catch {
            return $true
        }
    }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $lt = $item.PSObject.Properties['LinkType']
        return ($null -ne $lt -and -not [string]::IsNullOrWhiteSpace([string]$lt.Value))
    } catch {
        return $true
    }
}

function Assert-PathsNotReparse {
    param(
        [string[]]$FilePaths,
        [string[]]$DirPaths
    )
    foreach ($fp in @($FilePaths)) {
        if ([string]::IsNullOrWhiteSpace($fp)) { continue }
        if ([System.IO.Directory]::Exists($fp) -or (Test-IsReparsePoint -Path $fp)) {
            throw "Небезопасный путь: $fp"
        }
    }
    foreach ($dp in @($DirPaths)) {
        if ([string]::IsNullOrWhiteSpace($dp)) { continue }
        if ([System.IO.File]::Exists($dp) -or (Test-IsReparsePoint -Path $dp)) {
            throw "Небезопасный каталог: $dp"
        }
    }
}

function Test-DirHasEntries {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not [System.IO.Directory]::Exists($Path)) { return $false }
    try {
        return ([System.IO.Directory]::GetFileSystemEntries($Path).Length -gt 0)
    } catch {
        return $false
    }
}

function Remove-StaleBridgeDirs {
    param([string[]]$Paths)
    $accepted = @(Get-AllowedDefiladeSeBridgeTargets)
    $ownedFiles = @('mod.json', 'se_bridge.gd')
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($dirPath in $Paths) {
        if ([string]::IsNullOrWhiteSpace($dirPath)) { continue }
        $normDir = [System.IO.Path]::GetFullPath($dirPath).TrimEnd('\', '/')
        if (-not $seen.Add($normDir)) { continue }
        if (-not [System.IO.Directory]::Exists($normDir)) { continue }
        if ($normDir -notin $accepted -or (Test-IsReparsePoint -Path $normDir) -or (Test-IsReparsePoint -Path (Split-Path -Parent $normDir))) { continue }
        foreach ($fname in $ownedFiles) {
            $fpath = Join-Path $normDir $fname
            if ([System.IO.File]::Exists($fpath) -and -not (Test-IsReparsePoint -Path $fpath)) {
                $src = Join-Path (Join-Path $PayloadDir 'loader/defilade_se_bridge') $fname
                $rawMod = if ($fname -eq 'mod.json') { ([IO.File]::ReadAllText($fpath)).Trim() } else { '' }
                $legacy = $fname -eq 'mod.json' -and ($rawMod -ceq '{"id":"neoru_loc_bridge"}' -or $rawMod -ceq '{"id":"neoru_ru_bridge"}')
                if (-not $legacy -and (-not [IO.File]::Exists($src) -or ((Get-FileHash -LiteralPath $fpath).Hash -ne (Get-FileHash -LiteralPath $src).Hash))) { continue }
                Clear-FileReadOnly -Path $fpath
                [System.IO.File]::Delete($fpath)
            }
        }
        try {
            if ([System.IO.Directory]::GetFileSystemEntries($normDir).Length -eq 0) {
                [System.IO.Directory]::Delete($normDir, $false)
            }
        } catch { }
    }
}

function Write-BytesAtomic {
    param([string]$TargetPath, [byte[]]$Bytes)
    $parent = Split-Path -Parent $TargetPath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not [System.IO.Directory]::Exists($parent)) {
        [void][System.IO.Directory]::CreateDirectory($parent)
    }
    $tmp = $TargetPath + '.neoru_tmp_' + ([Guid]::NewGuid().ToString('N').Substring(0, 8))
    [System.IO.File]::WriteAllBytes($tmp, $Bytes)
    try {
        if ([System.IO.File]::Exists($TargetPath)) {
            Clear-FileReadOnly -Path $TargetPath
            [System.IO.File]::Delete($TargetPath)
        }
        [System.IO.File]::Move($tmp, $TargetPath)
    } finally {
        if ([System.IO.File]::Exists($tmp)) {
            try {
                Clear-FileReadOnly -Path $tmp
                [System.IO.File]::Delete($tmp)
            } catch { }
        }
    }
}

function Write-Utf8NoBomAtomic {
    param([string]$TargetPath, [string]$Text)
    Write-BytesAtomic -TargetPath $TargetPath -Bytes ($script:Utf8NoBom.GetBytes($Text))
}

function Test-BytesContains {
    param([byte[]]$Haystack, [byte[]]$Needle)
    if ($null -eq $Haystack -or $null -eq $Needle) { return $false }
    if ($Needle.Length -eq 0 -or $Haystack.Length -lt $Needle.Length) { return $false }
    $limit = $Haystack.Length - $Needle.Length
    for ($i = 0; $i -le $limit; $i++) {
        $matched = $true
        for ($j = 0; $j -lt $Needle.Length; $j++) {
            if ($Haystack[$i + $j] -ne $Needle[$j]) {
                $matched = $false
                break
            }
        }
        if ($matched) { return $true }
    }
    return $false
}

function Test-IsNeoruLoaderDll {
    param([string]$DllPath)
    if (-not [System.IO.File]::Exists($DllPath)) { return $false }
    $bytes = [System.IO.File]::ReadAllBytes($DllPath)
    return (Test-BytesContains -Haystack $bytes -Needle $script:LoaderMarkerBytes)
}

function Test-IsThirdPartyLoaderDll {
    param([string]$DllPath)
    if (-not [System.IO.File]::Exists($DllPath)) { return $false }
    $bytes = [System.IO.File]::ReadAllBytes($DllPath)
    if (Test-BytesContains -Haystack $bytes -Needle $script:LoaderMarkerBytes) { return $false }
    $ascii = [System.Text.Encoding]::ASCII.GetString($bytes)
    foreach ($sig in @('DefiladeSE', 'defilade_se', 'libsentry_orig')) {
        if ($ascii.IndexOf($sig, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return $true
        }
    }
    return $false
}

function Read-StateJson {
    param([string]$Path)
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ($raw.Length -gt 0 -and [int]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1) }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Get-StateProp {
    param([object]$Obj, [string]$Name, [object]$Default = $null)
    if ($null -eq $Obj) { return $Default }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $Default }
    return $prop.Value
}

function Read-SiblingModState {
    param([string]$GameDir)
    $siblingDir = Join-Path $GameDir 'mod_backup_orig'
    $siblingStatePath = Join-Path $siblingDir 'defilade_mod_loader_state.json'
    if ((Test-IsReparsePoint -Path $siblingDir) -or (Test-IsReparsePoint -Path $siblingStatePath)) {
        return $null
    }
    if (-not [System.IO.File]::Exists($siblingStatePath)) {
        return $null
    }
    return (Read-StateJson -Path $siblingStatePath)
}

function Test-SiblingUsesGodotProxy {
    param([string]$GameDir)
    $siblingState = Read-SiblingModState -GameDir $GameDir
    if ($null -eq $siblingState) {
        return $false
    }
    return ([string](Get-StateProp -Obj $siblingState -Name 'mode' -Default '') -eq 'godot_proxy')
}

function Test-SiblingUsesLegacySentry {
    param([string]$GameDir)
    $siblingState = Read-SiblingModState -GameDir $GameDir
    if ($null -eq $siblingState) {
        return $false
    }
    $siblingMode = [string](Get-StateProp -Obj $siblingState -Name 'mode' -Default '')
    $usedSeBridge = [bool](Get-StateProp -Obj $siblingState -Name 'used_se_bridge' -Default $false)
    if ($siblingMode -eq 'godot_proxy' -or $siblingMode -eq 'defilade_se_bridge' -or $usedSeBridge) {
        return $false
    }
    return $true
}

function Test-OverrideHasNonModAutoloads {
    param([string]$Path)
    if (-not [System.IO.File]::Exists($Path)) { return $false }
    $inAutoload = $false
    foreach ($line in (Read-OverrideLines -Path $Path)) {
        $trim = $line.Trim()
        if ($trim.StartsWith('[') -and $trim.EndsWith(']')) {
            $inAutoload = ($trim -eq '[autoload]')
            continue
        }
        if (-not $inAutoload -or [string]::IsNullOrWhiteSpace($trim) -or $trim.StartsWith(';') -or $trim.StartsWith('#')) {
            continue
        }
        if ($trim -match '^(NeoModPult|NeoMod)\s*=') {
            continue
        }
        return $true
    }
    return $false
}

function Test-ShouldKeepSharedProxy {
    param(
        [string]$GameDir,
        [string]$OverridePath,
        [bool]$HasRemainingAutoloads
    )
    if (Test-SiblingUsesGodotProxy -GameDir $GameDir) {
        return $true
    }
    if (-not $HasRemainingAutoloads) {
        return $false
    }
    if (Test-SiblingUsesLegacySentry -GameDir $GameDir) {
        return (Test-OverrideHasNonModAutoloads -Path $OverridePath)
    }
    return $true
}

function Read-OverrideLines {
    param([string]$Path)
    if (-not [System.IO.File]::Exists($Path)) { return @() }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ($raw.Length -gt 0 -and [int]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1) }
    $norm = $raw.Replace("`r`n", "`n").Replace("`r", "`n")
    return $norm.Split("`n")
}

function Merge-OverrideCfg {
    param([string]$Path)
    $lines = Read-OverrideLines -Path $Path
    $out = New-Object System.Collections.Generic.List[string]
    $inAutoload = $false
    $sawAutoload = $false
    $wroteKey = $false
    $targetLine = "$($script:AutoloadKey)=$($script:AutoloadVal)"

    foreach ($line in $lines) {
        $trim = $line.Trim()
        if ($trim.StartsWith('[') -and $trim.EndsWith(']')) {
            if ($inAutoload -and -not $wroteKey) {
                $out.Add($targetLine)
                $wroteKey = $true
            }
            $inAutoload = ($trim -eq '[autoload]')
            if ($inAutoload) { $sawAutoload = $true }
            $out.Add($line)
            continue
        }
        if ($inAutoload -and $trim -match ('^' + [regex]::Escape($script:AutoloadKey) + '\s*=')) {
            if (-not $wroteKey) {
                $out.Add($targetLine)
                $wroteKey = $true
            }
            continue
        }
        $out.Add($line)
    }

    if ($inAutoload -and -not $wroteKey) {
        $out.Add($targetLine)
        $wroteKey = $true
    }
    if (-not $sawAutoload) {
        if ($out.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($out[$out.Count - 1])) {
            $out.Add('')
        }
        $out.Add('[autoload]')
        $out.Add('')
        $out.Add($targetLine)
    }

    $text = (($out.ToArray() -join "`n").TrimEnd("`n")) + "`n"
    Write-Utf8NoBomAtomic -TargetPath $Path -Text $text
}

function Remove-NeoLocFromOverrideCfg {
    param([string]$Path)
    if (-not [System.IO.File]::Exists($Path)) {
        return [PSCustomObject]@{ HasRemainingAutoloads = $false; DeletedFile = $false }
    }
    $lines = Read-OverrideLines -Path $Path
    $out = New-Object System.Collections.Generic.List[string]
    $inAutoload = $false
    $remainingAutoloads = 0
    $otherNonEmpty = 0
    $autoloadHeaderIdx = -1

    foreach ($line in $lines) {
        $trim = $line.Trim()
        if ($trim.StartsWith('[') -and $trim.EndsWith(']')) {
            $inAutoload = ($trim -eq '[autoload]')
            if ($inAutoload) {
                $autoloadHeaderIdx = $out.Count
            } else {
                $otherNonEmpty++
            }
            $out.Add($line)
            continue
        }
        if ($inAutoload -and $trim -match ('^' + [regex]::Escape($script:AutoloadKey) + '\s*=')) {
            continue
        }
        if ($inAutoload -and -not [string]::IsNullOrWhiteSpace($trim) -and -not $trim.StartsWith(';') -and -not $trim.StartsWith('#')) {
            $remainingAutoloads++
        } elseif (-not $inAutoload -and -not [string]::IsNullOrWhiteSpace($trim)) {
            $otherNonEmpty++
        }
        $out.Add($line)
    }

    if ($remainingAutoloads -eq 0 -and $otherNonEmpty -eq 0) {
        Clear-FileReadOnly -Path $Path
        [System.IO.File]::Delete($Path)
        return [PSCustomObject]@{ HasRemainingAutoloads = $false; DeletedFile = $true }
    }

    if ($remainingAutoloads -eq 0 -and $autoloadHeaderIdx -ge 0) {
        $cleaned = New-Object System.Collections.Generic.List[string]
        $skipSec = $false
        foreach ($line in $out) {
            $trim = $line.Trim()
            if ($trim.StartsWith('[') -and $trim.EndsWith(']')) {
                $skipSec = ($trim -eq '[autoload]')
                if (-not $skipSec) { $cleaned.Add($line) }
                continue
            }
            if (-not $skipSec) { $cleaned.Add($line) }
        }
        $out = $cleaned
    }

    $text = (($out.ToArray() -join "`n").Trim()) + "`n"
    Write-Utf8NoBomAtomic -TargetPath $Path -Text $text
    return [PSCustomObject]@{ HasRemainingAutoloads = ($remainingAutoloads -gt 0); DeletedFile = $false }
}

function Test-NeoLocInOverrideCfg {
    param([string]$Path)
    if (-not [System.IO.File]::Exists($Path)) { return $false }
    $inAutoload = $false
    foreach ($line in (Read-OverrideLines -Path $Path)) {
        $trim = $line.Trim()
        if ($trim.StartsWith('[') -and $trim.EndsWith(']')) {
            $inAutoload = ($trim -eq '[autoload]')
            continue
        }
        if ($inAutoload -and $trim -match ('^' + [regex]::Escape($script:AutoloadKey) + '\s*=')) {
            return $true
        }
    }
    return $false
}

function Test-DefiladeSeInstalled {
    param([string]$RootDir)
    if ([System.IO.File]::Exists((Join-Path $RootDir 'DefiladeSE.dll')) -or
        (Test-DirHasEntries -Path (Join-Path $RootDir 'mods\DefiladeSE')) -or
        (Test-DirHasEntries -Path (Join-Path $RootDir 'mods\defilade_se'))) {
        return $true
    }
    if (-not [string]::IsNullOrWhiteSpace($env:NEORU_DEFILADESE_MODS_DIR)) {
        if ((Test-DirHasEntries -Path (Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'DefiladeSE')) -or
            (Test-DirHasEntries -Path (Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'defilade_se'))) {
            return $true
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $appMods = Join-Path $env:APPDATA 'Godot\app_userdata\Defilade\mods'
        if ((Test-DirHasEntries -Path (Join-Path $appMods 'DefiladeSE')) -or
            (Test-DirHasEntries -Path (Join-Path $appMods 'defilade_se'))) {
            return $true
        }
    }
    return $false
}

function Test-DefiladeSeActive {
    param([string]$RootDir)
    $liveDll = Join-Path $RootDir $script:SentryDllName
    return (Test-IsThirdPartyLoaderDll -DllPath $liveDll)
}

function Get-AllowedDefiladeSeBridgeTargets {
    $targets = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($cand in @(
        (Join-Path (Join-Path $GameDir 'mods') 'neoru_loc_bridge'),
        (Join-Path (Join-Path $GameDir 'mods') 'neoru_ru_bridge'),
        $(if (-not [string]::IsNullOrWhiteSpace($env:NEORU_DEFILADESE_MODS_DIR)) { Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'neoru_loc_bridge' } else { '' }),
        $(if (-not [string]::IsNullOrWhiteSpace($env:NEORU_DEFILADESE_MODS_DIR)) { Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'neoru_ru_bridge' } else { '' }),
        $(if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) { Join-Path (Join-Path $env:APPDATA 'Godot\app_userdata\Defilade\mods') 'neoru_loc_bridge' } else { '' }),
        $(if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) { Join-Path (Join-Path $env:APPDATA 'Godot\app_userdata\Defilade\mods') 'neoru_ru_bridge' } else { '' })
    )) {
        if ([string]::IsNullOrWhiteSpace($cand)) { continue }
        $full = [System.IO.Path]::GetFullPath($cand).TrimEnd('\', '/')
        if ($seen.Add($full)) { $targets.Add($full) }
    }
    return $targets.ToArray()
}

function Get-DefiladeSeBridgeTargets {
    $targets = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:NEORU_DEFILADESE_MODS_DIR)) {
        $targets.Add((Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'neoru_loc_bridge'))
    } else {
        $localMods = Join-Path $GameDir 'mods'
        $targets.Add((Join-Path $localMods 'neoru_loc_bridge'))
        if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
            $appMods = Join-Path $env:APPDATA 'Godot\app_userdata\Defilade\mods'
            if ((Test-DirHasEntries -Path (Join-Path $appMods 'DefiladeSE')) -or
                (Test-DirHasEntries -Path (Join-Path $appMods 'defilade_se'))) {
                $targets.Add((Join-Path $appMods 'neoru_loc_bridge'))
            }
        }
    }
    return $targets.ToArray()
}

function Install-DefiladeSeBridge {
    $bridgeSrc = Join-Path (Join-Path $PayloadDir 'loader') 'defilade_se_bridge'
    $modJsonSrc = Join-Path $bridgeSrc 'mod.json'
    $gdSrc = Join-Path $bridgeSrc 'se_bridge.gd'
    if (-not [System.IO.File]::Exists($modJsonSrc) -or -not [System.IO.File]::Exists($gdSrc)) {
        throw "Не найдены файлы моста DefiladeSE в $bridgeSrc"
    }
    $modBytes = [System.IO.File]::ReadAllBytes($modJsonSrc)
    $gdBytes = [System.IO.File]::ReadAllBytes($gdSrc)
    $installedDirs = New-Object System.Collections.Generic.List[string]
    foreach ($dirPath in (Get-DefiladeSeBridgeTargets)) {
        if ((Test-IsReparsePoint -Path $dirPath) -or (Test-IsReparsePoint -Path (Split-Path -Parent $dirPath))) { throw 'Ссылка вместо каталога моста.' }
        foreach ($name in @('mod.json','se_bridge.gd')) {
            $dst = Join-Path $dirPath $name
            if ((Test-IsReparsePoint -Path $dst) -or ([IO.File]::Exists($dst) -and
                (Get-FileHash -LiteralPath $dst).Hash -ne (Get-FileHash -LiteralPath (Join-Path $bridgeSrc $name)).Hash)) { throw 'Файл моста изменён.' }
        }
        Write-BytesAtomic -TargetPath (Join-Path $dirPath 'mod.json') -Bytes $modBytes
        Write-BytesAtomic -TargetPath (Join-Path $dirPath 'se_bridge.gd') -Bytes $gdBytes
        $installedDirs.Add($dirPath)
    }
    return $installedDirs.ToArray()
}

function Remove-LoaderRuntimeLog {
    $loaderLog = Join-Path $GameDir 'neoru_loader.log'
    if (-not [System.IO.File]::Exists($loaderLog) -or (Test-IsReparsePoint -Path $loaderLog)) { return }
    try {
        $fi = New-Object System.IO.FileInfo($loaderLog)
        if ($fi.Length -le 1048576) {
            $lines = [System.IO.File]::ReadAllLines($loaderLog)
            $allOurs = $true
            foreach ($ln in $lines) {
                if (-not [string]::IsNullOrWhiteSpace($ln) -and ($ln -notmatch '^\[neoru_loader\]')) {
                    $allOurs = $false
                    break
                }
            }
            if ($allOurs) {
                Clear-FileReadOnly -Path $loaderLog
                [System.IO.File]::Delete($loaderLog)
            }
        }
    } catch { }
}

function Uninstall-DefiladeLoader {
    $liveDll = Join-Path $GameDir $script:SentryDllName
    $origDll = Join-Path $GameDir $script:SentryOrigName
    $overridePath = Join-Path $GameDir $script:OverrideName
    $statePath = Join-Path $BackupDir $script:StateFileName
    $state = Read-StateJson -Path $statePath

    $createdOrig = [bool](Get-StateProp -Obj $state -Name 'created_sentry_orig' -Default $false)
    $mode = [string](Get-StateProp -Obj $state -Name 'mode' -Default '')

    $restoreSrc = ''
    $origBytes = $null
    $expectedOrig = ([string](Get-StateProp -Obj $state -Name 'orig_sentry_sha256' -Default '')).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($expectedOrig)) {
        $expectedOrig = ([string](Get-StateProp -Obj $state -Name 'orig_sha256' -Default '')).Trim().ToLowerInvariant()
    }
    $liveIsOurs = Test-IsNeoruLoaderDll -DllPath $liveDll
    $liveIs3p = Test-IsThirdPartyLoaderDll -DllPath $liveDll
    $canRestoreDll = $false
    # Verify a known original before changing the game, configuration or backup state.
    if ($mode -ne 'defilade_se_bridge' -and ($createdOrig -or $liveIsOurs -or $mode -eq 'loader_shared')) {
        if (Test-IsReparsePoint -Path $liveDll) { throw 'Отказ от восстановления через ссылку.' }
        $needsRestore = $liveIsOurs -or -not [IO.File]::Exists($liveDll)
        if ($needsRestore) {
            if ($expectedOrig -notmatch '^[0-9a-f]{64}$') { throw 'Не удалось проверить исходную библиотеку. Проверьте файлы игры в Steam.' }
            foreach ($candidate in @($origDll, (Join-Path $BackupDir $script:SentryDllName))) {
                if (Test-IsReparsePoint -Path $candidate) { throw 'Вместо резервной копии найдена ссылка.' }
                if (-not [IO.File]::Exists($candidate)) { continue }
                if ((Test-IsNeoruLoaderDll -DllPath $candidate) -or (Test-IsThirdPartyLoaderDll -DllPath $candidate)) { continue }
                $bytes = [IO.File]::ReadAllBytes($candidate)
                if ($bytes.Length -gt 0 -and (Get-Sha256Hex -Bytes $bytes) -eq $expectedOrig) {
                    $restoreSrc = $candidate
                    $origBytes = $bytes
                    $canRestoreDll = $true
                    break
                }
            }
            if (-not $canRestoreDll) { throw 'Нет целой резервной копии библиотеки. Восстановление остановлено. Проверьте файлы игры в Steam.' }
        }
    }

    $ovRes = Remove-NeoLocFromOverrideCfg -Path $overridePath
    $bridgeDirs = @(Get-StateProp -Obj $state -Name 'bridge_dirs' -Default @()) + @(Get-AllowedDefiladeSeBridgeTargets)
    Remove-StaleBridgeDirs -Paths $bridgeDirs
    $siblingUsesLegacySentry = Test-SiblingUsesLegacySentry -GameDir $GameDir
    $siblingUsesProxy = Test-SiblingUsesGodotProxy -GameDir $GameDir
    $hasOurWinmm = Test-FileDigest -Path (Join-Path $GameDir 'winmm.dll') -Sha $script:ExpectedWinmmSha
    $hasOtherAutoload = if ($siblingUsesProxy -and $hasOurWinmm) {
        $false
    } elseif ($siblingUsesProxy) {
        Test-OverrideHasNonModAutoloads -Path $overridePath
    } else {
        [bool]$ovRes.HasRemainingAutoloads
    }
    $allowRestoreSentry = (-not $siblingUsesLegacySentry) -and (-not $hasOtherAutoload)

    if ($canRestoreDll -and $allowRestoreSentry) {
        Write-BytesAtomic -TargetPath $liveDll -Bytes $origBytes
        if ((Get-Sha256Hex -Bytes ([IO.File]::ReadAllBytes($liveDll))) -ne $expectedOrig) { throw 'Не удалось подтвердить восстановление библиотеки.' }
        Remove-LoaderRuntimeLog
        Write-Output "Восстановлен оригинальный $script:SentryDllName."
    } elseif (-not $allowRestoreSentry) {
        Write-Output "Удалена только запись NeoLocRu; соседние [autoload] моды и загрузчик сохранены."
    } elseif ($createdOrig -and ($mode -ne 'defilade_se_bridge') -and -not $liveIsOurs) {
        Write-Output "Оригинальная библиотека уже восстановлена (например, проверкой Steam); запись NeoLocRu удалена."
    } else {
        Write-Output "Запись NeoLocRu удалена без изменения чужого загрузчика."
    }

    if (($createdOrig -or $canRestoreDll -or $mode -eq 'loader_shared') -and $mode -ne 'defilade_se_bridge' -and $allowRestoreSentry -and
        [IO.File]::Exists($liveDll) -and
        -not $liveIs3p -and $expectedOrig -and [IO.File]::Exists($origDll) -and
        (-not (Test-IsReparsePoint -Path $origDll)) -and
        ((Get-Sha256Hex -Bytes ([IO.File]::ReadAllBytes($origDll))) -eq $expectedOrig)) {
        Clear-FileReadOnly -Path $origDll
        [IO.File]::Delete($origDll)
    }
    # When ModMenu stays active on legacy libsentry it still has libsentry_orig.dll. Only remove our identical private copy.
    $bakCopyClean = Join-Path $BackupDir $script:SentryDllName
    if (($createdOrig -or $canRestoreDll -or $mode -eq 'loader_shared') -and ($mode -ne 'defilade_se_bridge') -and
        [IO.File]::Exists($liveDll) -and
        [IO.File]::Exists($bakCopyClean) -and (-not (Test-IsReparsePoint -Path $bakCopyClean)) -and
        ($allowRestoreSentry -or
          ([IO.File]::Exists($origDll) -and (-not (Test-IsReparsePoint -Path $origDll)) -and
           ((Get-Sha256Hex -Bytes ([IO.File]::ReadAllBytes($origDll))) -eq $expectedOrig))) -and
        (($expectedOrig -match '^[0-9a-f]{64}$') -and ((Get-Sha256Hex -Bytes ([IO.File]::ReadAllBytes($bakCopyClean))) -eq $expectedOrig))) {
        Clear-FileReadOnly -Path $bakCopyClean
        [System.IO.File]::Delete($bakCopyClean)
    }

    if ([System.IO.File]::Exists($statePath)) {
        try {
            Clear-FileReadOnly -Path $statePath
            [System.IO.File]::Delete($statePath)
        } catch { }
    }
}

function Get-DefiladeStatus {
    $liveDll = Join-Path $GameDir $script:SentryDllName
    $origDll = Join-Path $GameDir $script:SentryOrigName
    $overridePath = Join-Path $GameDir $script:OverrideName
    $statePath = Join-Path $BackupDir $script:StateFileName
    $state = Read-StateJson -Path $statePath

    $locDir = Join-Path $GameDir 'neoru_loc'
    $hasLocFiles = [System.IO.File]::Exists((Join-Path $locDir 'ru_patch.gd')) -and
                   ([System.IO.File]::Exists((Join-Path $locDir 'ru_RU.json')) -or [System.IO.File]::Exists((Join-Path $locDir 'ru_dict.json')))
    $hasAutoload = Test-NeoLocInOverrideCfg -Path $overridePath
    $hasOurLoader = Test-IsNeoruLoaderDll -DllPath $liveDll

    $hasBridge = $false
    foreach ($bdir in @(Get-StateProp -Obj $state -Name 'bridge_dirs' -Default @())) {
        if (-not [string]::IsNullOrWhiteSpace([string]$bdir) -and [System.IO.File]::Exists((Join-Path ([string]$bdir) 'mod.json'))) {
            $hasBridge = $true
            break
        }
    }
    if (-not $hasBridge) {
        foreach ($cand in (Get-DefiladeSeBridgeTargets)) {
            if ([System.IO.File]::Exists((Join-Path $cand 'mod.json'))) {
                $hasBridge = $true
                break
            }
        }
    }

    $installed = $hasLocFiles -and (($hasAutoload -and $hasOurLoader) -or $hasBridge)
    $hasBackup = [System.IO.File]::Exists($statePath) -or ($hasLocFiles -and [System.IO.File]::Exists($origDll))

    if ($installed) { Write-Output 'INSTALLED=True' } else { Write-Output 'INSTALLED=False' }
    if ($hasBackup) { Write-Output 'HAS_BACKUP=True' } else { Write-Output 'HAS_BACKUP=False' }
    if ($installed) {
        if ($hasBridge) {
            Write-Output 'LOADER_MODE=defilade_se_bridge'
            Write-Output 'LOADER_SUMMARY=Через мост DefiladeSE (mods/neoru_loc_bridge), исходные файлы игры сохранены'
        } elseif ($hasOurLoader) {
            Write-Output 'LOADER_MODE=libsentry_fallback'
            Write-Output 'LOADER_SUMMARY=Через резервный libsentry.windows.release.x86_64.dll (оригинал в libsentry_orig.dll и ru_backup_orig)'
        }
    }
}

# Resolve only direct imports from the PE32+ executable. No executable code is loaded.
function Get-DefiladeSlot([string]$Exe) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Exe))
    try {
        function Read-U32([long]$offset) {
            $reader.BaseStream.Position = $offset
            return $reader.ReadUInt32()
        }
        function Resolve-FileOffset([long]$rva) {
            foreach ($s in $sections) {
                $index = $rva - $s.va
                if ($index -ge 0 -and $index -lt $s.length) { return $s.raw + $index }
            }
            throw 'Invalid PE file offset.'
        }
        $nt = Read-U32 60
        if ((Read-U32 $nt) -ne 17744 -or $reader.ReadUInt16() -ne 0x8664) { throw 'Expected Windows x64.' }
        $count = $reader.ReadUInt16()
        $reader.BaseStream.Position = $nt + 20
        $size = $reader.ReadUInt16()
        $opt = $nt + 24
        if ($count -gt 96 -or $size -lt 128 -or ((Read-U32 $opt) -band 65535) -ne 523) { throw 'Invalid PE32+.' }
        $sections = for ($i = 0; $i -lt $count; $i++) {
            $va = Read-U32 ($opt + $size + 40 * $i + 12)
            @{ va = $va; length = $reader.ReadUInt32(); raw = $reader.ReadUInt32() }
        }
        $imports = Read-U32 ($opt + 120)
        $length = $reader.ReadUInt32()
        $start = Resolve-FileOffset $imports
        for ($off = 0; $off + 20 -le [Math]::Min(65536, [int]$length); $off += 20) {
            $name = Read-U32 ($start + $off + 12)
            if (!$name) { break }
            $reader.BaseStream.Position = Resolve-FileOffset $name
            $dll = [Text.Encoding]::ASCII.GetString($reader.ReadBytes(11)).Split([char]0)[0]
            if ($dll -eq 'winmm.dll') { return 'winmm' }
        }
        throw 'Defilade.exe не импортирует winmm.dll. Установка остановлена.'
    } finally { $reader.Dispose() }
}

# Preserve the established DefiladeSE route and the existing loader's uninstall contract.
function Install-SeTranslation {
    $dirs = @(Install-DefiladeSeBridge)
    $record = @{schema='NEORU_DEFILADE_LOADER_V1';mode='defilade_se_bridge'
        created_sentry_orig=$false;orig_sentry_sha256='';loader_sha256='';bridge_dirs=$dirs}
    Write-Utf8NoBomAtomic $statePath (($record | ConvertTo-Json -Depth 5) + "`n")
    Write-Output 'Перевод подключён через установленный DefiladeSE.'
}
function Convert-PreviousTranslation {
    $oldMode = [string](Get-StateProp $state 'mode' '')
    if ($oldMode -notin @('loader_fresh','loader_shared','defilade_se_bridge')) {
        throw 'Не удалось определить прежнюю установку. Резерв сохранён.'
    }
    $keepLegacySibling = Test-SiblingUsesLegacySentry -GameDir $GameDir
    if ($keepLegacySibling -and $oldMode -ne 'defilade_se_bridge') {
        # Do not alter shared game files. The sibling keeps its own copy and its own state.
        $bak = Join-Path $BackupDir $script:SentryDllName
        if ([IO.File]::Exists($bak)) {
            $sha = ([string](Get-StateProp $state 'orig_sentry_sha256' '')).Trim().ToLowerInvariant()
            if ([string]::IsNullOrWhiteSpace($sha)) {
                $sha = ([string](Get-StateProp $state 'orig_sha256' '')).Trim().ToLowerInvariant()
            }
            $other = Join-Path $GameDir $script:SentryOrigName
            if ((Test-FileDigest $bak $sha) -and (Test-FileDigest $other $sha)) {
                Clear-FileReadOnly -Path $bak
                [IO.File]::Delete($bak)
            }
        }
    } else {
        Uninstall-DefiladeLoader | Out-Null
    }
}
function Remove-OwnLog {
    if (!(Get-StateProp $state 'owns_log' $false)) { return }
    if (![IO.File]::Exists($runtimeLog) -or (Test-IsReparsePoint $runtimeLog)) { return }
    if ((Get-Item -LiteralPath $runtimeLog).Length -gt 1048576) { return }
    $text=[IO.File]::ReadAllLines($runtimeLog)
    foreach ($line in $text) {
        if ($line -notmatch '^\[godot_(proxy|gdext)\] ') { return }
    }
    if ($text.Count) {
        Clear-FileReadOnly -Path $runtimeLog
        [IO.File]::Delete($runtimeLog)
    }
}

# Defilade RU 1.5.5, Windows track: winmm.dll primary, paired libsentry fallback when winmm is occupied.
$statePath = Join-Path $BackupDir $script:StateFileName
$manifestPath = Join-Path $GameDir 'neoru_loc/manifest.json'
$overridePath = Join-Path $GameDir $script:OverrideName
$runtimeLog = Join-Path $GameDir 'neoru_loc/runtime.log'
$mode = 'godot_proxy'
$state = Read-StateJson -Path $statePath
$owns = (Get-StateProp $state 'mode') -eq $mode
$slot = [string](Get-StateProp $state 'proxy_slot' '')
if ($owns -and $slot -cne 'winmm') { throw 'Повреждена запись загрузчика.' }

function Test-FileDigest([string]$Path, [string]$Sha) {
    return $Sha -match '^[a-f0-9]{64}$' -and [IO.File]::Exists($Path) -and
        !(Test-IsReparsePoint $Path) -and (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -eq $Sha
}

function Read-ProxyFile([string]$Name) {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $PayloadDir "loader/$Name"))
    if ((Get-Sha256Hex $bytes) -ne $hashes[$Name]) { throw "Повреждён файл загрузчика $Name." }
    return ,$bytes
}

function Test-ValidOrigSentryCandidate {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not [System.IO.File]::Exists($Path)) { return $false }
    if (Test-IsReparsePoint -Path $Path) { return $false }
    $fi = New-Object System.IO.FileInfo($Path)
    if ($fi.Length -le 0) { return $false }
    if ((Test-IsNeoruLoaderDll -DllPath $Path) -or (Test-IsThirdPartyLoaderDll -DllPath $Path)) { return $false }
    return $true
}

function Get-WinmmBlockReason {
    param(
        [string]$RootDir,
        [object]$RuState = $null,
        [object]$SiblingState = $null
    )
    $winmmOrigPath = Join-Path $RootDir 'winmm_orig.dll'
    if ([System.IO.File]::Exists($winmmOrigPath)) {
        return 'winmm_orig_present'
    }

    $exePath = Join-Path $RootDir 'Defilade.exe'
    $selectedSlot = ''
    if ([System.IO.File]::Exists($exePath)) {
        try {
            $selectedSlot = Get-DefiladeSlot $exePath
        } catch {
            $selectedSlot = ''
        }
    }
    if ($selectedSlot -cne 'winmm') {
        return 'no_winmm_import'
    }

    $winmmPath = Join-Path $RootDir 'winmm.dll'
    if (-not [System.IO.File]::Exists($winmmPath)) {
        return ''
    }
    if (Test-FileDigest $winmmPath $script:ExpectedWinmmSha) {
        return ''
    }
    $ruMode = [string](Get-StateProp -Obj $RuState -Name 'mode' -Default '')
    $ruSha = ([string](Get-StateProp -Obj $RuState -Name 'loader_sha256' -Default '')).Trim().ToLowerInvariant()
    if ($ruMode -eq 'godot_proxy' -and (Test-FileDigest $winmmPath $ruSha)) {
        return ''
    }
    $sibMode = [string](Get-StateProp -Obj $SiblingState -Name 'mode' -Default '')
    $sibSha = ([string](Get-StateProp -Obj $SiblingState -Name 'loader_sha256' -Default '')).Trim().ToLowerInvariant()
    if ($sibMode -eq 'godot_proxy' -and (Test-FileDigest $winmmPath $sibSha)) {
        return ''
    }
    return 'busy_winmm'
}

function Get-ExpectedOrigSentrySha {
    param(
        [object]$RuState = $null,
        [object]$SiblingState = $null
    )
    foreach ($st in @($RuState, $SiblingState)) {
        if ($null -eq $st) { continue }
        foreach ($key in @('orig_sha256', 'orig_sentry_sha256')) {
            $val = ([string](Get-StateProp -Obj $st -Name $key -Default '')).Trim().ToLowerInvariant()
            if ($val -match '^[0-9a-f]{64}$') {
                return $val
            }
        }
    }
    return ''
}

function Install-DefiladeSentryFallback {
    param(
        [string]$FallbackReason,
        [object]$PrevState = $null,
        [object]$SiblingState = $null
    )
    if ($null -eq $SiblingState) {
        $SiblingState = Read-SiblingModState -GameDir $GameDir
    }
    $srcSentry = Join-Path (Join-Path $PayloadDir 'loader') $script:SentryDllName
    if (-not [System.IO.File]::Exists($srcSentry)) {
        throw "Не найден резервный загрузчик в пакете: $srcSentry"
    }
    $loaderBytes = [System.IO.File]::ReadAllBytes($srcSentry)
    if ((Get-Sha256Hex -Bytes $loaderBytes) -ne $script:ExpectedSentryLoaderSha) {
        throw 'Повреждён файл резервного загрузчика libsentry в пакете.'
    }

    $liveDll = Join-Path $GameDir $script:SentryDllName
    $origDll = Join-Path $GameDir $script:SentryOrigName
    $bakDll = Join-Path $BackupDir $script:SentryDllName
    $modBakDll = Join-Path (Join-Path $GameDir 'mod_backup_orig') $script:SentryDllName

    if (-not [System.IO.File]::Exists($liveDll)) {
        throw 'Не найдена штатная библиотека игры libsentry.windows.release.x86_64.dll.'
    }
    if ((New-Object System.IO.FileInfo($liveDll)).Length -le 0) {
        throw 'Библиотека libsentry.windows.release.x86_64.dll повреждена (0 байт). Проверьте файлы игры.'
    }

    $prevMode = [string](Get-StateProp -Obj $PrevState -Name 'mode' -Default '')
    # Never weaken foreign neoru_loc/manifest.json protection; only remove our own stale manifest.
    $removeStaleManifest = $false
    if ([System.IO.File]::Exists($manifestPath)) {
        $prevManSha = ([string](Get-StateProp -Obj $PrevState -Name 'manifest_sha256' -Default '')).Trim().ToLowerInvariant()
        $matchesKnownManifest = (Test-FileDigest $manifestPath $hashes['winmm.json']) -or
                                ($prevMode -eq 'godot_proxy' -and (Test-FileDigest $manifestPath $prevManSha))
        if (-not $matchesKnownManifest) {
            throw "Файл занят или изменён. Оставлен без изменений $manifestPath."
        }
        $removeStaleManifest = $true
    }

    $liveBytes = [System.IO.File]::ReadAllBytes($liveDll)
    $liveSha = Get-Sha256Hex -Bytes $liveBytes
    $liveIsOurs = ($liveSha -eq $script:ExpectedSentryLoaderSha) -or (Test-BytesContains -Haystack $liveBytes -Needle $script:LoaderMarkerBytes)
    if (-not $liveIsOurs -and (Test-IsThirdPartyLoaderDll -DllPath $liveDll)) {
        throw 'Обнаружен сторонний загрузчик libsentry.'
    }

    $origBytes = $null
    $origSha = ''
    $archivePrevOrigBytes = $null
    $archivePrevOrigSha8 = ''
    $writeOrigFile = $false
    $fallbackMode = 'loader_fresh'
    $createdOrig = $true

    if ($liveIsOurs) {
        $expectedOrigSha = Get-ExpectedOrigSentrySha -RuState $PrevState -SiblingState $SiblingState
        if ([System.IO.File]::Exists($origDll)) {
            if ((New-Object System.IO.FileInfo($origDll)).Length -le 0) {
                throw 'Резервная копия libsentry_orig.dll повреждена (0 байт). Проверьте файлы игры.'
            }
            if ((Test-IsNeoruLoaderDll -DllPath $origDll) -or (Test-IsThirdPartyLoaderDll -DllPath $origDll)) {
                throw 'Файл libsentry_orig.dll не является исходной библиотекой игры. Проверьте файлы игры.'
            }
            $origBytes = [System.IO.File]::ReadAllBytes($origDll)
            $origSha = Get-Sha256Hex -Bytes $origBytes
            if (($expectedOrigSha -match '^[0-9a-f]{64}$') -and ($origSha -ne $expectedOrigSha)) {
                throw 'Резервная копия libsentry_orig.dll не совпадает с контрольной суммой исходной библиотеки. Проверьте файлы игры.'
            }
        } else {
            foreach ($cand in @($bakDll, $modBakDll)) {
                if (Test-ValidOrigSentryCandidate -Path $cand) {
                    $candBytes = [System.IO.File]::ReadAllBytes($cand)
                    $candSha = Get-Sha256Hex -Bytes $candBytes
                    if (($expectedOrigSha -match '^[0-9a-f]{64}$') -and ($candSha -ne $expectedOrigSha)) {
                        continue
                    }
                    $origBytes = $candBytes
                    $origSha = $candSha
                    $writeOrigFile = $true
                    break
                }
            }
            if ($null -eq $origBytes) {
                throw 'Отсутствует целая резервная копия libsentry_orig.dll. Проверьте файлы игры.'
            }
        }
        if ($prevMode -eq 'loader_fresh') {
            $fallbackMode = 'loader_fresh'
            $createdOrig = $true
        } else {
            $fallbackMode = 'loader_shared'
            $createdOrig = [bool](Get-StateProp -Obj $PrevState -Name 'created_sentry_orig' -Default $false)
        }
    } else {
        if ([System.IO.File]::Exists($origDll)) {
            if ((New-Object System.IO.FileInfo($origDll)).Length -le 0) {
                throw 'Файл libsentry_orig.dll повреждён (0 байт). Удалите повреждённый файл или проверьте файлы игры.'
            }
            $existingOrigBytes = [System.IO.File]::ReadAllBytes($origDll)
            $existingOrigSha = Get-Sha256Hex -Bytes $existingOrigBytes
            if ($existingOrigSha -ne $liveSha -and (-not (Test-BytesContains -Haystack $existingOrigBytes -Needle $script:LoaderMarkerBytes))) {
                $archivePrevOrigBytes = $existingOrigBytes
                $archivePrevOrigSha8 = $existingOrigSha.Substring(0, 8)
            }
        }
        $origBytes = $liveBytes
        $origSha = $liveSha
        $writeOrigFile = $true
        $fallbackMode = 'loader_fresh'
        $createdOrig = $true
    }

    $prevArchivePath = ''
    if ($null -ne $archivePrevOrigBytes) {
        $prevArchivePath = Join-Path $BackupDir ("libsentry_orig.prev.$archivePrevOrigSha8.dll")
        if ([System.IO.Directory]::Exists($prevArchivePath) -or (Test-IsReparsePoint -Path $prevArchivePath)) {
            throw "Небезопасный путь архива: $prevArchivePath"
        }
    }

    $winmmPath = Join-Path $GameDir 'winmm.dll'
    $prevLoaderSha = ([string](Get-StateProp -Obj $PrevState -Name 'loader_sha256' -Default '')).Trim().ToLowerInvariant()
    $removeStaleWinmm = ($FallbackReason -ne 'busy_winmm') -and
                        ($prevMode -eq 'godot_proxy') -and
                        (-not (Test-SiblingUsesGodotProxy -GameDir $GameDir)) -and
                        ((Test-FileDigest $winmmPath $script:ExpectedWinmmSha) -or (Test-FileDigest $winmmPath $prevLoaderSha))

    # Preflight passed; apply atomic updates without touching foreign winmm.dll.
    if ($null -ne $archivePrevOrigBytes) {
        Write-BytesAtomic -TargetPath $prevArchivePath -Bytes $archivePrevOrigBytes
    }
    if ($writeOrigFile) {
        Write-BytesAtomic -TargetPath $origDll -Bytes $origBytes
    }
    if (-not (Test-FileDigest $bakDll $origSha)) {
        Write-BytesAtomic -TargetPath $bakDll -Bytes $origBytes
    }
    if ($liveSha -ne $script:ExpectedSentryLoaderSha) {
        Write-BytesAtomic -TargetPath $liveDll -Bytes $loaderBytes
    }

    $staleBridges = @(Get-StateProp -Obj $PrevState -Name 'bridge_dirs' -Default @()) + @(Get-AllowedDefiladeSeBridgeTargets)
    Remove-StaleBridgeDirs -Paths $staleBridges
    if ($removeStaleManifest) {
        Remove-OwnLog
        Clear-FileReadOnly -Path $manifestPath
        [System.IO.File]::Delete($manifestPath)
    }
    if ($removeStaleWinmm) {
        Assert-PathsNotReparse -FilePaths @($winmmPath) -DirPaths @()
        Clear-FileReadOnly -Path $winmmPath
        [System.IO.File]::Delete($winmmPath)
    }

    Merge-OverrideCfg -Path $overridePath

    $record = [ordered]@{
        schema = 'NEORU_DEFILADE_LOADER_V2'
        version = $script:Version
        mode = $fallbackMode
        proxy_slot = 'libsentry'
        fallback_reason = $FallbackReason
        loader_sha256 = $script:ExpectedSentryLoaderSha
        orig_sha256 = $origSha
        orig_sentry_sha256 = $origSha
        created_sentry_orig = $createdOrig
        bridge_dirs = @()
    }
    Write-Utf8NoBomAtomic -TargetPath $statePath -Text (($record | ConvertTo-Json -Depth 5) + "`n")
    Write-Output 'Сторонний winmm.dll оставлен без изменений; подключен резервный загрузчик libsentry.'
}

function Assert-ProxyTargets {
    param([object]$SiblingState = $null)
    foreach ($path in @($proxyPath, $manifestPath, $overridePath, $statePath)) {
        if ([IO.Directory]::Exists($path) -or (Test-IsReparsePoint $path)) { throw "Небезопасный путь $path." }
    }
    foreach ($dir in @((Split-Path -Parent $manifestPath), (Split-Path -Parent $statePath))) {
        if (Test-IsReparsePoint $dir) { throw "Небезопасный путь $dir." }
    }
    if ((Test-Path -LiteralPath $statePath) -and !$state) { throw 'Обнаружена другая установка. Нужна отдельная чистая копия игры.' }
    $sibIsProxy = ([string](Get-StateProp -Obj $SiblingState -Name 'mode' -Default '')) -eq $mode
    $sibSha = ([string](Get-StateProp -Obj $SiblingState -Name 'loader_sha256' -Default '')).Trim().ToLowerInvariant()
    foreach ($entry in @(
        @{ Path = $proxyPath; Key = 'loader_sha256'; Expected = $hashes["$slot.dll"]; AllowSibling = $true },
        @{ Path = $manifestPath; Key = 'manifest_sha256'; Expected = $hashes["$slot.json"]; AllowSibling = $false }
    )) {
        if (Test-Path -LiteralPath $entry.Path) {
            $matchesCurrent = Test-FileDigest $entry.Path $entry.Expected
            $matchesState = $owns -and (Test-FileDigest $entry.Path ([string](Get-StateProp $state $entry.Key '')))
            $matchesSibling = $entry.AllowSibling -and $sibIsProxy -and (Test-FileDigest $entry.Path $sibSha)
            if (-not ($matchesCurrent -or $matchesState -or $matchesSibling)) {
                throw "Файл занят или изменён. Оставлен без изменений $($entry.Path)."
            }
        }
    }
}

if ($Action -eq 'status') {
    if (-not $owns) {
        Get-DefiladeStatus
        return
    }
    $proxyPath = Join-Path $GameDir "$slot.dll"
    $expectedLoaderSha = ([string](Get-StateProp -Obj $state -Name 'loader_sha256' -Default '')).Trim().ToLowerInvariant()
    $expectedManifestSha = ([string](Get-StateProp -Obj $state -Name 'manifest_sha256' -Default '')).Trim().ToLowerInvariant()
    $ok = (Test-FileDigest $proxyPath $expectedLoaderSha) -and
        (Test-FileDigest $manifestPath $expectedManifestSha) -and
        (Test-NeoLocInOverrideCfg $overridePath) -and
        [IO.File]::Exists((Join-Path $GameDir 'neoru_loc/ru_patch.gd')) -and
        [IO.File]::Exists((Join-Path $GameDir 'neoru_loc/ru_dict.json')) -and
        [IO.File]::Exists((Join-Path $GameDir $script:SentryDllName))
    Write-Output "INSTALLED=$ok"
    Write-Output "HAS_BACKUP=$owns"
    if ($ok) {
        Write-Output "LOADER_MODE=$slot"
        Write-Output "LOADER_SUMMARY=Через $slot.dll, резервная копия в ru_backup_orig (штатная библиотека игры сохранена)"
    }
    return
}

Assert-PathsNotReparse -FilePaths @(
    $overridePath,
    (Join-Path $GameDir 'winmm.dll'),
    (Join-Path $GameDir 'winmm_orig.dll'),
    (Join-Path $GameDir $script:SentryDllName),
    (Join-Path $GameDir $script:SentryOrigName),
    $manifestPath,
    $statePath,
    (Join-Path $BackupDir $script:SentryDllName),
    (Join-Path (Join-Path $GameDir 'mod_backup_orig') 'defilade_mod_loader_state.json'),
    (Join-Path (Join-Path $GameDir 'mod_backup_orig') $script:SentryDllName)
) -DirPaths @(
    (Join-Path $GameDir 'mods'),
    (Join-Path $GameDir 'neoru_loc'),
    $BackupDir,
    (Join-Path $GameDir 'mod_backup_orig'),
    (Join-Path (Join-Path $GameDir 'mods') 'neoru_loc_bridge'),
    (Join-Path (Join-Path $GameDir 'mods') 'neoru_ru_bridge')
)

if ($Action -eq 'uninstall') {
    if (-not $owns) {
        Uninstall-DefiladeLoader
        return
    }
    $proxyPath = Join-Path $GameDir "$slot.dll"
    $siblingState = Read-SiblingModState -GameDir $GameDir
    Assert-ProxyTargets -SiblingState $siblingState
    $ovRes = Remove-NeoLocFromOverrideCfg -Path $overridePath
    $keepSharedProxy = Test-ShouldKeepSharedProxy -GameDir $GameDir -OverridePath $overridePath -HasRemainingAutoloads ([bool]$ovRes.HasRemainingAutoloads)
    Remove-OwnLog
    foreach ($path in @($manifestPath, $statePath)) {
        if ([IO.File]::Exists($path) -and -not (Test-IsReparsePoint -Path $path)) {
            Clear-FileReadOnly -Path $path
            [IO.File]::Delete($path)
        }
    }
    if ($keepSharedProxy) {
        Write-Output 'Удалена только запись NeoLocRu; общий winmm.dll сохранён для соседнего мода.'
    } elseif ((Test-FileDigest $proxyPath $hashes["$slot.dll"]) -or (Test-FileDigest $proxyPath ([string](Get-StateProp $state 'loader_sha256' '')))) {
        Clear-FileReadOnly -Path $proxyPath
        [IO.File]::Delete($proxyPath)
    }
    return
}

# Action -eq 'install'
if ((Test-Path -LiteralPath $statePath) -and -not $state) {
    throw 'Повреждена запись предыдущей установки.'
}

# Priority 1: Active DefiladeSE in libsentry.windows.release.x86_64.dll
if (Test-DefiladeSeActive -RootDir $GameDir) {
    if (-not $state -or (Get-StateProp $state 'mode' '') -eq 'defilade_se_bridge') {
        Install-SeTranslation
        return
    }
    throw 'Верните исходную библиотеку перед переходом на DefiladeSE.'
}

# Priority 2 vs Priority 3: Check winmm slot availability
$siblingState = Read-SiblingModState -GameDir $GameDir
$blockReason = Get-WinmmBlockReason -RootDir $GameDir -RuState $state -SiblingState $siblingState
if (-not [string]::IsNullOrWhiteSpace($blockReason)) {
    Install-DefiladeSentryFallback -FallbackReason $blockReason -PrevState $state -SiblingState $siblingState
    return
}

# Priority 2: Standard godot_proxy via winmm.dll
$slot = 'winmm'
$proxyPath = Join-Path $GameDir "$slot.dll"
Assert-ProxyTargets -SiblingState $siblingState
if (-not [IO.File]::Exists((Join-Path $GameDir $script:SentryDllName))) {
    throw 'Нет штатной библиотеки игры.'
}
$binary = Read-ProxyFile "$slot.dll"
$manifest = Read-ProxyFile "$slot.json"
if (-not $owns -and $state) {
    Convert-PreviousTranslation
}
$ownsLog = if ($owns) { [bool](Get-StateProp $state 'owns_log' $false) } else { -not (Test-Path -LiteralPath $runtimeLog) }
$record = [ordered]@{
    owns_log = $ownsLog
    schema = 'NEORU_DEFILADE_LOADER_V2'
    version = $script:Version
    mode = $mode
    proxy_slot = $slot
    loader_sha256 = $hashes["$slot.dll"]
    manifest_sha256 = $hashes["$slot.json"]
    created_sentry_orig = $false
}
Write-BytesAtomic $manifestPath $manifest
Merge-OverrideCfg $overridePath
if (-not (Test-FileDigest $proxyPath $hashes["$slot.dll"])) {
    Write-BytesAtomic $proxyPath $binary
}
Write-Utf8NoBomAtomic $statePath (($record | ConvertTo-Json) + "`n")
Write-Output "Перевод подключён через $slot.dll. Штатная библиотека игры сохранена."
