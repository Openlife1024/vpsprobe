#!/usr/bin/env bash
# vpsprobe.sh — VPS 性能体检 / 漂移监测（Linux）
# https://github.com/Openlife1024/vpsprobe
#
# 一键运行:  bash <(curl -sL https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.sh)
# 带参数:    bash <(curl -sL https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.sh) --gb
#
# 每次运行做一轮固定方法的测试，结果追加到 ~/.vpsprobe/history.csv。
# 超售机器的邻居抖动是常态，所以：
#   - CPU 每项连跑 3 次取中位数，并记录 3 次之间的抖动幅度
#   - 趋势判定用「近期中位数 vs 基线中位数」，不拿单次结果下结论
#
#   CPU  : 7-Zip 内置基准（单线程 / 全线程，MIPS），版本与参数固定
#   steal: 全线程测试期间的 CPU steal%（超售最直接的信号）
#   频率 : 7-Zip 实测的单线程 / 全线程有效频率（固定指令数 ÷ 真实用时，不读虚拟化平台报告的数值）
#   实得核数: 全线程测试中解压部分的 CPU 占用（标称 N 核，满载时实际用上了几核）
#   内存 : sysbench 全线程顺序读/写带宽，每线程独立缓冲区（总计约 512MB），各 3 秒 ×3 次
#   磁盘 : fio 4K 随机读/写，QD32，direct IO，各 15 秒
#   可选 : --gb 运行 Geekbench 6 并上传，留下第三方可查的结果链接
#   定时 : --cron 4 每天分 4 个时段自动跑，看得到高峰期的表现；报告里给出「最差 10% vs 中位数」的稳定性

set -u
VERSION="1.3.0"
SCRIPT_URL="${VPSPROBE_URL:-https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.sh}"

# ---- 固定参数：方法恒定是趋势可比的前提。改了这些，旧历史就不可比了 ----
SZ_VER="25.01"            # 7-Zip 版本
GB_VER="6.7.2"            # Geekbench 6 版本（仅 --gb）
SZ_ROUNDS=3               # CPU 每项重复次数（取中位数）
SZ_ITER=3                 # 每次 7z 基准的迭代数
SZ_DICT="-md23"           # 7z 字典 8MB，小内存机器也跑得动
DISK_SIZE="256M"          # fio 测试文件大小
DISK_TIME=15              # fio 每项秒数
MEM_TIME=3                # 内存带宽每次秒数（读、写各 3 次取中位数）
NEED=8                    # 至少这么多次记录才开始做趋势判定（基线 5 次 + 近期 ≥3 次）
STAB_WIN=28               # 稳定性统计用最近多少次（每天 4 次约等于一周）

HOME_DIR="${VPSPROBE_HOME:-$HOME/.vpsprobe}"
HIST="$HOME_DIR/history.csv"
BIN="$HOME_DIR/bin"
HEADER="ts,host,cpu_model,vcpu,toolset,st_mips,mt_mips,st_jit,mt_jit,steal_pct,rr_iops,rw_iops,rr_lat_us,rw_lat_us,gb_single,gb_multi,gb_url,mem_rd,mem_wr,f1_mhz,fn_mhz,mt_use"

# ---------------------------------------------------------------- 输出
if [ -t 1 ]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[36m'; D=$'\e[2m'; N=$'\e[0m'; BD=$'\e[1m'
else
  R=""; G=""; Y=""; B=""; D=""; N=""; BD=""
fi
info() { printf '%s==>%s %s\n' "$B" "$N" "$*"; }
warn() { printf '%s[!]%s %s\n' "$Y" "$N" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
vpsprobe ${VERSION} — VPS 性能体检 / 漂移监测

用法: vpsprobe.sh [选项]
  (无参数)        跑一轮测试（约 2.5 分钟）并显示与历史的对比
  --gb            额外运行 Geekbench ${GB_VER} 并上传（约 +5 分钟，首次下载约 230MB）
  --no-disk       跳过磁盘测试
  --history       只显示历史趋势，不测试
  --cron 计划     定时自动运行（可与 --gb/--no-disk 组合）:
                    4            每天 4 个时段，间隔 6 小时、起点随机（推荐）
                    1|2|3|6      每天 N 个时段
                    04:30        每天固定时间，多个用逗号: 03:10,15:10
  --uncron        删除定时任务
  -h, --help      显示帮助

数据目录: ${HOME_DIR}   (可用环境变量 VPSPROBE_HOME 修改)
EOF
}

# ---------------------------------------------------------------- 参数
DO_GB=0; DO_DISK=1; ONLY_HIST=0; CRON_AT=""; UNCRON=0
while [ $# -gt 0 ]; do
  case "$1" in
    --gb) DO_GB=1 ;;
    --no-disk) DO_DISK=0 ;;
    --history) ONLY_HIST=1 ;;
    --cron) shift; CRON_AT="${1:-}" ;;
    --uncron) UNCRON=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "未知参数: $1" ;;
  esac
  shift
done

mkdir -p "$HOME_DIR" "$BIN" || die "无法创建 $HOME_DIR"

# ---------------------------------------------------------------- 工具函数
SUDO=""
if [ "$(id -u)" -ne 0 ]; then command -v sudo >/dev/null 2>&1 && SUDO="sudo"; fi

fetch() {  # fetch URL OUTFILE
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 --connect-timeout 15 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -T 15 -O "$2" "$1"
  else
    return 1
  fi
}

pkg_install() {  # pkg_install <通用包名...>（xz 在 apt 下映射为 xz-utils）
  local pkgs="$*"
  if [ "$(id -u)" -ne 0 ] && [ -z "$SUDO" ]; then
    warn "缺少 $pkgs，且非 root、无 sudo，无法自动安装"; return 1
  fi
  info "安装依赖: $pkgs"
  if command -v apt-get >/dev/null 2>&1; then
    pkgs=$(echo "$pkgs" | sed 's/\bxz\b/xz-utils/')
    $SUDO apt-get update -qq >/dev/null 2>&1
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1; then $SUDO dnf install -y -q $pkgs >/dev/null 2>&1
  elif command -v yum >/dev/null 2>&1; then $SUDO yum install -y -q $pkgs >/dev/null 2>&1
  elif command -v apk >/dev/null 2>&1; then $SUDO apk add -q $pkgs >/dev/null 2>&1
  elif command -v pacman >/dev/null 2>&1; then $SUDO pacman -Sy --noconfirm $pkgs >/dev/null 2>&1
  elif command -v zypper >/dev/null 2>&1; then $SUDO zypper -n -q install $pkgs >/dev/null 2>&1
  else warn "未识别的包管理器，请手动安装: $pkgs"; return 1
  fi
}

need() {  # need <命令> [包名]
  command -v "$1" >/dev/null 2>&1 && return 0
  pkg_install "${2:-$1}"
  command -v "$1" >/dev/null 2>&1
}

# ---------------------------------------------------------------- 定时任务
if [ "$UNCRON" -eq 1 ]; then
  command -v crontab >/dev/null 2>&1 || die "系统没有 crontab"
  (crontab -l 2>/dev/null | grep -v '# vpsprobe') | crontab - && info "已删除定时任务"
  exit 0
fi

if [ -n "$CRON_AT" ]; then
  TIMES=""
  if echo "$CRON_AT" | grep -Eq '^[12346]$'; then
    # 每天 N 个时段，均匀间隔；起点随机，避免同一商家的多台机器总在同一时刻一起跑
    step=$((24 / CRON_AT)); h=$((RANDOM % step)); m0=$((RANDOM % 60))
    while [ "$h" -lt 24 ]; do TIMES="$TIMES $(printf '%02d:%02d' "$h" "$m0")"; h=$((h + step)); done
  else
    for t in $(echo "$CRON_AT" | tr ',' ' '); do
      echo "$t" | grep -Eq '^([01]?[0-9]|2[0-3]):[0-5][0-9]$' || die "--cron 格式不对: $t（例: --cron 4 每天 4 个时段；--cron 04:30；--cron 03:10,15:10）"
      TIMES="$TIMES $t"
    done
  fi
  [ -n "$TIMES" ] || die "--cron 需要参数，例如 --cron 4"
  need crontab cron 2>/dev/null || need crontab cronie || die "无法安装 cron，请手动安装后重试"
  target="$HOME_DIR/vpsprobe.sh"
  if [ -f "$0" ] && [ "$(basename "$0")" != "bash" ]; then
    cp -f "$0" "$target"
  else
    fetch "$SCRIPT_URL" "$target" || die "无法从 $SCRIPT_URL 下载脚本（定时任务需要本地副本）"
  fi
  chmod +x "$target"
  flags=""; [ "$DO_GB" -eq 1 ] && flags="$flags --gb"; [ "$DO_DISK" -eq 0 ] && flags="$flags --no-disk"
  lines=""
  for t in $TIMES; do
    hh=${t%%:*}; mm=${t##*:}
    lines="$lines$((10#$mm)) $((10#$hh)) * * * VPSPROBE_HOME=$HOME_DIR bash $target$flags >> $HOME_DIR/cron.log 2>&1 # vpsprobe
"
  done
  (crontab -l 2>/dev/null | grep -v '# vpsprobe'; printf '%s' "$lines") | crontab - || die "写入 crontab 失败"
  if command -v systemctl >/dev/null 2>&1; then
    for svc in cron crond cronie; do $SUDO systemctl enable --now "$svc" >/dev/null 2>&1 && break; done
  fi
  info "已设置每天 $(echo $TIMES | sed 's/ /、/g') 自动运行（系统时区 $(date +%Z)），日志: $HOME_DIR/cron.log"
  [ "$DO_GB" -eq 1 ] && [ "$(echo $TIMES | wc -w)" -gt 1 ] && warn "每个时段都会跑 Geekbench（每次约 5 分钟）；只想偶尔跑可去掉 --gb，需要时手动加"
  info "查看趋势: bash $target --history"
  exit 0
fi

# ---------------------------------------------------------------- 历史报告
report() {
  [ -s "$HIST" ] || { warn "还没有历史记录"; return; }
  awk -F, -v R="$R" -v G="$G" -v Y="$Y" -v D="$D" -v N="$N" -v BD="$BD" -v NEED="$NEED" -v SW="$STAB_WIN" '
  function isnum(x) { return x ~ /^-?[0-9]+(\.[0-9]+)?$/ }
  function med(col, a, b,   i, k, j, t, v) {     # 第 a..b 行该列的中位数
    k = 0
    for (i = a; i <= b; i++) if (isnum(d[i, col])) v[++k] = d[i, col] + 0
    if (k == 0) return ""
    for (i = 2; i <= k; i++) { t = v[i]; for (j = i - 1; j >= 1 && v[j] > t; j--) v[j + 1] = v[j]; v[j + 1] = t }
    return (k % 2) ? v[(k + 1) / 2] : (v[k / 2] + v[k / 2 + 1]) / 2
  }
  function idxs(col,   i, k) { k = 0; for (i = 1; i <= n; i++) if (isnum(d[i, col])) ix[col, ++k] = i; return k }
  function medx(col, a, b,   i, k, j, t, v) {    # 该列第 a..b 个有效值的中位数（需先调用 idxs）
    k = 0
    for (i = a; i <= b; i++) v[++k] = d[ix[col, i], col] + 0
    if (k == 0) return ""
    for (i = 2; i <= k; i++) { t = v[i]; for (j = i - 1; j >= 1 && v[j] > t; j--) v[j + 1] = v[j]; v[j + 1] = t }
    return (k % 2) ? v[(k + 1) / 2] : (v[k / 2] + v[k / 2 + 1]) / 2
  }
  function sortx(col, a, b,   i, k, j, t) {      # 该列第 a..b 个有效值升序放进 sv[]，返回个数
    k = 0
    for (i = a; i <= b; i++) sv[++k] = d[ix[col, i], col] + 0
    for (i = 2; i <= k; i++) { t = sv[i]; for (j = i - 1; j >= 1 && sv[j] > t; j--) sv[j + 1] = sv[j]; sv[j + 1] = t }
    return k
  }
  function qx(col, a, b, q,   k, r) { k = sortx(col, a, b); if (k == 0) return ""; r = int(q * k); if (r < q * k) r++; if (r < 1) r = 1; return sv[r] }
  function core(i) { return isnum(d[i,22]) ? sprintf("%.1f", d[i,22] / 100) : "-" }
  function eff(i) { return (isnum(d[i,6]) && isnum(d[i,7]) && d[i,4] > 0 && d[i,6] > 0) ? sprintf("%.0f", d[i,7] / (d[i,6] * d[i,4]) * 100) : "-" }
  function fv(x) { return (isnum(x) && (x >= 100 || x <= -100)) ? sprintf("%.0f", x) : x }   # 大数取整显示
  function show(x) { return (x == "" ? "-" : x) }
  function pct(cur, base) { return (isnum(cur) && isnum(base) && base != 0) ? (cur - base) / base * 100 : "" }
  function lvl(p, dir, w, a,   bad) { if (p == "") return 0; bad = p * dir; return (bad <= -a) ? 2 : (bad <= -w) ? 1 : (bad >= w) ? -1 : 0 }
  function fmtp(p, l,   c) {
    if (p == "") return sprintf("%9s", "-")
    c = (l == 2) ? R : (l == 1) ? Y : G
    return c sprintf("%+8.1f%%", p) N
  }
  NR == 1 { next }
  { n++; for (i = 1; i <= NF; i++) d[n, i] = $i }
  END {
    if (n == 0) { print "还没有历史记录"; exit }
    printf "\n%s最近记录%s（%s，%s vCPU）\n", BD, N, d[n,3], d[n,4]
    printf "%s%-16s %6s %6s %5s %5s %6s %5s %5s %5s %6s %6s %7s %7s%s\n", D, "time", "ST", "MT", "Jit%", "Eff%", "Steal%", "F1", "FN", "Core", "MemR", "MemW", "RndR", "RndW", N
    s = (n > 10) ? n - 9 : 1
    for (i = s; i <= n; i++) {
      mark = (i > 1 && (d[i,3] != d[i-1,3] || d[i,4] != d[i-1,4])) ? Y " <-CPU/核数变化" N : ""
      if (i > 1 && d[i,5] != d[i-1,5]) mark = mark Y " <-测试方法变化" N
      printf "%-16s %6s %6s %5s %5s %6s %5s %5s %5s %6s %6s %7s %7s%s\n", d[i,1], show(d[i,6]), show(d[i,7]), show(d[i,9]), eff(i), show(d[i,10]), show(d[i,20]), show(d[i,21]), core(i), show(d[i,18]), show(d[i,19]), show(d[i,11]), show(d[i,12]), mark
    }
    printf "%sST/MT=7-Zip 单/全线程 MIPS（3 次中位数）  Jit=全线程 3 次的抖动幅度  Eff=MT/(ST×vCPU)\nF1/FN=单线程/全线程实测频率 MHz  Core=全线程满载时实得核数  MemR/MemW=内存读写带宽 MiB/s  RndR/RndW=4K 随机读写 IOPS%s\n", D, N

    # 趋势只用与本次相同测试方法的记录，方法变了就重新建立基线
    m = 0; tk = d[n,5]
    for (i = 1; i <= n; i++) if (d[i,5] == tk) { m++; if (m != i) for (c = 1; c <= 22; c++) d[m,c] = d[i,c] }
    if (m < n) printf "%s注意：有 %d 条记录的测试方法与本次不同，不参与趋势计算（重新建立基线）。%s\n", Y, n - m, N
    n = m

    split("6 7 20 21 22 18 19 11 12 13 14 15 16", cols, " ")
    split("单线程CPU(7z MIPS)|全线程CPU(7z MIPS)|单线程实测频率(MHz)|全线程实测频率(MHz)|全线程CPU占用%(÷100=实得核数)|内存读带宽(MiB/s)|内存写带宽(MiB/s)|4K随机读 IOPS|4K随机写 IOPS|随机读延迟(us)|随机写延迟(us)|Geekbench 单核|Geekbench 多核", names, "|")
    split("1 1 1 1 1 1 1 1 1 -1 -1 1 1", dirs, " ")
    split("8 8 5 5 10 12 12 20 20 25 25 8 8", warns, " ")
    split("15 15 10 10 20 25 25 40 40 50 50 15 15", alerts, " ")
    nm = 13

    if (n < NEED) {
      printf "\n%s建立基线中（%d/%d 次）%s，暂不做趋势判定。", BD, n, NEED, N
      if (n == 1) { printf "建议用 --cron 4 每天分时段自动跑。\n"; exit }
      printf "下面是本次 vs 之前全部记录的中位数，仅供参考：\n"
      printf "%s%10s %10s %9s  %s%s\n", D, "now", "prev-med", "chg", "metric", N
      for (m = 1; m <= nm; m++) {
        c = cols[m]; cur = d[n, c]; if (!isnum(cur)) continue
        b = med(c, 1, n - 1); p = pct(cur, b)
        printf "%10s %10s %s  %s\n", cur, show(fv(b)), fmtp(p, lvl(p, dirs[m], warns[m], alerts[m])), names[m]
      }
      if (isnum(d[n,10])) printf "%10s %10s %9s  %s\n", d[n,10], show(med(10, 1, n - 1)), "", "CPU steal%"
      exit
    }

    # 每项指标各自取窗口：基线=该指标最早 5 个有效值，近期=最近 7 个（不与基线重叠）
    # 这样偶尔才跑的 Geekbench、后来新增的指标也能各自建立基线
    printf "\n%s趋势：近期（最近 7 次中位数） vs 基线（最早 5 次中位数），每项指标单独计算%s\n", BD, N
    printf "%s%10s %10s %9s %10s %9s  %s%s\n", D, "base", "recent", "drift", "now", "vs-recent", "metric", N
    for (m = 1; m <= nm; m++) {
      c = cols[m]; k = idxs(c); if (k == 0) continue
      if (k < NEED) { printf "%10s %10s %9s %10s %9s  %s（积累中 %d/%d）\n", "-", "-", "", show(d[n,c]), "", names[m], k, NEED; continue }
      ra = (k - 6 > 6) ? k - 6 : 6
      b = medx(c, 1, 5); r = medx(c, ra, k)
      p = pct(r, b); l = lvl(p, dirs[m], warns[m], alerts[m])
      if (l == 2) nalert++; else if (l == 1) nwarn++; else if (l == -1) nup++
      cur = d[n, c]; q = pct(cur, r); lq = lvl(q, dirs[m], warns[m], alerts[m]); if (lq == 2) nspike++
      printf "%10s %10s %s %10s %s  %s\n", fv(b), fv(r), fmtp(p, l), show(cur), fmtp(q, (lq > 0 ? 1 : 0)), names[m]
    }
    rs = ""; k = idxs(10)
    if (k >= NEED) { ra = (k - 6 > 6) ? k - 6 : 6; bs = medx(10, 1, 5); rs = medx(10, ra, k) }
    if (rs != "") {
      c = (rs >= 15) ? R : (rs >= 5) ? Y : G
      if (rs >= 15) nalert++; else if (rs >= 5) nwarn++
      printf "%10s %s%10s%s %9s %10s %9s  %s\n", show(bs), c, rs, N, "", show(d[n,10]), "", "CPU steal%（>5 留意，>15 严重）"
    }
    rj = ""; k = idxs(9)
    if (k >= NEED) { ra = (k - 6 > 6) ? k - 6 : 6; bj = medx(9, 1, 5); rj = medx(9, ra, k) }
    if (rj != "") printf "%10s %10s %9s %10s %9s  %s\n", show(bj), rj, "", show(d[n,9]), "", "全线程抖动幅度%"

    # 稳定性：最近 SW 个有效值里，最差 10% 的水平（越高越好的取 P10，延迟取 P90）和中位数差多少
    printf "\n%s稳定性：最近 %d 次以内，最差 10%% 的水平 vs 中位数%s\n", BD, SW, N
    printf "%s%10s %10s %9s  %s%s\n", D, "median", "worst10%", "gap", "metric", N
    for (m = 1; m <= nm; m++) {
      c = cols[m]; k = idxs(c); if (k < NEED) continue
      a = (k > SW) ? k - SW + 1 : 1
      md = medx(c, a, k); wv = qx(c, a, k, (dirs[m] > 0) ? 0.1 : 0.9)
      p = pct(wv, md); l = lvl(p, dirs[m], warns[m], alerts[m])
      if (l == 2) sbad++; else if (l == 1) swarn++
      printf "%10s %10s %s  %s\n", fv(md), fv(wv), fmtp(p, (l > 0 ? l : 0)), names[m]
    }
    k = idxs(10)
    if (k >= NEED) {
      a = (k > SW) ? k - SW + 1 : 1; md = medx(10, a, k); wv = qx(10, a, k, 0.9)
      c = (wv >= 15) ? R : (wv >= 5) ? Y : G
      if (wv >= 15) sbad++; else if (wv >= 5) swarn++
      printf "%10s %s%10s%s %9s  %s\n", md, c, wv, N, "", "CPU steal%（最差时 >5 留意，>15 严重）"
    }

    print ""
    if (d[n,3] != d[n-1,3]) printf "%s注意：CPU 型号与上次不同，可能被迁移到了另一台宿主机。%s\n", Y, N
    if (isnum(rj) && isnum(bj) && rj > 10 && rj > bj * 2) printf "%s注意：近期抖动幅度是基线的 %.1f 倍，邻居争抢在加剧。%s\n", Y, rj / (bj > 0 ? bj : 1), N
    if (nalert) printf "%s结论：近期中位数相比基线明显下滑（红色）。这是持续性变化，不是单次抖动，可以保留 history.csv 联系商家。%s\n", R, N
    else if (nwarn) printf "%s结论：近期相比基线有轻微下滑（黄色），继续观察。%s\n", Y, N
    else if (nup) printf "%s结论：近期相比基线有明显提升，可能是母鸡调载或迁移。%s\n", G, N
    else printf "%s结论：近期与基线一致，未见持续性漂移。%s\n", G, N
    if (sbad) printf "%s稳定性：有指标在最差 10%% 的时段明显掉速（红色），高峰期表现不可靠。%s\n", R, N
    else if (swarn) printf "%s稳定性：高峰期有一定掉速（黄色）。%s\n", Y, N
    else printf "%s稳定性：各时段表现一致，高峰期也没有明显掉速。%s\n", G, N
    if (nspike) printf "%s另：本次结果明显低于近期水平，多半是一时的邻居高峰，单次不必在意。%s\n", D, N
  }' "$HIST"
}

if [ "$ONLY_HIST" -eq 1 ]; then report; exit 0; fi

# ---------------------------------------------------------------- 系统信息
[ -r /proc/stat ] || die "这个脚本只支持 Linux（Windows 请用 vpsprobe.ps1）"
ARCH=$(uname -m)
CPU_MODEL=$(awk -F: '/model name|Model Name|^Hardware/{gsub(/^[ \t]+/,"",$2); print $2; exit}' /proc/cpuinfo)
[ -z "$CPU_MODEL" ] && CPU_MODEL=$(lscpu 2>/dev/null | awk -F: '/Model name/{gsub(/^[ \t]+/,"",$2); print $2; exit}')
CPU_MODEL=$(echo "${CPU_MODEL:-unknown}" | tr ',' ' ' | tr -s ' ')
VCPU=$(nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo)
MEM_MB=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo)
VIRT=$(systemd-detect-virt 2>/dev/null || echo "?")
HOST=$(hostname 2>/dev/null | tr ',' '_')
# 内存带宽：每线程独立缓冲区，总量约 512MB（内存 <2GB 时 256MB），每块取 2 的幂且 ≥8MB，远大于 CPU 缓存
MEM_BUDGET=512; [ "${MEM_MB:-0}" -lt 2048 ] && MEM_BUDGET=256
MEM_BLK=8; while [ $((MEM_BLK * 2 * VCPU)) -le "$MEM_BUDGET" ]; do MEM_BLK=$((MEM_BLK * 2)); done
TOOLSET="7z${SZ_VER}x${SZ_ROUNDS}/fio4kqd32/mem${MEM_BLK}Mx${VCPU}"

echo
printf '%svpsprobe %s%s  %s\n' "$BD" "$VERSION" "$N" "$(date '+%F %T %Z')"
printf '  CPU : %s  ×%s vCPU   内存: %s MB   虚拟化: %s   内核: %s\n' "$CPU_MODEL" "$VCPU" "$MEM_MB" "$VIRT" "$(uname -r)"
printf '%s  提示：建议用 --cron 4 每天分时段自动跑，才看得到高峰期的表现；同一商家的多台机器不要同时跑。%s\n\n' "$D" "$N"

# ---------------------------------------------------------------- 安装 7-Zip（固定版本）
command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || need curl || die "需要 curl 或 wget"
SZ="$BIN/7zz-$SZ_VER"
if [ ! -x "$SZ" ]; then
  case "$ARCH" in
    x86_64|amd64) a=x64 ;; aarch64|arm64) a=arm64 ;; i?86) a=x86 ;; armv7*|armv6*) a=arm ;;
    *) die "不支持的架构: $ARCH" ;;
  esac
  need tar || die "需要 tar"
  need xz || die "需要 xz（解压 .tar.xz）"
  f="7z${SZ_VER//./}-linux-$a.tar.xz"
  tmp=$(mktemp -d)
  info "下载 7-Zip $SZ_VER ($a)"
  fetch "https://www.7-zip.org/a/$f" "$tmp/$f" || fetch "https://github.com/ip7z/7zip/releases/download/$SZ_VER/$f" "$tmp/$f" || die "下载 7-Zip 失败"
  tar -xJf "$tmp/$f" -C "$tmp" || die "解压 7-Zip 失败"
  if [ -f "$tmp/7zzs" ]; then cp "$tmp/7zzs" "$SZ"; else cp "$tmp/7zz" "$SZ"; fi   # 优先静态版，兼容 musl
  chmod +x "$SZ"; rm -rf "$tmp"
fi

# ---------------------------------------------------------------- CPU 测试
cpu_stat() { awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $9}' /proc/stat; }
SZX=$(mktemp)
sz_bench() {  # 输出 Tot 评分；同时把「单线程实测频率 全线程实测频率 解压 CPU 占用%」追加到 $SZX
  "$SZ" b "$SZ_ITER" "$SZ_DICT" "$@" 2>&1 | awk -v nt="${VCPU}T" -v x="$SZX" '
    # 频率：7-Zip 跑固定条数的依赖指令、按真实时间计时，取每次读数中的最高值（被抢占的瞬间会偏低）
    $2 == "CPU" && $3 == "Freq" { for (i = 5; i <= NF; i++) if ($i !~ /%$/ && $i + 0 > 0) {
        if ($1 == "1T" && $i + 0 > f1) f1 = $i + 0
        if ($1 == nt && $i + 0 > fn) fn = $i + 0 } }
    # 解压部分每个线程独立满载跑几秒，CPU 占用% ≈ 实际用上的核数 ×100
    $1 == "Avr:" && $6 == "|" { use = $8 }
    $1 == "Tot:" { v = $NF }
    END { print f1 + 0, fn + 0, use + 0 >> x; print v }'
}
szx_med() { awk -v c="$1" '$c > 0 { print $c }' "$SZX" | sort -n | awk '{ a[++k] = $1 } END { if (k) printf "%d\n", (k % 2) ? a[(k + 1) / 2] : (a[k / 2] + a[k / 2 + 1]) / 2 }'; }
rounds() {  # rounds <测试函数> [参数...]  -> 重复 SZ_ROUNDS 次，输出 "中位数 抖动% 各次结果"
  local i v vals="" fn="$1"; shift
  for i in $(seq 1 "$SZ_ROUNDS"); do
    v=$("$fn" "$@"); [ -n "$v" ] && vals="$vals $v"
  done
  echo $vals | tr ' ' '\n' | sort -n | awk 'NF{a[++k]=$1} END{
    if (k == 0) exit
    m = (k % 2) ? a[(k + 1) / 2] : (a[k / 2] + a[k / 2 + 1]) / 2
    s = a[1]; for (i = 2; i <= k; i++) s = s "/" a[i]
    printf "%d %.1f %s\n", m, (m > 0 ? (a[k] - a[1]) / m * 100 : 0), s }'
}

info "CPU 单线程 ×${SZ_ROUNDS} (7-Zip $SZ_VER) ..."
read -r ST STJ STALL <<<"$(rounds sz_bench -mmt1)"
F1=$(szx_med 1); : >"$SZX"
info "CPU 全线程 ×${SZ_ROUNDS} (${VCPU} 线程) ..."
read -r t0 s0 <<<"$(cpu_stat)"
read -r MT MTJ MTALL <<<"$(rounds sz_bench "-mmt$VCPU")"
read -r t1 s1 <<<"$(cpu_stat)"
FN=$(szx_med 2); USE=$(szx_med 3); rm -f "$SZX"
CORES=$(awk -v u="${USE:-}" 'BEGIN { if (u != "") printf "%.1f", u / 100; else print "-" }')
STEAL=$(awk -v a="$((t1 - t0))" -v b="$((s1 - s0))" 'BEGIN{ if (a > 0) printf "%.1f", b / a * 100; else print "" }')
[ -z "${ST:-}" ] && warn "单线程测试没有得到结果"
[ -z "${MT:-}" ] && warn "全线程测试没有得到结果"
printf '    单线程 %s%s%s MIPS (%s, 抖动 %s%%)\n' "$BD" "${ST:--}" "$N" "${STALL:--}" "${STJ:--}"
printf '    全线程 %s%s%s MIPS (%s, 抖动 %s%%)   测试期间 steal %s%%\n' "$BD" "${MT:--}" "$N" "${MTALL:--}" "${MTJ:--}" "${STEAL:--}"
printf '    实测频率 单线程 %s%s%s MHz  全线程 %s%s%s MHz   满载实得 %s%s%s / %s 核\n' "$BD" "${F1:--}" "$N" "$BD" "${FN:--}" "$N" "$BD" "$CORES" "$N" "$VCPU"

# ---------------------------------------------------------------- 内存带宽
MEMR=""; MEMW=""
if need sysbench || { command -v dnf >/dev/null 2>&1 && pkg_install epel-release && need sysbench; }; then
  mem_bench() {  # mem_bench read|write -> MiB/s
    sysbench memory --memory-block-size="${MEM_BLK}M" --memory-total-size=100T --memory-scope=local \
      --memory-oper="$1" --memory-access-mode=seq --threads="$VCPU" --time="$MEM_TIME" run 2>/dev/null |
    awk '/MiB\/sec/ { gsub(/[()]/, ""); for (i = 2; i <= NF; i++) if ($i == "MiB/sec") v = $(i - 1) } END { if (v != "") printf "%d\n", v }'
  }
  info "内存带宽 读/写 ×${SZ_ROUNDS} (${VCPU} 线程 × ${MEM_BLK}MB) ..."
  read -r MEMR MEMRJ MEMRALL <<<"$(rounds mem_bench read)"
  read -r MEMW MEMWJ MEMWALL <<<"$(rounds mem_bench write)"
  printf '    读 %s%s%s MiB/s (抖动 %s%%)   写 %s%s%s MiB/s (抖动 %s%%)\n' "$BD" "${MEMR:--}" "$N" "${MEMRJ:--}" "$BD" "${MEMW:--}" "$N" "${MEMWJ:--}"
else
  warn "sysbench 不可用，跳过内存带宽测试"
fi

# ---------------------------------------------------------------- 磁盘测试
RR=""; RW=""; RRL=""; RWL=""
if [ "$DO_DISK" -eq 1 ]; then
  if need fio; then
    tf="$HOME_DIR/fio.test"
    avail_mb=$(df -Pm "$HOME_DIR" | awk 'NR==2{print $4}')
    if [ "${avail_mb:-0}" -lt 600 ]; then
      warn "磁盘剩余 ${avail_mb}MB，跳过磁盘测试"
    else
      fio_run() {  # fio_run randread|randwrite ioengine -> 输出 "IOPS 平均延迟us"
        fio --name=vpsprobe --filename="$tf" --size="$DISK_SIZE" --rw="$1" --bs=4k --iodepth=32 --numjobs=1 \
            --ioengine="$2" --direct=1 --runtime="$DISK_TIME" --time_based --group_reporting \
            --output-format=json 2>/dev/null |
        awk -v sec="${1#rand}" '
          $1 == "\"" sec "\"" && $2 == ":" { ins = 1; next }
          ins && $1 == "\"iops\"" && iops == "" { gsub(/,/, "", $3); iops = $3 }
          ins && $1 == "\"lat_ns\"" { lat = 1; next }
          ins && lat && $1 == "\"mean\"" { gsub(/,/, "", $3); m = $3; exit }
          END { if (iops + 0 > 0) printf "%d %s\n", iops, (m == "" ? "" : sprintf("%d", m / 1000)) }'
      }
      eng=libaio
      info "磁盘 4K 随机写 (QD32, ${DISK_TIME}s) ..."
      out=$(fio_run randwrite $eng)
      if [ -z "$out" ]; then eng=psync; out=$(fio_run randwrite $eng); fi
      read -r RW RWL <<<"$out"
      info "磁盘 4K 随机读 (QD32, ${DISK_TIME}s) ..."
      read -r RR RRL <<<"$(fio_run randread $eng)"
      rm -f "$tf"
      printf '    随机读 %s%s%s IOPS (%sus)   随机写 %s%s%s IOPS (%sus)   [%s]\n' "$BD" "${RR:--}" "$N" "${RRL:--}" "$BD" "${RW:--}" "$N" "${RWL:--}" "$eng"
    fi
  else
    warn "fio 不可用，跳过磁盘测试"
  fi
fi

# ---------------------------------------------------------------- Geekbench（可选）
GBS=""; GBM=""; GBURL=""
if [ "$DO_GB" -eq 1 ]; then
  GBDIR="$HOME_DIR/gb-$GB_VER"
  case "$ARCH" in
    x86_64|amd64) gbf="Geekbench-$GB_VER-Linux.tar.gz" ;;
    aarch64|arm64) gbf="Geekbench-$GB_VER-LinuxARMPreview.tar.gz" ;;
    *) gbf="" ;;
  esac
  if [ -z "$gbf" ]; then
    warn "Geekbench 不支持 $ARCH，跳过"
  elif [ "$MEM_MB" -lt 900 ]; then
    warn "内存 ${MEM_MB}MB 太小，Geekbench 6 可能跑不完，跳过"
  else
    if [ ! -x "$GBDIR/geekbench6" ]; then
      info "下载 Geekbench $GB_VER（约 230MB，只需一次）"
      mkdir -p "$GBDIR"
      fetch "https://cdn.geekbench.com/$gbf" "$HOME_DIR/$gbf" || die "下载 Geekbench 失败"
      tar -xzf "$HOME_DIR/$gbf" -C "$GBDIR" --strip-components=1 || die "解压 Geekbench 失败"
      rm -f "$HOME_DIR/$gbf"
    fi
    info "Geekbench $GB_VER 运行中（约 3~5 分钟，结束后自动上传）..."
    log="$HOME_DIR/geekbench-last.log"
    "$GBDIR/geekbench6" >"$log" 2>&1
    GBURL=$(grep -oE 'https://browser\.geekbench\.com/v6/cpu/[0-9]+' "$log" | head -1)
    claim=$(grep -oE 'https://browser\.geekbench\.com/v6/cpu/[0-9]+/claim\?key=[0-9A-Za-z]+' "$log" | head -1)
    # 先看命令行输出里有没有分数，没有再去结果页取（结果页可能被 Cloudflare 拦，取不到就只留链接）
    GBS=$(awk 'tolower($0) ~ /single-core score/ {v=$NF} END{print v}' "$log")
    GBM=$(awk 'tolower($0) ~ /multi-core score/ {v=$NF} END{print v}' "$log")
    if [ -n "$GBURL" ] && [ -z "$GBS" ] && command -v curl >/dev/null 2>&1; then
      sleep 5
      page=$(curl -fsL --max-time 20 "$GBURL" 2>/dev/null | grep -E "class=['\"]score['\"]")
      GBS=$(echo "$page" | sed -n '1s/.*>\([0-9][0-9]*\)<.*/\1/p')
      GBM=$(echo "$page" | sed -n '2s/.*>\([0-9][0-9]*\)<.*/\1/p')
    fi
    if [ -n "$GBURL" ]; then
      printf '%s  %s  single=%s multi=%s  claim=%s\n' "$(date '+%F %H:%M')" "$GBURL" "${GBS:--}" "${GBM:--}" "${claim:--}" >>"$HOME_DIR/geekbench-links.txt"
      printf '    Geekbench 单核 %s%s%s  多核 %s%s%s\n    结果: %s\n' "$BD" "${GBS:--}" "$N" "$BD" "${GBM:--}" "$N" "$GBURL"
      [ -n "$claim" ] && printf '    认领到自己账号（长期留证）: %s\n' "$claim"
      [ -z "$GBS" ] && warn "没能自动取到分数（结果页需浏览器访问），链接已存入 geekbench-links.txt"
    else
      warn "Geekbench 没有返回结果链接，日志: $log"
    fi
  fi
fi

# ---------------------------------------------------------------- 记录并报告
[ -s "$HIST" ] || echo "$HEADER" >"$HIST"
[ "$(head -1 "$HIST")" = "$HEADER" ] || sed -i "1s/.*/$HEADER/" "$HIST"   # 旧版表头补上新增的列
echo "$(date '+%F %H:%M'),$HOST,$CPU_MODEL,$VCPU,$TOOLSET,${ST:-},${MT:-},${STJ:-},${MTJ:-},$STEAL,$RR,$RW,$RRL,$RWL,$GBS,$GBM,$GBURL,${MEMR:-},${MEMW:-},${F1:-},${FN:-},${USE:-}" >>"$HIST"
report
printf '\n%s历史: %s   只看趋势: 加 --history   分时段定时跑: 加 --cron 4%s\n' "$D" "$HIST" "$N"
