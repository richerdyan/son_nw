## 18. 术语表、阅读路线与维护指南

### 18.1 术语表

| 缩写 / 术语 | 含义 | 在本工程中的落点 |
|---|---|---|
| **PS / PL** | Processing System / Programmable Logic，Zynq 的 ARM 侧与 FPGA 侧 | 本工程全在 PS；PL 由 `l1c` 通过寄存器/DMA 驱动 |
| **L1C** | Layer 1 Control，物理层控制层 | `module/l1c` |
| **MAC** | Medium Access Control | `module/mac` |
| **NW** | Network，网络层 | `module/nw` |
| **SDU / PDU** | 服务数据单元 / 协议数据单元 | SDU 1536B（`ps_sw_config.h:194`）、`MAX_PDU_SIZE 9600` |
| **子帧 sf / 帧 rf / 超帧** | 空口时间单位 | `sf_usage_action_t`（`module/nw/inc/nw_config.h:133-152`）说明每个子帧的用途 |
| **TTI** | 传输时间间隔（=1 子帧） | 发送流水以 n-4/n-3/n-2 的 TTI 偏移组织（见第 9/10 章） |
| **beacon** | 同步/广播信道，承载网络定时与系统信息 | `module/nw/src/beacon.c` |
| **RA / RAR** | Random Access / Random Access Response，随机接入与其响应 | 消息 `RX_NW_RANDOM_ACCESS_RESPONSE_RX_IND` |
| **TA** | Timing Advance，定时提前量（同步补偿） | 消息 `NW_L1C_TA_ADJUST_IND`、`L1C_NW_TA_REPORT_IND` |
| **MCS / TBS / RB** | 调制编码等级 / 传输块大小 / 资源块 | MCS 由 L1C 决定并可被 `AT+setFixMcs` 固定 |
| **网络形态** | `NW_D2D` / `NW_STAR` / `NW_CHAIN` / `NW_MESH` / `NW_MESH_D2D` | `nw_type_t`（`module/nw/inc/nw_config.h:25-34`） |
| **节点角色** | 中心节点 / 代理节点 / 叶子节点 / 网关节点 | `nw_node_role_t`（`nw_config.h:83-89`） |
| **D2D / STAR 配置** | 中心:子 的时隙配比（1:1、2:1、4:1…1:20） | `nw_d2d_sf_config_t`、`nw_star_sf_config_t`（`nw_config.h:57-80`） |
| **hop pattern** | 跳频图案 | `module/nw/inc/hop_pattern.h` |
| **MFTDMA** | 多频时分多址，理论上是"频点×时隙"二维资源 | `module/nw/src/nw_resource_grant_mftdma.c` |
| **RLC AM / UM** | 确认模式 / 非确认模式无线链路控制 | `module/mac/mac_rlc_am_rx.c`、`mac_rlc_um_rx.c` |
| **ARQ feedback / FI** | 自动重传反馈位图 / Frame Information（帧信息） | `RX_TX_ARQ_FEEDBACK_MSG`、`RX_NW_BANDWIDTH_FI_RX_IND` |
| **HARQ** | 混合自动重传（PHY 层软合并） | `nw_config.h:19` `NW_HARQ_ENABLE`；实体在 L1C/PHY |
| **TLV** | Type-Length-Value 参数下发格式 | `module/l1c/src/l1_interface.c` 的 `ENUM_TLV_*` 表 |
| **no_cache** | 不经过 cache 的共享内存段（DMA 用） | `.no_cache` 段 `g_aucL1drvBuff`（`module/os/os_porting.c:999`） |
| **OCM** | On-Chip Memory，R5 紧耦合片上内存 | `ocm_setRemapValue(0xC)`（`src/main.c:2327`） |

### 18.2 三分钟读懂这个工程

1. 这是一套**无线自组网电台的终端协议栈**，PS（ARM R5）跑协议栈与调度，PL（FPGA）跑 PHY。
2. 全系统是**静态内存 + 消息驱动**：所有池在 `psSwPlatformFunc()` 里用静态数组建好；
   任务之间只通过 `ps_SendMsg()` 往彼此的队列投消息。
3. 时间由**子帧中断**驱动（1 ms），中断里只做计数 + 唤醒 `l1cTask`，业务全在任务上下文。
4. 数据从上层来，经 **NW 决定"谁在哪个时隙发" → MAC 组包 → L1C 写 DMA → PL 发射**；
   接收反向：**PL 中断 → L1C 取数据 → RX MAC 解包 → RLC 重组 → NW 路由 → 上层**。
5. 网络是**混合形态**（D2D/星型/链型/MESH 可选，默认 `NW_MESH`），靠 beacon 同步、
   随机接入入网、父节点选择建树、路由表转发。
6. 所有对外配置都是 **AT 命令**（第 15 章），连开机自启动也是一条 AT 命令。

### 18.3 推荐阅读路线

| 目标 | 顺序 |
|---|---|
| **接手维护（先跑起来）** | 第 1–3 章 → 第 15 章（AT 命令，先能配置） → 第 6 章（看日志/异常） |
| **搞懂架构（写方案）** | 第 2 章 → 第 4 章（消息模型） → 第 13/14 章（调度与组网） |
| **调 PHY / 空口问题** | 第 9 章 → 第 10 章 → 第 8 章（DMA/中断/对齐） |
| **查丢包 / 吞吐** | 第 11 章 → 第 12 章 → 第 7 章（池水位） → 第 14 章（调度分配） |
| **查死机 / 复位** | 第 6 章（异常/看门狗） → 第 8.4 节（块池哨兵与越界检测） → 第 3.6 节 |
| **移植到新板** | 第 1.2 节（三种构建） → 第 8 章（初始化/中断号/UART） → 第 3.7 节（平台差异） |

### 18.4 必须知道的 12 个陷阱（汇总各章）

1. **源文件编码不统一**：约 3/4 是 UTF-8、1/4 是 GBK（共 121 个文件里 28 个 GBK）。
   用 UTF-8 强行打开会失败或乱码；**统一转 UTF-8 后再检索**，否则 `grep` 中文注释会漏。
2. **`module/os/Global_init.c` 大部分是死代码**：`#if 0` 覆盖 80–325 与 805–1393 两大段，
   只有 5 个函数参与编译，且**没有运行时调用者**（8.1、8.5）。别照它理解现行 PHY 初始化。
3. **`DYN_SF_SCHDL` 当前未编译**（`nw_config.h:22` 被注释）：动态调度器 `nw_sf_scheduler_dyn.c`
   与 `nw_scheduler_init()` 实际不参与运行，NW 只跑静态调度表。
4. **`MULTI_SIZE_BLOCK` 当前关闭**（`os_porting.h:27` 被注释）：`osalBlockGetApi` 走单尺寸分支，
   改池尺寸时要同时确认 `ps_sw_config.h` 的 `TOTAL_BYTE_POOL_*` 与链接脚本余量。
5. **`ps_SendMsg` 的 `switch(dst)` 是硬编码**（`psinterface.c:81`）：新增任务必须同步加分支，
   否则消息被静默丢弃（`taskQ` 未初始化即崩或丢包）。
6. **`msgBody` 是块池指针，必须归还**：`osalBlockPutApi(msg.msgBody, __func__, __LINE__)`；
   `BLOCK_POOL_HEADER_ENABLE` 下共享同块要靠 `osalBlockAddRef`（8.4.1），漏一次就是池泄漏，
   现象是"跑一段时间后收发停摆"。
7. **`nwTask` 开工前会死等所有任务就绪**（`nw_task.c:131-136`）：任何一个 `g_*TaskOn` 没置位，
   NW 永远不工作。排查先看各任务的 `osalTaskCreate` 返回值日志。
8. **OSAL 的阻塞语义是二元的**：`Pend` 系列 `TX_WAIT_FOREVER`，`Accept` 系列 `TX_NO_WAIT`，
   中间没有"带超时"的通用版本；块池申请**全部传 0（不等待）**，耗尽直接返回 `TX_NO_MEMORY`。
9. **64B / 32B 对齐有两套实现**：`osalBlockPoolCreateAlign`（64B，给 PL DMA）与
   `osalBlockPoolCreate_cacheLineAligned`（32B，给 SDU）。混用会导致 DMA 数据错位。
10. **寄存器地址直接硬编码**（`0x90100080`、`0x90302200`、`0x90a08000` 等）：
    换 PL 版本必须核对 `include/Global_SOC.h` 与 `Global_Reg_Stru.h`。
11. **`WIN32` 分支不是等价实现**：仿真下 1 ms 节拍来自软件定时器、`simu` 会按规则**丢弃**消息
    （`SON_SIMU_TEST_ENABLE`），因此"仿真通过"不等于"真机通过"。
12. **超大文件的阅读方式**：`tx_mac_task.c`(6951)、`nw_sf_scheduler.c`(6889)、`simu_common.c`(4609)
    不要整文件读，先列函数表（本工程函数风格规整，正则 `^[A-Za-z_].*\)$` 可提取）再定位。

### 18.5 二次开发常见任务索引

| 想做的事 | 从哪下手 | 参考章节 |
|---|---|---|
| 新增/修改一条 AT 命令 | `module/at/inc/at_cmd_list.h`（X-macro 表）+ `at_cmd_handlers.c` | 15.3、15.8 |
| 改网络形态 / 时隙配比 | `module/nw/inc/nw_config.h` 的 `nw_type_t`、`D2D/STAR_CONFIG_*`，配合 AT 配置 | 13.1、14.1 |
| 改超帧/子帧调度策略 | `module/nw/src/nw_sf_scheduler.c`；如需动态调度先开 `DYN_SF_SCHDL` | 14.3、14.4 |
| 调整缓冲区大小 | `include/ps_sw_config.h` 的 `TOTAL_BYTE_POOL_*` + `src/ps_lscript.ld` 段余量 | 3.2、7.2 |
| 加日志 / 定位时序问题 | `plLog(level,...)` + `THIS_MODULE`；高频场景用 `trace`；帧信息已在消息头里 | 5.2、5.3、4.2 |
| 排查任务卡死 | `printTaskStackInfo`/`DispTaskInfo`（`main.c:1513/1552`）、`osaMemBlockPoolStatsDebug(1)` | 3.6、8.4.2 |
| 抓空口数据 | `module/dbg/rf_data_capture.c`、`module/dbg/cmd_handler.c`（以太网命令协议） | 6.5、6.4 |
| 移植新板 | 复制 `zynq7000/` 或 `zynq7035/` 目录，改中断号、UART、DMA 与链接脚本 | 8.4.3、3.7 |
| 单机联调（无板） | 用 `WIN32` 构建 + `simu` 任务 | 17.2、17.3 |

### 18.6 关于本文档

- **来源**：全部结论来自对 `module/` 下 121 个源文件（96 972 行）的直接阅读，
  引用格式为 `module/路径/文件.c:行号`，行号以原文为准。
- **方法**：先提取全局骨架（任务表、消息枚举、启动链、内存池），再按子系统逐目录精读；
  对"注释声称"与"代码实际"冲突之处（如 `Global_init.c` 是否参与运行、MFTDMA 是否有频点维度、
  `DYN_SF_SCHDL` 是否生效）一律以代码为准并在正文标注。
- **局限**：`module/` 之外的 `platform/`（OSAL/NetXDuo/FileX/NVM）、`app/`、`zynq*` 板级代码
  只作为上下文引用，未逐行分析；PHY（PL）侧代码不在本仓库，空口行为只能从 PS 侧接口反推。
- **维护建议**：本文档按"章 = 目录"组织，新增模块时追加一章并沿用同一 8 小节模板，
  章节编号即目录编号，便于与代码一一对应。
