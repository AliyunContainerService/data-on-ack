# guest-exec-server.ps1 — 在 Windows 虚拟机内提供最小 HTTP 命令服务（默认监听 5000）。
#
# 为什么需要它：容器侧的启动计时、nvidia-smi 验证、winvm-e2b.py guest、winvm-bench.py
# 都通过 QEMU 的 hostfwd 把宿主端口映射到 guest 的 5000，再调用本服务执行命令。
#
# 接口：
#   GET /?cmd=<URL 编码的命令>   同步执行，返回输出与 rc=<退出码>，最长等待 120 秒
#   GET /?bg=<URL 编码的命令>    异步执行，立即返回 "bg started"
#   GET /?file=<URL 编码的路径>  读取文件内容
#
# 安装（在母盘里执行一次，然后关机打快照）：
#   powershell -ExecutionPolicy Bypass -File C:\winvm\guest-exec-server.ps1 -Install
# 卸载：
#   powershell -ExecutionPolicy Bypass -File C:\winvm\guest-exec-server.ps1 -Uninstall
#
# 安全提示：该服务无认证，只应通过 QEMU 的用户态网络（仅宿主可访问的 hostfwd）暴露，
# 不要把 guest 的 5000 端口桥接到公网。生产环境请自行加认证或限制来源。
param(
  [switch]$Install,
  [switch]$Uninstall,
  [int]$Port = 5000
)

$ErrorActionPreference = "Stop"
$selfDir = "C:\winvm"
$selfPath = Join-Path $selfDir "guest-exec-server.ps1"
$taskName = "WinvmExecServer"

if ($Uninstall) {
  schtasks /Delete /TN $taskName /F 2>$null | Out-Null
  Write-Output "uninstalled $taskName"
  exit 0
}

if ($Install) {
  New-Item -ItemType Directory -Force -Path $selfDir | Out-Null
  if ($PSCommandPath -ne $selfPath) { Copy-Item -Force $PSCommandPath $selfPath }
  $action = "powershell -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$selfPath`" -Port $Port"
  schtasks /Create /TN $taskName /SC ONSTART /RU SYSTEM /RL HIGHEST /TR $action /F | Out-Null
  schtasks /Run /TN $taskName | Out-Null
  Write-Output "installed and started $taskName on port $Port"
  exit 0
}

function Log($m) { Add-Content -Path (Join-Path $selfDir "exec-server.log") -Value ("{0} {1}" -f (Get-Date -Format o), $m) }

# 加固：QEMU 用户态网络（user-net）下 guest 固定拿到 10.0.2.15，宿主经 hostfwd 访问的正是这个地址。
# 优先只绑该地址，避免这台虚拟机被桥接到其它网络时命令服务对外可达；
# 取不到该地址（例如改用桥接/自定义网段）才回落到全网卡，并在日志里显式告警。
$bindAddr = [System.Net.IPAddress]::Any
try {
  $preferred = [System.Net.IPAddress]::Parse("10.0.2.15")
  $hasPreferred = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
    ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
    Where-Object { $_.Address.Equals($preferred) }
  if ($hasPreferred) { $bindAddr = $preferred }
} catch { }
$listener = New-Object System.Net.Sockets.TcpListener($bindAddr, $Port)
$listener.Start()
if ($bindAddr.Equals([System.Net.IPAddress]::Any)) {
  Log "WARNING listening $Port on ALL addresses (10.0.2.15 not found). Restrict exposure via hostfwd only."
} else {
  Log ("listening {0}:{1}" -f $bindAddr, $Port)
}

while ($true) {
  $client = $null
  try {
    $client = $listener.AcceptTcpClient()
    $client.ReceiveTimeout = 15000
    $stream = $client.GetStream()
    $buf = New-Object byte[] 16384
    $n = $stream.Read($buf, 0, 16384)
    if ($n -le 0) { $client.Close(); continue }
    $req = [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
    $first = ($req -split "`r`n")[0]
    $cmd = ""; $bg = ""; $file = ""
    if ($first -match "GET /\?(\S*) HTTP") {
      foreach ($pair in ($Matches[1] -split "&")) {
        $kv = $pair -split "=", 2
        if ($kv.Count -eq 2) {
          $v = [Uri]::UnescapeDataString($kv[1])
          switch ($kv[0]) {
            "cmd"  { $cmd = $v }
            "bg"   { $bg = $v }
            "file" { $file = $v }
          }
        }
      }
    }
    $out = "ok"
    if ($cmd) {
      # 每次用唯一文件名，避免上一次命令的子进程占住输出文件导致读到旧内容
      $id = [Guid]::NewGuid().ToString("N").Substring(0, 8)
      $bat = Join-Path $env:TEMP "winvm-cmd-$id.bat"
      $txt = Join-Path $env:TEMP "winvm-out-$id.txt"
      Set-Content -Path $bat -Value $cmd -Encoding ASCII
      $p = Start-Process cmd.exe -ArgumentList "/c `"$bat`" > `"$txt`" 2>&1" -WindowStyle Hidden -PassThru
      if (-not $p.WaitForExit(120000)) { try { $p.Kill() } catch {}; $out = "TIMEOUT 120s" }
      else {
        Start-Sleep -Milliseconds 200
        $out = (Get-Content $txt -Raw -ErrorAction SilentlyContinue) + "`nrc=" + $p.ExitCode
      }
      Remove-Item -Force $bat, $txt -ErrorAction SilentlyContinue
    } elseif ($bg) {
      $id = [Guid]::NewGuid().ToString("N").Substring(0, 8)
      $bat = Join-Path $env:TEMP "winvm-bg-$id.bat"
      Set-Content -Path $bat -Value $bg -Encoding ASCII
      Start-Process cmd.exe -ArgumentList "/c `"$bat`"" -WindowStyle Hidden | Out-Null
      $out = "bg started"
    } elseif ($file) {
      if (Test-Path $file) { $out = Get-Content $file -Raw -ErrorAction SilentlyContinue } else { $out = "no such file: $file" }
    }
    if ($null -eq $out) { $out = "" }
    $body = [System.Text.Encoding]::UTF8.GetBytes($out)
    $header = "HTTP/1.1 200 OK`r`nContent-Type: text/plain; charset=utf-8`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($header)
    $stream.Write($hb, 0, $hb.Length); $stream.Write($body, 0, $body.Length); $stream.Flush()
    $client.Close()
  } catch {
    Log "loop err: $_"
    if ($client) { try { $client.Close() } catch {} }
  }
}
