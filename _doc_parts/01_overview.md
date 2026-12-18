# son_ps 协议栈软件工程设计说明书（module/ 详解）

> 适用工程：`D:\SON\SON_Work\Golden\ps_clear_golden_1211`（工程名 `son_ps`）
> 分析对象：`module/` 目录下全部 121 个源文件（96 972 行 C 代码）
> 软件版本：`SW_PLATFORM_VERSION = "3475.2025-11-14"`（`module/common/inc/version.h:10`）
> 文档定位：面向接手/维护/二次开发的工程师，说明"这套协议栈由哪些部分组成、如何启动、如何运转、改哪里"。

---

## 1. 工程概览

### 1.1 这是什么

`son_ps` 是一套**无线自组网（Mesh）宽带电台的终端侧协议栈软件**，运行在 Xilinx Zynq / ZynqMP 的
ARM **Cortex-R5** 核上（PS 侧），与 PL 侧自研的 LTE-like 基带（FPGA + DSP）配合完成空口收发。

| 维度 | 结论 | 证据 |
|---|---|---|
| CPU / 运行环境 | `standalone_psu_cortexr5_0`，双核 R5 裸机 + 实时核 | `son_ps.prj` 的 `cpu=` 属性 |
| 实时内核 | ThreadX（`TX_*` 结构体、`tx_thread_sleep`、`_tx_execution_*` 统计） | `module/os/os_porting.c:38`、`src/main.c:1407` |
| OS 适配层 | `platform/osal`（target=threadx），业务侧只调用 `osal*` 封装 | `include/os_porting.h:108-134` |
| 硬件抽象 | 寄存器级 `SET_REG/GET_REG/SET_BIT/CLR_BIT` + `Global_SOC.h / Global_Reg_Stru.h` | `module/os/Global_init.c:117-125` |
| 业务形态 | 节点自组网、多跳中继、带宽申请-授权、AT 命令配置、以太网口承载业务 | 见 1.4 |
| 上位接口 | 以太网（xEmac）、USB CDC、UART(AT)、SD 卡（日志） | `include/ps_sw_config.h:28-37` |

**PS / PL 分工**：PS 跑本工程（协议栈 + 调度 + 配置），PL 跑 PHY。`module/l1c` 是两者之间的
"驱动 + 控制"层，**现行物理层配置走 TLV 接口**（`module/l1c/src/l1_interface.c:48` 的
`ENUM_TLV_INTF_INIT_CONFIG` 表 + `l1c_phyctrl.c` 里成组的 `set_*_tlv()`，如 `set_rf_config_tlv`、
`set_data_rx_config_tlv`）。⚠️ `module/os/Global_init.c` 里那套 `PHYRX_INIT_CFG_Proc` /
`PHYTX_INIT_CFG_Proc` 是 DSP 工程时代遗留的寄存器直配路径，本工程中**已无有效调用者**
（详见 8.1、8.5），不要据此判断现行 PHY 配置方式。

### 1.2 三种构建形态

源码通过宏区分三类目标，**同一份代码三种编译结果**：

| 宏 | 目标 | 特征 | 使用次数 |
|---|---|---|---|
| `ZYNQ7S` | 单核 Zynq-7000（`ZYNQ7S` 板） | 与 DSP 通过 OCM/邮箱通信、`BootDSP()`、SD 卡日志 | 52 |
| `ZYNQ7035` | ZynqMP（ZU 系列，`ZYNQ7035` 板） | 必须开 `WDT_ENABLE_RTL`（`main.c:113` 有 `#error` 兜底）、无 USB 日志 | 38 |
| `WIN32` | Windows 仿真（`PC_TEST`/`PS_TEST` 自动打开） | `module/simu` 接管 PHY，单机可跑全栈 | 279 |

`WIN32` 出现 279 次，说明**代码里存在大量平台桩分支**——阅读任何 `.c` 时都要先看清 `#ifdef WIN32`，
否则容易误判逻辑走向。

### 1.3 代码规模

| 子系统 | 文件数 | 代码行 | 说明 |
|---|---:|---:|---|
| `nw` 网络层 | 36 | 25 287 | 组网、路由、超帧调度、资源分配 |
| `mac` MAC 层 | 12 | 21 694 | 调度发送、PDU 收发、RLC AM/UM |
| `l1c` 物理层控制 | 20 | 16 426 | PHY 配置、DMA、收发中断处理 |
| `at` AT 命令 | 10 | 7 134 | 配置/查询/测试命令行 |
| `common` 公共库 | 13 | 6 564 | 日志、trace、编解码、链表、环形队列 |
| `memory` 内存管理 | 8 | 5 467 | 系统内存池 + 统计监控 |
| `dbg` 调试诊断 | 12 | 5 195 | 异常、打印任务、SD 日志、调试命令 |
| `simu` 仿真 | 2 | 4 900 | PC 侧 PHY/信道/对端模拟 |
| `os` OS 适配 | 2 | 2 637 | 硬件初始化 + OSAL 封装 |
| `security` 安全 | 6 | 1 668 | 加解密与密钥 |
| **合计** | **121** | **96 972** | |

规模排序很清楚：`nw`(26%) + `mac`(22%) + `l1c`(17%) ≈ 2/3 的代码在协议栈主线上，
其余是支撑设施。新手应从 `os → common → memory` 打基础，再按 `l1c → mac → nw → at` 顺序读。

### 1.4 技术特征速览

| 能力 | 实现位置 | 关键证据 |
|---|---|---|
| TDMA 超帧结构 | `nw/nw_sf_scheduler.c`(6889 行) | 见第 13/14 章 |
| 动态超帧调度 | 宏 `DYN_SF_SCHDL`（52 处） | `nw_task.c:112-114` |
| 动态 SF 分配 | 宏 `DYNAMIC_SF_ALLOC`（26 处） | `psinterface.h` 中 `RX_NW_BANDWIDTH_FI_RX_IND` |
| MFTDMA 资源分配 | `nw/nw_resource_grant_mftdma.c`(610 行) | 见 13/14 章 |
| Beacon 广播 / 同步 | `nw/beacon.c`(1508 行)、`nw/nw_network_timing*.c` | 见第 13 章 |
| 随机接入 + 父节点选择 | `nw/nw_access.c`(2749 行)、`nw/nw_father.c` | 消息 `RX_NW_RANDOM_ACCESS_RESPONSE_RX_IND` |
| Mesh 路由 | `nw/mtc_route.c`、`nw/static_routing.c` | 见第 13 章 |
| 多跳中继 | `mac/rx_mac_task.c` → `RX_TX_DATA_RELAY_MSG` | `psinterface.h` 消息枚举 |
| RLC AM/UM | `mac/mac_rlc_am_rx.c`(3589)、`mac_rlc_um_rx.c`(1421) | 见第 12 章 |
| HARQ | `psinterface.h` 的 `Harq_Slice/Harq_tx_table/Harq_Feedback`；**HARQ 实体在 L1C 侧**，MAC 只做 ARQ/重传调度 | 见第 9/10 章、11.5 节 |
| 跳频 | `nw/hop_pattern.h`(282 行) | 见第 13 章 |
| 抗干扰 / 同频共存 | 宏 `ANTI_INTERFERE`（127 处）→ 自动打开 `COEXIST_OPTI_EN` | `ps_sw_config.h:18-20` |
| AT 命令体系 | `at/`（6470 行） | 见第 15 章 |
| SD 卡日志 + 异常现场 | `dbg/sd_log_manager.c`、`dbg/exception.c` | 见第 6 章 |
| 加解密 | `security/cipher.c` | 见第 16 章 |
| PC 单机仿真 | `simu/simu_common.c`(4609 行) | 见第 17 章 |

### 1.5 统一的代码约定（读代码前必须知道）

1. **类型**：全工程用自建整型别名 `u8/u16/u32/s8/s16/s32/BOOL/ULONG`（`include/data_type_def.h`），
   与 C99 的 `stdint.h` 混用，`printf` 时要注意用 `%lu` 而非 `%u`。
2. **模块标识**：每个 `.c` 顶部 `#undef THIS_MODULE` + `#define THIS_MODULE MODULE_xxx`
   （如 `nw_task.c:31-32`），用于 `trace.h` 的日志过滤与模块级开关。
3. **日志两套**：`plLog(level, ...)`（`common/pl_log.h`，业务首选）与 `Trace_out(...)/trace.h`
   （带模块号与预编译格式，用于高频/嵌入式日志）。详见第 5 章。
4. **跨任务通信统一走 `ps_SendMsg(src, msgId, dst, body, len)`**（`l1c/psinterface.c:33`），
   内部按 `dstId` 选队列，**不要在任务里直接 `osalQueuePost` 到别人的队列**（少数框架代码例外）。
5. **动态内存统一走块池** `osalBlockGetApi(type, len, ...)` / `osalBlockPutApi(...)`（带引用计数），
   禁止裸 `malloc`（`Global_init.c:819` 的 `malloc_tst` 就是用来抓违规 malloc 的钩子）。
6. **文件头注释**是固定模板（Inspur 版权 + 作者/日期/修改历史），并非噪声，**`@Author/@Date`
   能标出代码的原始出处与负责人**，排查历史问题很有用。
7. **注释风格**：`/*! ... */` 是 MISRA-C 规定的文档注释标记，`///<` 是 PC-lint 的成员注释，
   说明这套代码过过静态检查工具链。

---

## 2. 目录结构与分层架构

### 2.1 顶层目录

`son_ps` 是 Xilinx SDK 工程，`module/` 只是**协议栈主体**；完整的编译单元还包含下列同级目录：

| 目录 | 内容 | 与 module 的关系 |
|---|---|---|
| `module/` | 协议栈主体（本文档分析对象） | — |
| `include/` | 全局头：`ps_sw_config.h`(任务/内存配置)、`os_porting.h`(OSAL API)、`Global_SOC.h`/`Global_Reg_Stru.h`(寄存器)、`msg.h`、`ps_func_addr_2_name.h`(地址→符号名，异常回溯用) | **被 module 大量包含**，改配置优先看这里 |
| `src/` | `main.c`(81 KB，启动+任务+统计)、`board_setup.c`、`asm_vectors.S`、链接脚本 `*_lscript.ld` | 启动入口，`module` 的调用者 |
| `app/` | `app_task.c`(142 KB) + `app_task.h` | **APP 层，不在 module 内**；业务数据从这进协议栈 |
| `platform/` | `osal`(ThreadX 适配)、`netxduo`(TCP/IP)、`file/netxduo filex/levelx`、`usbx`、`nvm`、`sbus`、`lz4`、`bsp` | 被 module 依赖的基础设施 |
| `zynq/`、`zynq7000/`、`zynq7035/` | 按芯片型号的板级/BSP 代码（三套并行） | 对应 1.2 的三种构建 |
| `test/`、`case/` | 单元/集成测试与用例 | 参考用法 |
| `project/` | VS 解决方案、构建哈希脚本、覆盖率(TestCoverage/Bullseye) | 工具链 |
| `build_output*/` | 各板型的编译产物 | — |

> 提示：`module/` 不能单独编译，它依赖 `include/` 的配置头与 `platform/` 的 OSAL。
> 改造时若新增模块目录，需要同步改 `.cproject` 的 include 路径与 `src/` 的构建脚本。

### 2.2 module 子目录职责

| 目录 | 层次 | 职责一句话 | 对外主要出口 |
|---|---|---|---|
| `os/` | 底座 | 硬件/PHY 初始化（`Global_init.c`）+ OSAL 与块池封装（`os_porting.c`） | `osalBlockGetApi()`、`isr_sub_frame_proc()`、`fpga_intr_init()` |
| `common/` | 横向 | 日志（`pl_log`）、trace、LZ 编解码、链表、环形队列 | `plLog()`、`Trace_out()`、`codec_*()` |
| `memory/` | 横向 | 系统内存池、二次分配、监控告警 | `sysMemAlloc/Free`、监控钩子 |
| `security/` | 横向 | AES/自研加解密、密钥管理 | `cipher_init()`、加解密 API |
| `dbg/` | 横向 | 异常现场、print 任务、SD 日志、调试命令、射频抓数 | `printTaskEntry()`、`ExceptionHandler` |
| `simu/` | 横向 | PC 仿真：假 PHY + 消息旁路 | `SimuTaskEntry()` |
| `at/` | 顶 | AT 命令解析与执行（配置/查询/测试） | `at_commandInit()`、`AT_CmdCtrlTaskEntry()` |
| `nw/` | 协议栈-3 | 组网接入、同步定时、拓扑路由、超帧调度、带宽/资源分配 | `nwTaskEntry()`、`nw_init()` |
| `mac/` | 协议栈-2 | MAC 调度与 PDU 收发、RLC AM/UM、HARQ 反馈 | `txMacTaskEntry()`、`rxMacTaskEntry()` |
| `l1c/` | 协议栈-1 | PHY 控制、DMA、子帧/PDSCH 中断处理、PHY↔PS 接口 | `l1cTaskEntry()`、`l1cRxTaskEntry()`、`ps_SendMsg()` |

### 2.3 分层数据通路

```
        ┌──────────────────────────────────────────────────────────────┐
  业务  │ 以太网(xEmac) / USB CDC / AT 数据注入        app/app_task.c   │
        └───────────────────────────┬──────────────────────────────────┘
                                    │ APP_TX_DATA_SDU_SEND_REQ
        ┌───────────────────────────▼──────────────────────────────────┐
   NW   │ nw_task / beacon / access / sf_scheduler / resource_grant     │
        │ 决定"这个超帧里谁在哪个时隙发多少数据"                        │
        └───────────────────────────┬──────────────────────────────────┘
                                    │ TX_NW_DATA_BYTE_DEMAND_REQ / TX_NW_SF_REQ
        ┌───────────────────────────▼──────────────────────────────────┐
  MAC   │ tx_mac_task(调度/组包)  tx_mac_data_task(大数据搬运)          │
        │ rx_mac_task(解包)       mac_rlc_am/um_rx(重组/ARQ)            │
        └───────────────────────────┬──────────────────────────────────┘
                                    │ L1C_TX_SF_TX_IND / L1C_RX_SF_RX_IND
        ┌───────────────────────────▼──────────────────────────────────┐
  L1C   │ l1c_phyctrl / l1c_txctrl / l1crx_task / l1drv                │
        │ 把 PDU 写进 DMA 描述符 → 触发 PL；从中断取回解调结果          │
        └───────────────────────────┬──────────────────────────────────┘
                                    │ 寄存器 / DMA / 中断
        ┌───────────────────────────▼──────────────────────────────────┐
  PL/DSP│ FPGA PHY（不在本仓库；PS 侧通过 TLV 下发配置，见 1.1）        │
        └──────────────────────────────────────────────────────────────┘

  横向：common(日志/trace/codec)  memory(池)  dbg(异常/打印/SD)  security(加密)  simu(PC 假 PHY)
```

### 2.4 层间接口一览

| 接口 | 方向 | 定义位置 | 形态 |
|---|---|---|---|
| `ps_SendMsg()` | 任意 → 任意任务 | `module/l1c/src/psinterface.c:33` | 消息队列 |
| `module_messages` 枚举 | — | `module/l1c/inc/psinterface.h:30-186` | 全部 msgId 的唯一权威定义 |
| `*_MSG_S` 结构体族（57 个） | — | `module/l1c/inc/psinterface.h:200-1215` | 消息体 |
| `l1_interface.h` | MAC → L1C | `module/l1c/inc/l1_interface.h`(601 行) | 同步 API |
| `interfacebase.h` | PHY 抽象基类 | `module/l1c/inc/interfacebase.h` | 函数指针表 |
| `mac_common.h` | NW ↔ MAC | `module/mac/inc/mac_common.h`(679 行) | 结构体 + API |
| `nw_access.h` | APP/MAC → NW | `module/nw/inc/nw_access.h`(527 行) | API |
| `os_porting.h` | 全栈 → OS | `include/os_porting.h` | `osal*` 封装 |
| `ps_sw_config.h` | 全栈 → 配置 | `include/ps_sw_config.h` | 任务/池/宏 |

### 2.5 编译开关矩阵（改功能前先确认这几组宏）

| 宏 | 默认 | 打开后的影响 | 慎改点 |
|---|---|---|---|
| `ZYNQ7S` / `ZYNQ7035` / `ZYNQ7035`+`WDT_ENABLE_RTL` | 由板型决定 | 决定 BSP、DSP 启动方式、SD 日志 | 三者互斥，`main.c:113` 有强制检查 |
| `WIN32` | 否 | 全栈仿真，PHY 由 `simu` 替代 | 大量 `#ifndef WIN32` 分支被跳过 |
| `MULTI_SIZE_BLOCK` | **关**（`include/os_porting.h:27` 被注释） | 打开后 SDU/LOG/MSG 变成多尺寸分级池 | 直接改变内存占用（`ps_sw_config.h:160-182`）；当前每类只有一个尺寸 |
| `DYN_SF_SCHDL` | **关**（`module/nw/inc/nw_config.h:22` 被注释） | 动态超帧调度（`nw_scheduler_init`） | **当前未参与编译**，NW 只跑静态调度表 |
| `DYNAMIC_SF_ALLOC` | **开**（`module/nw/inc/nw_config.h:186`、`:191`） | 动态 SF 分配、新增 `RX_NW_BANDWIDTH_FI_RX_IND` | 影响 MAC↔NW 消息集 |
| `ANTI_INTERFERE` | **不在 module 内定义**（来自工程编译选项） | 抗干扰/共存，联动 `COEXIST_OPTI_EN` | 127 处条件分支，改动需整包回归 |
| `SON_SIMU_TEST_ENABLE` | 仅 `WIN32` 自动打开（`module/simu/inc/simu_common.h:17-19`） | 插入 simu 钩子（`ps_SendMsg` 里会旁路消息） | 会**丢弃**被禁用的消息 |
| `LOG_LEVEL_MASK` | 全开 | 全局日志级别过滤 | 量产版通常收紧到 `FATAL+ERR+WARN` |

---

## 3. 启动与初始化流程

### 3.1 冷启动时序

整个启动链跨越 `src/main.c`（不在 module 内）与 `module/os/`，按下列顺序发生：

| 阶段 | 位置 | 动作 |
|---|---|---|
| ① 向量/汇编入口 | `src/asm_vectors.S`、`src/board_setup.c` | 建立异常向量、初始化 board |
| ② `main()` 前置 | `src/main.c:682-706` | `ZYNQ7035` 下做 MMU 映射 `Xil_MemMap` + 域权限修正；`ZYNQ7S` 下清重启状态寄存器；`hardware_setup()`（ZYNQ7S）或 `initBsp()` |
| ③ 启动 DSP | `src/main.c:707-712` | `ZYNQ7S` 且非 JTAG 模式时 `BootDSP()`；`ocm_setRemapValue(0xC)` 重映射 OCM |
| ④ 进内核 | `src/main.c:715` | `osalOsStart()` → ThreadX 开始调度 |
| ⑤ 初始化任务 | `src/main.c:744` `sonInitTaskEntry` | `dmac_init()`、`init_cipher_key()`、WIN32 下 `System_memInit()`、置 `g_sonTaskOn` |
| ⑥ 平台初始化 | `src/main.c:1136` `psSwPlatformFunc`（ThreadX 首个入口，`tx_application_define` 语义） | 建队列/信号量/事件/定时器/块池（见 3.2）；随后 `at_PktQueueInit()`、`fpga_intr_init()`、`cipher_init()`、`MX_FileX_Init()`（非 WIN32） |
| ⑦ 创建业务任务 | `src/main.c:1005` `ps_task_init` | 逐个 `osalTaskCreate`（见 3.3），`at_commandInit()`、`net_init()`、看门狗，最后置 `g_ps_tasks_init_done=TRUE`。**调用时机分平台**：WIN32 在 `psSwPlatformFunc` 末尾直接调（`main.c:1373`）；真机由 NVM 任务在 NVM/FileX 初始化完成后调用（`platform/nvm/src/nvm.c:509`） |
| ⑧ 各任务首次运行 | 各 `*TaskEntry` | 初始化自身模块并进入 `while(1)` 收消息 |
| ⑨ 自动开机 | `src/main.c:2139` `idle_taskEntry` → `son_autoStart()` | 等待 DSP 初始化完成后自动下发 `AT+appL1cStartRequest` |

### 3.2 `psSwPlatformFunc()` 创建的 OS 资源

这是全系统资源的唯一创建点（除 `ps_task_init` 的任务外），也是"内存被谁吃掉"的答案：

| 类别 | 资源 | 规格 | 证据 |
|---|---|---|---|
| 队列 | `txMacQ` `txMacDataQ` `l1cQ` `rxMacQ` `nwQ` `appQ` | 每项 `MSG_HEADER_SIZE`，深度 `MSG_Q_SIZE=512` | `src/main.c:1147-1172` |
| 队列 | `printQ` | 专用池 `TOTAL_BYTE_POOL_PRINTQ`，深度 = 各尺寸日志总量 | `src/main.c:1176-1183` |
| 队列 | `atCmdMsgQ`、`sdcardLogMsgQ`、`simuMsgQ` | AT/SD/仿真专用 | `src/main.c:1310-1330` |
| 信号量 | `nodeInfosBaseSem`(1)、`l1_sem`(0)、`psch_rx_sem`(0)、`topo_sem`(0)、`app_tx_am_data_sem`(1)、`app_tx_um_data_sem`(1)、`tx_mac_buff_sem`(0)、`dspLogTrigger_sem`(0) | 互斥量初值 1、同步量初值 0 | `src/main.c:1196-1235` |
| 互斥/事件 | `bin_logmem_mutex`、`log_output_event`、`eventFlags1ms` | — | `src/main.c:1236-1250` |
| 块池 | `sduPool_1536`(cache line 对齐)、`sduPool_rx_rlc`、`harqPool`、`pduRxPool`、`logBuffPool_384/256/128/64`、`msgBuffPool_320…16`、`dmacNwDataPool_4800/2400/1200/600`、`sdcardLogBlockPool` | 规格来自 `ps_sw_config.h` 的 `TOTAL_BYTE_POOL_*` | `src/main.c:1253-1330` |
| 字节池 | `siDbPool`（L1C 系统信息库，2×2048B） | `TOTAL_BYTE_POOL_4` | `src/main.c:1302` |
| 定时器 | `timer1ms`（仅 `PC_TEST`） | 20 tick 周期，回调 `timer1msProc` | `src/main.c:1336-1345` |
| 平台初始化 | `at_PktQueueInit()`、`fpga_intr_init()`、`usb_deviceDevDriverInit()`、`cipher_init()`、`MX_FileX_Init()`、`printLogToUsbInit()`、`Dma_Init()` | 非 WIN32 分支 | `src/main.c:1352-1390` |

> 关键点：**`psSwPlatformFunc` 里几乎所有池都来自静态数组**（`staticBytePool2_log_384` 等，
> 声明在 `ps_sw_config.h:384-400`），即整个协议栈的内存是**编译期静态划分**的。
> 因此"加大某个池"= 改 `ps_sw_config.h` 的 `TOTAL_BYTE_POOL_*` 宏并确认链接段够大（`ps_lscript.ld`）。

### 3.3 任务创建顺序与优先级

`ps_task_init()` 的创建顺序（不是优先级顺序）：

```
txMacTask(4) → txMacDataTask(12) → l1cTask(2) → l1cRxTask(3) → nwTask(8)
→ rxMacTask(6) → appTask(16) → printTask(28，仅未开 USB/以太网日志时)
→ printLogToUsbTask(28) → logMsgTask(28) → atCmdProcTask(15) → at_commandInit()
→ [SON_SIMU_TEST_ENABLE] simuTask(29) → net_init() → WatchdogInit/Start
```

- 优先级**数值越小越高**，0 保留给 timer（`ps_sw_config.h:129` 注释）。
- **l1cTask(2) 最高**，因为它是时隙驱动者：晚一个 tick 就会错过空口时隙。
- 栈大小同样在 `ps_sw_config.h:255-274` 定义，`RXMAC/TXMAC_DATA/L1C` 都是 30 KB 级，
  因为要处理最大 9600B 的 PDU 与重排序缓冲。

### 3.4 各任务"首次进入"时做什么

任务的初始化不是集中做的，而是**每个任务入口在 `while(1)` 之前自己初始化自己的模块**：

| 任务 | 首入初始化 | 位置 |
|---|---|---|
| `nwTaskEntry` | `nw_init()`、`nw_scheduler_init()`(动态调度)、`nw_node_Infos_base_Init()`，然后**等待其他任务全部就绪** | `module/nw/src/nw_task.c:110-137` |
| `l1cTaskEntry` | PHY 控制初始化、物理层配置下发 | 见第 9/10 章 |
| `l1cRxTaskEntry` | 接收 DMA 环/缓冲准备 | 见第 10 章 |
| `txMacTaskEntry` / `rxMacTaskEntry` | MAC 上下文、HARQ 表、RLC 实体表 | 见第 11/12 章 |
| `appTaskEntry` | 以太网/USB 业务通道、socket | `app/src/app_task.c:2801` |
| `AT_CmdCtrlTaskEntry` | `at_commandInit()` 已在 `ps_task_init` 调用，这里进命令循环 | 见第 15 章 |
| `idle_taskEntry` | CPU 负载统计、`NodeOnlineTable_autoGenerate()`、`son_autoStart()` | `src/main.c:2139` |

**就绪门控**是这套系统一个容易踩坑的设计：`nwTask` 在 `nw_task.c:131-136` 用一个
`while` 轮询 `g_ps_tasks_init_done` 与各任务 `g_*TaskOn` 标志，
**任何一个为 FALSE 就 `osalTaskSleep(1)` 死等**。若某个任务创建失败或卡在自身初始化，
现象是"NW 层完全不工作、日志停在 `nw task` 开始处"，此时应查 `ps_task_init` 里
`osalTaskCreate` 的返回值日志。

### 3.5 自动启动（无人值守）

`idle_taskEntry` 每秒执行一次 `son_autoStart()`（`src/main.c:2080`）：

1. 若 `checkDspInitStatus()` 为假 → 打印 `Waiting for DSP to complete initialization` 并返回；
2. 清状态、`tx_thread_sleep(5)`；
3. `SendATCommand("AT+appL1cStartRequest")` —— **用一条 AT 命令启动整个空口**；
4. `l1cStartRequestSendFlag = 1` 防重复。

也就是说：**AT 命令不只是人机接口，还是内部启动通道**。这点在追踪"谁启动了小区"时非常关键。

### 3.6 看门狗与异常兜底

| 机制 | 位置 | 说明 |
|---|---|---|
| 硬件看门狗 | `src/main.c:837-984` | `WDT_ENABLE_SYS`(PS WDT) / `WDT_ENABLE_RTL`(PL 侧)；JTAG 模式不启动（方便调试） |
| 喂狗 | `timerWdtProc` | 检查 `glWatchDogRebootFlag`，异常重启时留标记 |
| 断言 | `AssertCallback`（`main.c:504`） | `Xil_AssertSetCallback` 注册，打印寄存器现场后决定是否重启 |
| 栈溢出 | `stack_error_print`（`main.c:1407`） | `tx_thread_stack_error_notify` 注册，打印溢出线程的 `stack_start/end/ptr` 并落 flash |
| 异常向量 | `module/dbg/exception.c` | 见第 6 章 |

### 3.7 三种平台的启动差异

| 步骤 | ZYNQ7S | ZYNQ7035 | WIN32 |
|---|---|---|---|
| MMU 映射 | 否 | 是（`Xil_MemMap` + `mmu_fix_domain_to_client`） | 否 |
| DSP 启动 | `BootDSP()` + OCM remap | 否（PL 自管理） | 否（`simu` 替代） |
| 1 ms 心跳来源 | FPGA 子帧中断 `isr_sub_frame_proc` | 同左 | `timer1ms` 软件定时器 |
| 加密初始化 | 跳过（`#if !defined(ZYNQ7S)`） | `cipher_init()` | 不调用 |
| SD 卡日志 | 支持 | 支持 | 不支持 |
| 启动入口 | `osalOsStart()` | 同左 | 同左，但 `ps_task_init()` 直接在 `psSwPlatformFunc` 里调 |

---

## 4. 任务与消息模型

### 4.1 任务 / 队列 / 职责速查表

| 任务 | ID | 优先级 | 队列 | 输入消息来源 | 输出对象 |
|---|---:|---:|---|---|---|
| l1c Task | 1 | 2 | `l1cQ` | APP、NW | PL 寄存器/DMA；`rxMacQ`、`nwQ` |
| l1cRx Task | 2 | 3 | —（信号量驱动 `psch_rx_sem`） | PDSCH 中断 | `rxMacQ` |
| txMac Task | 3 | 4 | `txMacQ` | L1C 发送指示、NW 调度结果 | `l1cQ` |
| rxMac Task | 4 | 6 | `rxMacQ` | L1C 接收指示 | `nwQ`、`txMacQ`(中继)、`appQ` |
| nw Task | 5 | 8 | `nwQ` | MAC、APP、定时器 | `txMacQ`、`l1cQ`、`appQ` |
| txMacData Task | 16 | 12 | `txMacDataQ` | APP 大数据、txMac | `l1cQ` |
| AT Cmd | — | 15 | `atCmdMsgQ` | UART/USB 命令、内部 `SendATCommand` | 各模块（配置类） |
| app Task | 7 | 16 | `appQ` | NW、以太网、AT | `txMacDataQ`/`nwQ` |
| print Task | 8 | 28 | `printQ` | 全栈日志 | USB/SD/串口 |
| idle Task | — | 最低 | — | — | 统计、自动启动 |

### 4.2 消息头

所有跨任务消息共用 16/24 字节头（`include/msg.h:14-32`）：

```c
typedef struct name
{
    u16   dstId;     ///< 目的任务 ID
    u16   srcId;     ///< 源任务 ID
    u16   msgId;     ///< 消息 ID（module_messages）
    u16   length;    ///< 消息体长度
    u32   timestamp; ///< 时间戳（子帧计数，帧对齐用）
#ifdef MSG_HEADER_ADD_FRAMEINFO      // 目标板默认开启（msg.h:11-13）
    frame_head_t stFrameHeader;      // frame/subframe/superframe 三元组
#endif
    u32*  msgBody;   ///< 消息体指针（指向块池内存）
}msg_head_struct_t;
```

两个设计要点：

1. **`msgBody` 是指针不是内联缓冲**：消息体必须来自 `osalBlockGetApi(MSG_BLOCK, ...)`，
   接收方处理完要 `osalBlockPutApi()` 归还，否则块池耗尽（现象：`osalBlockGetApi` 一直返回失败、
   收发逐渐停摆）。
2. **帧信息随消息走**：`stFrameHeader` 让接收方知道这条消息是"哪个超帧/帧/子帧"产生的，
   是断点定位"消息延迟了几个 TTI"的关键字段。

### 4.3 `ps_SendMsg()`：唯一的跨任务发送通道

`module/l1c/src/psinterface.c:33-140`，逻辑分四步：

1. 填充 `msg_head_struct_t`（含 `timestamp = getLogRefTimestamp()`，即子帧计数）；
2. `SON_SIMU_TEST_ENABLE` 时先送一份给 simu 任务，并按仿真规则**丢弃**被禁用的消息；
3. `switch(dst)` 把 `dstId` 映射到具体队列（`APP_TASK_ID→appQ`、`NW_TASK_ID→nwQ`、
   `MAC_RX_TASK_ID→rxMacQ`、`MAC_TX_TASK_ID→txMacQ`、`MAC_TX_DATA_TASK_ID→txMacDataQ`、
   `L1C_TASK_ID→l1cQ`、`AT_CMD_TASK_ID→atCmdMsgQ`、`SIMU_TEST_ID→simuMsgQ`）；
4. `osalQueuePost()` 投递，失败返回错误码。

**这就是全栈的"总线"**：想搞清任意两个模块如何协作，只需搜 `ps_SendMsg(` 的调用点，
按 `msgId` 查 `module_messages` 枚举即可（全工程约 84 处调用，`at` 30、`l1c` 18、`nw` 16、`mac` 15、`simu` 5）。

### 4.4 消息 ID 编码空间

`module_messages`（`module/l1c/inc/psinterface.h:30-186`）用**八进制段**给消息分区，
看首字节就能知道"谁发给谁"，这是这套代码最值得保留的设计：

| 段 | 起点 | 语义 | 例子 |
|---|---|---|---|
| `0x00` | `BEGIN_MESSAGE`/`TIMER_EXPIRY_MSG` | 框架类：定时器到期、1 ms 心跳 | `SUBFRAME_TIMING_HEARTBEAT=0x03` |
| `0x10` | APP 发出 | APP → L1C/MAC/NW 的控制与数据请求 | `APP_L1C_START_REQUEST`、`APP_TX_DATA_SDU_SEND_REQ` |
| `0x20` | NW 发出 | NW → L1C / NW → APP | `NW_L1C_JOIN_IN_NW_SUCC`、`NW_APP_JOIN_IN_NW_SUCC` |
| `0x40` | TX MAC 发出 | 带宽/资源申请与完成上报 | `TX_NW_DATA_BYTE_DEMAND_REQ`、`TX_NW_SF_TX_FINISH` |
| `0x60` | L1C 发出 | 物理层事件上报、RX 数据指示 | `L1C_RX_SF_RX_IND`、`L1C_TX_SF_TX_IND`、`L1C_APP_DSP_STARTED` |
| `0x80` | RX MAC 发出 | 空口报文上送（beacon/RAR/带宽/数据） | `RX_NW_BEACON_RX_IND`、`RX_APP_AM_SDU_RX_IND` |
| `0x100` | NW 定时器 | 入网超时、beacon 监控、父节点决策等 | `NW_BEA_CONF_TIMER_ID` 族 |
| `0x120` | AT 命令 | AT 内部消息与转发 | `AT_CMD_SCFG`、`AT_CMD_SET_FIX_MCS` |
| `0x140` | NVM | 持久化写/拷贝 | `NVM_WRITE_MSG_ID` |

命名规范：`<源>_<目的>_<动作>[_REQ|_IND|_CNF|_RESP]`，例如
`NW_L1C_JOIN_IN_NW_SUCC` = NW 通知 L1C 入网成功；`RX_NW_BANDWIDTH_GRANT_RX_IND` =
RX MAC 收到带宽授权报文并上报 NW。

> 新增消息时**必须**在对应段内追加，不要跨段乱插，否则日志工具的 msgId→名称映射会错乱
> （`include/ps_func_addr_2_name.h` 与 trace 工具依赖编号稳定性）。

### 4.5 定时与心跳：两套时间源

| 时间源 | 平台 | 机制 | 影响 |
|---|---|---|---|
| 硬件子帧中断 | 目标板 | `isr_sub_frame_proc()`（`module/os/os_porting.c:913`）：`sfCnt++`、`l1c_sem_give()`、`cal_log_count()`、取 TTC 快照 | 驱动 l1cTask 的时隙节拍，`getLogRefTimestamp()` 即 `sfCnt` |
| PDSCH 中断 | 目标板 | `isr_pdsch_proc()`：把新的接收缓冲地址写给 FPGA（3 TTI 后生效）、`osalSemPost(&psch_rx_sem)` | 唤醒 l1cRxTask 收数据 |
| 软件 1 ms 定时器 | WIN32 仿真 | `timer1msProc()`（`src/main.c:465`）：`l1c_sem_give()` + `send1msHeartbeatMsg()`（`osalQueueFrontPost` 插到 `nwQ` 队首） | 仿真环境下唯一节拍 |

另有"消息定时器"机制：`TIMER_EXPIRY_MSG` + `NW_*_TIMER_ID`，由 NW 层维护软定时器表，
到期后以消息形式回到 NW 任务——**这样定时器回调不占中断上下文，逻辑可重入**。

### 4.6 同步对象清单

| 对象 | 类型 | 保护对象 | 使用方 |
|---|---|---|---|
| `nodeInfosBaseSem` | 互斥 | 全局节点信息表 `nodeInfosBase` | NW/RX MAC 并发读写拓扑 |
| `l1_sem` | 计数信号量 | 子帧节拍通知 l1cTask | 中断 → 任务 |
| `psch_rx_sem` | 计数信号量 | PDSCH 接收就绪 | 中断 → l1cRxTask |
| `topo_sem` | 计数信号量 | 拓扑更新事件 | 见第 13 章 |
| `tx_mac_buff_sem` | 计数信号量 | 发送缓冲可用 | txMac ↔ l1c |
| `app_tx_am_data_sem`/`app_tx_um_data_sem` | 互斥 | APP 侧 AM/UM 发送串行化 | APP/RLC |
| `bin_logmem_mutex` | ThreadX mutex | 二进制日志内存 | print/log |
| `log_output_event` | 事件标志组 | 日志输出触发 | print task |
| `eventFlags1ms` | 事件标志组 | 1 ms 事件（仿真/统计） | 多处等待 |

### 4.7 两条典型消息流

**(a) 节点入网成功后的通知链**（`module/nw/src/nw_task.c:67-90`）：

```
NW 判定入网成功
  ├─ osalBlockGetApi(MSG_BLOCK, sizeof(NW_L1C_JOIN_IN_NW_SUCC_MSG_S))
  └─ ps_SendMsg(NW_TASK_ID, NW_L1C_JOIN_IN_NW_SUCC, L1C_TASK_ID, body, len)
       └─ L1C 据此开始正常收发
  └─ ps_SendMsg(NW_TASK_ID, NW_APP_JOIN_IN_NW_SUCC, APP_TASK_ID, body, len)
       └─ APP 向上位机报告入网结果
```

**(b) 发送资源的申请-授权闭环**：

```
txMac 有数据要发
  └─ps_SendMsg(TX_NW_DATA_BYTE_DEMAND_REQ) → nw  (携带 dataByte 需求)
       nw 汇总本节点需求 + 邻节点需求 → 调度器算超帧表
       └─ 调度结果经 L1C 下发到 PHY
txMac 发完
  └─ps_SendMsg(TX_NW_DATA_BYTE_TX_FINISH) → nw  (回报实际发送量，供下一轮调度统计)
```

`nw_task.c:170-176` 对这两条消息做了 TRC 级打印，是观测调度收敛过程最方便的断点。

### 4.8 新增一个模块 / 一条消息的操作步骤

1. **加 msgId**：在 `psinterface.h` 的 `module_messages` 对应段末尾追加（保持段语义）；
2. **加消息体**：同文件定义 `<SRC>_<DST>_<ACTION>_MSG_S` 结构体，字段按 2/4 字节对齐，
   避免结构体 padding 在两个编译器（ARM GCC / MSVC）间不一致；
3. **加任务**（若需要）：`ps_sw_config.h` 里加 `TASK_NAME_*`、`*_TASK_ID`、优先级、栈大小，
   `main.c` 的 `ps_task_init` 里 `osalTaskCreate`，`ps_SendMsg` 的 `switch(dst)` 里加分支；
4. **收消息**：在目标任务 `while(1)` 的 `switch(msg.msgId)` 里加 case，
   处理完 `osalBlockPutApi(msg.msgBody, __func__, __LINE__)`；
5. **打日志**：`#define THIS_MODULE MODULE_xxx` 后统一用 `plLog()`，便于按模块过滤。

> 注意第 3 步：`ps_SendMsg` 的 `switch(dst)` 是**硬编码**的队列映射，
> 漏加分支会导致消息静默丢弃（`taskQ` 未初始化）。这是本工程最常见的集成错误之一。
