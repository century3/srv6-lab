# Containerlab + FRRouting：SRv6 基础实验

在同一对 IPv6 主机之间切换两条路径：普通流量经 R2，启用 SRv6 后去程改走 R3。通过四个抓包点，观察封装、外层目的地址变化和解封装。

**只想看报文？** 直接下载[示例抓包](./captures)，用 Wireshark 对照下方的[观察重点](#观察重点)，无需启动虚拟机。

## 实验拓扑

Containerlab 创建 4 台路由器和 2 台主机。FRR 10.3.1 的 zebra、staticd 管理底层静态路由；Linux `ip -6 route` 安装封装策略和本地 SID。实验不启用 IS-IS 或 BGP，也不动态分发 SID。

```text
                 R2
              12/  \24        普通 IPv6
H1 ---10--- R1      R4 ---40--- H2
              13\  /34        SRv6 去程
                 R3
```

数字 N 表示 `2001:db8:N::/64`，路由器地址末尾为设备编号。H1 是 `2001:db8:10::10`，H2 是 `2001:db8:40::10`。接口见[拓扑](./srv6.clab.yml)，地址、FRR 命令和 SID 见[配置脚本](./lab.sh)。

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

1. 普通模式：R1 根据 FRR 的 `2001:db8:40::/64` 静态路由经 R2 转发。
2. SR 模式：R1 对 H2 匹配更具体的 `/128`，封装外层 IPv6 和 SRH，执行顺序为 `fc00:3::1` → `fc00:4::1`。SRH 数组按反序存放。
3. R3 执行 `End`，将 Segments Left 从 1 减到 0，外层目的地址改为 R4 SID。R4 执行 `End.DX6`，解封装后把内层报文交给 H2。回程始终经 R2。
4. Wireshark 打开下列文件，用 `ipv6.routing.type == 4` 筛选 SRH。每个文件来自独立一轮 ping，不是同一报文的四份副本。每次 `test` 覆盖这四个文件。

| 抓包 | 位置 | 预期 |
|---|---|---|
| [plain.pcap](./captures/plain.pcap) | R2 eth1 | 普通 IPv6，无 SRH |
| [end.pcap](./captures/end.pcap) | R3 eth1 | 目的 `fc00:3::1`，SL=1 |
| [dx6.pcap](./captures/dx6.pcap) | R4 eth2 | 目的 `fc00:4::1`，SL=0 |
| [inner.pcap](./captures/inner.pcap) | H2 eth1 | 恢复 H1 → H2 的 ICMPv6，无 SRH |
