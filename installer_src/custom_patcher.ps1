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
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $lt = $item.PSObject.Properties['LinkType']
        return ($null -ne $lt -and -not [string]::IsNullOrWhiteSpace([string]$lt.Value))
    } catch {
        return $true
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

function Save-PreservedBackupCopy {
    param([string]$SrcPath, [string]$DestDir, [string]$Tag = 'prev')
    if (-not [System.IO.File]::Exists($SrcPath)) { return '' }
    $bytes = [System.IO.File]::ReadAllBytes($SrcPath)
    $sha8 = (Get-Sha256Hex -Bytes $bytes).Substring(0, 8)
    $dest = Join-Path $DestDir ("libsentry_orig.$Tag.$sha8.dll")
    if (-not [System.IO.File]::Exists($dest)) {
        Write-BytesAtomic -TargetPath $dest -Bytes $bytes
    }
    return $dest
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
                $legacy = $fname -eq 'mod.json' -and ([IO.File]::ReadAllText($fpath) -ceq '{"id":"neoru_loc_bridge"}')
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
    if ([System.IO.File]::Exists((Join-Path $RootDir 'DefiladeSE.dll'))) {
        return $true
    }
    $liveDll = Join-Path $RootDir $script:SentryDllName
    return (Test-IsThirdPartyLoaderDll -DllPath $liveDll)
}

function Get-AllowedDefiladeSeBridgeTargets {
    $targets = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($cand in @(
        (Join-Path (Join-Path $GameDir 'mods') 'neoru_loc_bridge'),
        $(if (-not [string]::IsNullOrWhiteSpace($env:NEORU_DEFILADESE_MODS_DIR)) { Join-Path $env:NEORU_DEFILADESE_MODS_DIR 'neoru_loc_bridge' } else { '' }),
        $(if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) { Join-Path (Join-Path $env:APPDATA 'Godot\app_userdata\Defilade\mods') 'neoru_loc_bridge' } else { '' })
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
    if ($loaderSha -ne 'caf5d2313f3223b369ae8715423fe5a64ac5651fad6fa0eabbcd985073108c41') { throw 'Изменён загрузчик в пакете.' }
    $liveIsOurs = Test-IsNeoruLoaderDll -DllPath $liveDll
    $bakOrigCopy = Join-Path $BackupDir $script:SentryDllName
    $hasExplicitSe = Test-DefiladeSeInstalled -RootDir $GameDir
    $seActive = Test-DefiladeSeActive -RootDir $GameDir

    $mode = ''
    $createdOrig = $prevCreatedOrig
    $origSha = [string](Get-StateProp -Obj $prevState -Name 'orig_sentry_sha256' -Default '')
    $bridgeDirs = @()
    if ((Get-StateProp -Obj $prevState -Name 'mode' -Default '') -eq 'defilade_se_bridge' -and
        [IO.File]::Exists($bakOrigCopy) -and [IO.File]::Exists($origDll) -and [IO.File]::Exists($liveDll) -and
        ((Get-FileHash -LiteralPath $origDll).Hash -eq (Get-FileHash -LiteralPath $liveDll).Hash) -and
        ((Get-FileHash -LiteralPath $origDll).Hash -eq (Get-FileHash -LiteralPath $bakOrigCopy).Hash)) {
        $prevCreatedOrig = $true
        $origSha = (Get-FileHash -LiteralPath $origDll).Hash
    }
    if ([IO.File]::Exists($origDll) -and -not $liveIsOurs -and -not $seActive) {
        $origIsOurs = Test-IsNeoruLoaderDll -DllPath $origDll
        $origIs3p = Test-IsThirdPartyLoaderDll -DllPath $origDll
        $liveBytesCheck = if ([IO.File]::Exists($liveDll)) { [IO.File]::ReadAllBytes($liveDll) } else { $null }
        $origBytesCheck = [IO.File]::ReadAllBytes($origDll)
        $origHashCheck = Get-Sha256Hex -Bytes $origBytesCheck
        $liveHashCheck = if ($null -ne $liveBytesCheck) { Get-Sha256Hex -Bytes $liveBytesCheck } else { '' }
        if (-not $origIsOurs -and -not $origIs3p -and $origBytesCheck.Length -gt 0 -and $origHashCheck -eq $liveHashCheck) {
            # Genuine matching backup from an earlier install or Steam Verify: adopt seamlessly.
            $prevCreatedOrig = $true
            $origSha = $origHashCheck
            Write-BytesAtomic -TargetPath $bakOrigCopy -Bytes $origBytesCheck
            Write-Output 'Найден подходящий резерв libsentry_orig.dll от прошлой установки: подключён автоматически.'
        } else {
            # Outdated or unrecognized backup while live DLL is vanilla: preserve safely and refresh backup from Steam DLL.
            $kept = Save-PreservedBackupCopy -SrcPath $origDll -DestDir $BackupDir -Tag 'prev'
            Write-Output "Старый резерв libsentry_orig.dll сохранён в $kept и обновлён из текущей библиотеки игры."
        }
    }
    if ($prevCreatedOrig -and -not $liveIsOurs -and [IO.File]::Exists($liveDll) -and -not $seActive) {
        # Steam Verify or patch restored vanilla DLL: refresh backup after preserving previous copy if different.
        $liveHashNow = Get-Sha256Hex -Bytes ([IO.File]::ReadAllBytes($liveDll))
        if ($origSha -and $liveHashNow -ne $origSha -and [IO.File]::Exists($origDll)) {
            [void](Save-PreservedBackupCopy -SrcPath $origDll -DestDir $BackupDir -Tag 'prev')
        }
        $prevCreatedOrig = $false
        $origSha = ''
    }
    if ($prevCreatedOrig -and $liveIsOurs -and (-not [IO.File]::Exists($origDll) -or ((Get-Sha256Hex -Bytes ([IO.File]::ReadAllBytes($origDll))) -ne $origSha))) {
        if ([IO.File]::Exists($bakOrigCopy) -and -not (Test-IsNeoruLoaderDll -DllPath $bakOrigCopy) -and -not (Test-IsThirdPartyLoaderDll -DllPath $bakOrigCopy)) {
            $bBytes = [IO.File]::ReadAllBytes($bakOrigCopy)
            Write-BytesAtomic -TargetPath $origDll -Bytes $bBytes
            $origSha = Get-Sha256Hex -Bytes $bBytes
        } elseif ([IO.File]::Exists($origDll) -and -not (Test-IsNeoruLoaderDll -DllPath $origDll) -and -not (Test-IsThirdPartyLoaderDll -DllPath $origDll)) {
            $oBytes = [IO.File]::ReadAllBytes($origDll)
            $origSha = Get-Sha256Hex -Bytes $oBytes
            Write-BytesAtomic -TargetPath $bakOrigCopy -Bytes $oBytes
        } else {
            throw 'Оригинал библиотеки повреждён или отсутствует. Выполните проверку целостности файлов игры в Steam и повторите установку.'
        }
    }

    if ($seActive -and -not $liveIsOurs) {
        # Case 3: DefiladeSE or third-party wrapper actively owns libsentry. Never overwrite libsentry or touch override.cfg.
        $mode = 'defilade_se_bridge'
        $createdOrig = $false
        $bridgeDirs = @(Install-DefiladeSeBridge)
        Write-Output "Обнаружен активный DefiladeSE: оригинальный libsentry и override.cfg не затронуты, установлен мост neoru_loc_bridge."
    } elseif ($liveIsOurs) {
        # Case 2: Our loader is already active (previous install or sibling mod). Never overwrite libsentry_orig.dll.
        $mode = 'loader_shared'
        $sibling = Join-Path $GameDir 'neoru_mod\pult_shtaba.gd'
        if (-not $createdOrig) {
            $candidateOrig = if ([IO.File]::Exists($origDll) -and -not (Test-IsReparsePoint -Path $origDll)) {
                $origDll
            } elseif ([IO.File]::Exists($bakOrigCopy) -and -not (Test-IsReparsePoint -Path $bakOrigCopy)) {
                $bakOrigCopy
            } else {
                ''
            }
            if (-not $candidateOrig) {
                throw 'Остался загрузчик без резерва оригинала. Выполните проверку целостности файлов игры в Steam и повторите установку.'
            }
            if ((Test-IsNeoruLoaderDll -DllPath $candidateOrig) -or (Test-IsThirdPartyLoaderDll -DllPath $candidateOrig)) {
                throw 'Резервная копия содержит загрузчик вместо оригинала игры. Выполните проверку целостности файлов игры в Steam.'
            }
            $candBytes = [IO.File]::ReadAllBytes($candidateOrig)
            if ($candBytes.Length -eq 0) {
                throw 'Резервная копия пуста. Выполните проверку целостности файлов игры в Steam.'
            }
            $origSha = Get-Sha256Hex -Bytes $candBytes
            $createdOrig = $true
            if ($candidateOrig -ne $origDll) { Write-BytesAtomic -TargetPath $origDll -Bytes $candBytes }
            if ($candidateOrig -ne $bakOrigCopy) { Write-BytesAtomic -TargetPath $bakOrigCopy -Bytes $candBytes }
        }
        Remove-StaleBridgeDirs -Paths (@(Get-StateProp -Obj $prevState -Name 'bridge_dirs' -Default @()) + @(Get-AllowedDefiladeSeBridgeTargets))
        Write-BytesAtomic -TargetPath $liveDll -Bytes $loaderBytes
        Merge-OverrideCfg -Path $overridePath
        Write-Output "Загрузчик neoru_loader обновлён без перезаписи libsentry_orig.dll; override.cfg объединён."
    } else {
        # Case 1: Fresh install or Steam patch replaced our loader with vanilla libsentry (ignore any orphaned libsentry_orig.dll).
        $mode = 'loader_fresh'
        Remove-StaleBridgeDirs -Paths (@(Get-StateProp -Obj $prevState -Name 'bridge_dirs' -Default @()) + @(Get-AllowedDefiladeSeBridgeTargets))
        if ($hasExplicitSe) {
            Write-Output 'Найдена папка mods/DefiladeSE при штатной DLL игры: включён загрузчик neoru_loader, папка mods/DefiladeSE сохранена.'
        }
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

    $createdOrig = [bool](Get-StateProp -Obj $state -Name 'created_sentry_orig' -Default $false)
    $mode = [string](Get-StateProp -Obj $state -Name 'mode' -Default '')

    $restoreSrc = ''
    $origBytes = $null
    $expectedOrig = [string](Get-StateProp -Obj $state -Name 'orig_sentry_sha256' -Default '')
    $liveIsOurs = Test-IsNeoruLoaderDll -DllPath $liveDll
    $liveIs3p = Test-IsThirdPartyLoaderDll -DllPath $liveDll
    $canRestoreDll = $false
    # Preflight before touching autoload entries. Do not copy a symlink or non-vanilla backup.
    if ($createdOrig -and ($mode -ne 'defilade_se_bridge')) {
        if ([System.IO.File]::Exists($origDll)) {
            $restoreSrc = $origDll
        } elseif ([IO.File]::Exists((Join-Path $BackupDir $script:SentryDllName))) {
            $restoreSrc = (Join-Path $BackupDir $script:SentryDllName)
        }
        if (-not [string]::IsNullOrWhiteSpace($restoreSrc)) {
            foreach ($candidate in @($restoreSrc, $liveDll)) {
                if (Test-IsReparsePoint -Path $candidate) {
                    throw 'Вместо файла найдена ссылка. Восстановление остановлено.'
                }
            }
            if ((Test-IsNeoruLoaderDll -DllPath $restoreSrc) -or (Test-IsThirdPartyLoaderDll -DllPath $restoreSrc)) {
                throw 'Резервная копия не похожа на оригинал игры. Восстановление остановлено.'
            }
            $origBytes = [System.IO.File]::ReadAllBytes($restoreSrc)
            if ($origBytes.Length -gt 0 -and ($liveIsOurs -or -not [System.IO.File]::Exists($liveDll))) {
                $canRestoreDll = $true
            } elseif (-not $liveIsOurs -and -not $liveIs3p -and [System.IO.File]::Exists($liveDll)) {
                # Steam already restored a vanilla DLL; remove only our files and stale backup if identical.
                $canRestoreDll = $false
            }
        }
    }

    $ovRes = Remove-NeoLocFromOverrideCfg -Path $overridePath
    $bridgeDirs = @(Get-StateProp -Obj $state -Name 'bridge_dirs' -Default @()) + @(Get-AllowedDefiladeSeBridgeTargets)
    Remove-StaleBridgeDirs -Paths $bridgeDirs

    if ($canRestoreDll -and (-not $ovRes.HasRemainingAutoloads)) {
        Write-BytesAtomic -TargetPath $liveDll -Bytes $origBytes
        if ([System.IO.File]::Exists($origDll)) {
            Clear-FileReadOnly -Path $origDll
            [System.IO.File]::Delete($origDll)
        }
        Write-Output "Восстановлен оригинальный $script:SentryDllName и удалён $script:SentryOrigName."
    } elseif ($ovRes.HasRemainingAutoloads) {
        Write-Output "Удалена только запись NeoLocRu; соседние [autoload] моды и загрузчик сохранены."
    } elseif ($createdOrig -and ($mode -ne 'defilade_se_bridge') -and -not $liveIsOurs) {
        Write-Output "Оригинальная библиотека уже восстановлена (например, проверкой Steam); запись NeoLocRu удалена."
    } else {
        Write-Output "Запись NeoLocRu удалена без изменения чужого загрузчика."
    }

    # When ModMenu stays active it still has libsentry_orig.dll. Only remove our identical private copy.
    $bakCopyClean = Join-Path $BackupDir $script:SentryDllName
    if ($createdOrig -and ($mode -ne 'defilade_se_bridge') -and
        [IO.File]::Exists($bakCopyClean) -and (-not (Test-IsReparsePoint -Path $bakCopyClean)) -and
        ((-not $ovRes.HasRemainingAutoloads) -or [IO.File]::Exists($origDll)) -and
        ((-not $expectedOrig) -or ((Get-Sha256Hex -Bytes ([IO.File]::ReadAllBytes($bakCopyClean))) -eq $expectedOrig))) {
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
    $hasBackup = [System.IO.File]::Exists($statePath) -or [System.IO.File]::Exists($origDll)

    if ($installed) { Write-Output 'INSTALLED=True' } else { Write-Output 'INSTALLED=False' }
    if ($hasBackup) { Write-Output 'HAS_BACKUP=True' } else { Write-Output 'HAS_BACKUP=False' }
}

switch ($Action) {
    'install'   { Install-DefiladeLoader }
    'uninstall' { Uninstall-DefiladeLoader }
    'status'    { Get-DefiladeStatus }
}
