#Requires -Version 5.1
# Run with powershell.exe or pwsh -NoProfile -File tests/start-health.tests.ps1.
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $repoRoot 'start.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($launcher, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }

# Load only functions, never the launcher's install/start/stop entry point.
foreach ($function in $ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $false)) {
    . ([scriptblock]::Create($function.Extent.Text))
}

function Assert-True($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$server = $null
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$originalProxy = [System.Net.WebRequest]::DefaultWebProxy
try {
    New-Item -ItemType Directory -Path $tempDir | Out-Null
    # A raw loopback listener needs no HTTP URL reservation or administrator privileges.
    $server = Start-Job {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        Write-Output $listener.LocalEndpoint.Port
        try {
            while ($true) {
                $client = $listener.AcceptTcpClient()
                try {
                    $stream = $client.GetStream()
                    $reader = New-Object System.IO.StreamReader($stream)
                    $path = ($reader.ReadLine() -split ' ')[1]
                    while ($reader.ReadLine() -ne '') {}
                    $status = '200 OK'
                    $body = switch ($path) {
                        '/healthy' { '{"server":"inkscape-mcp"}' }
                        '/other' { '{"server":"another-server"}' }
                        '/missing' { '{}' }
                        '/invalid' { 'not json' }
                        '/error' { $status = '503 Service Unavailable'; '{"server":"inkscape-mcp"}' }
                        '/redirect' { $status = '302 Found'; '{"server":"inkscape-mcp"}' }
                        default { '<html>dashboard</html>' }
                    }
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
                    $headers = [System.Text.Encoding]::ASCII.GetBytes(
                        "HTTP/1.1 $status`r`nContent-Type: application/json`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n"
                    )
                    $stream.Write($headers, 0, $headers.Length)
                    $stream.Write($bytes, 0, $bytes.Length)
                } finally {
                    $client.Close()
                }
                if ($path -eq '/shutdown') { break }
            }
        } finally {
            $listener.Stop()
        }
    }
    $port = $null
    for ($i = 0; $i -lt 100 -and -not $port; $i++) {
        $port = Receive-Job $server
        if (-not $port) { Start-Sleep -Milliseconds 100 }
    }
    Assert-True $port 'Loopback test server did not start.'
    $baseUrl = "http://127.0.0.1:$port"
    [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy('http://127.0.0.1:1', $false)
    $proxiedRequest = [System.Net.HttpWebRequest]::Create("$baseUrl/healthy")
    $proxiedRequest.Timeout = 1000
    $proxyFailed = $false
    try { $proxiedRequest.GetResponse().Close() } catch { $proxyFailed = $true }
    Assert-True $proxyFailed 'The test proxy must block requests without an explicit bypass.'
    function Invoke-RestMethod { throw 'Simulated PowerShell web cmdlet timeout' }
    function Invoke-WebRequest { throw 'Simulated PowerShell web cmdlet timeout' }

    Assert-True (Test-OurHealth "$baseUrl/healthy") 'Our healthy backend must bypass the default proxy and web cmdlets.'
    foreach ($path in @('other', 'missing', 'invalid', 'error', 'redirect')) {
        Assert-True (-not (Test-OurHealth "$baseUrl/$path")) "Invalid health response accepted: $path"
    }
    Assert-True (-not (Test-OurHealth 'http://127.0.0.1:1/')) 'An unreachable backend must not be healthy.'
    Assert-True (Test-HttpOk "$baseUrl/dashboard") 'Dashboard probing must also bypass the proxy.'
    Assert-True (-not (Test-HttpOk "$baseUrl/error")) 'A failed dashboard response must not be healthy.'
    Assert-True ([System.Net.WebRequest]::DefaultWebProxy.GetProxy([uri]'http://example.com/').Port -eq 1) 'Probing must not change the global proxy.'

    $BackendOnly = $true
    $Json = $false
    $HealthUrl = "$baseUrl/healthy"
    $BackendPort = $port
    $RepoRoot = $repoRoot
    $BackendLog = Join-Path $tempDir 'backend.log'
    $PidFile = Join-Path $tempDir 'pids.json'
    $LogDir = $tempDir
    $McpHttpUrl = "$baseUrl/mcp"
    function Say {}
    function Find-Exe { return 'unused' }
    function Start-Hidden { return (Get-Process -Id $PID) }
    function Stop-Tree { throw 'A healthy backend must never be killed during startup.' }
    # Exercise the real readiness loop, then the final health check after a readiness timeout.
    Invoke-Start
    Assert-True (Test-Path -LiteralPath $PidFile) 'Healthy startup must save its PID record.'
    function Wait-Until { return $false }
    Invoke-Start
    Assert-True (Test-OurHealth $HealthUrl) 'Backend must remain healthy after readiness timeout.'

    function Test-PythonInstalled { return $true }
    function Test-WebInstalled { return $true }
    function Find-Inkscape { return $null }
    function Get-RepoVersion { return 'test' }
    function Get-Listener { return [pscustomobject]@{ ProcId = $PID; Name = 'test-backend' } }
    $report = Invoke-Check
    Assert-True $report.running 'Rerun must recognize the listening healthy backend.'
    Assert-True ($report.exit_code -ne 1) 'Rerun must not report the healthy backend as a port conflict.'

    # Run the actual already-running dispatch in a child shell because it exits the script.
    $statements = $ast.EndBlock.Statements
    $checkStatement = $statements | Where-Object { $_.Extent.Text -eq '$report = Invoke-Check' } | Select-Object -Last 1
    $installStatement = $statements | Where-Object { $_.Extent.Text -eq 'Invoke-Install' }
    $dispatch = $ast.Extent.Text.Substring(
        $checkStatement.Extent.StartOffset, $installStatement.Extent.StartOffset - $checkStatement.Extent.StartOffset
    )
    $command = @'
function Invoke-Check { return @{ running = $true; exit_code = 0 } }
function Say { param($Text, $Color) Write-Output $Text }
function Invoke-Start { throw 'Rerun must not start another backend.' }
function Invoke-Install { throw 'Rerun must not reinstall.' }
function Stop-Tree { throw 'Rerun must not kill the backend.' }
'@
    $output = & (Get-Process -Id $PID).Path -NoProfile -Command ($command + "`n" + $dispatch)
    Assert-True ($LASTEXITCODE -eq 0) 'Already-running dispatch must exit successfully.'
    Assert-True (($output -join "`n") -match 'already running') 'Already-running dispatch was not exercised.'

    $HealthUrl = "$baseUrl/other"
    function Show-LogTail {}
    function Stop-Tree { throw 'Expected unhealthy backend cleanup' }
    $cleanupReached = $false
    try { Invoke-Start } catch {
        $cleanupReached = $_.Exception.Message -eq 'Expected unhealthy backend cleanup'
    }
    Assert-True $cleanupReached 'Startup failure must still clean up a backend that fails its health check.'
    Write-Output 'Launcher health tests passed.'
} finally {
    [System.Net.WebRequest]::DefaultWebProxy = $originalProxy
    if ($server) {
        if ($port) {
            try { Invoke-LocalHttp "$baseUrl/shutdown" | Out-Null } catch {}
        }
        Stop-Job $server
        Remove-Job $server -Force
    }
    if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force }
}
