param(
    [Parameter(Mandatory=$true)][string]$EventName,
    [Parameter(Mandatory=$true)][string]$Ref,
    [string]$BaseSha = ""
)

$ErrorActionPreference = "Stop"
$LVVersion = "2026"
$LVPath = "C:\Program Files\National Instruments\LabVIEW 2026\LabVIEW.exe"
$LVIni = "C:\Program Files\National Instruments\LabVIEW 2026\LabVIEW.ini"
$Workspace = "C:\workspace"

# 0a. Ensure VI Server TCP/IP is enabled on port 3363 and startup dialogs are suppressed
$iniContent = if (Test-Path $LVIni) { Get-Content $LVIni -Raw } else { "[LabVIEW]`r`n" }
$settings = @{
    "server.tcp.enabled" = "True"
    "server.tcp.port"    = "3363"
    "server.tcp.access"  = '"+127.0.0.1;+localhost"'
    "ShowWelcomeDialog"  = "False"
    "ShowGettingStarted" = "False"
}

foreach ($key in $settings.Keys) {
    $val = $settings[$key]
    if ($iniContent -match "(?m)^$([regex]::Escape($key))=") {
        $iniContent = $iniContent -replace "(?m)^$([regex]::Escape($key))=.*", "$key=$val"
    } else {
        $iniContent += "`r`n$key=$val"
    }
}
Set-Content -Path $LVIni -Value $iniContent -Encoding ASCII

# 0b. Start LabVIEW manually in the background and check if it stays alive or exits immediately
Write-Host "=== 0. Startup LabVIEW ==="
$proc = Start-Process -FilePath $LVPath -PassThru
Start-Sleep -Seconds 15

if ($proc.HasExited) {
    Write-Error "LabVIEW.exe exited prematurely with code $($proc.ExitCode)! (Common cause: missing license or DLL in container)"
    exit 1
}

# 0c. Check if LabVIEW actually opened port 3363
$listening = Get-NetTCPConnection -LocalPort 3363 -State Listen -ErrorAction SilentlyContinue
if (-not $listening) {
    Write-Warning "LabVIEW.exe is running (PID $($proc.Id)), but port 3363 is NOT listening yet. Check LabVIEW.ini or license prompts."
} else {
    Write-Host "Port 3363 is listening! Proceeding with LabVIEWCLI..."
}

Set-Location $Workspace
# Prevent Git "dubious ownership" errors on mounted Windows volumes
git config --global --add safe.directory $Workspace

# 1. MASS COMPILE (All triggers)
Write-Host "=== 1. Running Mass Compile ==="
LabVIEWCLI -OperationName MassCompile `
    -DirectoryToCompile "$Workspace\Source" `
    -LabVIEWPath $LVPath `
    -Headless

# 2. VI COMPARE (PRs only)
#if ($EventName -eq "pull_request" -and $BaseSha) {
if ($True) {
    Write-Host "=== 2. Generating VI Comparison Reports ==="
    
    # Three-dot diff ($BaseSha...HEAD) finds ONLY files modified in this PR branch
    #$changed = git diff --name-only --diff-filter=M "$BaseSha...HEAD" -- "*.vi" "*.ctl"
    $changed = git diff --name-only --diff-filter=M "$BaseSha^..HEAD" -- "*.vi" "*.ctl"
    
    if ($changed) {
        $baseWorktree = Join-Path $env:TEMP "lv-base-worktree"
        $reportDir = "$Workspace\diff-report"
        
        if (Test-Path $baseWorktree) { Remove-Item -Recurse -Force $baseWorktree }
        New-Item -ItemType Directory -Force -Path $reportDir | Out-Null

        # Check out the full base commit so base VIs resolve all subVIs and typedefs
        git worktree add --detach "$baseWorktree" "$BaseSha"

        try {
            foreach ($relPath in $changed) {
                $headFile = Join-Path $Workspace $relPath
                $baseFile = Join-Path $baseWorktree $relPath

                $safeName = ($relPath -replace '[\\/]', '_') + ".html"
                $reportPath = Join-Path $reportDir $safeName

                Write-Host "Comparing $relPath..."
                LabVIEWCLI -OperationName CreateComparisonReport `
                    -vi1 "$baseFile" `
                    -vi2 "$headFile" `
                    -reportType "HTMLSingleFile" `
                    -reportPath "$reportPath" `
                    -LabVIEWPath $LVPath
            }
        }
        finally {
            # Clean up the temporary git worktree
            git worktree remove --force "$baseWorktree"
        }
    } else {
        Write-Host "No modified .vi or .ctl files found in this PR."
    }
}


# 3. VI ANALYZER (Changed files on PR; Full project on Release/Nightly)
#if ($EventName -eq "pull_request" -and $BaseSha) {
if ($False) {
    Write-Host "=== 3A. Running VI Analyzer (Changed Files) ==="
    $changed = git diff --name-only --diff-filter=AM $BaseSha HEAD -- "*.vi" "*.ctl"
    if ($changed) {
        [xml]$cfg = Get-Content "$Workspace\.github\ci\rules.viancfg"
        $itemsNode = $cfg.VIAnalyzerConfig.items
        $itemsNode.RemoveAll()

        foreach ($relPath in $changed) {
            $fullPath = Join-Path $Workspace $relPath
            $itemNode = $cfg.CreateElement("item")
            $itemNode.InnerText = $fullPath
            $itemsNode.AppendChild($itemNode) | Out-Null
        }

        $prCfgPath = Join-Path $env:TEMP "pr-rules.viancfg"
        $rslReport = "$Workspace\vian-pr-report.rsl"
        $cfg.Save($prCfgPath)

        LabVIEWCLI -OperationName RunVIAnalyzer `
            -ConfigPath "$prCfgPath" `
            -ReportPath "$rslReport" `
            -ReportSaveType RSL `
            -LabVIEWPath $LVPath `
            -Headless

        $lines = Get-Content $rslReport
        $highFailures = $lines | Where-Object { $_ -match "`tHigh`t" }
        if ($highFailures) {
            Write-Error "VI Analyzer found $($highFailures.Count) High-Priority failure(s)."
            exit 1
        }
    }
}
elseif ($EventName -eq "schedule" -or $Ref -like "refs/heads/release/*" -or $Ref -like "refs/tags/v*") {
    Write-Host "=== 3B. Running VI Analyzer (Full Project) ==="
    LabVIEWCLI -OperationName RunVIAnalyzer `
        -ConfigPath "$Workspace\.github\ci\rules.viancfg" `
        #-ConfigPath "$Workspace\Source" `
        -ReportPath "$Workspace\vian-full-report.html" `
        -ReportSaveType HTML `
        -LabVIEWPath $LVPath `
        -Headless
}

# 4. CARAYA UNIT TESTS (All triggers)
Write-Host "=== 4. Running Caraya Unit Tests ==="
$carayaEngine = "C:\Program Files\National Instruments\LabVIEW $LVVersion\vi.lib\addons\_JKI Toolkits\Caraya\CarayaCLIExecutionEngine.vi"
g-cli --lv-ver $LVVersion --arch 64 "$carayaEngine" -- -s "$Workspace\Source\UnitTests" -x "$Workspace\caraya-junit.xml"

# 5. BUILD EXE / PPL (Push to develop, release/*, or tags)
if ($EventName -eq "push") {
    Write-Host "=== 5. Building Application / Packed Library ==="
    LabVIEWCLI -OperationName ExecuteBuildSpec `
        -ProjectPath "$Workspace\Source\LV_Calculator.lvproj" `
        -BuildSpecName "Functions" `
        -TargetName "My Computer" `
        -LabVIEWPath $LVPath `
        -Headless
}
