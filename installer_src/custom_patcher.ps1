param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('install', 'uninstall', 'status')]
    [string]$Action,

    [Parameter(Mandatory = $true)]
    [string]$GameDir,

    [string]$PayloadDir = '',

    [string]$BackupDir = ''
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
    if (-not [System.IO.Directory]::Exists($Path) -and -not [System.IO.File]::Exists($Path)) { return $false }
    $attr = [System.IO.File]::GetAttributes($Path)
    return (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Remove-StaleBridgeDirs {
    param([string[]]$Paths)
    $ownedFiles = @('mod.json', 'se_bridge.gd')
    foreach ($dirPath in $Paths) {
        if ([string]::IsNullOrWhiteSpace($dirPath) -or -not [System.IO.Directory]::Exists($dirPath)) { continue }
        if (Test-IsReparsePoint -Path $dirPath) { continue }
        foreach ($fname in $ownedFiles) {
            $fpath = Join-Path $dirPath $fname
            if ([System.IO.File]::Exists($fpath) -and -not (Test-IsReparsePoint -Path $fpath)) {
                Clear-FileReadOnly -Path $fpath
                [System.IO.File]::Delete($fpath)
            }
        }
        try {
            if ([System.IO.Directory]::GetFileSystemEntries($dirPath).Length -eq 0) {
                [System.IO.Directory]::Delete($dirPath, $false)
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
        [System.IO.Directory]::Exists((Join-Path $RootDir 'mods\DefiladeSE')) -or
        [System.IO.Directory]::Exists((Join-Path $RootDir 'mods\defilade_se'))) {
        return $true
    }
    if (-not [string]::IsNullOrWhiteSpace($env:NEORU_DEFILADESE_MODS_DIR)) {
        if ([System.IO.Directory]::Exists((Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'DefiladeSE')) -or
            [System.IO.Directory]::Exists((Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'defilade_se'))) {
            return $true
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $appMods = Join-Path $env:APPDATA 'Godot\app_userdata\Defilade\mods'
        if ([System.IO.Directory]::Exists((Join-Path $appMods 'DefiladeSE')) -or
            [System.IO.Directory]::Exists((Join-Path $appMods 'defilade_se'))) {
            return $true
        }
    }
    return $false
}

function Get-DefiladeSeBridgeTargets {
    $targets = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:NEORU_DEFILADESE_MODS_DIR)) {
        $targets.Add((Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'neoru_loc_bridge'))
    } else {
        if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
            $appMods = Join-Path $env:APPDATA 'Godot\app_userdata\Defilade\mods'
            $targets.Add((Join-Path $appMods 'neoru_loc_bridge'))
        }
        $localMods = Join-Path $GameDir 'mods'
        if ([System.IO.Directory]::Exists($localMods)) {
            $targets.Add((Join-Path $localMods 'neoru_loc_bridge'))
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
        Write-BytesAtomic -TargetPath (Join-Path $dirPath 'mod.json') -Bytes $modBytes
        Write-BytesAtomic -TargetPath (Join-Path $dirPath 'se_bridge.gd') -Bytes $gdBytes
        $installedDirs.Add($dirPath)
    }
    return $installedDirs.ToArray()
}

function Install-DefiladeLoader {
    $loaderSrc = Join-Path (Join-Path $PayloadDir 'loader') $script:SentryDllName
    if (-not [System.IO.File]::Exists($loaderSrc)) {
        throw "Не найден загрузчик локализации: $loaderSrc"
    }
    $ruPatchPath = Join-Path (Join-Path $GameDir 'neoru_loc') 'ru_patch.gd'
    if (-not [System.IO.File]::Exists($ruPatchPath)) {
        throw "Не найден скрипт русификатора: $ruPatchPath"
    }

    $liveDll = Join-Path $GameDir $script:SentryDllName
    $origDll = Join-Path $GameDir $script:SentryOrigName
    $overridePath = Join-Path $GameDir $script:OverrideName
    $statePath = Join-Path $BackupDir $script:StateFileName
    $prevState = Read-StateJson -Path $statePath
    $prevCreatedOrig = [bool](Get-StateProp -Obj $prevState -Name 'created_sentry_orig' -Default $false)

    $loaderBytes = [System.IO.File]::ReadAllBytes($loaderSrc)
    $loaderSha = Get-Sha256Hex -Bytes $loaderBytes
    $liveIsOurs = Test-IsNeoruLoaderDll -DllPath $liveDll
    $bakOrigCopy = Join-Path $BackupDir $script:SentryDllName
    $hasExplicitSe = Test-DefiladeSeInstalled -RootDir $GameDir
    $liveIsThirdParty = Test-IsThirdPartyLoaderDll -DllPath $liveDll
    $seDetected = $hasExplicitSe -or $liveIsThirdParty

    $mode = ''
    $createdOrig = $prevCreatedOrig
    $origSha = [string](Get-StateProp -Obj $prevState -Name 'orig_sentry_sha256' -Default '')
    $bridgeDirs = @()

    if ($seDetected -and -not $liveIsOurs) {
        # Case 3: DefiladeSE or third-party wrapper already owns the game. Never overwrite libsentry or touch override.cfg.
        $mode = 'defilade_se_bridge'
        $createdOrig = $false
        $bridgeDirs = @(Install-DefiladeSeBridge)
        Write-Output "Обнаружен DefiladeSE: оригинальный libsentry и override.cfg не затронуты, установлен мост neoru_loc_bridge."
    } elseif ($liveIsOurs) {
        # Case 2: Our loader is already active (previous install or sibling mod). Never overwrite libsentry_orig.dll.
        $mode = 'loader_shared'
        Remove-StaleBridgeDirs -Paths (@(Get-StateProp -Obj $prevState -Name 'bridge_dirs' -Default @()) + @(Get-DefiladeSeBridgeTargets))
        Write-BytesAtomic -TargetPath $liveDll -Bytes $loaderBytes
        Merge-OverrideCfg -Path $overridePath
        Write-Output "Загрузчик neoru_loader обновлён без перезаписи libsentry_orig.dll; override.cfg объединён."
    } else {
        # Case 1: Fresh install or Steam patch replaced our loader with vanilla libsentry (ignore any orphaned libsentry_orig.dll).
        $mode = 'loader_fresh'
        Remove-StaleBridgeDirs -Paths (@(Get-StateProp -Obj $prevState -Name 'bridge_dirs' -Default @()) + @(Get-DefiladeSeBridgeTargets))
        if ([System.IO.File]::Exists($liveDll)) {
            $origBytes = [System.IO.File]::ReadAllBytes($liveDll)
            $origSha = Get-Sha256Hex -Bytes $origBytes
            Write-BytesAtomic -TargetPath $origDll -Bytes $origBytes
            $createdOrig = $true
            Write-BytesAtomic -TargetPath $bakOrigCopy -Bytes $origBytes
        }
        Write-BytesAtomic -TargetPath $liveDll -Bytes $loaderBytes
        Merge-OverrideCfg -Path $overridePath
        Write-Output "Создан бэкап libsentry_orig.dll, установлен загрузчик neoru_loader и обновлён override.cfg."
    }

    $stateObj = @{
        schema              = 'NEORU_DEFILADE_LOADER_V1'
        mode                = $mode
        created_sentry_orig = $createdOrig
        orig_sentry_sha256  = $origSha
        loader_sha256       = $loaderSha
        bridge_dirs         = $bridgeDirs
    }
    Write-Utf8NoBomAtomic -TargetPath $statePath -Text (($stateObj | ConvertTo-Json -Depth 5) + "`n")
}

function Uninstall-DefiladeLoader {
    $liveDll = Join-Path $GameDir $script:SentryDllName
    $origDll = Join-Path $GameDir $script:SentryOrigName
    $overridePath = Join-Path $GameDir $script:OverrideName
    $statePath = Join-Path $BackupDir $script:StateFileName
    $state = Read-StateJson -Path $statePath

    $ovRes = Remove-NeoLocFromOverrideCfg -Path $overridePath
    $bridgeDirs = @(Get-StateProp -Obj $state -Name 'bridge_dirs' -Default @())
    Remove-StaleBridgeDirs -Paths $bridgeDirs

    $createdOrig = [bool](Get-StateProp -Obj $state -Name 'created_sentry_orig' -Default $false)
    $mode = [string](Get-StateProp -Obj $state -Name 'mode' -Default '')

    if ($createdOrig -and ($mode -ne 'defilade_se_bridge') -and (-not $ovRes.HasRemainingAutoloads)) {
        $restoreSrc = ''
        if ([System.IO.File]::Exists($origDll)) {
            $restoreSrc = $origDll
        } else {
            $bakCopy = Join-Path $BackupDir $script:SentryDllName
            if ([System.IO.File]::Exists($bakCopy)) { $restoreSrc = $bakCopy }
        }
        if (-not [string]::IsNullOrWhiteSpace($restoreSrc)) {
            $origBytes = [System.IO.File]::ReadAllBytes($restoreSrc)
            Write-BytesAtomic -TargetPath $liveDll -Bytes $origBytes
            if ([System.IO.File]::Exists($origDll)) {
                Clear-FileReadOnly -Path $origDll
                [System.IO.File]::Delete($origDll)
            }
            $bakCopyClean = Join-Path $BackupDir $script:SentryDllName
            if ([System.IO.File]::Exists($bakCopyClean)) {
                try {
                    Clear-FileReadOnly -Path $bakCopyClean
                    [System.IO.File]::Delete($bakCopyClean)
                } catch { }
            }
            Write-Output "Восстановлен оригинальный $script:SentryDllName и удалён $script:SentryOrigName."
        }
    } elseif ($ovRes.HasRemainingAutoloads) {
        Write-Output "Удалена только запись NeoLocRu; соседние [autoload] моды и загрузчик сохранены."
    } else {
        Write-Output "Запись NeoLocRu удалена без изменения чужого загрузчика."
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
    $hasBackup = [System.IO.File]::Exists($statePath) -or [System.IO.File]::Exists($origDll)

    if ($installed) { Write-Output 'INSTALLED=True' } else { Write-Output 'INSTALLED=False' }
    if ($hasBackup) { Write-Output 'HAS_BACKUP=True' } else { Write-Output 'HAS_BACKUP=False' }
}

switch ($Action) {
    'install'   { Install-DefiladeLoader }
    'uninstall' { Uninstall-DefiladeLoader }
    'status'    { Get-DefiladeStatus }
}
