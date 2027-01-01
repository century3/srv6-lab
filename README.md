# Containerlab + FRRouting：SRv6 基础实验

在同一对 IPv6 主机之间完成两个实验：先对比普通 IPv6 和 SRv6 封装，再用 [SRv6 强制选路](#实验二srv6-强制选路与流量工程)控制去程经过 R2 或 R3。

**只想看报文？** 直接下载[示例抓包](./captures)，用 Wireshark 对照下方的[观察重点](#观察重点)，无需启动虚拟机。

## 实验拓扑

Containerlab 创建 4 台路由器和 2 台主机。FRR 10.3.1 的 zebra、staticd 管理底层静态路由；Linux `ip -6 route` 安装封装策略和本地 SID。实验不启用 IS-IS 或 BGP，也不动态分发 SID。

```text
                 R2
              12/  \24        普通 IPv6 或 SRv6 经 R2
H1 ---10--- R1      R4 ---40--- H2
              13\  /34        SRv6 经 R3
                 R3
```

数字 N 表示 `2001:db8:N::/64`，路由器地址末尾为设备编号。H1 是 `2001:db8:10::10`，H2 是 `2001:db8:40::10`。接口见[拓扑](./srv6.clab.yml)，地址、FRR 命令和 SID 见[配置脚本](./lab.sh)。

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

假设 R2 所在链路繁忙，需要把发往 H2 的流量移到 R3，但不想改变整个 `2001:db8:40::/64` 的路由。这个实验让两条路径都使用 SRv6，**只切换 R1 上发往 H2 的 `/128` 封装策略**。R2 和 R3 分别在 `fc00:2::1` 和 `fc00:3::1` 上执行 `End`，R4 继续执行 `End.DX6`。无需增加节点。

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

这里演示的是**静态流量工程**：由操作者选择路径，不测量拥塞，也不会自动切换或保证带宽。
