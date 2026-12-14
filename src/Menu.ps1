param([ValidateSet('Apply','Restore')][string]$Action)
$ErrorActionPreference = 'Stop'

function Invoke-ToolkitAction([string]$Mode) {
    if ($Mode -eq 'Apply') {
        & "$PSScriptRoot\Toolkit.ps1" -Apply
        return
    }
    $dir = Join-Path $PSScriptRoot '..\backups'
    $files = @()
    if (Test-Path -LiteralPath $dir) {
        $files = @(Get-ChildItem -LiteralPath $dir -File -Filter 'affinity-*.clixml' | Sort-Object Name -Descending)
    }
    if (!$files.Count) { Write-Host 'Нет резервных копий в backups.'; return }
    Write-Host 'Снимки от новых к старым. Время в имени указано по UTC.'
    for ($i=0; $i -lt $files.Count; $i++) {
        Write-Host "[$($i+1)] $($files[$i].Name)"
    }
    $index = 0
    $answer = Read-Host 'Номер снимка для восстановления (Enter для отмены)'
    if (![int]::TryParse($answer,[ref]$index) -or $index -lt 1 -or $index -gt $files.Count) {
        Write-Host 'Восстановление отменено.'
        return
    }
    $file = $files[$index-1]
    Write-Host "Выбран снимок $($file.Name)"
    & "$PSScriptRoot\Restore.ps1" -BackupPath $file.FullName -Confirm
}

if ($Action) {
    try { Invoke-ToolkitAction $Action }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red }
    finally { [void](Read-Host 'Enter для закрытия окна') }
    return
}

while ($true) {
    Write-Host "`nGPU Interrupt Toolkit | by darkdevcore" -ForegroundColor Cyan
    Write-Host '[1] Диагностика без изменений'
    Write-Host '[2] Подобрать CPU и применить привязку'
    Write-Host '[3] Восстановить настройки из копии'
    Write-Host '[0] Выход'
    $choice = Read-Host 'Выберите действие'
    if ($null -eq $choice -or $choice -eq '0') { break }
    try {
        if ($choice -eq '1') {
            & "$PSHOME\powershell.exe" -NoProfile -File "$PSScriptRoot\Toolkit.ps1"
        } elseif ($choice -in '2','3') {
            $mode = if ($choice -eq '2') {'Apply'} else {'Restore'}
            $argsLine = '-NoProfile -File "{0}" -Action {1}' -f $PSCommandPath,$mode
            Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList $argsLine -Verb RunAs -Wait
        } else { Write-Host 'Введите 1, 2, 3 или 0.' }
    } catch { Write-Host $_.Exception.Message -ForegroundColor Yellow }
}
