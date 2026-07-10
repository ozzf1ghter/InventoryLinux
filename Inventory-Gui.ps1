<#
Inventory-Gui.ps1
Инвентаризация пакетов на Linux/FreeBSD-серверах по SSH - графический интерфейс.
Запуск exe сразу открывает окно, никаких параметров командной строки не нужно.

Список серверов, пароли и кэш успешных подключений хранятся в профиле пользователя
(%LOCALAPPDATA%\InventoryLinux) - рядом с exe никаких файлов для ручного редактирования нет,
всё управление (добавление/удаление серверов, ввод паролей, тест соединения, сканирование) -
через окно программы.

Совместимость: Windows PowerShell 5.1, Windows Server 2008 R2 (нужен WMF 5.1).
#>

# Без param()/CmdletBinding нарочно: после вклейки Common.ps1 (см. Build-Exe.ps1) перед этим местом
# оказывается обычное присваивание $script:CommonSourceText = ... - а param() обязан быть самым
# первым выражением в скрипте, иначе PowerShell перестаёт его распознавать. Плюс параметры командной
# строки тут и не нужны - GUI работает без них, значение вычисляется прямо здесь.

# Замер времени старта по контрольным точкам (секундомер + [INFO]-строка в логе) удалён по
# просьбе пользователя - диагностика отработала, вопрос с задержкой окна закрыт.
$BaseDir = $null
if ($PSScriptRoot) { $BaseDir = $PSScriptRoot }
elseif ($MyInvocation.MyCommand.Path) { $BaseDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
else { $BaseDir = Split-Path -Parent ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) }

# ---------- Common.ps1: в деве - файл рядом, в собранном exe - $script:CommonSourceText уже
# вклеен как строка выше этого места самим Build-Exe.ps1 ----------
if (-not (Get-Variable -Name CommonSourceText -Scope Script -ErrorAction SilentlyContinue)) {
    $script:CommonSourceText = Get-Content -Path (Join-Path $BaseDir "Common.ps1") -Raw
}
. ([scriptblock]::Create($script:CommonSourceText))

# Без манифеста с DPI-awareness Windows считает classic WinForms-приложение "DPI-unaware" и
# растягивает уже отрисованную картинку побитово при масштабе экрана >100% (125%/150% - обычное
# дело на ноутбуках) - отсюда смазанные/задвоенные/прерывающиеся тонкие линии у рамок и подписей,
# которые не лечатся сменой стиля рамки конкретного контрола. SetProcessDPIAware переключает
# процесс в system-DPI-aware режим - Windows рисует элементы нативно в реальном масштабе вместо
# растяжки картинки. ВАЖНО: вызывать нужно ДО EnableVisualStyles()/любых Add-Type для
# WinForms - раньше вызов стоял ПОСЛЕ них, а к этому моменту подсистема темизации уже могла
# зафиксировать режим DPI-виртуализации для процесса, и часть артефактов оставалась даже с этим
# вызовом. Работает начиная с Vista, годится и для .NET Framework/WMF 5.1 (SetHighDpiMode эту
# версию рантайма не поддерживает вообще - тот API появился только в .NET Core 3+).
# Оба Win32-вызова (DPI + перекраска ProgressBar) объявлены ОДНИМ Add-Type - каждый отдельный
# Add-Type с -MemberDefinition компилирует C# на лету через csc.exe, и это заметно небыстро
# (примерно по полсекунды-секунде на вызов). Раньше это было два отдельных Add-Type (один тут,
# второй позже у ProgressBar) - отсюда и подтормаживающий старт exe после добавления перекраски
# прогресс-бара. Один Add-Type с двумя методами компилируется один раз.
try {
    Add-Type -Name NativeMethods -Namespace InventoryLinuxWin32 -MemberDefinition @"
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool SetProcessDPIAware();
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern System.IntPtr SendMessage(System.IntPtr hWnd, int Msg, System.IntPtr wParam, int lParam);
"@ -ErrorAction Stop
    [void][InventoryLinuxWin32.NativeMethods]::SetProcessDPIAware()
} catch { }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# DoubleBuffered у Control - защищённое свойство, обычным присваиванием недоступно, только через
# рефлексию. Без него составная перерисовка (наша рамка/шапка в Paint + дочерние контролы поверх
# неё) может пройти в два отдельных прохода GDI - и между ними на экране на мгновение остаются
# не полностью стёртые старые пиксели: визуально это читается как "полоса", которая к тому же
# может быть прерывистой (перерисовалась только часть строки экрана) - именно так и описывалась
# полоса между подписью "Поиск пакета..." и полем ввода. Включаем двойную буферизацию на форме и
# на всех самодельных панелях-секциях - весь составной кадр собирается в памяти и выводится на
# экран одним куском, без промежуточных полу-стёртых состояний.
function Enable-DoubleBuffer {
    param($Control)
    try {
        $prop = $Control.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance, NonPublic')
        if ($prop) { $prop.SetValue($Control, $true, $null) }
    } catch { }
}

# ---------- Каталоги/пути (профиль пользователя - не рядом с exe) ----------
$script:AppDataDir = Get-AppDataDir
$script:CredDir = Join-Path $script:AppDataDir "creds"
$script:CacheDir = Join-Path $script:CredDir "cache"
# Отчёты - в фиксированную папку в "Документах", а не рядом с exe: если exe лежит на рабочем
# столе (частый случай - просто скопировали и запустили), отчёты не должны сыпаться туда же.
$script:ReportsDir = Join-Path ([Environment]::GetFolderPath('MyDocuments')) "InventoryLinux"
# -ErrorAction SilentlyContinue: если "Документы" перенаправлены на недоступный сетевой ресурс,
# ошибка создания папки на старте не нужна (в noConsole-exe ps2exe показывает поток ошибок
# всплывающими окнами) - недоступность папки отчётов обрабатывается в Save-ScanReports.
if (-not (Test-Path $script:ReportsDir)) { New-Item -ItemType Directory -Path $script:ReportsDir -Force -ErrorAction SilentlyContinue | Out-Null }
$script:LastReportsDir = $script:ReportsDir
$script:AppSettings = Load-AppSettings -AppDataDir $script:AppDataDir

# Проверка/установка Posh-SSH ПЕРЕЕХАЛА в Ensure-PoshSSH (см. ниже) и вызывается лениво -
# прямо перед первым запуском теста/скана, а не безусловно на каждом старте программы. Раньше
# тут при каждом запуске (даже если пользователь просто открыл окно добавить сервер в список)
# выполнялись Get-Module -ListAvailable (полное сканирование PSModulePath + разбор манифеста) и
# Import-Module Posh-SSH (загрузка самого модуля и его .NET-сборок) - это и была основная причина
# заметной задержки перед появлением окна. Сами воркеры runspace pool при сканировании грузят
# Posh-SSH в СВОИ runspace'ы независимо (см. $iss.ImportPSModule в Common.ps1) - импорт в основном
# потоке им не нужен, тут он вообще не использовался напрямую.
function Ensure-PoshSSH {
    # Test-Path по PSModulePath - быстрая файловая проверка, без разбора манифеста модуля (в
    # отличие от Get-Module -ListAvailable, которая эту проверку и делала на каждом старте).
    foreach ($base in ($env:PSModulePath -split ';')) {
        if ([string]::IsNullOrWhiteSpace($base)) { continue }
        if (Test-Path (Join-Path $base 'Posh-SSH')) { return $true }
    }
    try {
        Install-Module -Name Posh-SSH -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

# ========================================================================================
# Форма
# ========================================================================================

$form = New-Object System.Windows.Forms.Form
$form.Text = "InventoryLinux - инвентаризация Linux-серверов по SSH"
$form.Size = New-Object System.Drawing.Size(1120, 720)
# Стартовое значение минимума. ФИНАЛЬНАЯ минимальная ширина пересчитывается один раз в
# Add_Shown (см. блок рядом с Update-GridBounds ниже) от ИЗМЕРЕННОГО содержимого верхних
# секций плюс реальная ширина рамки окна ($form.Width - $form.ClientSize.Width - она зависит
# от версии Windows/DPI и до создания окна неизвестна). Захардкоженного 1100 на обычной рамке
# чуть-чуть не хватало: клиентская ширина выходила ~1084 при необходимых ~1094
# (8 + 570 + 8 + 500 + 8), и "Сканирование" на минимальной ширине обрезалась справа на пару
# пикселей.
$form.MinimumSize = New-Object System.Drawing.Size(1100, 580)
$form.StartPosition = "CenterScreen"
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9)
$form.BackColor = [System.Drawing.Color]::FromArgb(245, 246, 248)
# Все координаты/размеры контролов в этом файле заданы вручную в пикселях (никакого дизайнера
# форм тут нет) - автомасштабирование формы по шрифту (AutoScaleMode по умолчанию = Font) на
# каждое изменение Font/DPI пересчитывает Location/Size у ВСЕХ дочерних контролов через отдельные
# коэффициенты масштаба с округлением - у соседних контролов (рамка панели и залитая плашка
# заголовка "Сканирование"/"Серверы", рисуемые двумя разными объектами) округление могло разойтись
# на 1px и дать паразитную горизонтальную полосу на стыке. AutoScaleMode=None отключает эту
# пересборку - размеры остаются ровно такими, какие заданы в коде.
$form.AutoScaleMode = "None"
Enable-DoubleBuffer $form

$accentColor = [System.Drawing.Color]::FromArgb(28, 58, 92)
# Общая палитра нейтральных цветов - рамки/приглушённый текст нужны в нескольких не связанных
# друг с другом местах (секции, поля, кнопки, плейсхолдер, пустые состояния грида/лога). Раньше
# один и тот же смысл ("рамка панели", "приглушённый текст") был раскидан по коду как отдельные
# литералы FromArgb с чуть разными числами (150/150/150, 165/170/178, 170/175/182 для одного и
# того же "блёклого текста") - визуально почти неотличимо, но при попытке один раз поменять оттенок
# пришлось бы искать по всему файлу и легко забыть какое-то место. Держим их тут одним источником.
$panelBorderColor = [System.Drawing.Color]::FromArgb(190, 196, 204)
$fieldBorderColor = [System.Drawing.Color]::FromArgb(140, 140, 140)
$mutedTextColor = [System.Drawing.Color]::FromArgb(150, 150, 150)
# Цвета заливки кнопок по смыслу (жёлтый - тест, зелёный - позитивное действие, красный -
# стоп/опасное, янтарный - пауза) - раньше эти же FromArgb-литералы были продублированы по 2-3
# раза (главное окно + кнопки OK в диалогах добавления/паролей/удаления отчётов), ровно так же,
# как когда-то рамки/блёклый текст до выноса их в палитру выше. Семантику цвета сохранять.
$btnTestBackColor = [System.Drawing.Color]::FromArgb(255, 244, 200)
$btnPositiveBackColor = [System.Drawing.Color]::FromArgb(210, 240, 210)
$btnDangerBackColor = [System.Drawing.Color]::FromArgb(250, 205, 205)
$btnPauseBackColor = [System.Drawing.Color]::FromArgb(255, 236, 179)

# ---------- Заголовок ----------
$headerPanel = New-Object System.Windows.Forms.Panel
$headerPanel.Dock = "Top"
$headerPanel.Height = 40
$headerPanel.BackColor = $accentColor

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = "  InventoryLinux - инвентаризация пакетов по SSH"
$lblTitle.ForeColor = [System.Drawing.Color]::White
$lblTitle.Font = New-Object System.Drawing.Font("Segoe UI", 11, [System.Drawing.FontStyle]::Bold)
$lblTitle.Dock = "Fill"
$lblTitle.TextAlign = "MiddleLeft"
$headerPanel.Controls.Add($lblTitle)

# ---------- Верхняя панель: две группы - "Серверы" и "Сканирование" ----------
$topPanel = New-Object System.Windows.Forms.Panel
$topPanel.Dock = "Top"
# Реальная высота выставляется ниже, после того как посчитана высота содержимого секций
# "Серверы"/"Сканирование" (см. $sectionHeight) - без лишнего пустого места внизу панелей.
$topPanel.Height = 100
$topPanel.Padding = New-Object System.Windows.Forms.Padding(8, 6, 8, 4)
Enable-DoubleBuffer $topPanel

# GroupBox в своё время заменили на Panel с BorderStyle=FixedSingle + отдельный Label-заголовок,
# докнутый сверху (Dock=Top) поверх залитой плашки - рамка и плашка при этом рисовались ДВУМЯ
# независимыми контролами, каждый в своём вызове отрисовки. На стыке этих двух независимо
# нарисованных областей (особенно при масштабе экрана >100%, где округление координат у разных
# контролов могло разойтись на 1px) появлялась паразитная горизонтальная полоса - ни смена стиля
# рамки полей, ни SetProcessDPIAware, ни сама замена GroupBox->Panel её до конца не убирали,
# потому что дело было не в конкретном контроле, а в самом факте стыка. New-SectionBox рисует
# рамку, плашку заголовка И текст заголовка ЗА ОДИН Paint-проход одного контрола (см. ниже) -
# стыка между отдельно нарисованными областями просто больше не существует физически.
function New-SectionBox {
    param(
        [string]$Title,
        [System.Drawing.Point]$Location,
        [System.Drawing.Size]$Size
    )
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = $Location
    $p.Size = $Size
    $p.BorderStyle = "None"
    $p.BackColor = [System.Drawing.Color]::White
    Enable-DoubleBuffer $p

    $headerHeight = 20
    $borderColor = $panelBorderColor
    $headerColor = [System.Drawing.Color]::FromArgb(238, 241, 246)
    $titleColor = $accentColor
    $titleFont = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
    $titleText = $Title

    $p.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $w = $s.ClientSize.Width
        $h = $s.ClientSize.Height
        $headerRect = New-Object System.Drawing.Rectangle(1, 1, ($w - 2), ($headerHeight - 1))
        $hb = New-Object System.Drawing.SolidBrush($headerColor)
        $g.FillRectangle($hb, $headerRect)
        $hb.Dispose()
        $tb = New-Object System.Drawing.SolidBrush($titleColor)
        $g.DrawString($titleText, $titleFont, $tb, 8, 3)
        $tb.Dispose()
        $pen = New-Object System.Drawing.Pen($borderColor)
        $g.DrawRectangle($pen, 0, 0, ($w - 1), ($h - 1))
        $pen.Dispose()
    }.GetNewClosure())

    return $p
}

# Единый плоский стиль для всех кнопок в программе. Раньше кнопки отчётов (внизу) были плоские
# (FlatStyle=Flat), а все остальные - в родном объёмном оформлении Windows (3D-рамка) - на фоне
# остального интерфейса, который весь нарисован вручную без системного 3D (секции, поля, грид),
# это смотрелось разнородно. Цвет заливки оставляем разным там, где он несёт смысл (жёлтый - тест,
# зелёный - положительное действие, красный - опасное/стоп) - меняем только рамку/наведение/курсор,
# приводя это к одному виду везде.
function Set-ButtonStyle {
    param(
        [System.Windows.Forms.Button]$Button,
        [System.Drawing.Color]$BackColor = [System.Drawing.Color]::FromArgb(255, 255, 255),
        [switch]$Bold
    )
    $Button.FlatStyle = "Flat"
    $Button.FlatAppearance.BorderSize = 1
    $Button.FlatAppearance.BorderColor = $panelBorderColor
    $Button.BackColor = $BackColor
    $hoverColor = [System.Drawing.Color]::FromArgb([Math]::Max(0, $BackColor.R - 18), [Math]::Max(0, $BackColor.G - 18), [Math]::Max(0, $BackColor.B - 18))
    $Button.FlatAppearance.MouseOverBackColor = $hoverColor
    $Button.FlatAppearance.MouseDownBackColor = $hoverColor
    $Button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $Button.Font = if ($Bold) { New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold) } else { $form.Font }
}

# Общий приём для всех самодельных рамок вокруг полей (поле поиска, степпер "Потоков") - контрол
# сам без рамки (BorderStyle=None), а прямоугольник рисуется в Paint родителя на 1px ШИРЕ реальных
# границ контрола. Раньше эта же формула "X-1, Y-1, Width+1, Height+1" была продублирована в двух
# местах по отдельности - вынесено сюда, чтобы везде рисовалось одинаково и без риска разъехаться
# при будущих правках.
function Draw-InsetBorder {
    param($Graphics, $Pen, [System.Drawing.Rectangle]$Bounds)
    $Graphics.DrawRectangle($Pen, ($Bounds.X - 1), ($Bounds.Y - 1), ($Bounds.Width + 1), ($Bounds.Height + 1))
}

$grpHosts = New-SectionBox -Title "Серверы" -Location (New-Object System.Drawing.Point(8, 6)) -Size (New-Object System.Drawing.Size(570, 132))

$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text = "Добавить сервер(а)..."
$btnAdd.Location = New-Object System.Drawing.Point(12, 24)
$btnAdd.Size = New-Object System.Drawing.Size(150, 28)
Set-ButtonStyle -Button $btnAdd

$btnRemove = New-Object System.Windows.Forms.Button
$btnRemove.Text = "Удалить отмеченные"
$btnRemove.Location = New-Object System.Drawing.Point(170, 24)
$btnRemove.Size = New-Object System.Drawing.Size(150, 28)
Set-ButtonStyle -Button $btnRemove

# Раньше было две отдельные кнопки "Отметить все"/"Снять отметки" - объединили в одну (переключает
# состояние в зависимости от того, есть ли сейчас хоть одна неотмеченная строка - та же логика,
# что и у клика по заголовку колонки-чекбокса).
$btnToggleAll = New-Object System.Windows.Forms.Button
$btnToggleAll.Text = "Отметить/снять все"
$btnToggleAll.Location = New-Object System.Drawing.Point(328, 24)
$btnToggleAll.Size = New-Object System.Drawing.Size(150, 28)
Set-ButtonStyle -Button $btnToggleAll

$btnPasswords = New-Object System.Windows.Forms.Button
$btnPasswords.Text = "Пароли..."
$btnPasswords.Location = New-Object System.Drawing.Point(12, 58)
$btnPasswords.Size = New-Object System.Drawing.Size(100, 28)
Set-ButtonStyle -Button $btnPasswords

$lblOsFilter = New-Object System.Windows.Forms.Label
$lblOsFilter.Text = "Отметить по ОС:"
$lblOsFilter.Location = New-Object System.Drawing.Point(122, 65)
$lblOsFilter.AutoSize = $true

# Кнопка "Отметить" рядом с выпадающим списком убрана - отметка применяется сразу по выбору ОС
# в списке (SelectedIndexChanged), не нужно ждать отдельного клика.
$cmbOsFilter = New-Object System.Windows.Forms.ComboBox
$cmbOsFilter.Location = New-Object System.Drawing.Point(226, 61)
$cmbOsFilter.Size = New-Object System.Drawing.Size(140, 24)
$cmbOsFilter.DropDownStyle = "DropDownList"

# Экспорт/импорт списка серверов (CSV) - для переноса на другую машину/учётку: DPAPI-хранилище
# (пароли, кэш подключений) по определению не переносится, а сам список - обычный CSV, и без
# этих кнопок его пришлось бы каждый раз перенабирать руками. Обработчики - ниже, после кнопки
# удаления. X - от измеренного правого края выпадающего списка ОС, Y - временный, ряд
# перекладывается ниже вместе со всей второй строкой (см. блок после $sectionHeight).
$btnExportHosts = New-Object System.Windows.Forms.Button
$btnExportHosts.Text = "Экспорт..."
$btnExportHosts.Location = New-Object System.Drawing.Point(($cmbOsFilter.Right + 8), 58)
$btnExportHosts.Size = New-Object System.Drawing.Size(88, 28)
Set-ButtonStyle -Button $btnExportHosts

$btnImportHosts = New-Object System.Windows.Forms.Button
$btnImportHosts.Text = "Импорт..."
$btnImportHosts.Location = New-Object System.Drawing.Point(($btnExportHosts.Right + 8), 58)
$btnImportHosts.Size = New-Object System.Drawing.Size(88, 28)
Set-ButtonStyle -Button $btnImportHosts

$grpHosts.Controls.AddRange([System.Windows.Forms.Control[]]@($btnAdd, $btnRemove, $btnToggleAll, $btnPasswords, $lblOsFilter, $cmbOsFilter, $btnExportHosts, $btnImportHosts))

$grpScan = New-SectionBox -Title "Сканирование" -Location (New-Object System.Drawing.Point(586, 6)) -Size (New-Object System.Drawing.Size(500, 132))

$lblPattern = New-Object System.Windows.Forms.Label
$lblPattern.Text = "Поиск пакета (regex, пусто = все):"
$lblPattern.Location = New-Object System.Drawing.Point(12, 28)
$lblPattern.AutoSize = $true
# Font - явно, до всех измерений PreferredSize/.Bottom ниже: контрол ещё не добавлен в родителя
# (Parent = $null), а до этого момента "унаследованный" Font контрола - это Control.DefaultFont
# (системный шрифт по умолчанию), а НЕ реальный $form.Font ("Segoe UI" 9), которым label в итоге
# и будет нарисован после Controls.AddRange. Если мерить высоту по неверному шрифту ДО того, как
# он унаследует правильный - расчёт отступов ниже (и вся история с "пропадающей рамкой") снова
# разъедется на компьютерах, где системный шрифт по умолчанию заметно отличается по метрике.
$lblPattern.Font = $form.Font

# Ссылка "что писать?" - в ОДНОЙ строке с подписью поля: оба - простые AutoSize Label/LinkLabel
# ОДНОГО шрифта на ОДНОЙ Y, без взаимного центрирования (у одинакового шрифта высота строки одна
# и та же, выстраиваются в линию сами). История: раньше ссылка стояла справа от поля ввода,
# уменьшенным шрифтом, и центровалась по высоте TextBox - у Label и TextBox высота разной
# природы, и центрирование каждый раз давало перекос в несколько пикселей. "Потоков:" из этой
# строки переехала в строку настроек ниже (вместе с "Таймаут команды"), поле поиска - на
# отдельную строку во всю ширину панели.
$lnkPatternHelp = New-Object System.Windows.Forms.LinkLabel
$lnkPatternHelp.Text = "что писать?"
$lnkPatternHelp.AutoSize = $true
$lnkPatternHelp.Font = $form.Font
$lnkPatternHelp.LinkColor = $accentColor
$lnkPatternHelp.ActiveLinkColor = $accentColor
$lnkPatternHelp.LinkBehavior = "HoverUnderline"
# X - от РЕАЛЬНОЙ измеренной ширины подписи ($lblPattern.Right), а не от угаданного числа (раньше
# было захардкожено 270) - не зависит от того, как именно легла подпись по ширине на конкретном
# шрифте/DPI.
$lnkPatternHelp.Location = New-Object System.Drawing.Point(($lblPattern.Right + 10), $lblPattern.Location.Y)

$lblMaxParallel = New-Object System.Windows.Forms.Label
$lblMaxParallel.Text = "Потоков:"
$lblMaxParallel.AutoSize = $true
# Font - явно, по той же причине, что и у $lblPattern выше (иначе PreferredSize меряется по
# неверному шрифту, пока контрол ещё не в родителе).
$lblMaxParallel.Font = $form.Font
# Координаты ВРЕМЕННЫЕ: "Потоков" живёт в общей строке настроек ПОД полем поиска (вместе с
# "Таймаут команды", однотипной парой "подпись + поле") - финальные координаты выставляются в
# блоке строки настроек ниже (Y) и в Update-TopPanelLayout (X). Раньше "Потоков" со степпером
# стояла в строке подписи поиска и выглядела иначе, чем таймаут, - пользователь попросил
# разместить их рядом и одинаково.
$lblMaxParallel.Location = New-Object System.Drawing.Point(12, $lblPattern.Location.Y)

# История контрола "Потоков": NumericUpDown был заменён на самодельный степпер (TextBox + две
# кнопки ▲/▼), т.к. у NumericUpDown внутренний edit-контрол не центрируется по вертикали при
# нестандартной высоте. Позже степпер убран совсем (по просьбе пользователя - однотипно с полем
# "Таймаут команды"): осталось обычное поле с рамкой через Draw-InsetBorder, только цифры,
# значение зажимается в границы при уходе фокуса и перед стартом прогона. НЕ возвращать
# NumericUpDown - его болезнь с центрированием никуда не делась.
$script:maxParallelMin = 1
$script:maxParallelMax = 100
$script:maxParallelDefault = 10
# Границы таймаута выполнения команды на сервере (поле "Таймаут команды, сек" ниже): меньше 5
# секунд не имеет смысла даже для теста, больше 10 минут - явно зависший хост.
$script:cmdTimeoutMin = 5
$script:cmdTimeoutMax = 600
$script:cmdTimeoutDefault = 30

$txtMaxParallel = New-Object System.Windows.Forms.TextBox
# Ширина 40 - одинаковая с полем таймаута, поля в строке настроек должны выглядеть одинаково.
$txtMaxParallel.Width = 40
$txtMaxParallel.TextAlign = "Center"
$txtMaxParallel.Font = $form.Font
$txtMaxParallel.MaxLength = 3
# BorderStyle=None - рамку рисует $grpScan.Add_Paint через Draw-InsetBorder, как у остальных
# полей секции (поле поиска, таймаут).
$txtMaxParallel.BorderStyle = "None"
$txtMaxParallel.Text = [string]([Math]::Max($script:maxParallelMin, [Math]::Min($script:maxParallelMax, [int]$script:AppSettings.MaxParallel)))
# Координаты временные - финальные в блоке строки настроек ниже и в Update-TopPanelLayout.
$txtMaxParallel.Location = New-Object System.Drawing.Point(($lblMaxParallel.Right + 8), $lblPattern.Location.Y)
# Разрешаем вводить только цифры (и Backspace) - остальные нажатия просто игнорируются.
$txtMaxParallel.Add_KeyPress({
    param($s, $e)
    if (-not [char]::IsDigit($e.KeyChar) -and $e.KeyChar -ne [char]8) { $e.Handled = $true }
})

function Save-MaxParallel {
    $v = 0
    # Пустое/непарсибельное поле откатывается на ДЕФОЛТ (а не на минимум, как было раньше) -
    # случайно стёртое значение не должно молча превращать прогон в однопоточный. Та же схема,
    # что и у Save-CmdTimeout ниже.
    if (-not [int]::TryParse($txtMaxParallel.Text.Trim(), [ref]$v)) { $v = $script:maxParallelDefault }
    $v = [Math]::Max($script:maxParallelMin, [Math]::Min($script:maxParallelMax, $v))
    $txtMaxParallel.Text = [string]$v
    $script:AppSettings.MaxParallel = $v
    Save-AppSettings -AppDataDir $script:AppDataDir -Settings $script:AppSettings
}
# Стартовое значение - из сохранённых настроек (settings.json в профиле), а не всегда одно и то
# же число: если пользователь один раз поправил вручную под свою сеть/машину, при следующем
# запуске оно должно остаться таким же, а не сбрасываться на дефолт.
$txtMaxParallel.Add_Leave({ Save-MaxParallel })

# Поле поиска - отдельной строкой ПОД строкой подписи, во всю полезную ширину панели (12px
# отступы слева/справа - вровень с рядом кнопок внизу). Стартовая ширина 476 - под базовую
# ширину секции 500; финальная пересчитывается в Update-TopPanelLayout при каждом изменении
# размера окна (секции растягиваются, поле тянется вместе с ними).
$txtPattern = New-Object System.Windows.Forms.TextBox
$txtPattern.Location = New-Object System.Drawing.Point(12, ($lblPattern.Bottom + 8))
$txtPattern.Size = New-Object System.Drawing.Size(476, 24)
# BorderStyle=None - рамку у поля больше не рисует сам TextBox, её дорисовывает $grpScan одним
# Paint-проходом (см. ниже, после Controls.AddRange).
$txtPattern.BorderStyle = "None"

# Текст-образец блёклым серым прямо в поле (как HTML placeholder) - пропадает, как только туда
# ставят курсор, и возвращается, если поле снова оставили пустым. $script:patternIsPlaceholder
# отличает "это подсказка" от "пользователь и правда ввёл nginx|docker|postgresql" - используется
# в Start-Run, чтобы подсказка не улетела в реальный фильтр пакетов.
$script:patternPlaceholderText = "nginx|docker|postgresql"
$script:patternIsPlaceholder = $true
$txtPattern.Text = $script:patternPlaceholderText
$txtPattern.ForeColor = $mutedTextColor
$txtPattern.Add_Enter({
    if ($script:patternIsPlaceholder) {
        $txtPattern.Text = ""
        $txtPattern.ForeColor = [System.Drawing.Color]::Black
        $script:patternIsPlaceholder = $false
    }
})
$txtPattern.Add_Leave({
    if ([string]::IsNullOrWhiteSpace($txtPattern.Text)) {
        $txtPattern.Text = $script:patternPlaceholderText
        $txtPattern.ForeColor = $mutedTextColor
        $script:patternIsPlaceholder = $true
    }
})

# Внутренний отступ текста от левого/правого края поля - т.к. BorderStyle=None (рамку рисует
# $grpScan.Add_Paint, см. ниже), нативный edit-контрол больше не добавляет свой обычный отступ
# от рамки, и текст/плейсхолдер визуально прилипал к самому краю поля ("nginx слишком близко
# краю"). EM_SETMARGINS - штатный способ Win32 задать этот отступ у edit-контрола напрямую.
# Оформлено функцией и вызывается ЕЩЁ РАЗ по Form.Shown (см. в самом низу, где форма запускается) -
# однократного вызова сразу после создания контрола (до того как форма реально показана и все
# хендлы окончательно осели) на практике оказалось недостаточно, отступ визуально не применялся.
function Set-PatternFieldMargins {
    try {
        $EM_SETMARGINS = 0xD3
        $EC_LEFTMARGIN = 0x1
        $EC_RIGHTMARGIN = 0x2
        $marginLParam = 8 -bor (8 -shl 16)
        [void][InventoryLinuxWin32.NativeMethods]::SendMessage($txtPattern.Handle, $EM_SETMARGINS, [IntPtr]($EC_LEFTMARGIN -bor $EC_RIGHTMARGIN), $marginLParam)
    } catch { }
}
Set-PatternFieldMargins

# Подсказка про синтаксис - и всплывающая подсказка при наведении на поле, и текстовая ссылка
# "что писать?" в строке подписи (см. выше) для тех, кто наводить не будет, а кликнет.
$tipPattern = New-Object System.Windows.Forms.ToolTip
$tipPattern.InitialDelay = 300
$tipPattern.AutoPopDelay = 15000
$tipPattern.ReshowDelay = 100
$patternHelpText = "Это регулярное выражение, проверяется по имени пакета.`r`n`r`nПримеры:`r`nnginx - все пакеты, где встречается `"nginx`" (частичное совпадение)`r`n^nginx$ - точное совпадение имени `"nginx`" целиком`r`nnginx|docker|postgresql - сразу три пакета (| означает `"или`")`r`nlib.*ssl - libssl, libopenssl и т.п. (. - любой символ, * - повтор)`r`n`r`nПусто - показать все установленные пакеты."
$tipPattern.SetToolTip($txtPattern, $patternHelpText)
$tipPattern.SetToolTip($lnkPatternHelp, $patternHelpText)
$lnkPatternHelp.Add_LinkClicked({
    [System.Windows.Forms.MessageBox]::Show($form, $patternHelpText, "Поиск пакета", "OK", "Information") | Out-Null
})

# Кнопки действий - парой на всю ширину панели, симметрично, с зазором 8px между ними и от
# краёв. Координаты/размеры тут стартовые: Y ниже прижимается к НИЗУ панели (см. блок
# перераспределения после $sectionHeight), а ширина пары пересчитывается под текущую ширину
# секции в Update-TopPanelLayout (секции растягиваются вместе с окном).
$actionBtnHeight = 28
$btnTest = New-Object System.Windows.Forms.Button
$btnTest.Text = "Тест соединения"
$btnTest.Location = New-Object System.Drawing.Point(12, ($txtPattern.Bottom + 16))
$btnTest.Size = New-Object System.Drawing.Size(234, $actionBtnHeight)
Set-ButtonStyle -Button $btnTest -BackColor $btnTestBackColor

$btnScan = New-Object System.Windows.Forms.Button
$btnScan.Text = "Сканировать отмеченные"
$btnScan.Location = New-Object System.Drawing.Point(254, ($txtPattern.Bottom + 16))
$btnScan.Size = New-Object System.Drawing.Size(234, $actionBtnHeight)
Set-ButtonStyle -Button $btnScan -BackColor $btnPositiveBackColor -Bold

# Строка настроек прогона - "Потоков" и "Таймаут команды" ОДНОЙ строкой под полем поиска,
# однотипными парами "подпись + поле с рамкой". Таймаут раньше был захардкожен (30 сек в
# Start-Run): полный список пакетов на нагруженной/старой машине мог не успевать, и хост уходил
# в CmdError без возможности что-то подкрутить; теперь оба значения видны, правятся в панели и
# хранятся в settings.json. Поля - обычные TextBox без степпера (только цифры, значение
# зажимается в границы), рамки рисует $grpScan.Add_Paint через Draw-InsetBorder.
# Y - от измеренного $txtPattern.Bottom, поля центруются относительно подписей. ВАЖНО: X всех
# элементов, кроме первой подписи, тут ВРЕМЕННЫЕ - до добавления в родителя AutoSize-подписи
# отдают заниженную ширину, и расчёт от их .Right в этом месте уже давал наложение поля на
# текст подписи (подтверждено скриншотом пользователя). Финальные X цепочкой от честных Right
# выставляет Update-TopPanelLayout.
$lblMaxParallel.Location = New-Object System.Drawing.Point(12, ($txtPattern.Bottom + 14))
$txtMaxParallel.Location = New-Object System.Drawing.Point(($lblMaxParallel.Right + 8), ($lblMaxParallel.Location.Y + [Math]::Floor(($lblMaxParallel.PreferredSize.Height - $txtMaxParallel.PreferredHeight) / 2)))

$lblCmdTimeout = New-Object System.Windows.Forms.Label
$lblCmdTimeout.Text = "Таймаут команды, сек:"
$lblCmdTimeout.AutoSize = $true
$lblCmdTimeout.Font = $form.Font
$lblCmdTimeout.Location = New-Object System.Drawing.Point(($txtMaxParallel.Right + 24), $lblMaxParallel.Location.Y)

$txtCmdTimeout = New-Object System.Windows.Forms.TextBox
$txtCmdTimeout.Width = 40
$txtCmdTimeout.TextAlign = "Center"
$txtCmdTimeout.Font = $form.Font
$txtCmdTimeout.MaxLength = 3
$txtCmdTimeout.BorderStyle = "None"
$txtCmdTimeout.Text = [string]([Math]::Max($script:cmdTimeoutMin, [Math]::Min($script:cmdTimeoutMax, [int]$script:AppSettings.CommandTimeoutSec)))
$txtCmdTimeout.Location = New-Object System.Drawing.Point(($lblCmdTimeout.Right + 8), ($lblCmdTimeout.Location.Y + [Math]::Floor(($lblCmdTimeout.PreferredSize.Height - $txtCmdTimeout.PreferredHeight) / 2)))
$txtCmdTimeout.Add_KeyPress({
    param($s, $e)
    if (-not [char]::IsDigit($e.KeyChar) -and $e.KeyChar -ne [char]8) { $e.Handled = $true }
})

function Save-CmdTimeout {
    $v = 0
    # Пустое/непарсибельное поле откатывается на дефолт - та же схема, что у Save-MaxParallel.
    if (-not [int]::TryParse($txtCmdTimeout.Text.Trim(), [ref]$v)) { $v = $script:cmdTimeoutDefault }
    $v = [Math]::Max($script:cmdTimeoutMin, [Math]::Min($script:cmdTimeoutMax, $v))
    $txtCmdTimeout.Text = [string]$v
    $script:AppSettings.CommandTimeoutSec = $v
    Save-AppSettings -AppDataDir $script:AppDataDir -Settings $script:AppSettings
}
$txtCmdTimeout.Add_Leave({ Save-CmdTimeout })

$grpScan.Controls.AddRange([System.Windows.Forms.Control[]]@($lblPattern, $txtPattern, $lnkPatternHelp, $lblMaxParallel, $txtMaxParallel, $lblCmdTimeout, $txtCmdTimeout, $btnTest, $btnScan))

# Рамка вокруг txtPattern - рисуется тут, одним Paint-проходом самого $grpScan (а не нативным
# BorderStyle поля, см. комментарий у $txtPattern.BorderStyle) - гарантированно все 4 стороны
# прямоугольника за один вызов DrawRectangle, без риска, что верхняя сторона рамки потеряется
# между двумя независимыми проходами отрисовки. Цвет - $fieldBorderColor из общей палитры выше.
$grpScan.Add_Paint({
    param($s, $e)
    $pen = New-Object System.Drawing.Pen($fieldBorderColor)
    Draw-InsetBorder -Graphics $e.Graphics -Pen $pen -Bounds $txtPattern.Bounds
    # Рамки полей строки настроек ("Потоков", "Таймаут команды") - тем же приёмом, что и у поля
    # поиска: у самих TextBox рамки нет (BorderStyle=None), рисуем одним Paint-проходом секции.
    Draw-InsetBorder -Graphics $e.Graphics -Pen $pen -Bounds $txtMaxParallel.Bounds
    Draw-InsetBorder -Graphics $e.Graphics -Pen $pen -Bounds $txtCmdTimeout.Bounds
    $pen.Dispose()
}.GetNewClosure())

# Высоту обеих секций подгоняем ПОД РЕАЛЬНОЕ содержимое, а не под угаданное фиксированное число -
# после перехода на "позиция поля = $lblPattern.Bottom + отступ" (см. выше) итоговая высота
# содержимого "Сканирования" зависит от реального DPI/шрифта, а не константа. Раньше высота была
# зафиксирована с большим запасом "на всякий случай" - из-за этого внизу обеих панелей оставалось
# много лишнего пустого места. Меряем по самому нижнему контролу в каждой панели, берём максимум
# из двух (чтобы соседние панели остались одной высоты, как и было визуально), и той же высотой
# пересчитываем topPanel, чтобы под ним не оставалось лишнего зазора перед гридом.
$hostsContentBottom = [Math]::Max($btnPasswords.Bottom, $cmbOsFilter.Bottom)
# Минимально необходимая высота под содержимое "Сканирования" (поле + строка настроек + отступ +
# кнопки) - НЕ берём $btnTest.Bottom/$btnScan.Bottom напрямую, т.к. их Y ниже перевычисляется
# (кнопки прижимаются к низу секции, см. $scanButtonY) - тут нужна именно минимальная
# потребность, а не текущая позиция. Низ строки настроек - максимум из подписей и полей (поля
# центруются относительно подписей и могут выступать за них вниз).
$scanContentBottom = [Math]::Max([Math]::Max($lblCmdTimeout.Bottom, $txtCmdTimeout.Bottom), $txtMaxParallel.Bottom) + 16 + $actionBtnHeight
$sectionBottomMargin = 12
$sectionHeight = [Math]::Max($hostsContentBottom, $scanContentBottom) + $sectionBottomMargin

# У "Сканирования" обычно больше содержимого (зависит от DPI/шрифта подписи), поэтому у
# "Серверов" внизу оставалась пустая полоса - оба её ряда кнопок жались к шапке. Раз итоговая
# высота секции известна только теперь, перераспределяем эти два ряда равномерно по всей высоте
# (одинаковые отступы сверху/между рядами/снизу), а не оставляем их на старых фиксированных Y.
$hostsTopY = 24
$hostsBottomLimit = $sectionHeight - $sectionBottomMargin
$rowH = 28
$hostsGap = [Math]::Max(6, [Math]::Floor((($hostsBottomLimit - $hostsTopY) - $rowH * 2) / 3))
$hostsRow1Y = $hostsTopY + $hostsGap
$hostsRow2Y = $hostsRow1Y + $rowH + $hostsGap
$btnAdd.Location = New-Object System.Drawing.Point(12, $hostsRow1Y)
$btnRemove.Location = New-Object System.Drawing.Point(170, $hostsRow1Y)
$btnToggleAll.Location = New-Object System.Drawing.Point(328, $hostsRow1Y)
$btnPasswords.Location = New-Object System.Drawing.Point(12, $hostsRow2Y)
$lblOsFilter.Location = New-Object System.Drawing.Point(122, ($hostsRow2Y + 7))
$cmbOsFilter.Location = New-Object System.Drawing.Point(226, ($hostsRow2Y + 3))
$btnExportHosts.Location = New-Object System.Drawing.Point(($cmbOsFilter.Right + 8), $hostsRow2Y)
$btnImportHosts.Location = New-Object System.Drawing.Point(($btnExportHosts.Right + 8), $hostsRow2Y)

# Кнопки действий "Сканирования" прижаты к НИЗУ секции, а не сразу под полем - когда "Серверы"
# оказываются выше (обычно так и есть, у них 2 ряда кнопок), раньше под кнопками "Сканирования"
# просто оставалась пустая белая полоса на всю оставшуюся высоту. Теперь эта высота уходит на
# зазор перед кнопками, и обе панели визуально сбалансированы по всей высоте, а не только сверху.
$scanButtonY = $sectionHeight - $sectionBottomMargin - $actionBtnHeight
$btnTest.Location = New-Object System.Drawing.Point(12, $scanButtonY)
$btnScan.Location = New-Object System.Drawing.Point(254, $scanButtonY)

$grpHosts.Height = $sectionHeight
$grpScan.Height = $sectionHeight
$topPanel.Height = $grpHosts.Location.Y + $sectionHeight + 8

# Anchor у обеих секций - нейтральный "Top, Left": встроенное растяжение по якорю НЕ используется.
# История: у "Сканирования" стоял Anchor "Top, Left, Right", и именно это было причиной
# "правый край блока Сканирование вылезает за границу программы" - WinForms фиксирует
# "расстояние до правого края родителя" в момент добавления контрола в Controls, а
# $topPanel.Controls.Add ниже вызывается ДО того, как сам $topPanel добавлен в $form и прошёл
# финальный Dock-layout. В этот момент ширина $topPanel ещё не равна итоговой ширине формы -
# якорь фиксировал неверную базовую дистанцию и дальше тянул панель некорректно на каждом
# Resize. Чинили дважды (якорь + подстраховка MinimumSize) - баг оставался. Поэтому растяжением
# секций по ширине окна занимается ТОЛЬКО явная функция Update-TopPanelLayout (см. ниже) с
# детерминированной арифметикой, а якорь оставлен нейтральным, чтобы встроенный механизм не
# вмешивался в её расчёты.
$grpHosts.Anchor = "Top, Left"
$grpScan.Anchor = "Top, Left"

$topPanel.Controls.Add($grpHosts)
$topPanel.Controls.Add($grpScan)

# Пауза/Стоп - в ТЕХ ЖЕ координатах/размере, что Тест/Сканировать (см. $btnTest/$btnScan/
# $scanButtonY выше) - при старте прогона одна пара кнопок прячется, вторая появляется на её
# месте (см. Set-ControlsEnabled), а не соседствует отдельной полосой в другом конце окна.
$btnPause = New-Object System.Windows.Forms.Button
$btnPause.Text = "Пауза"
$btnPause.Location = New-Object System.Drawing.Point(12, $scanButtonY)
$btnPause.Size = New-Object System.Drawing.Size(234, $actionBtnHeight)
$btnPause.Enabled = $false
$btnPause.Visible = $false
Set-ButtonStyle -Button $btnPause -BackColor $btnPauseBackColor

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = "Стоп"
$btnStop.Location = New-Object System.Drawing.Point(254, $scanButtonY)
$btnStop.Size = New-Object System.Drawing.Size(234, $actionBtnHeight)
$btnStop.Enabled = $false
$btnStop.Visible = $false
Set-ButtonStyle -Button $btnStop -BackColor $btnDangerBackColor -Bold

$grpScan.Controls.Add($btnPause)
$grpScan.Controls.Add($btnStop)

# Раскладка верхних секций по ширине окна - НЕ через Anchor (см. историю у Anchor выше: якорь
# фиксирует дистанцию до правого края родителя в момент добавления в Controls, когда ширина
# $topPanel ещё не финальная, это уже дважды давало вылезание за край), а явной функцией
# пересчёта на Resize/Shown - тем же приёмом, что Update-GridBounds. Это ТРЕТЬЯ итерация по
# скриншотам пользователя: (1) "Сканирование прижата вправо" - большая пустота МЕЖДУ секциями,
# (2) "центрировать как блок" - пустота по краям, панели кучкуются в центре. Итог по явной
# просьбе: обе секции РАСТЯГИВАЮТСЯ равномерно (лишняя ширина делится пополам), а содержимое
# перекладывается под новую ширину, чтобы пустота не переехала внутрь секций: поле поиска - во
# всю ширину, пары кнопок (Тест/Сканировать и Пауза/Стоп) делят ряд пополам, строка настроек
# ("Потоков" + "Таймаут команды") раскладывается цепочкой; в "Серверах" ряд кнопок
# распределяется по ширине, Экспорт/Импорт - к правому краю. Функция объявлена и первый раз
# вызвана именно ЗДЕСЬ: к этому месту все контролы, которые она двигает, уже созданы и
# добавлены в родителей (в т.ч. Пауза/Стоп чуть выше).
#
# Здесь же выставляются X элементов строки настроек - от ИЗМЕРЕННЫХ Right подписей уже ПОСЛЕ
# добавления в родителя: расчёт в момент создания (до добавления) даёт заниженную ширину
# AutoSize-подписи, и поле налезало на её текст - видно на скриншоте пользователя.
$script:grpHostsBaseWidth = $grpHosts.Width
$script:grpScanBaseWidth = $grpScan.Width
function Update-TopPanelLayout {
    $outerMargin = 8  # внешние отступы (края окна и зазор между секциями) - как везде в интерфейсе
    $innerPad = 12    # внутренний отступ содержимого секций - каким он задан при их создании
    $gapBtn = 8       # зазор между кнопками в паре/ряду
    $baseSum = $script:grpHostsBaseWidth + $script:grpScanBaseWidth
    # Уже минимума не сжимаемся (страховка на первые Resize до пересчёта MinimumSize в Shown) -
    # при слишком узком окне секции держат базовую ширину, как и раньше.
    $availW = [Math]::Max($baseSum, ($topPanel.ClientSize.Width - 3 * $outerMargin))
    $extra = $availW - $baseSum
    $hostsW = $script:grpHostsBaseWidth + [int][Math]::Floor($extra / 2)
    $scanW = $availW - $hostsW
    $grpHosts.SetBounds($outerMargin, $grpHosts.Top, $hostsW, $grpHosts.Height)
    $grpScan.SetBounds(($outerMargin + $hostsW + $outerMargin), $grpScan.Top, $scanW, $grpScan.Height)

    # "Серверы", ряд 1: крайние кнопки к полям секции, средняя - по центру между ними.
    $btnToggleAll.Left = $hostsW - $innerPad - $btnToggleAll.Width
    $btnRemove.Left = $btnAdd.Right + [int][Math]::Floor((($btnToggleAll.Left - $btnAdd.Right) - $btnRemove.Width) / 2)
    # "Серверы", ряд 2: Экспорт/Импорт - к правому краю (Пароли/выбор ОС остаются слева).
    $btnImportHosts.Left = $hostsW - $innerPad - $btnImportHosts.Width
    $btnExportHosts.Left = $btnImportHosts.Left - $gapBtn - $btnExportHosts.Width

    # "Сканирование": поле поиска во всю ширину; строка настроек ("Потоков" + "Таймаут команды")
    # раскладывается цепочкой слева направо от ЧЕСТНЫХ Right подписей - тут контролы уже в
    # родителе и AutoSize-ширины актуальны (см. комментарий у создания строки настроек).
    $scanInnerW = $scanW - 2 * $innerPad
    $txtPattern.Width = $scanInnerW
    $txtMaxParallel.Left = $lblMaxParallel.Right + 8
    $lblCmdTimeout.Left = $txtMaxParallel.Right + 24
    $txtCmdTimeout.Left = $lblCmdTimeout.Right + 8
    # Пары кнопок делят ряд пополам; Пауза/Стоп - ровно те же места, что Тест/Сканировать.
    $btnW = [int][Math]::Floor(($scanInnerW - $gapBtn) / 2)
    $btnTest.SetBounds($innerPad, $btnTest.Top, $btnW, $btnTest.Height)
    $btnScan.SetBounds(($innerPad + $btnW + $gapBtn), $btnScan.Top, ($scanInnerW - $btnW - $gapBtn), $btnScan.Height)
    $btnPause.SetBounds($btnTest.Left, $btnPause.Top, $btnTest.Width, $btnPause.Height)
    $btnStop.SetBounds($btnScan.Left, $btnStop.Top, $btnScan.Width, $btnStop.Height)

    # Секции рисуют рамку/шапку/рамки полей сами в Paint - при смене ширины перерисовываем их
    # целиком, иначе от старых рамок остаются обрезки (Panel сам перерисовывает только новые области).
    $grpHosts.Invalidate()
    $grpScan.Invalidate()
}
Update-TopPanelLayout

# ---------- Нижняя панель: прогресс (+пауза/стоп) + лог + кнопка "папка с отчётами" ----------
$bottomPanel = New-Object System.Windows.Forms.Panel
$bottomPanel.Dock = "Bottom"
$bottomPanel.Height = 205

# Полоса прогресса с подписью "готово/всего (%)" - раньше это была голая ProgressBar без какой-либо
# текстовой сводки. Пауза/Стоп тут больше не живут - переехали в панель "Сканирование" (см. выше).
$progressPanel = New-Object System.Windows.Forms.Panel
$progressPanel.Dock = "Top"
$progressPanel.Height = 30
# Отступ справа 8px (как везде в интерфейсе) - без него подпись справа (Dock=Right) упиралась
# прямо в правый край окна.
$progressPanel.Padding = New-Object System.Windows.Forms.Padding(0, 2, 8, 2)

$progressBar = New-Object System.Windows.Forms.ProgressBar
$progressBar.Dock = "Fill"
$progressBar.Style = "Continuous"
# Родной ProgressBar красится системной темой (зелёный на большинстве версий Windows) - не
# попадает в общую сине-серую палитру приложения. Красим полосу заливки в фирменный акцентный
# цвет через PBM_SETBARCOLOR (SendMessage) - штатного .NET-свойства для этого нет, только Win32.
# Класс с самим P/Invoke объявлен один раз в начале скрипта (InventoryLinuxWin32.NativeMethods) -
# второй отдельный Add-Type тут заметно тормозил старт exe (лишняя компиляция C# на лету).
try {
    $PBM_SETBARCOLOR = 0x0409
    $barColorInt = $accentColor.R -bor ($accentColor.G -shl 8) -bor ($accentColor.B -shl 16)
    [void][InventoryLinuxWin32.NativeMethods]::SendMessage($progressBar.Handle, $PBM_SETBARCOLOR, [IntPtr]::Zero, $barColorInt)
} catch { }

# Пустая строка тут выглядела как "непонятно, для чего это место" - пока сканирования нет, явно
# показываем состояние ожидания, а не пустоту (текст перезаписывается на "N / M (X%)" при старте -
# см. Start-Run/таймер).
$lblProgress = New-Object System.Windows.Forms.Label
$lblProgress.Text = "Готово к запуску"
$lblProgress.Dock = "Right"
$lblProgress.Width = 140
$lblProgress.TextAlign = "MiddleCenter"
$lblProgress.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)

$progressPanel.Controls.Add($progressBar)
$progressPanel.Controls.Add($lblProgress)

# Пауза/Стоп физически переехали в панель "Сканирование" (см. выше, после topPanel.Controls.Add) -
# управление уже идущим прогоном оказалось в другом конце окна от кнопок, которые этот прогон
# запускают ("кнопки старта где-то вверху, а стоп и пауза внизу") - хотя это буквально одно и то
# же действие в разных состояниях. Теперь Пауза/Стоп занимают ТО ЖЕ место, что Тест/Сканировать -
# одна пара прячется, вторая появляется при старте/завершении (см. Set-ControlsEnabled).

# Ряд кнопок - FlowLayoutPanel вместо ручного Dock=Left/Right: тот вариант оказался хрупким
# (кнопка "Открыть папку" раздулась на весь ряд, вторая кнопка и галка вообще пропали). Flow
# раскладывает добавленные контролы слева направо в порядке добавления сам, без Dock-арифметики -
# FlowLayoutPanel тоже не помог (кнопка снова показывалась одна) - возвращаюсь к тому же приёму,
# что уже надёжно работает во всём остальном интерфейсе (grpHosts/grpScan и все диалоги): простая
# Panel, у детей просто Location/Size без Dock и без Flow-раскладки.
$reportsBtnPanel = New-Object System.Windows.Forms.Panel
$reportsBtnPanel.Dock = "Top"
$reportsBtnPanel.Height = 34

# X начинается с 8, а не с 0 - вплотную к левому краю кнопка визуально "залезала" на границу
# окна, тогда как везде в остальном интерфейсе (topPanel.Padding и т.п.) слева стоит отступ 8px.
$btnOpenReports = New-Object System.Windows.Forms.Button
$btnOpenReports.Text = "Открыть папку с отчётами"
$btnOpenReports.Location = New-Object System.Drawing.Point(8, 4)
$btnOpenReports.Size = New-Object System.Drawing.Size(190, 26)
Set-ButtonStyle -Button $btnOpenReports

$btnDeleteReports = New-Object System.Windows.Forms.Button
$btnDeleteReports.Text = "Удалить старые отчёты..."
$btnDeleteReports.Location = New-Object System.Drawing.Point(206, 4)
$btnDeleteReports.Size = New-Object System.Drawing.Size(190, 26)
Set-ButtonStyle -Button $btnDeleteReports

# Запоминается в settings.json (как и "Потоков") - включил один раз, дальше не нужно включать
# заново при каждом запуске.
$chkAutoCleanup = New-Object System.Windows.Forms.CheckBox
$chkAutoCleanup.Text = "Автоочистка отчётов старше 30 дней"
$chkAutoCleanup.Location = New-Object System.Drawing.Point(412, 8)
$chkAutoCleanup.AutoSize = $true
$chkAutoCleanup.Checked = [bool]$script:AppSettings.AutoCleanupReports
$chkAutoCleanup.Add_CheckedChanged({
    $script:AppSettings.AutoCleanupReports = [bool]$chkAutoCleanup.Checked
    Save-AppSettings -AppDataDir $script:AppDataDir -Settings $script:AppSettings
})

$reportsBtnPanel.Controls.AddRange([System.Windows.Forms.Control[]]@($btnOpenReports, $btnDeleteReports, $chkAutoCleanup))

# RichTextBox вместо обычного TextBox - позволяет красить строки лога по уровню (ERR/WARN/INFO),
# это заметно облегчает чтение лога при большом количестве серверов.
$txtLog = New-Object System.Windows.Forms.RichTextBox
$txtLog.Multiline = $true
$txtLog.ScrollBars = "Vertical"
$txtLog.ReadOnly = $true
$txtLog.Dock = "Fill"
$txtLog.Font = New-Object System.Drawing.Font("Consolas", 8.5)
$txtLog.BackColor = [System.Drawing.Color]::White
$txtLog.BorderStyle = "FixedSingle"

$bottomPanel.Controls.Add($txtLog)
$bottomPanel.Controls.Add($reportsBtnPanel)
$bottomPanel.Controls.Add($progressPanel)

# Пока лог пуст (до первого теста/скана), вместо голой белой области - подсказка. Dock=Fill у
# этого лейбла даёт ему ТЕ ЖЕ границы, что и у $txtLog (оба Fill-докнуты в одном родителе,
# получают одинаковый остаток области) - какой из двух виден, решает Z-порядок (BringToFront).
$lblLogEmpty = New-Object System.Windows.Forms.Label
$lblLogEmpty.Text = "Лог пуст. Здесь появятся сообщения после запуска теста или скана."
$lblLogEmpty.TextAlign = "MiddleCenter"
$lblLogEmpty.ForeColor = $mutedTextColor
$lblLogEmpty.Font = New-Object System.Drawing.Font("Segoe UI", 9)
$lblLogEmpty.BackColor = [System.Drawing.Color]::White
$lblLogEmpty.Dock = "Fill"
$bottomPanel.Controls.Add($lblLogEmpty)

function Update-LogEmptyState {
    if ($txtLog.TextLength -eq 0) {
        $lblLogEmpty.Visible = $true
        $lblLogEmpty.BringToFront()
    } else {
        $lblLogEmpty.Visible = $false
    }
}
Update-LogEmptyState

# ---------- Грид со списком серверов ----------
$grid = New-Object System.Windows.Forms.DataGridView
# ВАЖНО: Dock="Fill" у этого грида на практике не учитывал соседние Dock=Top/Bottom панели
# (подтверждено отладкой: grid.Bounds оказывался равен ПОЛНОМУ ClientSize формы, будто других
# доковых панелей не существует, хотя они сами между собой стыковались верно) - из-за этого
# грид рисовался поверх/под остальными панелями, а видна была только узкая полоска между ними.
# Вместо Dock используем ручной расчёт границ (см. Update-GridBounds ниже) - это детерминировано
# и не зависит от порядка добавления в Controls.
$grid.Dock = "None"
$grid.AllowUserToAddRows = $false
$grid.AllowUserToDeleteRows = $false
$grid.RowHeadersVisible = $false
$grid.SelectionMode = "FullRowSelect"
$grid.MultiSelect = $false
$grid.AutoSizeColumnsMode = "Fill"
$grid.EditMode = "EditOnKeystrokeOrF2"
$grid.BackgroundColor = [System.Drawing.Color]::White
$grid.BorderStyle = "None"
$grid.GridColor = [System.Drawing.Color]::FromArgb(225, 228, 232)
$grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(247, 249, 251)
$grid.ColumnHeadersDefaultCellStyle.BackColor = $accentColor
$grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::White
$grid.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$grid.ColumnHeadersHeight = 30
$grid.EnableHeadersVisualStyles = $false
$grid.RowTemplate.Height = 24
$grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(200, 220, 240)
$grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::Black

$colSel = New-Object System.Windows.Forms.DataGridViewCheckBoxColumn
$colSel.Name = "Sel"
$colSel.HeaderText = ""
$colSel.Width = 32
$colSel.AutoSizeMode = "None"
$colSel.Resizable = "False"

$colIp = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colIp.Name = "IP"
$colIp.HeaderText = "IP / диапазон / CIDR"

$colPort = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colPort.Name = "Port"
$colPort.HeaderText = "Порт"

$colUser = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colUser.Name = "User"
$colUser.HeaderText = "Логин"

$colHost = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colHost.Name = "Host"
$colHost.HeaderText = "Имя сервера"
$colHost.ReadOnly = $true

$colStatus = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colStatus.Name = "Status"
$colStatus.HeaderText = "Статус"
$colStatus.ReadOnly = $true

$colOs = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colOs.Name = "OS"
$colOs.HeaderText = "ОС"
$colOs.ReadOnly = $true

# Кнопка-раскрытие для строк-диапазонов (несколько IP в одной строке) - после скана/теста
# позволяет посмотреть только успешные хосты этого диапазона по отдельности (реальные
# IP/имя/ОС каждого), а не общую сводку "OK: N/M" и "неск. ОС". Обработчики грида завязаны на
# ИМЕНА колонок (ColumnHeaderMouseClick/CellEndEdit и т.д.), а не на индексы.
$colExpand = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colExpand.Name = "Expand"
$colExpand.HeaderText = ""
$colExpand.Width = 28
$colExpand.AutoSizeMode = "None"
$colExpand.Resizable = "False"
$colExpand.ReadOnly = $true
$colExpand.DefaultCellStyle.Alignment = "MiddleCenter"

# Колонка "раскрыть" - слева (по просьбе), сразу перед чекбоксом отметки. Остальной код завязан
# на ИМЕНА колонок, а не на индексы, так что порядок здесь можно менять не боясь что-то сломать.
$grid.Columns.AddRange([System.Windows.Forms.DataGridViewColumn[]]@($colExpand, $colSel, $colIp, $colPort, $colUser, $colHost, $colStatus, $colOs))

# Порядок Controls.Add важен: при одинаковом Dock последний добавленный оказывается ближе к краю
# контейнера, более ранние - оттесняются вглубь. Поэтому topPanel добавляем раньше headerPanel,
# чтобы синяя шапка оказалась сверху, а не под панелью с кнопками.
$form.Controls.Add($topPanel)
$form.Controls.Add($headerPanel)
$form.Controls.Add($bottomPanel)
$form.Controls.Add($grid)
$grid.BringToFront()

# Грид без Dock - границы считаем сами: сверху сразу под topPanel, снизу до bottomPanel,
# по ширине во весь клиентский регион формы. Пересчитываем при каждом ресайзе окна.
# Пока в списке нет ни одного сервера, вместо голой белой области показываем подсказку что делать -
# видимость переключается автоматически по событиям RowsAdded/RowsRemoved самого грида, так что
# не нужно отдельно звать это из каждого места, которое добавляет/удаляет строки (кнопки
# добавления/удаления, загрузка сохранённого списка при старте, пересборка при разворачивании).
# Определяем это ДО первого вызова Update-GridBounds ниже - он сразу же обращается к этой функции
# и к $lblGridEmpty, оба должны существовать к этому моменту.
$lblGridEmpty = New-Object System.Windows.Forms.Label
$lblGridEmpty.Text = "Список серверов пуст.`r`nНажмите `"Добавить сервер(а)...`", чтобы начать."
$lblGridEmpty.TextAlign = "MiddleCenter"
$lblGridEmpty.ForeColor = $mutedTextColor
$lblGridEmpty.Font = New-Object System.Drawing.Font("Segoe UI", 10)
$lblGridEmpty.BackColor = [System.Drawing.Color]::White
$lblGridEmpty.Visible = $false
$form.Controls.Add($lblGridEmpty)

function Update-GridEmptyState {
    $isEmpty = $grid.Rows.Count -eq 0
    $lblGridEmpty.Visible = $isEmpty
    if ($isEmpty) {
        $headerH = $grid.ColumnHeadersHeight
        $lblGridEmpty.SetBounds($grid.Left, ($grid.Top + $headerH), $grid.Width, [Math]::Max(0, $grid.Height - $headerH))
        $lblGridEmpty.BringToFront()
    }
}
$grid.Add_RowsAdded({ Update-GridEmptyState })
$grid.Add_RowsRemoved({ Update-GridEmptyState })

function Update-GridBounds {
    $top = $topPanel.Bottom
    $bottomY = $bottomPanel.Top
    $w = $form.ClientSize.Width
    $h = [Math]::Max(0, $bottomY - $top)
    $grid.SetBounds(0, $top, $w, $h)
    Update-GridEmptyState
}
Update-GridBounds
$form.Add_Resize({ Update-GridBounds; Update-TopPanelLayout })
$form.Add_Shown({ Update-GridBounds; Update-TopPanelLayout })
$form.Add_Shown({ Set-PatternFieldMargins })
# Минимальная ширина окна - от ИЗМЕРЕННОГО, а не от угаданного числа (см. комментарий у
# стартового $form.MinimumSize выше): содержимому верхних секций нужно
# (8 + ширина "Серверов" + 8 + ширина "Сканирования" + 8) клиентских пикселей, а сколько к ним
# добавляет рамка окна - известно только после создания окна, меряем разницу
# Width-ClientSize.Width по факту. Считаем от ШИРИН секций, а не от .Right - Left у секций
# теперь меняется при растяжении секций (Update-TopPanelLayout) и в момент Shown уже не обязан
# равняться стартовому. Считается один раз в Shown - при любом размере окна не меньше этого
# минимума обе секции помещаются целиком, ничего не обрезается.
$form.Add_Shown({
    $nonClientW = $form.Width - $form.ClientSize.Width
    # БАЗОВЫЕ ширины секций, не текущие: текущие уже растянуты Update-TopPanelLayout под
    # стартовый размер окна, и минимум по ним запретил бы сужать окно меньше стартового.
    $minClientW = 8 + $script:grpHostsBaseWidth + 8 + $script:grpScanBaseWidth + 8
    $form.MinimumSize = New-Object System.Drawing.Size(($minClientW + $nonClientW), $form.MinimumSize.Height)
})
# ========================================================================================
# Данные / вспомогательные функции
# ========================================================================================

function Append-Log {
    param([string]$Line)
    # Красим строку по уровню (по префиксу "[ERR]"/"[WARN]"/"[INFO]", который сами же и пишем в
    # логи скана) - так проще быстро выхватить взглядом ошибки/предупреждения в длинном логе.
    $color = [System.Drawing.Color]::FromArgb(40, 40, 40)
    if ($Line.StartsWith("[ERR]")) { $color = [System.Drawing.Color]::FromArgb(180, 30, 30) }
    elseif ($Line.StartsWith("[WARN]")) { $color = [System.Drawing.Color]::FromArgb(170, 110, 0) }
    elseif ($Line.StartsWith("[INFO]")) { $color = [System.Drawing.Color]::FromArgb(30, 110, 30) }
    $txtLog.SelectionStart = $txtLog.TextLength
    $txtLog.SelectionLength = 0
    $txtLog.SelectionColor = $color
    $txtLog.AppendText($Line + "`r`n")
    $txtLog.ScrollToCaret()
    Update-LogEmptyState
}

function Refresh-GridFromStore {
    # ВАЖНО: раньше строки добавлялись по одной через $grid.Rows.Add() в цикле - при десятке
    # строк подряд DataGridView успевал 9 раз пересчитать/проскроллить себя, и по факту (не
    # визуально) отображались только последние строки, хотя Rows.Count был верный. Собираем
    # все DataGridViewRow заранее и добавляем ОДНИМ вызовом Rows.AddRange() - это единый батч
    # без промежуточных пересчётов на каждую строку.
    $grid.SuspendLayout()
    try {
        $grid.Rows.Clear()
        if ($script:hostsStore.Count -gt 0) {
            $rowsList = New-Object 'System.Collections.Generic.List[System.Windows.Forms.DataGridViewRow]'
            foreach ($row in $script:hostsStore) {
                # Клонируем RowTemplate (так же делает сам Rows.Add()), а не New-Object с нуля -
                # иначе строка не наследует Height/DefaultCellStyle от RowTemplate.
                $r = $grid.RowTemplate.Clone()
                $r.CreateCells($grid, '', $false, $row.IP, $row.Port, $row.User, '', '', '')
                [void]$rowsList.Add($r)
            }
            $grid.Rows.AddRange($rowsList.ToArray())
        }
    } finally {
        $grid.ResumeLayout($true)
    }
    if ($grid.Rows.Count -gt 0) { $grid.FirstDisplayedScrollingRowIndex = 0 }
    $grid.Invalidate($true)
    $grid.Update()
}

# Дочерние строки (по одному успешному хосту диапазона) помечаются в Tag - через это отличаем
# их от "настоящих" строк-целей (у тех Tag - агрегат {OSIds;Results;Hosts;Expanded} или $null).
function Test-IsChildRow {
    param($row)
    return [bool]($row.Tag -and ($row.Tag.PSObject.Properties.Name -contains 'IsChildRow'))
}

# Полная перестройка грида (Rows.Clear + один Rows.AddRange) с учётом того, какие
# строки-диапазоны сейчас раскрыты (tag.Expanded) - см. предупреждение у Refresh-GridFromStore
# про баг DataGridView при поштучном добавлении/вставке строк: тем же способом (одним батчем,
# без Rows.Insert в цикле) собираем и раскрытые дочерние строки, а не только "плоский" список.
function Rebuild-GridWithExpansion {
    $parents = @($grid.Rows | Where-Object { -not $_.IsNewRow -and -not (Test-IsChildRow $_) })

    $grid.SuspendLayout()
    try {
        $allRows = New-Object 'System.Collections.Generic.List[System.Windows.Forms.DataGridViewRow]'
        foreach ($pr in $parents) {
            $tag = $pr.Tag
            $selVal = [bool]$pr.Cells['Sel'].Value
            $ipVal = $pr.Cells['IP'].Value
            $portVal = $pr.Cells['Port'].Value
            $userVal = $pr.Cells['User'].Value
            $hostVal = $pr.Cells['Host'].Value
            $statusVal = $pr.Cells['Status'].Value
            $osVal = $pr.Cells['OS'].Value

            $okByIp = @()
            $eligible = $false
            if ($tag -and $tag.Results -and $tag.Results.Count -gt 0) {
                $uniqueIpCount = @($tag.Results | Select-Object -ExpandProperty IP -Unique).Count
                if ($uniqueIpCount -gt 1) {
                    $okByIp = @($tag.Results | Where-Object { $_.Status -eq 'OK' } | Group-Object IP | ForEach-Object { $_.Group[0] } | Sort-Object IP)
                    if ($okByIp.Count -gt 0) { $eligible = $true }
                }
            }
            $expanded = $eligible -and $tag -and $tag.Expanded

            $newParent = $grid.RowTemplate.Clone()
            $glyph = if (-not $eligible) { '' } elseif ($expanded) { [char]0x25BC } else { [char]0x25B6 }
            $newParent.CreateCells($grid, $glyph, $selVal, $ipVal, $portVal, $userVal, $hostVal, $statusVal, $osVal)
            $newParent.Tag = $tag
            [void]$allRows.Add($newParent)

            if ($expanded) {
                foreach ($item in $okByIp) {
                    $childRow = $grid.RowTemplate.Clone()
                    $childRow.CreateCells($grid, '', $false, ("   " + [char]0x21B3 + " " + $item.IP), $portVal, $userVal, $item.Host, $item.Status, $item.OS)
                    $childRow.Tag = [pscustomobject]@{ IsChildRow = $true }
                    $childRow.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(238, 242, 246)
                    $childRow.DefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(70, 90, 110)
                    foreach ($cell in $childRow.Cells) { $cell.ReadOnly = $true }
                    [void]$allRows.Add($childRow)
                }
            }
        }
        $grid.Rows.Clear()
        if ($allRows.Count -gt 0) { $grid.Rows.AddRange($allRows.ToArray()) }
    } finally {
        $grid.ResumeLayout($true)
    }
    $grid.Invalidate($true)
    $grid.Update()
}

# Сворачивает все раскрытые диапазоны (используется перед стартом теста/скана и перед удалением
# отмеченных строк - без этого индексы строк "поедут" относительно hostsStore).
function Collapse-AllRows {
    $any = $false
    foreach ($r in $grid.Rows) {
        if ($r.IsNewRow -or (Test-IsChildRow $r)) { continue }
        if ($r.Tag -and ($r.Tag.PSObject.Properties.Name -contains 'Expanded') -and $r.Tag.Expanded) {
            $r.Tag.Expanded = $false
            $any = $true
        }
    }
    if ($any) { Rebuild-GridWithExpansion }
}

function Save-GridToStore {
    $rows = New-Object System.Collections.ArrayList
    foreach ($r in $grid.Rows) {
        if ($r.IsNewRow -or (Test-IsChildRow $r)) { continue }
        $ip = $r.Cells["IP"].Value
        if ([string]::IsNullOrWhiteSpace([string]$ip)) { continue }
        $port = $r.Cells["Port"].Value
        $user = $r.Cells["User"].Value
        [void]$rows.Add([pscustomobject]@{ IP = $ip; Port = $port; User = $user })
    }
    $script:hostsStore = @($rows)
    Save-HostsStore -AppDataDir $script:AppDataDir -Rows $script:hostsStore
}

function Get-CheckedTargets {
    $rows = New-Object System.Collections.ArrayList
    foreach ($r in $grid.Rows) {
        if ($r.IsNewRow -or (Test-IsChildRow $r)) { continue }
        if ([bool]$r.Cells["Sel"].Value) {
            # RowKey (не индекс строки!) - раздаём заново на каждый прогон и сразу вешаем на Tag
            # строки грида свежий агрегат. Индекс строки не годится, потому что во время скана
            # можно раскрыть/свернуть ДРУГУЮ строку-диапазон (см. новую возможность раскрывать
            # прямо по ходу заполнения) - Rebuild-GridWithExpansion пересобирает Rows, индексы
            # съезжают, а вот Tag-объект с RowKey остаётся тем же самым и переживает пересборку.
            $rowKey = [Guid]::NewGuid().ToString()
            # Results - List, а не обычный массив @() - см. подробный комментарий в таймере
            # (Add_Tick) у $tag.Results.Add(...): при накоплении через "массив = массив + новое"
            # на каждый результат PowerShell пересоздаёт ВЕСЬ массив заново (массивы фиксированного
            # размера) - для диапазона с тысячами строк-пакетов это заметно грузило UI-поток и
            # тормозило отклик на клики (в т.ч. "Стоп") прямо во время скана.
            # OSIds/Hosts/IpAll/IpOk - HashSet'ы уникальных значений, пополняются ИНКРЕМЕНТАЛЬНО
            # в таймере по мере прихода результатов. Раньше OSIds/Hosts и счётчики уникальных IP
            # пересчитывались пайплайном "Select-Object -Unique по всему $tag.Results" на КАЖДОЕ
            # завершение хоста - для диапазона это O(все_накопленные_строки-пакеты) на каждый
            # завершившийся хост, та же O(n^2)-болезнь на UI-потоке, что уже чинили с накоплением
            # массивов и поиском строк грида, только в соседнем месте того же тика.
            $r.Tag = [pscustomobject]@{
                OSIds = (New-Object 'System.Collections.Generic.HashSet[string]')
                Hosts = (New-Object 'System.Collections.Generic.HashSet[string]')
                IpAll = (New-Object 'System.Collections.Generic.HashSet[string]')
                IpOk  = (New-Object 'System.Collections.Generic.HashSet[string]')
                Results = (New-Object 'System.Collections.Generic.List[object]')
                Expanded = $false
                RowKey = $rowKey
            }
            [void]$rows.Add([pscustomobject]@{ IP = $r.Cells["IP"].Value; Port = $r.Cells["Port"].Value; User = $r.Cells["User"].Value; RowKey = $rowKey })
        }
    }
    return @($rows)
}

# ---------- Загрузка списка серверов из профиля ----------
$script:hostsStore = @(Load-HostsStore -AppDataDir $script:AppDataDir)
Refresh-GridFromStore

# ========================================================================================
# Диалог "Добавить сервер(а)" - поддерживает вставку сразу нескольких строк
# ========================================================================================

$btnAdd.Add_Click({
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Добавить сервер(а)"
    $dlg.Size = New-Object System.Drawing.Size(460, 320)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $lbl1 = New-Object System.Windows.Forms.Label
    $lbl1.Text = "По одному адресу на строку - одиночный IP, диапазон (10.0.0.5-10.0.0.20) или CIDR (10.0.0.0/24).`r`nМожно через запятую добавить порт и логин: 10.0.0.5,2222,admin - иначе берутся поля ниже."
    $lbl1.Location = New-Object System.Drawing.Point(10, 10)
    $lbl1.Size = New-Object System.Drawing.Size(430, 40)

    $txtBulk = New-Object System.Windows.Forms.TextBox
    $txtBulk.Multiline = $true
    $txtBulk.ScrollBars = "Vertical"
    $txtBulk.Location = New-Object System.Drawing.Point(10, 55)
    $txtBulk.Size = New-Object System.Drawing.Size(430, 130)
    $txtBulk.AcceptsReturn = $true

    $lbl2 = New-Object System.Windows.Forms.Label
    $lbl2.Text = "Порт по умолчанию:"
    $lbl2.Location = New-Object System.Drawing.Point(10, 196)
    $lbl2.AutoSize = $true
    $txtPort = New-Object System.Windows.Forms.TextBox
    $txtPort.Text = "22"
    $txtPort.Location = New-Object System.Drawing.Point(150, 193)
    $txtPort.Size = New-Object System.Drawing.Size(60, 24)

    $lbl3 = New-Object System.Windows.Forms.Label
    $lbl3.Text = "Логин по умолчанию:"
    $lbl3.Location = New-Object System.Drawing.Point(230, 196)
    $lbl3.AutoSize = $true
    $txtUser = New-Object System.Windows.Forms.TextBox
    $txtUser.Text = "root"
    $txtUser.Location = New-Object System.Drawing.Point(370, 193)
    $txtUser.Size = New-Object System.Drawing.Size(70, 24)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "Добавить"
    $btnOk.Location = New-Object System.Drawing.Point(10, 235)
    $btnOk.Size = New-Object System.Drawing.Size(110, 30)
    $btnOk.DialogResult = "OK"
    Set-ButtonStyle -Button $btnOk -BackColor $btnPositiveBackColor -Bold

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "Отмена"
    $btnCancel.Location = New-Object System.Drawing.Point(130, 235)
    $btnCancel.Size = New-Object System.Drawing.Size(110, 30)
    $btnCancel.DialogResult = "Cancel"
    Set-ButtonStyle -Button $btnCancel

    $dlg.Controls.AddRange([System.Windows.Forms.Control[]]@($lbl1, $txtBulk, $lbl2, $txtPort, $lbl3, $txtUser, $btnOk, $btnCancel))
    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel

    if ($dlg.ShowDialog() -eq "OK") {
        $defPort = 22
        [void][int]::TryParse($txtPort.Text.Trim(), [ref]$defPort)
        if ($defPort -le 0) { $defPort = 22 }
        $defUser = if ($txtUser.Text.Trim()) { $txtUser.Text.Trim() } else { "root" }

        $lines = $txtBulk.Text -split "`r`n|`n"
        $added = 0
        $failed = New-Object System.Collections.ArrayList
        # Копим новые строки отдельно и добавляем в грид одним разом через Refresh-GridFromStore -
        # поштучный $grid.Rows.Add() в цикле по нескольку десятков строк не всегда полностью
        # прорисовывался (отображались только последние добавленные), хотя данные сохранялись
        # корректно. Полная перерисовка из хранилища работает надёжно (так же, как при запуске).
        $newRows = New-Object System.Collections.ArrayList
        $dupCount = 0
        $seenKeys = New-Object System.Collections.Generic.HashSet[string]
        foreach ($r in $script:hostsStore) { [void]$seenKeys.Add(("{0}|{1}|{2}" -f $r.IP, $r.Port, $r.User)) }
        foreach ($line in $lines) {
            $t = $line.Trim()
            if ([string]::IsNullOrWhiteSpace($t)) { continue }
            $parts = $t -split ','
            $ipRaw = $parts[0].Trim()
            $portVal = $defPort
            $userVal = $defUser
            if ($parts.Count -ge 2 -and $parts[1].Trim()) { [void][int]::TryParse($parts[1].Trim(), [ref]$portVal) }
            if ($parts.Count -ge 3 -and $parts[2].Trim()) { $userVal = $parts[2].Trim() }

            $check = Expand-IpField -raw $ipRaw -MaxRangeExpand 50000
            if ($check.Count -eq 0) {
                [void]$failed.Add($ipRaw)
                continue
            }
            $key = "{0}|{1}|{2}" -f $ipRaw, $portVal, $userVal
            if (-not $seenKeys.Add($key)) {
                $dupCount++
                continue
            }
            [void]$newRows.Add([pscustomobject]@{ IP = $ipRaw; Port = $portVal; User = $userVal })
            $added++
        }
        if ($added -gt 0) {
            $script:hostsStore = @($script:hostsStore + $newRows)
            Save-HostsStore -AppDataDir $script:AppDataDir -Rows $script:hostsStore
            Refresh-GridFromStore
        }
        if ($failed.Count -gt 0 -or $dupCount -gt 0) {
            $msg = "Добавлено: $added"
            if ($dupCount -gt 0) { $msg += "`r`nПропущено дубликатов: $dupCount" }
            if ($failed.Count -gt 0) { $msg += "`r`nНе удалось разобрать:`r`n" + ($failed -join "`r`n") }
            [System.Windows.Forms.MessageBox]::Show($form, $msg, "Добавление серверов", "OK", "Information") | Out-Null
        }
    }
})

$btnRemove.Add_Click({
    # Сначала сворачиваем всё - иначе можно случайно удалить дочернюю (виртуальную) строку
    # раскрытого диапазона, которой в hostsStore и не было.
    Collapse-AllRows
    for ($i = $grid.Rows.Count - 1; $i -ge 0; $i--) {
        $row = $grid.Rows[$i]
        if ($row.IsNewRow) { continue }
        if ([bool]$row.Cells["Sel"].Value) { $grid.Rows.RemoveAt($i) }
    }
    Save-GridToStore
})

# ---------- Экспорт/импорт списка серверов (CSV с заголовком IP,Port,User) ----------
# Пароли и кэш подключений в файл НЕ попадают - DPAPI привязан к учётке+машине и не переносим,
# после импорта на новом месте пароли вводятся заново через "Пароли...". Импорт ДОПОЛНЯЕТ
# текущий список с дедупликацией по тройке IP|Port|User (та же логика и тот же разбор адресов
# через Expand-IpField, что и в диалоге добавления), ничего не затирает.
$btnExportHosts.Add_Click({
    Save-GridToStore
    if ($script:hostsStore.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show($form, "Список серверов пуст - экспортировать нечего.", "Экспорт списка", "OK", "Information") | Out-Null
        return
    }
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Filter = "CSV-файлы (*.csv)|*.csv|Все файлы (*.*)|*.*"
    $dlg.FileName = "inventory-hosts.csv"
    $dlg.Title = "Экспорт списка серверов"
    if ($dlg.ShowDialog($form) -ne "OK") { return }
    try {
        $script:hostsStore | Select-Object IP, Port, User | Export-Csv -Path $dlg.FileName -NoTypeInformation -Encoding UTF8 -ErrorAction Stop
        [System.Windows.Forms.MessageBox]::Show($form, "Экспортировано строк: $($script:hostsStore.Count)`r`n$($dlg.FileName)`r`n`r`nПароли в файл не попадают - переносится только список серверов.", "Экспорт списка", "OK", "Information") | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show($form, "Не удалось сохранить файл:`r`n$($_.Exception.Message)", "Экспорт списка", "OK", "Error") | Out-Null
    }
})

$btnImportHosts.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = "CSV-файлы (*.csv)|*.csv|Все файлы (*.*)|*.*"
    $dlg.Title = "Импорт списка серверов"
    if ($dlg.ShowDialog($form) -ne "OK") { return }
    $rows = @()
    try {
        $rows = @(Import-Csv -Path $dlg.FileName -ErrorAction Stop)
    } catch {
        [System.Windows.Forms.MessageBox]::Show($form, "Не удалось прочитать файл:`r`n$($_.Exception.Message)", "Импорт списка", "OK", "Error") | Out-Null
        return
    }
    if ($rows.Count -eq 0 -or -not ($rows[0].PSObject.Properties.Name -contains 'IP')) {
        [System.Windows.Forms.MessageBox]::Show($form, "В файле нет данных с колонкой IP.`r`nОжидается CSV с заголовком IP,Port,User - такой создаёт кнопка `"Экспорт...`".", "Импорт списка", "OK", "Warning") | Out-Null
        return
    }
    # Фиксируем незакоммиченные правки грида перед слиянием, чтобы дедуп шёл по актуальному списку.
    Save-GridToStore
    $seenKeys = New-Object System.Collections.Generic.HashSet[string]
    foreach ($r in $script:hostsStore) { [void]$seenKeys.Add(("{0}|{1}|{2}" -f $r.IP, $r.Port, $r.User)) }
    $newRows = New-Object System.Collections.ArrayList
    $added = 0
    $dupCount = 0
    $failed = New-Object System.Collections.ArrayList
    foreach ($r in $rows) {
        $ipRaw = ([string]$r.IP).Trim()
        if ([string]::IsNullOrWhiteSpace($ipRaw)) { continue }
        $portVal = 22
        if (($r.PSObject.Properties.Name -contains 'Port') -and $r.Port) {
            [void][int]::TryParse(([string]$r.Port).Trim(), [ref]$portVal)
            if ($portVal -le 0) { $portVal = 22 }
        }
        $userVal = "root"
        if (($r.PSObject.Properties.Name -contains 'User') -and $r.User -and ([string]$r.User).Trim()) { $userVal = ([string]$r.User).Trim() }
        $check = Expand-IpField -raw $ipRaw -MaxRangeExpand 50000
        if ($check.Count -eq 0) {
            [void]$failed.Add($ipRaw)
            continue
        }
        $key = "{0}|{1}|{2}" -f $ipRaw, $portVal, $userVal
        if (-not $seenKeys.Add($key)) {
            $dupCount++
            continue
        }
        [void]$newRows.Add([pscustomobject]@{ IP = $ipRaw; Port = $portVal; User = $userVal })
        $added++
    }
    if ($added -gt 0) {
        $script:hostsStore = @($script:hostsStore + $newRows)
        Save-HostsStore -AppDataDir $script:AppDataDir -Rows $script:hostsStore
        Refresh-GridFromStore
    }
    $msg = "Импортировано: $added"
    if ($dupCount -gt 0) { $msg += "`r`nПропущено дубликатов: $dupCount" }
    if ($failed.Count -gt 0) {
        $preview = ($failed | Select-Object -First 10) -join "`r`n"
        if ($failed.Count -gt 10) { $preview += "`r`n..." }
        $msg += "`r`nНе удалось разобрать ($($failed.Count)):`r`n$preview"
    }
    [System.Windows.Forms.MessageBox]::Show($form, $msg, "Импорт списка", "OK", "Information") | Out-Null
})

# Перед массовой простановкой чекбоксов принудительно завершаем любое незакоммиченное
# редактирование текущей ячейки (EndEdit) - иначе если текущая ячейка ещё "в редактировании",
# отложенный коммит может откатить именно её значение уже ПОСЛЕ того, как мы всё проставили.
# Общая функция для кнопки "Отметить/снять все" и клика по заголовку колонки-чекбокса - раньше
# были две отдельные кнопки (отметить/снять), объединили в одну с переключением состояния.
function Toggle-AllChecked {
    $grid.EndEdit()
    $anyUnchecked = $false
    foreach ($row in $grid.Rows) { if (-not $row.IsNewRow -and -not (Test-IsChildRow $row) -and -not [bool]$row.Cells["Sel"].Value) { $anyUnchecked = $true } }
    foreach ($row in $grid.Rows) { if (-not $row.IsNewRow -and -not (Test-IsChildRow $row)) { $row.Cells["Sel"].Value = $anyUnchecked } }
}
$btnToggleAll.Add_Click({ Toggle-AllChecked })

$grid.Add_ColumnHeaderMouseClick({
    param($s, $e)
    # По имени колонки, а не по индексу 0 - индекс "Sel" сдвинулся, когда колонку "раскрыть"
    # перенесли левее неё; по имени это переживёт любой будущий порядок колонок.
    if ($grid.Columns[$e.ColumnIndex].Name -eq 'Sel') { Toggle-AllChecked }
})

# Чекбоксы в DataGridView по умолчанию коммитятся только когда фокус уходит с ячейки - форсируем
# немедленный коммит, чтобы "Отметить/снять все" и последующие клики сразу видели актуальное состояние.
$grid.Add_CurrentCellDirtyStateChanged({
    if ($grid.IsCurrentCellDirty) { $grid.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit) }
})

$grid.Add_CellEndEdit({
    param($s, $e)
    if ($grid.Columns[$e.ColumnIndex].Name -in @('IP', 'Port', 'User')) { Save-GridToStore }
})

# Отметка по ОС применяется сразу при выборе значения в списке - отдельная кнопка "Отметить"
# только заставляла ждать лишнего клика.
$cmbOsFilter.Add_SelectedIndexChanged({
    $sel = $cmbOsFilter.SelectedItem
    if (-not $sel) { return }
    $grid.EndEdit()
    foreach ($row in $grid.Rows) {
        if ($row.IsNewRow -or (Test-IsChildRow $row)) { continue }
        $tag = $row.Tag
        if ($tag -and $tag.OSIds -and ($tag.OSIds -contains $sel)) {
            $row.Cells["Sel"].Value = $true
        }
    }
})

# Клик по колонке "раскрыть диапазон" - показывает под строкой-диапазоном только успешные хосты
# (реальные IP/имя/ОС каждого) по отдельности. Разрешено и во время активного скана - строки
# ищутся таймером по Tag.RowKey, а не по индексу, так что раскрытие/сворачивание не мешает скану.
$grid.Add_CellClick({
    param($s, $e)
    if ($e.RowIndex -lt 0 -or $e.ColumnIndex -lt 0) { return }
    if ($grid.Columns[$e.ColumnIndex].Name -ne 'Expand') { return }
    # Раскрытие разрешено и во время активного скана - строка ищется через Tag.RowKey (см. таймер),
    # поэтому раскрытие/сворачивание ДРУГИХ строк по ходу скана на неё не влияет.
    $row = $grid.Rows[$e.RowIndex]
    if (Test-IsChildRow $row) { return }
    $tag = $row.Tag
    if (-not $tag -or -not ($tag.PSObject.Properties.Name -contains 'Expanded')) { return }
    if (-not $tag.Results -or $tag.Results.Count -eq 0) { return }
    $uniqueIpCount = @($tag.Results | Select-Object -ExpandProperty IP -Unique).Count
    if ($uniqueIpCount -le 1) { return }
    $okCount = @($tag.Results | Where-Object { $_.Status -eq 'OK' }).Count
    if ($okCount -eq 0) { return }
    $tag.Expanded = -not $tag.Expanded
    Rebuild-GridWithExpansion
})

# ========================================================================================
# Диалог "Пароли"
# ========================================================================================

$btnPasswords.Add_Click({
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Пароли"
    $dlg.Size = New-Object System.Drawing.Size(440, 230)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $poolNow = Get-PasswordPool -CredDir $script:CredDir

    $lblInfo = New-Object System.Windows.Forms.Label
    $lblInfo.Text = "Сейчас в пуле паролей: $($poolNow.Count)"
    $lblInfo.Location = New-Object System.Drawing.Point(10, 10)
    $lblInfo.AutoSize = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Пароль(и) - через запятую или точку с запятой, если несколько:"
    $lbl.Location = New-Object System.Drawing.Point(10, 35)
    $lbl.AutoSize = $true

    $txtPwd = New-Object System.Windows.Forms.TextBox
    $txtPwd.Location = New-Object System.Drawing.Point(10, 55)
    $txtPwd.Size = New-Object System.Drawing.Size(400, 24)
    $txtPwd.UseSystemPasswordChar = $true

    $chkReset = New-Object System.Windows.Forms.CheckBox
    $chkReset.Text = "Заменить весь пул (а не дополнить)"
    $chkReset.Location = New-Object System.Drawing.Point(10, 88)
    $chkReset.AutoSize = $true

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "Сохранить"
    $btnOk.Location = New-Object System.Drawing.Point(10, 125)
    $btnOk.Size = New-Object System.Drawing.Size(110, 28)
    $btnOk.DialogResult = "OK"
    Set-ButtonStyle -Button $btnOk -BackColor $btnPositiveBackColor -Bold

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "Закрыть"
    $btnCancel.Location = New-Object System.Drawing.Point(130, 125)
    $btnCancel.Size = New-Object System.Drawing.Size(100, 28)
    $btnCancel.DialogResult = "Cancel"
    Set-ButtonStyle -Button $btnCancel

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Text = "Пароли хранятся зашифрованно (DPAPI), привязаны к учётке Windows и этой машине."
    $lblNote.Location = New-Object System.Drawing.Point(10, 165)
    $lblNote.Size = New-Object System.Drawing.Size(400, 34)
    $lblNote.ForeColor = [System.Drawing.Color]::Gray

    $dlg.Controls.AddRange([System.Windows.Forms.Control[]]@($lblInfo, $lbl, $txtPwd, $chkReset, $btnOk, $btnCancel, $lblNote))
    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel

    if ($dlg.ShowDialog() -eq "OK") {
        $raw = $txtPwd.Text
        $txtPwd.Text = ""
        if ([string]::IsNullOrWhiteSpace($raw)) { return }
        $parts = $raw -split '[,;]+'
        $raw = $null
        $newOnes = @($parts | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' } | Select-Object -Unique)
        if ($newOnes.Count -eq 0) { return }
        $combined = @($newOnes)
        if (-not $chkReset.Checked) {
            $existing = Get-PasswordPool -CredDir $script:CredDir
            if ($existing.Count -gt 0) { $combined = @($existing + $newOnes | Select-Object -Unique) }
        }
        # try/catch - файловая операция в обработчике кнопки: диск/права/антивирус могут бросить
        # исключение, а необработанное исключение в обработчике события WinForms роняет всё
        # приложение. Пользователю в этом случае честно говорим, что пул НЕ сохранён.
        $savedOk = $true
        try { Save-PasswordPool -CredDir $script:CredDir -Passwords $combined | Out-Null } catch { $savedOk = $false }
        if ($savedOk) {
            [System.Windows.Forms.MessageBox]::Show($form, "Сохранено паролей в пуле: $($combined.Count)", "Готово", "OK", "Information") | Out-Null
        } else {
            [System.Windows.Forms.MessageBox]::Show($form, "Не удалось сохранить пул паролей (нет доступа на запись в профиль пользователя?). Пул НЕ изменён.", "Ошибка", "OK", "Error") | Out-Null
        }
    }
})

# ========================================================================================
# Тест соединения / Сканирование - через runspace pool + таймер (не блокирует окно)
# ========================================================================================

# scanResults - тоже List (см. подробности у $tag.Results выше и в Add_Tick) - за длинный скан
# сотен серверов это тысячи строк-пакетов, "массив += элемент" на каждый результат было бы той
# же O(n^2)-накопительной проблемой, только в масштабе всего прогона целиком, а не одного диапазона.
$script:currentJobState = $null
$script:currentMode = $null
$script:scanResults = New-Object 'System.Collections.Generic.List[object]'

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 250

function Set-ControlsEnabled {
    param([bool]$Enabled)
    $btnTest.Enabled = $Enabled
    $btnScan.Enabled = $Enabled
    $btnAdd.Enabled = $Enabled
    $btnRemove.Enabled = $Enabled
    $btnToggleAll.Enabled = $Enabled
    $btnExportHosts.Enabled = $Enabled
    $btnImportHosts.Enabled = $Enabled
    # Пауза/Стоп имеют смысл, только пока идёт прогон - т.е. ровно наоборот остальным кнопкам.
    # Плюс физически подменяют Тест/Сканировать в том же месте панели (см. комментарий у
    # $btnPause в месте создания) - прячем одну пару, показываем другую, а не просто Enabled.
    $btnPause.Enabled = -not $Enabled
    $btnStop.Enabled = -not $Enabled
    $btnTest.Visible = $Enabled
    $btnScan.Visible = $Enabled
    $btnPause.Visible = -not $Enabled
    $btnStop.Visible = -not $Enabled
    if ($Enabled) { $btnPause.Text = "Пауза" }
}

function Start-Run {
    param([bool]$TestOnly)

    # Сворачиваем все раскрытые диапазоны перед стартом - на случай, если что-то было раскрыто
    # от предыдущего прогона (сам по себе новый Get-CheckedTargets ниже это уже переживёт -
    # раскрытие теперь завязано на RowKey в Tag, а не на индекс строки - но начинать чище, чем
    # захламлять грид старыми дочерними строками из прошлого раза).
    Collapse-AllRows
    # Сбрасываем Tag ДО Get-CheckedTargets - тот сам выставит свежий Tag (с новым RowKey) на
    # отмеченных строках; если сделать это ПОСЛЕ, свежие RowKey у отмеченных строк затрутся в $null.
    foreach ($r in $grid.Rows) { if (-not $r.IsNewRow) { $r.Tag = $null } }

    $targets = Get-CheckedTargets
    if ($targets.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show($form, "Отметь хотя бы один сервер галочкой в списке.", "Нет целей", "OK", "Warning") | Out-Null
        return
    }

    $flatTargets = Expand-HostRows -Rows $targets -MaxRangeExpand 50000
    if ($flatTargets.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show($form, "Не удалось разобрать ни одного адреса из отмеченных строк.", "Ошибка", "OK", "Warning") | Out-Null
        return
    }

    $poolNow = Get-PasswordPool -CredDir $script:CredDir
    $hasAnyCache = $false
    foreach ($ft in $flatTargets) {
        if (Get-HostPassword -CredDir $script:CacheDir -Ip $ft.IP -UserName $ft.User) { $hasAnyCache = $true; break }
    }
    if ($poolNow.Count -eq 0 -and -not $hasAnyCache) {
        [System.Windows.Forms.MessageBox]::Show($form, "Нет ни одного пароля в пуле и нет закэшированных подключений.`r`nСначала нажми 'Пароли...'.", "Нет паролей", "OK", "Warning") | Out-Null
        return
    }

    if (-not (Ensure-PoshSSH)) {
        [System.Windows.Forms.MessageBox]::Show($form, "Модуль Posh-SSH не установлен и не удалось поставить автоматически (нет интернета?). Установи вручную и перезапусти программу.", "Ошибка", "OK", "Error") | Out-Null
        return
    }

    Set-ControlsEnabled -Enabled $false
    $btnPause.Text = "Пауза"
    $script:currentMode = if ($TestOnly) { 'test' } else { 'scan' }
    $script:scanResults = New-Object 'System.Collections.Generic.List[object]'
    $txtLog.Clear()
    Update-LogEmptyState
    $progressBar.Minimum = 0
    $progressBar.Maximum = [Math]::Max(1, $flatTargets.Count)
    $progressBar.Value = 0
    $lblProgress.Text = "0 / $($flatTargets.Count) (0%)"

    $effectivePattern = if ($script:patternIsPlaceholder) { "" } else { $txtPattern.Text }
    $linuxCmd = Get-LinuxInventoryCommand -SoftwarePattern $effectivePattern -TestOnly $TestOnly

    Save-MaxParallel
    # Save-CmdTimeout перед чтением - валидирует/зажимает значение в границы и сохраняет в
    # настройки, как и Save-MaxParallel строкой выше (на случай, если фокус ещё в поле и
    # Add_Leave не сработал).
    Save-CmdTimeout
    $script:currentJobState = New-InventoryScanJob -Targets $flatTargets -CommonSourceText $script:CommonSourceText `
        -ConnectTimeoutSec 5 -CommandTimeoutSec ([int]$txtCmdTimeout.Text) -SkipPortCheck $false -TestOnly $TestOnly `
        -LinuxCommand $linuxCmd -CredDir $script:CredDir -CacheDir $script:CacheDir -PoolPasswords $poolNow `
        -MaxParallel ([int]$txtMaxParallel.Text)

    Append-Log ("Запущено: {0}. Потоков: {1}." -f $flatTargets.Count, [int]$txtMaxParallel.Text)
    $timer.Start()
}

$timer.Add_Tick({
    if (-not $script:currentJobState) { $timer.Stop(); return }

    $completed = Receive-InventoryScanJobs -JobState $script:currentJobState

    # Карта RowKey -> строка грида строится ОДИН раз за тик, а не на каждый завершившийся хост -
    # раньше строку искали линейным проходом по $grid.Rows (плюс рефлексия через
    # PSObject.Properties.Name) НА КАЖДЫЙ элемент $completed. При большом числе потоков и,
    # соответственно, многих завершениях за один 250-мс тик это давало O(число_завершений x
    # число_строк) с рефлексией внутри - и заметно подвешивало UI-поток, из-за чего клики (в т.ч.
    # по "Стоп") могли отрабатывать только через несколько секунд. Тут же тот же проход, но один
    # раз за тик, а дальше поиск по хэш-таблице - O(1) без рефлексии на каждый хост.
    $rowByKey = @{}
    if ($completed.Count -gt 0) {
        foreach ($row in $grid.Rows) {
            if ($row.IsNewRow -or (Test-IsChildRow $row)) { continue }
            if ($row.Tag -and ($row.Tag.PSObject.Properties.Name -contains 'RowKey') -and $row.Tag.RowKey) {
                $rowByKey[$row.Tag.RowKey] = $row
            }
        }
    }

    # Если во время скана раскрыта строка-диапазон, а по этому же диапазону приходят новые
    # результаты - список дочерних строк под ней нужно пересобрать (см. $needsExpandRebuild
    # ниже), иначе новые хосты в уже раскрытом диапазоне не появятся, пока строку не свернуть
    # и не развернуть заново вручную (Rebuild-GridWithExpansion сама её не вызывала).
    $needsExpandRebuild = $false
    foreach ($c in $completed) {
        $progressBar.Value = [Math]::Min($progressBar.Value + 1, $progressBar.Maximum)
        foreach ($le in $c.LogEntries) { Append-Log ("[{0}] {1}" -f $le.Level, $le.Message) }
        # .Add(...), а не "массив += элемент" - см. подробный комментарий у объявления
        # $script:scanResults выше (та же O(n^2)-накопительная проблема, тут в масштабе всего скана).
        foreach ($row in $c.Rows) { $script:scanResults.Add($row) }

        $gridRow = $null
        if ($c.RowKey -and $rowByKey.ContainsKey($c.RowKey)) { $gridRow = $rowByKey[$c.RowKey] }
        if ($gridRow) {
            $tag = $gridRow.Tag
            # .Add(...) в цикле, а не "массив = массив + новые строки" - та же причина, что и у
            # $script:scanResults (см. выше) - на диапазон с тысячами строк-пакетов пересоздание
            # всего массива на каждое завершение реально ощутимо грузило UI-поток.
            # Тут же инкрементально пополняются HashSet'ы уникальных значений (создаются в
            # Get-CheckedTargets, там же подробный комментарий, почему НЕ пересчитывать их
            # пайплайном -Unique по всему Results на каждое завершение).
            foreach ($nr in $c.Rows) {
                $tag.Results.Add($nr)
                if ($nr.IP) {
                    [void]$tag.IpAll.Add([string]$nr.IP)
                    if ($nr.Status -eq 'OK') { [void]$tag.IpOk.Add([string]$nr.IP) }
                }
                if ($nr.OSId) { [void]$tag.OSIds.Add([string]$nr.OSId) }
                if ($nr.Host) { [void]$tag.Hosts.Add([string]$nr.Host) }
            }

            # ВАЖНО: $tag.Results - это строки РЕЗУЛЬТАТА, а не хосты - при скане на один успешный
            # IP приходится по строке НА КАЖДЫЙ найденный пакет (Results.Count тут - это тысячи
            # пакетов, а не тысячи хостов). Раньше "OK: N/M" в статусе строки-диапазона считался
            # по этим строкам-пакетам напрямую - отсюда и вопрос "что значат эти цифры", число
            # получалось непонятным (не билось с реальным числом адресов в диапазоне). Считаем
            # по уникальным IP (наборы IpAll/IpOk) - тогда "OK: N/M" значит буквально "N хостов
            # из M ответили успешно".
            $uniqueTotal = $tag.IpAll.Count
            $uniqueOk = $tag.IpOk.Count
            if ($uniqueTotal -le 1) {
                if ($tag.Results.Count -gt 0) {
                    $only = $tag.Results[0]
                    $gridRow.Cells["Status"].Value = $only.Status
                    $gridRow.Cells["OS"].Value = $only.OS
                    $gridRow.Cells["Host"].Value = $only.Host
                }
            } else {
                $gridRow.Cells["Status"].Value = "OK: $uniqueOk/$uniqueTotal"
                # @($set)[0] только при Count -eq 1 - копирование множества из одного элемента,
                # дёшево (у HashSet нет индексатора, поэтому не $tag.OSIds[0]).
                $gridRow.Cells["OS"].Value = if ($tag.OSIds.Count -eq 1) { @($tag.OSIds)[0] } elseif ($tag.OSIds.Count -gt 1) { "неск. ОС" } else { "" }
                # Для диапазона с несколькими хостами колонку "Имя сервера" не заполняем текстом
                # вида "N хостов" - это просто дублирует число из "OK: N/M" другими словами и
                # ничего не добавляет. Конкретные имена смотрим через раскрытие строки (▶).
                $gridRow.Cells["Host"].Value = if ($tag.Hosts.Count -eq 1) { @($tag.Hosts)[0] } else { "" }
            }

            # Значок раскрытия выставляем прямо тут, на каждом тике, а не только по завершении
            # всего прогона - чтобы диапазон можно было раскрыть и посмотреть уже готовые хосты,
            # пока остальные диапазоны ещё сканируются. Учитываем текущее Expanded, чтобы не
            # затирать "▼" на "▶" у уже раскрытой строки.
            $eligibleNow = $uniqueTotal -gt 1 -and $uniqueOk -gt 0
            $gridRow.Cells["Expand"].Value = if (-not $eligibleNow) { "" } elseif ($tag.Expanded) { [char]0x25BC } else { [char]0x25B6 }

            # Строка уже раскрыта, и в неё только что легли новые результаты - дочерние строки
            # под ней устарели, пересборка нужна. Делаем это ОДИН раз после всего foreach (см.
            # ниже), а не на каждый $c - Rebuild-GridWithExpansion и так пересобирает весь грид
            # целиком по текущим Tag/ячейкам, повторять её на каждый отдельный результат незачем.
            if ($tag.Expanded) { $needsExpandRebuild = $true }
        }
    }

    # Пересборка ВСЕГО грида (Rebuild-GridWithExpansion) - не самая дешёвая операция сама по себе;
    # при активном скане с раскрытым диапазоном она могла бы запускаться на каждом тике (каждые
    # 250 мс), пока в этот диапазон продолжают падать результаты - при большом числе потоков это
    # тоже ощутимая добавка к нагрузке на UI-поток. Ограничиваем её раз в секунду - раскрытый
    # список всё равно обновляется практически сразу для человека, а нагрузка на поток UI ограничена.
    if ($needsExpandRebuild) {
        $nowUtc = [DateTime]::UtcNow
        if (-not $script:LastExpandRebuildUtc -or ($nowUtc - $script:LastExpandRebuildUtc).TotalMilliseconds -ge 1000) {
            Rebuild-GridWithExpansion
            $script:LastExpandRebuildUtc = $nowUtc
        }
    }

    if ($completed.Count -gt 0) {
        $pct = if ($progressBar.Maximum -gt 0) { [Math]::Round((100.0 * $progressBar.Value) / $progressBar.Maximum) } else { 0 }
        $lblProgress.Text = "{0} / {1} ({2}%)" -f $progressBar.Value, $progressBar.Maximum, $pct
    }

    # Проверяем и Jobs (активные), и Pending (ещё не запущенные из очереди) - на паузе Jobs может
    # опустеть (текущие доработали), но Pending не пуст, и это НЕ конец прогона.
    if ($script:currentJobState.Jobs.Count -eq 0 -and $script:currentJobState.Pending.Count -eq 0) {
        $timer.Stop()
        Close-InventoryScanJob -JobState $script:currentJobState
        $script:currentJobState = $null

        # Прогон закончился - больше тиков не будет, а значит и шанса "догнать" пересборку,
        # если её только что придержал секундный троттлинг выше (see $needsExpandRebuild). Раз
        # скан всё равно завершён, троттлинг тут ни к чему - досчитываем список раскрытого
        # диапазона финально, без ограничения по времени.
        if ($needsExpandRebuild) { Rebuild-GridWithExpansion }

        $osList = @($script:scanResults | Where-Object { $_.OSId } | Select-Object -ExpandProperty OSId -Unique | Sort-Object)
        $cmbOsFilter.Items.Clear()
        foreach ($o in $osList) { [void]$cmbOsFilter.Items.Add($o) }

        Set-ControlsEnabled -Enabled $true

        # Значок "раскрыть" уже выставлен по ходу скана (см. таймер выше, на каждом тике) - тут
        # пересчитывать его не нужно.

        # Сводка по статусам в разрезе уникальных IP (не строк - в скане на 1 IP много строк-пакетов).
        $byIpStatus = $script:scanResults | Group-Object IP | ForEach-Object { $_.Group[0].Status }
        $statusCounts = $byIpStatus | Group-Object | Sort-Object Count -Descending
        $summaryText = ($statusCounts | ForEach-Object { "{0}: {1}" -f $_.Name, $_.Count }) -join ', '
        Append-Log ("Итого хостов: {0}. {1}" -f $byIpStatus.Count, $summaryText)

        if ($script:currentMode -eq 'scan') {
            Save-ScanReports -Results $script:scanResults
        } else {
            Append-Log ("Тест завершён.")
        }
    }
})

$btnTest.Add_Click({ Start-Run -TestOnly $true })
$btnScan.Add_Click({ Start-Run -TestOnly $false })

$btnPause.Add_Click({
    if (-not $script:currentJobState) { return }
    if ($script:currentJobState.Paused) {
        $script:currentJobState.Paused = $false
        $btnPause.Text = "Пауза"
        Append-Log "Сканирование продолжено."
    } else {
        $script:currentJobState.Paused = $true
        $btnPause.Text = "Продолжить"
        Append-Log "Сканирование приостановлено (уже запущенные подключения доработают)."
    }
})

$btnStop.Add_Click({
    if (-not $script:currentJobState) { return }
    $confirm = [System.Windows.Forms.MessageBox]::Show($form, "Остановить сканирование?`r`nОставшиеся в очереди адреса опрошены не будут, результаты по уже обработанным серверам сохранятся.", "Остановка сканирования", "YesNo", "Question")
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Stop-InventoryScanJob -JobState $script:currentJobState
    Append-Log "Сканирование остановлено пользователем."
})

# ========================================================================================
# Отчёты (CSV/JSON/XLSX) - сохраняются в $script:ReportsDir (Документы\InventoryLinux), а не
# рядом с exe - иначе если exe лежит на рабочем столе, отчёты сыпались бы туда же.
# ========================================================================================

# Отчёты лежат папками по дате скана (yyyy-MM-dd) внутри $script:ReportsDir - поэтому чистка
# старых отчётов работает на уровне ЦЕЛЫХ папок, а не отдельных файлов внутри них.
function Get-ReportDateFolders {
    if (-not (Test-Path $script:ReportsDir)) { return @() }
    return @(Get-ChildItem -Path $script:ReportsDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' })
}

# Общая функция для ручного удаления (диалог "Удалить старые отчёты...") и автоочистки при
# старте - три режима: всё, всё кроме сегодняшних, старше N дней. -WhatIf только считает
# подходящие папки, ничего не удаляет - используется для предпоказа перед подтверждением
# (без него превью само по себе уже удаляло бы папки до того, как пользователь нажал "Да").
function Remove-OldReportFolders {
    param([switch]$All, [switch]$ExceptToday, [int]$OlderThanDays = 0, [switch]$WhatIf)
    $todayStr = Get-Date -Format 'yyyy-MM-dd'
    $dirs = Get-ReportDateFolders
    $toDelete = @()
    if ($All) {
        $toDelete = $dirs
    } elseif ($ExceptToday) {
        $toDelete = $dirs | Where-Object { $_.Name -ne $todayStr }
    } elseif ($OlderThanDays -gt 0) {
        $cutoff = (Get-Date).Date.AddDays(-$OlderThanDays)
        $toDelete = $dirs | Where-Object {
            $d = [DateTime]::MinValue
            [DateTime]::TryParseExact($_.Name, 'yyyy-MM-dd', $null, [System.Globalization.DateTimeStyles]::None, [ref]$d) -and $d -lt $cutoff
        }
    }
    $deleted = 0; $errors = 0
    if (-not $WhatIf) {
        foreach ($d in $toDelete) {
            try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop; $deleted++ } catch { $errors++ }
        }
    }
    return [pscustomobject]@{ Total = $toDelete.Count; Deleted = $deleted; Errors = $errors; Names = @($toDelete | ForEach-Object { $_.Name }) }
}

function Save-ScanReports {
    param($Results)

    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    # Отчёты кладём в подпапку с датой сканирования - удобно находить/чистить старые прогоны.
    $reportsDir = Join-Path $script:ReportsDir (Get-Date -Format 'yyyy-MM-dd')
    # try/catch с -ErrorAction Stop: Save-ScanReports вызывается из тика таймера (UI-поток), а
    # "Документы" могут быть перенаправлены на недоступный сетевой ресурс (folder redirection на
    # серверах - обычное дело) - без обработки это либо молча оставит отчёты несохранёнными,
    # либо уронит обработчик. Пишем причину в лог и выходим, результаты остаются на экране.
    try {
        if (-not (Test-Path $reportsDir)) { New-Item -ItemType Directory -Path $reportsDir -Force -ErrorAction Stop | Out-Null }
    } catch {
        Append-Log ("[ERR] Не удалось создать папку отчётов {0}: {1}" -f $reportsDir, $_.Exception.Message)
        return
    }
    $csvPath  = Join-Path $reportsDir "inventory-$timestamp.csv"
    $jsonPath = Join-Path $reportsDir "inventory-$timestamp.json"
    $xlsxPath = Join-Path $reportsDir "inventory-$timestamp.xlsx"

    try {
        $Results | Sort-Object IP, Package | Export-Csv -NoTypeInformation -Encoding UTF8 -Path $csvPath
        $Results | ConvertTo-Json -Depth 4 | Out-File -Encoding UTF8 -FilePath $jsonPath
    } catch {
        Append-Log ("[ERR] Не удалось сохранить CSV/JSON: {0}" -f $_.Exception.Message)
    }

    if (-not (Get-Module -ListAvailable -Name ImportExcel)) {
        try { Install-Module -Name ImportExcel -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop } catch { }
    }
    if (Get-Module -ListAvailable -Name ImportExcel) {
        Import-Module ImportExcel -ErrorAction SilentlyContinue
        try {
            $summary = $Results | Group-Object IP | ForEach-Object {
                $grp = $_.Group
                $first = $grp[0]
                $pkgCount = @($grp | Where-Object { $_.Package -and $_.Package -ne '(не найдено)' }).Count
                [pscustomobject]@{
                    IP = $_.Name; Host = $first.Host; User = $first.User; OSId = $first.OSId; OS = $first.OS
                    PkgManager = $first.PkgManager; PackageCount = $pkgCount; Status = $first.Status; Note = $first.Note
                }
            }
            # Подсветка статуса цветом - раньше был голый AutoFilter без какого-либо визуального
            # выделения проблемных строк, приходилось руками искать не-OK по всей колонке.
            $condStatus = @(
                New-ConditionalText -Text 'OK' -BackgroundColor LightGreen -ConditionalTextColor DarkGreen
                New-ConditionalText -Text 'NoSSH' -BackgroundColor LightPink -ConditionalTextColor DarkRed
                New-ConditionalText -Text 'NoCredentials' -BackgroundColor LightPink -ConditionalTextColor DarkRed
                New-ConditionalText -Text 'AuthFailed' -BackgroundColor LightPink -ConditionalTextColor DarkRed
                New-ConditionalText -Text 'CmdError' -BackgroundColor LightPink -ConditionalTextColor DarkRed
            )
            $summary | Sort-Object OSId, OS, IP | Export-Excel -Path $xlsxPath -WorksheetName 'Summary' -AutoSize -FreezeTopRow -BoldTopRow -TableStyle Medium2 -ConditionalText $condStatus

            $usedSheetNames = New-Object System.Collections.Generic.HashSet[string]
            $osGroups = $Results | Where-Object { $_.Package -and $_.Package -ne '(не найдено)' } | Group-Object OSId
            foreach ($grp in $osGroups) {
                $osIdLabel = if ($grp.Name) { $grp.Name } else { "unknown" }
                $rows = $grp.Group | Select-Object IP, Host, OS, Package, Version, Arch | Sort-Object IP, Package
                $sheetName = ($osIdLabel -replace '[\[\]\*/\\\?:]', '_').Trim()
                if ($sheetName.Length -gt 31) { $sheetName = $sheetName.Substring(0, 31) }
                if ([string]::IsNullOrWhiteSpace($sheetName)) { $sheetName = "OS" }
                $baseName = $sheetName
                $suffix = 1
                while (-not $usedSheetNames.Add($sheetName)) {
                    $suffix++
                    $cut = 31 - ($suffix.ToString().Length + 1)
                    $sheetName = ($baseName.Substring(0, [Math]::Min($cut, $baseName.Length))) + "_" + $suffix
                }
                $rows | Export-Excel -Path $xlsxPath -WorksheetName $sheetName -AutoSize -FreezeTopRow -BoldTopRow -TableStyle Medium9
            }
            Append-Log ("Excel-отчёт: {0} (листов по дистрибутиву: {1})" -f $xlsxPath, $osGroups.Count)
        } catch {
            Append-Log ("[WARN] Не удалось построить xlsx: {0}. CSV/JSON сохранены." -f $_.Exception.Message)
        }
    } else {
        Append-Log "[WARN] Модуль ImportExcel недоступен (нет интернета) - только CSV/JSON."
    }

    $script:LastReportsDir = $reportsDir
    $ok = @($Results | Where-Object { $_.Status -eq 'OK' }).Count
    $total = @($Results | Select-Object -ExpandProperty IP -Unique).Count
    Append-Log ("Готово. Серверов: {0}, успешно: {1}. Отчёты: {2}" -f $total, $ok, $reportsDir)
    [System.Windows.Forms.MessageBox]::Show($form, "Сканирование завершено.`r`nОтчёты сохранены в:`r`n$reportsDir", "Готово", "OK", "Information") | Out-Null
}

$btnOpenReports.Add_Click({
    $dir = $script:LastReportsDir
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = $script:ReportsDir }
    if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
        [System.Windows.Forms.MessageBox]::Show($form, "Папка с отчётами не найдена:`r`n$dir", "InventoryLinux", "OK", "Warning") | Out-Null
        return
    }
    Start-Process -FilePath "explorer.exe" -ArgumentList ('"' + $dir + '"')
})

$btnDeleteReports.Add_Click({
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Удалить старые отчёты"
    $dlg.Size = New-Object System.Drawing.Size(400, 240)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $rbOlder = New-Object System.Windows.Forms.RadioButton
    $rbOlder.Text = "Старше, чем (дней):"
    $rbOlder.Location = New-Object System.Drawing.Point(15, 15)
    $rbOlder.AutoSize = $true
    $rbOlder.Checked = $true

    $numDays = New-Object System.Windows.Forms.NumericUpDown
    $numDays.Location = New-Object System.Drawing.Point(190, 13)
    $numDays.Size = New-Object System.Drawing.Size(60, 24)
    $numDays.Minimum = 1
    $numDays.Maximum = 3650
    $numDays.Value = 30

    $rbExceptToday = New-Object System.Windows.Forms.RadioButton
    $rbExceptToday.Text = "Все, кроме сегодняшних"
    $rbExceptToday.Location = New-Object System.Drawing.Point(15, 45)
    $rbExceptToday.AutoSize = $true

    $rbAll = New-Object System.Windows.Forms.RadioButton
    $rbAll.Text = "Все отчёты"
    $rbAll.Location = New-Object System.Drawing.Point(15, 75)
    $rbAll.AutoSize = $true

    $lblInfo = New-Object System.Windows.Forms.Label
    $lblInfo.Text = "Отчёты хранятся папками по дате скана в:`r`n$($script:ReportsDir)"
    $lblInfo.Location = New-Object System.Drawing.Point(15, 105)
    $lblInfo.Size = New-Object System.Drawing.Size(355, 40)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "Удалить"
    $btnOk.Location = New-Object System.Drawing.Point(205, 155)
    $btnOk.Size = New-Object System.Drawing.Size(80, 28)
    $btnOk.DialogResult = "OK"
    Set-ButtonStyle -Button $btnOk -BackColor $btnDangerBackColor -Bold

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "Отмена"
    $btnCancel.Location = New-Object System.Drawing.Point(290, 155)
    $btnCancel.Size = New-Object System.Drawing.Size(80, 28)
    $btnCancel.DialogResult = "Cancel"
    Set-ButtonStyle -Button $btnCancel

    $dlg.Controls.AddRange([System.Windows.Forms.Control[]]@($rbOlder, $numDays, $rbExceptToday, $rbAll, $lblInfo, $btnOk, $btnCancel))
    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel

    if ($dlg.ShowDialog() -ne "OK") { return }

    if ($rbAll.Checked) { $res = Remove-OldReportFolders -All -WhatIf }
    elseif ($rbExceptToday.Checked) { $res = Remove-OldReportFolders -ExceptToday -WhatIf }
    else { $res = Remove-OldReportFolders -OlderThanDays ([int]$numDays.Value) -WhatIf }

    if ($res.Total -eq 0) {
        [System.Windows.Forms.MessageBox]::Show($form, "Подходящих папок с отчётами не найдено.", "Удаление отчётов", "OK", "Information") | Out-Null
        return
    }

    $preview = ($res.Names | Select-Object -First 15) -join "`r`n"
    if ($res.Names.Count -gt 15) { $preview += "`r`n..." }
    $confirm = [System.Windows.Forms.MessageBox]::Show($form, "Будет удалено папок: $($res.Total)`r`n`r`n$preview`r`n`r`nПродолжить?", "Подтверждение удаления", "YesNo", "Warning")
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    $res = if ($rbAll.Checked) { Remove-OldReportFolders -All }
           elseif ($rbExceptToday.Checked) { Remove-OldReportFolders -ExceptToday }
           else { Remove-OldReportFolders -OlderThanDays ([int]$numDays.Value) }

    if ($res.Errors -gt 0) {
        [System.Windows.Forms.MessageBox]::Show($form, "Удалено: $($res.Deleted) из $($res.Total). Ошибок: $($res.Errors) (папка могла быть занята/недоступна).", "Удаление отчётов", "OK", "Warning") | Out-Null
    } else {
        [System.Windows.Forms.MessageBox]::Show($form, "Удалено папок: $($res.Deleted).", "Удаление отчётов", "OK", "Information") | Out-Null
    }
})

# ========================================================================================
$form.Add_Shown({
    $form.Activate()
    # Автоочистка (если включена галка) - молча, без подтверждений, старше 30 дней; результат
    # виден в логе, если было что удалять.
    if ($script:AppSettings.AutoCleanupReports) {
        $acRes = Remove-OldReportFolders -OlderThanDays 30
        if ($acRes.Total -gt 0) {
            Append-Log ("Автоочистка отчётов: удалено папок {0} из {1} (старше 30 дней)." -f $acRes.Deleted, $acRes.Total)
        }
    }
})

# Если окно закрыть крестиком прямо во время скана - до сих пор нигде не было кода, который
# останавливал бы уже открытый RunspacePool и запущенные SSH-пайплайны: закрытие окна просто
# завершало сообщение Application.Run, а сами runspace/пайплайны оставались висеть в фоне со
# своими сетевыми подключениями - процесс не завершался, оставался в диспетчере задач. При
# закрытии во время активного прогона делаем то же самое, что и кнопка "Стоп" (тоже неблокирующее,
# см. Stop-InventoryScanJob/Close-InventoryScanJob) - окно закрывается сразу же, а сама остановка
# runspace'ов доедет в фоне и уже не помешает процессу завершиться.
$form.Add_FormClosing({
    $timer.Stop()
    if ($script:currentJobState) {
        Stop-InventoryScanJob -JobState $script:currentJobState
        Close-InventoryScanJob -JobState $script:currentJobState
        $script:currentJobState = $null
    }
})

[System.Windows.Forms.Application]::Run($form)

# Подстраховка: если что-то из Posh-SSH/рансспейсов всё же успело завести не-фоновый поток
# (не через ThreadPool) до того, как окно закрылось - обычное завершение скрипта ждало бы такой
# поток и процесс так и остался бы висеть в диспетчере задач. Раз окно уже закрыто и заниматься
# больше нечем - завершаем процесс принудительно и сразу, а не полагаемся на то, что рантайм сам
# корректно "дождётся всех" и закроется.
[Environment]::Exit(0)
