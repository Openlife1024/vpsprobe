<#
vpsprobe.ps1 — VPS 性能体检 / 漂移监测（Windows，PowerShell 5.1+）
https://github.com/Openlife1024/vpsprobe

一键运行（管理员 PowerShell）:
  irm https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.ps1 | iex
带参数:
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.ps1))) -Gb

每次运行做一轮固定方法的测试，结果追加到 %USERPROFILE%\.vpsprobe\history.csv。
超售机器的邻居抖动是常态，所以：
  - CPU 每项连跑 3 次取中位数，并记录 3 次之间的抖动幅度
  - 趋势判定用「近期中位数 vs 基线中位数」，不拿单次结果下结论
  CPU  : 7-Zip 内置基准（单线程 / 全线程，MIPS），版本与参数固定
  频率 : 7-Zip 实测的单线程 / 全线程有效频率（固定指令数 ÷ 真实用时，不读虚拟化平台报告的数值）
  实得核数: 全线程测试中解压部分的 CPU 占用（标称 N 核，满载时实际用上了几核）
  内存 : 全线程顺序读/写带宽（内置 C# 代码，无需下载），每线程独立缓冲区（总计约 512MB），各 3 秒 x3 次
  磁盘 : Microsoft DiskSpd 4K 随机读/写，QD32，关闭缓存，各 15 秒
  可选 : -Gb 运行 Geekbench 6 并上传，留下第三方可查的结果链接
  定时 : -Schedule 4 每天分 4 个时段自动跑，看得到高峰期的表现；报告里给出「最差 10% vs 中位数」的稳定性
#>
param(
  [switch]$Gb,
  [switch]$NoDisk,
  [switch]$History,
  [string]$Schedule,
  [switch]$Unschedule,
  [string]$DataDir,
  [switch]$Help
)

$ErrorActionPreference = 'Continue'   # PS 5.1 下 Stop 会把原生程序的 stderr 当异常
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$Version   = '1.3.0'
$ScriptUrl = if ($env:VPSPROBE_URL) { $env:VPSPROBE_URL } else { 'https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.ps1' }

# ---- 固定参数：方法恒定是趋势可比的前提。改了这些，旧历史就不可比了 ----
$SzVer      = '25.01'
$GbVer      = '6.7.2'
$SzRounds   = 3            # CPU 每项重复次数（取中位数）
$SzIter     = 3            # 每次 7z 基准的迭代数
$SzDict     = '-md23'
$DiskSize   = '256M'
$DiskTime   = 15
$DiskSpdUrl = 'https://github.com/microsoft/diskspd/releases/download/v2.3/DiskSpd.ZIP'
$MemTime    = 3            # 内存带宽每次秒数（读、写各 3 次取中位数）
$Need       = 8            # 至少这么多次记录才开始做趋势判定（基线 5 次 + 近期 ≥3 次）
$StabWin    = 28           # 稳定性统计用最近多少次（每天 4 次约等于一周）

if (-not $DataDir) { $DataDir = if ($env:VPSPROBE_HOME) { $env:VPSPROBE_HOME } else { Join-Path $env:USERPROFILE '.vpsprobe' } }
$Hist   = Join-Path $DataDir 'history.csv'
$BinDir = Join-Path $DataDir 'bin'
$TaskName = 'vpsprobe'
$Header = 'ts,host,cpu_model,vcpu,toolset,st_mips,mt_mips,st_jit,mt_jit,steal_pct,rr_iops,rw_iops,rr_lat_us,rw_lat_us,gb_single,gb_multi,gb_url,mem_rd,mem_wr,f1_mhz,fn_mhz,mt_use'

function Info($m) { Write-Host '==> ' -ForegroundColor Cyan -NoNewline; Write-Host $m }
function Warn($m) { Write-Host '[!] ' -ForegroundColor Yellow -NoNewline; Write-Host $m }
function Fail($m) { Write-Host '[x] ' -ForegroundColor Red -NoNewline; Write-Host $m; throw "vpsprobe: $m" }
function Test-Admin { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
function Get-File($url, $out) {
  try { Invoke-WebRequest -Uri $url -OutFile $out -UseBasicParsing -TimeoutSec 600; return $true }
  catch { Remove-Item $out -ErrorAction SilentlyContinue; return $false }
}

if ($Help) {
  @"
vpsprobe $Version — VPS 性能体检 / 漂移监测（Windows）

参数:
  (无参数)          跑一轮测试（约 2.5 分钟）并显示与历史的对比
  -Gb               额外运行 Geekbench $GbVer 并上传（约 +5 分钟，首次下载约 300MB，需管理员）
  -NoDisk           跳过磁盘测试
  -History          只显示历史趋势，不测试
  -Schedule 计划    定时自动运行（需管理员，可与 -Gb/-NoDisk 组合）:
                      4            每天 4 个时段，间隔 6 小时、起点随机（推荐）
                      1|2|3|6      每天 N 个时段
                      04:30        每天固定时间，多个用逗号: '03:10,15:10'
  -Unschedule       删除定时任务
  -DataDir 路径     数据目录（默认 $DataDir）
"@ | Write-Host
  return
}

New-Item -ItemType Directory -Force -Path $DataDir, $BinDir | Out-Null

# ---------------------------------------------------------------- 定时任务
if ($Unschedule) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Info '已删除定时任务'
  return
}

if ($Schedule) {
  $times = @()
  if ($Schedule -match '^[12346]$') {
    # 每天 N 个时段，均匀间隔；起点随机，避免同一商家的多台机器总在同一时刻一起跑
    $step = 24 / [int]$Schedule; $h = Get-Random -Maximum $step; $m0 = Get-Random -Maximum 60
    for (; $h -lt 24; $h += $step) { $times += ('{0:D2}:{1:D2}' -f $h, $m0) }
  } else {
    foreach ($t in ($Schedule -split '[,\s]+' | Where-Object { $_ })) {
      if ($t -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { Fail "-Schedule 格式不对: $t（例: -Schedule 4 每天 4 个时段；-Schedule 04:30；-Schedule '03:10,15:10'）" }
      $times += $t
    }
  }
  if (-not (Test-Admin)) { Fail '设置定时任务需要管理员 PowerShell' }
  $target = Join-Path $DataDir 'vpsprobe.ps1'
  $text = $null
  if ($PSCommandPath) { $text = [IO.File]::ReadAllText($PSCommandPath) }
  elseif ($MyInvocation.MyCommand.ScriptBlock -and "$($MyInvocation.MyCommand.ScriptBlock)" -match 'vpsprobe') { $text = "$($MyInvocation.MyCommand.ScriptBlock)" }
  else {
    try { $text = (Invoke-WebRequest -Uri $ScriptUrl -UseBasicParsing).Content } catch { Fail "无法从 $ScriptUrl 下载脚本" }
  }
  [IO.File]::WriteAllText($target, $text, (New-Object Text.UTF8Encoding $true))   # 带 BOM，PS 5.1 才能正确读中文
  $arg = "-NoProfile -ExecutionPolicy Bypass -File `"$target`" -DataDir `"$DataDir`""
  if ($Gb) { $arg += ' -Gb' }
  if ($NoDisk) { $arg += ' -NoDisk' }
  $action  = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/c powershell.exe $arg >> `"$(Join-Path $DataDir 'task.log')`" 2>&1"
  $trigger = @($times | ForEach-Object { New-ScheduledTaskTrigger -Daily -At $_ })
  $princ   = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $set     = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 1) -StartWhenAvailable
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $princ -Settings $set -Force | Out-Null
  Info "已设置每天 $($times -join '、') 自动运行（任务名 $TaskName），日志: $(Join-Path $DataDir 'task.log')"
  if ($Gb -and $times.Count -gt 1) { Warn '每个时段都会跑 Geekbench（每次约 5 分钟）；只想偶尔跑可去掉 -Gb，需要时手动加' }
  Info "查看趋势: powershell -File `"$target`" -DataDir `"$DataDir`" -History"
  return
}

# ---------------------------------------------------------------- 历史报告
function Test-Num($x) { return ("$x" -match '^-?\d+(\.\d+)?$') }
function Get-Median($rows, $col) {
  $v = @($rows | ForEach-Object { $_.$col } | Where-Object { Test-Num $_ } | ForEach-Object { [double]$_ } | Sort-Object)
  if ($v.Count -eq 0) { return $null }
  if ($v.Count % 2) { return $v[($v.Count - 1) / 2] }
  return ($v[$v.Count / 2 - 1] + $v[$v.Count / 2]) / 2
}
function Format-Val($x) { if ((Test-Num $x) -and [Math]::Abs([double]$x) -ge 100) { return [Math]::Round([double]$x) } return $x }   # 大数取整显示
function Get-Quantile($rows, $col, $q) {   # 最近邻秩分位数
  $v = @($rows | ForEach-Object { $_.$col } | Where-Object { Test-Num $_ } | ForEach-Object { [double]$_ } | Sort-Object)
  if ($v.Count -eq 0) { return $null }
  $r = [Math]::Max(1, [Math]::Ceiling($q * $v.Count))
  return $v[$r - 1]
}
function Show($x) { if ("$x" -eq '') { '-' } else { "$x" } }
function Get-Pct($c, $b) { if ((Test-Num $c) -and (Test-Num $b) -and [double]$b -ne 0) { return ([double]$c - [double]$b) / [double]$b * 100 } return $null }
function Get-Level($p, $dir, $w, $a) {   # 2=明显变差 1=轻微变差 -1=明显变好 0=持平
  if ($null -eq $p) { return 0 }
  $bad = $p * $dir
  if ($bad -le -$a) { return 2 } elseif ($bad -le -$w) { return 1 } elseif ($bad -ge $w) { return -1 }
  return 0
}
function Write-Pct($p, $lvl) {
  if ($null -eq $p) { Write-Host ('{0,9}' -f '-') -NoNewline; return }
  $color = 'Green'; if ($lvl -eq 2) { $color = 'Red' } elseif ($lvl -eq 1) { $color = 'Yellow' }
  Write-Host ('{0,8:+0.0;-0.0;0.0}%' -f $p) -ForegroundColor $color -NoNewline
}

function Show-Report {
  if (-not (Test-Path $Hist)) { Warn '还没有历史记录'; return }
  $rows = @(Import-Csv $Hist)
  $n = $rows.Count
  if ($n -eq 0) { Warn '还没有历史记录'; return }
  $cur = $rows[$n - 1]
  Write-Host ''
  Write-Host "最近记录（$($cur.cpu_model)，$($cur.vcpu) vCPU）"
  $fmt = '{0,-16} {1,6} {2,6} {3,5} {4,5} {5,6} {6,5} {7,5} {8,5} {9,6} {10,6} {11,7} {12,7}'
  Write-Host ($fmt -f 'time','ST','MT','Jit%','Eff%','Steal%','F1','FN','Core','MemR','MemW','RndR','RndW') -ForegroundColor DarkGray
  for ($i = [Math]::Max(0, $n - 10); $i -lt $n; $i++) {
    $r = $rows[$i]
    $eff = '-'
    if ((Test-Num $r.st_mips) -and (Test-Num $r.mt_mips) -and [double]$r.st_mips -gt 0 -and [int]$r.vcpu -gt 0) {
      $eff = [Math]::Round([double]$r.mt_mips / ([double]$r.st_mips * [int]$r.vcpu) * 100)
    }
    $core = if (Test-Num $r.mt_use) { '{0:0.0}' -f ([double]$r.mt_use / 100) } else { '-' }
    Write-Host ($fmt -f $r.ts, (Show $r.st_mips), (Show $r.mt_mips), (Show $r.mt_jit), $eff, (Show $r.steal_pct), (Show $r.f1_mhz), (Show $r.fn_mhz), $core, (Show $r.mem_rd), (Show $r.mem_wr), (Show $r.rr_iops), (Show $r.rw_iops)) -NoNewline
    if ($i -gt 0 -and ($r.cpu_model -ne $rows[$i-1].cpu_model -or $r.vcpu -ne $rows[$i-1].vcpu)) { Write-Host ' <-CPU/核数变化' -ForegroundColor Yellow -NoNewline }
    if ($i -gt 0 -and $r.toolset -ne $rows[$i-1].toolset) { Write-Host ' <-测试方法变化' -ForegroundColor Yellow -NoNewline }
    Write-Host ''
  }
  Write-Host 'ST/MT=7-Zip 单/全线程 MIPS（3 次中位数）  Jit=全线程 3 次的抖动幅度  Eff=MT/(ST×vCPU)' -ForegroundColor DarkGray
  Write-Host 'F1/FN=单线程/全线程实测频率 MHz  Core=全线程满载时实得核数  MemR/MemW=内存读写带宽 MiB/s  RndR/RndW=4K 随机读写 IOPS' -ForegroundColor DarkGray

  # 趋势只用与本次相同测试方法的记录，方法变了就重新建立基线
  $old = $n
  $rows = @($rows | Where-Object { $_.toolset -eq $cur.toolset }); $n = $rows.Count
  if ($n -lt $old) { Write-Host "注意：有 $($old - $n) 条记录的测试方法与本次不同，不参与趋势计算（重新建立基线）。" -ForegroundColor Yellow }

  $metrics = @(
    @('st_mips',  '单线程CPU(7z MIPS)', 1, 8, 15),
    @('mt_mips',  '全线程CPU(7z MIPS)', 1, 8, 15),
    @('f1_mhz',   '单线程实测频率(MHz)', 1, 5, 10),
    @('fn_mhz',   '全线程实测频率(MHz)', 1, 5, 10),
    @('mt_use',   '全线程CPU占用%(÷100=实得核数)', 1, 10, 20),
    @('mem_rd',   '内存读带宽(MiB/s)',  1, 12, 25),
    @('mem_wr',   '内存写带宽(MiB/s)',  1, 12, 25),
    @('rr_iops',  '4K随机读 IOPS',      1, 20, 40),
    @('rw_iops',  '4K随机写 IOPS',      1, 20, 40),
    @('rr_lat_us','随机读延迟(us)',    -1, 25, 50),
    @('rw_lat_us','随机写延迟(us)',    -1, 25, 50),
    @('gb_single','Geekbench 单核',     1, 8, 15),
    @('gb_multi', 'Geekbench 多核',     1, 8, 15)
  )

  if ($n -lt $Need) {
    Write-Host ''
    Write-Host "建立基线中（$n/$Need 次），暂不做趋势判定。" -NoNewline
    if ($n -eq 1) { Write-Host '建议用 -Schedule 4 每天分时段自动跑。'; return }
    Write-Host '下面是本次 vs 之前全部记录的中位数，仅供参考：'
    Write-Host ('{0,10} {1,10} {2,9}  {3}' -f 'now','prev-med','chg','metric') -ForegroundColor DarkGray
    $prev = $rows[0..($n - 2)]
    foreach ($m in $metrics) {
      $col = $m[0]; if (-not (Test-Num $cur.$col)) { continue }
      $b = Get-Median $prev $col; $p = Get-Pct $cur.$col $b
      Write-Host ('{0,10} {1,10} ' -f $cur.$col, (Show (Format-Val $b))) -NoNewline
      Write-Pct $p (Get-Level $p $m[2] $m[3] $m[4])
      Write-Host "  $($m[1])"
    }
    return
  }

  # 每项指标各自取窗口：基线=该指标最早 5 个有效值，近期=最近 7 个（不与基线重叠）
  # 这样偶尔才跑的 Geekbench、后来新增的指标也能各自建立基线
  function Get-Window($col) {   # 返回 @{b=基线行; r=近期行}，有效值不足 $Need 个时返回 $null
    $v = @($rows | Where-Object { Test-Num $_.$col }); $k = $v.Count
    if ($k -lt $Need) { return $null }
    $ra = [Math]::Max(5, $k - 7)
    return @{ b = @($v[0..4]); r = @($v[$ra..($k - 1)]) }
  }
  Write-Host ''
  Write-Host '趋势：近期（最近 7 次中位数） vs 基线（最早 5 次中位数），每项指标单独计算'
  Write-Host ('{0,10} {1,10} {2,9} {3,10} {4,9}  {5}' -f 'base','recent','drift','now','vs-recent','metric') -ForegroundColor DarkGray
  $nAlert = 0; $nWarn = 0; $nUp = 0; $nSpike = 0
  foreach ($m in $metrics) {
    $col = $m[0]
    $k = @($rows | Where-Object { Test-Num $_.$col }).Count
    if ($k -eq 0) { continue }
    if ($k -lt $Need) { Write-Host ('{0,10} {1,10} {2,9} {3,10} {4,9}  {5}（积累中 {6}/{7}）' -f '-', '-', '', (Show $cur.$col), '', $m[1], $k, $Need); continue }
    $w = Get-Window $col
    $b = Get-Median $w.b $col; $r = Get-Median $w.r $col
    $p = Get-Pct $r $b; $l = Get-Level $p $m[2] $m[3] $m[4]
    if ($l -eq 2) { $nAlert++ } elseif ($l -eq 1) { $nWarn++ } elseif ($l -eq -1) { $nUp++ }
    $q = Get-Pct $cur.$col $r; $lq = Get-Level $q $m[2] $m[3] $m[4]; if ($lq -eq 2) { $nSpike++ }
    Write-Host ('{0,10} {1,10} ' -f (Format-Val $b), (Format-Val $r)) -NoNewline
    Write-Pct $p $l
    Write-Host (' {0,10} ' -f (Show $cur.$col)) -NoNewline
    Write-Pct $q ([int]($lq -gt 0))
    Write-Host "  $($m[1])"
  }
  $bj = $null; $rj = $null; $w = Get-Window 'mt_jit'
  if ($w) { $bj = Get-Median $w.b 'mt_jit'; $rj = Get-Median $w.r 'mt_jit' }
  if ($null -ne $rj) { Write-Host ('{0,10} {1,10} {2,9} {3,10} {4,9}  {5}' -f (Show $bj), $rj, '', (Show $cur.mt_jit), '', '全线程抖动幅度%') }

  # 稳定性：最近 $StabWin 个有效值里，最差 10% 的水平（越高越好的取 P10，延迟取 P90）和中位数差多少
  Write-Host ''
  Write-Host "稳定性：最近 $StabWin 次以内，最差 10% 的水平 vs 中位数"
  Write-Host ('{0,10} {1,10} {2,9}  {3}' -f 'median','worst10%','gap','metric') -ForegroundColor DarkGray
  $sBad = 0; $sWarn = 0
  foreach ($m in $metrics) {
    $col = $m[0]
    $v = @($rows | Where-Object { Test-Num $_.$col }); $k = $v.Count
    if ($k -lt $Need) { continue }
    $win = @($v[([Math]::Max(0, $k - $StabWin))..($k - 1)])
    $md = Get-Median $win $col; $wv = Get-Quantile $win $col ($(if ($m[2] -gt 0) { 0.1 } else { 0.9 }))
    $p = Get-Pct $wv $md; $l = Get-Level $p $m[2] $m[3] $m[4]
    if ($l -eq 2) { $sBad++ } elseif ($l -eq 1) { $sWarn++ }
    Write-Host ('{0,10} {1,10} ' -f (Format-Val $md), (Format-Val $wv)) -NoNewline
    Write-Pct $p ([Math]::Max(0, $l))
    Write-Host "  $($m[1])"
  }
  Write-Host ''
  if ($cur.cpu_model -ne $rows[$n - 2].cpu_model) { Write-Host '注意：CPU 型号与上次不同，可能被迁移到了另一台宿主机。' -ForegroundColor Yellow }
  if ($null -ne $rj -and $null -ne $bj -and $rj -gt 10 -and $rj -gt $bj * 2) { Write-Host ('注意：近期抖动幅度是基线的 {0:0.0} 倍，邻居争抢在加剧。' -f ($rj / [Math]::Max($bj, 1))) -ForegroundColor Yellow }
  if ($nAlert) { Write-Host '结论：近期中位数相比基线明显下滑（红色）。这是持续性变化，不是单次抖动，可以保留 history.csv 联系商家。' -ForegroundColor Red }
  elseif ($nWarn) { Write-Host '结论：近期相比基线有轻微下滑（黄色），继续观察。' -ForegroundColor Yellow }
  elseif ($nUp) { Write-Host '结论：近期相比基线有明显提升，可能是母鸡调载或迁移。' -ForegroundColor Green }
  else { Write-Host '结论：近期与基线一致，未见持续性漂移。' -ForegroundColor Green }
  if ($sBad) { Write-Host '稳定性：有指标在最差 10% 的时段明显掉速（红色），高峰期表现不可靠。' -ForegroundColor Red }
  elseif ($sWarn) { Write-Host '稳定性：高峰期有一定掉速（黄色）。' -ForegroundColor Yellow }
  else { Write-Host '稳定性：各时段表现一致，高峰期也没有明显掉速。' -ForegroundColor Green }
  if ($nSpike) { Write-Host '另：本次结果明显低于近期水平，多半是一时的邻居高峰，单次不必在意。' -ForegroundColor DarkGray }
}

if ($History) { Show-Report; return }

# ---------------------------------------------------------------- 系统信息
$cpu  = Get-CimInstance Win32_Processor | Select-Object -First 1
$cs   = Get-CimInstance Win32_ComputerSystem
$CpuModel = (($cpu.Name -replace ',', ' ') -replace '\s+', ' ').Trim()
$Vcpu = [Environment]::ProcessorCount
$MemMB = [Math]::Round($cs.TotalPhysicalMemory / 1MB)
$HostName = $env:COMPUTERNAME -replace ',', '_'
$Arch = $env:PROCESSOR_ARCHITECTURE

Write-Host ''
Write-Host "vpsprobe $Version  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')"
Write-Host "  CPU : $CpuModel  x$Vcpu vCPU   内存: $MemMB MB   平台: $($cs.Manufacturer) $($cs.Model)   系统: $([Environment]::OSVersion.VersionString)"
Write-Host '  提示：建议用 -Schedule 4 每天分时段自动跑，才看得到高峰期的表现；同一商家的多台机器不要同时跑。' -ForegroundColor DarkGray
Write-Host ''

# ---------------------------------------------------------------- 安装 7-Zip（固定版本）
# 必须用 64 位的 7za.exe：7zr.exe 是 32 位程序，实测分数低 40%~70%，不能代表机器性能
$SzSub = if ($Arch -eq 'ARM64') { 'arm64' } else { 'x64' }
$Sz = Join-Path $BinDir "7za-$SzVer-$SzSub.exe"
if (-not (Test-Path $Sz)) {
  $v = $SzVer -replace '\.', ''
  Info "下载 7-Zip $SzVer ($SzSub)"
  $tmp = Join-Path $DataDir 'sz-tmp'; New-Item -ItemType Directory -Force -Path $tmp | Out-Null
  $gh = "https://github.com/ip7z/7zip/releases/download/$SzVer"
  # 7zr.exe（32 位）只用来解压 extra 包，取出其中 64 位的 7za.exe
  $ok = ((Get-File "$gh/7zr.exe" "$tmp\7zr.exe") -or (Get-File 'https://www.7-zip.org/a/7zr.exe' "$tmp\7zr.exe")) -and
        ((Get-File "$gh/7z$v-extra.7z" "$tmp\extra.7z") -or (Get-File "https://www.7-zip.org/a/7z$v-extra.7z" "$tmp\extra.7z"))
  if (-not $ok) { Fail '下载 7-Zip 失败' }
  & "$tmp\7zr.exe" x "$tmp\extra.7z" "-o$tmp\x" -y | Out-Null
  if (-not (Test-Path "$tmp\x\$SzSub\7za.exe")) { Fail '解压 7-Zip 失败' }
  Copy-Item "$tmp\x\$SzSub\7za.exe" $Sz
  Remove-Item $tmp -Recurse -Force
}

# ---------------------------------------------------------------- CPU 测试
$SzX = New-Object System.Collections.ArrayList   # 每次 7z 基准顺带记下的 @(单线程实测频率, 全线程实测频率, 解压 CPU 占用%)
function Invoke-SzBench([string]$mt) {   # 返回 Tot 评分
  $f1 = 0; $fn = 0; $use = 0; $tot = ''
  foreach ($l in ((& $Sz b $SzIter $SzDict $mt | Out-String) -split "`r?`n")) {
    $t = @($l.Trim() -split '\s+')
    if ($t.Count -ge 5 -and $t[1] -eq 'CPU' -and $t[2] -eq 'Freq') {
      # 频率：7-Zip 跑固定条数的依赖指令、按真实时间计时，取每次读数中的最高值（被抢占的瞬间会偏低）
      foreach ($x in $t[4..($t.Count - 1)]) {
        if ($x -notmatch '^\d+$') { continue }
        if ($t[0] -eq '1T' -and [int]$x -gt $f1) { $f1 = [int]$x }
        if ($t[0] -eq "${Vcpu}T" -and [int]$x -gt $fn) { $fn = [int]$x }
      }
    }
    elseif ($t[0] -eq 'Avr:' -and $t.Count -ge 9 -and $t[5] -eq '|') { $use = [int]$t[7] }   # 解压部分每线程独立满载，占用% ≈ 实得核数 x100
    elseif ($t[0] -eq 'Tot:') { $tot = $t[-1] }
  }
  [void]$SzX.Add(@($f1, $fn, $use))
  return $tot
}
function Get-SzxMed([int]$i) {
  $v = @($SzX | ForEach-Object { $_[$i] } | Where-Object { $_ -gt 0 } | Sort-Object)
  if ($v.Count -eq 0) { return '' }
  if ($v.Count % 2) { return [int]$v[($v.Count - 1) / 2] }
  return [int](($v[$v.Count / 2 - 1] + $v[$v.Count / 2]) / 2)
}
function Invoke-SzRounds([string]$mt) { return Invoke-Rounds { Invoke-SzBench $mt } }
function Invoke-Rounds([scriptblock]$fn) {   # 重复 $SzRounds 次，返回 @(中位数, 抖动%, 各次结果)
  $v = @(1..$SzRounds | ForEach-Object { & $fn } | Where-Object { Test-Num $_ } | ForEach-Object { [double]$_ } | Sort-Object)
  if ($v.Count -eq 0) { return @('', '', '') }
  $k = $v.Count
  $med = if ($k % 2) { $v[($k - 1) / 2] } else { ($v[$k / 2 - 1] + $v[$k / 2]) / 2 }
  $jit = [Math]::Round(($v[$k - 1] - $v[0]) / $med * 100, 1)
  return @([int]$med, $jit, ($v -join '/'))
}
$verLine = (& $Sz | Out-String) -split "`r?`n" | Where-Object { $_ -match '7-Zip' } | Select-Object -First 1
$realVer = if ($verLine -match '7-Zip\s*\S*\s+(\d+\.\d+)') { $Matches[1] } else { $SzVer }
if ($realVer -ne $SzVer) { Warn "7-Zip 实际版本 $realVer，与固定版本 $SzVer 不同" }
# 内存带宽：每线程独立缓冲区，总量约 512MB（内存 <2GB 时 256MB），每块取 2 的幂且 ≥8MB，远大于 CPU 缓存
$MemBudget = if ($MemMB -lt 2048) { 256 } else { 512 }
$MemBlk = 8; while ($MemBlk * 2 * $Vcpu -le $MemBudget) { $MemBlk *= 2 }
$Toolset = "7z${realVer}-${SzSub}x$SzRounds/diskspd4kqd32/mem${MemBlk}Mx$Vcpu"

Info "CPU 单线程 x$SzRounds (7-Zip $realVer) ..."
$SzX.Clear(); $St, $StJ, $StAll = Invoke-SzRounds '-mmt1'
$F1 = Get-SzxMed 0
Info "CPU 全线程 x$SzRounds ($Vcpu 线程) ..."
$SzX.Clear(); $Mt, $MtJ, $MtAll = Invoke-SzRounds "-mmt$Vcpu"
$Fn = Get-SzxMed 1; $Use = Get-SzxMed 2
$Cores = if ($Use) { '{0:0.0}' -f ($Use / 100) } else { '-' }
if (-not $St) { Warn '单线程测试没有得到结果' }
if (-not $Mt) { Warn '全线程测试没有得到结果' }
Write-Host "    单线程 $(Show $St) MIPS ($StAll, 抖动 $(Show $StJ)%)"
Write-Host "    全线程 $(Show $Mt) MIPS ($MtAll, 抖动 $(Show $MtJ)%)   (Windows 无法读取 steal)"
Write-Host "    实测频率 单线程 $(Show $F1) MHz  全线程 $(Show $Fn) MHz   满载实得 $Cores / $Vcpu 核"

# ---------------------------------------------------------------- 内存带宽
$MemR = ''; $MemW = ''
$memSrc = @'
using System; using System.Threading; using System.Diagnostics;
public static class VpMem {
  public static long Sink;
  static volatile bool stop;
  // threads 个线程各自顺序读/写自己的 mb MB 缓冲区，持续 ms 毫秒，返回总带宽 MiB/s
  public static double Run(int threads, int mb, bool write, int ms) {
    int len = mb * 131072;
    long[][] bufs = new long[threads][];
    for (int t = 0; t < threads; t++) bufs[t] = new long[len];
    long[] passes = new long[threads];
    ManualResetEvent go = new ManualResetEvent(false);
    stop = false;
    Thread[] th = new Thread[threads];
    for (int t = 0; t < threads; t++) {
      int id = t;
      th[t] = new Thread(() => {
        long[] a = bufs[id]; long s = 0;
        go.WaitOne();
        while (!stop) {
          if (write) { for (int i = 0; i < a.Length; i++) a[i] = i; }
          else { for (int i = 0; i < a.Length; i++) s += a[i]; }
          passes[id]++;
        }
        Interlocked.Add(ref Sink, s);
      });
      th[t].Start();
    }
    Stopwatch sw = Stopwatch.StartNew(); go.Set(); Thread.Sleep(ms); stop = true;
    foreach (Thread x in th) x.Join();
    double sec = sw.Elapsed.TotalSeconds; long p = 0;
    foreach (long v in passes) p += v;
    return p * (double)mb / sec;
  }
}
'@
try {
  if (-not ('VpMem' -as [type])) { Add-Type -TypeDefinition $memSrc }
  Info "内存带宽 读/写 x$SzRounds ($Vcpu 线程 x ${MemBlk}MB) ..."
  $MemR, $MemRJ, $null = Invoke-Rounds { [Math]::Round([VpMem]::Run($Vcpu, $MemBlk, $false, $MemTime * 1000)) }
  $MemW, $MemWJ, $null = Invoke-Rounds { [Math]::Round([VpMem]::Run($Vcpu, $MemBlk, $true, $MemTime * 1000)) }
  [GC]::Collect()
  Write-Host "    读 $(Show $MemR) MiB/s (抖动 $(Show $MemRJ)%)   写 $(Show $MemW) MiB/s (抖动 $(Show $MemWJ)%)"
} catch { Warn "内存带宽测试出错: $($_.Exception.Message)" }

# ---------------------------------------------------------------- 磁盘测试
$Rr = ''; $Rw = ''; $RrL = ''; $RwL = ''
if (-not $NoDisk) {
  $Ds = Join-Path $BinDir 'diskspd\amd64\diskspd.exe'
  if ($Arch -eq 'ARM64') { $Ds = Join-Path $BinDir 'diskspd\arm64\diskspd.exe' }
  if (-not (Test-Path $Ds)) {
    Info '下载 Microsoft DiskSpd 2.3'
    $zip = Join-Path $DataDir 'diskspd.zip'
    if (Get-File $DiskSpdUrl $zip) {
      Expand-Archive -Path $zip -DestinationPath (Join-Path $BinDir 'diskspd') -Force
      Remove-Item $zip
    } else { Warn '下载 DiskSpd 失败，跳过磁盘测试' }
  }
  $drive = (Get-Item $DataDir).PSDrive
  if ((Test-Path $Ds) -and $drive.Free -lt 600MB) { Warn "磁盘剩余 $([Math]::Round($drive.Free/1MB))MB，跳过磁盘测试" }
  elseif (Test-Path $Ds) {
    $tf = Join-Path $DataDir 'diskspd.test'
    function Invoke-Ds([int]$writePct) {
      $xml = [xml](& $Ds "-c$DiskSize" -b4K "-d$DiskTime" -W2 -o32 -t1 -r "-w$writePct" -Sh -L -Rxml $tf 2>$null | Out-String)
      $ts = $xml.Results.TimeSpan
      $secs = [double]$ts.TestTimeSeconds
      $cnt = 0
      foreach ($t in @($ts.Thread | ForEach-Object { $_.Target })) { if ($writePct -eq 0) { $cnt += [double]$t.ReadCount } else { $cnt += [double]$t.WriteCount } }
      $lat = if ($writePct -eq 0) { $ts.Latency.AverageReadMilliseconds } else { $ts.Latency.AverageWriteMilliseconds }
      $iops = if ($secs -gt 0) { [Math]::Round($cnt / $secs) } else { '' }
      $us = if ($lat) { [Math]::Round([double]$lat * 1000) } else { '' }
      return @($iops, $us)
    }
    try {
      Info "磁盘 4K 随机写 (QD32, ${DiskTime}s) ..."
      $Rw, $RwL = Invoke-Ds 100
      Info "磁盘 4K 随机读 (QD32, ${DiskTime}s) ..."
      $Rr, $RrL = Invoke-Ds 0
    } catch { Warn "磁盘测试出错: $($_.Exception.Message)" }
    Remove-Item $tf -ErrorAction SilentlyContinue
    Write-Host "    随机读 $(Show $Rr) IOPS ($(Show $RrL)us)   随机写 $(Show $Rw) IOPS ($(Show $RwL)us)"
  }
}

# ---------------------------------------------------------------- Geekbench（可选）
$GbS = ''; $GbM = ''; $GbUrl = ''
if ($Gb) {
  # 安装程序是 32 位的，会装到 Program Files (x86)；geekbench6.exe 是命令行入口，会自动挑选 AVX2 / x86_64 版本
  $gbDirs = @((Join-Path ${env:ProgramFiles(x86)} 'Geekbench 6'), (Join-Path $env:ProgramFiles 'Geekbench 6'))
  $findGb = {
    foreach ($d in $gbDirs) {
      foreach ($nm in @('geekbench6.exe', 'geekbench_x86_64.exe', 'geekbench_aarch64.exe')) {
        $p = Join-Path $d $nm
        if (Test-Path $p) { return $p }
      }
    }
    return $null
  }
  $gbExe = & $findGb
  if (-not $gbExe) {
    if (-not (Test-Admin)) { Warn '安装 Geekbench 需要管理员 PowerShell，跳过' }
    else {
      Info "下载 Geekbench $GbVer（约 300MB，只需一次）"
      $setup = Join-Path $DataDir "Geekbench-$GbVer-WindowsSetup.exe"
      if (Get-File "https://cdn.geekbench.com/Geekbench-$GbVer-WindowsSetup.exe" $setup) {
        Start-Process -FilePath $setup -ArgumentList '/S' -Wait
        Remove-Item $setup -ErrorAction SilentlyContinue
        $gbExe = & $findGb
      } else { Warn '下载 Geekbench 失败' }
    }
  }
  if ($gbExe) {
    Info "Geekbench 运行中（约 3~5 分钟，结束后自动上传）..."
    $log = Join-Path $DataDir 'geekbench-last.log'
    & $gbExe 2>&1 | Out-File -FilePath $log -Encoding utf8
    $txt = Get-Content $log -Raw
    if ($txt -match 'https://browser\.geekbench\.com/v6/cpu/\d+') { $GbUrl = $Matches[0] }
    $claim = if ($txt -match 'https://browser\.geekbench\.com/v6/cpu/\d+/claim\?key=\w+') { $Matches[0] } else { '' }
    if ($txt -match '(?i)single-core score\s+(\d+)') { $GbS = $Matches[1] }
    if ($txt -match '(?i)multi-core score\s+(\d+)') { $GbM = $Matches[1] }
    if ($GbUrl -and -not $GbS) {
      # 结果页可能被 Cloudflare 拦，取不到就只留链接
      try {
        Start-Sleep 5
        $page = (Invoke-WebRequest -Uri $GbUrl -UseBasicParsing -TimeoutSec 20).Content
        $sc = [regex]::Matches($page, "class=['""]score['""]>(\d+)<")
        if ($sc.Count -ge 2) { $GbS = $sc[0].Groups[1].Value; $GbM = $sc[1].Groups[1].Value }
      } catch {}
    }
    if ($GbUrl) {
      Add-Content -Path (Join-Path $DataDir 'geekbench-links.txt') -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm')  $GbUrl  single=$(Show $GbS) multi=$(Show $GbM)  claim=$(Show $claim)"
      Write-Host "    Geekbench 单核 $(Show $GbS)  多核 $(Show $GbM)"
      Write-Host "    结果: $GbUrl"
      if ($claim) { Write-Host "    认领到自己账号（长期留证）: $claim" }
      if (-not $GbS) { Warn '没能自动取到分数（结果页需浏览器访问），链接已存入 geekbench-links.txt' }
    } else { Warn "Geekbench 没有返回结果链接，日志: $log" }
  } elseif (Test-Admin) { Warn "没找到 Geekbench 命令行程序（$($gbDirs -join ' / ')）" }
}

# ---------------------------------------------------------------- 记录并报告
if (-not (Test-Path $Hist)) { Set-Content -Path $Hist -Value $Header -Encoding ascii }
$lines = @(Get-Content $Hist)
if ($lines[0] -ne $Header) { $lines[0] = $Header; Set-Content -Path $Hist -Value $lines -Encoding ascii }   # 旧版表头补上新增的列
$line = @((Get-Date -Format 'yyyy-MM-dd HH:mm'), $HostName, $CpuModel, $Vcpu, $Toolset, $St, $Mt, $StJ, $MtJ, '', $Rr, $Rw, $RrL, $RwL, $GbS, $GbM, $GbUrl, $MemR, $MemW, $F1, $Fn, $Use) -join ','
Add-Content -Path $Hist -Value $line -Encoding ascii
Show-Report
Write-Host ''
Write-Host "历史: $Hist   只看趋势: 加 -History   分时段定时跑: 加 -Schedule 4" -ForegroundColor DarkGray
