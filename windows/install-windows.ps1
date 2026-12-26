#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$InstallDir = 'C:\ProgramData\DankRelay',
    [string]$UserHome = $env:USERPROFILE,
    [ValidateRange(1,65535)][int]$Port = 47990,
    [ValidateNotNullOrEmpty()][string]$QuicClientAddress,
    [switch]$SkipVdd,
    [switch]$SkipService
)
$ErrorActionPreference = 'Stop'
if (-not [Environment]::Is64BitProcess) { throw 'Run 64-bit PowerShell.' }

function Assert-RelayClientAddress([string]$Address) {
    # NetSecurity also accepts ranges, subnets and aliases. Allow just one IPv4 client.
    $ip = $null
    if (![Net.IPAddress]::TryParse($Address, [ref]$ip) -or
        $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
        $ip.ToString() -cne $Address) {
        throw 'QuicClientAddress must be one IPv4 address in dotted decimal notation.'
    }
    $first = $ip.GetAddressBytes()[0]
    if ($first -eq 0 -or $first -eq 127 -or $first -ge 224) {
        throw 'QuicClientAddress must be the IPv4 address of the remote Mac.'
    }
}

function Set-RelayQuicFirewall([string]$Program, [int]$LocalPort, [string]$ClientAddress) {
    $rule = 'DankRelay-QUIC'
    # Retire the previous installer's all-profiles rule, including on SSH-only upgrades.
    if (Get-NetFirewallRule -Name $rule -PolicyStore PersistentStore -ErrorAction SilentlyContinue) {
        Remove-NetFirewallRule -Name $rule -PolicyStore PersistentStore | Out-Null
    }
    if (!$ClientAddress) { return 'SSH by default. No DankRelay UDP rule.' }
    New-NetFirewallRule -Name $rule -DisplayName 'DankRelay QUIC' -PolicyStore PersistentStore `
        -Direction Inbound -Action Allow -Program $Program -Protocol UDP -LocalPort $LocalPort `
        -Profile Private -RemoteAddress $ClientAddress | Out-Null
    return "QUIC from $ClientAddress on Private networks, UDP $LocalPort"
}

if ($PSBoundParameters.ContainsKey('QuicClientAddress')) { Assert-RelayClientAddress $QuicClientAddress }
$InstallDir = [IO.Path]::GetFullPath($InstallDir)
if ($InstallDir.TrimEnd('\') -in @([IO.Path]::GetPathRoot($InstallDir).TrimEnd('\'),
    $env:ProgramData, $env:ProgramFiles, $env:SystemRoot, $UserHome)) {
    throw 'Choose a dedicated DankRelay installation directory.'
}
$bin = Join-Path $InstallDir 'bin'
$logs = Join-Path $InstallDir 'logs'
$token = Join-Path $InstallDir 'host.token'
$bridge = Join-Path $UserHome '.local\share\dankrelay\plasma1'
$service = 'DankRelayHost'
$files = @{}
foreach ($name in 'dankrelay-win-host.exe','dankrelay-win-svc.exe','win_probe.exe',
                  'desktop_win.py','quic_win.py','audio_win.py') {
    foreach ($folder in $PSScriptRoot,"$PSScriptRoot\bin","$PSScriptRoot\build") {
        $source = Join-Path $folder $name
        if (Test-Path -LiteralPath $source -PathType Leaf) { $files[$name] = $source; break }
    }
    if (!$files.ContainsKey($name)) { throw "Missing $name. Build the Windows targets first." }
}

function Invoke-Nssm {
    & $nssm @args
    if ($LASTEXITCODE -ne 0) { throw "NSSM failed ($LASTEXITCODE) for $($args[0])" }
}
if (!$SkipService) {
    $nssm = "$env:ProgramFiles\Jellyfin\Server\nssm.exe"
    if (!(Test-Path -LiteralPath $nssm)) { $nssm = (Get-Command nssm.exe -CommandType Application).Source }
}

# cmd searches PATH in order. Never launch a Microsoft Store app execution alias.
function Find-Python([string]$Name) {
    $ErrorActionPreference = 'Continue' # A missing launcher is expected.
    foreach ($path in (& "$env:SystemRoot\System32\where.exe" $Name 2>$null)) {
        if ($path -match '\\WindowsApps\\') {
            if ($Name -eq 'python3') { return } # This alias shadows later entries.
            continue
        }
        $options = @()
        if ($Name -eq 'py.exe') { $options += '-3' }
        $exe = & $path @options -c 'import sys; print(sys.executable if sys.version_info >= (3,11) else None)' 2>$null
        if ($LASTEXITCODE -eq 0 -and $exe -and (Test-Path -LiteralPath $exe -PathType Leaf)) {
            return $exe
        }
        if ($Name -eq 'python3') { return }
    }
}
$python = Find-Python python3
if (!$python) {
    $python = Find-Python python.exe
    if (!$python) { $python = Find-Python py.exe }
    if (!$python) { throw 'Install 64-bit Python 3.11+ with PATH enabled.' }
    $shim = "$env:SystemRoot\System32\python3.cmd"
    if (Test-Path -LiteralPath $shim) { throw "Repair existing $shim before installing." }
    [IO.File]::WriteAllText($shim, "@`"$python`" %*`r`n", [Text.Encoding]::Default)
}
$resolved = & "$env:SystemRoot\System32\where.exe" python3 | Select-Object -First 1
if (!$resolved -or $resolved -match '\\WindowsApps\\') { throw 'Disable the python3 App Execution Alias.' }
$actual = & $env:ComSpec /d /c python3 --version
if ($LASTEXITCODE -ne 0 -or $actual -notmatch '^Python 3\.') { throw 'cmd.exe failed the python3 check.' }

if (!$SkipVdd) {
    $vdd = Get-PnpDevice -PresentOnly -Class Display | Where-Object {
        $_.Status -eq 'OK' -and $_.FriendlyName -match 'Virtual Display|\bVDD\b|IddSample'
    }
    if (!$vdd) { Write-Warning 'No active virtual display driver detected. Install a signed VDD and extend the desktop before headless use.' }
}

# Protect the service executable and log paths too. Never write token bytes under inherited ACLs.
$current = [Security.Principal.WindowsIdentity]::GetCurrent().User
function Set-RelayAcl([string]$Path, [switch]$File) {
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Unexpected reparse point at $Path"
    }
    if ($File) {
        $acl = [Security.AccessControl.FileSecurity]::new()
        $inherit = [Security.AccessControl.InheritanceFlags]::None
    } else {
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    }
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $acl.SetAccessRuleProtection($true,$false)
    foreach ($sid in 'S-1-5-32-544','S-1-5-18',$current.Value) {
        $rights = if ($sid -eq $current.Value) { 'ReadAndExecute' } else { 'FullControl' }
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sid),$rights,$inherit,'None','Allow'))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}
foreach ($folder in $InstallDir,$bin,$logs) {
    [void][IO.Directory]::CreateDirectory($folder)
    Set-RelayAcl $folder
}
$newToken = !(Test-Path -LiteralPath $token)
if ($newToken) { [IO.File]::Open($token,'CreateNew','Write','None').Dispose() }
Set-RelayAcl $token -File
if ($newToken) {
    $bytes = [byte[]]::new(32)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    [IO.File]::WriteAllText($token, [BitConverter]::ToString($bytes).Replace('-','').ToLowerInvariant(), [Text.Encoding]::ASCII)
}
if ([IO.File]::ReadAllText($token) -notmatch '\A[0-9a-f]{64}(\r?\n)?\z') {
    throw "Invalid existing token at $token. Restore it or remove it to generate a new one."
}

$firewall = Set-RelayQuicFirewall -Program $python -LocalPort $Port -ClientAddress $QuicClientAddress
$existing = Get-Service -Name $service -ErrorAction SilentlyContinue
if (!$SkipService -and $existing) { Stop-Service -Name $service }
[void][IO.Directory]::CreateDirectory($bridge)
foreach ($name in $files.Keys) {
    if ($name.EndsWith('.exe')) { $dest = Join-Path $bin $name }
    else { $dest = Join-Path $bridge ($name -replace '^desktop_win\.py$','desktop.py') }
    if ($files[$name] -ne $dest) { Copy-Item -LiteralPath $files[$name] -Destination $dest -Force }
}

$env:DR_WIN_PORT = "$Port"
$env:DR_WIN_TOKEN_FILE = $token
[Environment]::SetEnvironmentVariable('DR_WIN_PORT',"$Port",'User')
[Environment]::SetEnvironmentVariable('DR_WIN_TOKEN_FILE',$token,'User')

# Allow LocalSystem DankRelayHost to generate Ctrl+Alt+Delete (SendSAS) on the lock screen.
$sasKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
if (Test-Path $sasKey) {
    $cur = (Get-ItemProperty -Path $sasKey -Name SoftwareSASGeneration -ErrorAction SilentlyContinue).SoftwareSASGeneration
    if ($null -eq $cur -or $cur -lt 1) {
        Set-ItemProperty -Path $sasKey -Name SoftwareSASGeneration -Type DWord -Value 3
    }
}

$status = 'Skipped'
if (!$SkipService) {
    $app = Join-Path $bin 'dankrelay-win-svc.exe'
    if (!$existing) { Invoke-Nssm install $service $app }
    Invoke-Nssm set $service Application $app
    Invoke-Nssm set $service AppDirectory $bin
    Invoke-Nssm set $service ObjectName LocalSystem
    Invoke-Nssm set $service Start SERVICE_AUTO_START
    Invoke-Nssm set $service AppEnvironmentExtra "DR_WIN_PORT=$Port" "DR_WIN_TOKEN_FILE=$token"
    Invoke-Nssm set $service AppStdout "$logs\stdout.log"
    Invoke-Nssm set $service AppStderr "$logs\stderr.log"
    Invoke-Nssm set $service AppRotateFiles 1
    Invoke-Nssm set $service AppRotateOnline 1
    Invoke-Nssm set $service AppRotateBytes 10485760
    Start-Service -Name $service
    $status = (Get-Service -Name $service).Status
}
Write-Host @"
DankRelay installation
  Binaries     $bin
  Token        $token (64 hex digits, protected ACL)
  Bridge       $bridge\desktop.py
  cmd python3  $python ($actual)
  Firewall     $firewall
  Service      $service ($status), logs in $logs
  Verify after console sign-in with Test-NetConnection 127.0.0.1 -Port $Port
  From Mac run ssh -T HOST python3 .local/share/dankrelay/plasma1/desktop.py --help
"@
