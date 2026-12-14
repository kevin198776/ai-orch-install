<#
.SYNOPSIS
  One-line installer for an AI Orchestrator (Ciel) host on Windows.

.DESCRIPTION
  Idempotent: every step first checks whether it is already done and skips it.
  Runs on Windows PowerShell 5.1 and PowerShell 7 (keep the syntax 5.1 compatible and the file ASCII-only).

  One-line use (the public installer repo publishes a copy of this file):
    irm https://raw.githubusercontent.com/<owner>/<installer-repo>/main/Install-AIOrch.ps1 | iex
  With parameters:
    & ([scriptblock]::Create((irm <same-url>))) -InstallRoot D:\AI_Orchestrator -DryRun

  The installer never reads, prints or stores tokens, keys or cookies. Every sign-in (tailnet approval,
  gh browser login, Claude/Codex login) is done by the owner in the browser.
  It never runs "tailscale up" on a host that is already connected, so an existing host is never moved
  off its current tailnet; changing the login server of a connected host is refused (that is gate G4).

  Network: by default the host joins the owner's own control server (CielSpace, a self-hosted Headscale with
  its own relay), so hosts reach each other without Tailscale's account or coordination service. The new
  device is approved from a host that is already on that network. "-LoginServer official" joins Tailscale's
  own network instead. Only the Tailscale client program is used in both cases.
#>
[CmdletBinding()]
param(
    [string]$InstallRoot = "",
    [string]$Repository = "kevin198776/AI_Orchestrator",
    [string]$SecondBrainRepository = "kevin198776/SecondBrain",
    [string]$SecondBrainPath = "",
    [string]$ProjectRegistryPath = "",
    [string]$LoginServer = "https://hs.wealthwaifu.org",
    [int[]]$ServePorts = @(8791, 8792),
    [string]$CielSpaceClient = "",
    [ValidateSet("ask", "yes", "no")]
    [string]$BootStart = "ask",
    [switch]$SkipCiel,
    [switch]$DryRun,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($env:OS -ne "Windows_NT") { throw "Install-AIOrch supports Windows only." }

function Get-DefaultInstallRoot {
    # Only a fixed disk counts: on a host whose D: is a DVD or card reader the clone went to a read-only drive.
    try {
        $d = New-Object System.IO.DriveInfo "D"
        if ($d.IsReady -and $d.DriveType -eq [System.IO.DriveType]::Fixed) { return "D:\AI_Orchestrator" }
    } catch { }
    return (Join-Path $HOME "AI_Orchestrator")
}
if ([string]::IsNullOrWhiteSpace($InstallRoot)) { $InstallRoot = Get-DefaultInstallRoot }
if ([string]::IsNullOrWhiteSpace($SecondBrainPath)) { $SecondBrainPath = Join-Path $HOME "SecondBrain" }
if ([string]::IsNullOrWhiteSpace($ProjectRegistryPath)) {
    $ProjectRegistryPath = Join-Path (Join-Path $HOME ".ai-orchestrator") "project-registry"
}
foreach ($pathValue in @($InstallRoot, $SecondBrainPath, $ProjectRegistryPath)) {
    if (-not [System.IO.Path]::IsPathRooted($pathValue)) { throw "Paths must be absolute: $pathValue" }
}
if ($Repository -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$') { throw "Invalid repository: $Repository" }
if ($SecondBrainRepository -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$') { throw "Invalid repository: $SecondBrainRepository" }
$UseOfficial = ($LoginServer -eq "official")
if ($UseOfficial) { $LoginServer = "" }
if (-not $UseOfficial -and [string]::IsNullOrWhiteSpace($LoginServer)) {
    throw 'LoginServer is empty: pass the control server URL, or "official" for Tailscale''s own network.'
}
# Tailscale's network issues HTTPS certificates for serve; a self-hosted control server does not (HTTP serve,
# still tailnet only and encrypted by the tailnet itself).
$ServeKind = "http"
if ($UseOfficial) { $ServeKind = "https" }
if ($LoginServer -and $LoginServer -notmatch '^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$') {
    throw "LoginServer must be an https URL without a path: $LoginServer"
}

$script:Results = New-Object System.Collections.Generic.List[object]

# The VPN client program every step below runs. Same switch as scripts/VpnClient.ps1 and
# ai_orchestrator/vpn_client.py: "vpn_client": "cielspace" in Ciel's console-settings.json selects the self-built
# CielSpace client when it is installed; anything else is the official Tailscale client ("tailscale" on PATH),
# the only one this installer installs. Kept inline: this script also runs before the repository is cloned.
function Get-VpnClient {
    $own = $CielSpaceClient
    if ([string]::IsNullOrWhiteSpace($own)) { $own = Join-Path $env:ProgramFiles "CielSpace\cielspace.exe" }
    $settings = Join-Path $InstallRoot "state\ciel-chat\console-settings.json"
    try {
        if ((Test-Path -LiteralPath $own -PathType Leaf) -and (Test-Path -LiteralPath $settings -PathType Leaf)) {
            $raw = (Get-Content -LiteralPath $settings -Raw -Encoding UTF8 | ConvertFrom-Json)
            # "-is [string]": a boolean true on the left of -ceq would compare equal to any non-empty text
            if ($null -ne $raw -and $raw.PSObject.Properties["vpn_client"] -and $raw.vpn_client -is [string] -and $raw.vpn_client -ceq "cielspace") { return $own }
        }
    } catch { }
    return "tailscale"
}
$VpnClient = Get-VpnClient
$VpnName = "tailscale"
if ($VpnClient -ne "tailscale") { $VpnName = "cielspace" }

function Update-SessionPath {
    $machine = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $user = [Environment]::GetEnvironmentVariable("Path", "User")
    $env:Path = (@($machine, $user) | Where-Object { $_ }) -join ";"
    foreach ($extra in @("$env:ProgramFiles\Tailscale", "$env:ProgramFiles\GitHub CLI", "$env:ProgramFiles\Git\cmd",
            "$env:LOCALAPPDATA\Microsoft\WinGet\Links")) {
        if ((Test-Path -LiteralPath $extra) -and ($env:Path -notlike "*$extra*")) { $env:Path = "$env:Path;$extra" }
    }
}

function Test-Command([string]$Name) { return [bool](Get-Command $Name -ErrorAction SilentlyContinue) }

# "--source winget": on a fresh Windows 11 the msstore source failed its certificate check and winget stopped.
function Get-WingetInstallArguments([string]$Id) {
    return @("install", "--id", $Id, "--exact", "--source", "winget", "--silent", "--accept-package-agreements", "--accept-source-agreements")
}

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw ("Command failed (exit {0}): {1} {2}" -f $LASTEXITCODE, $File, ($Arguments -join " ")) }
}

# Pairing code (docs/SELF_HOSTED_NETWORK_PLAN.md, "security hardening"): the approval page shows the first six
# characters of sha256(registration id); this computer shows the same, so only its own request gets approved.
function Get-PairingCode([string]$Text) {
    $m = [regex]::Match([string]$Text, '/register/([A-Za-z0-9_-]{8,200})')
    if (-not $m.Success) { return $null }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($m.Groups[1].Value)) } finally { $sha.Dispose() }
    $hex = (-join ($bytes[0..2] | ForEach-Object { $_.ToString('x2') })).ToUpperInvariant()
    return ($hex.Substring(0, 3) + '-' + $hex.Substring(3))
}

# Runs "tailscale up/login" against the self-hosted control server, shows the pairing code as soon as the client
# prints its registration address, and waits for approval. The address itself is never shown and the temp files
# are deleted. Returns the exit code ($null when it cannot be read). It never ends the client process.
function Invoke-TailscaleJoin([string]$Exe, [string[]]$Arguments) {
    $log = [IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $Exe -NoNewWindow -PassThru -RedirectStandardOutput $log `
            -RedirectStandardError "$log.err" -ArgumentList $Arguments
        $null = $p.Handle      # keep the handle, or ExitCode reads empty once the process is gone
        $shown = $false
        while (-not $p.WaitForExit(1000)) {
            if (-not $shown) {
                $text = ''
                foreach ($f in @($log, "$log.err")) {
                    try {
                        $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite')
                        try { $text += (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
                    } catch { }
                }
                $code = Get-PairingCode $text
                if ($code) {
                    $shown = $true
                    Write-Host ''
                    Write-Host "  PAIRING CODE: $code" -ForegroundColor Yellow
                    Write-Host '  Open Ciel on a computer that is already connected and press approve'
                    Write-Host '  only on the request that shows this same code.'
                    Write-Host ''
                }
            }
        }
        $p.WaitForExit()
        return $p.ExitCode
    } finally {
        Remove-Item -LiteralPath $log, "$log.err" -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-Step {
    param([string]$Name, [string]$Plan, [scriptblock]$IsDone, [scriptblock]$Action)
    # IsDone probes must be read-only and handle their own errors; an exception here (for example the
    # gate G4 refusal) stops the installer instead of being treated as "not done".
    $done = [bool](& $IsDone)
    if ($done) {
        $script:Results.Add([pscustomobject]@{ step = $Name; status = "already-done"; plan = $Plan })
        if (-not $Json) { Write-Host ("[skip] {0}: already done" -f $Name) }
        return
    }
    if ($DryRun) {
        $script:Results.Add([pscustomobject]@{ step = $Name; status = "planned"; plan = $Plan })
        if (-not $Json) { Write-Host ("[plan] {0}: {1}" -f $Name, $Plan) }
        return
    }
    if (-not $Json) { Write-Host ("[run ] {0}: {1}" -f $Name, $Plan) }
    & $Action
    $script:Results.Add([pscustomobject]@{ step = $Name; status = "done"; plan = $Plan })
}

# Windows PowerShell 5.1 (the only PowerShell on a fresh Windows) turns redirected stderr of a native command
# into an error record, and "Stop" makes that fatal: "gh auth status" on a host that is not signed in yet
# ended the whole install. Probes run through these two helpers, which relax the preference locally.
function Test-NativeOk {
    param([string]$File, [string[]]$Arguments)
    $ErrorActionPreference = "Continue"
    try { & $File @Arguments *> $null } catch { return $false }
    return ($LASTEXITCODE -eq 0)
}

function Get-NativeText {
    param([string]$File, [string[]]$Arguments)
    $ErrorActionPreference = "Continue"
    $raw = $null
    try { $raw = & $File @Arguments 2>$null } catch { return $null }
    if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
    return ($raw | Out-String)
}

function Get-TailscaleState {
    if (-not (Test-Command $VpnClient)) { return $null }
    $raw = Get-NativeText $VpnClient @("status", "--json")
    if (-not $raw) { return $null }
    try { return ($raw | ConvertFrom-Json) } catch { return $null }
}

function Test-TailscaleConnected {
    $state = Get-TailscaleState
    return ($null -ne $state -and $state.BackendState -eq "Running")
}

function Test-GhLoggedIn {
    if (-not (Test-Command "gh")) { return $false }
    return (Test-NativeOk "gh" @("auth", "status", "--hostname", "github.com"))
}

function Test-GitRepo([string]$Path) {
    return (Test-Path -LiteralPath (Join-Path $Path ".git"))
}

function Test-ServePort([int]$Port) {
    if (-not (Test-Command $VpnClient)) { return $false }
    $raw = Get-NativeText $VpnClient @("serve", "status", "--json")
    if (-not $raw) { return $false }
    try { $serve = ($raw | ConvertFrom-Json) } catch { return $false }
    if ($null -eq $serve -or -not $serve.PSObject.Properties["TCP"] -or $null -eq $serve.TCP) { return $false }
    $entry = $serve.TCP.PSObject.Properties[[string]$Port]
    $key = $ServeKind.ToUpperInvariant()
    return ($null -ne $entry -and $entry.Value.PSObject.Properties[$key] -and $entry.Value.$key -eq $true)
}

function Get-HttpStatus([string]$Uri) {
    # Any HTTP status means the server answers; the loopback page answers 403 to callers that are not
    # coming through tailscale serve, which is the expected healthy state.
    try {
        return [int](Invoke-WebRequest -UseBasicParsing -Uri $Uri -TimeoutSec 3).StatusCode
    } catch {
        $resp = $null
        if ($_.Exception.PSObject.Properties["Response"]) { $resp = $_.Exception.Response }
        if ($null -ne $resp) { return [int]$resp.StatusCode }
        return 0
    }
}

function Get-VenvPython { return (Join-Path $InstallRoot ".venv\Scripts\python.exe") }

function Get-PsExe {
    if (Test-Command "pwsh") { return "pwsh" }
    return "powershell"
}

# A fresh Tailscale install opens a "Welcome to Tailscale" window over the installer (2026-11-15 full rerun). Its
# "Get Started" button signs the computer in to Tailscale's own service instead of CielSpace, and the window hid
# the installer's next question. Closing the window is what its X button does; the tray program keeps running.
function Close-TailscaleWelcome {
    param([int]$WaitSeconds = 0, [string]$ProcessName = "tailscale-ipn", [string]$Title = "Tailscale")
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $closed = $false
    do {
        foreach ($proc in @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) {
            if ($proc.MainWindowHandle -ne [IntPtr]::Zero -and $proc.MainWindowTitle -eq $Title) {
                try { if ($proc.CloseMainWindow()) { $closed = $true } } catch { }
            }
        }
        if ($closed -or (Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds 500
    } while ($true)
    if ($closed -and -not $Json) { Write-Host "Closed the Tailscale welcome window (this computer joins CielSpace, not Tailscale's own service)." }
    return $closed
}

Update-SessionPath

# 1. Tools ------------------------------------------------------------------------------------------
$packages = @(
    @{ Name = "git"; Id = "Git.Git" },
    @{ Name = "gh"; Id = "GitHub.cli" }
)
# A computer that already runs the self-built CielSpace client does not get the official client again.
if ($VpnClient -eq "tailscale") { $packages += @{ Name = "tailscale"; Id = "Tailscale.Tailscale" } }
# Each of these installers asks for administrator approval, and the GitHub CLI prompt opened behind
# the other windows on a fresh Windows 11. When two or more are missing they are installed together in one
# elevated window, so the owner approves once. Declining it, or any failure there, falls back to the
# one-by-one steps below, which also verify the result.
Invoke-Step -Name "install-tools-once" -Plan "one administrator approval for the missing tools (winget install)" `
    -IsDone { @($packages | Where-Object { -not (Test-Command $_.Name) }).Count -lt 2 } `
    -Action {
        if (-not (Test-Command "winget")) { throw "winget is missing; install App Installer from the Microsoft Store first." }
        $ids = @($packages | Where-Object { -not (Test-Command $_.Name) } | ForEach-Object { $_.Id })
        $command = (@($ids | ForEach-Object { "winget " + ((Get-WingetInstallArguments $_) -join " ") }) -join "; ")
        try {
            Start-Process -FilePath "powershell.exe" -Verb RunAs -Wait `
                -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", $command)
        } catch {
            Write-Host "The single administrator approval was not given; installing the tools one by one."
        }
        Update-SessionPath
        if ($ids -contains "Tailscale.Tailscale") { [void](Close-TailscaleWelcome -WaitSeconds 20) }
    }
foreach ($package in $packages) {
    $p = $package
    Invoke-Step -Name ("install-" + $p.Name) -Plan ("winget install --id " + $p.Id) `
        -IsDone { Test-Command $p.Name } `
        -Action {
            if (-not (Test-Command "winget")) { throw "winget is missing; install App Installer from the Microsoft Store first." }
            Invoke-Native "winget" (Get-WingetInstallArguments $p.Id)
            Update-SessionPath
            if ($p.Name -eq "tailscale") { [void](Close-TailscaleWelcome -WaitSeconds 20) }
        }
}
Invoke-Step -Name "install-python314" -Plan "winget install --id Python.Python.3.14" `
    -IsDone {
        if (-not (Test-Command "py")) { return $false }
        return (Test-NativeOk "py" @("-3.14", "-c", "import sys"))
    } `
    -Action {
        Invoke-Native "winget" (Get-WingetInstallArguments "Python.Python.3.14")
        Update-SessionPath
    }
# The mayors run on the Claude Code program; the owner still signs in personally. Codex is not installed here:
# its winget package unpacks as codex-x86_64-pc-windows-msvc.exe and gives no "codex" command to a standard user.
Invoke-Step -Name "install-claude" -Plan "winget install --id Anthropic.ClaudeCode" `
    -IsDone { Test-Command "claude" } `
    -Action {
        Invoke-Native "winget" (Get-WingetInstallArguments "Anthropic.ClaudeCode")
        Update-SessionPath
    }

# A fresh Windows refuses every .ps1 ("running scripts is disabled on this system"), so the owner could not run
# a maintenance script such as Restart-AIWorkPet.ps1 by hand (2026-11-15 VM). RemoteSigned for this user only:
# no administrator approval; scripts cloned by git run, files downloaded by a browser still need a signature.
# A policy forced by the organisation (MachinePolicy / UserPolicy) wins and is left alone.
function Test-ScriptPolicyAllows {
    foreach ($scope in @("MachinePolicy", "UserPolicy", "CurrentUser", "LocalMachine")) {
        $policy = [string](Get-ExecutionPolicy -Scope $scope)
        if ($policy -ne "Undefined") { return (@("RemoteSigned", "Unrestricted", "Bypass") -contains $policy) }
    }
    return $false
}
Invoke-Step -Name "script-policy" -Plan "execution policy RemoteSigned for this user only (no administrator)" `
    -IsDone { Test-ScriptPolicyAllows } `
    -Action {
        # "Set-ExecutionPolicy" raises when another scope (this process, or the organisation) overrides the
        # value it just stored; the stored value is what counts for later windows.
        try { Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned -Force } catch { }
        if (-not (Test-ScriptPolicyAllows)) {
            if (-not $Json) { Write-Host "[warn] script-policy: the execution policy is set by the organisation; run maintenance scripts with: powershell -ExecutionPolicy Bypass -File <script>" }
        }
    }

# 2. GitHub sign-in (browser; the owner approves the one-time device code) ---------------------------
if (-not $DryRun -and -not (Test-TailscaleConnected)) { [void](Close-TailscaleWelcome) }
Invoke-Step -Name "gh-login" -Plan "gh auth login --web --hostname github.com --git-protocol https (approve in the browser)" `
    -IsDone { Test-GhLoggedIn } `
    -Action {
        Invoke-Native "gh" @("auth", "login", "--web", "--hostname", "github.com", "--git-protocol", "https")
        Invoke-Native "gh" @("auth", "setup-git", "--hostname", "github.com")
    }

# 3. Code -------------------------------------------------------------------------------------------
# Ciel's art lives in its own project, CielPet (Kevin #1166), so the program checkout is small. The clone
# still skips blobs of older commits (--filter=blob:none): git history from before the split holds the old art.
function Test-CodeCheckedOut {
    return ((Test-GitRepo $InstallRoot) -and (Test-Path -LiteralPath (Join-Path $InstallRoot "orchestrator.py")))
}
Invoke-Step -Name "clone" -Plan ("gh repo clone {0} {1} -- --filter=blob:none --no-checkout; checkout main" -f $Repository, $InstallRoot) `
    -IsDone { Test-CodeCheckedOut } `
    -Action {
        if (-not (Test-GitRepo $InstallRoot)) {
            if ((Test-Path -LiteralPath $InstallRoot) -and @(Get-ChildItem -LiteralPath $InstallRoot -Force).Count -gt 0) {
                throw "InstallRoot exists, is not empty and is not a git clone: $InstallRoot"
            }
            Invoke-Native "gh" @("repo", "clone", $Repository, $InstallRoot, "--", "--filter=blob:none", "--no-checkout")
        }
        # A clone that stopped before its checkout (network loss) continues here on the next run.
        Invoke-Native "git" @("-C", $InstallRoot, "checkout", "main")
    }
Invoke-Step -Name "venv" -Plan "py -3.14 -m venv .venv; pip install -e .[desktop]" `
    -IsDone {
        $py = Get-VenvPython
        if (-not (Test-Path -LiteralPath $py)) { return $false }
        return (Test-NativeOk $py @("-c", "import ai_orchestrator, PIL"))
    } `
    -Action {
        $py = Get-VenvPython
        if (-not (Test-Path -LiteralPath $py)) { Invoke-Native "py" @("-3.14", "-m", "venv", (Join-Path $InstallRoot ".venv")) }
        Invoke-Native $py @("-m", "pip", "install", "--disable-pip-version-check", "-e", ($InstallRoot + "[desktop]"))
    }

# 4. Tailnet (never re-run "up" on a connected host) -------------------------------------------------
$loginPlan = "$VpnName up (official login server)"
$approvePlan = "; approve the device in the browser"
if ($LoginServer) {
    $loginPlan = "$VpnName up --login-server $LoginServer"
    $approvePlan = "; approve the device from a host already on that network"
}
if (-not $DryRun -and -not (Test-TailscaleConnected)) { [void](Close-TailscaleWelcome) }
Invoke-Step -Name "tailnet" -Plan ($loginPlan + $approvePlan) `
    -IsDone {
        if (-not (Test-TailscaleConnected)) { return $false }
        if ($LoginServer) {
            $prefs = Get-NativeText $VpnClient @("debug", "prefs")
            $current = ""
            try { $current = ($prefs | ConvertFrom-Json).ControlURL } catch { $current = "" }
            if ($current -and ($current.TrimEnd("/") -ne $LoginServer.TrimEnd("/"))) {
                throw "This host is connected to $current. Moving it to $LoginServer is gate G4 and is not done by the installer (use scripts\Join-CielSpace.ps1 to move it, or -LoginServer official to keep it)."
            }
        }
        return $true
    } `
    -Action {
        if ($LoginServer) {
            $exit = Invoke-TailscaleJoin $VpnClient @("up", "--login-server", $LoginServer)
            if ($null -ne $exit -and $exit -ne 0) { throw ("$VpnName up failed (exit {0})" -f $exit) }
        } else {
            Invoke-Native $VpnClient @("up")
        }
    }

# 5. Second Brain and machine bootstrap --------------------------------------------------------------
Invoke-Step -Name "second-brain" -Plan ("gh repo clone {0} {1}" -f $SecondBrainRepository, $SecondBrainPath) `
    -IsDone { Test-GitRepo $SecondBrainPath } `
    -Action { Invoke-Native "gh" @("repo", "clone", $SecondBrainRepository, $SecondBrainPath) }
Invoke-Step -Name "machine-bootstrap" -Plan "scripts\Initialize-AIMachine.ps1 -Profile default -ApproveMachineBootstrap" `
    -IsDone {
        $wrapper = Join-Path $InstallRoot "scripts\Invoke-AIController.ps1"
        if (-not (Test-Path -LiteralPath $wrapper)) { return $false }
        foreach ($index in @("session-routing.md", "projects.md", "workspace-map.md")) {
            if (-not (Test-Path -LiteralPath (Join-Path $SecondBrainPath ("90_System\indexes\" + $index)) -PathType Leaf)) { return $false }
        }
        $out = Get-NativeText (Get-PsExe) @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $wrapper, "rules-sync", "check")
        return ([bool]$out -and $out -match '"status":\s*"current"')
    } `
    -Action {
        $init = Join-Path $InstallRoot "scripts\Initialize-AIMachine.ps1"
        $initArguments = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $init, "-Profile", "default",
            "-SecondBrainPath", $SecondBrainPath, "-ProjectRegistryPath", $ProjectRegistryPath, "-ApproveMachineBootstrap")
        # A freshly cloned Second Brain has no system indexes (Git never syncs them): this computer builds its own.
        # Existing hosts already have them and take the unchanged path.
        $indexRoot = Join-Path $SecondBrainPath "90_System\indexes"
        $indexesMissing = @(@("session-routing.md", "projects.md", "workspace-map.md") |
            Where-Object { -not (Test-Path -LiteralPath (Join-Path $indexRoot $_) -PathType Leaf) })
        if ($indexesMissing.Count -gt 0) {
            $initArguments += @("-InitializeHostIndexes", "-ExpectedBrainOrigin", $SecondBrainRepository)
        }
        & (Get-PsExe) @initArguments
        if ($LASTEXITCODE -ne 0) { throw "Initialize-AIMachine.ps1 failed (exit $LASTEXITCODE)" }
    }

# 6. Ciel web pages (tailnet only, never public), startup entry and launch --------------------------
if (-not $SkipCiel) {
    foreach ($port in $ServePorts) {
        $servePort = $port
        Invoke-Step -Name ("serve-" + $servePort) -Plan ("{2} serve --bg --{1}={0} http://127.0.0.1:{0} (tailnet only)" -f $servePort, $ServeKind, $VpnName) `
            -IsDone { Test-ServePort $servePort } `
            -Action { Invoke-Native $VpnClient @("serve", "--bg", ("--{1}={0}" -f $servePort, $ServeKind), ("http://127.0.0.1:{0}" -f $servePort)) }
    }
    Invoke-Step -Name "ciel-startup" -Plan "scripts\Set-AIWorkPetStartup.ps1 -Action Enable" `
        -IsDone {
            $startup = [Environment]::GetFolderPath([Environment+SpecialFolder]::Startup)
            if (-not (Test-Path -LiteralPath (Join-Path $startup ([string][char]0x590F + [char]0x723E + ".lnk")))) { return $false }
            # 'outdated' is our shortcut with the icon from before #1166: Enable rewrites it. Any other occupant of the
            # path (conflict) is left alone, as before; without the script (dry run) an existing shortcut counts as done.
            $startupScript = Join-Path $InstallRoot "scripts\Set-AIWorkPetStartup.ps1"
            if (-not (Test-Path -LiteralPath $startupScript)) { return $true }
            try { $state = & $startupScript -Action Status } catch { return $true }
            return ($state.Status -ne 'outdated')
        } `
        -Action {
            & (Get-PsExe) -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallRoot "scripts\Set-AIWorkPetStartup.ps1") -Action Enable
            if ($LASTEXITCODE -ne 0) { throw "Set-AIWorkPetStartup.ps1 failed (exit $LASTEXITCODE)" }
        }
    # A local watchdog: the mailbox page is the only remote way to update or restart Ciel, so the computer itself
    # checks Ciel every 15 minutes and restarts it the graceful way when it is unreachable or runs stale code.
    Invoke-Step -Name "ciel-watchdog" -Plan "scripts\Set-AIWorkPetWatchdog.ps1 -Action Enable (scheduled task Show_CielWatchdog)" `
        -IsDone {
            return ($null -ne (Get-ScheduledTask -TaskName "Show_CielWatchdog" -TaskPath "\" -ErrorAction SilentlyContinue))
        } `
        -Action {
            & (Get-PsExe) -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallRoot "scripts\Set-AIWorkPetWatchdog.ps1") -Action Enable
            if ($LASTEXITCODE -ne 0) { throw "Set-AIWorkPetWatchdog.ps1 failed (exit $LASTEXITCODE)" }
        }
    # Kevin 2026-12-10 (#860): Ciel can also start at boot, before anyone logs on (scheduled task
    # Show_CielBootStart), so the computer is reachable again after an unattended restart. The owner is asked and
    # nothing is assumed: registering that task needs one administrator approval, the Ciel it starts has no desktop
    # until the logon, and on some computers that task runs with administrator rights (docs\MAYOR.md).
    # "-BootStart yes" or "no" answers in advance. With -Json, or where nobody can answer, "ask" means no.
    $bootPlan = "ask the owner: start Ciel at boot without a Windows logon (scripts\Set-AIWorkPetBootStart.ps1 -Action Enable -TailscaleUnattended, one administrator approval)"
    $bootTask = { $null -ne (Get-ScheduledTask -TaskName "Show_CielBootStart" -TaskPath "\" -ErrorAction SilentlyContinue) }
    if (& $bootTask) {
        $script:Results.Add([pscustomobject]@{ step = "ciel-boot-start"; status = "already-done"; plan = $bootPlan })
        if (-not $Json) { Write-Host "[skip] ciel-boot-start: already done" }
    } elseif ($DryRun) {
        $script:Results.Add([pscustomobject]@{ step = "ciel-boot-start"; status = "planned"; plan = $bootPlan })
        if (-not $Json) { Write-Host ("[plan] ciel-boot-start: {0}" -f $bootPlan) }
    } else {
        $bootWanted = ($BootStart -eq "yes")
        if ($BootStart -eq "ask" -and -not $Json -and [Environment]::UserInteractive) {
            Write-Host ""
            Write-Host "Start Ciel at boot, before anyone logs on to Windows?"
            Write-Host "  yes: after an unattended restart this computer can be reached again without a logon."
            Write-Host "       Needs one administrator approval now. Until you log on, Ciel runs without a desktop,"
            Write-Host "       and on some computers with administrator rights (see docs\MAYOR.md)."
            Write-Host "  no:  Ciel starts when you log on. This can be turned on later."
            $bootAnswer = ""
            try { $bootAnswer = [string](Read-Host "Start Ciel without a logon [y/N]") } catch { $bootAnswer = "" }
            $bootWanted = ($bootAnswer.Trim() -match '^(y|yes)$')
        }
        if (-not $bootWanted) {
            $script:Results.Add([pscustomobject]@{ step = "ciel-boot-start"; status = "skipped"; plan = $bootPlan })
            if (-not $Json) { Write-Host "[skip] ciel-boot-start: not wanted (later: powershell -ExecutionPolicy Bypass -File scripts\Set-AIWorkPetBootStart.ps1 -Action Enable -TailscaleUnattended, from an elevated PowerShell)" }
        } else {
            if (-not $Json) { Write-Host "[run ] ciel-boot-start: one administrator approval for the task Show_CielBootStart" }
            $bootScript = Join-Path $InstallRoot "scripts\Set-AIWorkPetBootStart.ps1"
            try {
                Start-Process -FilePath "powershell.exe" -Verb RunAs -Wait -WindowStyle Hidden `
                    -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ('"{0}"' -f $bootScript), "-Action", "Enable", "-TailscaleUnattended")
            } catch { }
            # The approval can be declined and the elevated window shows nothing: only the task itself counts.
            if (& $bootTask) {
                $script:Results.Add([pscustomobject]@{ step = "ciel-boot-start"; status = "done"; plan = $bootPlan })
                if (-not $Json) { Write-Host "       Restart this computer once and wait three minutes before the logon to see it work. If the task cannot sign in, store the Windows sign-in for Show_CielBootStart in Task Scheduler yourself." }
            } else {
                $script:Results.Add([pscustomobject]@{ step = "ciel-boot-start"; status = "not-enabled"; plan = $bootPlan })
                if (-not $Json) { Write-Host "[warn] ciel-boot-start: the task was not registered (approval not given, or it failed). Nothing else changed; Ciel starts at logon as before." }
            }
        }
    }
    Invoke-Step -Name "ciel-launch" -Plan "wscript scripts\Show-AIWorkPet.vbs" `
        -IsDone {
            $code = Get-HttpStatus "http://127.0.0.1:$($ServePorts[0])/"
            return ($code -gt 0 -and $code -lt 500)
        } `
        -Action {
            Start-Process -FilePath (Join-Path $env:SystemRoot "System32\wscript.exe") `
                -ArgumentList ('"{0}"' -f (Join-Path $InstallRoot "scripts\Show-AIWorkPet.vbs"))
        }
}

# 7. Self-check (read-only) -------------------------------------------------------------------------
$checks = [ordered]@{}
if (-not $DryRun) {
    $state = Get-TailscaleState
    $peerCount = 0
    if ($null -ne $state -and $state.PSObject.Properties["Peer"] -and $null -ne $state.Peer) {
        $peerCount = @($state.Peer.PSObject.Properties).Count
    }
    $checks["tailnet_connected"] = ($null -ne $state -and $state.BackendState -eq "Running")
    $checks["tailnet_peers"] = $peerCount
    $checks["gh_logged_in"] = (Test-GhLoggedIn)
    $checks["clone"] = (Test-GitRepo $InstallRoot)
    if (-not $SkipCiel) {
        $webOk = $false
        for ($i = 0; $i -lt 20 -and -not $webOk; $i++) {
            $code = Get-HttpStatus "http://127.0.0.1:$($ServePorts[0])/"
            $webOk = ($code -gt 0 -and $code -lt 500)
            if (-not $webOk) { Start-Sleep -Seconds 3 }
        }
        $checks["ciel_web_responding"] = $webOk
        foreach ($port in $ServePorts) { $checks[("serve_" + $port)] = (Test-ServePort $port) }
    }
}

$summary = [pscustomobject]@{
    kind = "ai-orch-install/1"
    dry_run = [bool]$DryRun
    install_root = $InstallRoot
    login_server = $(if ($LoginServer) { $LoginServer } else { "official" })
    steps = $script:Results
    checks = $checks
}
if ($Json) {
    $summary | ConvertTo-Json -Depth 5
} else {
    Write-Host ""
    if ($DryRun) {
        Write-Host "Dry run only: nothing was changed."
    } elseif (@($checks.Values | Where-Object { $_ -is [bool] -and -not $_ }).Count -eq 0) {
        Write-Host "Install complete. Next: sign in to Claude/Codex yourself, then send a test letter from Ciel to another host."
    } else {
        Write-Host "Install finished with failed checks:"
        $checks.GetEnumerator() | ForEach-Object { Write-Host ("  {0} = {1}" -f $_.Key, $_.Value) }
        exit 1
    }
}
