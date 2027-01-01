# Containerlab + FRRouting：SRv6 基础实验

在同一对 IPv6 主机之间完成三个实验：对比普通 IPv6 和 SRv6 封装，手动执行 [SRv6 强制选路](#实验二srv6-强制选路与流量工程)，再用[动态 TE](#实验三动态-te)按实测负载自动改道和回切。

**只想看报文？** 直接下载[示例抓包](./captures)，用 Wireshark 对照下方的[观察重点](#观察重点)，无需启动虚拟机。

**动手配置与验收：** [Windows 一键命令](#三个实验的验证命令) · [Linux 节点与 FRR 配置](#节点与-frr-配置) · [SRv6 策略与抓包](#srv6-策略与抓包) · [动态 TE 限速与发流](#动态-te-限速与发流)

## 实验拓扑

Containerlab 创建 4 台路由器和 2 台主机。FRR 10.3.1 的 zebra、staticd 管理底层静态路由；Linux `ip -6 route` 安装封装策略和本地 SID。实验不启用 IS-IS 或 BGP，也不动态分发 SID。

[![实验一：六条链路两端的接口、IPv6 地址与 SRv6 本地 SID](./lab1-topology.svg)](./lab1-topology.svg)

点击拓扑图可放大。蓝色上支路是普通 IPv6 去程，绿色下支路是实验一的 SRv6 去程；回程均经过 R2。图中 `/64` 是接口地址，紫色 `/128` 是本地 SID 路由，不是接口地址。R1 负责封装，没有配置本地 SID；R2 的 `End` SID 供后续 TE 实验使用，普通 IPv6 转发不执行它。

配置来源：[Containerlab 接口连接](./srv6.clab.yml) · [接口地址、FRR 路由与 SID](./lab.sh)

沿绿色路径查看[实验一逐跳封装对照](#实验一逐跳封装对照)：R1 → R3 与 R3 → R4。

## Segment Routing 的工作原理

普通 IPv6 转发时，每台路由器根据目的地址查自己的路由表，决定下一跳。**Segment Routing（SR，分段路由）让入口节点为选中的流量指定一组按顺序执行的指令。** 每条指令称为一个段（Segment），用段标识符（SID）表示。例如，“到达某个节点”“经过指定邻接”和“解封装后交给指定下一跳”都可以是段指令。

入口节点不必列出沿途每一跳。两个段端点之间可以有多台普通中转路由器，它们只需把包送往当前目标，不必为这条端到端策略单独保存状态。SR-MPLS 用 MPLS 标签栈承载指令；SRv6 用 IPv6 地址表示 SID。本实验用 IPv6 分段路由头（Segment Routing Header，SRH）携带 SID 列表。

### 为什么同一个目的地址能走两条路径？

H1 始终向 `2001:db8:40::10` 发包。变化发生在 R1，不需要修改 H1 或 H2。

| 模式 | R1 匹配的目的前缀 | 去程 | R1 的动作 |
|---|---|---|---|
| 普通 IPv6 | `2001:db8:40::/64` | H1 → R1 → R2 → R4 → H2 | 按 FRR 静态路由转发 |
| SRv6 默认策略 | `2001:db8:40::10/128` | H1 → R1 → R3 → R4 → H2 | 封装并依次执行 R3、R4 的 SID |

启用 SRv6 后，原来的 `/64` 路由仍然存在。根据最长前缀匹配，只有发往 H2 的包优先命中 `/128`。回程没有配置对应的 SR 策略，仍经 R2 返回。

## SRv6 数据封装格式

本实验采用 `mode encap`：R1 保留原始 IPv6 包，在它前面增加外层 IPv6 基本头和 SRH。以下是 [R3 入方向抓包](./captures/end.pcap) 的布局，不含以太网头，偏移从外层 IPv6 头开始计算。

```text
偏移（字节）  报文内容
  0–39       外层 IPv6 头（40 字节）  Next Header = 43（路由扩展头）
               2001:db8:13::1 → fc00:3::1
 40–47       SRH 固定部分（8 字节）   Next Header = 41（内层 IPv6）
 48–63       Segment List[0] = fc00:4::1  （R4，最后执行）
 64–79       Segment List[1] = fc00:3::1  （R3，首先执行）
 80–119      内层 IPv6 头（40 字节）  Next Header = 58（ICMPv6）
               2001:db8:10::10 → 2001:db8:40::10
120–183      ICMPv6 Echo Request（64 字节，含数据）
```

### Next Header = 43 是什么意思？

`Next Header` 是一个 8 位字段，告诉接收设备**紧跟当前头部的是什么**。外层 IPv6 头中的 `43`（十六进制 `0x2B`）表示接下来是路由扩展头（Routing Header）。**仅凭 43 不能判定它是 SRH**，还要看路由扩展头里的 `Routing Type`：值为 `4` 才表示 Segment Routing Header。

在 Wireshark 中打开 [R3 入方向抓包](./captures/end.pcap)，从外到内依次展开各层：

| 当前头部 | Next Header（十进制 / 十六进制） | 接下来解析什么 |
|---|---|---|
| 外层 IPv6 | `43` / `0x2B` | 路由扩展头，再由 `Routing Type = 4` 识别为 SRH |
| SRH | `41` / `0x29` | 完整的内层 IPv6 包 |
| 内层 IPv6 | `58` / `0x3A` | ICMPv6，本例为 Echo Request |

**为什么抓包里 SRH 的第一个字节是 `29`，不是 `2B`？** `2B` 位于外层 IPv6 头中，指向 SRH。到了 SRH，首字节 `29` 已经是另一个 `Next Header` 字段，指向内层 IPv6。对照 SRH 的前 8 字节：

```text
29 04 04 01 01 00 00 00
│  │  │  └─ Segments Left = 1：当前段之后还有一个段
│  │  └──── Routing Type = 4：当前路由扩展头是 SRH
│  └─────── Hdr Ext Len = 4：本例 SRH 共 40 字节
└────────── Next Header = 0x29（十进制 41）：后面是 IPv6
```

R3 执行 `End` 时，`Segments Left` 从 1 减到 0，但 SRH 仍在，所以 [R4 入方向抓包](./captures/dx6.pcap) 的外层 `Next Header` 仍是 43。R4 执行 `End.DX6` 后，外层 IPv6 头和 SRH 一起移除。[H2 收到的包](./captures/inner.pcap) 只剩原来的内层 IPv6 头和 ICMPv6，看到的 `58` 来自内层头，并不是把外层的 `43` 改成了 `58`。

#### 常见 Next Header 值对照表

| Next Header 值 | 十六进制 | 含义 |
|---:|---|---|
| 0 | 0x00 | Hop-by-Hop Options |
| 4 | 0x04 | IPv4 封装 |
| 6 | 0x06 | TCP |
| 17 | 0x11 | UDP |
| 41 | 0x29 | IPv6 封装 |
| **43** | **0x2B** | **Routing Header（路由扩展头）** |
| 44 | 0x2C | Fragment Header（分片头） |
| 47 | 0x2F | GRE |
| 50 | 0x32 | ESP |
| 58 | 0x3A | ICMPv6 |
| 59 | 0x3B | No Next Header |
| 60 | 0x3C | Destination Options |

完整列表见 [IANA 协议号注册表](https://www.iana.org/assignments/protocol-numbers/protocol-numbers.xhtml)。

### 实验一逐跳封装对照

**R1 封装一次，R3 更新已有的外层 IPv6 头和 SRH，R4 才解封装。** 两条链路上的协议层次相同。下面从以太网帧开始，按 Wireshark 展开顺序对照仓库中的两份抓包。

```text
R1 eth2 → R3 eth1                         R3 eth2 → R4 eth2
Ethernet II（R1 → R3）                    Ethernet II（R3 → R4）
└─ 外层 IPv6：目的 fc00:3::1              └─ 外层 IPv6：目的 fc00:4::1
   ├─ SRH：Segments Left = 1                 ├─ SRH：Segments Left = 0
   └─ 内层 IPv6：H1 → H2                     └─ 内层 IPv6：H1 → H2
      └─ ICMPv6 Echo Request                    └─ ICMPv6 Echo Request
```

| 封装层与字段 | [R1 → R3：R3 eth1 收包](./captures/end.pcap) | [R3 → R4：R4 eth2 收包](./captures/dx6.pcap) |
|---|---|---|
| Ethernet II · 源 MAC | `aa:c1:ab:2f:61:cc`（R1 eth2） | `aa:c1:ab:d5:eb:c2`（R3 eth2） |
| Ethernet II · 目的 MAC | `aa:c1:ab:12:3f:c0`（R3 eth1） | `aa:c1:ab:51:13:68`（R4 eth2） |
| EtherType | `0x86dd`（IPv6） | `0x86dd`（IPv6） |
| 外层 IPv6 · 源地址 | `2001:db8:13::1` | `2001:db8:13::1` |
| **外层 IPv6 · 目的地址** | **`fc00:3::1`**（R3 的 End SID） | **`fc00:4::1`**（R4 的 End.DX6 SID） |
| **外层 IPv6 · Hop Limit** | **63** | **62** |
| 外层 IPv6 · Next Header / Payload Length | 43（Routing Header）/ 144 字节 | 43 / 144 字节 |
| SRH · 固定头（十六进制） | `29 04 04 01 01 00 00 00` | `29 04 04 00 01 00 00 00` |
| **SRH · Segments Left** | **1** | **0** |
| SRH · Segment List[0] | `fc00:4::1` | `fc00:4::1` |
| SRH · Segment List[1] | `fc00:3::1` | `fc00:3::1` |
| 内层 IPv6 · 源地址 → 目的地址 | `2001:db8:10::10` → `2001:db8:40::10` | `2001:db8:10::10` → `2001:db8:40::10` |
| 内层 IPv6 · Hop Limit / Next Header | 64 / 58（ICMPv6） | 64 / 58（ICMPv6） |
| ICMPv6 · Type / Code / 序号 | 128 / 0 / 0 | 128 / 0 / 0 |
| ICMPv6 · 标识符 / 校验和 | `0x001a` / `0xf4ba` | `0x0020` / `0xddd6` |

两份抓包各记录 **198 字节**：以太网头 14 + 外层 IPv6 头 40 + SRH 40 + 内层 IPv6 头 40 + ICMPv6 头 8 + 数据 56，不含以太网 FCS。

**R1 → R3：下一跳地址为什么不是外层目的地址？** R1 的封装路由指定 `via 2001:db8:13::3 dev eth2`。这个地址用于解析 R3 的入接口 MAC；写入外层 IPv6 目的地址的是首段 SID `fc00:3::1`。H2 的地址仍在内层 IPv6 头里。

**R3 → R4：为什么外层源地址仍是 R1？** R3 命中本地 `End`，将 `Segments Left` 从 1 减至 0，把 `Segment List[0]` 写入外层目的地址。它经 `2001:db8:34::4` 转发，重写二层头并递减外层 Hop Limit，不重新封装。两个 SID 都保留，内层 Hop Limit 仍为 64。R4 收到后才执行 `End.DX6`，可对照 [H2 收到的内层包](./captures/inner.pcap)。

> 两份示例来自独立的 ping 轮次，并非同一帧的两次采样。ICMPv6 标识符、数据和校验和的差异不是 R3 改写造成的。重建实验后 MAC 地址也可能变化。

### 逐字段读懂 SRH

在 Wireshark 中展开外层 IPv6 的 Routing Header。R3 收到的 SRH 前 8 字节是 `29 04 04 01 01 00 00 00`（十六进制），下表按报文顺序解读。

| 字段 | 长度 | 示例值（十进制） | 含义 |
|---|---:|---:|---|
| Next Header | 8 位 | 41 | SRH 之后是原始 IPv6 包 |
| Hdr Ext Len | 8 位 | 4 | 不计前 8 字节，其余部分以 8 字节为单位；SRH 共 `(4 + 1) × 8 = 40` 字节 |
| Routing Type | 8 位 | 4 | 表示该 IPv6 路由扩展头是 SRH |
| Segments Left | 8 位 | 1 | 当前段之后还有一个段；R3 处理后变为 0 |
| Last Entry | 8 位 | 1 | SID 数组的最大下标，两个 SID 的下标是 0 和 1 |
| Flags | 8 位 | 0 | 本例未设置标志 |
| Tag | 16 位 | 0 | 本例未使用报文分类标记 |

固定部分之后是 SID 数组，每个完整 SID 占 16 字节，数组之后还可以带可选 TLV。本例没有 TLV，因此**封装增加 80 字节**：外层 IPv6 头 40 字节 + SRH 固定部分 8 字节 + 两个 SID 32 字节。原始 IPv6 包从 104 字节增至 184 字节。外层 `Payload Length` 显示 144，因为它不计外层 IPv6 基本头。

### 为什么列表中 R4 排在 R3 前面？

SRH 的数组按执行顺序反向存放。在本例的完整封装中，外层目的地址对应 `Segment List[Segments Left]`。**R3 改变的是索引和外层目的地址，不是把一个 SID 从报文里删除。**

| 观察位置 | 外层目的地址 | Segments Left | 节点行为 |
|---|---|---:|---|
| R3 收包 | `fc00:3::1` | 1 | `End`：先将计数减至 0，再把 `Segment List[0]` 写入外层目的地址并查表转发 |
| R4 收包 | `fc00:4::1` | 0 | `End.DX6`：移除外层 IPv6 头和 SRH，把内层 IPv6 包交给指定下一跳 H2 |
| H2 收包 | 无外层头 | 无 SRH | 收到 H1 发往 H2 的 ICMPv6 请求 |

`Segments Left = 0` 表示没有下一个段，并不自动触发解封装。这里解封装是因为 R4 的本地 SID `fc00:4::1` 绑定了 `End.DX6` 行为。

协议参考：[RFC 8402：SR 架构](https://www.rfc-editor.org/rfc/rfc8402)、[RFC 8754：SRH 格式](https://www.rfc-editor.org/rfc/rfc8754#section-2)、[RFC 8986：SRv6 端点行为](https://www.rfc-editor.org/rfc/rfc8986)。

## Windows 实操

需要 Docker Desktop（Linux 容器、x86_64、可用的 `/dev/kvm`）。[管理脚本](./lab.ps1) 在外层容器 `srv6-kvm-lab` 中运行一台 2 vCPU、3 GiB 内存的 QEMU/KVM 虚拟机。虚拟机无外部网卡，管理命令通过串口传递，不需要更换 WSL 内核。首次构建需要联网。六个节点在虚拟机内部，不在外层 `docker ps` 中单独显示。

首次使用，在 PowerShell 中克隆仓库并检查 Docker 能否访问 KVM。若设备映射失败，需先在 Docker 所在的 Linux 环境中启用 KVM。

```powershell
git clone https://github.com/century3/srv6-lab.git
Set-Location .\srv6-lab
docker run --rm --device /dev/kvm alpine:3.23 ls -l /dev/kvm
```

在仓库根目录逐条执行。实验已运行时跳过 `up`，命令不要并发执行。

```powershell
.\lab.ps1 up       # 创建并启动，默认使用 SRv6
.\lab.ps1 plain    # 删除 R1 的 /128 策略并 ping
.\lab.ps1 show     # 查看各路由器的 FRR 路由和内核封装项
.\lab.ps1 sr       # 恢复 SRv6 并 ping
.\lab.ps1 test     # 对照测试、抓包，结束时保留 SRv6
```

`test` 依次执行四轮 ping，每轮发送 3 个请求。正常情况下每轮显示 `0% packet loss`，并在 `captures` 目录生成四份抓包。仅凭 ping 成功不能证明路径改变，还要检查下表中的 SRH 字段。

结束实验使用 `.\lab.ps1 down`。虚拟机内配置为临时状态，重建时由脚本重新生成；本地抓包保留。修改配置后先 `down` 再 `up`。启动失败时先查看 `docker logs srv6-kvm-lab`。

## 观察重点

用 Wireshark 打开下列文件，用 `ipv6.routing.type == 4` 筛选 SRH。只有中间两份抓包应匹配。对比它们的外层目的地址、Segments Left（SL）和 SID 数组，再清除过滤器查看解封装后的报文。每个文件来自独立一轮 ping，不是同一报文的四份副本。每次 `test` 覆盖这四个文件。

| 抓包 | 位置 | 预期 |
|---|---|---|
| [plain.pcap](./captures/plain.pcap) | R2 eth1 | 普通 IPv6，无 SRH |
| [end.pcap](./captures/end.pcap) | R3 eth1 | 目的 `fc00:3::1`，SL=1 |
| [dx6.pcap](./captures/dx6.pcap) | R4 eth2 | 目的 `fc00:4::1`，SL=0 |
| [inner.pcap](./captures/inner.pcap) | H2 eth1 | 恢复 H1 → H2 的 ICMPv6，无 SRH |

## 实验二：SRv6 强制选路与流量工程

### 流量工程的原理

流量工程（Traffic Engineering，TE）解决的问题是：**在多条可达路径中，如何安排不同业务的流量，既满足业务要求，又避免部分链路过载？** 常见目标包括降低最繁忙链路的利用率、满足时延上限，或让主备路径避开同一条物理链路。

普通路由也能选路，但选路依据不一定反映实时负载。例如，OSPF 和 IS-IS 通常按配置的链路开销计算最短路径；只要开销和拓扑不变，链路变忙本身并不会触发改道。即使存在等价多路径（ECMP），常见的按流哈希也只决定一条流走哪个下一跳，并不保证各条链路承载的字节数相等。

### 算一算：把 H2 的流量移到 R3 有什么收益？

假设 R1 到 R4 的两条分支各有一条 10 Gbit/s 的瓶颈链路，其他链路容量充足。经 R2 的 9 Gbit/s 中，有 3 Gbit/s 发往 H2。若其他流量不变，把这 3 Gbit/s 移到 R3，结果如下。**这是教学算例，不是本实验的带宽实测值。**

| 分支 | 调整前 | 调整后 | 利用率变化 |
|---|---:|---:|---:|
| R1 → R2 → R4 | 9 Gbit/s | 6 Gbit/s | 90% → 60% |
| R1 → R3 → R4 | 2 Gbit/s | 5 Gbit/s | 20% → 50% |

链路利用率 = 实际流量速率 ÷ 链路容量。总流量仍为 11 Gbit/s，但最高利用率从 90% 降到 60%。反过来，如果 R3 分支原本已有 8 Gbit/s，再移入 3 Gbit/s 就会超过其容量。因此，选路前要检查候选路径上**每条链路**的剩余容量，还要确认新路径满足业务的时延等要求。

### SRv6 如何执行选路决策？

TE 决定哪些流量应该走哪条路径，SRv6 负责用 SID 列表表达并执行这个决定。在本拓扑中，两个步骤可以分开观察：

1. **选择流量**：R1 用目的地址 `2001:db8:40::10/128` 匹配发往 H2 的所有流量。它比 FRR 的 `/64` 路由更具体，不需要修改整个网段的下一跳。本例不按端口或应用区分业务。
2. **指定路径**：保持出口 R4 的 `End.DX6` SID 不变，将首段从 R2 的 `fc00:2::1` 换成 R3 的 `fc00:3::1`，同时切换 R1 的下一跳和出接口。两台中间路由器都执行 `End`。本拓扑中它们分别与 R1、R4 直连，所以选择首段就能确定去程分支。

本实验采用**静态 TE**：由操作者决定何时改道。动态 TE 则需要持续采集链路利用率、时延等指标，计算满足约束的路径，下发策略后再检查效果。实际部署通常还会设置切换阈值和最短保持时间，避免流量在两条路径间频繁来回切换。

### 操作与验证

已启动旧版实验的用户需先执行 `.\lab.ps1 down` 和 `.\lab.ps1 up` 载入新脚本。新版已启动时，直接运行：

```powershell
.\lab.ps1 te      # 依次强制经 R2、R3，分别 ping 并在 R4 抓包
```

每轮发送 3 个请求。脚本检查 R4 指定入接口是否收到符合该路径 SRH 特征的报文，导出以下两份抓包，结束后保留经 R3 的策略。

| 去程 | R1 的 SID 执行顺序 | R4 入接口 | 抓包 |
|---|---|---|---|
| R1 → R2 → R4 | `fc00:2::1` → `fc00:4::1` | eth1 | [te-r2.pcap](./captures/te-r2.pcap) |
| R1 → R3 → R4 | `fc00:3::1` → `fc00:4::1` | eth2 | [te-r3.pcap](./captures/te-r3.pcap) |

**为什么两份包的外层目的地址都是 `fc00:4::1`？** 抓包点在 R4，前一个段已经执行完毕，所以两份包都是 `Segments Left = 0`。在 Wireshark 中展开 SRH，对比 `Segment List[1]` 才能看到不同的首段 SID。结合实际抓包接口，即可验证去程改变。回程仍经 R2，因此这不是双向绕行。

也可以手动切换，每次查看 R1 的路由表：

```powershell
.\lab.ps1 te-r2   # 指定 R2 并测试连通性
.\lab.ps1 show
.\lab.ps1 te-r3   # 指定 R3，等同于原来的 sr
.\lab.ps1 show
.\lab.ps1 plain   # 移除 /128，恢复普通 IPv6 经 R2
```

比较两次 `show`：R1 的 FRR 静态路由 `2001:db8:40::/64` 一直指向 `2001:db8:12::2`，但 `/128` 的 `encap seg6` 首段和出口从 R2（eth1）变为 R3（eth2）。`plain` 和 `te-r2` 虽然经过相同节点，只有后者携带 SRH。

**验证边界**：ping 验证连通性，R4 的入接口和 SRH 验证路径改变。它们不能证明拥塞已经缓解。要验证上面的算例，还需在相同业务负载下比较切换前后两条分支的接口速率、时延和丢包率。指定 SID 列表本身不预留带宽。

## 实验三：动态 TE

[![SRv6 动态 TE 拓扑：R1 根据负载切换 R2 和 R3 两条去程，背景流只到 R2](./dynamic-te.svg)](./dynamic-te.svg)

读图时先看 R1 的两个出口：蓝色是首选路径，绿色是高负载时的绕行路径。橙色背景流始终走 R1 → R2，不随业务迁移。紫色虚线表示虚拟机内的采样和控制操作，不是新增的网络链路。

[Python 控制器](./dynamic.py)在隔离虚拟机中运行。背景流按计划注入和停止，但**切换由接口计数器决定，不是定时切换**。实验只比较现有的两条 SRv6 路径，不需要在 Windows 上安装 Python 或 iperf3。

旧版虚拟机需要先 `.\lab.ps1 down` 再 `.\lab.ps1 up`，重建会清除机内临时状态。新版已启动时，在仓库根目录执行：

```powershell
.\lab.ps1 dynamic
Invoke-Item .\captures\dynamic.html
```

终端实时打印去程、R1 两个出口的速率和利用率、H2 接收速率及切换原因。约半分钟后生成离线 HTML 曲线和采样表。每次成功运行覆盖本地报告；若出现错误，请勿把旧报告当成本次结果。运行期间不要并发执行其他实验命令。

### 流量从哪里来？

- **瓶颈**：用 Linux `tc tbf` 将 R1 的 eth1（经 R2）和 eth2（经 R3）分别限制为 20 Mbit/s。
- **业务流**：H1 向 H2 发送 30 秒、5 Mbit/s 的 iperf3 UDP 流，初始经 R2。策略只改变去程。
- **背景流**：完成三次基线采样后，R1 直接向 R2 的 `2001:db8:12::2` 发送 13 秒、12 Mbit/s 的 UDP 流。它与业务流争用 eth1，但不匹配 H2 的 `/128`，所以不会一起迁移。

### 控制器怎样判断何时切换？

约每秒读取一次接口字节计数器，速率为 `字节增量 × 8 ÷ 实际间隔秒数 ÷ 10⁶`（Mbit/s）。计数器含协议开销，因此接口读数通常高于 iperf3 的应用层目标速率。

| 决策 | 连续 3 次采样必须满足的条件 |
|---|---|
| R2 → R3 | R2 方向利用率 ≥ 80%，且 R3 当前速率加 6 Mbit/s（业务目标加 20% 余量）后仍低于 16 Mbit/s |
| R3 → R2 | 在 R3 至少保持 5 秒后，两出口速率之和低于 12 Mbit/s，即估算回迁后 R2 利用率低于 60% |

两种决策均要求 H2 接收速率至少为 4 Mbit/s。不同的切换和回切阈值配合连续采样，可避免瞬时尖峰触发反复切换。控制器复用 `te-r2` / `te-r3` 更新 R1 的 SID 列表并执行 ping，因此切换处的采样有短暂间隔。

### 如何读报告？

一次实测中，R2 方向达到 18.24 Mbit/s（91.2%）后触发改道；随后两个出口分别约为 12.6 和 5.6 Mbit/s，H2 仍接收约 5.26 Mbit/s。背景流停止后，业务自动回到 R2。具体时间和速率随主机负载变化。

成功后保留经 R2 的 SRv6 策略，结束测试流并移除限速。执行 `.\lab.ps1 sr` 可恢复经 R3 的默认策略。未完成切换与回切会报错。该实验只观测 R1 出口和 H2 接收量，不代表全路径带宽保障，也不能据此断言切换期间零丢包。

## 三个实验的验证命令

在 Windows PowerShell 中进入仓库根目录。首次部署执行 `.\lab.ps1 up`，已运行则跳过。以下命令按顺序执行，不要并发运行。

```powershell
docker inspect -f '{{.State.Status}}' srv6-kvm-lab  # running
docker logs srv6-kvm-lab | Select-String 'SRV6_READY'

# 实验一：先看普通路由，再验证封装、End 和 End.DX6
.\lab.ps1 plain
.\lab.ps1 show
.\lab.ps1 sr
.\lab.ps1 show
.\lab.ps1 test

# 实验二：分别指定 R2 和 R3，最后自动抓取两条路径
.\lab.ps1 te-r2
.\lab.ps1 show
.\lab.ps1 te-r3
.\lab.ps1 show
.\lab.ps1 te
Get-ChildItem .\captures\*.pcap

# 实验三：自动注入流量、改道、回切并检查最新报告
.\lab.ps1 dynamic
if ($LASTEXITCODE -ne 0) { throw 'Dynamic TE failed' }
.\lab.ps1 show
Invoke-Item .\captures\dynamic.html
```

| 检查点 | 通过标准 |
|---|---|
| `plain` → `sr` | H1 两次都收到 3 个应答。R1 的 `/64` 始终经 R2；启用 SR 后新增 `2001:db8:40::10/128`，首段为 `fc00:3::1` |
| `test` | 四轮 ping 成功，四个抓包点均有匹配报文；R3、R4 入方向的 `segleft` 依次为 1、0 |
| `te` | R4 的 eth1、eth2 先后收到 SRH，`Segment List[1]` 分别为 `fc00:2::1`、`fc00:3::1` |
| `dynamic` | 终端按顺序输出 `High load: R2 -> R3`、`Capacity restored: R3 -> R2`、`R2 verified`。最后一次 `show` 中 R1 的封装路由经 eth1，首段为 `fc00:2::1` |

`test` 和 `te` 会覆盖同名抓包，不能仅凭文件存在判断本轮成功。若要回到初始的 R3 策略，执行 `.\lab.ps1 sr`；若要销毁虚拟机，执行 `.\lab.ps1 down`。

## 节点与 FRR 配置

**执行位置：以下均为 Linux Shell 命令，不是外层 PowerShell 命令。** Windows 版已由 [启动脚本](./vm/init)自动执行配置，串口只接受预设动作，无需再次配置。下面按步骤展示等价命令，供阅读或在独立 Linux 实验机上手动复现。需要 root 权限、Docker、Containerlab、支持 SRv6 的内核，以及 `iproute2`、`nsenter`、`tcpdump`、Python 3.10+ 和 `iperf3`。

在仓库根目录选择一种方式：执行 `sh lab.sh up` 自动部署，或者从下面的 `containerlab deploy` 开始手动配置，**不要重复部署**。后续命令沿用同一个 Shell 中的 `node`、`ns` 函数。自动部署时跳过 `containerlab deploy` 和地址、路由配置，但仍需定义这两个函数。

```sh
node() { name=$1; shift; docker exec "clab-srv6-$name" "$@"; }
ns() {
    pid=$(docker inspect -f '{{.State.Pid}}' "clab-srv6-$1") || return 1
    shift
    nsenter -t "$pid" -n "$@"
}

containerlab deploy -t srv6.clab.yml
containerlab inspect -t srv6.clab.yml
```

`node` 在容器内运行 FRR 和 Linux 命令；`ns` 在节点的网络命名空间中使用 Linux 实验机上的工具。确认 6 个节点均为 `running`，待 FRR 启动后执行：

```sh
for r in r1 r2 r3 r4; do
    node "$r" sysctl -w net.ipv6.conf.all.forwarding=1
    for dev in all eth1 eth2; do
        node "$r" sysctl -w "net.ipv6.conf.$dev.seg6_enabled=1"
    done
done

addr() { node "$1" ip -6 addr replace "2001:db8:$3/64" dev "$2" nodad; }
addr h1 eth1 10::10
addr r1 eth3 10::1
addr r1 eth1 12::1
addr r2 eth1 12::2
addr r2 eth2 24::2
addr r4 eth1 24::4
addr r1 eth2 13::1
addr r3 eth1 13::3
addr r3 eth2 34::3
addr r4 eth2 34::4
addr r4 eth3 40::4
addr h2 eth1 40::10
node h1 ip -6 route replace 2001:db8:40::/64 via 2001:db8:10::1
node h2 ip -6 route replace 2001:db8:10::/64 via 2001:db8:40::4
```

用 `vtysh` 配置 FRR 静态路由。前四条建立普通去程和回程，后四条建立 SID 前缀的可达性。

```sh
frr_route() { node "$1" vtysh -c 'configure terminal' -c "ipv6 route $2 $3"; }
frr_route r1 2001:db8:40::/64 2001:db8:12::2
frr_route r2 2001:db8:40::/64 2001:db8:24::4
frr_route r4 2001:db8:10::/64 2001:db8:24::2
frr_route r2 2001:db8:10::/64 2001:db8:12::1
frr_route r1 fc00:2::/64 2001:db8:12::2
frr_route r1 fc00:3::/64 2001:db8:13::3
frr_route r2 fc00:4::/64 2001:db8:24::4
frr_route r3 fc00:4::/64 2001:db8:34::4

for r in r1 r2 r3 r4; do
    echo "=== $r ==="
    node "$r" ip -br -6 addr
    node "$r" vtysh -c 'show ipv6 route static'
done
node h1 ping -6 -c 3 -W 2 2001:db8:40::10
```

检查静态路由的 `S>*` 标记：`S` 为静态路由，`>` 表示被选中，`*` 表示已安装到转发表。普通 IPv6 不通时，优先排查地址、转发开关和回程路由。

## SRv6 策略与抓包

先配置本地 SID。R2、R3 执行 `End`，R4 解封装后从 eth3 把内层 IPv6 包送给 H2。

```sh
node r2 ip -6 route replace fc00:2::1/128 encap seg6local action End dev eth2
node r3 ip -6 route replace fc00:3::1/128 encap seg6local action End dev eth2
node r4 ip -6 route replace fc00:4::1/128 encap seg6local action End.DX6 nh6 2001:db8:40::10 dev eth3
for r in r2 r3 r4; do node "$r" ip -6 route show | grep seg6local; done
```

在 R1 替换同一条 `/128`，每次验证实际出口和业务连通性：

```sh
node r1 ip -6 route replace 2001:db8:40::10/128 encap seg6 mode encap \
    segs fc00:2::1,fc00:4::1 via 2001:db8:12::2 dev eth1
node r1 ip -6 route get 2001:db8:40::10
node h1 ping -6 -c 3 -W 2 2001:db8:40::10

node r1 ip -6 route replace 2001:db8:40::10/128 encap seg6 mode encap \
    segs fc00:3::1,fc00:4::1 via 2001:db8:13::3 dev eth2
node r1 ip -6 route get 2001:db8:40::10
node h1 ping -6 -c 3 -W 2 2001:db8:40::10

# 自动抓取两条路径，检查 R4 入方向 SRH；结束后保留 R3 策略
sh lab.sh te
tcpdump -nnvr te-r2.pcap
tcpdump -nnvr te-r3.pcap
```

原生 Linux 脚本将抓包写入仓库根目录，Windows 包装脚本则导出到 `captures`。执行 `sh lab.sh plain` 可撤销 R1 的 `/128` 并验证普通路径。

## 动态 TE 限速与发流

**自动闭环**：Linux 实验机在完成上述部署后运行 `python3 -u dynamic.py`，输出 `dynamic.html`。下方命令用于单独复现限速、发流和计数器采样，不包含自动决策，**不要与控制器同时运行**。

```sh
sh lab.sh te-r2
modprobe sch_tbf
for dev in eth1 eth2; do
    ns r1 tc qdisc add dev "$dev" root tbf rate 20mbit burst 32kb latency 50ms
    ns r1 tc -s qdisc show dev "$dev"
done

# 两个一次性服务端，分别接收业务流和背景流
ns h2 iperf3 -6 -s -1 &
ns r2 iperf3 -6 -s -1 &
sleep 1
ns h1 iperf3 -6 -c 2001:db8:40::10 -u -b 5M -l 1200 -t 30 &
business=$!
sleep 3
ns r1 iperf3 -6 -c 2001:db8:12::2 -u -b 12M -l 1200 -t 13 &
background=$!

# 观察两次计数器差值，再手动改道并对比
sample() {
    ns r1 ip -s link show dev eth1
    ns r1 ip -s link show dev eth2
    ns h2 ip -s link show dev eth1
}
sample; sleep 1; sample
sh lab.sh te-r3
sample; sleep 1; sample
wait "$background"
wait "$business"
```

切换后，R1 的 eth1 仍承载背景流，eth2 开始承载业务流，H2 的 eth1 接收字节数应持续增加。手动实验结束后，**仅删除上面成功添加的 TBF**，否则下次自动实验会因已有队列而失败。

```sh
ns r1 tc qdisc del dev eth1 root
ns r1 tc qdisc del dev eth2 root
ns r1 tc qdisc show
sh lab.sh show
```

确认两个接口都不再显示 `qdisc tbf`。原生 Linux 环境完成全部实验后，可执行 `sh lab.sh down` 销毁该拓扑。
