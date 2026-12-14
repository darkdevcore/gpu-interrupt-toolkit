[CmdletBinding()]
param(
    [switch]$Apply,
    [ValidateRange(1,300)][int]$Seconds = 15,
    [ValidateRange(0,63)][int[]]$ExcludedCpu = @()
)
if (-not [Environment]::Is64BitProcess) { throw 'Требуется 64-битный PowerShell.' }
if ([Environment]::ProcessorCount -gt 64 -or @(Get-CimInstance Win32_Processor).Count -gt 1) { throw 'Эта версия поддерживает один процессор и до 64 логических CPU.' }

# Видеокарта -> самое свободное ядро.
# Замеряет реальную нагрузку каждого ядра (прерывания, DPC, общая загрузка) и ставит видеокарту
# на самое тихое. Пропускает ядро 0, ядро мыши/USB и любые ядра, к которым уже привязаны устройства.

# Ядра (номера CPU как в диспетчере задач), которые точно не трогать. 8 = мышь и USB.
$ExcludeCpus = @($ExcludedCpu)
# Сколько секунд замерять нагрузку
$MeasureSec = $Seconds

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
try { $Host.UI.RawUI.WindowTitle = 'GPU Interrupt Toolkit | by darkdevcore' } catch {}

$dir = Join-Path $PSScriptRoot '..\backups'
$enumRoot = 'SYSTEM\CurrentControlSet\Enum'
$LM       = [Microsoft.Win32.Registry]::LocalMachine
$affSub   = 'Device Parameters\Interrupt Management\Affinity Policy'

function Get-Aff([string]$inst) {
    try { $k = $LM.OpenSubKey("$enumRoot\$inst\$affSub") } catch { return $null }
    if ($null -eq $k) { return $null }
    try {
        $pol  = $k.GetValue('DevicePolicy')
        $raw  = $k.GetValue('AssignmentSetOverride')
        $mask = [UInt64]0
        if ($raw -is [byte[]]) {
            $n = [Math]::Min(8, $raw.Length)
            for ($b = 0; $b -lt $n; $b++) { $mask = $mask -bor (([UInt64]($raw[$b])) -shl (8 * $b)) }
        } elseif ($null -ne $raw) {
            $mask = [UInt64]$raw
        }
        return [pscustomobject]@{ Policy = $pol; Mask = $mask }
    } finally { $k.Close() }
}

function Cpus([UInt64]$m) {
    $r = @()
    for ($i = 0; $i -lt 64; $i++) { if ((($m -shr $i) -band 1) -ne 0) { $r += $i } }
    return ,$r
}

function DevName($d) { if ($d.FriendlyName) { $d.FriendlyName } else { $d.InstanceId } }

function Short($d) {
    switch ($d.Class) {
        'USB'      { return 'USB/мышь' }
        'Net'      { return 'сеть' }
        'HIDClass' { return 'мышь/клава' }
        'Mouse'    { return 'мышь' }
        'Keyboard' { return 'клавиатура' }
        'MEDIA'    { return 'звук' }
    }
    $s = DevName $d
    if ($s.Length -gt 22) { $s = $s.Substring(0, 22) + '…' }
    return $s
}

try {
    Write-Host ''
    Write-Host '============================================================' -ForegroundColor DarkCyan
    Write-Host '                 GPU INTERRUPT TOOLKIT' -ForegroundColor Cyan
    Write-Host '                      by darkdevcore' -ForegroundColor White
    Write-Host '============================================================' -ForegroundColor DarkCyan
    Write-Host '  Видеокарта -> подбор CPU для обработки прерываний' -ForegroundColor Gray
    Write-Host ''

    # ---------- Процессор и его ядра ----------
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $cores = @()
    $cs = @'
using System;
using System.Runtime.InteropServices;
using System.Collections.Generic;
public static class CpuTopo {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetLogicalProcessorInformationEx(int rel, IntPtr buf, ref uint len);
    public static string[] Cores() {
        uint len = 0;
        GetLogicalProcessorInformationEx(0, IntPtr.Zero, ref len);
        if (len == 0) return null;
        IntPtr buf = Marshal.AllocHGlobal((int)len);
        try {
            if (!GetLogicalProcessorInformationEx(0, buf, ref len)) return null;
            List<string> list = new List<string>();
            long off = 0;
            while (off < len) {
                IntPtr p = new IntPtr(buf.ToInt64() + off);
                int rel  = Marshal.ReadInt32(p, 0);
                int size = Marshal.ReadInt32(p, 4);
                if (size <= 0) break;
                if (rel == 0) {
                    byte eff   = Marshal.ReadByte(p, 9);
                    long mask  = Marshal.ReadInt64(p, 32);
                    short grp  = Marshal.ReadInt16(p, 40);
                    list.Add(grp + ";" + eff + ";" + ((ulong)mask).ToString());
                }
                off += size;
            }
            return list.ToArray();
        } finally { Marshal.FreeHGlobal(buf); }
    }
}
'@
    try {
        Add-Type -TypeDefinition $cs -ErrorAction Stop
        $idx = 0
        foreach ($s in [CpuTopo]::Cores()) {
            $p = $s.Split(';')
            if ([int]$p[0] -ne 0) { continue }
            $cores += [pscustomobject]@{ Index = $idx; Eff = [int]$p[1]; Mask = [UInt64]$p[2] }
            $idx++
        }
    } catch { $cores = @() }

    if ($cores.Count -eq 0) { throw 'Не удалось определить топологию CPU. Настройки не изменены.' }

    # время последнего изменения ключа реестра (чтобы понять, действует ли уже настройка)
    $rt = @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
public static class RegTime {
    [DllImport("advapi32.dll")]
    static extern int RegQueryInfoKey(SafeRegistryHandle h, IntPtr a, IntPtr b, IntPtr c, IntPtr d, IntPtr e,
        IntPtr f, IntPtr g, IntPtr i, IntPtr j, IntPtr k, out long t);
    public static long Get(RegistryKey key) {
        long t;
        return RegQueryInfoKey(key.Handle, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero,
            IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, out t) == 0 ? t : 0;
    }
}
'@
    $haveRegTime = $true
    try { Add-Type -TypeDefinition $rt -ErrorAction Stop } catch { $haveRegTime = $false }
    function Key-Time([string]$path) {
        if (-not $haveRegTime) { return $null }
        try { $k = $LM.OpenSubKey($path) } catch { return $null }
        if ($null -eq $k) { return $null }
        try {
            $t = [RegTime]::Get($k)
            if ($t -gt 0) { return [DateTime]::FromFileTime($t) } else { return $null }
        } catch { return $null } finally { $k.Close() }
    }

    $threads = 0; foreach ($c in $cores) { $threads += (Cpus $c.Mask).Count }
    $maxEff  = ($cores | Measure-Object -Property Eff -Maximum).Maximum
    $hybrid  = (($cores | Where-Object { $_.Eff -ne $maxEff }).Count -gt 0)
    Write-Host ("Процессор: {0}" -f $cpu.Name.Trim())
    Write-Host ("Ядер: {0}, потоков: {1}{2}" -f $cores.Count, $threads, $(if ($hybrid) { ' (есть P- и E-ядра)' } else { '' }))
    Write-Host ''

    # ---------- Устройства ----------
    $all  = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue)
    $pci  = @($all | Where-Object { $_.InstanceId -like 'PCI\*' })
    $gpus = @($pci | Where-Object { $_.Class -eq 'Display' })
    $nv   = @($gpus | Where-Object { $_.InstanceId -match 'VEN_10DE' })
    $amd  = @($gpus | Where-Object { $_.InstanceId -match 'VEN_1002' })
    if ($nv.Count -gt 0) { $gpus = $nv } elseif ($amd.Count -gt 0) { $gpus = $amd }
    if ($gpus.Count -eq 0) { Write-Host 'Видеокарта не найдена. Ничего не менял.' -ForegroundColor Red; exit 1 }
    $gpuIds = @($gpus | ForEach-Object { $_.InstanceId })

    # ядра, занятые другими устройствами
    $busy   = [UInt64]0
    $busyBy = @{}
    $usbPinned = $false
    Write-Host 'Уже привязано к ядрам:'
    foreach ($d in $all) {
        if ($gpuIds -contains $d.InstanceId) { continue }
        $a = Get-Aff $d.InstanceId
        if ($a -and $a.Policy -eq 4 -and $a.Mask -ne 0) {
            $busy = $busy -bor $a.Mask
            if ($d.Class -eq 'USB') { $usbPinned = $true }
            $lbl = Short $d
            foreach ($c in (Cpus $a.Mask)) {
                if (-not $busyBy.ContainsKey($c)) { $busyBy[$c] = @() }
                if ($busyBy[$c] -notcontains $lbl) { $busyBy[$c] += $lbl }
            }
            Write-Host ("  - {0}  ->  CPU {1}" -f (DevName $d), ((Cpus $a.Mask) -join ', ')) -ForegroundColor Green
        }
    }
    if (-not $usbPinned) { Write-Host '  (USB-контроллеры в реестре не привязаны)' -ForegroundColor Yellow }
    foreach ($c in $ExcludeCpus) {
        if ($c -ge 0 -and $c -lt 64) {
            $busy = $busy -bor ([UInt64]1 -shl $c)
            if (-not $busyBy.ContainsKey($c)) { $busyBy[$c] = @() }
            if ($busyBy[$c] -notcontains 'мышь/USB (указано)') { $busyBy[$c] += 'мышь/USB (указано)' }
        }
    }
    Write-Host ("  Не трогать вручную: CPU {0}" -f ($ExcludeCpus -join ', ')) -ForegroundColor DarkGray
    Write-Host ''

    # ---------- Где видеокарта сейчас ----------
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    $gpuActive = [UInt64]0
    $pending   = $false
    foreach ($g in $gpus) {
        $o = Get-Aff $g.InstanceId
        if ($o -and $o.Policy -eq 4 -and $o.Mask -ne 0) {
            $kt = Key-Time "$enumRoot\$($g.InstanceId)\$affSub"
            if ($false) {
                $gpuActive = $gpuActive -bor $o.Mask
                Write-Host ("Видеокарта сейчас: CPU {0} (действует)" -f ((Cpus $o.Mask) -join ', '))
            } else {
                $pending = $true
                Write-Host ("Видеокарта сейчас: CPU {0} записано в реестре — применение драйвером не проверено" -f ((Cpus $o.Mask) -join ', '))
            }
        } else {
            Write-Host 'Видеокарта сейчас: по умолчанию (Windows решает сама)'
        }
    }
    Write-Host ''

    # ---------- Замер нагрузки ----------
    function PerfSnap {
        $h = @{}
        foreach ($p in (Get-CimInstance Win32_PerfRawData_PerfOS_Processor -ErrorAction Stop)) {
            if ($p.Name -match '^\d+$') { $h[[int]$p.Name] = $p }
        }
        return $h
    }
    $stat = @{}
    $measured = $false
    try {
        Write-Host ("Замеряю нагрузку ядер {0} сек. Закрой игру и тяжёлые программы, не трогай ПК..." -f $MeasureSec) -ForegroundColor Cyan
        $s0 = PerfSnap
        for ($i = $MeasureSec; $i -gt 0; $i--) { Write-Host -NoNewline ("{0} " -f $i); Start-Sleep -Seconds 1 }
        Write-Host ''
        $s1 = PerfSnap
        foreach ($n in @($s1.Keys)) {
            if (-not $s0.ContainsKey($n)) { continue }
            $a = $s0[$n]; $b = $s1[$n]
            $dt = [double]$b.Timestamp_Sys100NS - [double]$a.Timestamp_Sys100NS
            if ($dt -le 0) { continue }
            $load = 100 * (1 - ([double]$b.PercentProcessorTime - [double]$a.PercentProcessorTime) / $dt)
            $idc  = 100 * ((([double]$b.PercentInterruptTime - [double]$a.PercentInterruptTime) +
                            ([double]$b.PercentDPCTime       - [double]$a.PercentDPCTime)) / $dt)
            $rate = ([double]$b.InterruptsPersec - [double]$a.InterruptsPersec) / ($dt / 1e7)
            $load = [Math]::Max(0, [Math]::Min(100, $load)); $idc = [Math]::Max(0, $idc); $rate = [Math]::Max(0, $rate)
            $stat[$n] = [pscustomobject]@{ Load = $load; IntDpc = $idc; Rate = $rate }
        }
        $measured = ($stat.Count -gt 0)
    } catch {
        Write-Host ''
        throw 'Измерение не удалось. Настройки не изменены.'
    }
    Write-Host ''

    # ---------- Оценка ядер ----------
    # чем меньше балл, тем свободнее: прерывания и DPC весят больше всего, потом общая загрузка
    $rows = @()
    foreach ($c in $cores) {
        $th = Cpus $c.Mask
        $L = 0.0; $I = 0.0; $R = 0.0; $S = 0.0; $bt = -1; $btS = [double]::MaxValue; $cnt = 0
        foreach ($t in $th) {
            if ($measured -and $stat.ContainsKey($t)) {
                $x = $stat[$t]
                $sc = $x.Load + 5 * $x.IntDpc + $x.Rate / 1000
                $L += $x.Load; $I += $x.IntDpc; $R += $x.Rate; $S += $sc; $cnt++
                if ($sc -lt $btS) { $btS = $sc; $bt = $t }
            }
        }
        if ($bt -lt 0) { $bt = $th[0] }
        $notes = @(); $skip = $false
        if (($c.Mask -band 1) -ne 0) { $notes += 'система'; $skip = $true }
        if (($c.Mask -band $busy) -ne 0) {
            $who = @(); foreach ($t in $th) { if ($busyBy.ContainsKey($t)) { foreach ($w in $busyBy[$t]) { if ($who -notcontains $w) { $who += $w } } } }
            $notes += ('занято: ' + ($who -join ', ')); $skip = $true
        }
        if ($hybrid -and $c.Eff -ne $maxEff) { $notes += 'E-ядро' }
        if (($c.Mask -band $gpuActive) -ne 0) { $notes += 'сейчас тут видеокарта' }
        $rows += [pscustomobject]@{
            Index = $c.Index; Eff = $c.Eff; Mask = $c.Mask; Threads = $th
            Load = $(if ($cnt) { $L / $cnt } else { 0 }); IntDpc = $I; Rate = $R; Score = $S
            Best = $bt; Skip = $skip; Notes = $notes; Has = ($cnt -gt 0)
        }
    }

    if (-not $measured) { throw 'Нет пригодных измерений. Настройки не изменены.' }
    $cand = @($rows | Where-Object { -not $_.Skip -and $_.Has -and (@($_.Threads | Where-Object { -not $stat.ContainsKey($_) }).Count -eq 0) })
    $pc   = @($cand | Where-Object { $_.Eff -eq $maxEff })
    if ($pc.Count -gt 0) { $cand = $pc }
    if ($cand.Count -eq 0) { Write-Host 'Не нашёл свободного ядра (все заняты). Ничего не менял.' -ForegroundColor Red; exit 1 }
    if ($measured) { $chosen = $cand | Sort-Object Score, Index | Select-Object -First 1 }
    else           { $chosen = $cand | Sort-Object Index | Select-Object -First 1 }

    $fmt = '  {0,-6}{1,-9}{2,10}{3,14}{4,12}  {5}'
    Write-Host ($fmt -f 'Ядро', 'CPU', 'Загрузка', 'Прерыв.+DPC', 'Прерыв./с', '') -ForegroundColor Cyan
    foreach ($r in $rows) {
        $n = @($r.Notes)
        if ($r.Index -eq $chosen.Index) { $n += ('<- кандидат (CPU ' + $r.Best + ')') }
        if ($r.Has) {
            $line = $fmt -f $r.Index, ($r.Threads -join ','), ('{0:N1}%' -f $r.Load), ('{0:N2}%' -f $r.IntDpc), ('{0:N0}' -f $r.Rate), ($n -join '; ')
        } else {
            $line = $fmt -f $r.Index, ($r.Threads -join ','), '-', '-', '-', ($n -join '; ')
        }
        $col = 'White'
        if ($r.Skip) { $col = 'DarkGray' }
        if ($r.Index -eq $chosen.Index) { $col = 'Green' }
        Write-Host $line -ForegroundColor $col
    }
    Write-Host ''

    $cpuNum  = $chosen.Best
    $newMask = [UInt64]1 -shl $cpuNum
    $bytes   = [BitConverter]::GetBytes($newMask)

    if (-not $Apply) {
        Write-Host 'Диагностика завершена. Реестр не изменён. Для применения выберите пункт 2 в Start.bat или используйте -Apply.' -ForegroundColor Cyan
        return
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Для применения запустите PowerShell от администратора.' }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $backupPath = Join-Path $dir ('affinity-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fffffff') + '.clixml')
    $snapshot = @(foreach ($g in $gpus) {
        $path = "$enumRoot\$($g.InstanceId)\$affSub"
        $key = $LM.OpenSubKey($path)
        try {
            $values = @(foreach ($name in @('DevicePolicy','AssignmentSetOverride')) {
                $exists = $null -ne $key -and $key.GetValueNames() -contains $name
                [pscustomobject]@{ Name=$name; Exists=$exists; Kind=$(if($exists){$key.GetValueKind($name).ToString()}else{$null}); Value=$(if($exists){$key.GetValue($name)}else{$null}) }
            })
            [pscustomobject]@{ Path=$path; Values=$values }
        } finally { if($key){$key.Close()} }
    })
    $snapshot | Export-Clixml -LiteralPath $backupPath -Depth 10 -ErrorAction Stop
    $verified = @(Import-Clixml -LiteralPath $backupPath -ErrorAction Stop)
    if($verified.Count -ne $snapshot.Count) { throw 'Не удалось проверить резервную копию.' }
    Write-Host "Снимок исходных значений: $backupPath"
    foreach ($gpu in $gpus) { Write-Host "GPU: $(DevName $gpu)" }
    $confirm = Read-Host 'Применить предложенную настройку ко всем перечисленным GPU? Введите APPLY'
    if ($confirm -cne 'APPLY') { Write-Host 'Отменено. Реестр не изменён.'; return }
    $changed = $false
    $n = 0
    foreach ($g in $gpus) {
        $n++
        $inst = $g.InstanceId
        $kp   = "$enumRoot\$inst\$affSub"
        $old  = Get-Aff $inst

        Write-Host ("Видеокарта: {0}" -f (DevName $g)) -ForegroundColor Cyan
        if ($old -and $old.Policy -eq 4 -and $old.Mask -eq $newMask) {
            Write-Host ("  Уже стоит на CPU {0} — это и есть самое свободное ядро." -f $cpuNum) -ForegroundColor Green
            Write-Host ''
            continue
        }

        $k = $LM.CreateSubKey($kp)
        $k.SetValue('DevicePolicy', 4, [Microsoft.Win32.RegistryValueKind]::DWord)
        $k.SetValue('AssignmentSetOverride', [byte[]]$bytes, [Microsoft.Win32.RegistryValueKind]::Binary)
        $k.Close()

        $chk = Get-Aff $inst
        if ($chk -and $chk.Policy -eq 4 -and $chk.Mask -eq $newMask) {
            $changed = $true
            $was = if ($old -and $old.Policy -eq 4 -and $old.Mask -ne 0) { 'CPU ' + ((Cpus $old.Mask) -join ', ') } else { 'по умолчанию' }
            Write-Host ("  Было: {0}  ->  Стало: CPU {1} (физическое ядро {2})" -f $was, $cpuNum, $chosen.Index) -ForegroundColor Green
        } else {
            throw 'Проверка записи не пройдена. Используйте сохранённый снимок для отката.'
        }
        Write-Host ''
    }

    Write-Host "Для отката: .\src\Restore.ps1 -BackupPath '$backupPath'"
    Write-Host ''

    if ($changed -or $pending) {
        Write-Host 'Готово. Настройка начнёт работать после перезагрузки.' -ForegroundColor Green
        $ans = Read-Host 'Введи 1 и Enter — перезагрузить сейчас, просто Enter — позже'
        if ($ans -eq '1') { & shutdown.exe /r /t 5 }
    } else {
        Write-Host 'Менять ничего не нужно.' -ForegroundColor Green
    }
}
catch {
    Write-Host ''
    Write-Host ('Ошибка: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}
