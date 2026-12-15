# 单场景压测：对指定的 rest 容器重复测试若干轮，测量每轮 rest 和数据库的 CPU
# 用法: powershell -File rds-loadtest-once.ps1 -RestName rds-rest -Port 18000 -Conc 100 -Reps 3 [-Cpus 2] [-Tag 名称]
#   -Cpus 不填表示把该容器的 CPU 限制取消；填数字表示限制为这么多个 CPU
#   -Tag 填了就把每轮结果写入 results-<Tag>.json
# 依赖: Node.js 18；辅助容器 cgroup-reader（需要 --cgroupns=host 启动）用来读 rest 容器的 CPU 计数
param(
  [string]$RestName = 'rds-rest',
  [int]$Port = 18000,
  [int]$Conc = 100,
  [string]$Mode = 'keepalive',
  [string]$Path = '/orders?select=id,tenant_id,amt&limit=1',
  [int]$Reps = 1,
  [int]$Dur = 8,
  [string]$Cpus = '',
  [string]$Tag = '',
  # 加上 -Poll 表示压测期间反复调用 docker stats 采样峰值（会干扰被测的 rest，见结论文档）
  [switch]$Poll
)
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
$base = 'D:\ai-pro\supabase'
$toolDir = "$base\pgrst-set-config\tools\loadtest"
$pgName = 'rds-pg'
$env:ANON_KEY = (Get-Content "$base\.env" | Where-Object { $_ -match '^ANON_KEY=' }) -replace '^ANON_KEY=',''
$env:LT_PORT = "$Port"
$outFile = "$base\lt-once-out.json"
$errFile = "$base\lt-once-err.txt"

function Get-PgCpu {
  $t = docker exec $pgName grep '^usage_usec' /sys/fs/cgroup/cpu.stat 2>$null
  if ("$t" -match 'usage_usec\s+(\d+)') { return [double]$Matches[1] / 1e6 } else { return $null }
}
function Get-RestCpu {
  # rest 镜像里没有 shell，用辅助容器从外部读它的 cgroup 计数
  $id = docker inspect $RestName --format '{{.Id}}' 2>$null
  if (-not $id) { return $null }
  $t = docker exec cgroup-reader cat "/sys/fs/cgroup/docker/$id/cpu.stat" 2>$null
  if ("$t" -match 'usage_usec\s+(\d+)') { return [double]$Matches[1] / 1e6 } else { return $null }
}
function Median($a) {
  $s = @($a | Sort-Object)
  if ($s.Count -eq 0) { return $null }
  return $s[[int][math]::Floor(($s.Count - 1) / 2)]
}

if ($Cpus) {
  docker update --cpus $Cpus $RestName 2>&1 | Out-Null
} else {
  docker update --cpu-quota -1 --cpu-period 0 $RestName 2>&1 | Out-Null
}

$rows = @()
foreach ($rep in 1..$Reps) {
  Start-Sleep -Seconds 4
  $r0 = Get-RestCpu
  $p0 = Get-PgCpu
  $t0 = Get-Date
  $proc = Start-Process node -ArgumentList @('rds-loadtest.js', $Path, "$Conc", "$Dur", $Mode) `
    -WorkingDirectory $toolDir -RedirectStandardOutput $outFile -RedirectStandardError $errFile `
    -WindowStyle Hidden -PassThru
  $peakRest = 0.0
  $peakPg = 0.0
  if ($Poll) {
    while (((Get-Date) - $t0).TotalSeconds -lt ($Dur + 1.5)) {
      foreach ($line in (docker stats --no-stream --format '{{.Name}} {{.CPUPerc}}' $pgName $RestName 2>$null)) {
        if ("$line" -match '^(\S+) ([\d.]+)%') {
          $v = [double]$Matches[2]
          if ($Matches[1] -eq $pgName -and $v -gt $peakPg) { $peakPg = $v }
          if ($Matches[1] -eq $RestName -and $v -gt $peakRest) { $peakRest = $v }
        }
      }
    }
  } else {
    Start-Sleep -Milliseconds ([int](($Dur + 1.5) * 1000))
  }
  $proc.WaitForExit(40000) | Out-Null
  $r1 = Get-RestCpu
  $p1 = Get-PgCpu
  $l = $null
  $txt = Get-Content $outFile -Raw
  if ($txt) { $l = $txt | ConvertFrom-Json }
  if (-not $l) {
    "第 $rep 轮: 压测脚本没有输出结果"
    if (Test-Path $errFile) { Get-Content $errFile | Select-Object -First 5 }
    continue
  }
  $secs = [double]$l.seconds
  $rest = [math]::Round(($r1 - $r0) / $secs, 3)
  $pg = [math]::Round(($p1 - $p0) / $secs, 3)
  $perReq = [math]::Round((($r1 - $r0) / $secs) / [double]$l.rps * 1000, 2)
  $rows += [pscustomobject]@{
    rep = $rep; rps = [double]$l.rps; p50 = [double]$l.p50_ms; p99 = [double]$l.p99_ms
    requests = [int]$l.requests; errors = [int]$l.errors; non200 = $l.non200
    restCores = $rest; restPeak = $peakRest; pgCores = $pg; pgPeak = $peakPg; restMsPerReq = $perReq
  }
  "第 $rep 轮: $($l.rps) 次/秒; p50 $($l.p50_ms) ms; p99 $($l.p99_ms) ms; 错误 $($l.errors); rest $rest 核 (峰值 $peakRest%), 每个 $($perReq) ms; 数据库 $pg 核 (峰值 $peakPg%)"
}

if ($rows.Count -gt 0) {
  $f = { param($n) $rows | ForEach-Object { $_.$n } }
  "汇总（$($rows.Count) 轮）: 吞吐 $([math]::Round(($f.Invoke('rps') | Measure-Object -Minimum -Maximum).Minimum))-$([math]::Round(($f.Invoke('rps') | Measure-Object -Minimum -Maximum).Maximum)) 次/秒; rest $(($f.Invoke('restCores') | Measure-Object -Minimum -Maximum).Minimum)-$(($f.Invoke('restCores') | Measure-Object -Minimum -Maximum).Maximum) 核; 每个请求 rest $(($f.Invoke('restMsPerReq') | Measure-Object -Minimum -Maximum).Minimum)-$(($f.Invoke('restMsPerReq') | Measure-Object -Minimum -Maximum).Maximum) ms; 数据库 $(($f.Invoke('pgCores') | Measure-Object -Minimum -Maximum).Minimum)-$(($f.Invoke('pgCores') | Measure-Object -Minimum -Maximum).Maximum) 核"
  if ($Tag) {
    $rows | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $toolDir "results-$Tag.json") -Encoding UTF8
    "每轮结果已写入 results-$Tag.json"
  }
}
Remove-Item $outFile, $errFile -ErrorAction SilentlyContinue
