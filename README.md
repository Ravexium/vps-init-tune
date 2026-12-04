# vps-init-tune.sh

适用于 **Debian / Ubuntu** VPS 的轻量级基础性能与跨境/代理高并发内核调优初始化脚本。单文件纯 Bash 实现，无第三方软件依赖、内置 PATH 自动补全、支持幂等重复执行，兼顾小内存/小硬盘实例的稳定性与高并发网络吞吐。

## 核心功能

1. **1GB Swap 虚拟内存自动配置**
   - 自动检测 `/swapfile` 挂载状态与 `/etc/fstab` 开机持久化，已激活则自动跳过。
   - 创建前校验根分区剩余空间（要求至少 **1.5GB**，预留 512MB 安全余量防止小硬盘写满）。
   - 原生兼容 **Btrfs** 文件系统（自动执行 `chattr +C` 关闭写时复制 COW）；在不支持 Swap 的受限容器（OpenVZ / LXC）中挂载失败时自动清理残留文件。

2. **systemd 日志磁盘与内存限额**
   - 写入 `/etc/systemd/journald.conf.d/99-custom.conf`，限制磁盘日志上限为 `100M`（`SystemMaxUse=100M`）、内存日志上限为 `50M`（`RuntimeMaxUse=50M`），并立即清理超额历史日志。

3. **BBR 拥塞控制与 FQ 队列免重启热切换**
   - 配置文件统一写入 `/etc/sysctl.d/99-zzz-custom-tuning.conf`，确保字典序加载优先级高于系统自带的 `/etc/sysctl.conf`（`99-sysctl.conf`），重启后不被镜像模板覆盖。
   - 自动启用 `bbr` 拥塞控制与 `fq` 队列算法，并通过 `tc` 为物理/虚拟主网卡实时热切换 `fq` 队列（**无需重启立即生效**；多核 `mq` 网卡自动刷新子队列，防止降级为单队列；自动跳过 `lo`、网桥及虚拟隧道网卡）。

4. **跨境与代理高并发网络内核调优**
   - **跨境 TCP 传输细节**：
     - `net.ipv4.tcp_notsent_lowat = 131072`：限制内核未发送排队数据为 128KB，抑制大缓冲下的排队延迟抖动（Bufferbloat）。
     - `net.ipv4.tcp_mtu_probing = 1`：自动探测并规避跨境链路丢弃 ICMP 导致的 PMTUD 黑洞断流。
     - `net.ipv4.tcp_slow_start_after_idle = 0`：防止网页浏览、代理转发等间歇性流量在空闲后退回慢启动。
   - **收发缓冲上限安全兜底**：按 `min(16 MiB, 物理内存 / 8)` 与当前系统值取最大（**只升不降，绝不反向缩容**）设置 `net.core.rmem_max` 与 `net.core.wmem_max`，兼顾高延迟 TCP 窗口与 UDP/QUIC 代理协议（如 Hysteria2、TUIC、WireGuard），同时封顶内存 1/8 防止小内存 VPS 触发 OOM。
   - **内存与并发容量对齐**：设置 `vm.swappiness = 10`（优先吃满物理内存）、`fs.file-max = 524288`、`somaxconn = 4096`、`tcp_max_syn_backlog = 4096`，并将出站临时端口池设为 `10240 60999`（提供 50,760 个出站端口，与 51200 文件句柄上限 1:1 匹配，防止高并发下因 `TIME_WAIT` 导致端口耗尽）。

5. **51200 全链路文件句柄上限**
   - 同时打通 `/etc/security/limits.d/99-nofile.conf`（`*` 与 `root` 软/硬上限 `51200`）、PAM 交互/非交互会话配置（`common-session`、`common-session-noninteractive`、`sshd`）以及 systemd 全局系统与用户服务默认限制（`DefaultLimitNOFILE=51200`）。

## 快速用法

### 1. 下载并运行

```bash
curl -fsSLo vps-init-tune.sh https://raw.githubusercontent.com/Ravexium/vps-init-tune/main/vps-init-tune.sh
chmod +x vps-init-tune.sh
sudo ./vps-init-tune.sh
```

> 若系统为极简镜像且未预装 `sudo`，以 `root` 登录后直接运行 `./vps-init-tune.sh` 即可。

### 2. 从 Windows 上传脚本前的本地语法与换行符自检

若在 Windows 编辑器（如 Notepad++）修改后上传至服务器，运行前建议先执行以下命令检查（终端无任何输出即代表语法正确且为纯净 Linux `LF` 换行符）：

```bash
bash -n vps-init-tune.sh && grep -n $'\r' vps-init-tune.sh
```

### 3. 重启生效与一键验收

脚本运行完成后，**直接执行 `reboot` 重启一次服务器**；待重启完成并重新登录 SSH 后，运行以下精简命令一次性完成验收（若在线业务不便整机重启，请参见下方 **注意事项第 4 条**）：

```bash
swapon --show && sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.ip_local_port_range net.core.rmem_max && ulimit -Sn
```

- **验收标准**：输出中 `/swapfile` 已挂载、拥塞控制与队列为 `bbr` / `fq`、端口区间为 `10240 60999`、`ulimit -Sn` 为 `51200`，即表明全部调优与开机持久化均已生效（未被系统镜像覆盖），且所有开机自启的后台服务均已自动继承新的句柄上限。

## 注意事项

1. **端口安全区规划与修改 SSH / 节点端口建议**
   - Linux 对外发起代理转发连接时，会从 `net.ipv4.ip_local_port_range`（本脚本设为 **10240–60999**）中随机征用临时出站端口。为避免服务重启瞬间发生端口抢占（报错 `Address already in use`），脚本刻意将以下两个区间留空作为**内核免征用监听安全区**：
     - **高位安全区（`61000–65535`）**：最推荐用于修改默认的 22 号 SSH 端口，以及部署自定义管理端口。
     - **特权与中低位安全区（`1–10239`）**：常规代理监听端口（如 `443`、`2053`、`2083`、`2087`、`2096`、`8443` 等）均在此安全区内，完全不受影响。

2. **日后部署代理面板随机生成端口的选号建议（非脚本缺陷）**
   - 脚本初始化完成后无需再修改任何代码。若日后安装第三方代理面板时，其一键脚本随机分配的后台端口恰好落在 `10240–60999` 区间内，日常持续运行不受影响，仅在重启面板进程时存在极小概率与出站连接撞端口。
   - 如需彻底规避，可任选以下一种方式处理：
     - **方式 A（推荐）**：直接登录面板网页后台，将面板端口手动修改至 **61000–65535** 安全区内并重启面板。
     - **方式 B（保留原端口）**：在 `/etc/sysctl.d/99-zzz-custom-tuning.conf` 末尾追加内核保留端口声明（以实际端口号替换示例中的 `25888`）并重载配置，内核出站时便会自动跳过该端口（兼容 `root` 与普通 `sudo` 用户）：
       ```bash
       echo "net.ipv4.ip_local_reserved_ports = 25888" | sudo tee -a /etc/sysctl.d/99-zzz-custom-tuning.conf > /dev/null
       sudo sysctl -p /etc/sysctl.d/99-zzz-custom-tuning.conf
       ```

3. **`check_tcp_anomalies()` 只读异常告警与修复方法**
   - 脚本末尾的 `check_tcp_anomalies()` 仅对 `net.ipv4.tcp_timestamps` 与 `net.ipv4.tcp_sack` 执行**只读检测**，不会强行修改系统原有参数。
   - 若运行脚本时未打印相关警告，说明系统默认值正常（均为 `1`），**无需任何操作**；若某些商家精简镜像将其误关闭为 `0` 导致终端出现 `警告` 提示，建议执行以下命令开启以保障 BBR 延迟测算与跨境丢包重传效率（兼容 `root` 与普通 `sudo` 用户）：
     ```bash
     sudo tee -a /etc/sysctl.d/99-zzz-custom-tuning.conf > /dev/null << 'EOF'

     # 开启 TCP 时间戳与选择性确认，保障 BBR 与跨境丢包重传效率
     net.ipv4.tcp_timestamps = 1
     net.ipv4.tcp_sack = 1
     EOF
     sudo sysctl -p /etc/sysctl.d/99-zzz-custom-tuning.conf
     ```
   - **修复验证**：执行 `sysctl net.ipv4.tcp_timestamps net.ipv4.tcp_sack`，确认两项均返回 `= 1` 即可。

4. **生产环境不便整机重启（`reboot`）时的替代生效方式**
   - 本脚本的网络调优（含 `fq` 队列热切换）、Swap 与日志限额在运行结束时均已即时生效，唯有 `51200` 文件句柄上限仅对新启动的会话和进程有效。
   - 若在线业务不能停机执行整机 `reboot`，只需**断开重连 SSH**（使当前终端生效），并对脚本运行前已在运行的业务服务（如 Docker、Sing-box、Xray、Nginx 等）逐个执行 `systemctl restart <服务名>` 即可继承新上限。
   - **验证标准**：重启对应服务后执行 `grep "Max open files" /proc/$(pgrep -if <进程名> | head -n1)/limits`，确认 Soft Limit 与 Hard Limit 均**不低于 `51200`**（注：若 Xray、Docker 等服务的 `.service` 文件自带更高的 `LimitNOFILE` 配置，此处会显示如 `1048576` 等更高数值，属于正常现象，无需干预）。

5. **幂等覆盖与容器兼容性**
   - 支持在已初始化或运行过旧版脚本的服务器上直接覆盖运行，所有配置文件均原位更新，不会重复写入 Swap 或 PAM 条目。在非 systemd 容器或宿主机禁止挂载 Swap 的虚拟化环境中，脚本会自动降级跳过并输出提示，不会中断执行。

6. **安全性与隐私性说明**
   - **纯本地零联网**：脚本执行过程不发起任何外部网络请求，不收集或上传服务器 IP、主机指纹、配置信息或任何隐私数据。
   - **非侵入式配置**：不安装第三方二进制程序，也不修改系统自带主配置文件，所有调优均通过标准 `.d` 独立配置文件生效，全部源码公开可审计。

7. **是否需要卸载及一键还原方法**
   - **无需卸载**：脚本是一次性初始化工具，运行完毕即退出，**无后台常驻进程、不占用任何 CPU 或内存**，日常使用无需保留或卸载脚本文件。
   - **彻底还原**：若需将服务器恢复为系统默认配置，执行以下命令删除脚本生成的独立配置文件与 Swap，随后 `reboot` 重启即可（PAM 中已启用的 `pam_limits.so` 为系统标准模块，移除 `99-nofile.conf` 后会自动回退至系统默认上限，无需改动 PAM 文件）：
     ```bash
     sudo rm -f /etc/sysctl.d/99-zzz-custom-tuning.conf \
                /etc/systemd/journald.conf.d/99-custom.conf \
                /etc/security/limits.d/99-nofile.conf \
                /etc/systemd/system.conf.d/99-nofile.conf \
                /etc/systemd/user.conf.d/99-nofile.conf \
                vps-init-tune.sh
     sudo swapoff /swapfile 2>/dev/null; sudo rm -f /swapfile
     sudo sed -i '\|^[[:space:]]*/swapfile[[:space:]]|d' /etc/fstab
     sudo systemctl daemon-reload
     sudo systemctl restart systemd-journald
     sudo reboot
     ```

## 参考与致谢

- 内核收发缓冲区内存 1/8 封顶与防缩容算法、网卡 `fq` 队列免重启热切换，以及跨境 TCP 细节优化参数思路借鉴自 [bufanche/tcp-tune](https://github.com/bufanche/tcp-tune)（MIT License）。
