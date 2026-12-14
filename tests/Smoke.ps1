$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
foreach($file in Get-ChildItem (Join-Path $root 'src') -Filter *.ps1){
    $tokens=$null; $errors=$null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$tokens,[ref]$errors)
    if($errors){throw ($errors | Out-String)}
}
$temp=Join-Path ([IO.Path]::GetTempPath()) ('irq-test-'+[Guid]::NewGuid()+'.clixml')
try {
    [pscustomobject]@{Path='SOFTWARE\INVALID';Values=@()} | Export-Clixml -LiteralPath $temp
    $rejected=$false
    try { & (Join-Path $root 'src\Restore.ps1') -BackupPath $temp -WhatIf } catch {$rejected=$true}
    if(-not $rejected){throw 'Invalid snapshot was accepted'}
    [pscustomobject]@{
        Path='SYSTEM\CurrentControlSet\Enum\PCI\TEST\TEST\Device Parameters\Interrupt Management\Affinity Policy'
        Values=@([pscustomobject]@{Name='DevicePolicy';Exists=$false},[pscustomobject]@{Name='AssignmentSetOverride';Exists=$false})
    } | Export-Clixml -LiteralPath $temp
    & (Join-Path $root 'src\Restore.ps1') -BackupPath $temp -WhatIf
    Write-Output 'PASS: syntax, invalid backup rejection, restore dry run. No registry writes.'
} finally {Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue}
