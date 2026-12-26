#Requires -Version 5.1
# Test only the installer functions below with local stubs. Do not run the installer.
$ErrorActionPreference = 'Stop'
$path = Join-Path $PSScriptRoot 'install-windows.ps1'
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors | Out-String) }

function Get-NetFirewallRule {
    param($Name, $PolicyStore, $ErrorAction)
    if ($Name -ne 'DankRelay-QUIC' -or $PolicyStore -ne 'PersistentStore') { throw 'Unexpected query' }
    return $script:exists
}
function Remove-NetFirewallRule {
    param($Name, $PolicyStore)
    if ($Name -ne 'DankRelay-QUIC' -or $PolicyStore -ne 'PersistentStore') { throw 'Unexpected removal' }
    $script:removed++
    $script:exists = $false
}
function New-NetFirewallRule {
    param($Name, $DisplayName, $PolicyStore, $Direction, $Action, $Program, $Protocol,
          $LocalPort, $Profile, $RemoteAddress)
    $script:added++
    $script:request = $PSBoundParameters
    $script:exists = $true
}

foreach ($fn in 'Assert-RelayClientAddress','Set-RelayQuicFirewall') {
    $node = $ast.Find({ param($n)
        $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn
    }, $true)
    if (!$node) { throw "Missing $fn" }
    . ([ScriptBlock]::Create($node.Extent.Text))
}

foreach ($bad in @('', 'Any', 'LocalSubnet', '*', '0.0.0.0', '127.0.0.1', '224.1.2.3', '255.255.255.255',
                   '::1', '192.0.2.1/24', '192.0.2.1-192.0.2.3', '192.0.2.2,192.0.2.3', '1.1', '192.0.2.300')) {
    $rejected = $false
    try { Assert-RelayClientAddress $bad } catch { $rejected = $true }
    if (!$rejected) { throw "Expected rejection of '$bad'" }
}
$client = '192.0.2.17'
Assert-RelayClientAddress $client
$exe = 'C:\Program Files\Python\python.exe'
$script:added = $script:removed = 0
$script:exists = $false
Set-RelayQuicFirewall $exe 47990 '' | Out-Null
if ($added -or $removed) { throw 'Fresh SSH install changed the firewall' }

$script:exists = $true
Set-RelayQuicFirewall $exe 47990 '' | Out-Null
if ($added -or $removed -ne 1 -or $exists) { throw 'Old rule survived SSH-only reinstall' }

$script:exists = $true
Set-RelayQuicFirewall $exe 48000 $client | Out-Null
if ($added -ne 1 -or $removed -ne 2 -or !$exists) { throw 'Expected a replacement rule' }
$want = @{ Name='DankRelay-QUIC'; PolicyStore='PersistentStore'; Profile='Private'; Direction='Inbound'
           Action='Allow'; Protocol='UDP'; LocalPort=48000; RemoteAddress=$client; Program=$exe }
foreach ($key in $want.Keys) {
    if ($request[$key] -ne $want[$key]) { throw "Unexpected firewall scope for $key" }
}
Write-Output 'Passed SSH install, legacy rule removal, restricted QUIC opt-in and IPv4 validation.'
