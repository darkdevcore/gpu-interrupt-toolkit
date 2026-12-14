[CmdletBinding(SupportsShouldProcess=$true, ConfirmImpact='High')]
param([Parameter(Mandatory=$true)][string]$BackupPath)
$ErrorActionPreference='Stop'
$items=@(Import-Clixml -LiteralPath $BackupPath)
# Validate the complete snapshot before any writes.
foreach($item in $items){
    if($item.Path -notmatch '^SYSTEM\\CurrentControlSet\\Enum\\PCI\\[^\\]+\\[^\\]+\\Device Parameters\\Interrupt Management\\Affinity Policy$'){ throw 'Недопустимый путь в резервной копии.' }
    if(@($item.Values).Count -ne 2){throw 'Неполный снимок.'}
    if(@($item.Values.Name | Sort-Object -Unique).Count -ne 2){throw 'Повторяющиеся значения.'}
    foreach($v in $item.Values){
        if($v.Name -notin @('DevicePolicy','AssignmentSetOverride')){throw 'Недопустимое имя значения.'}
        if($v.Exists -and $v.Kind -notin @('DWord','QWord','Binary')){throw 'Недопустимый тип значения.'}
    }
}
foreach($item in $items){
    if(-not $PSCmdlet.ShouldProcess($item.Path,'Восстановить два значения affinity из снимка')){continue}
    $key=[Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($item.Path)
    try{
        foreach($v in $item.Values){
            if($v.Exists){
                $kind=[Microsoft.Win32.RegistryValueKind]::$($v.Kind)
                $value=$v.Value
                if($v.Kind -eq 'Binary'){$value=[byte[]]$value}
                $key.SetValue($v.Name,$value,$kind)
                if($key.GetValueKind($v.Name) -ne $kind){throw 'Не удалось восстановить тип.'}
                $actual=$key.GetValue($v.Name)
                if($v.Kind -eq 'Binary'){
                    if([Convert]::ToBase64String([byte[]]$actual) -ne [Convert]::ToBase64String([byte[]]$value)){throw 'Проверка восстановления не пройдена.'}
                } elseif($actual -ne $value){throw 'Проверка восстановления не пройдена.'}
            }else{
                $key.DeleteValue($v.Name,$false)
                if($key.GetValueNames() -contains $v.Name){throw 'Значение не удалено.'}
            }
        }
    }finally{$key.Close()}
}
Write-Host 'Обработка завершена. После фактического восстановления перезагрузите компьютер.'
