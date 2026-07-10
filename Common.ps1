<#
Common.ps1
Общий "движок" для Inventory-Gui.ps1: работа с IP, хранилище настроек в профиле пользователя,
DPAPI-шифрование паролей, SSH-утилиты, сборка команды для Linux/FreeBSD, runspace pool для
параллельного опроса серверов.
Подключается через dot-source (в деве) или встраивается как текст в скомпилированный exe.
Совместимость: Windows PowerShell 5.1 (Server 2008 R2 + WMF 5.1).
#>

# ---------- Работа со строками/IP ----------

function Normalize-NetLine {
    param([string]$line)
    if ($null -eq $line) { return "" }
    $s = $line
    $s = $s -replace "﻿", ""
    $s = $s -replace "[‐-―−]", "-"
    $s = $s -replace "[   ]", " "
    $s = $s -replace "\t", " "
    $s = $s.Trim()
    $s = $s -replace "^[^\d]*", ""
    $s = $s -replace "\s*-\s*", "-"
    return $s
}

function Validate-IPv4 {
    param([string]$ip)
    if (-not ($ip -match '^\d{1,3}(?:\.\d{1,3}){3}$')) { return $false }
    $parts = $ip.Split('.') | ForEach-Object { [int]$_ }
    foreach ($p in $parts) { if ($p -lt 0 -or $p -gt 255) { return $false } }
    return $true
}

function Convert-IpToInt {
    param([string]$ip)
    $parts = $ip.Split('.') | ForEach-Object { [uint32]([int]$_) }
    return ($parts[0] -shl 24) -bor ($parts[1] -shl 16) -bor ($parts[2] -shl 8) -bor $parts[3]
}

function Convert-IntToIp {
    param([uint32]$n)
    $a = ($n -shr 24) -band 0xFF
    $b = ($n -shr 16) -band 0xFF
    $c = ($n -shr 8) -band 0xFF
    $d = $n -band 0xFF
    return ("{0}.{1}.{2}.{3}" -f $a, $b, $c, $d)
}

# Разбирает одно значение поля IP: одиночный адрес, диапазон "start-end" или CIDR "a.b.c.d/nn"
function Expand-IpField {
    param([string]$raw, [int]$MaxRangeExpand = 50000)

    $norm = Normalize-NetLine $raw
    if ([string]::IsNullOrWhiteSpace($norm) -or $norm.StartsWith('#')) { return @() }

    if ($norm -match '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') {
        $base = $Matches[1]; $prefix = [int]$Matches[2]
        if (-not (Validate-IPv4 $base)) { return @() }
        if ($prefix -lt 0 -or $prefix -gt 32) { return @() }
        $baseInt = Convert-IpToInt $base
        $hostBits = 32 - $prefix
        $count = [math]::Pow(2, $hostBits)
        if ($count -gt $MaxRangeExpand) { Write-Warning "CIDR $norm пропущен: слишком много адресов ($count)"; return @() }
        $mask = if ($hostBits -eq 32) { 0 } else { (0xFFFFFFFF -shl $hostBits) -band 0xFFFFFFFF }
        $network = $baseInt -band $mask
        # List, а не "массив += элемент": += пересоздаёт весь массив на каждой итерации (O(n^2)),
        # а лимит MaxRangeExpand - до 50000 адресов; на большом CIDR/диапазоне это секунды чистого
        # копирования прямо на UI-потоке (Expand-IpField зовётся из Start-Run и диалога добавления).
        $out = New-Object 'System.Collections.Generic.List[string]'
        for ($i = 0; $i -lt $count; $i++) { [void]$out.Add((Convert-IntToIp ([uint32]($network + $i)))) }
        return $out.ToArray()
    }

    if ($norm -match '^(\d{1,3}(?:\.\d{1,3}){3})-(\d{1,3}(?:\.\d{1,3}){3})$') {
        $s = $Matches[1]; $e = $Matches[2]
        if (-not (Validate-IPv4 $s)) { Write-Warning "Некорректный начальный адрес диапазона: $norm"; return @() }
        if (-not (Validate-IPv4 $e)) { Write-Warning "Некорректный конечный адрес диапазона: $norm"; return @() }
        $sInt = Convert-IpToInt $s; $eInt = Convert-IpToInt $e
        if ($eInt -lt $sInt) { $tmp = $sInt; $sInt = $eInt; $eInt = $tmp }
        $count = $eInt - $sInt + 1
        if ($count -gt $MaxRangeExpand) { Write-Warning "Диапазон $norm пропущен: слишком много адресов ($count)"; return @() }
        # List вместо "+=" - та же причина, что и в ветке CIDR выше (O(n^2) на диапазоне до 50000).
        $out = New-Object 'System.Collections.Generic.List[string]'
        for ($i = $sInt; $i -le $eInt; $i++) { [void]$out.Add((Convert-IntToIp ([uint32]$i))) }
        return $out.ToArray()
    }

    if (Validate-IPv4 $norm) { return @($norm) }

    Write-Warning "Нераспознанная запись адреса: $raw"
    return @()
}

# ---------- Прочие утилиты ----------

function ConvertTo-BashSingleQuoted {
    param([string]$s)
    if ($null -eq $s) { return "" }
    $rep = "'" + '"' + "'" + '"' + "'"
    return $s.Replace("'", $rep)
}

function ConvertTo-LF {
    param([string]$s)
    if ($null -eq $s) { return "" }
    return ($s -replace "`r`n", "`n" -replace "`r", "`n")
}

# ---------- Хранилище настроек в профиле пользователя ----------
# Никаких файлов рядом с exe, которые нужно редактировать руками - всё через GUI.
# %LOCALAPPDATA%\InventoryLinux - не требует прав администратора, не на виду (не рабочий стол).

function Get-AppDataDir {
    $base = [Environment]::GetFolderPath('LocalApplicationData')
    $dir = Join-Path $base 'InventoryLinux'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Get-HostsStorePath {
    param([string]$AppDataDir)
    return (Join-Path $AppDataDir 'hosts.csv')
}

# Список серверов (введённых через GUI) - IP/диапазон/CIDR, Port, User. Хранится в профиле,
# не предназначен для ручного редактирования - управление только через окно программы.
function Load-HostsStore {
    param([string]$AppDataDir)
    $p = Get-HostsStorePath -AppDataDir $AppDataDir
    if (-not (Test-Path $p)) { return @() }
    try {
        $rows = @(Import-Csv -Path $p)
        # Дедуп на случай, если в файл раньше попали повторы (например, одну и ту же пачку
        # добавили дважды) - оставляем первое вхождение каждой уникальной пары IP/Port/User.
        $seen = New-Object System.Collections.Generic.HashSet[string]
        $out = New-Object System.Collections.ArrayList
        foreach ($r in $rows) {
            $key = "{0}|{1}|{2}" -f $r.IP, $r.Port, $r.User
            if ($seen.Add($key)) { [void]$out.Add($r) }
        }
        return @($out)
    } catch { return @() }
}

function Save-HostsStore {
    param([string]$AppDataDir, [array]$Rows)
    $p = Get-HostsStorePath -AppDataDir $AppDataDir
    # try/catch: вызывается прямо из обработчиков грида (CellEndEdit и т.п.) на UI-потоке -
    # ошибка записи (диск/права/антивирус) не должна ронять обработчик события WinForms.
    # -ErrorAction Stop, чтобы ошибки командлетов гарантированно ловились этим catch.
    try {
        if ($Rows.Count -eq 0) {
            "IP,Port,User" | Set-Content -Path $p -Encoding UTF8 -ErrorAction Stop
        } else {
            $Rows | Select-Object IP, Port, User | Export-Csv -Path $p -NoTypeInformation -Encoding UTF8 -ErrorAction Stop
        }
    } catch { }
}

# ---------- Настройки интерфейса (число потоков, таймаут команды, автоочистка отчётов) -
# запоминаются между запусками, если пользователь поменял значение руками, чтобы каждый раз
# не выставлять заново. ----------
function Get-SettingsPath {
    param([string]$AppDataDir)
    return (Join-Path $AppDataDir 'settings.json')
}

function Load-AppSettings {
    param([string]$AppDataDir)
    $p = Get-SettingsPath -AppDataDir $AppDataDir
    # Собираем результат из известных полей по одному (а не целиком заменяем на дефолт при любой
    # проблеме) - так при добавлении новых настроек в будущем старый settings.json не теряет уже
    # сохранённые значения других полей.
    $obj = [pscustomobject]@{ MaxParallel = 10; AutoCleanupReports = $false; CommandTimeoutSec = 30 }
    if (-not (Test-Path $p)) { return $obj }
    try {
        $loaded = Get-Content -Path $p -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($loaded.PSObject.Properties.Name -contains 'MaxParallel' -and [int]$loaded.MaxParallel -ge 1) {
            $obj.MaxParallel = [int]$loaded.MaxParallel
        }
        if ($loaded.PSObject.Properties.Name -contains 'CommandTimeoutSec' -and [int]$loaded.CommandTimeoutSec -ge 1) {
            $obj.CommandTimeoutSec = [int]$loaded.CommandTimeoutSec
        }
        if ($loaded.PSObject.Properties.Name -contains 'AutoCleanupReports') {
            $obj.AutoCleanupReports = [bool]$loaded.AutoCleanupReports
        }
    } catch { }
    return $obj
}

function Save-AppSettings {
    param([string]$AppDataDir, $Settings)
    $p = Get-SettingsPath -AppDataDir $AppDataDir
    try { $Settings | ConvertTo-Json | Set-Content -Path $p -Encoding UTF8 } catch { }
}

# Разворачивает массив строк {IP,Port,User} (уже в памяти, например из грида в GUI) в плоский
# список конкретных целей для сканирования.
function Expand-HostRows {
    param([array]$Rows, [int]$MaxRangeExpand = 50000)
    $targets = New-Object System.Collections.ArrayList
    foreach ($row in $Rows) {
        if (-not $row.IP) { continue }
        $port = if ($row.Port) { [int]$row.Port } else { 22 }
        $user = if ($row.User) { $row.User } else { "root" }
        $ips = Expand-IpField -raw $row.IP -MaxRangeExpand $MaxRangeExpand
        foreach ($ip in $ips) {
            # RowKey (не индекс строки грида!) - стабильный идентификатор, который переживёт
            # перестройку грида при раскрытии/сворачивании других строк-диапазонов ПОКА этот
            # запуск ещё идёт (см. Rebuild-GridWithExpansion в Inventory-Gui.ps1 - Tag-объект,
            # где лежит RowKey, при перестройке сохраняется, а вот индексы строк - нет).
            [void]$targets.Add([pscustomobject]@{ IP = $ip; Port = $port; User = $user; RowKey = $row.RowKey })
        }
    }
    return $targets
}

# ---------- Хранение паролей (DPAPI, привязка к текущей учётке Windows + машине) ----------

function Save-PasswordPool {
    param([string]$CredDir, [string[]]$Passwords)
    if (-not (Test-Path $CredDir)) { New-Item -ItemType Directory -Path $CredDir -Force | Out-Null }
    $secureList = New-Object System.Collections.ArrayList
    foreach ($pwd in $Passwords) { [void]$secureList.Add((ConvertTo-SecureString -String $pwd -AsPlainText -Force)) }
    $poolPath = Join-Path $CredDir "pool.clixml"
    # -ErrorAction Stop: ошибка записи должна дойти до вызывающего кода как исключение (GUI
    # ловит её try/catch и честно сообщает, что пул не сохранён), а не потеряться непойманной.
    $secureList | Export-Clixml -Path $poolPath -ErrorAction Stop
    return $poolPath
}

function Get-PasswordPool {
    param([string]$CredDir)
    $poolPath = Join-Path $CredDir "pool.clixml"
    if (-not (Test-Path $poolPath)) { return @() }
    try {
        $secureList = @(Import-Clixml -Path $poolPath)
        $plain = New-Object System.Collections.ArrayList
        foreach ($sec in $secureList) {
            $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
            [void]$plain.Add([System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr))
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
        return @($plain)
    } catch {
        Write-Warning ("Не удалось прочитать пул паролей: {0}" -f $_.Exception.Message)
        return @()
    }
}

function Get-CredKeyPath {
    param([string]$CredDir, [string]$Ip, [string]$UserName)
    $safeIp = $Ip -replace '[:\\/\*\?"<>\|]', '_'
    $safeUser = $UserName -replace '[:\\/\*\?"<>\|]', '_'
    return (Join-Path $CredDir ("{0}__{1}.key" -f $safeIp, $safeUser))
}

function Save-HostPassword {
    param([string]$CredDir, [string]$Ip, [string]$UserName, [System.Security.SecureString]$SecurePwd)
    if (-not (Test-Path $CredDir)) { New-Item -ItemType Directory -Path $CredDir -Force | Out-Null }
    $path = Get-CredKeyPath -CredDir $CredDir -Ip $Ip -UserName $UserName
    $enc = ConvertFrom-SecureString $SecurePwd
    Set-Content -Path $path -Value $enc -Encoding ASCII
    return $path
}

function Get-HostPassword {
    param([string]$CredDir, [string]$Ip, [string]$UserName)
    $path = Get-CredKeyPath -CredDir $CredDir -Ip $Ip -UserName $UserName
    if (-not (Test-Path $path)) { return $null }
    try {
        $enc = Get-Content -Path $path -Raw
        $sec = ConvertTo-SecureString $enc
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        return $plain
    } catch {
        return $null
    }
}

# ---------- SSH-утилиты ----------

function Test-HostPort($ipAddr, [int]$port, [int]$timeoutSec) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($ipAddr, $port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds($timeoutSec))) { $client.Close(); return $false }
        $client.EndConnect($iar); $client.Close(); return $true
    } catch { return $false }
}

function Invoke-SSHCommandCompat {
    param($Session, [string]$Command, [int]$TimeOut)
    $cmd = Get-Command Invoke-SSHCommand -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Parameters.ContainsKey('SSHSession')) {
        return Invoke-SSHCommand -SSHSession $Session -Command $Command -TimeOut $TimeOut -ErrorAction Stop
    } elseif ($cmd -and $cmd.Parameters.ContainsKey('Session')) {
        return Invoke-SSHCommand -Session $Session -Command $Command -TimeOut $TimeOut -ErrorAction Stop
    } elseif ($cmd -and $cmd.Parameters.ContainsKey('SessionId')) {
        return Invoke-SSHCommand -SessionId $Session.SessionId -Command $Command -TimeOut $TimeOut -ErrorAction Stop
    } else {
        return Invoke-SSHCommand -Index $Session.SessionId -Command $Command -TimeOut $TimeOut -ErrorAction Stop
    }
}

function Remove-SSHSessionCompat {
    param($Session)
    $cmd = Get-Command Remove-SSHSession -ErrorAction SilentlyContinue
    try {
        if ($cmd -and $cmd.Parameters.ContainsKey('SSHSession')) {
            Remove-SSHSession -SSHSession $Session -ErrorAction SilentlyContinue | Out-Null
        } elseif ($cmd -and $cmd.Parameters.ContainsKey('Session')) {
            Remove-SSHSession -Session $Session -ErrorAction SilentlyContinue | Out-Null
        } elseif ($cmd -and $cmd.Parameters.ContainsKey('SessionId')) {
            Remove-SSHSession -SessionId $Session.SessionId -ErrorAction SilentlyContinue | Out-Null
        } else {
            Remove-SSHSession -Index $Session.SessionId -ErrorAction SilentlyContinue | Out-Null
        }
    } catch { }
}

function Try-Connect {
    param([string]$IpAddr, [int]$Port, [string]$UserName, [string]$Pwd, [int]$ConnectTimeoutSec)
    try {
        $sec = ConvertTo-SecureString $Pwd -AsPlainText -Force
        $cred = New-Object System.Management.Automation.PSCredential($UserName, $sec)
        $s = New-SSHSession -ComputerName $IpAddr -Port $Port -Credential $cred -AcceptKey -ConnectionTimeout $ConnectTimeoutSec -ErrorAction Stop
        if ($s -is [System.Array]) { return $s[0] } else { return $s }
    } catch {
        return $null
    } finally {
        $sec = $null; $cred = $null
    }
}

# ---------- Команда для Linux/FreeBSD (детект ОС + пакетный менеджер + список/поиск пакетов) ----------

function Get-LinuxInventoryCommand {
    param([string]$SoftwarePattern = "", [bool]$TestOnly = $false)

    $patEsc = ConvertTo-BashSingleQuoted $SoftwarePattern
    if ($TestOnly) {
        $body = @'
echo "__PING__"
HN="$(hostname 2>/dev/null)"
[ -z "$HN" ] && HN="$(uname -n 2>/dev/null)"
[ -z "$HN" ] && HN="unknown"
echo "__HOST__|$HN"
uname -a || true
'@
    } else {
        $body = @'
get_host() {
  H="$(hostname 2>/dev/null)"
  [ -z "$H" ] && H="$(uname -n 2>/dev/null)"
  [ -z "$H" ] && H="unknown"
  echo "__HOST__|$H"
}
get_os() {
  FILE=""
  [ -r /etc/os-release ] && FILE=/etc/os-release
  [ -z "$FILE" ] && [ -r /usr/lib/os-release ] && FILE=/usr/lib/os-release
  if [ -n "$FILE" ]; then
    . "$FILE"
    ID="${ID:-unknown}"
    VER="${VERSION_ID:-}"
    PRETTY="${PRETTY_NAME:-}"
    # У некоторых дистрибутивов (напр. RED OS) есть отдельное поле EDITION (Certified/Standard
    # и т.п.), которое НЕ входит в PRETTY_NAME - без него сертифицированная и обычная версия
    # выглядят в отчёте одинаково. Дописываем его в название, если оно есть.
    EDITION="${EDITION:-}"
    if [ -n "$EDITION" ]; then PRETTY="$PRETTY [$EDITION]"; fi
    echo "__OS__|$ID|$VER|$PRETTY"
  elif [ -r /etc/oracle-release ]; then
    # Oracle Linux (особенно 5.x/6.x без /etc/os-release) кладёт себя именно сюда - его
    # /etc/redhat-release часто исторически пишет "Red Hat..." для совместимости и не выдаёт
    # Oracle вообще, поэтому проверяем oracle-release ДО общего redhat-release.
    echo "__OS__|ol||$(cat /etc/oracle-release)"
  elif [ -r /etc/altlinux-release ]; then
    # ALT Linux исторически (и часто до сих пор) использует свой отдельный release-файл,
    # аналогично redhat-release/oracle-release.
    echo "__OS__|altlinux||$(cat /etc/altlinux-release)"
  elif [ -r /etc/alpine-release ]; then
    # На случай очень старого Alpine без /etc/os-release - там только голая версия.
    ALV="$(cat /etc/alpine-release)"
    echo "__OS__|alpine|$ALV|Alpine Linux $ALV"
  elif [ -r /etc/SuSE-release ]; then
    # Легаси openSUSE/SLES (современные версии давно на /etc/os-release).
    echo "__OS__|suse||$(head -n 1 /etc/SuSE-release)"
  elif [ -r /etc/redhat-release ]; then
    RHTXT="$(cat /etc/redhat-release)"
    case "$RHTXT" in
      *Oracle*) RHID="ol" ;;
      *CentOS*) RHID="centos" ;;
      *Red\ Hat*) RHID="rhel" ;;
      *) RHID="redhat" ;;
    esac
    echo "__OS__|$RHID||$RHTXT"
  elif [ -r /etc/debian_version ]; then
    echo "__OS__|debian||Debian $(cat /etc/debian_version)"
  elif command -v freebsd-version >/dev/null 2>&1; then
    FBV="$(freebsd-version 2>/dev/null)"
    echo "__OS__|freebsd|$FBV|FreeBSD $FBV"
  elif [ "$(uname -s 2>/dev/null)" = "FreeBSD" ]; then
    echo "__OS__|freebsd|$(uname -r)|FreeBSD $(uname -r)"
  else
    echo "__OS__|unknown|||"
  fi
}
get_pkg_mgr_and_matches() {
  if command -v rpm >/dev/null 2>&1; then
    echo "__MGR__|rpm"
    if [ -n "$PATTERN" ]; then
      rpm -qa --queryformat '%{NAME}|%{VERSION}-%{RELEASE}|%{ARCH}\n' | grep -Ei -- "$PATTERN" | while IFS= read -r ln; do [ -n "$ln" ] && echo "__PKG__|$ln"; done
    else
      rpm -qa --queryformat '%{NAME}|%{VERSION}-%{RELEASE}|%{ARCH}\n' | while IFS= read -r ln; do [ -n "$ln" ] && echo "__PKG__|$ln"; done
    fi
  elif command -v dpkg-query >/dev/null 2>&1; then
    echo "__MGR__|dpkg"
    if [ -n "$PATTERN" ]; then
      dpkg-query -W -f='${Package}|${Version}|${Architecture}\n' | grep -Ei -- "$PATTERN" | while IFS= read -r ln; do [ -n "$ln" ] && echo "__PKG__|$ln"; done
    else
      dpkg-query -W -f='${Package}|${Version}|${Architecture}\n' | while IFS= read -r ln; do [ -n "$ln" ] && echo "__PKG__|$ln"; done
    fi
  elif command -v pacman >/dev/null 2>&1; then
    echo "__MGR__|pacman"
    if [ -n "$PATTERN" ]; then
      pacman -Q | grep -Ei -- "$PATTERN" | while read -r name ver _; do [ -n "$name" ] && echo "__PKG__|$name|$ver|"; done
    else
      pacman -Q | while read -r name ver _; do [ -n "$name" ] && echo "__PKG__|$name|$ver|"; done
    fi
  elif command -v apk >/dev/null 2>&1; then
    echo "__MGR__|apk"
    if [ -n "$PATTERN" ]; then
      apk info -v | grep -Ei -- "$PATTERN" | while IFS= read -r pkg; do ver="${pkg##*-}"; name="${pkg%-${ver}}"; echo "__PKG__|$name|$ver|"; done
    else
      apk info -v | while IFS= read -r pkg; do ver="${pkg##*-}"; name="${pkg%-${ver}}"; echo "__PKG__|$name|$ver|"; done
    fi
  elif command -v pkg >/dev/null 2>&1; then
    echo "__MGR__|pkg"
    if [ -n "$PATTERN" ]; then
      pkg query "%n|%v" 2>/dev/null | grep -Ei -- "$PATTERN" | while IFS= read -r ln; do [ -n "$ln" ] && echo "__PKG__|$ln"; done
    else
      pkg query "%n|%v" 2>/dev/null | while IFS= read -r ln; do [ -n "$ln" ] && echo "__PKG__|$ln"; done
    fi
  else
    echo "__MGR__|unknown"
  fi
}
get_host; get_os; get_pkg_mgr_and_matches || true
'@
    }
    return ConvertTo-LF(("PATTERN='" + $patEsc + "'" + "`n" + $body))
}

# ---------- Runspace pool: параллельный опрос серверов ----------
# Воркер получает исходный текст Common.ps1 (а не путь к файлу!) и сам дот-сорсит его через
# scriptblock - так это работает и в деве, и в собранном exe, где отдельного файла Common.ps1
# рядом нет (он вклеен внутрь exe). Никаких файлов на диске воркеру не нужно.

function New-InventoryScanJob {
    param(
        [array]$Targets,
        [string]$CommonSourceText,
        [int]$ConnectTimeoutSec = 5,
        [int]$CommandTimeoutSec = 30,
        [bool]$SkipPortCheck = $false,
        [bool]$TestOnly = $false,
        [string]$LinuxCommand,
        [string]$CredDir,
        [string]$CacheDir,
        [string[]]$PoolPasswords,
        [int]$MaxParallel = 10
    )

    $workerScriptBlock = {
        param($CommonSourceText, $t, $ConnectTimeoutSec, $CommandTimeoutSec, $SkipPortCheck, $TestOnly, $LinuxCommand, $CredDir, $cacheDir, $poolPasswords)

        . ([scriptblock]::Create($CommonSourceText))

        $ipAddr = $t.IP
        $port = if ($t.Port) { [int]$t.Port } else { 22 }
        $userName = $t.User
        $rowKey = $t.RowKey

        $logEntries = New-Object System.Collections.ArrayList
        $rows = New-Object System.Collections.ArrayList
        function LLog($lvl, $m) { [void]$logEntries.Add([pscustomobject]@{ Level = $lvl; Message = $m }) }
        function Finish { return [pscustomobject]@{ IP = $ipAddr; RowKey = $rowKey; Rows = @($rows); LogEntries = @($logEntries) } }

        if (-not $SkipPortCheck) {
            $open = Test-HostPort -ipAddr $ipAddr -port $port -timeoutSec $ConnectTimeoutSec
            if (-not $open) {
                LLog "WARN" ("{0}:{1} - порт закрыт/недоступен" -f $ipAddr, $port)
                [void]$rows.Add([pscustomobject]@{ IP = $ipAddr; Status = 'NoSSH'; User = $userName; Host=''; OS=''; OSId=''; PkgManager=''; Package=''; Version=''; Arch=''; Note='Порт не доступен' })
                return (Finish)
            }
        }

        $cachedPwd = Get-HostPassword -CredDir $cacheDir -Ip $ipAddr -UserName $userName
        if ($poolPasswords.Count -eq 0 -and -not $cachedPwd) {
            LLog "WARN" ("{0}@{1} - нет пароля (пул пуст, кэша нет)" -f $userName, $ipAddr)
            [void]$rows.Add([pscustomobject]@{ IP = $ipAddr; Status = 'NoCredentials'; User=$userName; Host=''; OS=''; OSId=''; PkgManager=''; Package=''; Version=''; Arch=''; Note='Нет сохранённого пароля' })
            return (Finish)
        }

        $session = $null; $usedPwd = $null
        if ($cachedPwd) {
            $session = Try-Connect -IpAddr $ipAddr -Port $port -UserName $userName -Pwd $cachedPwd -ConnectTimeoutSec $ConnectTimeoutSec
            if ($session) { $usedPwd = $cachedPwd }
        }
        if (-not $session -and $poolPasswords.Count -gt 0) {
            foreach ($pwd in $poolPasswords) {
                $session = Try-Connect -IpAddr $ipAddr -Port $port -UserName $userName -Pwd $pwd -ConnectTimeoutSec $ConnectTimeoutSec
                if ($session) { $usedPwd = $pwd; break }
                Start-Sleep -Milliseconds (Get-Random -Minimum 50 -Maximum 200)
            }
        }
        if (-not $session) {
            LLog "WARN" ("{0}@{1} - не удалось подобрать пароль" -f $userName, $ipAddr)
            [void]$rows.Add([pscustomobject]@{ IP = $ipAddr; Status = 'AuthFailed'; User=$userName; Host=''; OS=''; OSId=''; PkgManager=''; Package=''; Version=''; Arch=''; Note='Не удалось аутентифицироваться' })
            return (Finish)
        }

        try {
            $secToCache = ConvertTo-SecureString $usedPwd -AsPlainText -Force
            Save-HostPassword -CredDir $cacheDir -Ip $ipAddr -UserName $userName -SecurePwd $secToCache | Out-Null
        } catch {}
        $usedPwd = $null; $cachedPwd = $null

        try {
            $res = Invoke-SSHCommandCompat -Session $session -Command $LinuxCommand -TimeOut $CommandTimeoutSec
            $outLines = @()
            if ($res -and ($res.PSObject.Properties.Name -contains 'Output') -and $res.Output) { $outLines = $res.Output }

            if ($TestOnly) {
                # Тест не определяет ОС (нет детекта пакетного менеджера) - только доступность
                # SSH + краткий баннер uname + имя хоста. OS/OSId оставляем пустыми: колонка "ОС"
                # в гриде для теста не заполняется (это не настоящая ОС), а баннер и hostname
                # показываем в логе - так видно реальный результат по каждому хосту.
                $hostName = ''
                $unameLines = New-Object System.Collections.ArrayList
                foreach ($ln in $outLines) {
                    if ($ln -like '__HOST__|*') { $p = $ln -split '\|', 2; if ($p.Count -ge 2) { $hostName = $p[1] } }
                    elseif ($ln -eq '__PING__') { continue }
                    else { [void]$unameLines.Add($ln) }
                }
                $preview = ($unameLines | Select-Object -First 2) -join " | "
                if (-not $preview) { $preview = "(нет вывода)" }
                LLog "INFO" ("{0} ({1}) - связь есть: {2}" -f $ipAddr, $(if ($hostName) { $hostName } else { '?' }), $preview)
                [void]$rows.Add([pscustomobject]@{ IP=$ipAddr; Status='OK'; User=$userName; Host=$hostName; OS=''; OSId=''; PkgManager=''; Package=$preview; Version=''; Arch=''; Note='TestOnly' })
            } else {
                # $pkgs - List, а не "массив += элемент": пакетов на хосте тысячи, += пересоздаёт
                # весь массив на каждый пакет (O(n^2)) - лишние секунды на КАЖДЫЙ сканируемый хост
                # внутри воркера (та же квадратичная деградация, что устранена в таймере GUI у $tag.Results).
                $hostName=''; $os=''; $osId=''; $mgr=''
                $pkgs = New-Object 'System.Collections.Generic.List[object]'
                foreach ($ln in $outLines) {
                    if ($ln -like '__HOST__|*') { $p = $ln -split '\|', 2; if ($p.Count -ge 2) { $hostName=$p[1] } }
                    elseif ($ln -like '__OS__|*') { $p = $ln -split '\|', 4; if ($p.Count -ge 4) { $osId=$p[1]; $os=$p[3] } }
                    elseif ($ln -like '__MGR__|*') { $p = $ln -split '\|'; if ($p.Count -ge 2) { $mgr=$p[1] } }
                    elseif ($ln -like '__PKG__|*') { $p = $ln -split '\|'; if ($p.Count -ge 3) { [void]$pkgs.Add([pscustomobject]@{ Name=$p[1]; Version=$p[2]; Arch=$(if ($p.Count -ge 4) { $p[3] } else { '' }) }) } }
                }
                if ([string]::IsNullOrWhiteSpace($osId)) { $osId = "unknown" }
                if ($pkgs.Count -eq 0) {
                    LLog "INFO" ("{0} ({1}) - пакетов не найдено ({2})" -f $ipAddr, $hostName, $os)
                    [void]$rows.Add([pscustomobject]@{ IP=$ipAddr; Status='OK'; User=$userName; Host=$hostName; OS=$os; OSId=$osId; PkgManager=$mgr; Package='(не найдено)'; Version=''; Arch=''; Note='' })
                } else {
                    foreach ($pkg in $pkgs) {
                        [void]$rows.Add([pscustomobject]@{ IP=$ipAddr; Status='OK'; User=$userName; Host=$hostName; OS=$os; OSId=$osId; PkgManager=$mgr; Package=$pkg.Name; Version=$pkg.Version; Arch=$pkg.Arch; Note='' })
                    }
                    LLog "INFO" ("{0} ({1}) - {2} пакетов, {3}" -f $ipAddr, $hostName, $pkgs.Count, $os)
                }
            }
        } catch {
            LLog "ERR" ("{0} - ошибка выполнения команды: {1}" -f $ipAddr, $_.Exception.Message)
            [void]$rows.Add([pscustomobject]@{ IP=$ipAddr; Status='CmdError'; User=$userName; Host=''; OS=''; OSId=''; PkgManager=''; Package=''; Version=''; Arch=''; Note=$_.Exception.Message })
        } finally {
            if ($session) { Remove-SSHSessionCompat -Session $session }
        }

        return (Finish)
    }

    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    try { $iss.ImportPSModule(@('Posh-SSH')) | Out-Null } catch { }
    $rsPool = [runspacefactory]::CreateRunspacePool(1, [Math]::Max(1, $MaxParallel), $iss, $Host)
    $rsPool.Open()

    # Раньше все цели сразу отправлялись в пул через BeginInvoke() - это не оставляло точки,
    # в которой можно было бы "приостановить" ещё не начатую работу: пул сам разбирал очередь
    # рансспейсов, а PowerShell-обёртки уже считались запущенными. Теперь цели складываются в
    # очередь Pending, а в активную работу (Jobs) переводятся порциями по MaxParallel через
    # Start-PendingInventoryJobs - её же вызывает таймер GUI на каждом тике. Пауза - это просто
    # $JobState.Paused = $true (тик перестаёт добавлять новые задачи, уже запущенные - доработают).
    $pending = New-Object System.Collections.Generic.Queue[object]
    foreach ($t in $Targets) { $pending.Enqueue($t) }

    $jobState = [pscustomobject]@{
        Pool              = $rsPool
        Jobs              = (New-Object System.Collections.ArrayList)
        Pending           = $pending
        Total             = $Targets.Count
        Paused            = $false
        Stopped           = $false
        MaxParallel       = [Math]::Max(1, $MaxParallel)
        WorkerScriptBlock = $workerScriptBlock
        CommonSourceText  = $CommonSourceText
        ConnectTimeoutSec = $ConnectTimeoutSec
        CommandTimeoutSec = $CommandTimeoutSec
        SkipPortCheck     = $SkipPortCheck
        TestOnly          = $TestOnly
        LinuxCommand      = $LinuxCommand
        CredDir           = $CredDir
        CacheDir          = $CacheDir
        PoolPasswords     = $PoolPasswords
    }

    Start-PendingInventoryJobs -JobState $jobState
    return $jobState
}

# Догружает активные задачи (Jobs) из очереди Pending до уровня MaxParallel. Ничего не делает,
# если сканирование на паузе или остановлено. Вызывается и сразу после создания джоба, и на
# каждом тике таймера GUI (после того как Receive-InventoryScanJobs заберёт завершившиеся) -
# так пул всегда доукомплектован, а пауза/стоп просто перестают его пополнять.
function Start-PendingInventoryJobs {
    param($JobState)
    if ($JobState.Paused -or $JobState.Stopped) { return }
    while ($JobState.Jobs.Count -lt $JobState.MaxParallel -and $JobState.Pending.Count -gt 0) {
        $t = $JobState.Pending.Dequeue()
        $ps = [powershell]::Create()
        $ps.RunspacePool = $JobState.Pool
        [void]$ps.AddScript($JobState.WorkerScriptBlock).
            AddArgument($JobState.CommonSourceText).
            AddArgument($t).
            AddArgument($JobState.ConnectTimeoutSec).
            AddArgument($JobState.CommandTimeoutSec).
            AddArgument($JobState.SkipPortCheck).
            AddArgument($JobState.TestOnly).
            AddArgument($JobState.LinuxCommand).
            AddArgument($JobState.CredDir).
            AddArgument($JobState.CacheDir).
            AddArgument($JobState.PoolPasswords)
        $handle = $ps.BeginInvoke()
        [void]$JobState.Jobs.Add([pscustomobject]@{ PS = $ps; Handle = $handle; IP = $t.IP; RowKey = $t.RowKey })
    }
}

# Полная остановка: чистит очередь ожидания (эти цели вообще не будут запущены) и прерывает
# уже запущенные PowerShell-обёртки. Runspace pool закрывается отдельно, как и раньше, через
# Close-InventoryScanJob - после Stop-InventoryScanJob в Jobs ничего не остаётся, так что таймер
# GUI сразу увидит "Jobs.Count -eq 0 -and Pending.Count -eq 0" и завершит прогон.
#
# ВАЖНО (история бага): [powershell]::Stop() - блокирующий вызов, ждёт, пока пайплайн реально
# остановится, поэтому раньше саму остановку уводили в фон через
# [System.Threading.ThreadPool]::QueueUserWorkItem({ ... $j.PS.Stop() ... }) - клик по кнопке
# "Стоп" возвращал управление сразу. НО это привело к реальному падению всего процесса: любой
# PowerShell-скриптблок, переданный как WaitCallback в ThreadPool.QueueUserWorkItem, выполняется
# на "чужом" потоке из пула потоков .NET, у которого нет контекста PowerShell в TLS - вход в
# такой скриптблок (ещё ДО вызова .Stop() внутри него) может упасть с
# System.Management.Automation.PSInvalidOperationException в ScriptBlock.GetContextFromTLS(),
# необработанная ошибка на потоке из пула валит ВЕСЬ процесс (подтверждено в отчёте Windows
# Error Reporting - InventoryLinux.exe упал именно так после ночи с активным сканом, стек:
# ScriptBlock.InvokeAsDelegateHelper -> ThreadPoolWorkQueue.Dispatch). Баг не проявлялся сразу
# при разработке, потому что ThreadPool переиспользует потоки, и иногда попадался поток, уже
# однажды использованный движком PowerShell (тогда контекст в TLS случайно был) - отсюда и
# нерегулярность.
#
# Правильное решение - BeginStop(AsyncCallback, Object): официальный асинхронный метод самого
# SDK PowerShell у класса [powershell]. Это обычный скомпилированный .NET-метод, а не
# скриптблок - вызывается прямо с UI-потока, возвращается мгновенно (не блокирует), и ничего не
# "выполняет как PowerShell-код" на чужом потоке - саму остановку делает внутренний код движка.
function Stop-InventoryScanJob {
    param($JobState)
    $JobState.Stopped = $true
    $JobState.Pending.Clear()
    foreach ($j in @($JobState.Jobs)) {
        try { $j.PS.BeginStop($null, $null) | Out-Null } catch { }
    }
    $JobState.Jobs.Clear()
    # Явный Dispose() тут намеренно не делаем - BeginStop асинхронный, пайплайн может физически
    # ещё не остановиться, а звать Dispose()/EndStop() из скриптблока на чужом потоке - та же
    # ловушка, что и была. Объекты [powershell] сами приберутся сборщиком мусора (у класса есть
    # финализатор) - за сеанс это единицы объектов, не критично, а при закрытии окна процесс и
    # так завершается принудительно (см. Environment.Exit в конце Inventory-Gui.ps1).
}

# Однократный неблокирующий "проход" - забирает результаты завершившихся задач (для вызова из таймера GUI).
function Receive-InventoryScanJobs {
    param($JobState)
    $completed = New-Object System.Collections.ArrayList
    for ($i = $JobState.Jobs.Count - 1; $i -ge 0; $i--) {
        $job = $JobState.Jobs[$i]
        if ($job.Handle.IsCompleted) {
            $rowsOut = New-Object System.Collections.ArrayList
            $logsOut = New-Object System.Collections.ArrayList
            # RowKey берём с самого job (проставлен при диспетчеризации) - так он есть даже если
            # EndInvoke упал раньше, чем дошло до Finish() внутри воркера.
            $rowKey = $job.RowKey
            try {
                $result = $job.PS.EndInvoke($job.Handle)
                foreach ($r in $result) {
                    foreach ($row in $r.Rows) { [void]$rowsOut.Add($row) }
                    foreach ($le in $r.LogEntries) { [void]$logsOut.Add($le) }
                }
                if ($job.PS.HadErrors) {
                    foreach ($e in $job.PS.Streams.Error) { [void]$logsOut.Add([pscustomobject]@{ Level='ERR'; Message = ("{0}: {1}" -f $job.IP, $e.ToString()) }) }
                    if ($rowsOut.Count -eq 0) { [void]$rowsOut.Add([pscustomobject]@{ IP=$job.IP; Status='CmdError'; User=''; OS=''; OSId=''; PkgManager=''; Package=''; Version=''; Arch=''; Note='Ошибка в потоке (см. лог)' }) }
                }
            } catch {
                [void]$logsOut.Add([pscustomobject]@{ Level='ERR'; Message = ("{0}: {1}" -f $job.IP, $_.Exception.Message) })
                [void]$rowsOut.Add([pscustomobject]@{ IP=$job.IP; Status='CmdError'; User=''; OS=''; OSId=''; PkgManager=''; Package=''; Version=''; Arch=''; Note=$_.Exception.Message })
            } finally {
                $job.PS.Dispose()
            }
            [void]$completed.Add([pscustomobject]@{ IP = $job.IP; RowKey = $rowKey; Rows = @($rowsOut); LogEntries = @($logsOut) })
            $JobState.Jobs.RemoveAt($i)
        }
    }
    # Догружаем новые задачи из очереди (если не на паузе/не остановлено) - освободившиеся после
    # RemoveAt() выше слоты сразу занимает следующая цель из Pending.
    Start-PendingInventoryJobs -JobState $JobState
    return @($completed)
}

# Как и Stop-InventoryScanJob - Pool.Close() тоже блокирующий (ждёт освобождения раннспейсов).
# По той же причине (см. подробный комментарий в Stop-InventoryScanJob про
# PSInvalidOperationException/ScriptBlock.GetContextFromTLS от ThreadPool.QueueUserWorkItem
# со скриптблоком) закрываем пул через официальный асинхронный метод BeginClose, а не через
# скриптблок на чужом потоке.
function Close-InventoryScanJob {
    param($JobState)
    try { $JobState.Pool.BeginClose($null, $null) | Out-Null } catch { }
    # Dispose() пула так же намеренно не форсируем сразу - см. комментарий в Stop-InventoryScanJob.
}
