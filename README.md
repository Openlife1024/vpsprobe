# vpsprobe

VPS 性能体检工具。一条命令跑一轮**固定方法**的测试，结果存在本机，每次自动和历史对比。

当前功能是**性能漂移与稳定性监测**：在多台实例里挑出长期稳定、给足资源的那些；发现商家超售造成的慢性下滑，以及母鸡调载、迁移之后的变化。之后还会加入更多检测项。

## 一键运行

**Linux**（root 或有 sudo）：

```bash
bash <(curl -sL https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.sh)
```

**Windows**（管理员 PowerShell）：

```powershell
irm https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.ps1 | iex
```

带参数运行：

```bash
bash <(curl -sL https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.sh) --cron 4
```

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Openlife1024/vpsprobe/main/vpsprobe.ps1))) -Schedule 4
```

国内机器访问 raw.githubusercontent.com 不稳定时，可以换成 jsDelivr 镜像：`https://cdn.jsdelivr.net/gh/Openlife1024/vpsprobe@main/vpsprobe.sh`。镜像有缓存，仓库更新后要过一阵才会生效。

| Linux | Windows | 作用 |
|---|---|---|
| （无参数） | （无参数） | 跑一轮测试（约 2.5 分钟），显示与历史的对比 |
| `--gb` | `-Gb` | 加跑 Geekbench 6（约 +5 分钟），上传后留下第三方结果链接 |
| `--no-disk` | `-NoDisk` | 跳过磁盘测试 |
| `--history` | `-History` | 只看趋势，不测试 |
| `--cron 4` | `-Schedule 4` | 每天 4 个时段自动跑，间隔 6 小时、起点随机（推荐）。也可以写 1/2/3/6 个时段，或固定时间如 `04:30`、`03:10,15:10` |
| `--uncron` | `-Unschedule` | 删除定时任务 |

## 测了什么

| 指标 | 工具（版本固定） | 能看出什么 |
|---|---|---|
| 单线程 CPU（MIPS） | 7-Zip 25.01 内置基准，连跑 3 次取中位数 | 宿主机频率或负载变化，是否被迁移到老机器 |
| 全线程 CPU（MIPS） | 同上，线程数等于 vCPU 数 | 邻居抢核时下降最明显 |
| Jit%（抖动幅度） | 全线程 3 次结果的（最大 − 最小）÷ 中位数 | 邻居争抢的激烈程度。抖动持续变大，说明宿主机越来越挤 |
| Eff%（多核扩展效率） | 全线程 ÷（单线程 × vCPU） | 只适合和自己的历史比：7-Zip 多线程压缩本身会超线性，所以健康的机器也可能超过 100% |
| F1 / FN（实测频率，MHz） | 7-Zip 跑固定条数的依赖指令，按真实时间计时；单线程取单线程测试的读数，全线程取全部线程同时跑时每线程的读数，每次取最高值，3 次取中位数 | F1 是宿主机给的单核时钟；FN 是满载时每个线程实际跑出的速度，被抢占、被降频都会让它下降。系统报告的频率（`/proc/cpuinfo`、WMI）在虚拟机里是固定的假值，不用 |
| Core（满载实得核数） | 全线程测试中解压部分的 CPU 占用 ÷ 100，解压时每个线程独立满载跑几秒 | 标称 N 核，满载时实际用上了几核 |
| steal%（仅 Linux） | 全线程测试期间读取 /proc/stat | 宿主机把 CPU 时间分给了别人。超过 5% 要留意，超过 15% 很严重 |
| 内存读/写带宽（MiB/s） | Linux 用 sysbench，Windows 用脚本内置的 C# 代码（不用下载）；全部线程同时顺序读写，每个线程一块独立缓冲区（合计约 512MB，远大于 CPU 缓存），读写各 3 秒 × 3 次取中位数 | 宿主机内存带宽被邻居挤占。超售时它和 CPU 往往一起下滑 |
| 4K 随机读/写 IOPS 和延迟 | Linux 用 fio，Windows 用 DiskSpd 2.3；QD32、direct IO、各 15 秒 | 共享存储是否超售 |
| Geekbench 单核/多核 | Geekbench 6.7.2（可选） | 第三方可查的记录，用来留证 |

## 怎么判断漂移

超售机器上邻居的抖动是常态，单次结果上下差 30% 很常见，所以**不拿单次结果下结论**。

- **基线**：该指标最早 5 次有效结果的中位数。
- **近期**：该指标最近 7 次有效结果的中位数（不和基线重叠）。
- 每项指标单独计算。偶尔才跑的 Geekbench、后来新增的指标，都按自己的次数建立基线，有效结果不足 8 次时显示“积累中”。
- **判定**：比较近期和基线。CPU 和 Geekbench 变化超过 8% 标黄、超过 15% 标红；实测频率超过 5% 标黄、超过 10% 标红；实得核数超过 10% 标黄、超过 20% 标红；内存带宽超过 12% 标黄、超过 25% 标红；磁盘超过 20% 标黄、超过 40% 标红。
- 积累到 8 次记录之前处于“建立基线”阶段，只显示变化，不下结论。
- 本次结果如果明显偏离近期水平，会单独提示，但只当作一时的波动，不计入结论。
- CPU 型号或核数变了（可能换了宿主机）会自动提示；测试方法变了（如脚本升级换了测试程序），旧记录不再参与趋势计算，自动重新建立基线。

## 怎么判断稳不稳

挑机器时，平均水平之外更要看高峰期掉多少。两台中位数一样的机器，一台最差时掉 10%，另一台掉 40%，应该选前者。

- 取每项指标最近 28 次有效结果（每天 4 次约等于一周），算出中位数和**最差 10%** 的水平：越高越好的指标取第 10 百分位，延迟取第 90 百分位，steal 取第 90 百分位。
- 差距的标色阈值和趋势判定相同。steal 最差时超过 5% 标黄、超过 15% 标红。
- 要看到高峰期，就不能只在凌晨跑，所以推荐 `--cron 4` 每天分 4 个时段自动跑。
- 不同机器横向比较时，只在同一系统之间比：Linux 的 7zz 和 Windows 的 7za.exe 是不同编译器编出来的，分数有约 10% 量级的固定偏差。

## 数据放在哪

- Linux 在 `~/.vpsprobe/`，Windows 在 `%USERPROFILE%\.vpsprobe\`。定时任务以 SYSTEM 身份运行，数据目录会固定写进任务里。
- `history.csv`：全部历史记录，Linux 和 Windows 格式相同。
- `geekbench-links.txt`：每次 Geekbench 的结果链接和认领链接。
- `cron.log` / `task.log`：定时任务的运行日志。

## 注意事项

- **测试方法要恒定**：不要随意改脚本顶部的固定参数；同一商家的多台机器要错开时间跑（`--cron 4` 的起点是随机的，多台机器自然错开）。
- **Geekbench 结果是公开的**：免费版会强制上传，结果页显示 CPU、内存、系统等信息。可以用认领链接把结果收进自己的账号。结果页对机房 IP 常常弹出 Cloudflare 验证，取不到分数时只记录链接。
- **跑分会占满机器**：全线程测试约 40 秒，内存测试约 20 秒，磁盘测试约 35 秒，期间会和机器上的业务抢资源。
- Windows 读不到 steal，没有这一项。
- 首次运行会下载 7-Zip（约 1.5MB），Linux 还会安装 fio 和 sysbench，Windows 会下载 DiskSpd。Geekbench 首次运行需要下载约 230MB（Linux）或 300MB（Windows）。

## License

[MIT](LICENSE)
