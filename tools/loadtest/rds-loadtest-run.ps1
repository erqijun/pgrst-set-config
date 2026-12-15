# RDS 模拟环境压测：测量各容器和宿主机进程的 CPU
# 用法: pwsh -File rds-loadtest-run.ps1 -Batch small|large [-Dur 8]
param([string]$Batch = 'small', [int]$Dur = 8)
$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$base = 'D:\ai-pro\supabase'
$anon = (Get-Content "$base\.env" | Where-Object { $_ -match '^ANON_KEY=' }) -replace '^ANON_KEY=',''
$env:ANON_KEY = $anon
$small = '/orders?select=id,tenant_id,amt&limit=1'
$large = '/orders?select=*'

function Get-HostCpu {
  # 返回 进程名 -> 累计 CPU 秒
  $h = @{}
  Get-CimInstance Win32_Process |
    Where-Object { $_.Name -match '^(com\.docker\.backend|vmmem\w*|wslrelay|com\.docker\.proxy|vpnkit)(\.exe)?$' } |
    ForEach-Object {
      $s = ([double]$_.UserModeTime + [double]$_.KernelModeTime) / 1e7
      if ($h.ContainsKey($_.Name)) { $h[$_.Name] += $s } else { $h[$_.Name] = $s }
    }
  $h
}

function Get-CtrCpu($c) {
  # 返回容器累计 CPU 秒（cgroup v2 优先，v1 兜底）
  $t = docker exec $c grep '^usage_usec' /sys/fs/cgroup/cpu.stat 2>$null
  if ("$t" -match 'usage_usec\s+(\d+)') { return [double]$Matches[1] / 1e6 } else { return $null }
}

function Get-RestCpu {
  # rds-rest 镜像里没有 shell，用辅助容器 cgroup-reader 从外部读它的 cgroup 计数；返回累计 CPU 秒
  $id = docker inspect rds-rest --format '{{.Id}}' 2>$null
  if (-not $id) { return $null }
  $t = docker exec cgroup-reader cat "/sys/fs/cgroup/docker/$id/cpu.stat" 2>$null
  if ("$t" -match 'usage_usec\s+(\d+)') { return [double]$Matches[1] / 1e6 } else { return $null }
}

function Run-One($r) {
  if ($r.ContainsKey('cpus')) {
    if ($r.cpus) { docker update --cpus $r.cpus rds-rest 2>&1 | Out-Null } else { docker update --cpu-quota -1 --cpu-period 0 rds-rest 2>&1 | Out-Null }
  }
  Start-Sleep -Seconds 4
  $h0 = Get-HostCpu
  $c0pg = Get-CtrCpu 'rds-pg'
  $c0rest = Get-RestCpu
  $t0 = Get-Date
  $p = $null
  if ($r.conc -gt 0) {
    $p = Start-Process node -ArgumentList @('rds-loadtest.js', $r.path, "$($r.conc)", "$Dur", $r.mode) `
      -WorkingDirectory $base -RedirectStandardOutput "$base\lt-out.json" -RedirectStandardError "$base\lt-err.txt" `
      -WindowStyle Hidden -PassThru
  }
  $samples = @()
  while (((Get-Date) - $t0).TotalSeconds -lt ($Dur + 1.5)) {
    $s = docker stats --no-stream --format '{{.Name}} {{.CPUPerc}}' rds-pg rds-rest 2>$null
    foreach ($line in $s) {
      if ("$line" -match '^(\S+) ([\d.]+)%') { $samples += [pscustomobject]@{ c = $Matches[1]; v = [double]$Matches[2] } }
    }
  }
  if ($p) { $p.WaitForExit(40000) | Out-Null }
  $h1 = Get-HostCpu
  $c1pg = Get-CtrCpu 'rds-pg'
  $c1rest = Get-RestCpu
  $t1 = Get-Date
  $load = $null
  if ($p) {
    $txt = Get-Content "$base\lt-out.json" -Raw
    if ($txt) { $load = $txt | ConvertFrom-Json }
  }
  $win = ($t1 - $t0).TotalSeconds
  $secs = if ($load) { [double]$load.seconds } else { $win }
  $peak = @{}
  foreach ($s in $samples) { if (-not $peak.ContainsKey($s.c) -or $s.v -gt $peak[$s.c]) { $peak[$s.c] = $s.v } }
  $hostCores = @{}
  foreach ($k in $h1.Keys) {
    $d = $h1[$k] - $(if ($h0.ContainsKey($k)) { $h0[$k] } else { 0 })
    $hostCores[$k] = [math]::Round($d / $secs, 3)
  }
  [pscustomobject]@{
    label    = $r.label
    conc     = $r.conc
    mode     = $r.mode
    load     = $load
    secs     = [math]::Round($secs, 2)
    pgCores  = $(if ($null -ne $c0pg -and $null -ne $c1pg) { [math]::Round(($c1pg - $c0pg) / $secs, 3) } else { $null })
    restCores = $(if ($null -ne $c0rest -and $null -ne $c1rest) { [math]::Round(($c1rest - $c0rest) / $secs, 3) } else { $null })
    pgPeak   = $peak['rds-pg']
    restPeak = $peak['rds-rest']
    host     = $hostCores
    samples  = $samples.Count
  }
}

# 等主栈启动过程结束，避免它的启动开销混进测量
foreach ($i in 1..60) {
  $st = docker ps --format '{{.Status}}' 2>$null
  if (-not ($st | Where-Object { $_ -match 'starting' })) { "容器状态已稳定（等待 $($i*2)s）"; break }
  Start-Sleep -Seconds 2
}

$runs = @()
if ($Batch -eq 'small') {
  $runs = @(
    @{ label = '空闲（无压测）';        path = $small; conc = 0;   mode = 'keepalive' },
    @{ label = '小结果 复用连接 c=1';   path = $small; conc = 1;   mode = 'keepalive' },
    @{ label = '小结果 新建连接 c=1';   path = $small; conc = 1;   mode = 'newconn' },
    @{ label = '小结果 复用连接 c=100'; path = $small; conc = 100; mode = 'keepalive' },
    @{ label = '小结果 新建连接 c=100'; path = $small; conc = 100; mode = 'newconn' }
  )
} elseif ($Batch -eq 'large') {
  $runs = @(
    @{ label = '空闲（无压测）';        path = $large; conc = 0;   mode = 'keepalive' },
    @{ label = '全表 复用连接 c=1';     path = $large; conc = 1;   mode = 'keepalive' },
    @{ label = '全表 复用连接 c=100';   path = $large; conc = 100; mode = 'keepalive' },
    @{ label = '全表 新建连接 c=100';   path = $large; conc = 100; mode = 'newconn' }
  )
} elseif ($Batch -eq 'tuning') {
  # 每轮开始前按 cpus 调整 rds-rest 可用的 CPU 数（$null 表示不限制）
  $runs = @(
    @{ label = '小结果 复用连接 c=10';           path = $small; conc = 10;  mode = 'keepalive'; cpus = $null },
    @{ label = '小结果 复用连接 c=50';           path = $small; conc = 50;  mode = 'keepalive'; cpus = $null },
    @{ label = '小结果 复用连接 c=100（重复 1）'; path = $small; conc = 100; mode = 'keepalive'; cpus = $null },
    @{ label = '小结果 复用连接 c=100（重复 2）'; path = $small; conc = 100; mode = 'keepalive'; cpus = $null },
    @{ label = '小结果 c=100，rest 限 2 个 CPU';  path = $small; conc = 100; mode = 'keepalive'; cpus = '2' },
    @{ label = '小结果 c=100，rest 限 1 个 CPU';  path = $small; conc = 100; mode = 'keepalive'; cpus = '1' },
    @{ label = '小结果 c=100，rest 恢复不限制';   path = $small; conc = 100; mode = 'keepalive'; cpus = $null }
  )
}

$results = @()
foreach ($r in $runs) {
  $o = Run-One $r
  $results += $o
  ''
  "=== $($o.label) ==="
  if ($o.load) {
    $l = $o.load
    "请求 $($l.requests) 次，$($l.seconds)s，$($l.rps) 次/秒；延迟 p50 $($l.p50_ms)ms / p95 $($l.p95_ms)ms / p99 $($l.p99_ms)ms / 最大 $($l.max_ms)ms"
    "连接错误 $($l.errors)，非 200 响应 $($l.non200 | ConvertTo-Json -Compress)；共传输 $($l.mb) MB；压测进程自身占用 $($l.nodeCpuCores) 核"
  } else { "无压测，窗口 $($o.secs)s" }
  "rds-pg（数据库）: 平均 $($o.pgCores) 核，docker stats 峰值 $($o.pgPeak)%"
  "rds-rest:          平均 $(if ($null -eq $o.restCores) { '未测到' } else { "$($o.restCores) 核" })，docker stats 峰值 $($o.restPeak)%"
  foreach ($k in ($o.host.Keys | Sort-Object)) { "宿主机 $k : 平均 $($o.host[$k]) 核" }
}
$results | ConvertTo-Json -Depth 5 | Set-Content "$base\lt-results-$Batch.json" -Encoding UTF8
''
"结果已写入 lt-results-$Batch.json（docker stats 每轮采样 $($results[0].samples) 条）"
