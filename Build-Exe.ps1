<#
Build-Exe.ps1
Собирает Inventory-Gui.ps1 + Common.ps1 в один InventoryLinux.exe (через модуль ps2exe).
Это GUI-программа: exe при запуске сразу открывает окно, без параметров командной строки.

Запускать ОДИН РАЗ у себя (на любой Windows-машине с PowerShell 5.1 и интернетом), не на сервере
заказчика. На сервер заказчика переносится только сам InventoryLinux.exe - список серверов,
пароли и кэш подключений программа хранит в профиле пользователя (%LOCALAPPDATA%\InventoryLinux),
никаких дополнительных файлов рядом с exe не требуется.

Common.ps1 нужен воркерам runspace pool (параллельный опрос серверов) - т.к. отдельного файла
Common.ps1 у заказчика не будет (только exe), его содержимое встраивается в exe как строка
(закодированная в Base64, чтобы избежать проблем с кавычками/here-string внутри Common.ps1)
и на старте exe кладётся в $script:CommonSourceText - Inventory-Gui.ps1 и все воркеры
дот-сорсят функции именно из этой строки, а не из файла на диске.
#>

[CmdletBinding()]
param(
    [string]$OutDir
)

# $PSScriptRoot в default-значении параметра в Windows PowerShell 5.1 иногда пуст (это его
# особенность именно в блоке param()) - поэтому подставляем в теле скрипта, где он всегда корректен.
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = $PSScriptRoot }
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = (Get-Location).Path }

if (-not (Get-Module -ListAvailable -Name ps2exe)) {
    Write-Host "Устанавливаю модуль ps2exe (нужен интернет)..."
    Install-Module -Name ps2exe -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
}
Import-Module ps2exe -ErrorAction Stop

$commonPath = Join-Path $PSScriptRoot "Common.ps1"
if (-not (Test-Path $commonPath)) { throw "Не найден $commonPath" }
$commonContent = Get-Content -Path $commonPath -Raw

$srcPath = Join-Path $PSScriptRoot "Inventory-Gui.ps1"
if (-not (Test-Path $srcPath)) { throw "Не найден $srcPath" }
$srcContent = Get-Content -Path $srcPath -Raw

# Common.ps1 сам содержит here-string блоки (@' ... '@ для bash-команд) - если вклеить его текст
# как есть внутрь ещё одного @' ... '@ в этом файле, вложенные '@ преждевременно оборвут внешний
# here-string и всё сломается. Поэтому кодируем в Base64 - так содержимое Common.ps1 (любые
# кавычки, here-string, юникод) переносится безопасно, без вложенных конфликтов.
$commonBytes = [System.Text.Encoding]::UTF8.GetBytes($commonContent)
$commonB64 = [System.Convert]::ToBase64String($commonBytes)
$embedBlock = "`$script:CommonSourceText = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('$commonB64'))`r`n"

$merged = $embedBlock + $srcContent
$tempMerged = Join-Path $env:TEMP ("InventoryLinux-merged-{0}.ps1" -f (Get-Date -Format "yyyyMMddHHmmss"))
Set-Content -Path $tempMerged -Value $merged -Encoding UTF8

$outExe = Join-Path $OutDir "InventoryLinux.exe"
$iconPath = Join-Path $PSScriptRoot "InventoryLinux.ico"
if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) { $iconPath = Join-Path $OutDir "InventoryLinux.ico" }

Write-Host "Компилирую Inventory-Gui.ps1 -> $outExe"
# -STA обязателен для WinForms. -noConsole прячет консольное окно позади формы (обычное GUI-приложение).
if (Test-Path $iconPath) {
    Invoke-ps2exe -inputFile $tempMerged -outputFile $outExe -iconFile $iconPath -STA -noConsole -title "InventoryLinux" -requireAdmin:$false
} else {
    Write-Warning "Иконка $iconPath не найдена - соберу без неё."
    Invoke-ps2exe -inputFile $tempMerged -outputFile $outExe -STA -noConsole -title "InventoryLinux" -requireAdmin:$false
}

Remove-Item $tempMerged -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "Готово: $outExe"
Write-Host ""
Write-Host "На сервер заказчика переносится только этот один файл: InventoryLinux.exe."
Write-Host "Запуск - просто дважды кликнуть по exe, откроется окно. Никаких параметров и файлов рядом не нужно."
