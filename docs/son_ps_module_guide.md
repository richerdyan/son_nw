# son_ps 协议栈软件工程设计说明书（module/ 详解）

> 适用工程：`D:\SON\SON_Work\Golden\ps_clear_golden_1211`（工程名 `son_ps`）
> 分析对象：`module/` 目录下全部 121 个源文件（96 972 行 C 代码）
> 软件版本：`SW_PLATFORM_VERSION = "3475.2025-11-14"`（`module/common/inc/version.h:10`）
> 文档定位：面向接手/维护/二次开发的工程师，说明"这套协议栈由哪些部分组成、如何启动、如何运转、改哪里"。

---

## 目录

- [1. 工程概览](#1-工程概览)
- [2. 目录结构与分层架构](#2-目录结构与分层架构)
- [3. 启动与初始化流程](#3-启动与初始化流程)
- [4. 任务与消息模型](#4-任务与消息模型)
- [5. 公共基础组件（module/common）](#5-公共基础组件modulecommon)
- [6. 调试与诊断子系统（module/dbg）](#6-调试与诊断子系统moduledbg)
- [7. 内存管理（module/memory）](#7-内存管理modulememory)
- [8. OS 适配层与硬件初始化（module/os）](#8-os-适配层与硬件初始化moduleos)
- [9. L1C 物理层控制与驱动（module/l1c：phyctrl/sysctrl/l1drv/testphy）](#9-l1c-物理层控制与驱动modulel1cphyctrlsysctrll1drvtestphy)
- [10. L1C 收发链路与接口（module/l1c：txctrl/rx_task/l1_interface/psinterface）](#10-l1c-收发链路与接口modulel1ctxctrlrxtaskl1interfacepsinterface)
- [11. MAC 发送路径与调度（module/mac：tx_mac_task / tx_mac_data_task）](#11-mac-发送路径与调度modulemactxmactask-txmacdatatask)
- [12. MAC 接收路径与 RLC 实体（module/mac：rx_mac_task / mac_rlc_* / mac_common）](#12-mac-接收路径与-rlc-实体modulemacrxmactask-macrlc-maccommon)
- [13. 网络层：接入、同步、拓扑与路由（module/nw）](#13-网络层接入同步拓扑与路由modulenw)
- [14. 网络层：超帧调度与资源分配（module/nw）](#14-网络层超帧调度与资源分配modulenw)
- [15. AT 命令子系统（module/at）](#15-at-命令子系统moduleat)
- [16. 安全与加密（module/security）](#16-安全与加密modulesecurity)
- [17. 仿真与单机调试（module/simu）](#17-仿真与单机调试modulesimu)
- [18. 术语表、阅读路线与维护指南](#18-术语表阅读路线与维护指南)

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


---

## 5. 公共基础组件（module/common）

### 5.1 职责与定位

`module/common` 是 PS 协议栈（Cortex-R5）的"基础件层"：不含协议业务，只被 l1c/mac/nw/app/dbg 横向复用，四类横切问题——文本日志（`pl_log`）、带模块号与二进制流能力的 trace（`trace.h`/`Trace_Msg`）、MAC 头部的位级编解码（`codec`）、容器（`list`、`ring_queue`）。它不拥有任何任务与队列，唯一例外是日志开关控制任务 `trace_control_Task`（优先级 15、栈 4096），首次收到 AT 命令时才创建（`module/common/src/pl_log.c:1350-1370`、`module/at/src/at_cmd_handlers.c:2822`）。

### 5.2 文件清单

| 文件 | 行数 | 作用 |
|---|---|---|
| `inc/pl_log.h` | 274 | 日志等级、模块号、`plLog`/`log_hash` 宏、`PrintInfo(New)`、日志消息头 |
| `src/pl_log.c` | 1379 | `pl_Log`/`log_hash_proc`、日志块申请与 postMessage、AT 日志开关任务 |
| `inc/trace.h` | 710 | trace 帧格式、共享内存/乒乓缓冲地址宏、`move_dsp_log`/`move_binary_log` 等头内内联函数 |
| `src/Trace_Msg.c` | 1822 | 层间消息 trace：`Trace_out` 分发 + 约 70 个 `Trace_XXX` 字段打印函数 |
| `src/trace_pre_done.c` | 336 | 日志缓冲"预置"：`ps_log_buffer`、乒乓切换、`write/read_ps_logfrombuff`、`scan_trace` |
| `inc/codec.h` | 70 | 位级编解码上下文与 API |
| `src/codec.c` | 705 | 32bit 移位寄存器打包/解包（连续内存 + 分段内存两套） |
| `inc/list.h` | 721 | Linux 内核风格双向链表（GPL-2.0 原文移植） |
| `inc/ring_queue.h` | 177 | 环形队列结构与 API，head/tail 映射到 DSP 共享寄存器 |
| `src/ring_queue.c` | 316 | 队列入队/出队/批量操作实现 |
| `inc/sys_common.h` | 30 | `timer` 结构与 `MAX_NODE_NUM`/路由路径数等网络规模宏 |
| `inc/Trace_Msg.h` | 12 | `Trace_out`/`layerMsgFilterByPass` 声明 |
| `inc/version.h` | 12 | `SW_PLATFORM_VERSION "3475.2025-11-14"` |

### 5.3 关键数据结构

日志体系的核心是"等级 + 模块号"两维过滤：

| 项 | 取值 | 出处 |
|---|---|---|
| 日志等级 | `LOGOFF=0, FATAL=1, ERR=2, WARN=3, INF=4, DBG=5, TRC=6` | `module/common/inc/pl_log.h:33-42` |
| 模块号 `SON_MODULE_E` | 1..24（`MODULE_TXMAC=1, L1C=2, L1CRX=3, RXMAC=4, NW=5, ROUTE=6, TOPO=7, MC=8, APP=9, PRINT=10, DSP_HL/UL/DL/CS/MEA=11..15, L1C_WSTRACE=16, MAILBOX=17, TIMER=18, CODEC=19, MEMORY=20, SIMU=21, TRACE=22, DBG=23, AT=24`），`MODULE_MAX=25` | `pl_log.h:46-80` |
| 逐模块门限 | `unsigned char logModuleCfg[MODULE_MAX]`，初值全 `INF` | `src/pl_log.c:24,80-85` |
| 编译期总开关 | `LOG_LEVEL_MASK = Σ BIT_MASK_GEN(FATAL..TRC)`（六档全开） | `include/ps_sw_config.h:55-59,123` |
| 日志消息头 | `ps_print_head_t{frame_head_t stFrameHdr(4B); u8 level; u8 moduleId; u16 usMsgCount; u32 timestamp}` | `inc/trace.h:657-666` |
| hash 载荷 | `PrintInfoNew{u32 hashId; u8 str_count; u8 actual_count; u8 arg_count; u8 rsv}` + 参数区 + 尾部字符串长度表 | `pl_log.h:252-259`；序列化 `src/pl_log.c:926-938` |
| trace 头 | `trace_head_t{u8 delimit[4]='abcd'; strem_type:3; trace_src:5; u16 super_frame; u32 counter}` | `inc/trace.h:28,51-58` |
| DSP 定长元素 | `traceHeader_t{u16 superfn; u16 fn; u8 sfn; u8 mod; u8 level; u8 dataLen}`，`DSP_TRACE_ELEMENT_SIZE=80` | `inc/trace.h:646-654,621` |
| TLV/帧头 | `trace_tlv_t{u16 tag; u16 length; u8 data[0]}`、`trace_frame_head_t{u32 magicNum; u16 length; u16 frameSeqNum}`，magic `0x5a5a5a5a` | `inc/trace.h:675-687`；`module/dbg/src/print_task.c:892` |

编解码与容器结构更简单：`tCodec_Context{u32 shiftRegister; u32 shiftRegisterLength; u8 *pCodecBufferStart/*Buffer/*End; u32 result}`（`inc/codec.h:20-28`）是"32 位滑动窗口 + 读写游标"；`tCodec_segMem_Context` 把同样状态挂到 `tData_Unit`（`{pDataSeg/pNext/length}`，`module/memory/inc/sysmem.h:196-203`）链表上，用于跨块读写（`codec.h:30-39`）。`struct list_head{next,prev}` 是纯双链表节点（`inc/list.h:14-16`），靠 `container_of`（`module/os/os_porting.h:101`）反推宿主；`ring_queue_t{buffer,element_size,capacity,buffer_size}` 刻意不含 head/tail（`inc/ring_queue.h:19-26`），因为这两个游标存放在 DSP 共享地址而非本地内存。

### 5.4 关键函数与调用关系

**日志两入口**：`plLog(level, fmt, ...)` 展开为 `pl_Log(__func__, __LINE__, level, THIS_LOG_MODULE, fmt, …)`（`pl_log.h:184`）；`THIS_LOG_MODULE` 默认 `MODULE_DBG`，各 `.c` 用 `#undef/#define THIS_MODULE` 覆盖（`codec.c:10-11`、`Trace_Msg.c:7-8`、`psinterface.c:16-17`）。`log_hash(level,hashId,paraCount,fmtParaCnt,hashCode,fmt,...)` 进入 `log_hash_proc`，把格式化参数**序列化**而非渲染成文本（`pl_log.h:186-195`、`src/pl_log.c:654-960`）。全工程 `plLog` 调用 2145 处（common 561、nw 494、l1c 448、mac 350…），`log_hash` 实调 0 处——hash 通道属"已实现未启用"。

**trace 侧**：`Trace_out(src,msgID,dst,msgBodyPtr)` 是唯一分发器，先打印任务/消息名，再 `switch(msgID)` 调具体字段打印函数（`src/Trace_Msg.c:1464-1612,1615-…`）；由消息发送原语 `ps_SendMsg` 挂钩（`module/l1c/src/psinterface.c:42,146,149`），并用 `layerMsgFilterByPass` 做白名单/开关过滤（`Trace_Msg.c:16-34`）。`trace.h` 内 `move_dsp_log`/`move_binary_log`/`binary_trace_write`/`add_trace_head` 均为 `static __INLINE__` 头内实现（`trace.h:170-266,419-493`）。

**codec**：编码 `codec_ContexInit → PutBits/PutLongBits → FlushBuffer → getDataSize`，解码 `codec_ContexInit → GetBits/GetLongBits → getDataSize`。调用者全在 MAC：SDU 头打包/解包（`module/mac/src/mac_common.c:637-669,815-847`）、ARQ 反馈/丢弃/复位（`mac_common.c:867-1007`）、上下行 MAC PDU 复用/解复用（`mac_common.c:1085-1144,1238-1265,1292-1367`）；`codec_segMem_*` 供零拷贝链表路径（`mac_common.c:2120-2203,2278+`）。

**容器**：`list.h` 提供 `INIT_LIST_HEAD/LIST_HEAD/list_add(_tail)/list_del(_init)/list_move(_tail)/list_replace/list_splice` 与全套遍历宏（`inc/list.h:33-409,419-700`），使用者是 MAC 的 AM/UM 重组池（`mac_common.c:3177,3193`）与 osal 内存统计链（`os_porting.h:368,374`）。`ring_queue` 提供 `rq_create/enqueue/dequeue/peek/is_empty/is_full/size/capacity/clear/bulk_dequeue(_ext)/bulk_enqueue`（`ring_queue.h:105-173`），唯一使用者是 `print_task.c` 的 DSP 日志队列（`print_task.c:42,693,650`）。

### 5.5 核心流程

**A. `plLog` 文本日志**：三道过滤——开关 `trace_getModuleLogStopFlag(MODULE_PS_PRINT_BIT)`（`:228`，AT 置位）→ 模块门限 `level > logModuleCfg[logSrc]`（`:233`）→ 位图 `!(BIT_MASK_GEN(level) & LOG_LEVEL_MASK)`（`:237`）；日志池未建时退化为 `printf`（`:241-265`）。之后取 `LOG_BLOCK` 多尺寸池块（`:335-356`；余量低于 200 块即丢弃，`:87-96`），`trace_port==IP_PORT` 时写 `ps_print_head_t`（帧/子帧/超帧/level/moduleId/timestamp/序号）+ 正文，否则裸文本（`:358-399`）；最后 `postMessage` 入 `printQ`，队列满则还池（`:116-174`）。

**B. hash 日志**：同一套过滤与取块，只写 `PrintInfoNew` + 参数区 + 尾部字符串长度表（`:734-938`），宿主机用 `hashId` 查 `auto_generated_log_formats.h` 表还原文本（`print_task.c:196-360`）。本版 `log_format_count=1`（`module/dbg/src/log_format_map.c:11`），即该通道未真正启用；生成工具 `log_format_parser.c` 仅见于生成文件注释，源码未随工程提供。这就是"预编译格式化"：设备端只发 `hashId` + 参数，省掉 `vsnprintf` 与格式串常量。

**C. 层间消息 trace**：`ps_SendMsg` 在 `osalQueuePost` 之前，若 `layerMsgFilterByPass(msgID)==FALSE` 则 `osalBlockAddRef(msgBody)` 后把整个 `msg_head_struct_t` 投到 `logMsgQ`，否则同步走 `Trace_out`（`psinterface.c:130-153`）。`logMsgTaskEntry` 拼 `trace_frame_head_t + trace_tlv_t(tag=TRACE_TYPE_PS_LAYER) + msg 头 + body`，满帧或超 30 tick 即发（`print_task.c:857-1009`）。

**D. DSP 日志**：DSP 往 `0xFFFE0000` 写 80B 定长元素（`trace.h:79-87,621-654`）；PS 用 `rq_create(&gstDspTraceRQ,80,...)` 把这 32KB 区当环形队列（`print_task.c:684-697`），`log_getDspTrace` 用 `rq_bulk_dequeue_ext` 按 `dataLen` 批量搬运（`print_task.c:632-682`、`ring_queue.c:231-263`）。`bin_mem`/`move_binary_log` 是并行的二进制通道（`trace_pre_done.c:30`、`trace.h:495-587`）。

**E. 输出目的地**：`printQ` 消费者随构建形态不同——Windows 仿真 `printf` 并可落文件（`print_task.c:130-158`）；目标板 `TARGET_LOG` 走 `uartSend`（`:104-108`）；ETH 走 `net_sendPrintLogDataToAp`（`:904,970`）；USB CDC 由独立任务 `printLogToUsbTaskEntry → usbx_sendLogTohost`（`:771-800`，仅 `!ZYNQ7035`）；SD 卡走 `sdcard_log_proc(LOG_TYPE_PS_PRINT/PS_LAYER/DSP,…)` 并按 `SD_LOG_COMPRESS_EN` 做 LZ4 压缩（`module/dbg/inc/sd_log_manager.h:9,16-19`、`sd_log_manager.c:953-1000`）。三路日志启停由 AT `logpendctrl=moduleBitMap,cmdBitMap` 控制（`at_cmd_handlers.c:2807-2828`、`at_cmd_list.h:36`），位图语义见 `pl_log.h:125-157`。

### 5.6 关键全局变量与宏开关

| 名称 | 值/位置 | 说明 |
|---|---|---|
| `TRACE_TO_ETH_NEW` | 默认定义 `pl_log.h:9-11` | 选新帧头 `ps_print_head_t`+TLV 通道；未定义则回旧 `trace_head_t` 文本通道 |
| `NEW_HASH_FORMAT` | `pl_log.h:21` | 选 `PrintInfoNew` 紧凑参数格式（当前生效），否则 `PrintInfo+ArgInfo` |
| `PRINT_Q_SHORT_MSG_EN` | 注释掉 `pl_log.h:24-29` | 仅配合 `PS_HASH_PRINT_TO_ETH`；打开后 `printQ` 元素变为 `print_msg_head_struct_t` 指针 |
| `PS_HASH_PRINT_TO_UART/ETH` | 均注释 `pl_log.h:15-18` | 打开后 `plLog` 直接 return（`:223-226`），全走 hash 通道 |
| `LOG_LEVEL_MASK` | 六档全开 `ps_sw_config.h:58` | 编译期裁剪日志等级 |
| `MAX_LOG_SIZE` | `512+LOG_PRINT_HEADER(36)=548` `ps_sw_config.h:212-215` | 单条日志上限，另有 `LOG_SIZE_384/256/128/64` 分级池块长 |
| `MULTI_LOG`/`MAX_LOG_NUM` | `2` / `256*1024`（Zynq） | 日志池倍率与块数（`ps_sw_config.h:170-178,253`） |
| `logModuleCfg[]`/`dspLogModuleCfg[]` | `pl_log.c:24-25` | 运行期逐模块门限（未见 AT 写入口，恒为 INF） |
| `gst_psPrintLogStatus` 等三个 `moduleLogStatus_t` | `pl_log.c:974-976` | PS print/PS layer/DSP 三路 `log_stop_flag`+`periodic_reportFlag` |
| `gulModuleStopBitMap_useOnce` 等 | `pl_log.c:977-985` | 停机时"等日志排空再置 000"的状态位 |
| `g_codecGetFailure` | `codec.c:15` | 解码越界标志，`rx_mac_task.c:116-121` 读取并清零 |
| `ps_log_buffer`/`bin_mem` | `trace_pre_done.c:28,30` | 旧 PS/DSP 日志共享缓冲基址 |
| `trace_port` | `module/nw/src/nw_access.c:96-98,1610-1613` | 1=ETH 端口，0=其它；由 NV `nodeConfigInfo.trace_port` 决定，AT `traceport` 可改 |

### 5.7 对外接口（向上/向下/横向）

| 方向 | 接口 |
|---|---|
| 向上（供各业务模块） | `plLog`、`log_hash`、`codec_ContexInit/PutBits/PutLongBits/GetBits/GetLongBits/SkipLongBits/FlushBuffer/getDataSize`、`codec_segMem_*`、`Trace_out`、`list_*`/`rq_*`、`trace_control_init/trace_cmdPorc` |
| 向下（依赖） | `osalBlockGetApi/PutApi`（`LOG_BLOCK` 多尺寸池，`module/os/os_porting.c:510-548`）、`osalQueuePost/FrontSend`、`osalTaskCreate`、`getLogRefTimestamp()`、`get_l1c_sfn/sf/superframe`、`printf/uartSend/xil_printf` |
| 横向 | AT（`logpendctrl`/`traceport`）、NV（`nv_getLayerMsgLogSwitch`/`nv_getSdLogCtrlBitMap`）、dbg print task（消费 `printQ`/`logMsgQ`/`gstDspTraceRQ`）、MAC、L1C |

### 5.8 阅读要点与代码陷阱

1. **codec 不是压缩算法**。它是纯位流打包器：把 6/10/16 比特字段按 MSB-first 填进 32 位 `shiftRegister`，满 8 位才落一字节（`codec.c:73-96,257-280`）。LZ4 只用于 SD 日志（`module/dbg/src/sd_log_manager.c:904-930`），与 common 无关。
2. **越界不中止、位流无自描述**。`codec_GetShortBits` 越过 `pCodecBufferEnd` 后只置标志并 `UA1_ERROR`，仍继续 `*pCodecBuffer++`（`codec.c:81-88`）；`PutShortBits` 边界判断用 `>`（`:272`），允许写到 `End` 位置。收发必须共享字段顺序与位宽（`mac_common.c:639-666` 与 `:817-845` 严格镜像），`FlushBuffer` 不写长度。
3. **hash 日志的参数上限**：`MAX_PARA_COUNT=8`、`STR_MAX_SIZE=128`、`MAX_STR_PARA_LEN=251`，超出静默截断（`pl_log.h:216-217`、`pl_log.c:831-836`）；`aucParaStrLen[16]` 无边界检查（`pl_log.c:663,849`），`paraCount>16` 会踩栈。
4. **下标不一致**：`logModuleCfg[]` 用 1..24 直接索引（`pl_log.c:233`），`moduleId[]` 用 `logSrc-1`（`:254`、`print_task.c:119`）；且 `moduleId[]` 24 项、`logModuleCfg[]` 25 项，传 `MODULE_MAX` 会双越界。
5. **`PRINT_Q_SHORT_MSG_EN` 打开会使 `printQ` 元素语义不一致**：普通路径投 `msg_head_struct_t`（`:150`），短消息路径投原始块指针（`:184-191`），而消费端按 `msg_head_struct_t` 解析（`print_task.c:730-732`），故该宏必须保持关闭。
6. **`ring_queue` 的 head/tail 不在本地内存**：映射到 `*(volatile u32*)0xFFFE0000`、`+4`（`ring_queue.h:47-55`），`rq_create` 会往该 MMIO 写 0（`ring_queue.c:21-25`）；`rq_enqueue_ext` 用影子游标 `_TMP`，每 12 次才同步一次（`ring_queue.c:54-83`），只适合单生产者批量写。`rq_bulk_dequeue_ext` 以 `((traceHeader_t*)elem)->dataLen` 决定拷贝长度（`ring_queue.c:253`），隐含"元素布局必须是 `traceHeader_t` 且 `dataLen` 有效"；WIN32 下该路径不初始化（`print_task.c:686-696`），无法在仿真验证。
7. **`list.h` 是内核原文，无锁、无 DEBUG_LIST**：`list_del` 把 entry 自环（`list.h:108-113`），因此 `list_empty(entry)` 反而为真，但不是 poison 值；`list_empty_careful` 只做 `next==head && prev==head` 检查（`:239-243`），并不真正防并发。链表保护靠外部 osal mutex（如 `mac_common.c:3177`），不要假设 API 可重入。
8. **`trace_pre_done.c` 大部分是死代码**：`ps_log_buffer`/`pingpong_buff_select`/`write_ps_log2buff`/`read_ps_logfrombuff`/`read_log2ippack`/`scan_trace` 在工程内无调用者（DSP 日志已改走 `ring_queue`）；且 `dsp_trace_output` 里 `u8 length = 0;` 从未赋值，`head->len` 恒 0、`w_off += length` 永不前进（`trace_pre_done.c:66-99`），一旦启用会立刻互相覆盖。
9. **`trace.h` 是"头文件里写实现"**：大量 `static __INLINE__` 函数与 `static u8 bal/dsp_count/bin_count`（`trace.h:167-168,589`）在每个包含它的 `.c` 中各生成一份，静态计数彼此独立；`PRINT(...)` 是空宏（`pl_log.h:180`），代码里的 `PRINT` 一律无输出。开关"最终一致"：`trace_getModuleLogStopFlag` 无锁读三标志（`pl_log.c:1093-1111`），切换瞬间可能多/少打数条。


---

## 6. 调试与诊断子系统（module/dbg）

### 6.1 职责与定位

dbg 是"出事以后还能说话"的一层，承担四类互不耦合的功能：

| 功能 | 落点 | 数据去向 |
|---|---|---|
| CPU/PHY 异常现场保存与回放 | `exception.c` | QSPI NOR flash 专用分区，下次启动 dump |
| 运行日志格式化与三路输出 | `print_task.c` | 串口文本 / USB CDC / Ethernet 到 PC 工具 / SD 卡 |
| SD 卡日志文件系统（含压缩、轮转、导出） | `sd_log_manager.c` | SD 卡 `sdcard_log_N_file` |
| PC 工具命令通道与射频抓数 | `cmd_handler.c`、`rf_data_capture.c` | 以太网命令包 / PL dump 控制器 |

定位上是"旁路系统"：日志写入失败只计数丢包（`gul_sdLogDiscardCount`，`sd_log_manager.c:1155`），不阻塞业务；异常路径则"只写不返"，落完 flash 直接 `SoftwareReset()`（`exception.c:663-671`）。日志侧三个辅助任务（printTask 28/4096、logMsgTask 28/8192、sdcard_log_thread 28/4096，`ps_sw_config.h:142-145,265-267`、`sd_log_manager.c:1213`）全低于业务任务，天然让路。

### 6.2 文件清单

| 文件 | 行数量级 | 作用 |
|---|---|---|
| `dbg/inc/exception.h` | 214 | 异常类型/寄存器现场/栈与 pending log 结构、flash 接口原型 |
| `dbg/src/exception.c` | 1438 | 向量入口、寄存器与 MPU/CP15 保存、栈回溯、flash 读写、PHY 异常轮询 |
| `dbg/inc/print_task.h` `dbg/src/print_task.c` | 45 / 1010 | printQ 消费、USB/以太网/SD 多路分发、哈希格式还原 `print_from_info` |
| `dbg/inc/sd_log_manager.h` `dbg/src/sd_log_manager.c` | 83 / 1530 | SD 日志文件组织、事务头、LZ4 压缩、导出与排序 |
| `dbg/inc/cmd_handler.h` `dbg/src/cmd_handler.c` | 45 / 667 | 以太网命令/数据包协议、PC 工具命令解析、flash 读写与 rfdump |
| `dbg/inc/rf_data_capture.h` `dbg/src/rf_data_capture.c` | 26 / 85 | PL dump 控制器驱动、按 subframe 触发抓 IQ 数据 |
| `dbg/inc/auto_generated_log_formats.h` | 38 | 自动生成的格式表类型与 `FORMAT_ID_*` 枚举 |
| `dbg/src/log_format_map.c` | 14 | 自动生成的哈希→格式串映射（当前仅 1 条） |

注意：`cmd_handler` 名字易误解——它不是串口命令行，而是 Xilinx FSBL 风格的网口调试协议（见 6.4）；真正的人机命令行在 `module/at`（`AT_Handle_DUMPE`、`AT_Handle_exportSdLog`）里。

### 6.3 关键数据结构

| 结构 | 关键字段 | 用途 |
|---|---|---|
| `ExceptionRegisters`（`exception.h:47`） | r0~r12、svc_sp、lr、pc、cpsr | 异常瞬间通用寄存器 |
| `cpuExceptionInfo`（`:84`） | regs、dfsr/ifsr/dfar/ifar、mpu_regions[16]、mpu_fault_* | 故障地址与 MPU 区域归因 |
| `ExceptionInfo`（`:141`） | stHeader、type、totalCnt、timestamp、cpuInfo、stackInfo(512B 栈窗 ∪ 溢出信息)、stFunCallTrace、stPsPendingLog | 一次 PS 异常的全部现场 |
| `pending_log_info_t`（`:132`） | 最多 4 条 × 96B | 崩溃前"最后几条日志" |
| `fun_call_trace_t`（`:110`） | 32 级 lr_ptr | 精简 backtrace |
| `flash_PHY_exceptionInfo`（`:186`） | 独立 header、PHY_exceptionInfo、stackOverFlowFlag、dsp_pendingLog[1024] | DSP 侧异常 |
| `msg_head_struct_t`（`include/msg.h:21`） | dstId/srcId/msgId/length/timestamp/stFrameHeader/msgBody | printQ 消息头，级别与模块压在 srcId |
| `print_msg_head_struct_t`（`pl_log.h:264`） | moduleId、level、length、timestamp、frame | 以太网日志块头 |
| `msg_sdcard_head_struct_t`（`sd_log_manager.h:30`） | logType、logLength、logPtr | SD 队列元素 |
| `TransactionHeader`（`:38`） | magic、seq_num、data_size、logType、status、crc32 | SD 文件内每条日志事务头 |
| `fileHeader`（`:47`） | seq_start_num、magic、fileIndex、crc32 | SD 日志文件头（用于排序/轮转判定） |
| `XEmac_PktHdr_t`（`cmd_handler.h:19`） | magic、type、op、length、crc | 网口调试包头 |

级别与模块号是同一个 16 位字段拆开的（`pl_log.c:135`）：

```c
msg.srcId = (src | (level << 8));   /* 低 8 位模块，高 8 位级别 */
msg.msgBody = (u32*)data;  msg.length = len;  msg.timestamp = getLogRefTimestamp();
```

### 6.4 关键函数与调用关系

**异常/断言链**

| 入口 | 注册点 | 最终动作 |
|---|---|---|
| Undefined / Prefetch Abort / Data Abort | `register_exceptionCallback()`（`exception.c:1161`）由 `board_setup.c:398` 在 GIC 初始化后调用 | `save_exception_registers(type)` |
| 复位 | `save_exception_registers(EXCEPTION_RESET)` → 写 `g_reset_exception_info`，不在复位瞬间动 flash | 下次启动 `flashLoadExceptionsInfo()`（`exception.c:334`）补写 |
| Xilinx `assert()` | `Xil_AssertSetCallback(AssertCallback)`（`main.c:733`） | `AssertCallback` 手写 fp/lr 回溯 + `plLog` + `SoftwareReset`（`main.c:504-548`） |
| `__stack_chk_fail` / `__chk_fail` | 链接 `--wrap`（`exception.c:787,795`） | 执行 `udf #0` 主动制造未定义指令异常 |
| ThreadX 栈溢出 | `tx_thread_stack_error_notify(stack_error_print)`（`main.c:1391`） | `stack_error_print` → `stack_overflow_saveFlash()`（`main.c:1411`）→ 落 flash |
| DSP/PHY 崩溃 | `idle_taskEntry` 周期调用 `PHY_exceptionCtrl()`（`main.c:2271`） | 读 PL 标志寄存器并落 flash |

**print 侧**：生产者唯一入口 `pl_Log()`/`log_hash_proc()` → `postMessage()` → `printQ`（`pl_log.c:144-150`）；消费者随构建形态切换——`printTaskEntry`（`print_task.c:59`，printf/仿真日志文件）、`log_getPrintTrace`（`:390`，目标板取消息拼帧）、`logMsgTaskEntry`（`:857`，PS 层消息送网口/SD）、`printLogToUsbTaskEntry`（`:771`，USB CDC）。

**SD 侧**：`sdcard_log_proc()`（`sd_log_manager.c:1141`）取块→投递 `sdcardLogMsgQ`；`sdcard_log_thread_entry()`（`:948`）压缩攒批→`sdcard_WriteLogFile()`（`:802`）；`logFile_init()`（`:1049`）恢复写指针并开新文件。

**命令/抓数**：`XEmacPs_HandleRecdCmdPacket()`（`cmd_handler.c:619`）解包 → `CmdRxComplete()`（`:314`）命令分发；`rfdump` 复用 `DataTxComplete()` 分片发送；`rfcap` 调 `CaptureRxDataOnce()`（`rf_data_capture.c:48`）。

### 6.5 核心流程

**（1）CPU 异常现场。** `save_exception_registers()` 用 `g_exception_occurred` 防嵌套（重入直接 `while(1)`，`exception.c:557`），按异常类型选栈与 PC 回退量：Data/Prefetch Abort 取 `&__abort_stack - 64` 且 `pc = lr - 8`，Undefined 取 `&__undef_stack - 64` 且 `pc = lr - 4`，复位特例用 `0xFFFFFFF0 - 64` 并把 `svc_sp` 与 `r0` 互换（`:568-636`）。栈上按 `svc_sp, cpsr, r0..r12, lr` 顺序取 16 个字。随后 `save_system_registers()`（`:93`）读 CP15 的 DFSR/IFSR/DFAR/IFAR，ZYNQ7S 分支再读 DACR/TTBCR/TTBR0/1/VBAR，非 ZYNQ7S 分支遍历 16 个 MPU 区域，并由 `analyze_mpu_fault()`（`:51`）把故障地址映射到区域号/权限。

现场补全三件事：`save_stack()` 拷 `[sp-64, sp+448)` 共 512B（`:368`）；`analyze_current_stack()`（`:418`）优先沿 r11 帧指针在 `tx_thread_stack_start/end` 内走链，失败则退化为"扫描栈内落在栈区间且被更早位置引用的值"启发式；`save_ps_pendingHashLog()`（`:377`）用 `log_getPrintTraceNoPending()` 从 printQ 抽最多 4 条残留日志。最后 `save_exception_to_flash()`（`:174`）**擦写两份**：固定基址一份（游标头，`exception_index` 递增且越界回卷），以及 `base + index*ZYNQ_NOR_SUBSECTOR_SIZE` 一份（历史环），magic 固定 `0x5a5a5a5a`；写完 `print_exception_info()` 走 printf + `plLog(ERR,...)`，再 `SoftwareReset()`。

复位路径避免"刚上电就擦 flash"：`save_exception_registers(EXCEPTION_RESET)` 只置 `g_error_reset_occurred=1`，由启动时 `flashLoadExceptionsInfo()` 调 `save_errorResetInfoToFlash()` 补写（`:313-341`）。dump 侧 `dump_flash_exception_info()`（`:235`）先打最近一条，再按 `exception_index+1` 环形遍历历史，最多 `区域大小/子扇区 - 1` 条。

**（2）PHY（DSP）异常。** PL 在 `0xFFFFFFFC` 写标志：`0x5a5a5a5a` 表示崩溃、`0x5b5b5b5b` 表示栈溢出（`exception.h:27-28`）；现场结构体放在 `LTEUE_DSP_RX_BASE`（ZYNQ7S 约 `0xFFFFF40C`）。`PHY_exceptionCtrl()`（`exception.c:1350`）在 idle 里轮询该寄存器，命中后置 `gulPhyExceptionFlag` 防重复、`save_phy_exception_to_flash()`（`:1271`）写独立分区，再打印 CPU 现场/栈/`taskName`，连续 6 次未复位则强制 `SoftwareReset()`（`:1379`）。

**（3）日志三路复用与分片/整包。** 过滤有两道：入队前 `pl_Log` 查模块停机位、模块级别阈值 `logModuleCfg[logSrc]`、全局 `LOG_LEVEL_MASK`（`pl_log.c:228-238`）；出队后再查一次 `(logSrc < MODULE_MAX) && (BIT_MASK_GEN(lvl) & LOG_LEVEL_MASK)`（`print_task.c:525,586`）。`log_getPrintTrace()` 按 `trace_port` 二选一：`trace_port==1`（IP 口）整包拷贝 `ps_print_head_t` 原始块，`!=1` 才拼 `"[%lu]%s: %s: %s \r\n"` 文本并原地改写 trace_head 的 counter/tick/模块名/级别字段（`:519-536`）。USB 路径是"定长分片"：块池 5120B、块头 4B 存长度，`usbx_sendLogTohost()` 只发头之后的载荷，且延迟一帧释放上一块（`:788-798`）。网口路径是"攒包"：`logMsgTaskEntry` 按 TLV 把多条消息塞进一个 NetX packet，直到塞不下或超过 30 tick 才封帧发送（`:934-978`）。SD 与网口可同时生效（`nv_getSdLogCtrlBitMap()` 位 1 控制 PS_LAYER，`:897,962`）。

**（4）SD 卡日志组织。** 文件名 `sdcard_log_%lu_file`，`LOG_FILE_MAX_COUNT=32` 个文件轮转；每文件上限 = `(分区容量 × 2/3)/32` 并向 4KB 对齐（`sd_log_manager.c:211-219`），超限或 seq 到 `0xFFFFFFFF` 就关文件、`fx_media_flush`、`logWriteIndex=(index+1)%32` 后再开（`:887-900`）。写指针/序号/CRC 持久化在 `logWriteInfo.file`，`logFile_init()` 校验 `crc32` 与 magic `0xdeadbeef`，坏则归零重建（`:1095-1103`）。文件首部 `fileHeader` 记 `seq_start_num`，导出时靠它排序并识别上一圈的历史文件（`sortFileHeaders` `:116`、`isHistoryFile` `:633`）。

**（5）SD 写入链路与性能。** `sdcard_log_proc()` 从 2000 块的池里取 2048B 块拷贝后投队列，队列满/池空只计数丢弃（`:1151-1177`）；线程侧先 LZ4 压缩（`my_lz4_compress`，`:913`），按 logType 把"2 字节长度 + 压缩块"拼进 8KB 缓冲，过半（>4KB）才落盘一次（`:976-990`），空闲超时才 flush 残包（`:1018-1030`）。事务头 magic 用 `0x55AA55AA` 表示压缩、`0xdeadbeef` 表示未压缩；`status` 直接置 1 而不回填，是因为回填要 `fx_file_seek`，实测会显著抬高 CPU 占用（`:821-870` 的注释与 `#if 0`）。落盘后每累计 8192B 才 `fx_media_flush`（`:878`），摊薄 SD 写放大。

**（6）命令与抓数。** `CmdRxComplete()` 先 `setcommand()` 拷贝整包到 64B 静态缓冲，再用 `':'` 分隔的游标（`nextcommand()`/`checkcommand()`/`getcommand2ul()`，`:256-301`）做**顺序 if 链**分发：`reboot`、`getreg:0xADDR:0x..`（限 0x9000_0000~0xA000_0000、0xE000_0000~0xE02F_FFFF、0xF800_0000~0xF8FF_FFFF 三窗口）、`getvar:version|product|serialno|0xADDR`、`setfls`、`readfls`（QSPI 读入 malloc 缓冲后回 OKAY）、`shakehand`。`rfdump` 把 `ADDR_DUMPDATA_START` 当发送源，走 `RXCMD→TXDATA_PRE→TXDATA` 状态机分片（每片 ≤1500-头长），靠对端 ack 驱动下一片（`:543-604`）。`rfcap:subf:subfNum` 先按 subframe 写 TPU 触发寄存器，再配 DMA 起止地址（`ADDR_DUMPDATA_START`，长度 `30720×2×4×subfNum`），最后置 `TO_DDR_TRIGGER_MODE|TO_DDR_2ANT|TO_DDR_SOURCE|TO_DDR_EN|TO_DDR_DMA_EN` 启动，`PollCaptureRxDataStatus()` 读 `WRITE_DMA_DONE` 判完成（`rf_data_capture.c:48-84`）。

**（7）预编译日志格式。** 思路是"格式串不进固件正文、只留哈希 + 参数描述"：编译期工具 `log_format_parser.c` 扫描带 `log_hash()` 的调用点，为每个格式串算 4 字节 CRC32 作为 `hashId`，生成 `auto_generated_log_formats.h` 的 `FORMAT_ID_*` 枚举与 `hash_log_format_strings_t{hashCode, log_format_strings}` 类型，并生成 `log_format_map.c` 的 `ast_hash_log_format[]` 表、`log_format_count` 和全表指纹 `log_format_code = 0xFE6F0E11`（`log_format_map.c:5-11`）。运行期 `log_hash_proc()` 只把 `hashId`、参数个数和每个参数的**相对偏移 + 类型**（`ArgInfo{type,valueOffset}`，`pl_log.h:235`）写进消息体（`pl_log.c:654-957`）；PC 工具/串口侧再用同一张表还原：`print_from_info()`（`print_task.c:196`）按 `%` 说明符在格式串中的位置逐个取参数，按 `TYPE_INT/STRING/CHAR/DOUBLE/LONGLONG/POINTER` 取值后 `snprintf`，并统一补 `\r\n`。固件只存 hash、格式串留在上位机，省 flash/RAM 且改文案不用改固件；代价是表必须与固件严格配套，`log_format_code` 即为此留的指纹。

### 6.6 关键全局变量与宏开关

| 名称 | 位置 | 含义 |
|---|---|---|
| `LOG_LEVEL_MASK` | `ps_sw_config.h:58` | 全局级别位图，当前六级全开；关级别只需改这一行 |
| `TRACE_TO_ETH_NEW` | `pl_log.h:10` | 默认打开，日志头改用 `ps_print_head_t` 紧凑结构 |
| `PS_HASH_PRINT_TO_UART/ETH` | `pl_log.h:15-18` | 均被注释，即哈希预编译路径当前未启用 |
| `PRINT_Q_SHORT_MSG_EN` | `pl_log.h:24-29` | 只有启用 PS_HASH_PRINT_TO_ETH 才连带打开 |
| `LOG_TO_USB_ENABLE` / `DATA_TO_XEMAC_ENABLE` | `ps_sw_config.h:28-37` | 决定 printTask 是否参与编译（见 6.8） |
| `SD_LOG_COMPRESS_EN` | `sd_log_manager.h:9` | 打开 LZ4 压缩写 |
| `LOG_FILE_MAX_COUNT` | `:69` | 32，轮转文件数，须小于 FileX 目录项/3 |
| `sd_log_switch` | `sd_log_manager.c:13` | 1=允许写；导出前清零，导出后**未恢复** |
| `EXCEPTION_MAGIC_NUMBER` / `OVERFLOW_MAGIC_NUMBER` | `exception.h:27-28` | `0x5a5a5a5a` / `0x5b5b5b5b`，flash 有效性与 PHY 标志共用 |
| `gulPsPrintClearPendingFlag` | `print_task.c:82` | 上位机清日志时，打印任务丢弃并释放积压 |
| `dumpPrintToPlLogFlag` | `exception.c:30` | 1 时异常信息同时进 plLog，便于持久化 |

### 6.7 对外接口（向上/向下/横向）

| 方向 | 接口 | 使用者 |
|---|---|---|
| 向上（被调用） | `register_exceptionCallback` / `PHY_exceptionCtrl` / `flashLoadExceptionsInfo` / `dump_flash_exception_info` / `clear_flash_exception_info` / `getTotalExceptionCnt` | `board_setup.c:398`、`main.c:2271`、AT `AT_Handle_DUMPE`（`at_cmd_handlers.c:2645-2735`） |
| 向上 | `sdcard_log_init` / `sdcard_log_proc` / `sd_exportHistoryLogFiles` / `sd_exportCurrLog` / `sd_printLogFilesInfo` | `print_task.c:899,964`、AT `AT_Handle_exportSdLog`（`at_cmd_handlers.c:2871-2895`） |
| 向上 | `printTaskEntry` / `log_getPrintTrace` / `log_getPrintTraceNoPending` / `log_getDspTrace` / `logMsgTaskEntry` / `printLogToUsb*` | `main.c:1064,1070,1074`、`exception.c:386` |
| 向上 | `XEmacPs_HandleRecdCmdPacket` / `CmdRxComplete` / `DataRxComplete` / `DataTx` | 网口驱动回调（调用点在 `nx_zynq_eth_driver`，本仓库外） |
| 向下（依赖） | `qspi_flash_read/erase/write`、`osalQueue*/osalBlock*`、`tx_event_flags_set`、FileX `fx_*`、`fx_zynq_sd_driver`、NetX `net_sendPrintLogDataToAp`、USB `usbx_sendLogTohost` | platform/协议栈 |
| 横向 | `plLog(ERR,...)`（日志回灌）、`nv_getSdLogCtrlBitMap()`、`get_l1_param()`（DSP 版本）、`trace_getModuleLogStopFlag()`、`log_getPendingPrintMsgCnt()`（`pl_log.c:1005` 用于清日志等待） | common / nw / l1c |

### 6.8 阅读要点与代码陷阱

1. **`printTaskEntry` 在目标板上根本不运行。** 它只在 `!LOG_TO_USB_ENABLE && !DATA_TO_XEMAC_ENABLE` 时创建（`main.c:1063`），而 ZYNQ7S 定义 `LOG_TO_USB_ENABLE`、ZYNQ7035 定义 `DATA_TO_XEMAC_ENABLE`（`ps_sw_config.h:28-37`）。因此目标板 `printQ` 实际由 `log_getPrintTrace()` 在独立日志发送线程中排空（`pl_log.h:31` 的 `INDEPENDENT_LOG_SEND_THREAD`）；只读 print_task.c 会误判为"有个任务在 printf"。
2. **`log_getPrintTrace` 在本仓库内无调用者**（仅 `log_getPrintTraceNoPending` 被 `exception.c:386` 使用），其上层在 USB/以太网日志发送驱动中，不在 `本仓库` 覆盖范围。
3. **`print_from_info()` 先索引后判界。** `print_task.c:199` 已用 `ast_hash_log_format[info->hashId]`，`:204` 才检查 `hashId >= log_format_count`；当前表只有 1 项而枚举有 27 个 ID，异常哈希会越界读常量区。
4. **异常上下文里做 flash 擦写风险很高。** `save_exception_to_flash()`（`exception.c:174`）要两次 erase+write，此前 `save_ps_pendingHashLog()` 还在排空 printQ；`g_exception_occurred` 只防同核嵌套，未防 QSPI 驱动内部二次异常。
5. **寄存器现场依赖 BSP 已压栈。** `save_exception_registers()` 直接从 `__abort_stack - 64` 读 16 个字，而自带的 `naked exception_handler`/向量表整段被 `#if 0` 屏蔽（`exception.c:804-838`），实际压栈由 Xilinx BSP 完成；`save_stack()` 的 `stack - 64` 也假定 SP 前 64B 可读。
6. **`cmd_handler` 不是命令行、也没有注册表。** 它是 `if (checkcommand("..."))` 的线性链（`cmd_handler.c:326-513`），命令以 `':'` 分隔，`checkcommand()` 不带缓冲边界检查，`setcommand()` 也只是 `memcpy` 到 64B 静态区（`:256`）；`getvar:0x...` 分支会把剩余游标 `strcat` 进响应，依赖输入恰好是十六进制串。
7. **`getreg` 白名单是硬编码三窗口**（`:345-347`），越界直接 `FAIL`；这是有意的安全边界，不要当 bug 修掉。
8. **SD 导出会长时间霸占 AT 上下文。** `sd_exportHistoryLogFiles()`/`sd_exportCurrLog()` 各有 `osalTaskSleep(800)`（约 8s，`:692,760`）等上位机开文件，且 `sd_log_switch` 置 0 后恢复语句在 `:786` 被注释——导出后日志实际停写，需重启恢复。
9. **`LOG_TYPE_PS_PRINT` 在本仓库内没有生产调用**，只有 `LOG_TYPE_PS_LAYER` 被 `print_task.c` 使用（`:899,964`）；PS print 日志入库点疑似在未包含的 USB/网口驱动里调用 `sdcard_log_proc(LOG_TYPE_PS_PRINT,...)`。
10. **SD 事务头 `status` 恒为 1**（`:819-823`），真实完整性靠 `crc32` 与 `data_size`；掉电只写半条时 `export_log_file()` 会因 CRC 不符直接 break（`:414-419`），不会报错重同步——历史文件尾部损坏即丢弃。
11. **`rf_data_capture.h` 的宏嵌套写法特殊**：`#ifdef ZYNQ7S` 内再 `#ifdef ZYNQ7035`，故 ZynqMP 的 dump 基址是 `0xB500000`、Zynq7S 是 `0x1B500000`；`rfcap`/`rfdump` 命令也整体被 `#ifdef ZYNQ7S` 包住（`cmd_handler.c:458-503`）。
12. **自动生成表与枚举不同步**：头文件列出 27 个 `FORMAT_ID_*`，`log_format_map.c` 只实例化 `FORMAT_ID_0`（`log_format_count=1`）；重新生成时必须头/表同时替换，否则稀疏编号会让"编号→数组下标"假设失效。


---

## 7. 内存管理（module/memory）

### 7.1 职责与定位

module/memory 是一套**全静态的定长块池（fixed-size block pool）管理器**，不是通用 heap：报文路径上只有"池内取块/还块"，没有 malloc/free（唯一 malloc 是一次性向 OS 要池底和监控任务栈）。实际托管三套独立机制：

| 机制 | 位置 | 定位 |
|---|---|---|
| 一级通用池 sysmem | `memory/src/sysmem.c` | 38 个定长池，按请求 size 在同类池中首次适配；给 L1C/MAC/日志等提供通用块 |
| 二级（本地）池 sysmem_second | `memory/src/sysmem_second.c` | 只服务数据面 UL/DL，按 `MEM_POOL_PAGE_SIZE=512` 块为一"页"向一级池整页批发，再零售给 rx_mac |
| 池监控 sysmem_monitoring | `memory/src/sysmem_monitoring.c` | 可选任务，周期扫描池做三维统计与溢出检查 |

初始化入口是 `System_memInit()`（`module/memory/src/sys_mem_init.c:63`），它在 `sonInitTaskEntry()`（`module/main.c:744-757`）中被调用，但调用点被 `#ifdef WIN32` 包住（`module/main.c:752-754`）——**真机构建下这套池根本不会初始化**，而 `psSwPlatformFunc()`（`module/main.c:1136`）里的 `mem_block_init()`（`module/main.c:1250`）和 `osalBlockPoolCreate*`（`module/main.c:1254`-`module/main.c:1317`）则照常建 ThreadX 块池。两套池没有内存复用关系，是两份互不相干的账本（见 7.7、7.8 第 1 条）。

### 7.2 文件清单

| 文件 | 行数 | 职责 |
|---|---|---|
| `memory/inc/sys_mem_pools.h` | 252 | 池清单，`MEM_POOL_DEF(block_size,num_blocks,pool_type)` 被重复 include 6 次 |
| `memory/inc/sysmem.h` | 416 | `SysMemHeader`/`SysMemPool`/`tData_Unit`、池类型枚举、全部分配/引用计数宏 |
| `memory/inc/sysmem_second.h` | 288 | `tSysMemPoolSecondary`、二级池指针、`SYS_LOCAL_*` 宏族 |
| `memory/inc/sysmem_monitoring.h` | 130 | 监控结构体与三个统计维度开关 |
| `memory/src/sys_mem_init.c` | 170 | 池表实例化 + 池底申请 + 页链表划分 |
| `memory/src/sysmem.c` | 1891 | 一级池：配置、分配、释放、引用计数、数据面分片、页批发 |
| `memory/src/sysmem_second.c` | 1465 | 二级池：本地池创建、按页补充、UL/DL 块链分配与归还 |
| `memory/src/sysmem_monitoring.c` | 855 | 监控/检查任务、按模块/线程/池统计与打印 |

### 7.3 关键数据结构

块头是唯一的元数据，紧贴载荷之前，长度 `SYS_MEM_HEADER_LENGTH = sizeof(SysMemHeader)`（`module/memory/inc/sysmem.h:207`）：

```c
typedef struct tSysMemHeader {
    SysBlockLink link;            /* next 指针 + 所属 pool 指针 */
    u32          numAllocations;  /* 引用计数，0 = 空闲 */
    u8*          pFirstBlock;
} SysMemHeader;                   /* module/memory/inc/sysmem.h:160-183 */
```

| 结构 | 关键字段 | 用途 |
|---|---|---|
| `SysMemHeader` | `link.next`/`link.top`、`numAllocations`、`pFirstBlock` | 空闲链节点 + 引用计数；`link.top` 反查所属池，释放时靠它定位锁 |
| `SysMemPool` | `poolType`、`blockSize`、`totalBlocks`、`numAllocBlocks`、`mem.freeList`、`pPoolPageNext` | 一个定长池的账本（`sysmem.h:120-134`） |
| `SysMemPoolLink` | `startOfPhysicalMemory`、`freeList`、`tag` | 池底首址与空闲链头（`sysmem.h:112-118`） |
| `SysMemDataPoolList` | `freeList`、`pPoolPageNext` | 数据面"页"（512 块）链表节点，节点本身用 `osal_MemAlloc` 动态申请（`sysmem.c:1631`） |
| `tSysMemPoolSecondary` | `blockList`、`totalBlocks`、`blocksAllocs`、`isAllocPool` | 二级池：`isAllocPool=1` 是零售池，`0` 是回收池（`sysmem_second.h:20-34`、`sysmem.c:814`） |
| `tData_Unit` | `Start`、`length`、`pDataSeg`、`pNext` | 一块 ≤512B 载荷的"分片描述符"，串成链表表示一个大缓冲（`sysmem.h:196-203`） |

关闭 `DEBUG_ENABLED` 时块头为 16B；打开后追加 `threadName[32]`、`size`、`file`、`line`、`timestamp`，变成 64B（`sysmem.h:175-181`），68616 个块要多耗约 3.1MiB。

### 7.4 关键函数与调用关系

| 函数 | 位置 | 作用 |
|---|---|---|
| `SysMemConfig` | `sysmem.c:1674` | 建 9 把池锁、建 `PoolIndexTable`/`poolTypeLUT`、把每池物理内存串成空闲链 |
| `SysCreatePoolPageList` | `sysmem.c:1605` | 只对 4 个数据面池生效，把连续块切成 512 块/页的页链 |
| `SysAllocateMemory` | `sysmem.c:661` | 加锁 → 查 LUT → 首次适配扫描 → 取块、清链、计数 |
| `SysAllocateMemoryWithoutMutex` | `sysmem.c:597` | 不加锁版本，供 MAC TX/RX 专用池（`sysmem.h:345-357`） |
| `SysDeallocateMemory` | `sysmem.c:1422` | 由载荷回退 16B 找块头 → 计数减一 → 归零则头插空闲链 |
| `SysMemoryAddAlloc` / `...Blk` / `...BlkSeg` | `sysmem.c:1316`/`1123`/`1211` | 引用计数加一（单块 / 分片链 / 按字节长度截断的链） |
| `SysDeallocateMemoryBlkAllList` | `sysmem.c:1531` | 批量归还一个分片链（最多 `MAX_DEALLOC_BUFFER_LIST=64` 个） |
| `SysLocalMemInit` | `sysmem_second.c:111` | 建 8 个二级池：UL/DL × Data/DataUnit × 零售/回收 |
| `SysLocalAllocateMemoryBlk` | `sysmem_second.c:270` | 数据面核心：一次取 N 个 DataUnit + N 个 Data 块，串成链返回 |
| `SysAddBlocksfromMemoryPool` | `sysmem.c:842` | 二级池从当前页摘一整页（512 块）补充，页空则 `SYS_ASSERT(0)` |
| `SysFlushIntoMemoryPool` | `sysmem.c:894` | 二级池整页归还到空页链 |

调用链（典型）：

```
l1c/psinterface.c  ──SYS_HIP_GEN_MEM_ALLOC──▶ SysAllocateMemory ──▶ HI 池，失败回落 LO 池
rx_mac_task.c      ──SYS_LOCAL_MEM_ALLOC_DL_BLK_LOCK──▶ SysLocalAllocateMemoryBlkLocked
                                                          └─▶ SysLocalAllocateMemoryBlk
                                                               └─ page 空 → SysAddBlocksfromMemoryPool → 一级 UL/DL_DATA(_UNIT) 池页链
nw/nw_access.c     ──osalBlockGetApi(SDU_BLOCK)──▶ ThreadX block pool（不经 module/memory）
```

### 7.5 核心流程

**(1) 池划分与建池（sys_mem_init.c:25-113）**。`sys_mem_pools.h` 在 `sys_mem_init.c` 里被 include 6 次、每次重定义 `MEM_POOL_DEF` 后展开：先生成枚举 `SYS_NUM_MEM_POOLS`，再生成 `SysMemPool memPools[]` 初值表，再生成 `static u32 *memBank_*` 指针，最后生成"申请池底 + 挂到 `startOfPhysicalMemory`"的代码（`sysmem.c:53` 还有一次空展开）。`totalPoolSize` 由 `SYS_CALC_POOL_SIZE(block,num) = (block + 16) * num` 算出并向上取整到 4B（`sys_mem_init.c:37`）。本工程用 MEDIUM 配置（`sys_mem_pools.h:8`、`sys_mem_pools.h:133-175`），38 个池、68616 块、合计约 23.9MiB（按 16B 块头估算）；其中数据面 4 个池（12B×10240 两个 + 512B×10240 两个）占 10.9MiB，64KB×128 的 LO 单池又占 8.0MiB。最后 `SysCreatePoolPageList()` 只为 `MEM_POOL_DL_DATA_UNIT`…`MEM_POOL_UL_DATA` 建页链（`sys_mem_init.c:105-113`），`SysLocalMemInit()` 建二级池（`sys_mem_init.c:115`）。

**(2) 分配算法：首次适配（first-fit），不是位图也不是 TLSF**。请求先经 `poolTypeLUT` 折算池类型，再经 `PoolIndexTable` 跳到该类池在 `memPools[]` 中的第一个（`sysmem.c:673-681`），然后在"同类连续池"里顺序扫描，取第一个 `size <= blockSize` 且空闲链非空的池：

```c
while(thisPool->poolType == poolType) {
    if((size <= thisPool->blockSize) && (thisPool->mem.freeList != NULL)) {
        newBlock = thisPool->mem.freeList;                 /* 首次适配 */
        thisPool->mem.freeList = newBlock->memHeader.link.next;
        thisPool->numAllocBlocks++;
        pMem = (void*)((u8*)newBlock + SYS_MEM_HEADER_LENGTH);  /* 跳过块头 */
```

（`module/memory/src/sysmem.c:618-630`）因为是定长池，**不存在外部碎片**，代价是内部浪费：请求 200B 会拿到 308B 的块。`sizeType = (size >> 10) && 1`（`sysmem.c:673`）只是一次"≥1KB"判断，`MEM_POOL_ANY` 因此只有 0/1 两档映射：<1KB 走 HI 池、≥1KB 走 LO 池（`sysmem.c:1698-1707`）。

**(3) 释放与引用计数**。`SysDeallocateMemory` 由载荷减 16B 得到块头，把 `numAllocations` 减一，归零才头插回 `freeList` 并 `numAllocBlocks--`（`sysmem.c:1440`、`sysmem.c:1483-1496`）。数据面分片链用 `SYS_MEM_ALLOC_INC_REF_BLK` 整链加一（`sysmem.c:1146-1158`），因此同一缓冲区可被 MAC 与 NW 同时持有。

**(4) 二级池的两级批发/零售**。二级池自己只有 512 块容量（`SysAllocateMemoryPool` 摘页时 `pLocalPool->totalBlocks=MEM_POOL_PAGE_SIZE`，`sysmem.c:811`）；用完就 `SysAddBlocksfromMemoryPool()` 再摘一页，页链在 `pListCurrentDataPage[]`/`pListEmptyDataPage[]` 之间倒手（`sysmem.c:850-858`）；整页 512 块全部还回来时 `SysLocalDeallocateMemory()` 触发 `SysFlushIntoMemoryPool()` 把页退回一级池（`sysmem_second.c:1453-1457`）。这就是"一次/二次"的真实含义：一级按需零售任意 size，二级按页批发给数据面、按块零售给 512B 分片。

**(5) 大块分片**。`SysLocalAllocateMemoryBlk` 把 `size` 拆成 `ceil(size/512)` 个 512B 块（`sysmem_second.c:288-292`），每块配一个 `tData_Unit` 描述符，最后一块用 `length` 修正余数（`sysmem_second.c:432-434`）。一级池的同名功能是 `MemAllocAndCpyIntoBlks()`（`sysmem.c:962-1108`），它会先检查两池剩余块数是否够，再逐块 `memcpy`。

**(6) 泄漏与溢出检测**。手段有三种，全部靠宏开关：①`numAllocBlocks`/`totalBlocks` 与 `CountMemAllocations()` 逐块扫描（`sysmem.c:353-398`）；②`SYS_MEM_CNFG_PROTECTION` 在块头写 `0xFEC8137F`、在载荷尾部写保护字，`CheckMemOverflow()` 每 20 tick 扫一遍并 `SYS_ASSERT`（`sysmem.c:437-486`、`sysmem.h:23`）；③`DEBUG_ENABLED` 记录 `file/line/threadName/timestamp`，`SysMemLogAllocations()` 能打印"哪个文件的哪一行没还"（`sysmem.c:262-327`）。**三项默认全关**（见 7.6），生产版本实际只有二级池的 `totalBlocks` 断言可用。

### 7.6 关键全局变量与宏开关

| 宏 | 状态 | 影响 |
|---|---|---|
| `SYS_MEM_POOL_CONFIG_MEDIUM` | **打开**（`sys_mem_pools.h:8`） | 决定 38 个池的尺寸/数量；共 TINY/SMALL/MEDIUM/LARGE/HUGE 五套配置 |
| `DEBUG_ENABLED` | 注释掉（`sysmem.h:26`） | 关：无 file/line/thread，块头 16B；开：块头 64B，可回溯泄漏点 |
| `SYS_MEM_MONITOR_ENABLED` | 注释掉（`sysmem.h:27`） | 关：不建 MemMonTask，`maxNumAllocBlocks`/`maxAllocSize` 字段都不存在 |
| `SYS_MEM_CNFG_PROTECTION` | 注释掉（`sysmem.h:25`） | 关：无头/尾保护字、无越界检查任务 |
| `SECOND_MUTEX` / `PAGE_DEBUG_ENABLED` | 注释掉（`sysmem_second.h:14-15`） | 关：二级池无锁，靠调用方 `MUTEX_TAKE(&gastSecondPoolMutex[...])` 保护 |
| `BLOCK_CHECK`（OS 侧） | **打开**（`os_porting.h:23`） | 块池的头/尾检查和哈希统计生效 |

| 全局变量 | 位置 | 说明 |
|---|---|---|
| `SysMemConfigInfo` | `sysmem.c:58` | 池表基址与池数，所有分配入口的锚点 |
| `PoolIndexTable[]` / `poolTypeLUT[][]` | `sysmem.c:28-29` | 池类型→池表下标 / (类型,size 档)→类型的二级查表 |
| `MemLocks[LAST_MEM_POOL]` | `sysmem.c:65` | 每池一把 ThreadX mutex（`MUTEX_TAKE` 封装 `osalMutexPend`） |
| `pListCurrentDataPage[4]` / `pListEmptyDataPage[4]` | `sysmem.c:61-62` | 数据面可用页链 / 空页链 |
| `allocated[4]` | `sysmem.c:503` | 已借出的页数，`SysULDataBufUtilisation()` 用它算剩余页 |
| `g_HI_Byte_Num` / `g_LO_Byte_Num` | `sysmem.c:36-37` | HI/LO 池字节水位，只在分配/释放时加减，**无人读取** |
| `g_UL_DATA_NUM`/`g_UL_DATAUNIT_NUM` 等 | `sysmem.c:31-34` | 各类数据面池已借出块计数 |

### 7.7 对外接口（向上/向下/横向）

向上以宏族为主，调用方无需感知实现（`sysmem.h:284-341`、`sysmem.h:345-412`、`sysmem_second.h:92-285`）：

| 宏 | 实际调用 | 使用者 |
|---|---|---|
| `SYS_HIP_GEN_MEM_ALLOC` / `SYS_LOP_GEN_MEM_ALLOC` | `SysAllocateMemory`（HI 失败自动回落 LO） | `l1c/src/psinterface.c` |
| `SYS_MAC_TX_GEN_MEM_ALLOC` / `SYS_MAC_RX_GEN_MEM_ALLOC` | `SysAllocateMemoryWithoutMutex`，失败再走 HI/LO | MAC TX/RX 专用池 |
| `SYS_LOG_MEM_ALLOC` | `SysAllocateMemory(MEM_POOL_LOGGING)` | 日志块 |
| `SYS_LOCAL_MEM_ALLOC_UL/DL_BLK_LOCK` | `SysLocalAllocateMemoryBlkLocked` | `mac/src/rx_mac_task.c`、`mac/src/mac_common.c`、`simu/src/simu_common.c` |
| `SYS_MEM_DEALLOC` / `SYS_MEM_ALLOC_INC_REF` / `SYS_MEM_DEALLOC_PDU_SDU_BULK` | 释放 / 引用计数 / 整链归还 | 上述模块的配对路径 |

**与 os/os_porting.c 的关系（引用方口径）**：SDU/LOG/MSG/NW_SDU/RXMAC_RLC 五类"块池"**不走 module/memory**，而是 ThreadX block pool + `mem_block_t` 统计壳（`os_porting.c:455-661` 的 `osalBlockGetApi`，调用点约 nw 27 处、l1c 15 处、mac 14 处、at 12 处、pl_log 7 处、dbg 3 处）。统计口径分三层：①单池静态参数 `blocklen`/`maxBlockNum` 来自 `main.c:266-358` 的 `mem_block_t` 初值表，`blockAlloclen = blocklen + BLOCK_CHECK_SIZE + 4`（`os_porting.h:336`）；②水位门限 `blockThreshNum = maxBlockNum * 9 / 10`（`os_porting.c:102`，90% 即视为逼近耗尽）；③运行期 `blockAllocNum`/`blockFreeNum` 与哈希表 `g_memStatsHashTable[1023]`（`os_porting.c:73`、`os_porting.h:335`）按 `hash = *func + line` 记录每个申请点的 `allocCnt/freeCnt`，`osaMemBlockPoolStatsDebug()` 用 `diff = allocCnt - freeCnt` 与门限比较后 `plLog` 报警（`os_porting.c:1114-1150`）。`osalBlockGetApi` 在 `MULTI_SIZE_BLOCK` 下按尺寸分档首次适配（SDU 从 512 或 1024 档起、MSG 从 64 或 128 档起，`os_porting.c:478-506`、`os_porting.c:557-585`）；每块前后还写 `BLOCK_CHECK_BITS`/`BLOCK_CHECK_WORD` 检查字（`os_porting.h:407-431`）。注意 `MULTI_SIZE_BLOCK` 在本工程是注释掉的（`os_porting.h:27`），走的是单尺寸分支（`os_porting.c:663`）。

`sysmem_monitoring` 的监控任务用 `MEM_MONITOR_ID`/`MEM_CHECKER_ID`（`ps_sw_config.h:85-86`），栈 2048、优先级 30，`SysMem_Monitor` 每 10 tick 扫一次（`sysmem_monitoring.c:165`），按文件名 `strstr` 归类到 L1c/MAC/Nw/App/Route，未识别的落 `gMiscModInfo[16]` 表（`sysmem_monitoring.c:604-666`）；每 `MEM_MONITOR_PRINT_PERIOD_MULTIPLE` 个周期汇总打印并清零峰值（`sysmem_monitoring.c:338-494`）。**它没有任何超时/卡死检测**，只借用 `THREAD_STATS_ENTER/EXIT` 累计本任务耗时（`sysmem_monitoring.c:167`、`include/ps_time_consuming.h:62-73`）；真正的心跳/超时在 dbg 的看门狗里（`module/main.c:759` 起，10s），代码中未找到 sysmem 侧的 hang 检测，疑似由 WDT 兜底。

### 7.8 阅读要点与代码陷阱

1. **真机构建下 sysmem 从不初始化**（最需要确认的一条）。`System_memInit()` 全工程只有两处出现：定义（`sys_mem_init.c:63`）和 `main.c:753` 的调用，而后者在 `sonInitTaskEntry()` 里被 `#ifdef WIN32` 包住（`module/main.c:752-754`）。也就是说 `SysMemConfigInfo.MemConfig` 在 ZYNQ7S/ZYNQ7035 下是 0，任何 `SysAllocateMemory`/`SysLocalAllocateMemoryBlk` 都会先在 `PoolIndexTable`/`poolType` 上取空指针。而 `mac/src/rx_mac_task.c:580`、`mac/src/rx_mac_task.c:2217` 等处**没有** `#ifdef WIN32` 保护，仍在调用二级池。代码中未找到第二处 `System_memInit()` 调用，判断真机或未触发这些路径、或依赖 module 外的平台初始化，属重点排查项。
2. **`TOTAL_BYTE_POOL_x` 与 sysmem 无关**。它们只是 `staticBytePoolN[]` 静态数组的尺寸（`ps_sw_config.h:302-333`、`main.c:210-242`），供 `osalBlockPoolCreate*` 建 ThreadX 块池；sysmem 的池底来自 `osal_MemAllocAligned`（`sys_mem_init.c:74`）。两套池都会吃 DDR，估内存时必须相加。
3. **`PRINT(...)` 是空宏**（`common/inc/pl_log.h:180`，`#define PRINT(...) //printf`），所以 sysmem_monitoring 的 30 多处打印、`SysMem_StartMonitoringTask` 的建任务日志全部编译为空；要看内存统计只能用 `plLog` 的路径。
4. **`osal_MemAllocAligned` 只有 WIN32 实现**（`sysmem.c:86-105`），非 WIN32 靠 `extern` 声明（`sysmem.h:279`）链接平台层，module 树内找不到定义，移植时需特别注意。
5. **`SYS_MEM_ALIGNMENT` 只有 4 字节**（`sysmem.h:206`），而 R5 cache line 是 32B、PL FPGA DMA 要 64B（`os_porting.c:75` 注释）。sysmem 的块**不能**直接给 DMA 用；64B 对齐只在 `osalBlockPoolCreateAlign`（`os_porting.c:274-278`，块大小 +64+sizeof(void*)）和 `osalBlockPoolCreate_cacheLineAligned`（`os_porting.c:1046`）里做，且后者内部写死 `addr_aligned_size = 32`，与注释的 64B 不符，只有 `sduPool_1536` 走这条路（`main.c:1254`）。
6. **池表是"一个头文件 include 6 次"的宏魔法**，改 `sys_mem_pools.h` 就等于同时改枚举、初值表、`memBank_*` 变量和初始化代码；如果新增两个 `(pool_type, block_size)` 完全相同的池，`BLK_##pool_type##block_size` 会重定义枚举而编译失败（作者用 `block_size` 作枚举名就是为了强制唯一）。
7. **`sizeType = (size >> 10) && 1`**（`sysmem.c:607`、`sysmem.c:673`）是逻辑与比较，不是位与，结果只能是 0/1；`MEM_POOL_ANY` 的语义因此是"<1KB 走 HI，≥1KB 走 LO"，与字面直觉相反。
8. **`MEM_MONITOR_PERIOD_MS=50` 与 `osalTaskSleep(10)` 不一致**（`sysmem_monitoring.h:22`、`sysmem_monitoring.c:165`），`MEM_PRINT_PERIOD_MS=1000` 除以 50 得 20 个周期，实际打印间隔约 200ms 而非 1s。
9. **按线程统计有分支 bug**：`SysMem_LogAlloc_Thread` 里 `TASK_NAME_TOPO_ROUTE` 被判断两次（`sysmem_monitoring.c:708-715`），`App_TaskAllocSize` 永远为 0；`L1C_RX` 用的是独立 `if` 而非 `else if`，会与 L1C 重复累加（`sysmem_monitoring.c:687-694`）。
10. **`SysMemLogHeapUsage()` 只有声明**（`sysmem.h:249`），全工程无实现，一旦被调用就链接失败。
11. **返回值语义不统一**：`SysAllocateMemory` 失败返回 `NULL`，`SysDeallocateMemory` 成功返回 `RET_SUCCESS` 并把 `*ppMem` 置 `NULL`（`sysmem.c:1520`），而 `SYS_MEM_DEALLOC` 宏里用 `SysDeallocateMemory((void**)&(pMem))` 取地址——传参必须是左值，不能是表达式。
12. **`osalBlockGetApi` 返回 `TX_NO_MEMORY` 时已把 `*blkPtr` 置空**（`os_porting.c:654-658`），调用方无需二次置空，但必须判返回码，不能只判指针。


---

## 8. OS 适配层与硬件初始化（module/os）

### 8.1 职责与定位

`module/os` 只有两个文件，却承担两个互不相干的角色，成熟度也差别极大。

- **os_porting.c（1244 行）＝ OSAL 的“实现层 + 增强层”**。`include/os_porting.h` 把绝大多数 OS 原语做成“同名宏 → `tx_*`”的直接映射（队列、信号量、互斥、事件、定时器、块池/字节池，`include/os_porting.h:190-306`），os_porting.c 只补那些“要加料”的部分：任务创建埋点、块池 64B/32B 对齐、块级引用计数、越界哨兵与统计哈希、FPGA 中断注册、UART1、no-cache 静态分配、日志时间戳。它是启动链上 `psSwPlatformFunc()`（即 `tx_application_define`）直接调用的底座：`mem_block_init()` 在 src/main.c:1250，`fpga_intr_init()` 在 src/main.c:1377。
- **Global_init.c（1393 行）＝ 从 DSP 侧移植的 PL/PHY 寄存器与全局变量初始化**，文件头仍保留 “initialization function for DSP platform and HW registers” 的 DSP 工程注释（module/os/Global_init.c:56-57）。但它在本工程里已基本“退役”：`#if 0` 覆盖 80–325 与 805–1393 两大段，只有 5 个函数参与编译，且当前没有运行时调用者（见 8.8 第 1 条）。

### 8.2 文件清单

| 文件 | 行数 | 编译状态 | 主要内容 |
|---|---|---|---|
| module/os/os_porting.c | 1244 | 全量有效（平台分支除外） | 块池初始化/统计、块 API、OSAL 任务封装、FPGA 中断、UART1、no-cache 分配、块池调试 |
| module/os/Global_init.c | 1393 | 仅 333–803 的 5 个函数有效 | PHY RX/TX 初始化配置表、PHY 软复位与时钟、`DSP_HW_Interface_Default_Set`、`FPGA_Initial` |

有效函数：`PHYRX_INIT_CFG_Proc`（333）、`PHYTX_INIT_CFG_Proc`（401）、`Miscellaneous_Register_Init`（456）、`DSP_HW_Interface_Default_Set`（535）、`FPGA_Initial`（792）。其余 30 余个函数（含 `Interrupt_Initial`、`System_Initial`、`Variable_Initial`）全部位于 `#if 0` 内（module/os/Global_init.c:80-325、805-1393）。

### 8.3 关键数据结构

| 结构体 | 关键字段 | 用途 |
|---|---|---|
| `mem_block_t` | `memBlockPool`、`checkEnable`、`blocklen`、`blockAlloclen`、`maxBlockNum`、`blockThreshNum`、`blockAllocNum/blockFreeNum`、`memStatsList` | 一类逻辑缓冲池的元描述，把同名的 `TX_BLOCK_POOL` 与检查/统计信息绑在一起（`include/os_porting.h:356-370`） |
| `mem_stats_node_t` | `used`、`func`、`line`、`blocklen`、`blockThreshNum`、`allocCnt/freeCnt`、`memBlock` | 哈希表项，按“申请点（函数+行号）”聚合申请/释放次数（`include/os_porting.h:372-385`） |
| `pool_block_header_t` | `refCount`、`rsv[3]` | 每块前 4 字节的引用计数头，`BLOCK_POOL_HEADER_ENABLE` 下由块池 API 自动维护（`include/os_porting.h:328-332`） |
| `mem_block_head_t` / `mem_block_tail_t` | `checkEnable`、`func/line`、`size`、`checkBits`、`allocNum/freeNum`、`freeFunc`；尾部 `checkWord` | `BLOCK_CHECK` 的块头/块尾哨兵，用于越界写检测与“谁申请/谁释放”追溯（`include/os_porting.h:338-354`） |

`mem_block_t` 的全局实例在 src/main.c:266-390 以静态初始化方式给出（如 `g_sduPool = {&sduPool_1536, 1, SDU_SIZE_1536, 0, MULTI*NUM_OF_SDU_BUFF_1536, ...}`），`blockAlloclen`/`blockThreshNum` 两个派生字段则由 `mem_block_init()` 运行期补齐（module/os/os_porting.c:92-145）。

### 8.4 关键函数与调用关系

#### 8.4.1 OSAL 抽象 API 全集

| 域 | 代表接口 | 实现方式 / 默认语义 |
|---|---|---|
| 任务 | `osalTaskCreate`、`osalTaskSleep`、`osalTaskDelete/Resume/Suspend/PriorityChange` | 前者是**真函数**（module/os/os_porting.c:239-263，宏版本被 `#if 0` 关掉，`include/os_porting.h:259-269`），打印栈区间、`tx_thread_create`（preemption=priority、无时间片、`TX_AUTO_START`），WIN32 下再 `simu_saveTaskInfo`；其余直接映射 `tx_thread_*` |
| 队列 | `osalQueueCreate/Pend/Accept/Post/FrontPost/Flush` | `Pend=tx_queue_receive(TX_WAIT_FOREVER)`、`Accept=(TX_NO_WAIT)`、`Post=tx_queue_send(TX_NO_WAIT)`（`include/os_porting.h:222-231`） |
| 信号量 | `osalSemCreate/Pend/Accept/Post` | `Pend` 永久阻塞，`Post=tx_semaphore_put`（`:243-249`） |
| 事件 | `osalEventFlagsCreate/Set/Get/Accept/Pend` | `Pend=(TX_WAIT_FOREVER)`、`Accept=(TX_NO_WAIT)`（`:190-195`） |
| 互斥 | `osalMutexCreate/Pend/Accept/Pose` | 默认 `TX_INHERIT` 优先级继承（`:206-211`） |
| 定时器 | `osalTimerCreate/Start/Change/Deactivatee/Delete` | 建而不启动（`TX_NO_ACTIVATE`），须显式 `osalTimerStart`（`:300-301`） |
| 块池 | `osalBlockGetApi/PutApi/GetAlign/PutAlign/AddRef/Release/PoolCreate_cacheLineAligned` | 见 8.4.2；另有 `osalBlockWaitGet`、`osalBlockPoolCreateAlign` 等“对齐版”包装 |
| 字节池 | `osalByteGet/osalByteRelease` | `tx_byte_allocate(TX_NO_WAIT)`，失败仅打印（`include/os_porting.h:150-176`） |
| 时间 | `osalTimeGet/osalTimeSet` | `tx_time_get/tx_time_set`（`:295-296`） |

**块池加引用计数与释放语义**（`BLOCK_POOL_HEADER_ENABLE` 恒定义，`include/os_porting.h:21`）：创建时每块多留 `sizeof(pool_block_header_t)`（module/os/os_porting.c:1178-1181）；`osalBlockAllocate` 返回“头之后”的用户地址并置 `refCount=1`（:1183-1192）；`osalBlockAddRef` 在 `TX_DISABLE` 临界区内 `++`，若已为 0 说明块已归还，打印错误并返回 `TX_DELETED`（:1194-1214）。释放路径如下：

```c
/* module/os/os_porting.c:1223-1235 */
    TX_DISABLE
    pHeader->refCount--;
    if (pHeader->refCount > 0)
    {
        plLog(ERR, "%s %ld refcount:%d \r\n",func,line,pHeader->refCount);
        TX_RESTORE
        return TX_NOT_AVAILABLE;
    }
    status = tx_block_release(pHeader);
```

即“只有最后一个持有者真正归还”，共享期间 `tx_block_release` 不被调用。唯一 `AddRef` 点在 `ps_SendMsg()`：`TRACE_TO_ETH_NEW && BLOCK_POOL_HEADER_ENABLE` 时把同一 `msgBody` 再投给 `logMsgQ` 前加一次引用（module/l1c/src/psinterface.c:130-142），日志任务拷贝完消息体后再 `osalBlockPutApi` 释放一次（module/dbg/src/print_task.c:988-995），目的任务消费后释放另一次，两个队列因此共享同一块内存而不会 double free。

**阻塞等待策略**：块池实际上是“非阻塞 + 调用方自决”。所有 `osalBlockGetApi(...)` 调用的第 4 个参数都传 `0`（`TX_NO_WAIT`），全工程未见传 tick/`TX_WAIT_FOREVER` 的调用点；块耗尽时统一翻成 `TX_NO_MEMORY` 并置 `*blkPtr=NULL`（module/os/os_porting.c:654-660）。真正会阻塞的只有队列/信号量/事件的 `Pend` 系列与显式超时的 `osalQueueReceive(&logMsgQ,&msg,100)`（module/dbg/src/print_task.c:882）。`osalBlockWaitGetAligned` 提供了 `wait_option` 形参，但代码中未找到调用者；`osalBlockGetAlign` 内部写死 `TX_NO_WAIT`（module/os/os_porting.c:292-307）。

#### 8.4.2 块池对齐、统计与哈希表

三类对齐包装各司其职：`osalBlockPoolCreateAlign` 把块尺寸放大 `MEMORY_ALIGNMENT_SIZE(64)+sizeof(void*)`（module/os/os_porting.c:75、274-279），`osalBlockGetAlign` 分配后向上取整到 64B 并把原始地址回填到对齐指针前 4 字节（:292-307），`osalBlockPutAlign` 再取回原始地址释放（:345-364）；FPGA RX DMA 缓冲池 `pduRxPool` 走的就是这一对（module/l1c/src/l1crx_task.c:1596、2195）。`osalBlockPoolCreate_cacheLineAligned` 面向 32B cache line：把“4B 池头 + `left_off_size`”压进首个 cache line，块尺寸向上取整到 32B 整数倍，并把 `pool_start` 前移到满足对齐与预留的位置（module/os/os_porting.c:1041-1111），SDU 1536 池即用它且 `left_off_size=4`（src/main.c:1254）。

统计部分由 `g_memStatsHashTable[1023]` 承担（`include/os_porting.h:335`、module/os/os_porting.c:73）。哈希函数只用“`func` 首字符 + `line`”再模 1023（`include/os_porting.h:387-395`），因此冲突率不低：命中已占用槽但行号不符时打印 `hash error: old_fun...` 并**直接丢弃本次统计**（module/os/os_porting.c:156-163）。`mem_block_check_set()` 在每次成功申请时写入块头哨兵、块尾 `0xabababab`，并调用 `mem_block_stas_updateForAlloc()` 累加 `allocCnt`、把块挂到该槽的链表上（`include/os_porting.h:407-431`、module/os/os_porting.c:180）；释放时 `osalBlockPutApi` 校验块尾哨兵，正常则 `mem_block_stas_updateForFree()` 累加 `freeCnt`，哨兵不符则打印 `FATAL1/FATAL2 ... violently rewrited`（module/os/os_porting.c:387-417）。

**超阈值打印**：`osaMemBlockPoolStatsDebug(debugAllFlag)` 遍历 1023 个槽，`diff=allocCnt-freeCnt`；`debugAllFlag=1` 打印所有非零 diff（错误现场快照，如 SDU 头解析失败处 module/mac/src/rx_mac_task.c:1206），`=0` 只打印 `diff >= blockThreshNum` 的槽，用于周期性地“疑似泄漏”告警（module/os/os_porting.c:1114-1150）。该阈值在入表时按 `maxBlockNum>>3`（约 12.5%）计算（:175），与 `mem_block_t.blockThreshNum` 的 90% 语义不同，打印用的是前者。调用点是 idle 任务每 2 个循环执行一次 `osaMemBlockPoolStatsDebug(0)`（src/main.c:2216，循环体 `tx_thread_sleep(50)`，src/main.c:2264）。

#### 8.4.3 中断、UART 与 no-cache 分配

`fpga_intr_init()` 只注册两个 FPGA 中断（module/os/os_porting.c:975-996）：`SUB_FRAME_INTR_NUM`（1 ms 子帧参考定时器）与 `PDSCH_INTR_NUM`（PDSCH 就绪），中断号随平台取 86/84（ZYNQ7S）或 138/136（其余），见 :888-894。`isr_sub_frame_proc` 做四件事：计数、`SET_BIT(0x90100080,1)` 清 ARM 侧子帧中断、从硬件读回 `g_subframe`（`l1drv_get_sys_subframe()` 解 `LTEUE_SYS_SUBFRAME_REG` 的 bit[18:15]，module/l1c/src/l1drv.c:312-321）、`l1c_sem_give()` 唤醒 l1c 任务（module/l1c/src/l1c_sysctrl.c:1217-1230），随后统计 DSP 日志量并抓 TTC 时间戳（module/os/os_porting.c:912-936）。`isr_pdsch_proc` 清 `0x90302200` 的 ARM 侧中断位、把“3 个 TTI 后 FPGA 该写 PDU 的目标地址” `l1drv_private.rxForfpgaWriteAddr` 写入 `RX_FPGA_SEG_REG`，再 `osalSemPost(&psch_rx_sem)`（:955-973）。两处寄存器地址即 `TPU_BASE=0x90100000` / `RX_CORE_BASE=0x90300000` 的偏移（include/Global_SOC.h:71-80）。

`uart_init()` 仅在非 ZYNQ7S 编译，用 `XUartPs_LookupConfig(XPAR_PSU_UART_1_DEVICE_ID)` + 自写 `XUartPs_CfgInitialize_ext()`（8N1、RX FIFO 触发 8 字节、关全部中断、轮询模式）把 UART1 配到 **921600**（module/os/os_porting.c:766-864）；`initBsp()` 先调它，再按 GIC 控制字 bit0 决定是否 `tx_zynqmp_gic_init()`（:868-885）。ZYNQ7S 不用 `initBsp`，改走 `hardware_setup()`（src/main.c:715-724）。

`l1drv_no_cache_malloc()` 是 `.no_cache` 段的**静态 bump 分配器**：`g_aucL1drvBuff[NO_CACHE_BUFF_LEN]` 放在 `.no_cache` 段（module/os/os_porting.c:999-1001），每次顺序切一段返回，供 DSP TX/RX DMA 缓冲使用（module/l1c/src/l1drv.c:69、81），从而天然免 cache 维护。

### 8.5 核心流程

**启动时序（现行有效路径）**：`main()` 先做平台相关准备（ZYNQ7035：`Xil_MemMap` + MMU domain；ZYNQ7S：`hardware_setup()`、OCM remap、`BootDSP()`；其余：`initBsp()`，src/main.c:703-724）→ `osalOsStart()`=`tx_kernel_enter`（:739）→ `psSwPlatformFunc()` 建队列/信号量/事件，`mem_block_init()` 后按序创建 sdu/rx_rlc/harq/pduRx/log/msg/dmacNw/sdcard 各块池（src/main.c:1208-1340）→ `Dma_Init()`（:1359）→ `at_PktQueueInit()`、`fpga_intr_init()`、`usb/cipher/FileX`（:1375-1386）。任务创建时刻分两种：WIN32 下 `ps_task_init()` 就在 `psSwPlatformFunc()` 末尾调用（src/main.c:1373）；目标板上由 nvm 任务在 NVM/FileX 初始化完成后调用（platform/nvm/src/nvm.c:509），再由 `ps_task_init()` 逐个 `osalTaskCreate`（src/main.c:1005-1102）。

**Global_init.c 的初始化时序与依赖**（函数 → 做的事 → 前置依赖 → 当前状态）：

| 序 | 函数 | 作用 | 依赖 | 状态 |
|---|---|---|---|---|
| 1 | `RF_Init` | 默认 UE 类型/射频平台、1 GHz、AFC 0x7bf，`DSP_RF_Initial` + RX 增益 0x25 + 频率 + AFC + TDD RX 态 | — | `#if 0` |
| 2 | `PHYRX_INIT_CFG_Proc` | 填 RX 初始化表：PDCCH/PDSCH OK 偏移、30 余项时钟门控开关、PRESYNC 中断/完成偏移 0x3370/0x0890 | — | 有效 |
| 3 | `PHYTX_INIT_CFG_Proc` | 填 TX 初始化表：PUSCH/PUCCH/PREAMBLE 加扰偏移、`TX_SHADOW_OS`、DFT 延迟、AN latch、各级 gated clock、DMA 检查点 | — | 有效 |
| 4 | `Miscellaneous_Register_Init` | 对 RX/TX/CS/TOP/CPU_IF 五个软复位寄存器“置位→`nop`→清零”产生复位脉冲，再开 RX/TX/CS/RF/LTE_TOP 时钟与分频 | 必须先于任何 PHY 配置写 | 有效 |
| 5 | `DSP_HW_Interface_Default_Set` | 先调 4；再 `memcpy` 20 余个配置结构体到对应寄存器块（RX/TX_RG、RX/TX_TC、RX/TX_RF、PHYRX/TX_INIT、UE_SPEC、UL_TA、DL_TIMING、RX/TX_COMM、PHY_CH、TX/RX_REG_UPDATE、DL_SUBF、POST_CS、CAPACITY、RX_ENABLE、PUSCH 等），复位 TPU、设 RX 调整定时 0x55c0、写 TX/RX_ERROR_CFG | 依赖 2、3、4 | 有效但无调用者 |
| 6 | `FPGA_Initial` | 调 4；`CLR_BIT(0x90a08000,0/1)` 让 RX/TX 走 RF 直通（绕过 dump 通道）；`SET_REG(0x90100028,1)` | 依赖 4 | 有效，仅被 `#if 0` 中的 7 调用 |
| 7 | `System_Initial` | TTC 计数初始化 → `Variable_Initial` → 可选 `FPGA_Only_Test_Init` → `FPGA_Initial` → `SetDataSource` → `tx_kernel_enter` | 依赖 6、8 | `#if 0` |
| 8 | `Variable_Initial` | 300+ DSP 全局量默认值（SFN=30、100 RB、发射分集、HARQ/PDCCH/CS/Meas/OAM），并调 `HL_Ind_Share_Buffer_Init`、`HL_Cell_Meas_Var_Init`、`CS_RS_Init_Variable`、`Meas_Finetiming_Init`、`NeighborNodeParaInit` | — | `#if 0` |
| 9 | `Interrupt_Initial` | 注册 122 Cell_Search / 123 PDSCH / 124 PDCCH / 125 PreSync / 126 RefTimer（或 `tx_zynqmp_irq_enable`） | — | `#if 0`（现由 `fpga_intr_init` 接管） |
| 10 | `HL/DL/UL/CS/MEAS_Global_HW_Var_Reset` | 各子系统“软复位”钩子：UL 版真正复位 TX core（`ADDR_TX_SFT_RESET` 置 1→`Delay(1000)`→清 0）并重下 PHYTX_INIT/TX_ERROR/PUSCH 配置；CS 版从 `ADDR_TPU_PRES_RSP` 反算 DL timing | 运行期调用 | `#if 0` |
| 11 | `NeighborNodeParaInit` | 32 个邻居默认 BW=100 RB、2 天线 | 被 8 调用 | `#if 0` |
| 12 | `SwitchNodeParaInit(nodeid)` | 切节点时清 CFO/CTO、SNR 历史置 163840、TC/频偏历史、ECH NV RB 置 0x00010001 | 运行期按需 | `#if 0` |

依赖关系的核心是“4 先于 5/6”：软复位与时钟使能是所有 PHY 寄存器写入的前提；2/3 只是纯软件填表，必须在 5 的 `memcpy` 之前完成。

### 8.6 关键全局变量与宏开关

| 名称 | 位置 | 作用 |
|---|---|---|
| `g_memStatsHashTable[1023]` | module/os/os_porting.c:73 | 按申请点聚合的块池统计哈希表 |
| `MEMORY_ALIGNMENT_SIZE(64)` | module/os/os_porting.c:75 | 块池对齐粒度（R5 cache line 32B，PL DMA 需 64B） |
| `BLOCK_CHECK` / `BLOCK_POOL_HEADER_ENABLE` | include/os_porting.h:23、21 | 打开越界哨兵 / 4B 引用计数头 |
| `MULTI_SIZE_BLOCK` | include/os_porting.h:27（已注释） | 关闭 → 每种 `*_BLOCK` 只对应一个尺寸的池，`osalBlockGetApi` 走单池分支 module/os/os_porting.c:663 |
| `PDSCH_INTR_NUM` / `SUB_FRAME_INTR_NUM` | module/os/os_porting.c:888-894 | ZYNQ7S=84/86，其余=136/138 |
| `sfCnt` / `sfCnt_msater` / `schCnt` / `work_st` / `g_isrLocalTtcSnapShot` / `g_subframe` | module/os/os_porting.c:46、904-909 | 1 ms 计数、日志参考时间戳、中断是否已发生、TTC 快照、当前子帧号 |
| `g_aucL1drvBuff[NO_CACHE_BUFF_LEN]` | module/os/os_porting.c:999 | `.no_cache` 段静态缓冲，DSP DMA 用 |
| `_NO_INSTRUMENT_` | include/ps_time_consuming.h:10 | ISR/任务创建等函数免插桩，避免耗时统计失真 |

### 8.7 对外接口（向上/向下/横向）

| 方向 | 接口 | 使用方 |
|---|---|---|
| 向上（被调用） | `mem_block_init`、`osalBlockGetApi/PutApi`、`osalBlockGetAlign/PutAlign`、`osalBlockAddRef`、`osalBlockPoolCreate_cacheLineAligned`、`osaMemBlockPoolStatsDebug`、`osaMemStatsDebug`、`getLogRefTimestamp` | `psSwPlatformFunc`（src/main.c:1250）、pl_log（module/common/src/pl_log.c:337）、AT/MAC/NW/DBG 各任务、`ps_SendMsg`（module/l1c/src/psinterface.c:135）、print task（module/dbg/src/print_task.c:995） |
| 向下（依赖） | ThreadX `tx_*`；`OSALIsrCreate/Enable/Disable`（platform/osal/common/interface/osal_api.h:675-680）；Xilinx `XUartPs_*`；`tx_zynqmp_gic_init` | — |
| 横向 | `SET_REG/GET_REG/SET_BIT/CLR_BIT` 直写寄存器（include/Global_Macro.h:34-37）；`l1drv_reg_write/read`（module/l1c/src/l1drv.c:116-131）；`l1c_sem_give`、`psch_rx_sem`、`log_output_event` | l1c/mac/nw |

**与 DSP/FPGA 的交互方式**可归为四条通道：(1) **MMIO 寄存器**——`SET_REG/GET_REG` 是 `volatile` 指针读写，`l1drv_reg_write/read` 用 `VUINT32*` 直写；(2) **共享内存**——DSP 日志环的控制字在固定地址 `CTRL_WORD_MEM=0xFFFE0000`，读写指针由 PS/DSP 共同维护，`cal_log_count()` 据此判断是否有日志并 `osalEventFlagsSet(&log_output_event,...)`（module/common/inc/trace.h:79-91、340-375）；(3) **中断**——FPGA 以 1 ms 子帧中断与 PDSCH 就绪中断通知 PS，PS 在 ISR 里清中断位并 post 信号量，形成“ISR 只做最小动作 + 任务处理”的分层；(4) **握手/邮箱**——DSP 就绪用单寄存器魔法字 `0xdeadbeef`（`ADR_HL_PHY_EXCEPTION_FLAG_ADDR=0xFFFFFFFC`，module/dbg/inc/exception.h:14；`checkDspInitStatus()` 轮询，src/main.c:2065-2079），`Mailbox_Init()`/`Dma_Init()` 在 Global_init.c 里已被注释（module/os/Global_init.c:905-914），说明本工程用“寄存器 + 中断”替代了传统 mailbox。

### 8.8 阅读要点与代码陷阱

1. **Global_init.c 绝大部分是死代码**：`#if 0` 从 80 行延伸到 325 行、从 805 行延伸到文件尾 1393 行，`Interrupt_Initial`、`System_Initial`、`Variable_Initial`、`*_Global_HW_Var_Reset`、`NeighborNodeParaInit`、`SwitchNodeParaInit`、`DisableAllIrqDebug` 全部不参与编译；有效的 5 个函数只被 include/ps_func_addr_2_name.h:69-73、779-783 的符号表引用（另有一份带绝对地址的映射 `0x4000adf4` 等，:1766-1770），主程序里唯一的 `FPGA_Initial()` 调用已被注释（src/main.c:714）。不要把这里的注释当成实际启动流程。
2. **`l1drv_no_cache_malloc` 溢出分支不返回**：`ulSize==0` 或越界时把 `pulAddress=NULL`，但紧接着无条件重算地址并返回，等于越界指针照发（module/os/os_porting.c:1009-1017）；且无释放接口、`static` 累加无并发保护。
3. **哈希太弱**：只用 `func` 首字符 + 行号，冲突时只打印 `hash error` 并丢弃统计（module/os/os_porting.c:156-163、include/os_porting.h:387-395），同名首字母的调用点会互相“吃掉”计数。
4. **引用计数释放会误报错**：`refCount>0` 时打 `plLog(ERR,"refcount:%d")` 并返回 `TX_NOT_AVAILABLE`（module/os/os_porting.c:1226-1233），而“两个队列共享一块”的正常场景下先释放的一方必然落在这条分支，日志易被误读为泄漏。
5. **两套阈值语义混用**：`mem_block_t.blockThreshNum = maxBlockNum*9/10`（:132-145），`mem_stats_node_t.blockThreshNum = maxBlockNum>>3`（:175），统计打印只用后者。
6. **`Export_RfRx_Data` 把 `==` 写成 `=`**：`(ant_num = 1)` 恒真，双天线分支永远走不到（module/os/Global_init.c:202-205），若将来放开 `#if 0` 需先修。
7. **`FPGA_Initial` 用硬编码地址**（`0x90a08000`、`0x90100028`，module/os/Global_init.c:797-799），与 `DSP_HW_Interface_Default_Set` 的 `ADDR_*` 宏风格不一致；且它的 `DSP_HW_Interface_Default_Set()` 调用被注释（:795），二者不会自动串起来。
8. **块池不阻塞**：`osalBlockGetApi` 全部 `TX_NO_WAIT`，耗尽即 `TX_NO_MEMORY`；pl_log 的失败路径只是 `logPoolFailCnt++` 后静默丢日志（module/common/src/pl_log.c:351-356），现场表现为“日志变少”而非报错。
9. **`osalBlockPutApi` 的 WIN32 分支**在非 `BLOCK_CHECK` 下会引用未声明的 `pMemBlockHead`（module/os/os_porting.c:443-445），依赖 `BLOCK_CHECK` 恒定义（include/os_porting.h:23），属隐性编译约束。
10. **`memStatsList` 只挂不遍历**：`INIT_LIST_HEAD`/`list_add_tail` 建链后全工程无遍历（module/os/os_porting.c:95-180），链表仅是“块属于哪个申请点”的占位记账，真正统计全靠哈希表计数。


---

## 9. L1C 物理层控制与驱动（module/l1c：phyctrl/sysctrl/l1drv/testphy）

### 9.1 职责与定位

L1C 夹在 NW 调度器与自研 PHY（Zynq PL 上的 DSP+FPGA）之间，是协议栈里唯一把「调度语义」翻译成「消息+寄存器」的一层。NW 给出的是按 (superframe, frame, subframe) 查表得到的 `sf_schdl_t{sfType, action, nodeId}`（`module/l1c/src/l1c_sysctrl.c:808`）；PHY 只认两种输入：一条 4 字节对齐的 TLV 配置消息（写进 DSP 共享内存窗口），以及 FPGA 寄存器里的若干 bit 域。

有一条容易看错的分层线：**`l1c_phyctrl.c` 全文没有任何一处直接读写寄存器**（无 `l1drv_` 调用、无 0x9xxxxxxx 字面量），它只调 `l1i_set_sys_param()` 往 TLV 表里填值（`module/l1c/src/l1_interface.c:61`）。真正的搬运落在别处：`l1drv.c`（DSP 窗口与子帧计数）、`l1c_txctrl.c:1235`（`IF_PUSCH_CFG` 直写 0x9000C000）、`os/os_porting.c:967`（把 RX 段地址交给 FPGA）。phyctrl 是「配置语义生产者」，l1drv 是「搬运工」，这个分工是理解本章的第一把钥匙。

| 通道 | 载体 | 方向 | 位置 |
|---|---|---|---|
| 配置消息 | TLV 表 → `l1api_request_create` → `l1drv_write_dsp` | L1C→DSP 共享内存 | `module/l1c/src/l1drv.c:242` |
| 子帧参数 | `IF_PUSCH_CFG_S` memcpy 到 0x9000C000 | L1C→FPGA | `module/l1c/inc/l1drv.h:20` |
| 数据面 | HARQ slice DMA、FPGA RX 段地址 | 双向 | `module/l1c/src/l1c_phyctrl.c:1585` |

上行只有一条：DSP 把 rx_ind 写进共享内存 ping/pong 区，L1C 在毫秒节拍里**主动轮询**长度寄存器并解析，没有接收中断（`module/l1c/src/l1c_sysctrl.c:675`）。

L1C 是硬实时任务：优先级 2、仅次于 timer（`module/include/ps_sw_config.h:130`），每 1ms 必须走完「读时间—算调度—发 TLV」全过程，且配置与数据要在同一子帧内交付，否则 DSP 只能按上一拍配置工作。这正是决策被提前到 n-4/n-3/n-2 三拍的全部原因——留给 MAC 填 PDU 的时间只有 1~3ms。

### 9.2 文件清单

| 文件 | 行数 | 职责 |
|---|---|---|
| `src/l1c_phyctrl.c` | 4040 | PHY 控制主体：TLV 生产、启动/同步状态机、rx_ind 处理、HARQ 切片与 TPC |
| `inc/l1c_phyctrl.h` | 367 | 状态枚举、TPC/HARQ 窗口结构、内部 API 声明 |
| `src/l1c_sysctrl.c` | 1300 | 1ms 节拍分发、DSP 消息收发与 rx_ind 解析、n-3/n-4 调度推进、周期上报 |
| `inc/l1c_sysctrl.h` | 25 | 仅 `l1c_sysctrl_t`（sfn/sf 校验快照）与 4 个原型 |
| `src/l1drv.c` | 322 | 寄存器读写宏、DSP ping/pong 消息窗口、`IF_PUSCH_CFG` 组装、子帧计数 |
| `inc/l1drv.h` | 132 | 地址/缓冲区尺寸宏、`IF_PUSCH_CFG_S`、`l1drv_private_t` |
| `src/testphy.c` | 1152 | 已废弃的 PC 仿真 TLV 录制器（见 9.8） |
| `inc/l1c_common.h` | 291 | 全局 `l1c_t`、dsp tx/rx 位图、功率/MCS 统计结构 |
| `inc/utilities_def.h` | 222 | HARQ/节点上限、TLV 无效值、字节序宏、子帧数据类型枚举 |

与本章强耦合但另章负责的四个文件是 `l1c_txctrl.c`、`l1crx_task.c`、`l1_interface.c`、`psinterface.c`：本章只在接口边界处点到，不展开其内部实现。

### 9.3 关键数据结构

| 结构 | 关键字段 | 用途 | 出处 |
|---|---|---|---|
| `l1c_t` | `frame/subframe/superframe`、`action_n3/n4`、`subframe_structure_n3/n4`、`nodeid_n2..n4`、`txbuffer[2]`、`dsp_command/dsp_rx_cmd`、`stIFPUSCHCfg` | 全 L1C 唯一调度上下文，n-4 预置、n-3/n-2 使用 | `module/l1c/inc/l1c_common.h:179` |
| `l1c_phyctrl_t` | `phyctrl_mode`、`phy_next_msg`、`phy_fail_count` | 启动/同步状态机的两个指针 | `module/l1c/inc/l1c_phyctrl.h:97` |
| `l1drv_private_t` | `txfpgaBuffUnitTb[2]`、`dspTxDmaBuff/dspRxDmaBuff`、`rxForfpgaWriteAddr` | 记录当前 DMA 缓冲地址，交给 FPGA/DSP | `module/l1c/inc/l1drv.h:101` |
| `IF_PUSCH_CFG_S` | `ulPuschEncBaddrTb0/1`、`sonPcchSymBitmap:28`、`sonPschTbNum:1`、`ulPuschEncDmaStart:1` | 上行 PSCH 的 FPGA 描述符 | `module/l1c/inc/l1drv.h:81` |
| `l1c_sysctrl_t` | `subframe_check/frame_check` | 记录上一拍时间，用于发现丢中断 | `module/l1c/inc/l1c_sysctrl.h:13` |
| `sliceAllocator_t` | `free_slices[1024]`、`stack_top`、`slice_bitmap` | HARQ PDU 切片 LIFO 分配器 | `module/l1c/inc/l1c_phyctrl.h:114` |
| `l1cTpcManage_t` | `tpcUlDlSyncTick`、`peerTpcMan[32]`、`tpcRes[32]` | 闭环/开环功控时钟与每节点状态 | `module/l1c/inc/l1c_phyctrl.h:235` |

`l1c_t` 里的 `nodeid_n2/n3/n4`、`subframe_datatype_n2..n4`、`action_n3/n4`、`subframe_structure_n3/n4` 不是冗余字段，而是一条三拍流水线的寄存器堆：n-4 预调度写 `*_n4`，进入 n-3 时整体前移（`update_subframe_schedule_n3n4`，`module/l1c/src/l1c_sysctrl.c:815`），n-2 再把节点号与数据类型抄到 `*_n2` 供接收配置使用。任一拍漏拷，都会让某一拍拿着旧值下发配置。

功率与 AGC 是四条相互独立的路径：初始发射功率随节点配置下发（`node_specific_config.tx_power`），AGC 参考电平走 `agc_ref`，增益表分两级下发（`ENUM_TLV_GAIN_TABLE_CONFIG0/1`），动态功控则由 `g_l1cTpcMan` 按每节点开环 `openLoopVal`/闭环 `closeLoopVal` 折算成 `tx_power_ctrl_tlv_t`（`adjust_txPwr_dB`+`ctrl_type`）。注意当前配置是 `L1_CTPC_EN=0`、`L1_OTPC_EN=0`、`TX_PWR_FIXED=1`，即闭环/开环全关、只走固定功率，`tx_adaptive_pwr_ctrl` 在 `txPwrFixMode==e_TX_PWR_VAL_FIXED` 时会直接返回（`l1c_phyctrl.c:884`）；功率上下限为最大 27dB、衰减 0~89dB（7100 平台最小 30dB）（`:949`）。

时间基准来自一个位域联合体，语义是「采样号 / 子帧号 / 帧号同处一个 32 位寄存器」，这解释了为什么 L1C 只读子帧号、帧号靠软件自增：

```c
/* module/l1c/src/l1drv.c:300 */
typedef union { u32 st; struct{
    u32 Sample_Number : 15;  u32 Sub_Frame_Index : 4;
    u32 Frame_Index   : 10;  u32 Rsv : 3; }; } DL_TIMER_STRU;
...
dltimer.st = l1drv_reg_read(LTEUE_SYS_SUBFRAME_REG);   /* 0x9010F018 */
return dltimer.Sub_Frame_Index;
```

### 9.4 关键函数与调用关系

**A. 驱动层（l1drv.c）**

| 函数 | 行 | 说明 |
|---|---|---|
| `l1drv_reg_write` / `l1drv_reg_read` | 116 / 126 | 把地址强转 `VUINT32*`（volatile u32）直接解引用，无屏障、无返回值检查 |
| `l1drv_buffer_init` | 56 | 申请 DSP TX(512B)/RX(1024B) 无 cache 缓冲；PC_TEST 下退化为静态数组 |
| `l1drv_prepare_fpga` | 149 | 把 TB 地址/长度、TB 数、PCCH 符号位图、DMA 启动位填进 `l1c.stIFPUSCHCfg` |
| `l1drv_write_dsp` | 242 | 按子帧奇偶选 ping/pong，写偏移/长度寄存器后临界区 memcpy 报文 |
| `l1drv_get_sys_subframe` | 312 | 读 0x9010F018 取 `Sub_Frame_Index`（PC_TEST 返回 `g_testsfn%10`） |

```c
/* module/l1drv/src/l1drv.c:258 —— 两写一拷即「发一条消息给 DSP」 */
if (L1DRV_PING == ulDspPingPongFlag) ulDspOffsetSize = 4;
else ulDspOffsetSize = 4 + 4 + DSP_TX_DMA_BUFF_SIZE;
l1drv_reg_write(LTEUE_DSP_TX_BASE, ulDspOffsetSize << 16);
l1drv_reg_write(LTEUE_DSP_TX_BASE + ulDspOffsetSize, ulLength << 16);
/* 临界区 */ memcpy((void*)(LTEUE_DSP_TX_BASE + ulDspOffsetSize + 4), buf, ulLength);
```

**B. 配置 TLV 生产（phyctrl）**：`set_data_rx_config_tlv`:1111（n-2 下行接收）、`set_subframe_structure_type_tlv`:1150（n-3 子帧结构与收发类型）、`set_channel_control_tlv`:1412（DETACHED / DL_SYNCHRONIZED / DL_UL_SYNCHRONIZED 三态）、`set_node_specific_config_tlv`:1425（天线/带宽/节点号/AGC 参考/初始功率/AFC/网络 ID）、`set_rf_config_tlv`:1450、`set_gain_table0/1_tlv`:1476/1491、`set_node_search_control_tlv`:1506、`set_fast_lock_tlv`:1523、`set_init_interference_tlv`:1542、`set_dsp_reset_tlv`:1575、`set_tx_pwr_ctrl_config_tlv`:866。

**C. 状态机与调度（phyctrl）**：`l1c_phyctrl_init`:1019、`l1c_msgctrl_phy_start_hdl`:2809、`l1c_msgctrl_start_search_node_hdl`:2905、`l1c_msgctrl_start_beacon_tx_hdl`:3013、`update_subframe_structure`:1361、`l1c_tx_preschedule_process`:2502、`l1c_rx_preschedule_process`:2745、`l1c_set_rx_config`:2771、`send_subframe_tx_ind`:2100、`tx_adaptive_pwr_ctrl`:884 / `tx_abs_pwr_set`:913、`dma_config`/`dma_trigger_transfer`:989/1006。

**D. rx_ind 处理（phyctrl）**：总入口 `l1c_phyctrl_rxind_dsp_hdl`:3777 按位图逐项调 `start_cfm`:3291、`nodeinfo`:3313、`meas_report`:3426、`rf_status_check`:3508、`node_syn_status`:3669、`harq_ack_lost`:3717；`phy_err_report`:3710 与 `nodesearch_stop`:3500 为空实现。

**E. 节拍与系统控制（sysctrl）**：`l1c_sysctrl_interrupt_hdl`:1020、`l1c_sysctrl_process_msg_queue`:262、`l1i_send_dsp`:424、`l1_dsp_tx_dma_start`:390、`l1_dsp_sendCaliCmd`:406、`l1i_dsp_rx_dma_start`:675、`l1_dsp_rx_dma_end`:487、`l1c_sysctrl_dsp_rx_ready_hdl`:727、`l1c_sysctrl_update_timing`:79、`update_subframe_schedule_n3n4`:808、`l1c_sysctrl_schedule_dl_sync`:865 / `_dlul_sync`:893 / `_dsp_init`:951、`l1c_send_period_measment_report`:107、`l1c_send_stat_pdu_report`:172。

**F. testphy.c**：无有效函数（见 9.8）。

按命名即可归类：`set_*_tlv` 是纯配置生产者（不校验硬件、只置 `config_req`），`l1c_msgctrl_*_hdl` 是上层消息入口，`l1c_phyctrl_*_hdl` 是 rx_ind 处理器，`l1c_sysctrl_*` 负责节拍与收包，只有 `l1drv_*` 这几个函数真正碰硬件。

### 9.5 核心流程

**9.5.1 每毫秒主循环**：FPGA 子帧中断（IRQ 138 / ZYNQ7S 为 86）→ `isr_sub_frame_proc` 清 `0x90100080` bit1、读子帧号、`l1c_sem_give()`（`module/os/src/os_porting.c:913`）→ l1c Task 等到 `l1_sem` 后进入 `l1c_sysctrl_interrupt_hdl()`（`module/l1c/src/l1c_task.c:332`），顺序固定为：按 `phyctrl_mode` 归档调度 → 处理 l1cQ 消息 → `l1i_send_dsp()` 把本拍累积的 TLV 装成一条 `ENUM_L1API_CONFIG_REQUEST` 发出（`l1c_sysctrl.c:1020-1061`）。发送优先级是 start > stop > config，互斥于同一子帧（`l1c_sysctrl.c:429-450`）。

**9.5.2 启动与同步状态机**：`phy_next_msg` 与 `phyctrl_mode` 构成「等什么消息 / 到哪一步」的双指针（`l1c_phyctrl.h:35-60`）。

| 触发 | 处理 | 迁移 |
|---|---|---|
| APP_L1C_START_REQUEST | 置 `start_req`，读本地节点 ID/带宽/HARQ 进程数 | → WAIT_START_CFM |
| rxind START_CONFIRM | 下发 RF_CONFIG、NODE_SPECIFIC、CHANNEL_CONTROL(DETACHED) | → WAIT_RF_STATUS_CFM / DSP_START（`:3291`） |
| RF_STATUS=RF_CONFIG / RF_CONFIG_GAIN | 依次下发 gain table0 / table1 | → SETTING_RF（`:3564-3588`） |
| RF_STATUS=RF_OPENED | 置 RF_CONFIG_DONE，向 APP 发 `L1C_APP_DSP_STARTED`、向 NW 发 `L1C_NW_SYS_POWER_ON` | → NO_MSG（`:3522`） |
| NW_L1C_NODE_SEARCH_START | CHANNEL_CONTROL(DETACHED)+NODE_SEARCH_CONTROL(START) | → WAIT_INIT_NODE_INFO（`:2905`） |
| rxind NODE_INFO | 打包 `L1C_NW_NODE_INFO_RECEIVED` 给 NW | → WAIT_NODE_SYNC（`:3313`） |
| rxind NODE_SYN_STATUS=IN_SYNC | 用 DSP 报的 sfn/sf 覆盖本地，置 `is_first_dlsync_sfn` | → DL_SYNC（`:3669`） |
| 下一拍检测到该标志 | CHANNEL_CONTROL(DL_UL_SYNCHRONIZED)，重置 TPC/MCS 统计 | → DL_UL_SYNC（`l1c_sysctrl.c:749`） |
| NW_L1C_START_BEACON_TX（主节点） | 跳过 DL_SYNC 直接 DL_UL_SYNC | → DL_UL_SYNC（`:3013`） |

关键点：**小区/节点同步的权威时钟来自 DSP**。搜网时 DSP 上报每个候选的 `pci`（即 node id）、`celltiming`(Ts)、`norm_rssi/noise` 与 MIB（带宽/sfn/nodetype/networkid），L1C 原样转给 NW（`l1c_phyctrl.c:3337-3343`）；DL 同步后每个子帧的 sfn/sf 由 `ENUM_IND_SFN_SF_REPORT` 校准，`frame_check` 不符即整体重置帧号（`l1c_sysctrl.c:455-484`）。上行定时由 NW 下发 `ENUM_TLV_TIME_ADJ_CONFIG`（TA 范围 ±30720，正为推迟，`module/l1c/inc/l1_interface.h:187`）。

**9.5.3 n-4/n-3/n-2 三拍流水**：n-4 预调度决定「发不发、发多少」——`l1c_tx_preschedule_process` 判断 n 是否为本地 TX 时机（beacon/控制/数据，且拓扑连接有效），算 special PSCH 反馈大小、RA type、MCS 与最大 TB，再 `send_subframe_tx_ind` 通知 MAC_TX 填 PDU（`l1c_phyctrl.c:2502`、`:2100`）。n-3 决定「这一拍是什么结构」——`update_subframe_structure` 归一化 `subframe_tr_type` 为 TX/RX/MEASMENT/NO_TX_RX，并算出 n+3 的 frame/subframe/superframe 交给 `set_subframe_structure_type_tlv`（`:1361-1409`）。n-2 决定「怎么收」——`l1c_set_rx_config` 若见 `phy_rx_flag`，下发目标 fn/sfn、数据类型、源节点、`rx_window_ta`、`pa/pb`（`:2771`、`:1111`）。同一拍内所有 TLV 由 `config_req` 汇总，最后一次性发出。

子帧结构本身由 8 张符号位图描述：一个子帧 14 个符号、每符号 2 bit（0:GAP、1:PSCH、2:PCCH、3:AGC），对应 OneGP/TwoGP/SixGP/ZeroGP 各带/不带 AGC 的 8 种结构，随 `IF_PUSCH_CFG` 写给 FPGA（`module/l1c/src/l1drv.c:145`、`module/l1c/inc/l1_interface.h:228`）。

```c
/* module/l1c/src/l1drv.c:146 —— 按 sfStruType(0~7) 选符号位图 */
static u32 sulPcchSymBitmap[8]={0x155555B,0x1555559,0x55555B,0x555559,
                                 0x555B,0x5559,0x555555B,0x5555559};
```

**9.5.4 测量与上报**：DSP 每 PSCH 接收点报 `ENUM_IND_MEASUREMENT_REPORT`，`l1c_phyctrl_meas_report_hdl` 按 `itemBitmap` 逐项落 `g_meas_report_table`——cqi/ri、snr0/1、rssi0/1、rsrp0/1、agc，均为 Q(16.2)（`module/l1c/inc/l1_interface.h:507`）。命中 `rxWinAdj` 或 `snr` 时立刻向 NW 发 `L1C_NW_MEASUREMENT_REPORT` 做预同步（`l1c_phyctrl.c:3373`）；周期性上报由 AT 配置的 bitmap+interval 驱动，`l1c_send_period_measment_report` 把窗口内累积值打成 `L1C_APP_CHANNEL_QUALITY_REPORT` 并清零（`l1c_sysctrl.c:107`）。SNR 同时是 MCS 选择与闭环功控的输入。

**9.5.5 数据面与异常路径**：发送方向上，MAC 填好的 PDU 通过 `txbuffer[]` 交给 L1C，重传时 `copyHarqSliceToTxBuffer` 用 DMA 把 HARQ 切片成批搬进 TX 缓冲（`l1c_phyctrl.c:1585`）；接收方向上，L1C 提前把 `rxForfpgaWriteAddr` 写进 `RX_FPGA_SEG_REG`，FPGA 三个 TTI 后把 PDU 直接写进该地址（`os_porting.c:967`），L1C 再读 PHICH/PDSCH 控制字判定 CRC 与有效性。异常有两条：PHY 侧异常置位 `gulPhyExceptionFlag` 后，L1C 直接跳过整轮 rx_ind 处理（`l1c_sysctrl.c:730`）；DSP 需软复位时 `l1c_set_dsp_reset` 下发 `ENUM_TLV_DSP_RESET_CONFIG` 并把状态机退回 INIT，等 `dsp_reset_ready` 再重走 RF 配置（`l1c_phyctrl.c:3108`、`:3609`）。

### 9.6 关键全局变量与宏开关

| 名称 | 值 | 含义 |
|---|---|---|
| `MAX_SUBFRAME_NUM` / `MAX_FRAME_NUM` | 10 / 32 | 1 子帧=1ms、1 帧=10ms、superframe=320ms（`utilities_def.h:70`） |
| `bw_table[4]` | {25,50,100} | `bw_index`→PRB 数，即 5/10/20MHz（`l1c_phyctrl.c:33`） |
| `MAX_HARQ_PROC_NUM` / `MAX_NODE_NUM` | 64 / 32 | HARQ 进程与节点上限，63/31 为无效 ID（`utilities_def.h:18`、`sys_common.h:12`） |
| `TOTAL_NUM_OF_HARQ_SLICE_BUFF` | 1024 | HARQ PDU 切片池（`ps_sw_config.h:184`） |
| `LTEUE_DSP_TX_BASE` | 0xFFFFF000 / 0xFFFFC000 | DSP 共享内存基址，按 `ZYNQ7S` 分档（`l1drv.h:28`） |
| `DSP_TX/RX_DMA_BUFF_SIZE` | 512 / 1024 | 单条上行/下行消息上限（`l1drv.h:25`） |
| `NO_CACHE_BUFF_LEN` | 192KB | `.no_cache` 段，供 DMA/FPGA 直访（`l1drv.h:47`） |
| `L1_CTPC_EN` / `L1_OTPC_EN` / `TX_PWR_FIXED` | 0 / 0 / 1 | 闭环/开环功控全关，默认固定功率（`l1c_common.h:30`） |
| `ANTI_INTERFERE`/`COEXIST_OPTI_EN`/`DYN_SF_SCHDL`/`PC_TEST` | 编译期 | 抗干扰、共存、动态子帧、PC 仿真 |

全局变量：`l1c`（唯一上下文，`l1c_task.c:26`）、`l1c_phyctrl`（`l1c_phyctrl.c:84`）、`l1c_sysctrl`（`l1c_sysctrl.c:42`）、`l1drv_private`（`l1drv.c:22`）、`g_harqSliceBuffer/g_harqSliceAllocator`、`g_harqFbWinCtrl[32]`、`g_sharedPduBuffer[4][2]`、`g_rxSourceNode[10]`、`g_l1cTpcMan/g_l1cTxPwrCtrl`、`g_l1_mcs_statistic_*`。

带宽有两套索引：`bw_index` 用于数据子帧（PRB 数由 `bw_table` 映射），`ctrl_bw_index` 用于 beacon 与控制子帧（`set_node_specific_config_tlv` 分别下发 `tx_bw`/`ctrl_bw`）；beacon 与 `SF_TX_CTRL_DATA` 的 RBG 位图取自 `ctrl_bw_index`，其余子帧取 `bw_index`（`l1c_phyctrl.c:2659-2664`）。`l1c_init` 里把两者都置成 0x07「20M」，但 `bw_table[4]` 只有 3 个初值，索引 3 会取到 0——这个默认值必须被 app 的 `PS_DEFAULT_CONFIG` 及时覆盖（`l1c_task.c:243`）。

### 9.7 对外接口

| 方向 | 接口 | 说明 |
|---|---|---|
| 向上(APP) | START_REQUEST、PS_DEFAULT_CONFIG、DSPLOG/DSP_PRIVATE_REG、STATISTICS、SET_FIX_MCS/POWER | 在 `l1c_sysctrl_process_msg_queue` 统一分派（`l1c_sysctrl.c:276-331`） |
| 向上(NW) | NODE_SEARCH_START、START_BEACON_TX、TA_ADJUST、SUPERFRAME_UPDATE、INTERFERENCE_DETECT | 同上；反向上报 NODE_INFO/MEASUREMENT_REPORT/SYS_POWER_ON |
| 向下(PHY) | `l1i_set_sys_param`、`l1drv_reg_read/write`、`l1drv_prepare_fpga`、`l1drv_write_dsp`、`Dma_Data_Transfer` | 见 9.1 三通道 |
| 横向(MAC) | `L1C_TX_SF_TX_IND`、`L1C_TXMAC_TTI_IND`、`txMacDataEntryMsg` | n-4 通知 MAC 备数据（`l1c_phyctrl.c:2721-2738`） |
| 横向(OS) | `l1_sem`、`psch_rx_sem` | 子帧中断给 l1c，PDSCH 就绪给 l1cRx |

### 9.8 阅读要点与代码陷阱

1. **l1drv.c 里没有 `MAC_TX_DMA_ID`/`MAC_RX_DMA_ID`**。这两个 ID 定义在 `module/include/ps_sw_config.h:104`（`DMA_SRC_T`），使用者是 `tx_mac_task.c:1083`/`rx_mac_task.c:229`（`dmaId<<8`）；L1C 自己的 DMA 实例是 `Dma_Instance_Create` 出来的 HARQ 搬入/搬出两路（`l1c_phyctrl.c:1040`）。把两者混为一谈会读错数据面。
2. **`testphy.c` 全部有效代码被禁**：第 23 行 `#if 0` 到第 658 行 `#endif` 包住 `L1C_Dummy_CaseRx20002`，第 707 行 `/*` 到文件尾 `*/` 注释掉 `L1C_Dummy_CaseRx1001` 与 `writeTlvBin`；全工程除 `l1c_task.h:12` 的声明外无调用者，它不是产测/自检代码。其用途是 Windows 仿真下按子帧号手工拼 TLV 并 dump 成 `caseRx1001.bin` 供比对；该能力现由 `module/simu/src/simu_common.c:2203` 的 `test_add_dsp_rxind_sfn_sf_report` 承担。
3. **l1c_sysctrl 不负责时钟/温度/版本**：温度在 `module/src/main.c:998`（XADC），版本号只有 `rxind_start_confirm_t.version_number[5]` 预留而处理函数只取 `node_category`（`l1_interface.h:455` vs `l1c_phyctrl.c:3300`）。sysctrl 的真实职责是毫秒节拍 + DSP 消息泵 + rx_ind 解析。
4. **`l1c_sysctrl_interrupt_hdl` 有两份实现**，旧的一份在 `#if 0`（`l1c_sysctrl.c:1068-1213`），字段名（`subframe_structure_type`）已与新 `l1c_t` 不符，读旧版会被误导。
5. **`l1c_sysctrl_schedule_init_node_search` 是死代码**（`:961`），无任何调用者；且其 `target_frame`/`target_subframe` 两个局部变量算反后传给 `set_subframe_structure_type_tlv`（`:977-985`），与正确写法（`module/l1c/src/l1c_phyctrl.c:1402`）对照，疑似遗留 bug。
6. **增益表实际下发全 0**：`set_gain_table0/1_tlv` 里填表 memcpy 被注释掉，只发一个 `{0}` 结构（`l1c_phyctrl.c:1484-1501`），AGC 实际依赖 DSP 缺省。
7. **ping/pong 错拍**：TX 用 `l1c.subframe & 0x1`（`l1drv.c:244`），RX 用 `(l1c.subframe + 1) & 0x1`（`l1c_sysctrl.c:683`），读的是上一拍的 rx_ind，改时序时必须成对改。
8. **长度校验很硬**：DSP TX 报文长度必须 4 字节对齐且 ≤512B，否则整包丢弃只打日志（`l1drv.c:247-252`）；DSP RX 长度 >1024 或非 4 对齐同样丢弃（`l1c_sysctrl.c:702`）。
9. **`superframe` 只由软件维护**，仅在 `subframe==0 && frame==0` 时自增，DSP 不报 superframe（`l1c_sysctrl.c:95-103`、`:476`）；`l1c_sysctrl_t` 只做校验快照，不纠偏。
10. **头文件保护宏写错**：`l1c_sysctrl.h` 第 7 行判 `L1C_SYSCTRL_H`、第 8 行却 `#define L1C_STSCTRL_H`，重复包含不会被拦住（目前只放声明，暂不出事）。
11. **采样率无宏**：全工程未见采样率定义，只能由 TA 上限 ±30720（±1ms）与 `roottiming` ±307200（±10ms）反推基带 30.72Msps，属推断而非代码事实。
12. `phy_fail_count`/`ns_fail_count` 只被赋值清零，从未参与判断（`l1c_phyctrl.c:1023-1024`、`:3036-3037`），是未完成的失败重试机制。
13. **同名函数两套实现靠 `SLICE_DEBUG` 切换**：`sliceAllocator_init/alloc_batch/free` 在 `l1c_phyctrl.c:3815` 与 `:3955` 各有一份，宏为 1 时用带位图校验的调试版，否则用精简版；`getmaxRbNum` 也有一份被块注释掉的旧版（`:967`）。读时先确认宏取值。


---

## 10. L1C 收发链路与接口（module/l1c：txctrl/rx_task/l1_interface/psinterface）

### 10.1 职责与定位

L1C 是 PS 侧（Cortex-R5）唯一直接面对 DSP/FPGA 的实体：把 MAC/NW 的「这一子帧发给谁、多大 TB、几个 PDU」翻译成 TLV + 寄存器 + 内存 DMA，再把 FPGA 的 `NODE_RX.indication` 翻译成 MAC 的 PDU 指示与 HARQ 反馈。**模块内部没有 TXOP 仲裁者**，发送机会来自 NW 调度器，L1C 只在 n-4 拿到 schedule 后做预调度、n-3 组包、n-2 交 FPGA。代码里通篇用 `n-3`/`n-4` 前缀标注函数（如 `module/l1c/src/l1c_txctrl.c:2263` 的 `<<<N-3>>>`），这是读本模块的第一把钥匙。

四个入口的分工：

| 入口 | 实体 | 唤醒源 | 职责 |
|---|---|---|---|
| `l1cTaskEntry` | l1c Task（ID1，prio2） | 子帧 ISR → `l1_sem` | 1ms 时隙驱动：n-3/n-4 调度、TLV 下发、drain `l1cQ`、周期上报（`module/l1c/src/l1c_task.c:296,332,339`） |
| `l1cRxTaskEntry` | l1cRx Task（ID2，prio3） | PDSCH-ready ISR → `psch_rx_sem` | 读解调结果寄存器、切 ping-pong、DMA、解析、上送 rxMacQ（`module/l1c/src/l1crx_task.c:2589,2619,2626`） |
| txctrl 发送链路 | `l1c_txctrl.c`，**非独立任务**，由 l1cTask 在 n-3 调起 | 同上 | PDU 组包、HARQ 分配/重传、PRB bitmap、DMA 提交（`module/l1c/src/l1c_sysctrl.c:924`） |
| 接口层 | `l1_interface.c` + `psinterface.c`，库函数 | 各任务直接调用 | TLV 打包、DSP/FPGA 报文构造、跨任务消息路由 |

两个 ISR 是两个任务的唯一驱动源（属 os 层，此处只作入口说明）：
`isr_sub_frame_proc`（子帧中断 138/86）→ `l1c_sem_give()`（`module/os/os_porting.c:913,923`）；
`isr_pdsch_proc`（PDSCH 中断 136）→ 写 `RX_FPGA_SEG_REG` 告知 FPGA 下一帧写入地址，并 `osalSemPost(&psch_rx_sem)`（`module/os/os_porting.c:892,956,967,971`）。

| 时刻 | 动作 | 证据 |
|---|---|---|
| n-4 | 取 NW 调度 → `send_subframe_tx_ind` 发 `L1C_TX_SF_TX_IND` → 轮转 `tx_buffer_id` | `module/l1c/src/l1c_sysctrl.c:822`、`module/l1c/src/l1c_phyctrl.c:2100,2146,2339` |
| n-3 | `l1c_prepare_tx_to_fpga()` 组包 + `l1drv_prepare_fpga()` | `module/l1c/src/l1c_txctrl.c:2263,2476` |
| n-2 | `configPschToFpga()` 把 `IF_PUSCH_CFG` memcpy 到 `0x9000C000` | `module/l1c/src/l1c_txctrl.c:1230` |
| n | FPGA 依据 `ulPuschEncDmaStart` 自取 buffer 发射 | `module/l1c/src/l1drv.c:165` |

ISR 只做「清中断 + 给信号量 + 写一个寄存器」这类微秒级动作，全部协议处理都被推到任务上下文，这是本模块能在 1ms 节拍下不丢 TTI 的前提（`module/os/os_porting.c:913-936`）。同一 TTI 内 L1C 要完成：取 NW 调度→算 TB/MCS→选 HARQ→拷 DMA→打 TLV→发消息给三个对端，任一步耗时超预算都会表现为「TB 发不出去」而非报错，因此调试时常需要用 `ttcNxtSfBorder` 一类时间戳判断是协议问题还是预算问题。

### 10.2 文件清单

| 文件 | 行数 | 内容 |
|---|---|---|
| `module/l1c/src/l1c_txctrl.c` / `inc/l1c_txctrl.h` | 2564 / 58 | 发送链路：TB/MCS 计算、PRB bitmap、DCI、HARQ 表、DMA 提交；头文件只有 9 个函数原型 + 常量表（`module/l1c/inc/l1c_txctrl.h:48-56`） |
| `module/l1c/src/l1crx_task.c` / `inc/l1crx_task.h` | 2630 / 204 | 接收链路、HARQ 反馈解析、干扰测量（ADA-BLER、fast/slow meas）；头文件为算法开关与测量结构 |
| `module/l1c/src/l1c_task.c` / `inc/l1c_task.h` | 379 / 16 | 任务体、`l1c_init`、TLV 参数表初始化 |
| `module/l1c/src/l1_interface.c` / `inc/l1_interface.h` | 426 / 678 | TLV 表 + `l1i_set_sys_param` + `add_tlvs` + `l1api_request_create`；头文件为 TLV/报文结构集合 |
| `module/l1c/src/psinterface.c` / `inc/psinterface.h` | 268 / 1231 | 全系统消息 ID 枚举、各消息结构体、`ps_SendMsg`；.c 仅 268 行，几乎全是声明 |
| `module/l1c/inc/interfacebase.h` | 121 | **全文被 `#if 0` 包住**（`module/l1c/inc/interfacebase.h:6,118,119`），无任何 TU 包含它，已是死文件 |

### 10.3 关键数据结构

| 结构 | 位置 | 关键字段与用途 |
|---|---|---|
| `l1c_t l1c` | `module/l1c/inc/l1c_common.h:179`，`module/l1c/src/l1c_task.c:26` | 全局 SIB：`subframe_tr_type`、`subframe_structure_n3/n4`、`nodeid_n3/n4`、`tx_buffer_id`、`txbuffer[2]`、`tbs_size[2]`、`mcs[2]`、`rv[2]`、`tx_harq_id[2]`、`phy_tx_flag/phy_rx_flag`。全部按 n-4 写、n-3 读的方式流转 |
| `Shared_Pdu_Buffer_Info` | `module/l1c/inc/psinterface.h:1059` | TX MAC ↔ L1C **共享 PDU 槽**：`status`(PDU_CLEAR/SETED/DELAY)、`type`(BEACON/CONTROL/DATA)、`numTbDciR`、`tbMaskforDciR`、`bufferId`、`pdu_size[2]` |
| `Harq_tx_info` / `Harq_tx_table` | `module/l1c/inc/psinterface.h:1113,1151` | 每目标节点一张表：`tx_num`、`inUse`、`next_operation`(WAIT_FEEDBACK/WAIT_RETX)、`rv_index`、`ndi`、`mcs`、`raType`、`RbStart/RbLen`、`lastTxXfn`、`dataBuffer`（切片列表）、`txLocked` |
| `Harq_Feedback` | `module/l1c/inc/psinterface.h:1154` | 每节点 2×u64 的 ACK/NACK/DTX 位图 + `new_fb_mask`，接收侧写、发送侧读 |
| `psch_ctl_reg_t` | `module/l1c/inc/l1c_common.h:142` | 解调结果寄存器（union）：`msg_size`、`harqId/harqIdExt`、`tb1/tb2/special_psch_valid`、各自 `crc`、`tb1/tb2_discard`、`isRetx` |
| `psch_data_head_t` | `module/l1c/inc/l1_interface.h:610` | FPGA 回写的 RX 头：`sfn/fn`、`special_psch_offset/len`、`tb1_off/len`、`tb2_off/len` |
| `subframe_config_t` | `module/l1c/inc/l1_interface.h:379` | 每 TB 的 64B 子头：`size_of_tb`、`mod_scheme`、`prb_bitmap0..7`、`rt_mat_st_position`、`ncb0/1`、`seg_cd_blk_b4_tb_enc` |
| `node_sys_param_t` | `module/l1c/inc/l1_interface.h:90` | TLV 槽：`type/tag/length/flag/data`，`flag` 是「本子帧是否要下发」的脏标志 |
| `l1_param_t` / `sidb_t` | `module/l1c/inc/l1_interface.h:637,663` | DSP 上报报文的**预分配接收槽**（`curr_node_info`、`curr_meas_report[2]`、`curr_subframe_config[2]`…），由 `l1_param_init` 一次性 `pl_malloc`（`module/l1c/src/l1c_task.c:216-227`） |
| `L1C_TX_SF_TX_IND_MSG_S` | `module/l1c/inc/psinterface.h:698` | 下行给 TX MAC 的填包邀请：`tbBitmap`、`pduBufferid`、`maxTbSize`、`pduBuffer[2]`、`ttcNxtSfBorder` |
| `L1C_RX_SF_RX_IND_MSG_S` | `module/l1c/inc/psinterface.h:551` | 上送 rxMacQ：`frame/subframe`、`tb_num`、`lengthTB1/2`、`discardTB1/2`、`pPayloadTB1/2`、`dmac_l1c_buffer_p` |
| `psch_rx_prescheinfo` | `module/l1c/inc/l1c_phyctrl.h:105` | RX 预调度记录 `g_rxSourceNode[10]`：`node_index`、`isDataSf`、`isRx` |

两个 TB 的原始数据槽是 `l1c.txbuffer[0/1]`，其内容 = `subframe_config_t` 子头 + PDU 区；L1C 只写子头，PDU 区由 MAC 填（`module/l1c/src/l1c_txctrl.c:1380`，邀请时给的是 `l1c.txbuffer[i] + sizeof(subframe_config_t)`，`module/l1c/src/l1c_phyctrl.c:2113`）。这是 L1C 与 MAC 之间最关键的**零拷贝契约**：谁写哪一段、谁负责刷 cache，都靠这一个偏移量约定。

### 10.4 关键函数与调用关系

| 分组 | 函数（行号） | 说明 |
|---|---|---|
| TB/MCS | `getCapability`(214)、`getMaxTbsize`(249)、`reCalcTbSize`(506)、`reCalcTbSizeControl`(387)、`CalcTbSize`(603)、`getHarqFbTbsize`(181)、`getMaxMcsSnr`(1018) | 由 TS 36.213 TBS 表 + 每 RB RE 数折算，返回 byte；MCS 会被向下回退直到装得下 `pdusize` |
| PRB 映射 | `fillPrbBitmapType0`(616)、`fillLocalizePrbBitmapType2`(671)、`fillDistributePrbBitmap`(718) | 把 `rbgBitmap` 或 `rbStart/rbLen` 摊成 `prb_bitmap0..7` |
| 子头 | `l1c_subframe_header_set`(728) | 填 TB size、调制阶数、RV 起始位置、ncb、E bitmap |
| 组包 | `prepare_pdu_to_tx_buffer`(1304) | 唯一把子头写进 `txbuffer[]` 并登记 `txfpgaBuffUnitTb[]` 的地方 |
| HARQ | `determineNewHarqId`(1925)、`updateNewTxParatoHarqInfo`(2034)、`updateReTxDciConfig`(2102)、`updateNewTxInfoForDci`(2188)、`updateDciS`(2170)、`allocatedSliceBuffer`(1795)/`allocatedSliceBuffer2tb`(1836) | 新传找空闲 HARQ 并切片；重传从 HARQ 表取 mcs/ndi/rv |
| 主链 | `l1c_prepare_tx_to_fpga`(2263)、`l1c_prepare_fbonly_to_fpga`(2486)、`configPschToFpga`(1230)、`clear_pdu_buffer_status`(1244) | 每 TTI 的发送总入口 |
| 接收 | `l1c_pdsch_interrupt_hdl`(2427)、`l1c_rxctrl_buf_switch`(1570)、`l1c_rxctrl_fpga_dma_start`(2213)、`l1c_rxctrl_specialpsch_hdl`(2047)、`l1c_rxctrl_rxind_fpga_hdl`(2096) | 任务体内的一次完整收包 |
| 反馈 | `fill_harq_feedback_table`(2305)、`decode_feedback_and_update_harq_process`(1926)、`updateHarqTableByFeedBack`(1871)、`update_harq_process_dtx`(2004) | 解析对端 special PSCH，回写 `g_harqinfo` 与重传需求 |
| 接口 | `l1i_set_sys_param`(l1_interface.c:61)、`add_tlvs`(:322)、`l1api_request_create`(:377)、`ps_SendMsg`(psinterface.c:33) | TLV 脏标记→打包→登记→路由 |

典型调用链（发送）：

```text
isr_sub_frame_proc → l1c_sem_give → l1cTaskEntry
  → l1c_sysctrl_interrupt_hdl
      → update_subframe_schedule_n3n4 (取 NW 调度 n-4→n-3)
      → configPschToFpga            (n-2 段：拷 IF_PUSCH_CFG)
      → l1c_prepare_tx_to_fpga      (n-3 段)
           → calc_tbsize_mcs_DCItype / determineNewHarqId / updateNewTx*InfoForDci
           → prepare_pdu_to_tx_buffer → l1c_subframe_header_set + fillPrbBitmap*
           → l1i_set_sys_param(PCCH_TX_CONFIG) → l1drv_prepare_fpga
      → l1c_tx_preschedule_process  (定 n-4 的机会并 send_subframe_tx_ind)
      → l1c_sysctrl_process_msg_queue (drain l1cQ)
      → l1i_send_dsp                (最后统一发 TLV)
```

接收侧 `l1cRxTaskEntry → l1c_pdsch_interrupt_hdl` 的展开见 10.5.4。

### 10.5 核心流程

**10.5.1 发送机会（TXOP）怎么来**

代码中**不存在 RTS/CTS 式的 TXOP 申请**。资源申请发生在 MAC↔NW：txMac 用 `TX_NW_DATA_BYTE_DEMAND_REQ`/`TX_NW_SF_REQ` 报需求（`module/mac/src/tx_mac_task.c:2141,6770`），NW 算出子帧动作后由 L1C 在每 TTI 取回：`update_subframe_schedule_n3n4()` 按 `nw_get_sf_schdl_infos*()` 的结果填充 `l1c.subframe_structure_n4/action_n4/nodeid_n4`（`module/l1c/src/l1c_sysctrl.c:808,822,836-838`）。当 `l1c.subframe_tr_type == TX && nodeid_n3 != INVALID_NODE_ID` 时进入发送（`module/l1c/src/l1c_sysctrl.c:920-925`），否则若只有 HARQ 反馈则走 `l1c_prepare_fbonly_to_fpga()`（同文件 926-929）。

真正的「机会」在 n-4 由 `l1c_tx_preschedule_process()` 固化：分配 `tx_buffer_id`（4 槽环）、决定 rate/PRB/HARQ，并调用 `send_subframe_tx_ind()` 给 TX MAC 发 `L1C_TX_SF_TX_IND`（`module/l1c/src/l1c_phyctrl.c:2100,2112,2146`）。与此同时把该槽 `Shared_Pdu_Buffer_Info` 清成 `PDU_CLEAR`（同文件 2140-2145）；n-3 收到时只认 `status == PDU_SETED`（`module/l1c/src/l1c_txctrl.c:2327`），否则记为 `PDU_DELAY`/`PDU_CLEAR` 并放弃本 TTI。

**10.5.2 PDU 组包与 HARQ**

`l1c_prepare_tx_to_fpga()` 先清 `tbs_size[2]/rv[2]`（`module/l1c/src/l1c_txctrl.c:2289-2293`），再分三条支路：
1. `isReTxSf` → `l1c_prepare_retx_param()`（或带反馈的 `_with_fb` 版本，`RETX_WITH_FB_EN` 打开时）+ `updateReTxDciConfig()`，MCS/RV/NDI 全从 HARQ 表恢复，NDI 不翻转（`:2304-2319,1660-1663`）；
2. 新传且 `pdu_size>0` → `calc_tbsize_mcs_DCItype()` 定 MCS/TB size，`determineNewHarqId()` 分配 HARQ（新传 `rv=0`、`tx_num=1`、NDI 翻转），再 `updateNewTxInfoForDci()` 写 DCI；
3. `INVALID_NODE_ID`（广播/beacon/control 子帧）→ 不建 HARQ，DCI 里 HARQID 置 `INVALID_HARQ_ID`（`:2337-2340,2353`）。广播子帧**永不重传**，这是注释明确的设计（`:1910-1914`）。

HARQ 粒度是「按目标节点一张 `Harq_tx_table`，64 进程，切片 1KB」：`determineNewHarqId()` 先按 `(tbs+1023)>>10` 算需要的 slice 数，再找空闲 HARQ（双 TB 要求连续一对），并通过 `allocatedSliceBuffer*()` 把 PDU 从 `txbuffer` 拷到 slice（`module/l1c/src/l1c_txctrl.c:1938,1972,2008`）。拷贝在目标板上是 DMA：`dma_config()` + `Dma_Data_Transfer()`（`:1787`），WIN32 分支才是 `pl_memcpy`（`:1701`）。切片不足时降级为「不使用 HARQ」（harq_id 无效）而不是丢包。

**10.5.3 交 FPGA 与「完成」语义**

`prepare_pdu_to_tx_buffer()` 对每个非空 TB 依次：建子头 → 填 PRB → `pl_memcpy` 到 `l1c.txbuffer[i]` → 登记 `txfpgaBuffUnitTb[i].{pBufData,ulLength}` → `hal_DCacheFlushRange()` 刷 cache（`module/l1c/src/l1c_txctrl.c:1365-1394`）。随后 `l1drv_prepare_fpga()` 填 `IF_PUSCH_CFG_S`：两个 TB 基址/长度、`sonPschTbNum`、`sonPschTbType`、每符号用途 bitmap，并置 `ulPuschEncDmaStart = 1`、`l1c.txFpgaFlag = 1`（`module/l1c/src/l1drv.c:151-174`）。下一个 TTI 开头由 `configPschToFpga()` 把整块 `memcpy` 到 FPGA 寄存器 `IF_PUSCH_CFG(0x9000C000)` 即完成提交（`module/l1c/src/l1c_txctrl.c:1232-1239`）。

**没有逐帧的发送完成回调**：L1C 提交后立即 `clear_pdu_buffer_status()` 把共享槽还原为 `PDU_CLEAR`（`:2479`），靠 4 槽 ring + bufferId 校验（`:2322`）避免与 MAC 撞车；真正的「完成」由 MAC 侧 DMA 中断自投递的 `MAC_TX_DMA_FIN_EVENT`（`module/mac/src/tx_mac_task.c:1084`）与对端 HARQ 反馈承担。

这里有一个隐含的时间契约：`L1C_TX_SF_TX_IND` 里的 `ttcNxtSfBorder = g_isrLocalTtcSnapShot + TTC_counterPerMs()`（`module/l1c/src/l1c_phyctrl.c:2118`）把「下一子帧边界」的硬件时间戳交给 MAC，MAC 据此决定这一 TTI 到底还能塞多少 SDU。因此 n-4 的邀请不只是「有没有机会」的布尔量，还携带了**发送窗口的绝对截止时刻**；L1C 侧若因调度延后而错过了这个窗口，MAC 填进来的 PDU 就会在下一次校验时表现为 `PDU_DELAY`，而非显式失败。

**10.5.4 接收完整时序**

```text
FPGA psch_rdy_int → isr_pdsch_proc
   → 写 RX_FPGA_SEG_REG = rxForfpgaWriteAddr（提前 3 TTI 告知下一块写地址）
   → osalSemPost(psch_rx_sem)
l1cRxTaskEntry → l1c_pdsch_interrupt_hdl
 1) 清本 TTI 统计（g_adaBlerMcsStstc / hqFbRptSum）
 2) g_pschCtl.psch_ctl = l1drv_read_psch_ctrl()      // 读上一个 TTI 的解调结果
 3) l1c_rxctrl_buf_switch()                          // ping-pong 换块 + 取新块给 FPGA
 4) harq_process_num != 0 → fill_harq_feedback_table()  // 本节点收到的 TB 回写反馈位图
 5) 若任一 TB/special PSCH valid 且 crc==0 → l1c_rxctrl_fpga_dma_start()
      校验 msg_size（≤RXFPGA_RX_DMA_BUFF_SIZE-4、4 字节对齐）
      校验头 msg_type_id == ENUM_L1API_UE_RX_INDICATION
      拷 psch_data_head_t → curr_psch_data_head，curr_psch_raw = 头后负载
 6) special PSCH → l1c_rxctrl_specialpsch_hdl() → 解析 HARQ 反馈 → 必要时发 L1C_NW_RETX_PDU_DEMAND
 7) tb1/tb2 有效且 crc==0 → l1c_rxctrl_rxind_fpga_hdl()
      按 tb1_off/tb2_off 定位负载（校验不小于 PSCH_PAYLOAD_START）
      申请 MSG_BLOCK 填 L1C_RX_SF_RX_IND_MSG_S
      ps_SendMsg(L1CRX_TASK_ID, L1C_RX_SF_RX_IND, MAC_RX_TASK_ID, ...)
 8) 没上送则 osalBlockPutAlign() 释放 RX buffer
 9) special PSCH CRC 错 → update_harq_process_dtx()（按 DTX 处理）
10) adaBlerMcsRxTick() / rxSfDecodeStsManTick()  // 自适应 MCS 与干扰测量
```

要点：缓冲区是 4 块 `pduRxPool` 对齐块（`g_rxBufferAddr64[4]`，`module/l1c/src/l1crx_task.c:2595-2605`），以 `(g_subframe+offset)&0x3` 映射，缓存 `g_ulFpgaRxBaseAddr` 的生命周期在消息里交给 MAC（`dmac_l1c_buffer_p`，`:2185`）；若分配失败退回 `g_rxBufferAddrReserve` 并使 `l1c_rxctrl_buf_switch` 返回 0，该 TTI 直接放弃上送（`:1596-1601,2499-2503`）。CPU 读该块之前必须 `hal_DCacheInvalidateRange()`（`:1588`），否则读到 cache 里的旧数据——这条 cache 维护与发送侧的 `hal_DCacheFlushRange()` 是同一类问题，漏掉任一侧都会表现为"数据偶发错乱"。

**10.5.5 一次 DSP 往返**

下行（PS→DSP）：`l1i_set_sys_param()` 只做三件事——校验、`memcpy` 进 `node_config_tlv[type-1].data`、置脏标志并把序号记入 `tlv_cfg_record`（`module/l1c/src/l1_interface.c:76-81,287-289`）；每 TTI 末尾 `l1i_send_dsp()` 按 start→stop→config 优先级选一种请求（`module/l1c/src/l1c_sysctrl.c:424-451`），`l1api_request_create(ENUM_L1API_CONFIG_REQUEST)` 把脏 TLV 逐个写成 `tag(1)+rsv(1)+len(2)+data` 追加到 `api_msg_header_t` 之后（`module/l1c/src/l1_interface.c:358-369,398-406`）。上行（DSP→PS）：`l1i_dsp_rx_dma_start()` 读乒乓寄存器的长度、`memcpy` 出缓冲区并清寄存器（`module/l1c/src/l1c_sysctrl.c:683-717`），`l1_dsp_rx_dma_end()` 按 `msg_type_id==ENUM_L1API_UE_RX_INDICATION` 与 `sub_msgtype` 双级分派到 `l1_param_t` 的各个 `curr_*` 槽（`:487,510,527`）。注意 `l1_param_t` 里的槽是**预先 malloc 好、每次覆盖写**的，所以 DSP 报文解析是零分配路径，而给 MAC 的 `L1C_RX_SF_RX_IND` 才需要 `osalBlockGetApi(MSG_BLOCK)`。

### 10.6 关键全局变量与宏开关

| 名称 | 位置 | 作用 |
|---|---|---|
| `l1c` | `module/l1c/src/l1c_task.c:26` | n-3/n-4 流水线的全部状态 |
| `g_pdu_shared_ringbuffer[4]` | 定义在 `module/mac/src/tx_mac_task.c:62`，L1C 侧 `extern`（`module/l1c/src/l1c_txctrl.c:30`） | TX MAC→L1C 的 PDU 槽 |
| `g_harqinfo[MAX_NODE_NUM]` | `module/l1c/src/l1crx_task.c:26` | 每目标节点的 HARQ 表，发送/接收两侧共用 |
| `g_harqFeedback` / `g_harqSliceAllocator` / `g_harqSliceBuffer[]` | `module/l1c/src/l1crx_task.c:28`、`module/l1c/src/l1c_task.c:33,281` | 反馈位图、切片分配器（LIFO）、切片池 |
| `g_pschCtl`、`curr_psch_data_head`、`curr_psch_raw` | `module/l1c/src/l1crx_task.c:40,43,44` | 本 TTI 解调结果与原始负载 |
| `g_rxSourceNode[10]` | `module/l1c/inc/l1c_phyctrl.h:111` | RX 预调度记录，用 `(l1c.subframe+5)%10` 反查源节点 |
| `node_config_tlv[]` / `tlv_cfg_record` | `module/l1c/src/l1_interface.c:31,24` | TLV 表（`ENUM_TLV_RF_CONFIG` 长度硬编码 132 以兼容 DSP 版本，`:43`） |
| `g_pcch_tx_config_bak` | `module/l1c/src/l1_interface.c:28` | PCCH TLV 影子副本，`checkMemConsistency()` 检测被踩（`:301-310`） |
| `MAX_HARQ_PROC_NUM=64` / `MAX_HARQ_RETX_NUM=4` / `MIN_RTT_TIMER=13` | `module/l1c/inc/utilities_def.h:18,22`、`module/l1c/inc/psinterface.h:1072` | HARQ 进程数、最大重传、RTT 合理性门限 |
| `RETX_WITH_FB_EN=1`、`DYN_SF_SCHDL`、`ANTI_INTERFERE`、`COEXIST_OPTI_EN`、`L1_CTPC_EN/L1_OTPC_EN`、`WIN32/PC_TEST` | `module/l1c/inc/l1c_common.h:29,30,33` 等 | 切换重传语义、动态子帧调度、抗干扰、共存、功控，以及仿真桩 |

### 10.7 对外接口（向上/向下/横向）

**10.7.1 对 MAC/NW/APP：几乎只有消息 + 少量函数**

MAC 直接用到的函数只有 `mac_calc_maxTB_size()`（`DYN_SF_SCHDL`，`module/l1c/src/l1c_txctrl.c:2540`，被 `module/mac/src/tx_mac_task.c:6020` 调）与 `getMaxMcsSnr()`（同处 `:6019` 声明）；其余全部经 `ps_SendMsg()`。L1C 的头文件对外暴露的正式清单如下（`module/l1c/inc/l1_interface.h`）：

| API | 行号 | 用途 |
|---|---|---|
| `get_l1_param()` / `get_sidb()` | 667,668 | 取 DSP 上报槽 / 全局 SIB |
| `l1i_set_sys_param(type, value, flag)` | 671 | 置 TLV（唯一写入口） |
| `l1api_request_create(type, buf, len)` | 673 | 构造 start/stop/config/cali 报文 |
| `checkMemConsistency()` / `checkMemConsistencyL12Dsp()` | 669,670 | PCCH TLV 内存踩踏自检 |
| `extern node_config_tlv[]` / `tlv_cfg_record` | 675,676 | TLV 表与脏记录（调试可见） |
| `l1cTaskEntry` / `l1cRxTaskEntry` | `l1c_task.h:13`、`l1crx_task.h:195` | 任务体，供 `ps_task_init` 注册 |
| `l1c_prepare_tx_to_fpga()` / `l1c_prepare_fbonly_to_fpga()` / `configPschToFpga()` | `l1c_txctrl.h:50-52` | 每 TTI 三个发送入口 |
| `getMaxMcsSnr/getMaxTbsize/getSpecialPschRbNum/determineNewHarqId/fillPrbBitmap*/fillLocalizePrbBitmapType2` | `l1c_txctrl.h:48-56` | 供 MAC/NW 粗算 TB 与调试 |
| `getAdaBlerMcs/postAdaBlerMcsEvnt/updatedSnrMcs2AdaBlerMcs/updateTxAppliedMcs` | `l1crx_task.h:185-194` | 自适应 MCS 与 tx/rx 任务握手 |
| `ps_SendMsg(src,msgID,dst,body,len)` | `psinterface.h:1227` | 全系统唯一发消息 API |

`ps_SendMsg()` 内部：`Trace_out`/`binary_trace_write` 旁路 → 按 `dst` 查表选队列（`appQ/nwQ/rxMacQ/txMacQ/txMacDataQ/l1cQ/atCmdMsgQ`，`module/l1c/src/psinterface.c:81-124`）→ `osalQueuePost()`；失败时**代为释放 msgBody**（`:158-180`），这是调用者不必回滚的依据。`module/simu/src/simu_common.c:4323` 甚至直接解析 `psinterface.h` 来给仿真器建消息名表——该头文件事实上是全系统的消息字典。因此新增消息必须同时改这个头文件和 `common/src/Trace_Msg.c` 的映射表，否则只能看到十六进制 msgId。

**10.7.2 对 DSP/FPGA：三层契约**

1. **报文类型**：`enum l1api_msg_type`（`module/l1c/inc/l1_interface.h:20`）：`0x02 START`、`0x04 CONFIG`、`0x08 STOP`、`0x40/0x41 CALI`、`0x80 SUBFRAME_REQUEST`、`0x8A UE_RX_INDICATION`、`0x8B PHYINFO_INDICATION`、`0xFF NO_INFO`；上行子消息 `rx_ind_msg_type_t`（`:69`）：`START_CONFIRM 0x80`、`NODE_INFO 0x81`、`SFN_SF_REPORT 0x84`、`MEASUREMENT_REPORT 0x87`、`RF_STATUS 0x88`、`NODE_SYN_STATUS 0x89`、`PHY_ERROR 0x8a`、`HARQ_ACK_LOST 0x8b`。
2. **TLV 编号**：`node_tlv_type_t`（`:40`）共 18 项，从 `CHANNEL_CONTROL` 到 `DSP_RESET_CONFIG`；`ENUM_TLV_SUBFRAME_STRUCTURE` 决定每子帧 TX/RX/MEAS 属性，`ENUM_TLV_PCCH_TX_CONFIG` 决定 DCI。
3. **共享内存/结构**：`subframe_config_t`（64B 子头，注释强调"必须 64 字节对齐"，`:378`）、`psch_data_head_t`（RX 回写头）、`fpga_api_msg_header_t`（`len:16/reserved/msg_type_id` 注意**字段序与 DSP 的 `api_msg_header_t` 相反**，`:421-437`）、`l1_param_t`（上报槽数组）。

**10.7.3 消息类型与方向**

`module_messages`（`module/l1c/inc/psinterface.h:30`）用号段划分归属，可直接当"谁的范围"看：`0x00` 起系统/定时器、`0x10` 起 APP 发起、`0x20` 起 NW 发起、`0x40` 起 TX MAC↔NW 资源、`0x60` 起 L1C 发起、`0x80` 起 RX MAC 与 MAC 内部事件、`0x100` 起为定时器 ID。各号段起点在源码中是显式赋值的（`:32,37,54,69,76,99,133,152,181`），但段内成员含 `#ifdef ANTI_INTERFERE / COEXIST_OPTI_EN / DYNAMIC_SF_ALLOC / DYN_SF_SCHDL` 条件项，**具体数值随编译开关漂移**，故下表只给号段而不给绝对值。例如 `SUBFRAME_TIMING_HEARTBEAT = 0x03` 是少数可直接引用的绝对值（`:35`）。

| 消息 | 号段 | 源 → 目的 | 作用 / 结构 |
|---|---|---|---|
| `SUBFRAME_TIMING_HEARTBEAT` | 0x03 | L1C → NW | 1ms 心跳（`module/l1c/src/l1c_task.c:58-63`） |
| `APP_L1C_START_REQUEST` | 0x1x | APP → L1C | 启动 DSP（`:37`，`module/l1c/src/l1c_sysctrl.c:278`） |
| `APP_L1C_PS_DEFAULT_CONFIG` | 0x1x | APP → L1C | 带宽/nodeid/收发天线（`APP_L1C_PS_DEFAULT_CONFIG_MSG_S`） |
| `APP_L1C_SET_FIX_MCS` / `APP_L1C_SET_FIX_POWER` | 0x1x | APP → L1C | 测试用固定 MCS / 功率 |
| `APP_L1C_START_CHANQUALITY_STATISTICS` / `APP_L1C_START_PDU_RECV_STATISTICS` | 0x1x | APP → L1C | 开统计窗口：nodeId 位图 + 最小间隔 |
| `NW_L1C_NODE_SEARCH_START` | 0x2x | NW → L1C | 搜网（初搜 / 指定测量） |
| `NW_L1C_JOIN_IN_NW_SUCC` | 0x2x | NW → L1C | 入网成功，携 nodeid / TA |
| `NW_L1C_TA_ADJUST_IND` | 0x2x | NW → L1C | TA 调整（targetFrame/Subframe） |
| `NW_L1C_START_BEACON_TX_IND` | 0x2x | NW → L1C | 开始周期性 beacon |
| `NW_L1C_SUPERFRAME_NO_UPDATA_REQ` | 0x2x | NW → L1C | 超帧号更新 |
| `TX_NW_DATA_BYTE_DEMAND_REQ` / `TX_NW_SF_REQ` | 0x4x | TX MAC → NW | **资源申请的真实位置**（非 L1C） |
| `TX_NW_DATA_BYTE_TX_FINISH` / `TX_NW_SF_TX_FINISH` | 0x4x | TX MAC → NW | 发送量回执 |
| `L1C_TX_SF_TX_IND` | 0x6x | L1C → TX MAC | n-4 填包邀请（`L1C_TX_SF_TX_IND_MSG_S`，`module/l1c/src/l1c_phyctrl.c:2146`） |
| `L1C_TXMAC_TTI_IND` | 0x6x | L1C → TX MAC | 每 TTI 心跳（`module/l1c/src/l1c_phyctrl.c:2727`） |
| `L1C_TXMACDATA_SDU_LONG/SHORT_HDL_IND` | 0x6x | L1C → txMacData | 触发 SDU 处理（`:2734,2738`） |
| `L1C_RX_SF_RX_IND` | 0x6x | L1C(RX) → RX MAC | 收到的 PDU（`module/l1c/src/l1crx_task.c:2187`） |
| `L1C_NW_RETX_PDU_DEMAND` | 0x6x | L1C → NW | NACK 后请求重传量（`:1990`） |
| `L1C_NW_MEASUREMENT_REPORT` / `L1C_NW_CHANNEL_QUALITY_REPORT` | 0x6x | L1C → NW | 测量与信道质量上报 |
| `L1C_NW_NODE_INFO_RECEIVED` | 0x6x | L1C → NW | PBCH 解出的邻节点 |
| `L1C_APP_DSP_STARTED` / `L1C_APP_ERROR_REPORT` | 0x6x | L1C → APP | DSP 启动成功 / 错误码 |
| `L1C_APP_CHANNEL_QUALITY_REPORT` / `L1C_APP_PDU_RECV_STAT_REPORT` | 0x6x | L1C → APP | 信道质量 / 收包统计 |
| `RX_*`（BEACON / RAR / JOIN / BANDWIDTH …） | 0x8x | RX MAC → NW/APP | PDU 上送，不属 L1C |
| `MAC_TX_DMA_FIN_EVENT` / `MAC_RX_DMA_FIN_EVENT` | 0x8x | MAC 自投递 | DMA 完成回调 |

小结方向规律：**L1C 从不主动"申请"，只被动收 NW/APP 的控制消息，再把结果通知 NW/APP/MAC**；唯一由 L1C 主动发起、带"请求"语义的是 `L1C_NW_RETX_PDU_DEMAND`（NACK 后要资源）与 `L1C_TX_SF_TX_IND`（要 MAC 填包）。

### 10.8 阅读要点与代码陷阱

| 现象 | 位置 | 说明 |
|---|---|---|
| `l1cTaskEntry` 里看不到读 `l1cQ` | `module/l1c/src/l1c_task.c:308-350` | 消息在 `l1c_sysctrl_process_msg_queue()` 里 drain（`module/l1c/src/l1c_sysctrl.c:268,1202`）。只看任务体无法理解消息流 |
| `interfacebase.h` 全是 `#if 0` | `module/l1c/inc/interfacebase.h:6,118` | 旧 `nodeInfosBase_t`/`nNodefor1Hop_t` 遗留，已被 `nw/inc/node_infos_base.h` 取代；无任何 include。列入文件清单但**不参与编译** |
| 「发送完成」被伪装成清槽 | `module/l1c/src/l1c_txctrl.c:2479` | 交 FPGA 即 `clear_pdu_buffer_status()`，无 ack。若 MAC 慢半拍，`bufferId` 校验（`:2322`）是唯一防线 |
| 同名函数两份实现 | `allocatedSliceBuffer` 1680/1795、`updateReTxDciConfig` 2102/2139、`getMaxTbsize` 223/249、`reCalcTbSize` 437/506 | 均被 `#ifdef WIN32`/`#if 0` 隔开。**读错分支会得出完全相反的结论**（仿真走 memcpy，目标板走 DMA） |
| 切片不足即"关闭 HARQ" | `module/l1c/src/l1c_txctrl.c:1989-2018` | 静默降级，`tx_harq_id=INVALID_HARQ_ID`，日志为 DBG 级，容易误判为"没重传" |
| `l1c_txctrl.h` 里放 `static const` 大表 | `module/l1c/inc/l1c_txctrl.h:31-39` | `tx_mod_tbs_index`/`mod_tbs_index_mcs` 在头文件中定义，每个包含者一份副本，浪费 RAM |
| `L1C_NW_RETX_PDU_DEMAND` 的 src 写死 | `module/l1c/src/l1crx_task.c:1990` | 由 RX 任务发出，但 `src=L1C_TASK_ID`。追踪/统计按 srcId 归因会出错 |
| `fpga_api_msg_header_t` 字段序与 DSP 相反 | `module/l1c/inc/l1_interface.h:433-437` | 同一个 4 字节首部，DSP 侧是 `{msg_type_id, rsv, length:16}`（`:421`），FPGA 侧是 `{length:16, rsv, msg_type_id}`。用同一结构体去解读两侧报文会把 type/length 读反 |
| TLV 长度硬编码 | `module/l1c/src/l1_interface.c:43` | `ENUM_TLV_RF_CONFIG` 固定 132 字节以兼容 DSP 版本；改结构体必须先改这里 |
| `msg_size` 只做上限/对齐校验 | `module/l1c/src/l1crx_task.c:2229` | 未校验 `tb1_off+tb1_len <= msg_size`，仅兜底 `off < PSCH_PAYLOAD_START`（`:2119,2144`），越界风险靠 FPGA 保证 |
| RX buffer 三态 | `module/l1c/src/l1crx_task.c:1596-1619,2178-2186` | `g_ulFpgaRxBaseAddr` 可为 NULL/正常块/`g_rxBufferAddrReserve`，三者在释放路径上处理不同，漏判会 double free 或泄漏 |
| `MAX_TB_SIZE=10000` 与真实 TB 不符 | `module/l1c/inc/l1c_txctrl.h:15` | 注释写 75376 bits，宏是 10000（byte）；实际以 `tbsize_tbl` 为准，勿信该宏 |
| 任务未启动时的信号量 | `module/l1c/src/l1c_task.c:303-305` | `PC_TEST` 下 `l1cTaskEntry` 先 `l1c_sem_give()` 自唤醒一次，量产路径无此动作 |


---

## 11. MAC 发送路径与调度（module/mac：tx_mac_task / tx_mac_data_task）

### 11.1 职责与定位

这两个任务只负责"把上层 SDU 变成 PHY 缓冲区里的 MAC PDU"，**真正的调度器不在 MAC 里**。每个发送机会由 L1C 通过 `L1C_TX_SF_TX_IND` 显式下达，消息体带 `targetFrame / targetSubframe / targetNodeId / pschDataType / tbBitmap / pduBufferid / maxTbSize / pduBuffer[2]`（`module/l1c/inc/psinterface.h:699`–714）；MAC 只把这些字段抄进 `tx_info` 并在指定缓冲装包，不做任何时隙/邻节点/TB 决策（`module/mac/src/tx_mac_task.c:4897`–4931）。因此 MAC 侧不存在 schedule table，唯一近似"调度表"的是 4 槽共享 PDU 缓冲环 `g_pdu_shared_ringbuffer[4]`，注释写明"TX 在 n-4 填、L1C 在 n-3 读，buffer id 由 L1C 给"（`tx_mac_task.c:62`）。

时间结构为 32 个 radio frame 组成 superframe：`get_l1c_sfn()` 取 sfn，动态调度下资源请求固定在上半 superframe 第 13 帧、下半第 29 帧发起（`tx_mac_task.c:6376`–6395）；beacon 每 2 帧一次（4998–5002）。每帧分 BEACON / CONTROL / DATA 三种子帧（`module/mac/inc/mac_common.h:424`–429），整条发送逻辑由 `pschDataType` 三选一驱动（4933–4984）。

| 类型 | 入口 | 装入内容 | 目标地址 |
|---|---|---|---|
| 广播 beacon | `fillBeaconPdu()` `tx_mac_task.c:4312` | 仅 NW 的 `NW_CONFIG_AND_MAGEMENT` 控制 SDU + 全邻居 ARQ feedback，**不含数据** | `destID=0`（4382 行 `SUB_FRAME_TYPE_BCH`） |
| 控制 | `fillControlPdu()` `tx_mac_task.c:4397` | NW 控制队列 + ARQ feedback（动态调度下再加资源请求 SDU） | 同上，`SUB_FRAME_TYPE_CCH`（4476） |
| 单播 / 中继 | `fillDataPduUm()` `4492`、`fillDataPduAm()` `4657` | ARQ feedback + AM 重传 + AM 新数据 + UM 混装 | `destID = nextHopNodeId`（4149） |

单播与中继**共用 DCH**：中继 SDU 只是在入队时打上优先级 3~5（`DATA_PRIORITY_RELAY_LEVEL_0 + ucPriority`，5439、5465），与本地业务 0~2 级同队列调度；其 SN/路由跳数沿用源端（5498–5516），本节点只换下一跳。UM/AM 不是互斥，而是"装包优先顺序"随 `g_TxMacAmUmRRFlag` 奇偶轮转（4940–4953）：`fillDataPduUm()` 顺序为 feedback→UM→AM 重传→AM 新数据（4538–4603），`fillDataPduAm()` 为 feedback→AM 重传→AM 新数据→UM（4702–4788）。

### 11.2 文件清单

| 文件 | 行数 | 内容 |
|---|---|---|
| `module/mac/src/tx_mac_task.c` | 6951 | 发送主任务、复用装包、UM/AM 队列与 ARQ 窗口、DMA 流水、动态调度资源评估 |
| `module/mac/inc/tx_mac_task.h` | 480 | `Current_tx_info`、两级队列、`txAmEntity_t`、统计结构与 API 声明 |
| `module/mac/src/tx_mac_data_task.c` | 893 | 加解密数据面任务：密码环形队列、AES 硬件运算、结果回灌待发队列 |
| `module/mac/inc/tx_mac_data_task.h` | 122 | 密码队列结构、长度宏与轮询上下文 |

### 11.3 关键数据结构

| 结构 | 位置 | 关键字段与用途 |
|---|---|---|
| `Current_tx_info` | `tx_mac_task.h:23`–38 | 当前 TTI 上下文：`frame/subframe/target_nodeid/psch_datatype/max_tb_size/payload_size`、L1C 给的 `pdubuffer[2]`、`current_pdu_info` |
| `Shared_Pdu_Buffer_Info` | `psinterface.h:1059`–1069 | MAC↔L1C 唯一握手块：`status`、`numTbDciR`、`tbMaskforDciR`、`type`、`pdu_size[2]` |
| `macPduInfo_t` / `tMacSduInfo` | `mac_common.h:364`–399 | MPDU 与单 SDU 子头描述符：`srcID/destID`、`sduNum`、`arqSduCnt/dataSduCnt/maxDataSduCnt`、`astMacSduInfo[255]`（含 `sduType/sduLength/sduHeaderLength` 与 payload/SN/FragTag） |
| `rxRingBuffer_t` / `txRingBuffer_t` / `tDataSduInfoTx_t` | `tx_mac_task.h:40`–66 | 两级队列与发送侧封装：入站存 `tDataSduInfo`，发送队列存 `tDataSduInfoTx_t`（`splitStat` 分段状态、`release` 释放锁、`splittedLen`、原始 `sdu`） |
| `txAmEntity_t` / `txAmEntitySdu_t` | `tx_mac_task.h:130`–148 | AM 的 ARQ 窗口：`pTxAmEntitySduBuffer`、`arqWinStartIdx/arqWinLen`、`token_host2NextHop`、`sduSts`、`transmittedTimes`、`txTick` |
| `txMacPduDMACtrl_t` | `mac_common.h:568`–580 | 一次装包的 DMA 事务：`m_pDmaCfg`（源/目的描述符）、`m_pL1Itf`（回写 status）、`m_addr2Rel[]`（完成后归还的块） |
| `txTputStatistic_t` / `tPutStatistic_t` | `tx_mac_task.h:68`–109 | 按节点/优先级累计新发、重发、ARQ 反馈字节，供 NW 令牌桶申请 |

```c
/* module/l1c/inc/psinterface.h:1059 —— MAC 与 L1C 之间唯一的握手结构 */
typedef struct
{
    u8     status;              /* protect read and write between TX and l1c */
    u8     numTbDciR:2;
    u8     tbMaskforDciR:2;     /* 01:tb0, 10:tb1, 11:tb0&tb1 */
    u8     type:2;              /* BEACON / DATA / CONTROL */
    u8     bufferId:2;          /* valid only when harq disable */
    u16    pdu_size[2];
}Shared_Pdu_Buffer_Info;
```

### 11.4 关键函数与调用关系

| 分组 | 函数 | 说明 |
|---|---|---|
| 任务骨架 | `txMacTaskEntry()` `5659` | `initTxMacRlc()` 建队列→死循环 `osalQueuePend(&txMacQ)`（5685），按 `msgId` 分发，末尾统一归还消息体（5802–5823） |
| TTI 主处理 | `subframe_tx_indication_hdl()` `4889` | 校验共享槽 `status==PDU_CLEAR`→填 `tx_info`→按 `pschDataType` 调 `fillBeaconPdu/fillControlPdu/fillDataPdu*`→`reportTxDataBytes()` |
| 装包 | `fillDataPduUm/Am()` `4492/4657`、`fillUmSduIntoPduOpt()` `2438`、`fillAmEntitySduIntoPdu()` `3024`、`fillAmPendingListSduIntoPduOpt()` `3332` | 按剩余 TB 容量逐 SDU 追加子头，成功即 `sduNum++/dataSduCnt++`，不足则分段或 break |
| 复用 | `mac_muxAsm_lineMem()` `4095` | 填 `srcID/destID`、算 `pduHdrLen`（4152）后调 `mac_ulMuxAsm_lineMem_tx()`（`mac_common.c:1840`）写入 L1C 缓冲（DMA/memcpy 两实现） |
| DMA | `constructTxMacPduDMACtrl()` `978`、`triggerTxMacPduDMACtrl()` `1003`、`txMacDmaCbEntry()` `1055`、`mac_tx_dma_finish_hdl()` `1144` | 装包期间只登记 `(src,dst,len)`，最后一次性触发；回调把 status 由 `PDU_DELAY` 改 `PDU_SETED`，再投 `MAC_TX_DMA_FIN_EVENT` 释放源块 |
| 队列搬运 | `moveSdu()` `393`、`moveUmSdu/moveAmSdu` `529/602`、`moveFixNodeUm/AmSduToTxRingBuffer()` `749/785` | **拉模式**：装包前才把入站队列搬进发送队列（2463、3210） |
| ARQ | `fillArqFeedbackSdu()` `3613`、`mac_arq_feedback_msg_hdl()` `3997`、`setAmArqNack()` `3836`、`updateAmArqWindow()` `3915`、`amEntityReTxTick()` `5034` | 反馈生成、bitmap 解析与窗口滑动、超时重传标记 |
| 密码面 | `txMacDataTaskEntry()` `tx_mac_data_task.c:818`、`cipher_encry_sdu_data_hdl()` `409`、`sdu_data_encry()` `178`、`sdu_data_decry()` `262` | 取密码队列 SDU 做 AES 加/解密，再回灌待发队列或 RX 上报 |

### 11.5 核心流程：发送一帧数据

1. **数据入库（两跳）**。应用/主机 SDU 走 `addNewSduDataToSduPendingList()`（5343，本快照内无调用点，调用方在未包含的 app 侧）；中继 SDU 由 RX RLC 重组的 `rx_send_data_to_tx()` 调 `addRelaySduDataToSduaPendingList()`（`mac_rlc_common.c:484` → 5435）；加密时先进密码队列（`tx_mac_data_task.c:637`），加密完成再由 `addEncrySduDataToSduPendingList()`（5541）回灌。三者落点都是 `g_rx{Um,Am}PendingList[nodeIdx][prio]`：64 节点 × 6 优先级 × 1024 项，中继专用级别另配 2048 项（76–90、1233–1238）。
2. **排队与优先级**。入站队列满则**丢新包并立即归还块**（5483–5493、1489–1497），这是唯一入队背压；AM 重传窗口满时 `isAmEntityArqWinFull()` 拒绝新数据（2874）。搬运按 `(0,3)、(1,4)、(2,5)` 成对处理 6 个逻辑优先级（542–597），即"本地 P0→中继 P0→本地 P1→…"，中继既不饿死也压不过本地高优先级；每节点发送队列默认限 32 项（`MAC_TX_PENDING_LIST_LEN>>1`，712/717），单节点定向搬运放宽到 64 项（775）。
3. **过期与重传**。UM 无重传也无 TTL 淘汰——`ttlTick` 只在入窗时写一次（2964），全工程无读取点。AM 由周期定时器 `tx_mac_periodic_timer_hdl()`（5255）驱动 `amEntityReTxTick()`：`e_TXED_WO_CONFIRM` 超过 `ARQ_RETX_TH_MS=100ms`（`mac_common.h:128`）转为重传候选（5054–5065）；若正处 `e_TXED_NAK_HARQ_DEALY_TMR`（已收 NACK 但要让 PHY 先 HARQ），再等 `NAK_RETX_HARQ_DELAY_MS`（5066–5086）。上限 `g_maxAmArqTxTimes`（初值 8，重置时可翻倍到 32，5211）。
4. **收到 TTI 指示**。L1C 在帧 n-4 发 `L1C_TX_SF_TX_IND`（`l1c_phyctrl.c:2146`）→ `txMacQ` → `subframe_tx_indication_hdl()`：若共享槽 `status != PDU_CLEAR`，置 `PDU_DELAY` 并**整子帧放弃发送**（4903–4909）；否则抄入 `frame/subframe/targetNodeId/maxTbSize/pduBuffer[0..1]`（4916–4921）。
5. **组包**。`numTB = (tbBitmap==3)+1`，逐 TB 令 `remainingLen = maxTbSize - 6`（`MAC_HEADER_LEN_WO_SDU_TLV=6`，`mac_common.h:83`；4518–4529），再按 11.1 的顺序调 feedback / AM 重传 / AM 新数据 / UM 四个填充函数。子头开销为"首个 SDU 3 字节、之后每 2 个 SDU 共 5 字节"（`MAC_HEADER_SDU_OVERHEAD_LEN=3`、`MAC_HEADER_2_SDU_OVERHEAD_LEN=5`，`mac_common.h:106`–107；`pduHdrLen = 6 + 5*(sduNum>>1) + 3*(sduNum&1)`，4152）。**没有 LTE 的 LCID**：每个 SDU 用 4bit `sduType`（UM/AM/AM_RE/ARQ_FEEDBACK/NETWORK 等）与 `srcID:6/destID:6/dataLen` 一起打进 `#pragma pack(1)` 的 SDU 子头（`mac_common.h:436`–439）。填充上限 64/numTB 个 SDU（4510–4515）；剩余空间装不下一个 `RLC_PDU_MIN_LEN` 就停止追加，`pdu_size <= 6` 时整 TB 作废（4776–4779），补零由复用层完成。
6. **分段**。UM 在 `fillUmSduIntoPduOpt()` 内联分段：够整包就发 `e_SDU_UNSPLIT`，否则切 `SPLIT_HEAD/MIDDLE/TAIL`，用 `splittedLen` 记偏移、`release` 标记可归还，末段发完才出队（2498–2636）。AM 由 `splitAmPendingListHeader()`（2889）在入窗时把队首项拆头/尾两段，尾段留在 pending 队列继续参窗。
7. **交给 PHY**。`mac_muxAsm_lineMem()` 调 `mac_ulMuxAsm_lineMem_tx()` 把 MPDU 写进**L1C 自己给的缓冲** `msg->pduBuffer[tb]`；`fillTxInfo()`（3951）回写 `pdu_size[2]/numTbDciR/tbMaskforDciR/type`，无 DMA 直接置 `PDU_SETED`，有 DMA 先置 `PDU_DELAY`、回调后再置 `PDU_SETED`（3956–3967、1011、1072–1074）。**MAC 没有任何"调用 PHY 发帧"的函数**，这是纯内存+状态位的生产者/消费者握手。
8. **收尾上报**。`reportTxDataBytes()` 向 NW 发 `TX_NW_DATA_BYTE_TX_FINISH`（实发字节、帧/子帧、nodeId，4843–4861）。

**两个任务的分工不是控制面/数据面，而是"密码面 vs 协议面"**：AES 硬件运算直接改 `pucPayload`，单轮最多 32 个 SDU，耗时不可控，放进 TTI 主任务会顶掉装包预算，故拆到优先级 12、栈 40KB 的独立任务（`include/ps_sw_config.h`）。耦合只有两处：一是密码环形队列（加密每节点每优先级 1024 项、解密 2048 项，`tx_mac_data_task.h:13`–14），由 `cipher_ring_buffer_isFull()`（`tx_mac_data_task.c:91`）与 `fixSduPriorityRxRingBuffiIsFull()`（202）背压；二是**单向消息唤醒**：L1C 在 `l1c_phyctrl.c:2734`/2738 调 `txMacDataEntryMSg()`，后者在 `cipherMode` 关闭或 `txMacDataQ` 已有 ≥2 条待处理时直接返回，避免消息风暴（`tx_mac_data_task.c:800`–815）；密码任务只追加队尾、主任务从队头取，无信号量也无共享写。

与 RLC 的关系：MAC 的 AM 实体即本系统的 RLC AM 发送侧——窗口 64 项（`mac_common.h:121`），SN 由 `genTxAmSnHost2NextHop()`（2860）按下一跳生成；反馈经 `RX_TX_ARQ_FEEDBACK_MSG` 进 `mac_arq_feedback_msg_hdl()`，先比对 `token_host2NextHop`（链路重建后不匹配即整条丢弃，4046–4052），再按 `sduSN + 32 字 bitmap` 解析 NACK（4075–4088），由 `setAmArqNack()` 标状态、`updateAmArqWindow()` 滑窗并释放已确认项（3915–3948）。UM 无 ARQ，靠 `genTxUmSnHost2NextHop()/genTxUmSnHost2Dst()`（2187/2200）打 SN。

### 11.6 关键全局变量与宏开关

| 变量 / 宏 | 位置 | 作用 |
|---|---|---|
| `tx_info` | `tx_mac_task.c:60` | 当前 TTI 发送上下文（全局单例，仅 txMac 任务写） |
| `g_pdu_shared_ringbuffer[4]` | `62` | MAC↔L1C 的 4 槽 PDU 所有权环，靠 `status` 交接 |
| `g_macPduInfo[2]` | `64` | 双 TB 的 MPDU 装配描述符，复用前 `memset` |
| `g_rx{Um,Am}PendingList` / `g_tx{Um,Am}PendingList` | `76`–90 | 入站/发送两级环形队列 |
| `sg_txAmManagementInfo` | `96` | 每节点 AM 窗口、SN 种子、reset token |
| `g_txMacPduDMACtrlPool[]`、`g_TxDmaAllocErrCnt` | `108`–112 | DMA 事务池与分配失败计数（池空即回退 memcpy） |
| `g_TxMacAmUmRRFlag` | `943` | UM/AM 装包顺序轮转标志 |
| `g_maxAmArqTxTimes` / `g_txMacSduStatistics` | `126` / `119` | AM 最大重传次数（默认 8，重置时可翻倍）/ 全量 SDU 与 TTI 统计计数器 |
| `res_ctl`（`DYN_SF_SCHDL`） | `35` | 动态调度资源监测：最近 TB 大小、等待 ticks、是否需升优先级 |
| `MAC_RST_TOKEN` / `DYN_SF_SCHDL` / `ESCALATE_PRI_RANK` / `ANTI_INTERFERE` / `PC_TEST` | 多处 | ARQ token 校验、动态子帧调度、优先级升级、漏发统计、PC 仿真裁剪 |

### 11.7 对外接口

| 方向 | 接口 | 说明 |
|---|---|---|
| 向上（NW） | 收：`ENTER_TX_MAC_BUFF()` 信号量保护的 `pmsg_ctl_buff[]`（`module/nw/inc/nw_buffer.h:67`–99）；发：`TX_NW_DATA_BYTE_DEMAND_REQ`（2141）、`TX_NW_DATA_BYTE_TX_FINISH`（4861）、`TX_NW_SF_REQ`/`TX_NW_SF_TX_FINISH`（6770/6808，仅动态调度） | beacon/control 的 NW SDU 走**共享内存+信号量**，数据额度走**消息** |
| 向上（APP/RLC） | `addNewSduDataToSduPendingList()`（5343）、`addNewSduDataToEncrySduPendingList()`（`tx_mac_data_task.c:637`） | 直接函数调用入队，不经消息队列 |
| 向下（L1C） | 收：`L1C_TX_SF_TX_IND`（5708）、`L1C_TXMAC_TTI_IND`（5768）、`L1C_MAC_RETX_PDU_DEMAND`（5794）、`MAC_TX_DMA_FIN_EVENT`（5765）；发：置共享块 `status/type/pdu_size` + 直写 `pduBuffer` | 无"发送"函数调用，纯共享内存协议 |
| 横向（RX MAC） | 收：`RX_TX_ARQ_FEEDBACK_MSG`（5758，源 `mac_rlc_common.c:542`）、`MAC_TX_ARQ_RPT_UPDATE_EVENT`（5786，源 `rx_mac_task.c:1522`） | ARQ 反馈与"反馈已发"里程计 |
| 横向（密码任务） | `txMacDataQ` + `L1C_TXMACDATA_SDU_LONG/SHORT_HDL_IND`（840–849） | 长短入口仅单轮处理个数不同（32 / 16） |

### 11.8 阅读要点与代码陷阱

- **共享槽是硬约束**：只有 4 个共享块且必须等 L1C 读回 `PDU_CLEAR`，L1C 一落后 MAC 就放弃整个子帧（4903–4909），这是"莫名丢包"的第一嫌疑点；而 `status/type/pdu_size` 的置位全在 `#ifndef PC_TEST` 内（4385–4392、3958–3966），Windows 仿真看不到共享块状态。
- **大量死码 / 被关闭的特性**：`fillDataPdu()` 是空函数体（4490）；`pushSduToPendingList()`（1470）、`moveSduToTxRingBuffer()`/`updateTxNodeSduInfo()`（653/696）、`moveFixNodeSduToTxRingBuffer()`（724）、`new_data_tx_request_hdl()`/`mac_data_relay_from_rx_hdl()`（仅声明，`tx_mac_task.h:231`–232）均无调用者；`stub_init_harq_buffer()` 整段注释（5304–5312）；`fillArqDiscardSdu()` 的两处调用都在 `#if 0` 内（4553、4718），AM 显式丢弃信令实际不发，接收侧只能等重传次数超限自然停发。
- **无 HARQ 实体、不选 MCS/功率**：MAC 无 HARQ 进程表/软合并缓冲，HARQ 在 L1C；MAC 仅通过 `L1C_MAC_RETX_PDU_DEMAND`（6862）把重传 PDU 数记入 `harqnum[]`（1942–1961）供资源估算，并用 `e_TXED_NAK_HARQ_DEALY_TMR` 给 PHY 让路；`maxTbSize` 由 L1C 给定，MCS 只在动态调度资源估算里被读一次（6019–6025）。
- **并发与索引**：`TXMAC_PENDING_LIST_PROTECT=1` 但实现只是 `assert`（`tx_mac_task.h:16`–17、212），跨任务写队列依赖 ring 的单生产者/单消费者性质；`getNodeIdx()` 把 1~32 的 nodeId 直接减 1（`tx_mac_task.h:258`–282），目标为 0 或越界时目标板只打日志并返回 0，会产生**指向 0 号槽的静默错投**。另注意 `amEntitySyncLostCleanup()` 在 5124 与 5142 行有**两份定义**（`#if`/`#else`），改动前先确认编到哪一份。


---

## 12. MAC 接收路径与 RLC 实体（module/mac：rx_mac_task / mac_rlc_* / mac_common）

### 12.1 职责与定位

本模块是 PS 侧 L2 的接收半部：把 L1C 送上来的 `L1C_RX_SF_RX_IND`（一个子帧最多 2 个 TB）解析成 MAC PDU，按子头里的 4bit `sduType`（功能上等价于 LTE 的 LCID）分流——网络控制/配置→nw Task、ARQ 反馈→txMac Task、数据 SDU→RLC UM/AM 接收机、非本机数据→txMac 转发；RLC 重组完成后按 `RX_APP_*_SDU_RX_IND` 交给 app Task。

必须先纠正三点与 3GPP 的映射差异，否则按 TS 36.322 读会全程误解：

- **没有 RB / 逻辑信道维度**。RLC 实体是 **per-peer（每个源节点一个）**，而非 per-RB：`dmacContext_t` 里 `rlcRxContext[32]`（AM 实体）、`rlcLastReorderContext[32]`（AM/UM 二级重排）、`pendingSduToApp[32]` 三张平行数组，索引统一为 `nodeIdToIndex(nodeId)=nodeId-1`（`module/mac/inc/rx_mac_task.h:13`、`module/mac/inc/mac_rlc_common.h:31`）。
- **没有 3GPP 的 RLC STATUS PDU**。状态上报被 `tArqFeedBackSduInfo`（起始 SN + 32×16bit bitmap）取代，经 MAC 子头 `SDU_TYPE_ARQ_FEEDBACK` 回传；`DRLC_AM_STATUS_RPT_INFO_S`/`ucStatusPduTriggerFlag` 是残留声明（`module/mac/inc/mac_rlc_common.h:514`、`module/mac/src/mac_rlc_am_rx.c:1399`）。
- **两级地址**：MAC PDU 头的 `srcID/destID` 是**本跳**地址（`destID==本机` 才进数据面，`module/mac/src/rx_mac_task.c:1122`）；数据 SDU 头的 `initSrcID/initDestID` 才是**端到端**地址，决定"上交 app 还是转发"（`module/mac/src/mac_rlc_am_rx.c:1580`）。此外接收侧还有一层自研的 **MAC 级重分片重组**（`reSegFI`，`module/mac/src/mac_rlc_common.c:596`）。

### 12.2 文件清单

| 文件 | 职责 | 关键入口 |
|---|---|---|
| `module/mac/src/rx_mac_task.c` | rxMac 任务主体：L1C 消息处理、MAC PDU 解复用、DMA 零拷贝、RLC 调用、10ms 周期定时器、节点离线清理 | `rxMacTaskEntry()`、`dmac_handleL1cDataIndication()`、`mac_dlDeMuxAsm_lineMem()`、`handleMacDataSdu()` |
| `module/mac/inc/rx_mac_task.h` | `dmacContext_t`（3×32 实体数组）、吞吐/丢包统计类型 | — |
| `module/mac/src/mac_rlc_am_rx.c` | RLC AM 接收机 + AM SDU 二级重排 + ARQ feedback 生成 + token 自适应复位 | `drlc_am_data_proc()`、`drlc_getArqFeedbackInfo()`、`am_reorder_data_proc()` |
| `module/mac/src/mac_rlc_um_rx.c` | RLC UM 接收机：SN 窗口、乱序缓存、分片重组、t-Reordering | `drlc_um_data_proc()`、`um_reorder_data_proc()` |
| `module/mac/src/mac_rlc_common.c` | RLC 公共层：模式分派、实体初始化/复位、向上/向 tx 递交、公共缓冲 | `drlc_recv_data_proc()`、`rx_save_sdu_to_pending_list()`、`rx_send_data_to_tx()` |
| `module/mac/inc/mac_rlc_common.h` | RLC 全部类型、位域掩码/偏移、`DRLC_ERR_*` 返回码、窗口与定时器宏 | — |
| `module/mac/src/mac_common.c` | 收发共用：PDU/SDU 头打包解包（lineMem/linkMem 两套）、CRC8、节点/邻居管理、接收内存池、重分片重组池 | `mac_unPackPduHeader_lineMem()`、`checkFcsValue()`、`rxMacMemoryAlloc()` |
| `module/mac/inc/mac_common.h` | 常量表、sduType/子帧枚举、ARQ 结构、DMA 控制块、统计类型 | — |

### 12.3 关键数据结构

**实体容器**（每节点一份，共 32）：

```c
typedef struct {
    u8 ucDmacState;                                       /*DMAC_STATE_E*/
    DRLC_CONTEXT_S     rlcRxContext[MAX_NODE_NUM];         /*AM 实体 + dataToken*/
    REORDER_CONTEXT_S  rlcLastReorderContext[MAX_NODE_NUM];/*AM/UM 二级重排*/
    RX_APP_SDU_RX_IND_S pendingSduToApp[MAX_NODE_NUM];     /*待上交 app 的批*/
} dmacContext_t;
```
（`module/mac/inc/rx_mac_task.h:13`；唯一实例 `g_stDmacContext`，`module/mac/src/rx_mac_task.c:39`）

**AM 实体状态变量**（`DRLC_AM_ITEM_S`，`module/mac/inc/mac_rlc_common.h:582`）：

| 字段 | 对应 36.322 | 用途 |
|---|---|---|
| `usVRR` | VR(R) | 首个未按序收到的 SN，重组与上报基准 |
| `usVRMR` | VR(MR) | `VR(R)+RLC_BIT_WINDOW_SIZE(64)`，初值即 64 |
| `usVRX` | VR(X) | t-Reordering 启动时的 SN 快照 |
| `usVRMS` | VR(MS) | 已收最高 SN 之前第一个有洞的 SN |
| `usVRH` | VR(H) | 已收最高 SN+1 |
| `usTReordering` | t-Reordering | 实际未参与计时，长度硬编码 `REORDERING_TIMER_DURATION` |
| `pucReasmbSdu/usReasmbSduLen` | 重组缓存 | 跨 PDU 拼 SDU；零拷贝后直接接管缓冲指针 |
| `usExpectAsmbTSN/usExpectAsmbSO` | — | 期望下一个重组 PDU 的 SN / 段偏移 |
| `stReorderList` | 重排序缓冲 | 按 SN 升序的 `DRLC_AM_PDU_S` 链（含段链） |
| `stTimerReorder` | — | `TIMER_CONTEXT_S`，10ms tick 软定时器 |
| `SrcIdCurrentHop` | — | 本跳源节点，定时器归属用 |

UM 对应 `UM_REORDER_ITEM_S`（`module/mac/inc/mac_rlc_common.h:644`）：`usVRUH/usVRUL/usVRUR/usVRUX`（VR(UH)/VR(UL)/VR(UR)/VR(UX)）+ `usExpectAsmbSN/usExpectSuccAsmbSN` + `pstPduBeforeVRUX`（超时后快速更新的锚点）。二级重排用 `AM_REORDER_ITEM_S`（`:624`，以端到端 `initSendSduSN` 为 SN，窗口 512）与 `AM_DUMMY_PROC_CNXT_S` 哑包推进器。

**PDU/段容器**：`DRLC_AM_PDU_S`（`stPduHead`+`pstSeg` 段链+`pstLastAsmbSeg`）、`DRLC_AM_PDU_SEG_S`（`ulHeadLen/usSOStart/usSOEnd/ucRF/ucSegFI/ucLastSegFlag/ausSdulen[]`，`module/mac/inc/mac_rlc_common.h:534`）、`UM_PDU_S`（`stPduHead`+`ulPayloadLen`+`pucPayload`+`pstNextPdu`）。控制块统一由 `RXMAC_RLC_BLOCK` 池分配，单元上限 `MAX_RX_RLC_SIZE=60` 字节（`module/include/ps_sw_config.h:193`，源自 `Rlc_Ctrl_Elem_Alloc_T` 的 sizeof）。

**注意**：`DRLC_CONTEXT_S`（`module/mac/inc/mac_rlc_common.h:609`）只含 `stDrlcAmItem`+`dataToken`，**没有 UM 成员**——UM 实体实际只活在 `rlcLastReorderContext[].stUmItem`，即"UM 直接进二级重排"，与 AM 的"AM 实体→二级重排"两段式不同构。

MAC 侧：`tMac_Pdu_Header_Info`（`protoVer:4/netType:4/netID:8/srcID:6/destID:6/dataSduFlg:1/rsv:3/sduNum:8/FCS:8`，`module/mac/inc/mac_common.h:401`）、`tMac_TB_Info`（按类分装的子头数组 `astNetCtrlSduInfo[64]`/`astArqSduInfo[32]`/`astDataSduInfo[64]`，`:517`）、`tDataSduHeader`（数据 SDU 头的位域镜像，`:453`）、`rxMacPduCtrl_t`/`rxMacPduDMACtrl_t`（DMA 上下文，各 8 份池化，`:595`）、`reSegSduItemPool_t`（AM/UM 各 1024 项重分片池，`:722`）。

### 12.4 关键函数与调用关系

```
l1crx_task (L1CRX_TASK_ID)
  └─ps_SendMsg(L1C_RX_SF_RX_IND) ──► rxMacQ
rxMacTaskEntry (rx_mac_task.c:1964)
  ├─dmac_handleL1cDataIndication (1600)      ── 取 PDU 控制块，逐 TB
  │   └─dmac_handle_pdu_data (1536)
  │       └─mac_dlDeMuxAsm_lineMem (991)
  │           ├─mac_unPackPduHeader_lineMem (mac_common.c:1282)  子头遍历
  │           ├─checkFcsValue (mac_common.c:546)                 头 CRC
  │           ├─dmac_networkSduProc_lineMem (610)  ──► nw Task
  │           ├─dmac_arqSduProc (688) ──► rx_send_arq_feedback_to_tx / drlc_handleArqDiscardInfo
  │           └─[destID==self] 逐 SDU 分配 + 配 DMA + mac_unPackDataSduHdr_lineMem
  ├─triggerRxMacPduDMACtrl (324) ──► Dma_Data_Transfer
  │   └─rxMacDmaCbEntry (210) ──post MAC_RX_DMA_FIN_EVENT──► rxMacQ
  ├─mac_rx_dma_finish_hdl (1736) → handleMacDataSdu (1428)
  │   ├─drlc_recv_set_pdu_info → drlc_recv_data_proc (mac_rlc_common.c:572)
  │   │   ├─[UM] drlc_um_data_proc → um_reorder_data_proc
  │   │   │        ├─um_accept_new_sdu_in_order  (顺序)
  │   │   │        └─um_create_sdu + um_accept_new_pdu_out_order (乱序)
  │   │   └─[AM] drlc_am_data_proc (mac_rlc_am_rx.c:1724)
  │   │            ├─drlc_am_data_pdu_check_validity (676)
  │   │            ├─drlc_am_accept_new_pdu_in_order (1504) / drlc_am_accept_new_pdu (1395)
  │   │            │     └─drlc_am_pdu_list_insert_inorder → drlc_am_var_update (1332)
  │   │            └─drlc_am_dump_data_to_reassemble (901) → drlc_am_reasmb_sdu (237)
  │   │                     ├─[本机] am_reorder_data_proc (3400) → am_pdu_in_order (3183)
  │   │                     │        └─rx_save_sdu_to_pending_list / rx_send_sdu_to_app
  │   │                     └─[他机] rx_send_data_to_tx (mac_rlc_common.c:466)
  │   └─setArqFeedbackInfo (1403) + MAC_TX_ARQ_RPT_UPDATE_EVENT ──► txMac Task
  └─[MAC_PERIODIC_TIMER_ID] rx_mac_periodic_timer_hdl (1878)
        └─drlc_am_tick_timer / am_tick_timer / um_tick_timer（遍历 32 节点）
```

### 12.5 核心流程：收到一个 MAC PDU 之后发生了什么

**12.5.1 入口（L1C → rxMacQ）。** L1CRX 组好子帧后发 `L1C_RX_SF_RX_IND` 给 `MAC_RX_TASK_ID`（`module/l1c/src/l1crx_task.c:2187`），消息体含 `frame/subframe/tb_num/lengthTB1/lengthTB2/discardTB1/discardTB2/pPayloadTB1/pPayloadTB2/dmac_l1c_buffer_p`（`module/l1c/inc/psinterface.h:551`）。`rxMacTaskEntry` 从 `rxMacQ` pend（`module/mac/src/rx_mac_task.c:1987`），`DMAC_IDLE` 态分派：`L1C_RX_SF_RX_IND`→`dmac_handleL1cDataIndication`，`MAC_PERIODIC_TIMER_ID`→`rx_mac_periodic_timer_hdl`，`MAC_RX_DMA_FIN_EVENT`→`mac_rx_dma_finish_hdl`（`:2018`–`:2038`）。

**12.5.2 建立接收上下文。** `dmac_handleL1cDataIndication` 从 8 个 `rxMacPduCtrl_t` 池取一个（`:1615`；`constructRxMacPduCtrl` 顺带占 DMA 控制块），失败则释放 L1C 缓冲返回。TB1/TB2 分别按 `pPayload != NULL && length > 0 && discardTBx == 0` 置位 `tbBitMsk` 并各调一次 `dmac_handle_pdu_data`（`:1627`/`:1654`）。**TB 是最小处理单元**：两 TB 都解析完才统一做 token 校验与 DMA 触发，同子帧两 TB 只付一次搬运开销。

**12.5.3 MAC PDU 解析（子头遍历）与 CRC。** `mac_unPackPduHeader_lineMem` 用 `codec_GetBits` 按位取固定头 `protoVer:4→netType:4→netID:8→srcID:6→destID:6→dataSduFlg:1→rsv:3→sduNum:8`，再按 `sduNum` 循环取 **4bit sduType + 16bit length**；`sduNum` 为奇数补 4bit 对齐，末取 8bit FCS（`module/mac/src/mac_common.c:1295`–`:1367`）。子头按 sduType 落进不同数组并计数，未知 type 返回 -1 丢包（`:1349`）。随后 `checkFcsValue(pPduData, prasLen-1, FCS)`——**CRC8 只覆盖 MAC 头（不含 FCS 字节），不覆盖净荷**（`module/mac/src/rx_mac_task.c:1028`；CRC 实现 `module/mac/src/mac_common.c:546`/`:611`）。净荷正确性完全依赖 RLC SN、ARQ 反馈与上层校验和。子头数组越界仅由 `assert(assertAryOob == 0)` 兜底（`:1382`）。

**12.5.4 LCID 分派（sduType）。** `pCurrDataSeg` 前移到净荷起点后按固定顺序消费（`module/mac/src/rx_mac_task.c:1038`–`:1118`）：

| sduType | 值 | 处理 | 去向 |
|---|---|---|---|
| `SDU_TYPE_NETWORK_CONFIG` | 9 | `dmac_networkSduProc_lineMem` | `NW_SDU_BLOCK`+`ps_SendMsg(RX_NW_*_RX_IND)`→nw |
| `SDU_TYPE_NETWORK` | 7 | 同上；`get_networkSduType` 按首字节映射 msgId，BEACON 时置 `beaconRxSfIdx` 位图 | nw |
| `SDU_TYPE_BETWEEN_DIFF_NETWORKS` | 8 | `dmac_networkBtwDiffSduProc`，**空实现 return FAIL** | 未实现 |
| `SDU_TYPE_ARQ_FEEDBACK` | 4 | `dmac_arqSduProc`→`rx_send_arq_feedback_to_tx` | `RX_TX_ARQ_FEEDBACK_MSG`→txMac |
| `SDU_TYPE_ARQ_DISCARD` | 5 | `drlc_handleArqDiscardInfo`，按 bitmap 逐 SN 造 dummy PDU | 推进本机 AM 窗口 |
| `SDU_TYPE_ARQ_RESET` | 6 | 空（仅注释） | — |
| TM/UM/AM/AM_RE_DATA | 0/1/2/3 | 交给 RLC（见 12.5.6/12.5.7） | app 或 txMac |

网络 SDU 独立缓冲、独立任务：`osalBlockGetApi(NW_SDU_BLOCK, length+sizeof(nwSduIndMsg_t)+1)`，填 `macRxheader_t{sduType,srcID,destID,dataLen}` 后 `ps_SendMsg(..., NW_TASK_ID, ...)`（`:626`–`:670`）。ARQ SDU 有一处隐式依赖：无论哪类都用 `stArqSduInfo.sdu.stArqDiscardInfo.receiveID` 过滤（union 同偏移，`:1111`）。

**12.5.5 零拷贝搬运与兜底。** 数据 SDU 只在 `destID == getSelfNodeId()` 时处理（`:1122`）。逐个 SDU：`rxMacMemoryAlloc(length)`（`SDU_BLOCK`，≤1536B）→ `mac_unPackDataSduHdr_lineMem` 解 12 字段头（`initSrcID:6/initDestID:6/initSendSduSN:10/routeHopMax:5/routeHopRemains:5/sduSendSN:16/sduFragTag:2/macIdOptFlag:1/priority:2/cipherFlag:1/reSegFI:1/reSegLastFlag:1`，条件字段 `reSegOffSet/reSegOrgSduPayLen/cipherInfo` 与双 48bit MAC 地址，`module/mac/src/mac_common.c:817`–`:845`）→ `sduDataLen = length - hdrLen` → `m_cfgDma(dst,src,len)` 只登记（`:1176`）。任一 SDU 解析失败或内存不足则**整 TB 回滚**（`rxMacMemoryReleaseAll`，`:1197`）。两 TB 登记完才 `triggerRxMacPduDMACtrl` 批量搬（`:1713`）；DMA 完成中断回调 `rxMacDmaCbEntry` 释放 L1C 缓冲并投 `MAC_RX_DMA_FIN_EVENT`（`srcId` 高 8 位放 `MAC_RX_DMA_ID`、低 8 位放池索引，`:227`）。**DMA 触发失败自动降级 memcpy**（`fallbackRxMacPduDMACtrl`，`:341`）并在同一次调用内直接 `handleMacDataSdu`，保证不丢包。

**12.5.6 进入 RLC（判重第一道闸门）。** `handleMacDataSdu` 遍历 `tbBitMsk`、校验 `srcID∈[1,32]`、`drlc_recv_set_pdu_info` 记本跳源，再逐 SDU `mapSduTypeToRlcMode` + `drlc_recv_data_proc(payload, sduDataLen, mode, &rlcRxContext[idx], sduHdr)`（`module/mac/src/rx_mac_task.c:1448`–`:1494`）。`drlc_recv_data_proc` 只做 `RLC_PDU_MIN_LEN(2)` 下限与模式分支（`module/mac/src/mac_rlc_common.c:587`），UM 带 `reSegFI` 时先走 MAC 级重分片重组再进 RLC（`:596`）。返回非 `DRLC_SUCC` 时调用方立即 `rxMacMemoryRelease`——零拷贝体系下的唯一泄漏防线。

### 12.5.7 RLC AM 接收机

**校验与头重建**：`drlc_am_data_pdu_check_validity` 把 MAC 的 `tDataSduHeader` 拷成 `PDU_HEAD_S`，`ucSegFI = sduFragTag`，`usSOStart=0`，`ulHeadLen = 7(+12 若带 MAC 地址)`，`ausSdulen[0]=ulPduLen`——**零拷贝改造后 `ulPduLen` 已是纯净荷长度**（`module/mac/src/mac_rlc_am_rx.c:676`–`:753`）。

**顺序快速路径**：`SN==VR(R)` 且链头不是 VR(R) 时走 `drlc_am_accept_new_pdu_in_order`：先推 `VR(H)`、`VR(R)`（同步 `VR(MR)=VR(R)+64`）、`VR(MS)`，再 `drlc_am_reasmb_sdu` 就地重组递交，最后按链头是否等于新 VR(R) 决定"更新 VR(R)/VR(MS)+dump"还是"只起停 t-Reordering"（`:1540`–`:1676`），省掉"先入链再出链"。

**重复包丢弃**：`L2_DIFF_MOD(SN, VR(R), 1024) >= RLC_BIT_WINDOW_SIZE(64)` 即判重复/超窗，返回 `DRLC_ERR_DUP_PDU`，由上层释放载荷（`:1782`–`:1817`）。窗口仅 64（3GPP 为 512），符合 mesh"低时延、靠 ARQ 快重传"的取向。

**乱序缓存与变量更新**：窗口内 `drlc_am_create_pdu_node` 建节点（1 段，`pucPayload` **接管** DMA 缓冲指针）→ `drlc_am_pdu_list_insert_inorder` 按 SN 插入 → `drlc_am_var_update` 依次：①`SN>=VR(H)` 则 `VR(H)=SN+1`；②`drlc_am_update_vrms`；③`drlc_am_update_vrr`（`SN==VR(R)` 且段齐则连续推进并同步 `VR(MR)`）；④`dump_data_to_reassemble`；⑤`reordering_t_proc`（`:1332`–`:1379`）。链表 head/tail/num 不一致时 `drlc_am_pdu_list_exception_handle` 把 `VR(R)=VR(X)=VR(MS)=VR(H)` 并清链（`:756`）。

**STATUS PDU 的实际形态（ARQ feedback）**：`drlc_getArqFeedbackInfo` 取 `VR(R)/VR(H)`，`diff>64` 放弃上报；否则填 `sendID=对端`、`receiveID=自己`、`sduSN=VR(R)`（首个未正确收到）、`sduFeedBackMapNumIdx=(diff-1)>>4`，`feedBackMap[32]` 先全 0xFF（**1=NACK、0=ACK**），再遍历重排序链把已收 SN 清位，最后把末位右侧清零（`:1915`–`:1994`）。`receiveWindows(10bit)`+`rsv(6bit)` 被"劫持"为 32bit ARQ token（`genArqTokenReceiveWindows`/`genArqTokenRsv`，`:18`/`:23`）。结果落进 `g_ArqRptCtrl.arqRptElem[idx]`（`setArqFeedbackInfo`，`module/mac/src/rx_mac_task.c:1403`）并发 `MAC_TX_ARQ_RPT_UPDATE_EVENT`（`:1522`），由 tx 打包成 `SDU_TYPE_ARQ_FEEDBACK` SDU 回传对端。

**NACK 触发条件三处**：①收到含 AM 数据 SDU 的 PDU（`handleMacDataSdu` 末尾无条件刷新）；②周期性报告（`enArqRptGenPeriodical` 打标 + `arqRptGenRxTick`，`ARQ_PROC_DEAD_TH=200` tick≈2s 无 RX 则自动关周期报告，`:1854`）；③对端 ARQ discard 通知按 bitmap 造 dummy PDU，把"对端已丢弃"的 SN 当已收推进窗口（`drlc_handleArqDiscardInfo`，`module/mac/src/mac_rlc_am_rx.c:2230`）。

**t-Reordering**：`drlc_am_reordering_t_proc` 照 36.322——运行中若 `VR(X)==VR(R)` 或 `VR(X)` 出窗则停；未运行且 `VR(H)>VR(R)` 则启动并 `VR(X)=VR(H)`（`:1275`–`:1315`）。`drlc_am_tick_timer` 每 10ms 累加，超时进 `drlc_am_timer_reorder_expired`：停表→找 `VR(X)-1` 之后节点→前移 `VR(MS)`→若仍落后 `VR(H)` 超窗则重启并 `VR(X)=VR(H)`（`:1125`–`:1207`）。长度 `REORDERING_TIMER_DURATION=300`（tick），而宏旁注释写 5000ms，**注释与实现不符**（`module/mac/inc/mac_rlc_common.h:123`）。

**重组与递交**：`drlc_am_dump_data_to_reassemble` 从链头顺序消费窗口内 PDU，对每个未组装 SEG 调 `drlc_am_reasmb_sdu`，按 FI 分支：FI=0 整 SDU 直接送；FI=1（首段）`drlc_am_buff_reasmb_sdu` 接管指针暂存；FI=2（尾段）补上被跳过的首段后逐段送出；FI=3（中间段）`drlc_am_buff_reasmb_sdu_combine` 拼接（超 `RLC_MAX_MALLOC_SDU_LEN` 会重 malloc 并搬迁，`:139`）。拼满一个 SDU 且 `usRlcSduLen>0` 时：`initDestID==self`→`am_reorder_data_proc`（二级重排），否则 `rx_send_data_to_tx`（转发，`routeHopRemains<=1` 直接丢弃，`module/mac/src/mac_rlc_common.c:476`）。节点释放用 `drlc_am_free_pdu_node(pdu, FALSE)`——**不释放载荷**，指针所有权已交出（`:1046`）。

**二级重排（本工程特有）**：`am_reorder_data_proc` 是又一层 512 窗口重排，但 SN 用**端到端** `initSendSduSN`，专治多跳转发乱序（`module/mac/src/mac_rlc_am_rx.c:3400`）。顺序路径 `am_pdu_in_order` 决定最终去处：`cipherMode!=0` 交 `addNewSduDataToDecrySduPendingList` 等解密，否则 `rx_save_sdu_to_pending_list` 批处理上交（`:3242`）。另有哑包机制：`am_dummy_proc_data_tick` 每 `tickTh` 造一个空 SDU 强推 `VR(R)`，避免纯丢包导致窗口永久卡死（`:3563`）。

### 12.5.8 RLC UM 接收机

UM 无 ARQ、无状态上报，只有"窗口 + t-Reordering"。`drlc_um_data_proc` 先 `drlc_um_pdu_check_validity`（同样重建头，`ulHeadLen = GET_MAC_HEADER_SDU_LEN(...)`，`module/mac/src/mac_rlc_um_rx.c:53`），再按 `initDestID==self` 分流：本机→把 SDU 信息挂到 `stUmItem.stRlcSduInfo`（**指针传递**）后进 `um_reorder_data_proc`；他机→`rx_send_data_to_tx`（`:1378`–`:1414`）。

**SN 窗口**：`VR(UH)` 最高已收+1、`VR(UL)` 窗口下界、`VR(UR)` 首个未收、`VR(UX)` 定时器快照，`usExpectAsmbSN/usExpectSuccAsmbSN` 分别记"期望收到/期望重组成功"，两者不一致则清空重组长度。宏 `RLC_REORDER_WINDOW_SIZE_UM=1024`、模数 `RLC_BIT_SN_MODULUS_UM=UM_SEND_SN_MSK+1`（`module/mac/inc/mac_rlc_common.h:257`）。

- **顺序**：`SN==VR(UR)`→`um_accept_new_sdu_in_order`：按 `SN∈[VR(UL),VR(UL)+1024)` 更新 `VR(UH)/VR(UL)`，`VR(UR)+1`，`um_reasmb_sdu` 重组，再从链表续 dump；最后按"链表空/非空"及 `VR(UR)` 与 `VR(UX)/VR(UL)` 关系起停 t-Reordering（`:813`–`:952`）。
- **重复**：`um_check_pdu_in_dup_window` 双条件判定——`(SN∈[VRUL,VRUR) 且超窗) || (SN∈[VRUL-1024,VRUL))`，后者专门拦 16bit SN 环回后落进旧窗口的老包（`:981`）。
- **乱序**：`um_create_sdu`（控制块 `RXMAC_RLC_BLOCK`，载荷接管，`:1024`）+ `um_pdu_insert_inorder`（同 SN 返回 `DRLC_ERR_DUP_PDU`，`:1052`）+ `um_var_update` 更新四变量并起停定时器（`:1128`）。
- **超时**：`um_reordering_t_expire`：停表→`um_update_vrur` 前移→`um_dump_data_to_reassemble(VR(UR))` 把窗口外 PDU **全部重组上交**（无 ARQ 只能"等不到就放弃并上报空洞"），必要时重启并重置 `pstPduBeforeVRUX`（`:751`）。
- **分片重组**：`um_reasmb_sdu` 与 AM 同构，FI 0/1/2/3 走 `um_sdu_send_to_reorder`/`um_buff_reasmb_sdu`/`um_buff_reasmb_sdu_combine`（`:357`）。

递交与 AM 共用 `rx_save_sdu_to_pending_list`（`!PC_TEST`）或 `rx_send_sdu_to_app`（`PC_TEST`），带 `RLC_UM_MODE` 标记。

### 12.5.9 mac_rlc_common 与 mac_common 的复用内容

**公共类型与工具（mac_rlc_common）**：

- 返回码：`DRLC_RETURN_VALUE_TYPE_ENUM` 从 0 成功后跳到 3000 起，80+ 个 `DRLC_ERR_*`（长度、SO 越界、段/PDU 数不匹配、重复包、NACK 超限、重建立范围…），全模块统一错误语义（`module/mac/inc/mac_rlc_common.h:144`）。
- 位域工具：`RLC_FILL_FIELD_IN_ONE_BYTE`/`RLC_FILL_FILED_IN_TWO_BYTE` 及 PARSE 版宏 + 全套 `MASK/BIT_OFFSET/BYTE_OFFSET` 常量，用于手工拼 RLC 头（本工程 AM/UM 头实际由 `tDataSduHeader` 承载，这批宏多为备用）。
- 缓冲管理：`pl_l2_malloc_dl` 在非 WIN32 下映射 `rx_rlc_malloc`（`RXMAC_RLC_BLOCK`，≤60B，管 PDU/SDU 控制块），数据缓冲走 `rxMacMemoryAlloc`（`SDU_BLOCK`，≤1536B），`pl_l2_free_dl`→`rx_rlc_free`。
- 实体生命周期：`drlc_am_item_init`（仅置 `VR_MR=64` 并停表）、`am_reorder_item_reset`（清链+`VR_MR=512`+装定时器长度）、`um_reorder_item_reset`（清链+`VR(UL)=VR(UH)-1024`）。
- 向上递交（批处理）：`rx_save_sdu_to_pending_list` 把 SDU 指针存进 `pendingSduToApp[]`，并用 `rlcDataReportMan.bitmap/queueId[64]` 记录本轮有数据的源；攒满 `DATA_SDU_MAX_COUNT(64)` 立即发，否则由 10ms 定时器或 `handleMacDataSdu` 末尾按 bitmap 统一 `rx_send_pending_sdu_to_app`——一条消息带多个 SDU，显著减少 app 任务唤醒（`:293`/`:335`）。单条快路径 `rx_send_sdu_to_app` 按 AM/UM 发 `RX_APP_AM/UM_SDU_RX_IND`（`:425`–`:452`）。
- 横向递交：`rx_send_data_to_tx`（进 `addRelaySduDataToSduaPendingList` 的 tx 待发链）、`rx_send_arq_feedback_to_tx`。
- 自适应复位：`drlc_recv_data_token_hdl` 比对 `dataToken`（MAC 头 `protoVer/netType/netID` 拼成的 12bit 值，`module/mac/src/rx_mac_task.c:95`）。相等正常；`+1` 视为抖动仅告警；其它不一致判对端 reset，`drlc_am_adaptive_reset` 先以 `upload=TRUE` flush AM 链（尽量救出可上交数据）再 `drlc_am_item_init`（`module/mac/src/mac_rlc_common.c:662`、`module/mac/src/mac_rlc_am_rx.c:2408`）。

**跨收发复用（mac_common）**：

- 头构造/解析双实现：`*_lineMem`（连续 buffer + `tCodec_Context` 位操作）与 `*_linkMem`（`tData_Unit` 链式块）。**默认只用 lineMem**：`USE_LINK_MEMORY` 在 `module/mac/inc/mac_common.h:24` 被注释，`dmac_handle_pdu_data` 走 `#else`（`module/mac/src/rx_mac_task.c:1578`），linkMem 全套（约 800 行，`module/mac/src/mac_common.c:1865` 起）属死代码。
- CRC8：`get_crc8`（表驱动，初值 0xFF 取反）→ `get_macPduHdrFCS_lineMem/linkMem` 计算，`checkFcsValue` 只做比较。
- 常量表（`module/mac/inc/mac_common.h`）：`MAC_MAX_SUBHEADER_NUM 255`、`MAC_RX_PDU_LEN 10240`、`DATA_SDU_MAX_COUNT 64`、`ARQ_SDU_MAX_COUNT 32`、`NET_CONTROL_SDU_MAX_COUNT 64`、`ARQ_FEEDBACK_MAP_LEN 32`、`MAC_MAX_TB_NUM 2`、`RX_MAC_MAX_DMA_TASK 8`、`TX_AM_ARQ_MAX_WIN_LEN 64`、`MIN_SEGMENT_LEN 50`、`MAX_AM_ARQ_TX_TIMES 8`、`NODE_CAPACITY_MSK 0x3F`、`MAC_AM_PENDING_LIST_LEN 1024`；SDU 头长 `GET_MAC_HEADER_SDU_LEN = 7 + 12·mac + 1·cipher + 4·rf`（`:136`）；`get_macPduHeaderLen_lineMem` 按"固定头+PDS 子头+奇数补齐+FCS"累加（`module/mac/src/mac_common.c:1021`）。
- 节点/链路管理：`getSelfNodeId()`（PC 仿真用 stub，目标态 `get_own_node_id()`）、`getNextHopNodeId()`（`find_nexthop()`）；`nbrNodeOfflineCheck` 比较前后 1 跳邻居 bitmap，差集节点依次 `nbrNodeOfflineRstTxMac/RstRxMac/RstCipher`，其中 RstRxMac 把该节点三条链（AM 实体、AM 二级、UM 二级）与待上交队列全清并重建（`module/mac/src/mac_common.c:2833`–`:2901`、`module/mac/src/rx_mac_task.c:848`）。
- 接收内存：`rxMacMemoryAlloc/Free` 由 `RX_MAC_SYSTEM_MALLOC`（默认 0，`module/mac/src/mac_common.c:30`）在 `osalBlockGetApi(SDU_BLOCK)` 与 `malloc` 间切换。
- 重分片重组池：`reSegSduItemPool_t`（AM/UM 各 1024 项，按 `sduSendSN % capacity` 散列，`module/mac/inc/mac_common.h:722`），`reSegSduReassembleData` 依 `reSegOffSet/reSegLastFlag` 把同一 SDU 多分片拼回（`module/mac/src/mac_common.c:3213`），`reSegSduReassembleTimeoutCheck` 在 10ms tick 里以 `MAX_RESEG_REASSEMBLE_SDU_TH(512)`ms 超时清理（`:3166`）。
- 统计：`sduStatics_t`（UM/AM 两组，新收/转发/加密计数 + 按优先级/数据类型分布）、`sduTput_t`、`cipherPrintInfo_t`（`module/mac/inc/mac_common.h:647`–`:708`）；接收侧另有 `rxMacTputInfo_t`（各阶段字节数、丢字节数）与 `rxMacSduStatistics_t`（按节点统计 UM/AM 的 SN 缺口）。
- **MCS/TBS**：`mac_common.c/h` 中**没有** MCS/TBS 计算表。MCS 决策在 `module/l1c/src/l1c_txctrl.c:1018 getMaxMcsSnr()`、TB 尺寸在 `:2540 mac_calc_maxTB_size()`，mac 侧只是调用者（`module/mac/src/tx_mac_task.c:6021`），接收路径完全不涉及。

### 12.6 关键全局变量与宏开关

| 名称 | 位置 | 说明 |
|---|---|---|
| `g_stDmacContext` | `module/mac/src/rx_mac_task.c:39` | 唯一接收域上下文（3×32 实体） |
| `g_rxMacPduCtrlPool[8]` / `g_stMacDlTbInfoPool[8][2]` / `g_rxMacPduDMACtrlPool[8]` / `g_rxMacPduDMAConfigPool[8]` | `:67`–`:72` | 池化 DMA 上下文；`m_status` 做分配仲裁，耗尽时 `g_RxMacCtrlAllocErrCnt++` 并丢包 |
| `g_rxMacDmaProfile` | `:73` | DMA 实例（`chanNum=2`、`instId`、回调 `rxMacDmaCbEntry`） |
| `g_ArqRptCtrl` | `:37`（定义在 tx 侧） | 32 个 ARQ 报告控制块，RX 写 TX 读 |
| `g_rxMacTputInfo` | `:79` | 吞吐统计，10ms tick 每 100 tick（1s）打印并清零 |
| `g_rxMacSduCnt[33]` | `module/mac/src/mac_rlc_common.c:40` | 按节点的 UM/AM SN 连续性与丢包数 |
| `rlcDataReportMan` | `module/mac/src/mac_rlc_common.c:43` | 本 TTI 待上交源节点 bitmap + `queueId[64]` |
| `g_macRlcPeriodicTimerEn` | `module/mac/src/rx_mac_task.c:54`/`:57` | 10ms 定时器总开关（PC_TEST 默认关，目标态默认开） |
| `timer10ms_macRlc` | `:43` | 唯一 10ms 定时器；`timer10ms_macRlcEntry` 同时向 rxMac 与 txMac 投 `MAC_PERIODIC_TIMER_ID` |

关键宏：AM 侧 `RLC_BIT_WINDOW_SIZE(64)`/`RLC_REORDER_WINDOW_SIZE(512)`/`RLC_BIT_SN_MODULUS(1024)`；UM 侧 `RLC_REORDER_WINDOW_SIZE_UM(1024)`/`RLC_BIT_SN_MODULUS_UM(0x10000)`；`RE_ORDER_TIM_INTV(10)`、`REORDERING_TIMER_DURATION(300)`、`REORDERING_TIMER_DURATION_UM(500)`、`MAC_RST_TOKEN(1)`（token 自适应复位开关）、`USE_LINK_MEMORY`（关）、`RX_MAC_SYSTEM_MALLOC(0)`、`PC_TEST/WIN32`（决定定时器倍率 `TIME_TO_TICKS(50)`、走批处理还是直发 app）、`RX_MAC_SYS_DBG_LVL(INF)` 与 `RX_MAC_APP_DATA_IND_PRINT`/`RX_MAC_RLC_UMCK_DETAIL`/`RX_MAC_RLC_AMCK_DETAIL`（均 0）。

### 12.7 对外接口

| 方向 | 接口 | 说明 |
|---|---|---|
| 向上（数据） | `RX_APP_SDU_RX_IND`（批量）/`RX_APP_AM_SDU_RX_IND`/`RX_APP_UM_SDU_RX_IND` → `APP_TASK_ID` | `MSG_BLOCK` 承载 `RX_APP_SDU_RX_IND_S` 或 `RX_APP_DATA_SEND_IND_MSG_S`，数据体零拷贝 |
| 向上（控制） | `RX_NW_*_RX_IND`（beacon/随机接入/入网/带宽申请·授权…）→ `NW_TASK_ID` | `nwSduIndMsg_t` + `NW_SDU_BLOCK` |
| 向下 | `Dma_Data_Transfer`、`dmacL1cBufferRelease`、`osalBlockGetApi/PutApi`、`osalQueuePend/Post`、`osalTimerCreate/Start` | 依赖 `Dma_Instance_Create`（channel 2）与 L1C 共享缓冲 |
| 横向→txMac | `RX_TX_ARQ_FEEDBACK_MSG`、`MAC_TX_ARQ_RPT_UPDATE_EVENT`、`addRelaySduDataToSduaPendingList` | ARQ 反馈与数据转发 |
| 横向←nw/l1c | `query_1hop_neighbor_map()`、`get_own_node_id()`、`find_nexthop()`、`addNewSduDataToDecrySduPendingList()`（解密队列） | 节点信息、路由、解密 |

### 12.8 阅读要点与代码陷阱

1. **别按 3GPP 找 STATUS PDU / RB**。搜 `STATUS PDU` 只会命中注释；状态上报是 `tArqFeedBackSduInfo`，实体是 per-peer。反而 `DRLC_AM_STATUS_RPT_INFO_S`、`usStatusPduTriggerFlag` 等残留字段会让人误以为存在 poll/status 机制。
2. **零拷贝的所有权规则是最大陷阱**。载荷指针沿 `L1C DMA buffer → RLC PDU/SEG 节点 → 上层 msg` 单向流动；失败分支必须显式 `rxMacMemoryRelease`，而"节点释放"函数常带 `flushPayload` 参数且传 `FALSE`（`drlc_am_free_pdu_node(pdu, FALSE)`、`drlc_am_free_pdu(pdu, FALSE)`）。漏一处即池泄漏，重一处即 double free。
3. **UM 的 SN 位宽自相矛盾**。注释写"10bit sn"，但 `UM_SEND_SN_MSK=0xFFFF`、`RLC_BIT_SN_MODULUS_UM=0x10000`，而窗口/判重全用 1024；AM 则是 `AM_SEND_SN_MSK=0x3FF`+模 1024。即 UM 的 SN 实际是 16bit 环，只在极长运行后回绕，tx 侧打包 SN 必须对齐这个事实（`module/mac/inc/mac_common.h:111`–`:119`）。
4. **`RLC_BIT_SN_MODULUS_UM` 依赖后定义的宏**：`mac_rlc_common.h:258` 使用 `UM_SEND_SN_MSK`，而它在 `mac_common.h:116` 定义，靠 include 顺序成立，单独包含 `mac_rlc_common.h` 并不自洽。
5. **两级地址易混**：MAC 头 `destID` 决定"是否进数据面"（`rx_mac_task.c:1122`），SDU 头 `initDestID` 决定"上交还是转发"（`mac_rlc_am_rx.c:1580`）。"发给我的转发包"两字段都满足，"发给我的终点包"只有前者满足。
6. **ARQ SDU 的类型判断走 union 成员**：过滤 `receiveID` 时对 FEEDBACK/DISCARD/RESET 都读 `stArqDiscardInfo.receiveID`，靠 union 偏移一致才正确（`rx_mac_task.c:1111`）。改动任一变体布局会静默破坏过滤。
7. **大量未实现桩与 `#if 0`**：`dmac_dataSduProc`（空 switch）、`dmac_networkBtwDiffSduProc`（return FAIL）、`dmac_networkSduProc_linkMem`（`ps_SendMsg` 被 `#if 0`）、`validateDataBuffRx`、`mac_dlDeMuxAsm_lineMem_debug`。见"函数存在却无调用者"时先确认是否历史分支。
8. **`assert` 承担边界检查**：`mac_unPackPduHeader_lineMem` 用 `assert(assertAryOob == 0)` 防子头数组越界（`mac_common.c:1382`），`RXMAC_ASSERT` 直接映射 `assert`。release 构建去掉 assert 后，畸形的 `sduNum` 可越界写。
9. **CRC 只覆盖 MAC 头**，不校验净荷，也不校验子头 `length` 与剩余长度是否一致——`remainsLen` 最终只打日志不 assert（"剩余长度常因 padding 非 0"，`rx_mac_task.c:1230`）。畸形长度会让后续 SDU 解析整体错位。
10. **定时器是"软定时器"**：`TIMER_CONTEXT_S` 不是 OS 定时器，而由唯一的 10ms 周期消息累加 `tmrTick10ms`，32 个节点的 AM/UM/二级重排定时器都在同一循环里 tick（`rx_mac_task.c:1920`）；周期消息被阻塞则全部同步延迟。
11. **`drlc_am_item_init` 只清空并置 `VR_MR=64`**，`VR(R)/VR(H)/VR(MS)/VR(X)` 全 0，且不 flush 已有链表——假设调用者（`dmac_rlc_init`、`nbrNodeOfflineRstRxMac`、`drlc_am_adaptive_reset`）已先清链，单独调用会泄漏节点。
12. **UM 重分片分支提前 return**：`drlc_recv_data_proc` 的 UM+`reSegFI` 路径在 `freeReSegSduItem` 后直接 `return DRLC_SUCC`（`mac_rlc_common.c:612`），跳过统一返回点，易被误判为"返回值未被使用"。


---

## 13. 网络层：接入、同步、拓扑与路由（module/nw）

`module/nw` 把 L1C 上报的小区搜索/测量结果与 MAC 上报的 beacon、控制报文，收敛成一张全网站点表（`nodeInfosBase`）、一套全局定时基准（`txTaAdj` + 系统时钟校准周期）和一张下一跳表（`routing`），再把决策下发回 L1C/MAC。本章只覆盖 `beacon / nw_access / nw_network_timing* / 拓扑路由 / 空口参数编解码 / 跳频 / NVM`；子帧调度、资源授予、`nw_task` 消息循环由另一章负责。

### 13.1 职责与定位

**形态是"有中心"的树/星形接入网，不是对等自组网。** 中心由 NVM 静态指定为 `nodeId==1`，上电后只有它直接建网：`centra_node_init()` 置 `CENTRA_NODE`、填心跳与 MAC，`create_network()` 打包 beacon 并通知 L1C 起播（`module/nw/src/nw_access.c:2184-2207`、`module/nw/src/node_infos_base.c:218-234`）。其余节点一律"搜网→选父→发 msg3→收 msg2"；搜网失败超 10 次**不自选举中心**，而是整机软复位（`nw_access.c:1033-1098`，`SoftwareReset()` 在 1095-1097）。

角色枚举有 `CENTRA/PROXY/LEAF/GATEWAY` 四种（`module/nw/inc/nw_config.h:85-92`），但全模块只有 `CENTRA_NODE`（`node_infos_base.c:228`）与 `LEAF_NODE`（`nw_access.c:950`、`:1984`）被赋值，`PROXY_NODE`/`GATEWAY_NODE` 无赋值点，`layer` 仅在中心置 1、复位清 0（`node_infos_base.c:227`、`nw_access.c:2622`）。报文却预留了多跳中继字段（`relay_father_node_id`、`tempfatherNodeId`，`module/l1c/inc/psinterface.h:603-635`），父亲维护也有 `clock_rank` 回溯（`module/nw/src/nw_father.c:60-144`）。结论：**协议框架按多跳 mesh 设计，当前构建实际只跑"中心 + 一跳叶子"的接入形态**；`DEFAULT_NW_TYPE` 取 `NW_MESH`（`nw_config.h:35-49`），并可配 `NW_D2D/NW_STAR/NW_CHAIN/NW_MESH_D2D`（`nw_config.h:24-33`）。Mesh 语义主要体现在数据面路由：连接图按 SNR 量化成代价，任一节点都能算出到任意节点的最短路，故"接入有中心、转发可多跳"。

### 13.2 文件清单

| 文件（`module/nw/`） | 职责 |
|---|---|
| `inc/beacon.h` 414、`src/beacon.c` 1508 | beacon 段结构、15 bit 时间戳与 7 位超帧算术；打包/解析、邻居老化 |
| `inc/nw_access.h` 593、`src/nw_access.c` 2749 | 接入状态机 `ra_st`、定时器表、msg2/msg3、beacon 监视链表、NVM 加载保存 |
| `inc/nw_network_timing.h` 70、`src/nw_network_timing.c` 748 | 接收窗建立/调整、参考时钟（TA）更新、钟差 X 计算 |
| `inc/nw_network_timing_util.h` 68、`src/nw_network_timing_util.c` 466 | 系统时钟校准周期修订与下次校准时刻 |
| `inc/node_infos_base.h` 348、`src/node_infos_base.c` 414 | 全局站点表定义/访问器、中心初始化、节点参数配置 |
| `inc/routing.h` 117、`src/static_routing.c` 558 | 静态 Dijkstra 路由、SNR 代价函数、`estab_router` 入口 |
| `inc/mtc_route.h` 124、`src/mtc_route.c` 745 | 多路径 MTC 路由：堆优化多路径 Dijkstra + 协商状态 |
| `inc/nw_mtc.h` 69、`src/nw_mtc_hdl.c` 574 | 拥塞通告、路由协商报文收发、环路判定 |
| `inc/nw_father.h` 33、`src/nw_father.c` 348 | 父亲丢失处理、时钟等级回溯、候选父选择 |
| `inc/intf_param_infos.h` 98、`src/intf_param_infos.c` 646 | 空口参数集（带宽/信道/PRB mask/MCS/跳频）与干扰判决结果 |
| `inc/intf_dec_handle.h` 36、`src/intf_dec_handle.c` 390 | 干扰检测触发时刻与"结果切换"时序 |
| `inc/hop_pattern.h` 287 | 256×8 与 4×4 跳频图案常量表 |
| `inc/nw_nvm_struc.h` 293 | NVM 结构：节点参数、路由参数、板级与射频校准 |
| `inc/nw_buffer.h` 143 | `nw_sdu_type_t` 报文类型表、提交 TX_MAC 的缓冲约定 |
| `inc/nw_config.h` 195 | 网络形态/角色/子帧动作/RA 周期常量 |
| `src/topo_route_task.c` 90 | 独立 topo&route 任务入口，函数体整体 `#if 0` |

### 13.3 关键数据结构

**（1）全局站点表 `nodeInfosBase_t`**（`module/nw/inc/node_infos_base.h:270-276`）是本章所有逻辑的共享内存：

| 成员 | 内容 |
|---|---|
| `localNodeInfos` | 本节点身份/能力/定时/子帧分配表 |
| `nList` | 1 跳、2 跳邻居的测量与调度表 |
| `routeTable` | 目的节点 → 主/备下一跳 |
| `topo` | 全网拓扑：心跳、父节点、角色、连接图、方向性 SNR/时延矩阵 |

`localNodeInfos_t`（`node_infos_base.h:170-229`）关键字段：`nodeId/layer/role/fatherNodeId/networkId/mac`；`ctrlSfConf/txPower/taSyncPeriod/freqBand` 与 `superFrame/radioFrame/subframe`；**`txTaAdj`（相对中心的累计发送定时补偿，全层同步核心）**、`updateRefClkEn`；`sfAssignMap[32][10]`（未来 4 个无线帧的子帧用途预排）、`beaconRxSfIdx/beaconTxSfIdx`。

`nNodefor1Hop_t`（`node_infos_base.h:98-124`）的定时字段最"物理"：`heartBeatTim`（15 bit 压缩时间戳）、`delayN2L/delayL2N`（双向传播时延）、`xN2L/xL2N`（双向钟差）、`rxWinStart/rxWinAdj`（接收窗起点与调整量）、`rssiN2L/snrN2L/cqiN2L`、`dataSfUsedMap/dataSfFreeMap`（4 区域 ×10 子帧位图）。

`topo_t`（`node_infos_base.h:241-258`）统一用 `nodeId-1` 索引：`topoUpgIdx`（版本）、`updateFlag`（路由重算触发位）、`heartBeatTim[]`、`heartbeat`（在线位图，bit0=node1）、`fatherNodeId[]`、`mac[][]`、`role[]`、`taBaseCentra[]`（各节点相对中心的 TA，随 beacon 携带）、`connectMap[]`（32×32 连接位图）、`topoEle[i][j]{snr,delayRx}`（方向性矩阵）。

`heartBeatTim` 位域：`[14:9]` 超帧号 7 bit、`[8:4]` 无线帧 5 bit、`[3:0]` 子帧 4 bit（`module/nw/inc/beacon.h:31-43`），配合 7 位环形超帧算术 `SN_SUB/SN_DIFF/SN_LOWER_EQ/A_LATER_THAN_B`（`beacon.h:63-223`）处理回绕，`SN_GREATER_THAN_RS` 比较同超帧内的帧/子帧。

**（2）beacon 分段**（`beacon.h:255-324`；`ANTI_INTERFERE` 下 seg0 布局不同）：

| 段 | 内容 |
|---|---|
| 类型 | `NW_CONFIG_AND_MAGEMENT`（与 join_req 同类型，`nw_buffer.h:33`）；nodeId==1 时附 `nwType<<4 \| sfConfig` |
| seg0 | `band/superFrameN(12)/rfn(5)/ctrlSfConf(2)/txPower(9)` + `timingAdjPeriod/topoUpdNo/hasMacAddrList/hasTimingInfos/hasSchdlInfos/maxNodeNum(6)` |
| seg1 | `heartBeatTim[]`：每个在线节点 2 字节（`max_node_cnt*2` 字节） |
| seg2 | 逐节点：`payloadLvl(4)/fatherNodeId(6)/role(3)/taAdj2CentraNode(16)/oneHopNeighborBitmap(32)` |
| seg3 | 逐对连接：`snr(16)/delayRx(16)`，构成方向性矩阵 |
| seg4 | `nextCtrlSfNum(12)/contendIntv(4)`：本节点与该邻居下一次控制子帧竞争信息 |
| 时延标志 | 2×u32 `flagDelayN2L/flagXN2L`，指示哪些节点的时延/钟差是新值，发完清零（`beacon.c:279-281`） |
| seg5 | 逐邻居 `delayN2L(16)/xN2L(16)` |
| seg6/7（ANTI） | 干扰判决 `bwSelected/chanSelected/prbMask[7]/mcs` 与检测周期 `idxOfIntfAdj/numOfDectPerSupFrm` |
| seg8（COEXIST） | 与 root 的帧偏移/帧内偏移 `valid/seq/frame_offset/offset_in_frame` |

打包顺序：类型→网络参数→MAC 列表→心跳数组→逐节点 seg2+seg3→seg4→时延标志→seg5，长度由指针差动态算出存入静态 `beacon_len`（`module/nw/src/beacon.c:140-313`）。

**（3）控制报文类型** `nw_sdu_type_t`（`module/nw/inc/nw_buffer.h:30-63`）共 28 项。本章相关：`NW_JOIN_IN_NW_REQUEST`（msg3）、`NW_JOIN_IN_NW_CONFIRM`（msg2）、`NW_CONFIG_AND_MAGEMENT`（beacon）、`NW_ROUTE_*`、`NW_TIMING_ADJUST_REQUEST/CALIBRATION`、`NW_HEART_BEAT_CHECK`、`NW_FATHER_LOST_UPDATE(_ACK)`、`NW_MTC_NET_CONGESTIION_IND`、`NW_MTC_ROUTE_NEGO_MSG`；`NW_RANDOM_ACCESS_*` 已废弃（`nw_access.c:211-274`）。这些 SDU 不各入队，而按类型索引到同一张 `pmsg_ctl_buff[NW_MSG_MAX-1]`（`nw_buffer.h:76-80`），由 TX_MAC 按调度取走。

**（4）NVM 结构**（`module/nw/inc/nw_nvm_struc.h`）：`nvm_node_basic_conf_t = node_config_info_t + router_conf_t`（`:86-91`）。前者含 `mac_addr[6]/nodeId/nwType/nwId/bw/gapType/category/freqBand/txPower/taSyncPerd/tx_ante_bitmap/rx_ante_bitmap/trace_port/tddRatio/ipAddr`（`:39-63`），尾部 28 字节 `rsv` 是"挪用 security 的 32 字节扩 IP"的痕迹（`:60-62`）；后者含静态算法选择、备份路由数、CQI/RSSI 建链门限（`:73-82`）。

**（5）空口参数集** `intfParamInfos_t`（`module/nw/inc/intf_param_infos.h:42-80`）：`initChanFreq/chanNum/chanInterval/maxDataBw/hopBw`、`chanMask[16]`、`hopChan[8]`、`dwellChanOrder[8]`、`idxOfIntfAdj(5)/numOfDectPerSupFrm(3)/occuSubFrmNum(3)`，以及四类判决结果 `rxIntfDecRlt/beaconIntDecRlt/txIntfDecRlt[]` 与对应 `*Upt` 暂存；单元 `intfDecRlt_t={chan,bw,prbMask[7],mcs}`（`intf_param_infos.h:32-38`）。

### 13.4 关键函数与调用关系

| 分组 | 函数 | 说明 |
|---|---|---|
| 初始化 | `nw_init` `nw_node_Infos_base_Init` `rout_process_init` `reviseSysClkUpdatePeriod` `init_intf_param_infos` | `nw_init` 建 7 个定时器、初始化路由、post 两个信号量、修订校准周期（`nw_access.c:1741-1777`） |
| 搜网 | `nw_sys_power_on` `start_find_net` `nw_nodeinfo_recv_hdl` `nw_node_search_expire` | L1C 上报搜索结果 → 建接收窗 → 进 `NW_W_BEACON` |
| 接入 | `select_father_id` `init_access_action` `create_send_msg3` `nw_join_nw_request_recv_hdl` `nw_join_nw_conf_recv_hdl` `nw_w_join_nw_cnf_tmr` | msg3/msg2 构造、TA 携带、重试 |
| beacon | `create_pack_beacon` `nw_beacon_generate(_new)` `nw_beacon_receive_hdl(_new)` `check_neighbor_node_offline` | 收发与老化 |
| 同步 | `estab_rcvWindow_nodeInfoMsg` `update_rcvWindowAndDelayN2L_measureReport` `update_ReferenceClock_rcvMsg2` `update_ReferenceClock_selectFatherNode` `update_rcvWindow_*` `calc_sysClkErrX_rcvBeacon` `update_TxTaAdj_rcvBeacon` `calcNextMomentOfSysClkAdj` | 见 13.5 B |
| 拓扑/路由 | `estab_router`（`static_route`/`mtc_route`）`create_adjacent_table` `dijkstra` `est_route_table` `find_nexthop` `mtc_dijkstra` `mtc_select_nego_route` | 见 13.5 C |
| 父亲维护 | `father_lost_dispose` `father_lost_update_msg_hdl` `father_lost_update_ack_msg_hdl` `search_new_father` `waite_newfather_tmr_expire` | 本地重选 + 邻居推荐 |
| 干扰/跳频 | `calcu_hop_freq_pattern` `calcu_numOfSubFrm_perIntfDect` `intf_dec_*` `get_rx/txIntfDecOf*_for_l1c` | 见 13.5 D、E |
| NVM | `nw_LoadParaCfg` `nw_saveNodeConfigInfo` `nw_write_data2flash` `FLASH_MIRROR_DATA_UPDATE` | 见 13.5 F |

三个总入口：

1. **定时器入口**：回调 `nw_timer_dispos_entry(timerid)` 只把定时器 ID 当消息投给 nw 任务（`nw_access.c:988-992`），由 `nw_task.c:386-415` 分派。**所有状态迁移都发生在 nw 任务上下文**，这是 13.8 无锁结论的前提。
2. **子帧心跳入口**：`SUBFRAME_TIMING_HEARTBEAT` → `done_for_currsf(sf,rf,supf)`（`nw_task.c:202-211`、`nw_access.c:1864-2141`），承担超帧号纠偏、msg3 定时、接收窗生效、全局 TA、beacon 打包、干扰时序。
3. **报文入口**：`RX_NW_BEACON_RX_IND` → `nw_beacon_receive_hdl` →（成功才）`nw_beacon_monitor_hdl`（`nw_task.c:304-318`）；`RX_NW_JOIN_IN_NW_REQUEST/CONFIRM`、`RX_NW_FATHER_LOST_UPDATE(_ACK)`、`RX_NW_MTC_*` 各一对处理函数（`nw_task.c:320-342`）。

### 13.5 核心流程

**A. 随机接入流程**

1. **搜网**：非中心节点收到 `L1C_NW_SYS_POWER_ON` 后调 `start_find_net`，向 L1C 发 `NW_L1C_NODE_SEARCH_START`（networkId、频点/信道、cause），置 `NW_START_NODE_DETECT` 并起搜网定时器（`nw_access.c:1128-1191`）。`NODE_SEARCH_TMR_DURA=32*3*10+20 ms`，接入等待 `JOIN_NW_DURA=960 ms`（`module/nw/inc/nw_access.h:161-179`）。
2. **测到候选**：`L1C_NW_NODE_INFO_RECEIVED` → `estab_rcvWindow_nodeInfoMsg` 为每个检出的 `sfn_nodeid` 建接收窗、写 `rxWinStart/delayN2L`（`nw_access.c:1197-1211`、`module/nw/src/nw_network_timing.c:51-91`），状态升 `NW_W_BEACON`，搜网定时器改成一个 beacon 周期（`nw_access.c:1216-1226`）。
3. **选父**：`select_father_id()` 只按 `rssiN2L` 取最大者（`nw_access.c:882-918`）；`init_access_action()` 据当前子帧决定立即发还是等到下一帧 sf0~6（`nw_access.c:925-955`）。
4. **msg3**：`create_send_msg3` 填 `acc_node_addr/acc_seq/tempfatherNodeId/relay_father_node_id/temp_id/rand_value`，非 ANTI 构建另附 1 跳测量列表（`nw_access.c:701-782`）。发送时刻绑定"本节点专属偶数无线帧 sf4"：`(sf==4)&&(rf%2==0)&&(rf/2==(nodeId+32-2)%32)`，各节点错开不撞车；随后启动 `w_join_nw_cnf_tmr`（`nw_access.c:1970-1999`）。
5. **msg2**：父节点在 `nw_join_nw_request_recv_hdl` 里取上行定时偏差 `rxWinStart`，**除以 2** 作为 TA 回填（`cached_join_cnf[].ta=ta/2`、`conf_msg->ta=ta/2`，`nw_access.c:361-386`、`:415`），并 `update_rcvWindow_sendMsg2` 修正自身接收窗。
6. **接入成功**：子节点用 MAC + `rand_value` 双重比对确认（`nw_access.c:496-573`）→ `set_own_father_node` → `update_ReferenceClock_rcvMsg2(ta)` 下发 `NW_L1C_TA_ADJUST_IND` → `NW_W_UPDATE_RECV_WIN_MSG2`；到 `sf==7` 统一修正全部 1 跳邻居接收窗，置 `NW_BE_RUNNING`、`join_in_nw_succ()`、`estab_router()` 首次建路由（`nw_access.c:2002-2015`）。
7. **兜底**：msg2 超时重选父，累计 5 次（`MAX_JOIN_NW_RETRY_COUNTS`，`nw_access.h:223`）回退搜网（`nw_access.c:999-1021`）。

**B. 定时建立与保持（TA 补偿、跳数同步）**

核心两条公式（`module/nw/src/nw_network_timing.c:680`、`:735`）：

```c
sysClkErrX = (s16)((delayN2L - delayL2N) / 2);   // 双向时延差 -> 钟差 X
txTaAdjOfMyNode = txTaAdj + XL2N;                // 父 TA + 父测得的反向钟差 -> 本节点 TA
```

- **建网即建基准**：中心的 `txTaAdj` 为 0；beacon 的 `taAdj2CentraNode` 对本节点填 `localNodeInfos->txTaAdj`、对其他节点填 `topo.taBaseCentra[]`（`beacon.c:216-223`），因此"相对中心 TA"沿父链逐跳累加下发，叶子无需知道整条路径——这就是**跳数同步**的实现方式。
- **相位对齐**：选父时用父的接收窗起点反推 `txTaAdj = -rxWinStartFather`（若本帧恰逢全局校准帧再加父的 `txTaAdj`，`nw_network_timing.c:400-405`）；收 msg2 时直接用 TA（`:220-225`）。两者都置 `updateRefClkEn=1`，到 `sf==7` 由 `update_rcvWindow_*` 把同一调整量反向加到全部 1 跳邻居的 `rxWinStart`（`:293-315`、`:476-497`），保证"我提前发"与"我提前收"一致。
- **周期性全局校准**：`taSyncPeriod` 由 beacon 下发（`beacon.c:166`、`:419`），默认 `TA_SYNC_PERIOD_CONFIG_4`（`nw_config.h:166`）。周期被修订为能整除 2^12 超帧的最大值：初值 29 超帧 + 3 帧，按 0.9 比例回退直至 `(4096*32)%T < 0.9T`（`nw_network_timing_util.c:36-41`、`:402-422`）。下次校准时刻由 `calcNextMomentOfSysClkAdj` 计算，并**前跳到 sf0 恰为收（`SF_RX_DATA`/`SF_RX_BEACON`）的帧**，最多前跳 31 帧，超限报错退出（`nw_network_timing_util.c:272-326`）。到点后 `update_ReferenceClock_globalSysClkAdj` + `update_rcvWindow_globalSysClkAdj` 同时执行并清 `txTaAdj`、`flagXN2L`（`nw_access.c:2020-2030`、`nw_network_timing.c:541-572`）。
- **硬件规避**：TA 为 1 时强制发 0，注释写明"HW WR 不支持 1，否则子帧混乱"（`nw_network_timing.c:235-240`、`:620-625`）。
- **超帧号纠偏**：收父 beacon 时若 `superFrameN` 不一致，不立即改时间，而填 `supFrameRecStru{old/new}`，在 `done_for_currsf` 里等"连续 6 个合法子帧、到 sf9"再一次性发 `NW_L1C_SUPERFRAME_NO_UPDATA_REQ`（`beacon.c:430-440`、`nw_access.c:1883-1926`）。

**C. 拓扑维护与路由更新**

- **写入**：每收到合法 beacon，先更新 1 跳心跳（`nw_access.c:495-504`），再把"比我记录更新"的其他节点心跳合并进 `topo.heartBeatTim[]`（判据 `A_LATER_THAN_B_SRS` + 0xffff 空值，`beacon.c:512-556`），随后只对 `nodeUpgMap` 命中的节点解 seg2/seg3，更新 `fatherNodeId/role/payloadLvl/taBaseCentra/connectMap/topoEle[][].{snr,delayRx}`（`beacon.c:565-636`）。新邻居或连接图变化会推高 `topoUpgIdx` 并置 `updateFlag=1`（`beacon.c:474-487`、`:590-594`）。
- **老化**：1 跳邻居 2 个超帧未更新判离线（`ACTIVE_STATE_TIMEOUT_IN_SUPF`，`beacon.h:47`、`beacon.c:1292-1293`）；拓扑表项 9 个超帧未更新清空（`MAX_HOP_UPG_RELAY`，`beacon.h:49`、`beacon.c:1357-1361`）。ANTI 构建改由 beacon 监视链表 + `BEACON_LIFECYCLE_DURA`（3.2 s）驱动（`nw_access.c:1484-1598`）。
- **触发条件**：子帧心跳里检查 `topo->updateFlag>0`，已入网就调 `estab_router(topo->connectMap, myNodeId)` 并清标志（`nw_task.c:214-223`）；父亲重选后（`nw_access.c:1427-1429`）、首次入网（`nw_access.c:2014`）、父亲丢失报文处理中（`nw_father.c:205-206`）也显式重算。**没有周期性路由刷新定时器，路由完全由拓扑变化事件驱动。**
- **静态路由**：`estab_router` 按 `g_route_type` 二选一，默认 `ROUTE_STATIC`（`module/nw/src/static_routing.c:48`、`:503-521`）。`create_adjacent_table` 先用 `connectMap` 建 0/1 邻接矩阵，再用 `eval_cost_func` 按 SNR 量化成 1/2/4/8 四档代价（`static_routing.c:423-433`、`:461-483`），`dijkstra` 求最短路，`est_route_table` 沿 `prev[]` 回溯并 `insert_route_entry(dest,next_hop,hop_count)`（`:328-339`）；`find_nexthop(dest)` 返回 0 表示不可达（`:362-374`）。
- **按需/多路径（MTC）**：`mtc_dijkstra` 为"堆 + 访问位图"的多路径变体，每目的最多 `MAX_ROUTE_PATH_NUM=3` 条，记录完整路径、`pathBitMap` 与经停拥塞节点数（`mtc_route.c:153-309`、`module/common/inc/sys_common.h:16`）。路径 0 与 1 跳路径默认可用，其余需协商（`mtc_route.c:338-350`）。协商报文 `NW_MTC_ROUTE_NEGO_MSG` 带"请求段+响应段"，用 16 位 `mtcSeq` + 1000 窗口判新旧（`nw_mtc_hdl.c:60-82`）；应答方逐路径判环：请求路径位图含自己且请求跳数 ≥ 本地跳数即 `LOOP`，跳数相等时用节点号大小打破对称（`:128-156`）。拥塞信息由 `TX_NW_MTC_NODE_CONGESTIION_IND`（发送子帧占比 ≥ 90% 判拥塞，`module/nw/inc/nw_mtc.h:26`、`nw_mtc_hdl.c:435-443`）汇总成 `NW_MTC_NET_CONGESTIION_IND` 广播（`:270-305`）。

**D. 空口参数集的编解码与协商**

- `intfDecRlt_t{chan,bw,prbMask[7],mcs}` 是唯一载体（`intf_param_infos.h:32-38`），`prbMask[7]` 共 56 bit 表示 PRB 有效位图（5M/10M/20M 三张常量表，`intf_param_infos.c:28-30`）。
- **编码**：beacon seg6 写"我建议的接收参数"（`get_intfDec_for_beacon`，`beacon.c:1220-1229`）；msg3 也带一份 `bw/chan/mcs/prbMask`（`nw_access.c:762-770`）。
- **解码**：`intf_dec_beacon_handle` 把邻居建议值放进 `txIntfDecRlt[nodeId-1]`；入网未完成（`isUptNow`）立即生效，否则用 5 bit 环形序号 `is_bigger_u6` 判新旧后先进 `*Upt`（`module/nw/src/intf_dec_handle.c:183-216`、`:65-71`）；`intf_dec_joinNwReq_handle` 把 msg3 参数直接写入 `txIntfDecRlt`（`:229-246`）。
- **"何时切换"由时序状态机决定**，不在接收时换频：`trig_intf_dec_extEvent` 按周期 `N=2^idxOfIntfAdj` 判断能否插一次外部触发检测（`intf_dec_handle.c:75-120`）；`intf_dec_timeTrig_handle` 在 `{*,29,2}` 触发 `NW_L1C_GET_INTF_DECISION`、`{*,31,2}` 把新结果写入待发 beacon、`{*,31,8}` 完成 rx/tx 判决切换、`{0,0,0}` 清标志（`:257-384`）。L1C 侧用 `get_rxIntfDecOfData_for_l1c` / `get_txIntfDecOfData_for_l1c` / `...Beacon_for_l1c` 取参数，`useInitMcs` 用于规避"帧 0 仍用上一帧结果"（`intf_param_infos.c:431-478`）。

**E. 跳频图案与配置**

- 频点池由 `initChanFreq + chanNum × chanInterval` 定义（`chanInterval` 步长 2/4/6/8/10 RB，`intf_param_infos.c:235-254`）。`calcu_hop_freq_pattern` 先按 `chanNum` 生成 `chanSeq[]`，再以 `groupHopFreq=ceil(chanNum/每组信道数)` 抽样出 4（或 8）个组内频率，最后用网络号做图案下标与相移：`hopChan[i]=hopFreq[hopPattern[networkID/groupHopFreq][i]]`（8 跳）或 `hopChan[i]=hopFreq[hopPatternOfFour[networkID%4][i%4]]`（4 跳，`intf_param_infos.c:143-202`）。
- 两张常量表：`hopPattern[256][8]`（256 种 8 跳置换，`hop_pattern.h:16-271`）、`hopPatternOfFour[4][4]`（`:274-285`）。走 8 跳由 `_EIGHT_HOPPING_FREQ` 决定（`intf_param_infos.c:167`、`nw_access.h:24-30`），本次构建未定义，故实际是"4 频图案、`hopChan[8]` 由 4 个频率循环填充"。
- **跳频点与子帧映射**：beacon/控制子帧按 `hopChan[(frmNo/2)%8]`（静态调度）或 `hopChan[(frmNo)%8]`（`DYN_SF_SCHDL`）选频（`intf_param_infos.c:527-538`、`:586-597`），即每 2 个无线帧换一个频点、8 个频点构成 16 帧循环，与"beacon 每 2 帧一次"同源。
- **`dwellChanOrder[8]`** 只用于搜网阶段的信道扫描顺序：初值 0..7 恒等（`intf_param_infos.c:334-336`），仅抗干扰时被 L1C 判决反馈覆盖（`intf_dec_handle.c:146`），搜网按 `dwellChanOrder[(chan_order++)%8]` 逐信道尝试（`nw_access.c:1164`）。

**F. NVM 持久化**

- 内存镜像 `gst_nw_flash_mirror` 是唯一事实源：`nw_getNvmNodeBasicConf()` 直接返回其地址（`nw_access.c:104-107`），`nw_nvm_struc.h:288` 只有 extern 声明（定义体不在本次副本范围内）。上电 `nw_LoadParaCfg()` 把镜像逐字段拆成 `APP_NW_NODE_PARAM_CONFIG_MSG_S`，再经 `nw_node_param_config()` 灌入 `localNodeInfos`（`nw_access.c:1606-1670`），并按 `tddRatio` 定 `default_d2d/star_sf_config`（`:1689-1706`）；`nvInit_intfPara()` 把板级的 `chanMask/chanNum/hopBw/idxOfIntfAdj` 读进 `intfParamInfos`（`intf_param_infos.c:53-96`）。
- 写回两条路：配置类 `ps_nvm_write(AT_CMD_TASK_ID, NVM_NW_ID, ...)`（`nw_access.c:1737`）；运行期修改走"镜像 + 10 s 防抖"——`FLASH_MIRROR_DATA_UPDATE` 先做地址范围校验与内容比较，再置 `nw_flash_mirror_update` 并启动 `flash_mirror_mon_tmr`，到期由 nw 任务调 `nw_write_data2flash()` 落盘（`nw_access.c:2249-2273`、`nw_task.c:410-414`）。
- `board_config_info_t`（`nw_nvm_struc.h:173-231`）与 `RF_Calibration_STRU_t`（`:155-169`）同属 NVM 体系，但 nw 只消费与网络相关的 `chanMask/chanNum/hopBw/idxOfIntfAdj`。

### 13.6 关键全局变量与宏开关

| 名称 | 位置 | 取值/作用 |
|---|---|---|
| `DEFAULT_NW_TYPE` | `nw_config.h:35-49` | 取 `NW_MESH`；工程内未见 `ANTI_INTERFERE` 定义 |
| `CONFIG_MAX_NODE_NUM` | `nw_config.h:16` | 32，`MAX_NODE_NUM` 继承（`sys_common.h:12`） |
| `STATIC_SF_ALLOC` / `DYNAMIC_SF_ALLOC` | `nw_config.h:184-187` | 均开；`DYN_SF_SCHDL` 被注释 |
| `ANTI_INTERFERE` | 全模块条件编译 | 未定义→旧 beacon + 全局 TA 周期路径；定义后→seg6/7、beacon 监视链表、D2D/STAR 分支 |
| `COEXIST_OPTI_EN` | `include/ps_sw_config.h:19` | 已开，提供 seg8 与 root 时钟对齐（仅 nodeId 1/2 有效） |
| `_EIGHT_HOPPING_FREQ` | `nw_access.h:24-30`、`intf_param_infos.c:167` | 未定义 → 4 跳图案、join_cnf 重试 4 次 |
| `WR_PROTECT` | `nw_network_timing.c:34` | 被注释 → `nodeInfosBaseSem` 加锁代码全部失效 |
| `MAX_ROUTE_PATH_NUM` | `sys_common.h:16` | 3，每目的最多 3 条 MTC 路径 |
| `g_route_type` | `static_routing.c:48` | 恒 `ROUTE_STATIC`，无赋值点 |
| `nw_st` | `nw_access.c:72` | 接入状态机，经 `get/set_nw_ra_state` 内联访问（`nw_access.h:414-428`） |
| `nodeInfosBaseSem` | `main.c:152,1210` | 计数 1 的互斥量，实际未使用（见 13.8） |
| `topo_sem` | `main.c:159,1224` | 计数 0，由 `nw_init`/`nw_rlf_clear` post 解锁 |
| `tx_mac_buff_sem` | `main.c:161,1232` | 保护 `pmsg_ctl_buff` 与 TX_MAC 并发（`nw_access.c:650-658`） |
| `bea_mon_ticks` / `bea_lst` | `nw_access.c:65-70` | beacon 监视链表与下次检查 tick |
| `max_node_cnt` | `node_infos_base.c:46` | 网络规模，由中心 beacon 下发、子节点侧改写 |
| `supFrameRecStru` | `beacon.c:71` | 超帧号纠偏暂存（待发→已发） |

### 13.7 对外接口（向上/向下/横向）

| 方向 | 接口 | 说明 |
|---|---|---|
| 向上 | `nw_node_param_config` | 收 `APP_NW_NODE_PARAM_CONFIG`，按 bit 掩码逐字段改 `localNodeInfos`，并按 `bw` 重算 RB 分配（`node_infos_base.c:306-404`） |
| | `get_ps_status` | `nw_st` → `PS_READY/ONLINE/OFFLINE/WRONG`；中心看 `connectMap>0`（`nw_access.c:2368-2394`） |
| | `nw_getNvmNodeBasicConf` / `nw_nvm_load` / `nw_saveNodeConfigInfo` | NVM 读写入口（`nw_access.c:104-107`、`:525-527`、`:1712-1739`） |
| | `setLockFreqPara` | AT 锁频，写 `fixFreqSetFlag/fixedFreqChan`（`node_infos_base.c:406-412`） |
| 向下 | `ps_SendMsg(..., L1C_TASK_ID, ...)` | `NW_L1C_NODE_SEARCH_START`、`NW_L1C_START_BEACON_TX_IND`、`NW_L1C_TA_ADJUST_IND`、`NW_L1C_SUPERFRAME_NO_UPDATA_REQ`、`NW_L1C_INTERFERENCE_DETECT`、`NW_L1C_GET_INTF_DECISION`、`NW_L1C_SYNC_WITH_ROOT` |
| | `put_ctlmsg_inbuff` | 写 `pmsg_ctl_buff[type]` 交 TX_MAC 发送，内部用 `tx_mac_buff_sem` 串行化（`nw_access.c:605-659`） |
| | `L1C→NW` 处理 | `nw_sys_power_on`、`nw_nodeinfo_recv_hdl`、`estab_rcvWindow_nodeInfoMsg`、`update_rcvWindowAndDelayN2L_measureReport`、`intf_dec_feedback_handle` |
| 横向 | `nw_beacon_generate` / `nw_beacon_receive_hdl` | beacon 双向接口（`beacon.h:390-402`） |
| | `estab_router` / `find_nexthop` / `rout_process_init` | 路由三接口（`routing.h:66-111`） |
| | `get_intf_param_infos` / `get_rx,txIntfDecOf*_for_l1c` | 空口参数查询（`intf_param_infos.h:82-91`） |
| | `get_topology/get_route/get_neighbour_list/get_local_node_infos/get_1_hop_neighbour_infos` | 站点表访问器，均返回内部指针（`node_infos_base.c:109-147`） |

### 13.8 阅读要点与代码陷阱

1. **`nodeInfosBaseSem` 只有名字、没有保护。** 它被创建为计数 1 的互斥量（`main.c:1210`），但唯一使用点 `nw_task.c:498-508` 整段 `#if 0`；`nw_network_timing.c` 里 6 处 `osalSemPend(&nodeInfosBaseSem)` 全被 `#ifdef WR_PROTECT` 包住，而 `WR_PROTECT` 自身被注释（`nw_network_timing.c:34`）。结论：`nodeInfosBase` 实际是**无锁全局共享**。目前不炸，是因为所有写操作都收敛在 nw 任务上下文（定时器回调只投消息）；一旦从 L1C 回调或中断里直接改表就会竞争。
2. **真正在用的锁是 `topo_sem`，且初值为 0。** `osalSemCreate(&topo_sem,"topo_sem Semaphore",0)`（`main.c:1224`）创建后不可获取，必须靠 `nw_init()` 的 `osalSemPost`（`nw_access.c:1764`）解锁，`nw_rlf_clear` 又 post 一次（`:2620`），是"人工复位到可用"的用法；初始化顺序一改，`get_father_id` 会永久阻塞 nw 任务。
3. **命名与语义错位**：`create_send_msg3` 生成的 `NW_JOIN_IN_NW_REQUEST` 叫 msg3、父节点回的 `NW_JOIN_IN_NW_CONFIRM` 叫 msg2，实际时序是"先 3 后 2"（`nw_access.c:695-699`、`:783-786`）；LTE 的 msg1/RAR 处理整段被注释（`:211-274`、`:789-797`）。不要按 LTE RA 顺序理解。
4. **选父质量弱**：`select_father_id` 判据只有 `rssiN2L`，CQI/SNR/跳数/负载都不参与；且循环条件是 `connectMap` 位图、取值却用 `hop_1` 递增指针（`nw_access.c:890-910`）。
5. **`update1hopNodeRxWinStart` 的成员判断写成位或**：`if((nListFor1HopMap) | (1 << (nodeId-1)))`（`nw_network_timing_util.c:116`、`:154`）恒真，越界 `nodeId` 会越界写 `node1Hop[]`。
6. **0/1 基混用**：`topo`/`nList` 用 `nodeId-1` 索引，`routeTable.dest` 由矩阵下标（0 基）写入（`static_routing.c:336`），`find_nexthop` 又对入参 `dest-1`（`:369`），`est_route_table` 里 `record_path(prev[m], get_own_node_id(), m)` 把 1 基 own id 与 0 基 m 混用（`:334`）。改路由前先确认编号基准。
7. **MTC 按需路由是"已编译、未接线"的半成品**：`g_route_type` 恒 `ROUTE_STATIC`（`static_routing.c:48`、`:511`），`nw_mtc_tx_net_congestion_msg`/`mw_mtc_tx_route_nego_msg` 在副本中无任何调用者（`nw_mtc_hdl.c:270`、`:307`）。更明确的是响应打包循环 `if(...used) continue;` 与 `if(...num) continue;` 同时成立，导致没有节点能进入响应段（`:366-376`）。
8. **beacon 长度与 `max_node_cnt` 强耦合**：seg1/seg2/seg3 长度都按 `max_node_cnt` 计算（`beacon.c:188`、`:200-245`），而该值由中心 beacon 下发、子节点就地改写（`:420-424`），一改还要重建调度表。两端认知不一致会整段解析错位，这是 beacon 解析问题最优先排查点。`beacon_len` 是文件级 static，只反映最后一次生成长度（`beacon.c:69`、`:1387-1390`）。
9. **两处除以 2 含义不同**：父节点把 `rxWinStart/2` 当 TA 回填（`nw_access.c:366`、`:415`），钟差公式也是 `(delayN2L-delayL2N)/2`（`nw_network_timing.c:680`）；再加 `timeAdjust==1` 强制改 0（`:235-240`），实测 TA 会带 ±1 固定偏差。
10. **`chanMask` 实际未生效**：`calcu_hop_freq_pattern` 里用 `chanMask` 过滤信道的判断被注释（`intf_param_infos.c:154`），`chanSeq[]` 按 `0..chanNum-1` 无条件生成；`init_intf_param_infos` 虽把 `chanMask[0]` 设 0x80（`:329-330`），对跳频图案无影响，只有 `chanNum` 决定可用信道数。
11. **`hop_pattern.h` 在头文件里"定义"数组**：`const u8 hopPattern[256][8]` 与 `hopPatternOfFour[4][4]` 都没有 `static`/`extern`，当前只有 `intf_param_infos.c` include（`:14`）才没重复定义；第二个 .c 引用就会链接冲突。
12. **恒真/恒假判断与自相矛盾处**：`intf_dec_*` 的 `nodeId<0` 对 `u8` 恒假（`intf_dec_handle.c:186`、`:232`）；`nw_LoadParaCfg` 里 `#ifdef ZYNQ7035` 先赋 `trace_port=IP_PORT`，紧接着被无条件覆盖（`nw_access.c:1608-1613`）。
13. **`topo_route_task.c` 是死代码**：函数体整体 `#if 0`（`topo_route_task.c:20-86`），任务未创建；拓扑与路由计算已合入 nw 任务的子帧心跳（`nw_task.c:214-223`）。
14. **COEXIST 与主流形态不匹配**：`decode/encode_coexist_IE_and_conf` 只处理 `myNodeId==1` 或 `==2`，其余节点直接 `plLog(ERR,"coexist:not done.")`（`beacon.c:1400-1506`），在 `NW_MESH` 多节点场景等于空转。


---

## 14. 网络层：超帧调度与资源分配（module/nw）

### 14.1 职责与定位

NW 层不做 RB 级分配，它唯一的实时产出是一张**子帧日历** `localNodeInfos.sfAssignMap[32][10]`：每个元素回答"第 rf 帧第 sf 子帧由哪个节点发、发给谁、什么 MCS、哪种 PHY 子帧结构"（`module/nw/inc/node_infos_base.h:59-66`、`:221`）。L1C 在每个子帧提前 4 拍查这张表配置射频（`module/l1c/src/l1c_sysctrl.c:808-838`），这是 NW 通向物理层的唯一控制面通路。RB 划分（`rbResourceAlloc`，type0 bitmap / type2 起止）是入网时按带宽与是否 HARQ 一次性配好的静态量（`node_infos_base.h:137-153`、`module/nw/src/intf_param_infos.c:299-304`），由 L1C 直接取用（`module/l1c/src/l1c_phyctrl.c:2518`），调度器不碰。

本模块的实质工作：把"MAC 报上来的字节需求 + 邻居/路由拓扑 + 优先级"折算成"下一个调度区（4 个无线帧）里每个 2-子帧资源单元（RU）归谁"。

工程里并存三套互斥实现，靠宏裁剪（`module/nw/inc/nw_config.h:184-187`、`:22`）：

| 宏 | 状态 | 实现文件 | 语义 |
|---|---|---|---|
| `STATIC_SF_ALLOC` | 打开 | nw_sf_scheduler.c | 按节点号轮转的静态子帧表 |
| `DYNAMIC_SF_ALLOC` | 打开 | nw_resource_grant.c | 在静态表之上用 FI 广播做 RU 抢占与暴露节点复用 |
| `DYNAMIC_SF_ALLOC_MFTDMA` | 注释掉 | nw_resource_grant_mftdma.c | MFTDMA 四态协商变体 |
| `DYN_SF_SCHDL` | 注释掉 | nw_sf_scheduler_dyn.c | 中心节点集中式动态调度（另一套体系） |

两套体系的分工可以这样理解：`STATIC_SF_ALLOC` 是**无协商**的——所有节点用同一个公式（节点号 × 帧号）算出同一张表，因此不需要任何信令，代价是流量分布必须与节点号轮转匹配；`DYNAMIC_SF_ALLOC` 是**有协商**的——每个节点周期性广播 FI（帧信息）声明自己占哪些 RU，并在本地按两跳占用情况抢占/复用，因此能适配不规则流量，代价是需要 8 帧一次的 FI 开销。二者在代码里不是二选一，而是叠加：静态路径先铺好 beacon/控制/基准数据子帧，动态路径再在数据区按需改写（`nw_access.c:1935-1945`）。切换是编译期的：`DYN_SF_SCHDL` 一旦打开，`DEFAULT_NW_TYPE` 在 `ANTI_INTERFERE` 下从 `NW_D2D` 变为 `NW_STAR`（`nw_config.h:41-45`），L1C 的查询函数也随之换成 `nw_get_sf_schdl_infos_dyn`（`l1c_sysctrl.c:826-834`），三处必须同步。

时间参数没有单一"超帧长度"宏，是两层宏乘出来的：

| 层级 | 取值 | 证据 |
|---|---|---|
| 子帧 sf | 1 ms | `nw_task.c:201` 由 1ms 心跳驱动 |
| 无线帧 rf | 10 sf = 10 ms | `l1c/inc/utilities_def.h:70`；`os/Global_init.c:150`（FRAME SIZE 10ms）|
| 超帧 supf | 32 rf = 320 sf = 320 ms | `utilities_def.h:71`（MAX_FRAME_NUM 32）；`mac/src/tx_mac_task.c:5905`；`l1c_sysctrl.c:810` 的 `& 0x1f` |
| 调度区 region | 4 rf（超帧 8 等分）| `nw_sf_scheduler.h:26-27` |
| 资源分配周期 | 8 rf | `nw_resource_grant.h:32` |

**上下行划分**：全 TDD，没有独立的上下行帧。同一 2-子帧单元在表里只能有一个 owner，owner 填 `SF_TX_DATA`，其它节点在同一时刻是 `SF_RX_DATA` 或 `SF_RX_NO_ACTION`（`nw_sf_scheduler.c:467-491`、`:2403-2450`），因此"谁发"就隐含了"这一拍是上行还是下行"。

### 14.2 文件清单

| 文件 | 行数 | 角色 |
|---|---|---|
| `nw/inc/nw_sf_scheduler.h` | 70 | 静态调度对外声明、`SCHDL_REGION_NUM=8`、`RF_NUM_IN_REGION=4` |
| `nw/src/nw_sf_scheduler.c` | 6889 | 静态表生成（`nw_sf_schdl_table_calc`）、按区分配（`nw_tx_rx_sf_schdl`）、L1C 查询（`nw_get_sf_schdl_infos`）、字节表、HARQ 需求 |
| `nw/inc/nw_sf_scheduler_dyn.h` | 106 | 集中式调度常量（半帧边界、优先级权重）与数据结构 |
| `nw/src/nw_sf_scheduler_dyn.c` | 2733 | `DYN_SF_SCHDL` 实现：加权配额、`sfSchdlTab`、BANDWIDTH_REQUEST/GRANT 收发 |
| `nw/inc/nw_resource_grant.h` | 203 | RU 状态、FI、grant 表结构；`MAX_RESOURCE_UNIT_NUM=32`、`NW_MESH_SF0_NUM=1` |
| `nw/src/nw_resource_grant.c` | 1911 | FI 驱动的动态 RU 分配（检测冲突→确认预分配→按需求抢占→发 FI）|
| `nw/src/nw_resource_grant_mftdma.c` | 713 | MFTDMA 变体（被 `nw_resource_grant.c:1905-1907` 以 `#include` 方式纳入编译单元）|
| `nw/src/nw_task.c` / `nw/inc/nw_task.h` | 515 / 23 | NW 任务入口：消息分发 + 子帧定时驱动 |

### 14.3 关键数据结构

| 结构 | 位置 | 关键字段与用途 |
|---|---|---|
| `sf_schdl_t` | `node_infos_base.h:59-66` | `action`（SF_TX_DATA/SF_RX_DATA/SF_TX_BEACON_SF0/SF_TX_CTRL_DATA…，枚举见 `nw_config.h:132-149`）、`nodeId`（收方或发方，0x3f 广播、0xff 占位）、`sfType`（PHY 子帧结构 0~7）、`mcs`、`fixFlag` |
| `sfAssignMap[32][10]` | `node_infos_base.h:221` | 静态调度的总表；index = `[radioFrame][subframe]` |
| `sfIndMap_t` = `u8[4][10]` | `node_infos_base.h:73` | 位图形式的子帧占用/空闲记录，用于邻居占用判断 |
| `bandDemandInfos_t` | `node_infos_base.h:36-51` | `tatalDemandDataByteNum`（字节需求）、`demandSfNum`（折算成 RU 数）、`has_retx_cnt`（重传优先）、`has_txed_sf_cnt`（本超帧已发）、`totalDemandDataSfNum/grantedDataSfNum/waitingForGrantDataSfNum`（动态分配三态）|
| `harqRetxDemand_t` | `node_infos_base.h:53-57` | 按目的节点记 `pduNum`（待重传 PDU）与 `sfNum` |
| `resourceUnitStatus_t` | `nw_resource_grant.h:36-45` | `busy`（0 空闲 / 1 预分配 / 2 占用）、`ptpFlag`、`srcNodeId`、`dstNodeId` |
| `frameResourceInfos_t` | `nw_resource_grant.h:47-56` | 本节点要广播的 FI：`resourceNum` + `resourceUnitStatus[32]` + `twoHopBitmap[32]`；MFTDMA 版再加 `rxNodeBitmap[32]` |
| `resourceAllocateStatus_t` | `nw_resource_grant.h:74-85` | 两跳视野的分配表：`busy`、`newFlag`（本周期是否刷新）、`twoHopNodeMap`（两跳邻居占用位图）、`reportFiNodeMap`（哪些邻居的 FI 报了占用）|
| `bandAllocateInfos_t` | `nw_resource_grant.h:114-118` | `ptpLinkValidMap` + 每链路 `resourceOfUsedMap`（已授权）与 `resourceOfWaitUsedMap`（待确认）|
| `resourceUnitMapTable_t` | `nw_resource_grant.h:89-101` | RU 序号 ↔ (帧号, 首子帧, 子帧数) 的换算表 |
| `sfSchdlTab_t` / `sfReq_t` | `nw_sf_scheduler_dyn.h:77-83`、`:62-72` | 集中式调度的"每子帧归属+受令节点"表，及按 3 优先级的请求 `reqSfNum[3]/retxCnt[3]` |

```c
/* node_infos_base.h:59-66 */
typedef struct
{
    u8  action;   /* 0 none / 1 rx / 2 tx / 3 detect pss / 4,5 tx beacon / 6 rx beacon / 7 tx ctrl */
    u8  nodeId;   /* rx 时为发方，tx 时为收方；0x3f 广播 */
    u8  sfType;   /* PHY 子帧结构 0~7 */
    u8  mcs;
    u8  fixFlag;
}sf_schdl_t;
```

字节预算是纯查表：`byteNumOf2Sfs[2][29]`（按 MCS 0~28 的 2 子帧可承载字节）、`byteNumOfSf0/byteNumOfSf1`，由 `getMaxTbsize(prbNum, sfType, mcs, prbNum)` 按 25/50/100 PRB 现算（`nw_sf_scheduler.c:146-148`、`:299-337`、`:155`）。对外只暴露一个粗接口 `nw_sf_get_byte_num_of_2sfs(mcs)`（`nw_sf_scheduler.c:360-374`）。

### 14.4 关键函数与调用关系

| 分组 | 函数 | 说明 |
|---|---|---|
| 静态表生成 | `nw_sf_schdl_table_calc(max_num)` `nw_sf_scheduler.c:2503` | 先按网络类型与 `default_*_sf_config` 填 `sf[32][10]`（D2D `:2521`、STAR `:3027`、MESH_D2D `:3290`、普通 MESH `:3699-3766`），再调 `nw_calc_alloc_tx_sf_num()`（`:3769`）把"归我的子帧"翻成 `SF_TX_DATA` 并统计每区可发单元数 `allocSfNum[8]` |
| 区内再分配 | `nw_tx_rx_sf_schdl(regionIdx, rfNumInReg, isFirst)` `:4472` | 在"下一个区"的已分配单元里，把每个 2sf 单元指派给具体目的节点；每 4 帧（8 个区）滚动一次 |
| 抗干扰变体 | `nw_tx_rx_sf_schdl_with_interfer` `:3891`、`nw_alloc_sf_action_d2d_and_star_with_interfer` `:2234` | STAR/D2D 由中心节点统一分配，`RAND_M_SF_ALLOC` 打开时走 `_with_interfer_opt`（`:5878`）|
| 需求输入 | `nw_data_demand_req_hdl` `:3800` | 收 `TX_NW_DATA_BYTE_DEMAND_REQ`，按 dstNodeId 累加/覆盖字节需求，并折算 `totalDemandDataSfNum`（`:3857-3870`）|
| 完成回写 | `nw_data_tx_finish_hdl` `:6682` | 收 `TX_NW_DATA_BYTE_TX_FINISH`，扣减字节、累加 `has_txed_sf_cnt`、清 `has_retx_cnt`；ctrl SDU 发完则把 sf1 还原成 `SF_TX_BEACON_SF1` |
| HARQ | `nw_harq_retx_pdu_req_hdl` `:6772`、`nw_harq_pdu_retx_finish_hdl` `:6835` | 按目标节点累计待重传 PDU 数 |
| 动态调度 | `nw_resource_grant_init/periodic_update/fi_rx_hdl` `nw_resource_grant.c:1795/:1866/:1840` | FI 驱动的三阶段周期 |
| 查询 | `nw_get_sf_schdl_infos` `:5554` | 给 L1C 的读接口，含拓扑修正 |
| 集中式动态 | `nw_sf_scheduler(half_flag)` `nw_sf_scheduler_dyn.c:1918` | 中心节点加权配额分配（当前未编译）|

`nwTaskEntry` 是 NW 层的**消息分发中心 + 定时驱动**，结构极简：`nw_init()` → `nw_node_Infos_base_Init()` → 死等 `osalQueuePend(&nwQ)` → 按 `msg.msgId` 分派 → 统一归还 `msgBody` 块（`nw_task.c:110-155`、`:470-488`）。它本身不含算法，所有调度逻辑都是被它"叫起来"的：

| 消息来源 | `msgId` | 处理 | 对调度的影响 |
|---|---|---|---|
| L1C | `SUBFRAME_TIMING_HEARTBEAT` | 刷新 `superFrame/radioFrame/subframe` → `done_for_currsf` | 子帧级时基，调度区的触发器（`nw_task.c:202-232`）|
| L1C | `L1C_NW_NODE_INFO_RECEIVED` | `nw_nodeinfo_recv_hdl` | 子节点据此**重建静态表**并做首次区内分配（`:234-253`）|
| MAC | `TX_NW_DATA_BYTE_DEMAND_REQ` | 累计字节需求 | 决策输入（`:292-294`）|
| MAC | `TX_NW_DATA_BYTE_TX_FINISH` | 回写已发字节 | 闭环反馈（`:296-298`）|
| MAC/RxMac | `RX_NW_BANDWIDTH_FI_RX_IND` | `nw_resource_grant_fi_rx_hdl` | 更新两跳占用并重排（`:344-348`）|
| RxMac | `RX_NW_BEACON_RX_IND` | `nw_beacon_receive_hdl` + monitor | 拓扑/心跳刷新（`:304-318`）|
| 定时器 | `NW_W_JOIN_CONF_TIMER_ID`、`NW_RECV_BEACON_TIMER_ID` 等 | 入网/失联超时 | 状态机推进（`:386-423`）|

与 topo/route 的耦合点只有两行：`topo.updateFlag>0` 时调 `estab_router(topo.connectMap, myNodeId)` 重算路由并清标志（`nw_task.c:215-223`），而调度器只读 `nList.nListFor1HopMap` / `topo.connectMap`，**不读路由表**——也就是说 NW 调度只保证"每个目的节点有子帧"，具体下一跳由路由表交给 MAC 去填（`nw_sf_scheduler.c:5556-5560`、`nw_resource_grant.c:359-419`）。

### 14.5 核心流程：一个超帧从开始到结束的调度时间线

帧内固定分区（以默认 MESH 配置为例：`NW_MESH_SF0_NUM=1`、`ctrlSfConf+1` 个控制子帧、数据区 2sf 一个 RU）：

| 子帧 | 用途 | 证据 |
|---|---|---|
| sf0 | beacon SF0（含 PSS），射频同步与拓扑发现 | `nw_resource_grant.c:1529-1548` |
| sf1 | beacon SF1；控制子帧（资源授予路径用 `action==SF_TX_DATA && nodeId==0xff` 表示"控制帧发送"，静态路径则直接写 `SF_TX_CTRL_DATA`）。FI 与 BANDWIDTH_GRANT 都从这里发 | `nw_resource_grant.c:1563-1578`、`nw_sf_scheduler.c:4534-4541`、`nw_resource_grant.c:1026-1045` |
| sf2~sf9 | 数据区，每 2sf 一个 RU，(10-1-1)/2 = 4 RU/帧 | `nw_resource_grant.c:166`、`:181-190` |

时间线（T 为超帧起点，`rf` 0~31）：

| 时刻 | 发生什么 | 写哪张表 | 证据 |
|---|---|---|---|
| 每个子帧 | 1ms 心跳到 NW，刷新 `superFrame/radioFrame/subframe`，进 `done_for_currsf` | `localNodeInfos` | `nw_task.c:202-211`、`nw_access.c:1864` |
| `rf%4==0` 且 `sf==0` | 调度区边界：MESH 且 `DYNAMIC_SF_ALLOC` 时每 8 帧调一次 `nw_resource_grant_periodic_update()`；否则调 `nw_tx_rx_sf_schdl(idx,4,0)` 滚动下一个区 | `sfAssignMap`、`resourceAllocateTable` | `nw_access.c:1928-1945` |
| 同拍顺带检查 | 拓扑有变化（`topo.updateFlag>0`）则重算路由表，供后续选下一跳 | `routeTable` | `nw_task.c:215-223` |
| 每拍查询 | L1C 取 `(sf+4, rf(+1), supf)` 三项查表，得到 4 拍后的动作 | 只读 + 拓扑修正 | `l1c_sysctrl.c:808-838` |
| `rf0/8/16/24` 的 `sf0` | 上述触发内再按 `NW_RG_ALLOC_PERIOD_FRAMES=8` 命中时的 FI 五步：冲突检测→确认预分配→按需求抢占→发 FI→重排 `sfAssignMap`→重置 FI/分配表 | 四张表全部 | `nw_resource_grant.c:1866-1898` |
| 数据区任意 sf | owner 节点按 `SF_TX_DATA` 发；收到 `TX_NW_DATA_BYTE_TX_FINISH` 回写需求；收邻居 FI 时更新两跳占用并重排 | `dataSfDemand`、`sfAssignMap` | `nw_sf_scheduler.c:6682`、`nw_resource_grant.c:1840-1853` |
| 超帧号纠偏 | `supFrameRecStru.superFrameFlag` 计到 6 且 `sf==9` 时向 L1C 发 `NW_L1C_SUPERFRAME_NO_UPDATA_REQ`（D2D 下立即发）；否则计数清零 | L1C 超帧计数 | `nw_access.c:1883-1926` |
| rf31→下一超帧 rf0 | `supf%32==0` 打点统计；子节点在收到 beacon 的节点信息后重建静态表（`nw_resource_grant_init` 或 `nw_sf_schdl_table_calc` + 首次 `nw_tx_rx_sf_schdl`）| `sf[32][10]`、`sfAssignMap` | `nw_access.c:2122-2127`、`nw_task.c:236-252` |

**静态分配的决策逻辑**（`nw_tx_rx_sf_schdl`，每个区滚动一次）：

1. 可用单元数 `allcTxSfNum = allocSfNum[regionIdx] >> 1`（单位 2sf），并修正跨区边界的首尾单元（`nw_sf_scheduler.c:4554-4585`）；
2. 需求侧依次叠加：ctrl SDU（最高优先，`:4528-4548`）→ HARQ 重传（`:4591-4643`）→ 各邻居 `tatalDemandDataByteNum / byteNumOf2Sfs[mcs]` 折算的 RU 数（`:4651-4685`）；
3. 排序：先按 `has_retx_cnt` 降序（重传优先），再按 `has_txed_sf_cnt` 升序（发得少的优先，保证公平）（`:4687-4756`）；
4. 若 `allcTxSfNum >= totDemandSfNum`，逐单元满足全部需求；否则按 `orderNodeId` 轮转，每轮只发一个单元，实现按比例的公平共享（`:4780-5057`）；
5. 没有需求可填的单元写 `nodeId = 0xff` 占位，查询时降级为 `SF_AGC_DMRS_TX`（只发 DMRS 保持同步）（`:4907`、`:5629-5633`）。

**请求—授予模型**（`DYNAMIC_SF_ALLOC`，超帧内每 8 帧一轮，即 rf0/8/16/24 各一次）：请求侧不发明文请求，而是把 MAC 的字节需求直接折算成 RU 数（`totalDemandDataSfNum`，`nw_resource_grant.c:1757-1783`）；授予侧由节点自己在 FI 里声明，邻居据此更新两跳占用表，形成"分布式自授予"。一轮的五个步骤顺序固定（`nw_resource_grant.c:1887-1897`）：

| 步 | 动作 | 关键函数 | 作用 |
|---|---|---|---|
| 1 | 刷新有效链路与需求 | `nw_resource_grant_update_link_infos` / `_update_demand` | 只对一跳邻居建链，`ptpLinkValidMap = oneHopMap`（`:1740-1745`）|
| 2 | 冲突检测 | `detect_resource_conflict` `:516` | 已授权 RU 若不再可复用则就地撤销并清 FI 位 |
| 3 | 确认预分配 | `confirm_preAllocate_resource` `:603` | 预分配满一个 FI 周期仍无冲突则转正为"已授权" |
| 4 | 按需求抢占/释放 | `preAllocate_new_resource` `:701` | 带滞回：需求差 >1 才动，每次最多动 1 个 RU；积压 >2 时放宽到 2 个（`:747-781`）|
| 5 | 发 FI 并重排子帧表 | `send_frameInformation` `:1060` → `update_tx_rx_sf_schdl` `:1610` | FI 里额外广播 `twoHopBitmap = reportFiNodeMap`（`:1083`），即"我听到谁占了哪个 RU" |

**冲突避免**有两道闸：一是 `search_available_resource` 只接受 `busy==0 && twoHopNodeMap==0` 的 RU，或通过暴露节点复用检查的 RU（`nw_resource_grant.c:848-850`）；二是搜索起点按 `(myNodeId*17 + dstNodeId*7) % resourceUnitNum` 散列，避免全网都从 RU0 开始扫描而聚簇（`:833-835`）。`isExposedResourceReusable` 的判据是"新链路两端都不与已占用链路的端点互为干扰邻居"（`:359-419`），这也是本工程支持空间复用的核心假设。

**集中式动态调度的时间线**（`DYN_SF_SCHDL`，当前未编译，仅作对照）：超帧被切成两个半帧，前半 rf4~19、后半 rf20~rf3（`nw_sf_scheduler_dyn.h:36-39`）；调度点固定在 rf15 和 rf31 的 sf0（`nw_sf_scheduler_dyn.h:31-32`、`nw_access.c:2093-2105`），中心节点算完整个半帧的配额并下发 `BANDWIDTH_GRANT`，子节点在 rf4/rf20 的 sf0 清接收计数（`nw_access.c:2116-2119`）。配额算法是加权公平：每节点权重 `Σ pri_weight[p] × (5 + min(retxCnt,4))`，权重 5/3/1（`nw_sf_scheduler_dyn.c:171-186`）；总需求不超过可用子帧时全额满足，否则按权重比例取整、再按权重降序补齐余数（`:1983-2031`）。中心节点把结果按位图 + (nodeId,targetN) 对打包下发（`nw_sf_scheduler_dyn.c:2319-2365`），子节点据此填 `sfSchdlTab` 与 `sfAssignMap`（`:2235-2377`）。

**MFTDMA 变体的四态协商**（`DYNAMIC_SF_ALLOC_MFTDMA`，当前未编译）把上面的"自授予"换成显式握手，避免 FI 到达延迟导致的抢占冲突：

| 状态 | 置位方 | 迁移条件 | 证据 |
|---|---|---|---|
| `TX_PROPOSED` | 需求方选出 RU | 目标节点回 `FI_RX_SELECTED` → `TX_CONFIRMED`；超 2 周期或被他人占用 → 清除 | `nw_resource_grant_mftdma.c:330-369`、`:435-456` |
| `RX_SELECTED` | 目标节点接受提议 | 收到确认 → `RX_CONFIRMED`；源节点消失或超时 → 清除 | `:541-562`、`:465-471` |
| `TX_CONFIRMED` | — | 若 `externalRxMap` 出现非目标节点 → 清除（真冲突）| `:457-463` |
| `RX_CONFIRMED` | — | 超 2 周期或源方被他人占用 → 清除 | `:473-478` |

与前一种变体的差别在于 FI 里多带一张 `rxNodeBitmap`（谁在这些 RU 上收），因此能区分"同一 RU 上 A 发 B 收"与"B 发 A 收"两种方向，实现方向感知复用（`nw_resource_grant_mftdma.c:508-534`、`nw_resource_grant.h:53-55`）。

### 14.6 关键全局变量与宏开关

| 名称 | 值/状态 | 位置 | 含义 |
|---|---|---|---|
| `SCHDL_REGION_NUM` | 8 | `nw_sf_scheduler.h:26` | 超帧分 8 个调度区 |
| `RF_NUM_IN_REGION` | `32/8 = 4` | `nw_sf_scheduler.h:27` | 每区 4 个无线帧 |
| `sf[32][10]` | static | `nw_sf_scheduler.c:94` | 静态"子帧归谁"母表，节点号 1~32 |
| `allocSfNum[8]` | static | `nw_sf_scheduler.c:96` | 每区可发子帧数（单位 1sf）|
| `PHY_SF_TYPE_OF_FIRST/LAST` | `PHY_SF_TYPE_7` / `PHY_SF_TYPE_2`（枚举值 6 / 1）| `nw_sf_scheduler.c:60-66` | 2sf 单元首/尾的 PHY 结构，随 `GAP_TYPE` 变 |
| `GAP_TYPE` | 1 | `nw_config.h:156` | 1 个 gap OFDM 符号 |
| `MAX_RESOURCE_UNIT_NUM` | 32 | `nw_resource_grant.h:30` | 单分配周期 RU 上限（正好用满）|
| `NW_RG_ALLOC_PERIOD_FRAMES` / `ALLOCATION_FRAME_PERIOD` | 8 | `nw_resource_grant.h:32`、`nw_resource_grant.c:39` | FI 周期 = 8 帧 |
| `NUMBER_SUBFRAME_PER_RESOURCEUNIT` | 2 | `nw_resource_grant.c:40` | RU 粒度 2 子帧 |
| `DEMAND_JITTER_*` | 1 / 1 / 2 / 2 | `nw_resource_grant.c:45-52` | 需求抖动抑制与积压加速门限 |
| `NW_HARQ_ENABLE` | 打开 | `nw_config.h:17` | 重传优先调度 |
| `CONFIG_MAX_NODE_NUM` / `MAX_NODE_NUM` | 32 | `nw_config.h:16` | 位图宽度上限 |
| `MAX_FRAME_NUM` / `MAX_SUBFRAME_NUM` | 32 / 10 | `l1c/inc/utilities_def.h:70-71` | 超帧几何 |
| `PRI0/1/2_WEIGHT` | 5 / 3 / 1 | `nw_sf_scheduler_dyn.h:44-46` | 集中式调度优先级权重 |
| `FIRST/SECND_SCHDL_POINT` | 15 / 31 | `nw_sf_scheduler_dyn.h:31-32` | 两个半帧的调度点 |

### 14.7 对外接口（向上/向下/横向）

| 方向 | 接口 | 说明 |
|---|---|---|
| 向下（L1C 查表）| `nw_get_sf_schdl_infos(sf,rf,&schdl)` / `_with_interfer` / `_with_interfer_opt` / `_dyn` | 四选一，由网络类型与宏决定（`l1c_sysctrl.c:820-835`）|
| 向下（MAC 取控制信息）| `put_ctlmsg_inbuff(NW_BANDWIDTH_FI/BANDWIDTH_GRANT, …)` | FI 与授权经由 MAC 控制缓冲发出（`nw_resource_grant.c:1089`、`nw_sf_scheduler_dyn.c:2219`）|
| 向上（MAC→NW 需求）| `TX_NW_DATA_BYTE_DEMAND_REQ` / `TX_NW_DATA_BYTE_TX_FINISH` / `L1C_NW_RETX_PDU_DEMAND` | `nw_task.c:281-298` |
| 向上（beacon/接入）| `L1C_NW_NODE_INFO_RECEIVED` → 重建静态表；`RX_NW_BANDWIDTH_FI_RX_IND` → 动态分配 | `nw_task.c:234-252`、`:344-348` |
| 横向（topo/route）| 读 `nList.nListFor1HopMap`、`topo.connectMap`/`updateFlag`；写回由 `estab_router` 完成 | `nw_task.c:215-223`、`nw_sf_scheduler.c:5556-5560` |
| 横向（干扰检测）| `intfParamInfos` 的测量子帧参数决定哪些 sf 让给 `SF_INTF_MEAS*` | `nw_sf_scheduler.c:775-1070` |

### 14.8 阅读要点与代码陷阱

1. **注释与宏不符**：`nw_tx_rx_sf_schdl` 的注释写"每超帧分 4 个区、在 (0,0)(8,0)(16,0)(24,0) 触发"（`nw_sf_scheduler.c:4462-4464`），实际 `SCHDL_REGION_NUM=8`、`RF_NUM_IN_REGION=4`，触发点是 `rf%4==0`（`nw_access.c:1930`）。以宏为准。
2. **`allocSfNum` 不清零**：`nw_calc_alloc_tx_sf_num()`（`:386`，MESH 路径）累加前不 memset，而同功能的 `nw_calc_alloc_tx_sf_num_with_interfer()` 在 `:507` 清了。反复调 `nw_sf_schdl_table_calc` 会让 MESH 的 `allocSfNum` 单调增长，是潜在越界分配源。
3. **`0xff` 与 `0x3f` 两种哨兵**：`0x3f` 是 `BROADCAST_NODE_ID`（`l1c/inc/utilities_def.h:28`），`0xff` 表示"子帧归我但暂时没数据"，查询时被降级成 `SF_AGC_DMRS_TX`（`nw_sf_scheduler.c:5629`）。两者混用极易误判。
4. **查询接口有副作用**：`nw_get_sf_schdl_infos` 在只读路径上会改写 `sfAssignMap`（PSS↔RX_BEACON 互换，`:5594-5609`），多任务上下文调用需注意。
5. **`DYN_SF_SCHDL` 整体未编译**：`nw_sf_scheduler_dyn.c` 全部内容在 `#ifdef DYN_SF_SCHDL` 内（`:30`），`nw_task.c:112-114`、`:350-374` 的对应分支也随之消失；当前运行时只有静态 + FI 动态两条路径。
6. **MFTDMA 没有频点维度**：`mftdmaLocalSlot_t`（`nw_resource_grant_mftdma.c:63-69`）只有 `state/src/dst/age`，RU 仍只按 (frame, subframe) 定位；所谓"多频"由抗干扰跳频承担——`hopPattern[256][8]` 选出 8 个信道，按帧号取 `hopChan[(frmNo/2)%8]`（`nw/inc/hop_pattern.h:16`、`intf_param_infos.c:190-196`、`:537`）。代码中未找到"频点×时隙二维分配"的实现，与 MFTDMA 命名不符，阅读时勿按字面理解。
7. **MFTDMA 文件是 `#include` 而非独立编译单元**：`nw_resource_grant.c:1905-1907` 直接 include 了 `nw_resource_grant_mftdma.c`，两文件都定义了 `nw_resource_grant_init/periodic_update/fi_rx_hdl`，靠互斥宏避免重复符号。改宏时要同时改两处。
8. **FI 只能挤在 sf1**：`schedule_fi_control_sf` 先找现成的 `SF_TX_CTRL_DATA`，找不到才把某个 `nodeId==0xff` 的 sf1 改成控制子帧，两步都落空就报错 "no control subframe available for FI"（`nw_resource_grant.c:1026-1046`）。因为 `NW_MESH_SF0_NUM=1` 写死，FI 永远只能在 sf1 争抢，控制子帧配得少时 FI 发送机会也随之变少。
9. **`max_node_cnt` 决定表的形状**：静态表按 `max_node_cnt` 轮转（`nw_sf_scheduler.c:3699-3766`），该值来自中心节点 beacon，子节点在入网前用的是默认值；`nw_resource_grant_init` 里还被 `ctrlSfConf+1` 影响 RU 总数，二者不一致会导致 FI 长度对不上（`nw_resource_grant.c:1798-1815`）。
10. **两跳复用是"暴露节点复用"而非冲突检测**：`isExposedResourceReusable`（`nw_resource_grant.c:359-419`）只在"新链路的两端都不是已占用链路的干扰邻居"时放行，判据是 `isInterferenceNeighbor` 查 `topo.connectMap`，因此拓扑不全时会误判复用安全。
11. **`bConfCnt` 只增不减**：一旦非 0 就在整个半帧内丢弃后续 `BANDWIDTH_GRANT`（`nw_sf_scheduler_dyn.c:2299-2303`），只能靠 rf4/rf20 sf0 的 `nw_clr_bConfCnt()` 复位（`nw_access.c:2116-2119`）。若中心节点一帧内重发授权，后到的那份被静默丢弃，表现为"某个半帧的配额没生效"。
12. **HARQ 需求会覆盖数据需求**：`totDemandSfNum >= allcTxSfNum` 时置 `onlyHarqSchdl=1`（`nw_sf_scheduler.c:4636-4639`），该区只排重传，普通新数据整区饿死一帧（8 个区 = 320ms 内最多饿 40ms）。调试"数据发不出去但链路正常"时应先看 `harqRetxDemand` 是否堆积。
13. **字节表有两代算法，旧的一代是死代码**：`#if 0 ... #else`（`nw_sf_scheduler.c:282-298`）里被废掉的是"RE 数 × CQI 表 × 调制阶数"的估算（依赖 `MAX_RE_NUM_OF_SF0`、`cqiTable`、`mcsSquare`，`:61-76`、`:150-153`），现行版本改为按带宽查 `getMaxTbsize(prbNum, sfType, mcs, prbNum)` 现算（`:327-337`）。读代码时若从 `MAX_RE_NUM_OF_*` 入手会一路走进 `#if 0`。




---

## 15. AT 命令子系统（module/at）

### 15.1 职责与定位

`module/at` 是 PS 侧（Cortex-R5）唯一面向外部主机的 ASCII 命令接口：把 `AT+xxx=...` 文本翻译成"改全局配置"或"发层间消息"两种动作，再把 `OK`/`ERROR`/`+CME ERROR:n` 及主动上报按文本送回主机。它不含任何协议算法，只做"收包—解析—组包—投递—应答"。被分析版本共 10 个文件、约 7.1k 行（5 个 `.c` 6746 行 + 5 个头 388 行），全部为"命令表 + 处理函数 + 公共解析工具"三件套。

**物理通道**：`at_recvPushPkt(u8 *pkt, u32 len, int cmdSource)` 把一整包命令压入 `gstAtPktRecvQueue`（`module/at/src/at_main.c:90-134`），`cmdSource` 取 `AT_CMD_SORCE_USB(1)` / `AT_CMD_SORCE_ETH(2)`（`module/at/inc/at_main.h:18-19`），最后来源记在 `glastAtCmdChannel`（`at_main.c:31,102`，初值 ETH）。由此可知入口有两条：USB CDC-ACM 虚拟串口（`at_cmd_handlers.c:12` 引入 `ux_device_cdc_acm.h`；`usb_deviceDevDriverInit()` 见 `src/main.c:1380`，仅非 ZYNQ7035）与以太网 TCP 端口 4444（`at_cmd_subfunc.c:947,982,1007` 注释 `4444: AT, 5555: trace`）。本仓库中没有 `at_recvPushPkt` 的调用者——USB/ETH 收包驱动不在 `module/` 下，故"具体收包钩子"代码中未找到明确实现，依据上述宏、include 与端口注释判断为上述两路。UART 只是可被 `devConfig` 配置的业务口（`uartPort/sbusPort`），不是 AT 命令的读取通道。

**任务模型**（两任务 + 两包队列 + 一消息队列）：

| 任务/对象 | ID/优先级/栈 | 作用与出处 |
|---|---|---|
| `AT_CommandListener` | `AT_CMD_LISTEN`=17，prio 22，栈 10240 | 只做"取包→`SendATCommand`"（`at_main.c:371-391,522-528`；`ps_sw_config.h:274`） |
| `AT_CmdCtrlTaskEntry` | `AT_CMD_TASK_ID`=18，prio 15，栈 6144 | 消费 `atCmdMsgQ`，回显、解析、执行、应答（`src/main.c:1078-1084`；`ps_sw_config.h:138,271`） |
| `AT_CMD_RCV_TASK_ID`=19 | 仅作消息 `srcId` 占位 | `ps_sw_config.h:95` 注释 "stub" |
| `gstAtPktRecvQueue`/`gstAtPktSendQueue` | 各 64 槽×2048B | 环形包队列，互斥量+信号量（`at_main.h:34-45`、`at_main.c:28-29`） |
| `atCmdMsgQ` | `MSG_Q_SIZE=512` | AT 内部消息队列（`src/main.c:1301`、`psinterface.c:101-103`） |

两个任务只在目标板上创建：`ps_task_init()` 里 `osalTaskCreate(...AT_CmdCtrlTaskEntry...)` + `at_commandInit()` 位于 `#ifndef WIN32` 分支（`src/main.c:1068-1091`）；包队列在平台初始化阶段由 `at_PktQueueInit()` 建立（`src/main.c:1375`，`at_main.c:509` 已注释掉重复调用）。

### 15.2 文件清单

| 文件 | 行数 | 作用 |
|---|---|---|
| `inc/at_common.h` | 157 | 命令动作/结果码/错误码枚举、`tAT_Command_Def`/`tAT_Scfg_*`、hex 转换宏；X-macro 三次复用命令行文件 |
| `inc/at_main.h` | 59 | 通道常量、`tAT_Interface`、`PktQueue`、AT 任务与队列 API |
| `inc/at_cmd_list.h` | 66 | 顶层命令清单（`AT_CMD_DEF(cmd,ctrlFlag)`，27 条） |
| `inc/at_cmd_scfg_list.h` | 55 | `AT+SCFG` 子命令清单（`AT_CMD_SCFG_DEF(name,paramNum)`，23 条） |
| `inc/at_cmd_subfunc.h` | 51 | 各命令 `_excute/_other` 子功能声明 |
| `src/at_main.c` | 544 | 包队列收发、监听任务、`SendATCommand`、AT 控制任务、初始化 |
| `src/at_cmd_parser.c` | 147 | 顶层命令表实例化、命令名比较、`AT_Command_Parse` 分发 |
| `src/at_cmd_handlers.c` | 3185 | 27 个命令入口、SCFG 表与 `AT_process_scfg_params`、主动上报、hex/参数工具、`AT_send_*` |
| `src/at_cmd_scfg_handlers.c` | 1413 | 23 个 SCFG 子命令的参数解析（写入 `AT_scfgParams_Table` 并做范围校验） |
| `src/at_cmd_subfunc.c` | 1457 | 9 条复杂命令的 `_excute` 实现（吞吐/统计/抗干扰/板级配置/校准/串口总线） |

### 15.3 关键数据结构

| 结构 | 关键字段 | 用途与出处 |
|---|---|---|
| `tAT_Command_Def` | `command_id; command_name; handler_fn; ctrlFlag` | 顶层命令表项；`ctrlFlag` 全填 1 且无人读取（`at_common.h:64-70`、`at_cmd_parser.c:13-17`） |
| `tAT_Scfg_Command_Def` | `commandId; commandName; paramNum; handler_fn` | SCFG 子命令表项；`paramNum` 亦为文档性字段（`at_common.h:72-79`、`at_cmd_handlers.c:123-127`） |
| `tAT_Scfg_Params_Def` | `subCommandVal:1; subCommandType:1; reserved:6; commandParams[8]` | SCFG 参数暂存：`Val=1` 有效；`Type=0` 写、`1` 读；最多 8 个 u32 参数（`at_common.h:81-87`） |
| `tAT_Interface` | `lAT_CommandPort; AT_CommandBuff[2048]; AT_Handle` | 每个 AT 实例的接收缓冲（`at_main.h:27-32`；实例数组 `at_main.c:24`） |
| `PktQueue` | `PktQmutex; PktQsem; pkt_data[64]; pkt_len[64]; write_idx; read_idx; pkt_num` | 定长槽环形队列，槽指针在初始化时 `malloc`（`at_main.h:36-45`、`at_main.c:44-79`） |
| `tAT_Command_Action` | `AT_COMMAND_EXECUTE/READ/TEST` | 由 `= / ? / =?` 推导出的动作（`at_common.h:25-31`） |
| `tAT_ResultCode` | `OK=0, CONNECT, RING, NO_CARRIER, ERROR=4, ...` | 终态应答（`at_common.h:99-110`） |
| `tAT_ErrorCode` | `INVALID_PARA=0, LOST_PARA=1, MEMORY_FAIL=2, NOSUPPORT_TEST=3, NOCHECK_PARA=4, ...` | `+CME ERROR:n` 的 n（`at_common.h:113-126`） |
| 回调类型 | `tAT_CommandHandlerFn(char*,u32*,tAT_Command_Action)`、`tAT_scfgCmdHandlerFn(char*,u8*)` | 两类 handler 原型（`at_common.h:33,72`） |
| 全局参数表 | `AT_scfgParams_Table[AT_CMD_SCFG_CODE_MAX]` | SCFG 唯一落点，AT 任务写、app 任务读（`at_cmd_handlers.c:131`） |

`tAT_Scfg_Params_Def` 是整个 SCFG 机制的枢纽：每条子命令解析完只做两件事——把"是否有该子命令"置 `subCommandVal=1`，把"读还是写"置 `subCommandType`（0 写、1 读），再把 1~8 个已校验的数值塞进 `commandParams[]`；真正的副作用一律推迟到 `AT_process_scfg_params()` 的 `switch(i)` 里按 `subCommandType` 分支执行。`commandParams[8]` 的上限正好对应参数最多的 `rbResourceCfg`（8 个：RB 类型/起始/长度 ×HARQ 与数据 + bitmap 或 type2 起止），再多就得改结构体，这是新增 SCFG 子命令时最容易忽略的约束。位域后面仍跟 `u32` 数组，结构体总长 36B，`memset` 清零即"无任何子命令"的初始态。

**参数缓冲**：`AT_CMD_BUFFER_SIZE=2048`（`at_main.h:23`）同时是单包上限、`AT_CommandBuff` 长度和每个队列槽长度；`AT_MAX_STR_LEN=1024`（`at_common.h:20`）定义了但 at 模块内未使用，各 handler 实际用局部 `char[2048]/[1024]/[512]`；`MAX_RESULT_STRING_LEN=512` 用于拼装 SCFG 读结果（`at_cmd_handlers.c:119`）。`AT_CMD_HANDLER(cmd)` 宏（`at_common.h:35`）同样是死代码。

### 15.4 关键函数与调用关系

**注册表用 X-macro"一份清单、多次展开"**。`at_cmd_list.h` 被 include 三次，靠 `AT_CMD_DEF` 的三种定义生成不同产物：

| 展开点 | 宏定义 | 产物 |
|---|---|---|
| `at_common.h:38-45` | `AT_CMD_CODE_##cmd,` | `tAT_Command_Id` 枚举 + `AT_CMD_CODE_MAX` |
| `at_common.h:50-52` | `extern void AT_Handle_##cmd(...)` | 全部 handler 前置声明 |
| `at_cmd_parser.c:13-17` | `{code,#cmd,handler,ctrlFlag}` | `const tAT_Command_Def AT_Command_Table[AT_CMD_CODE_MAX]` |

SCFG 侧同构：枚举 `at_common.h:57-62`、声明 `90-92`、表实例 `at_cmd_handlers.c:123-129`。**表中没有"权限/分组/帮助/最小参数个数"字段**——`ctrlFlag`、`paramNum` 纯占位，解析与执行路径从不读它们（`at_cmd_parser.c:122-132`、`at_cmd_handlers.c:1868-1890`），帮助信息只是各 handler 的 `TEST` 分支自行打印。

**解析与分发**：`AT_Command_Parse(pInputStr,&nextState)`（`at_cmd_parser.c:70`）是唯一分发器——先跳过 2 字节 `AT`（首字符为 `\n` 时跳 3），`strtok(pInputStr,";\r")` 取第一段，剥掉 `+ % ^` 前缀，按 `=?`→TEST、`=`→EXECUTE、`?`→READ 定动作（`:90-119`），再用 `AT_Command_Name_Compare`（大小写不敏感、以 `= ? \r *` 为界按长度精确比较，`:31-63`）线性查表，命中即调 `handler_fn(pCmd,pNextState,action)`；全表不命中回 `\r\nUNKNOWN\r\n`（`:134-144`）。

**handler 两层皮**：绝大多数入口只是"分动作壳"，EXECUTE 走 `AT_Handle_xxx_excute()`，其余走 `_other(action)`（`at_cmd_handlers.c:569-581,1807-1819,1833-1845`；`at_cmd_subfunc.c:64-125`）。`_other` 三动作统一回 `+CME ERROR:4`（不支持查询）、`:3`（不支持测试）或 `ERROR`（如 `at_cmd_handlers.c:1916-1929`）。少数命令（`CGMI/CGSN/E/RST/DUMPE/traceport/logpendctrl/exportSdLog/devConfig/caliConfig/serialBusConfig/AFC/sbus/getBoardBasicInfo`）在单个函数内用 `switch(action)` 直接实现。

**公共子功能**（`at_cmd_handlers.c` 前 370 行，`at_cmd_subfunc.c` 以 `extern` 复用）：

| 类别 | 函数 | 语义/出处 |
|---|---|---|
| 游标 | `AT_find_token(str,sep)` | 返回分隔符后一字节，找不到 NULL（`handlers:226-246`） |
| 数值 | `AT_get_int` / `AT_get_int_vld` | 自动识别 `0x` 前缀；`_vld` 额外回"参数是否解析成功"（`:257-322`） |
| 缺省 | `AT_judge_isDefault` | 空串或紧跟 `,` 即视为缺省，取默认值（`:334-338`） |
| 字符串 | `AT_get_str` | 去掉首尾引号，回下一参数位置（`:351-366`） |
| 十六进制 | `hexcopy` / `charcopy` / `charSegmentCopy` | ASCII-HEX→bin / bin→ASCII / 分段 bin→ASCII（`:144-215`） |
| 应答 | `AT_send_text` / `AT_Send_Error` / `AT_send_result` | 原文、`\r\n+CME ERROR:%lu\r\n`、`\r\nOK\r\n` 等（`:378-465`） |
| 断言宏 | `AT_CHECK_INT` / `AT_CHECK_TOKEN` | 解析失败立即回 `\r\nERROR\r\n` 并 `return`（`subfunc.c:31-48`，仅 `serialBusConfig` 使用） |

**"新增一条 AT 命令"5 步**：

1. 在 `at_cmd_list.h` 末尾加 `AT_CMD_DEF(Xxx,1)`（条件编译必须与枚举、表完全一致，否则下标错位）。
2. 实现 `void AT_Handle_Xxx(char *pCmdStr, u32 *pNextState, tAT_Command_Action action)`，内部分派 `_excute/_other`；子功能原型加到 `at_cmd_subfunc.h:27-45` 一带。
3. 参数用 `AT_find_token/AT_get_int/AT_get_str/AT_judge_isDefault` 解析，应答统一走 `AT_send_result`/`AT_Send_Error`。
4. 若需跨层生效：在 `psinterface.h` 的 `AT_CMD_ID_START=0x120` 段加 msgId 与消息体结构（`psinterface.h:152-179`），AT 侧 `osalBlockGetApi(MSG_BLOCK)` 组包后 `ps_SendMsg(AT_CMD_TASK_ID, AT_CMD_XXX, dstTask, body, len)`。
5. 若挂到 `AT+SCFG`：同时改 `at_cmd_scfg_list.h`、写 `AT_Handle_scfg_xxx()`、在 `AT_process_scfg_params()` 的 `switch` 加 `case`（`at_cmd_handlers.c:1947-2425`），三处缺一不可。

**命令分组**（两个 handlers 文件里的真实命令名）：

| 功能类 | 代表命令（3~8 条） | 落点 |
|---|---|---|
| 基础/身份 | `E`、`CGMI`、`CGSN`、`getBoardBasicInfo` | 直接回文本（`handlers:477-556,3001-3028`） |
| 设备/板级参数 | `devConfig`、`caliConfig`、`sbus`、`serialBusConfig`、`AFC` | `updateBoardConfigInfo/updateNodeConfigInfo/updateCaliConfigInfo`、`ps_nvm_write`（`subfunc:880-1451`） |
| 网络/射频配置 | `SCFG`（含 `networkSize/nodeID/networkID/gapType/bandwidth/macAddr/rfFreq/antenna/mcs/tm/rbResourceCfg/harqCfg/cipherMode`） | 写 `pLocalNodeInfos`、`l1c.tm`、`cipherMode` 等（`handlers:1947-2420`） |
| 入网/业务启动 | `appL1cStartRequest`、`appNwNodeParamConfig` | APP 任务再下发给 l1c/nw（`handlers:922-1272`） |
| 吞吐/性能测试 | `appTxNewDataTxRequest`、`throughputMode`、`fixMcsSet`、`startSduRecvStatistics` | 组测试消息给 APP（`subfunc:64-299`、`handlers:1318-1666`） |
| 统计/测量 | `startChanQualityStatistics`、`startPduRcvStatistics` | 组消息给 APP，结果主动上报（`subfunc:127-251`） |
| 抗干扰 | `antiIntfChan`、`intfDecPeriod`、`intfDecNetwork` | 直改 `intfParamInfos_t` 并 `update_intf_param_infos()`（`subfunc:348-862`） |
| 日志/调试 | `traceport`、`logpendctrl`、`exportSdLog`、`DUMPE`、`interLayerMsg` | trace 位图、SD 导出、异常 dump、任意层间消息注入（`handlers:2625-2912`） |
| 复位/维护 | `RST` | `SoftwareReset()` 软复位（`handlers:2592-2614`） |
| 升级 | 无 | 代码中未找到 AT 升级/烧写命令，固件升级不走该模块 |

分组规律很清楚：**凡"多参数、可查询、写后重启生效"的慢配置都收敛到 `AT+SCFG` 一条命令 + 23 个子命令**，凡"组消息触发协议动作"的都用独立命令名。SCFG 子命令又分三类：网络标识类（`networkSize/nodeID/networkID/macAddr/gapType/bandwidth`）、射频与物理层类（`rfFreq/rfPowerAtten/antenna/mcs/tm/agcRefLevel/rbResourceCfg/harqCfg/rfPlatform/tmMode`）、日志与安全类（`psLogLevel/dspLogLevel/dspPrivateCfg/cipherMode/whiteBoxFlag/wdtType`）。每个 `AT_Handle_scfg_xxx` 都是同一模板：先判 `"?,"` 形式置读标志，否则取数值并做上下界校验，越界把 `*paramVld` 清零让上层统一回 `+CME ERROR:0`（`at_cmd_scfg_handlers.c:57-94`）；读操作的应答不在此处，而在 `AT_process_scfg_params` 的对应 case 里 `snprintf` 后 `AT_send_text`。

### 15.5 核心流程

**A. 入站**：驱动 `at_recvPushPkt` → `gstAtPktRecvQueue`；监听任务 `AT_readCommand` → `at_recvPopPkt`（`osalSemPend` 无超时，永久阻塞，`at_main.c:152`）→ 补 `'\0'` → `SendATCommand`（`at_main.c:402-415`）：从 `MSG_BLOCK` 申请 `strlen+1` 字节、`strcpy`、`ps_SendMsg(src=AT_CMD_RCV_TASK_ID, msgId=AT_CMD_RCV_MSG_IND, dst=AT_CMD_TASK_ID, body, strlen)`。`ps_SendMsg` 按 dst 选 `atCmdMsgQ`（`psinterface.c:33-64,101-103`），AT 控制任务 `osalQueuePend`（`at_main.c:439`）后依次：回显（`gulAtEchoEnable`，`:450-454`）→ `AT_Command_Parse`（`:456`）→ 释放消息块（`:470-487`）。所谓"自调用"即 `SendATCommand` 投递的目标正是本模块的 AT 任务队列：解析与应答运行在 `AT_CMD_TASK_ID` 上下文，监听任务只搬运。`src/main.c:2111` 的 `SendATCommand("AT+appL1cStartRequest")` 走完全相同的路径，构成开机自动入网。

**B. 出站**：`AT_send_text` 目标板上调 `at_sendPushPkt` 入 `gstAtPktSendQueue`（`at_main.c:199-239`）；WIN32 下改为 `plLog(INF, pu8text)`（`at_cmd_handlers.c:380-389`）。本仓库未见 `at_sendPopPkt` 调用者，实际取走应由 USB/ETH 发送侧完成（推断，代码中未找到明确实现）。

**C. AT 如何改 nw/mac/l1c 配置**，三种机制并存：

1. **同步直写全局变量**（当场回 OK/ERROR，无消息）：`SCFG` 写 `pLocalNodeInfos->nodeId/networkId/bw/mac/txPower/freqBand/tx_ante_bitmap/...`、`global_max_mcs`、`l1c.tm`、`cipherMode`、`logModuleCfg[]`/`dspLogModuleCfg[]`（`at_cmd_handlers.c:1950-2420`）；`devConfig`/`caliConfig`/`sbus` 调 `updateBoardConfigInfo`/`updateNodeConfigInfo`/`updateCaliConfigInfo`+`ps_nvm_write`（`at_cmd_subfunc.c:880-1451`）；抗干扰三条直接改 nw 的 `intfParamInfos_t` 并 `update_intf_param_infos()`（`at_cmd_subfunc.c:348-625`）。注意：写 RAM 为主，多处只有 `//todo,write ... to EEPROM`。
2. **异步消息（AT 只回"受理"）**：组 `MSG_BLOCK` → `ps_SendMsg(AT_CMD_TASK_ID, msgId, APP_TASK_ID, body, len)`，目标**全部是 APP 任务**，由 app 再翻译成 nw/mac/l1c 动作：`AT_CMD_APP_L1C_START_REQUEST`（`handlers:929`）、`AT_CMD_APP_NW_NODE_PARAM_CONFIG`（`:1016,1270`）、`AT_CMD_APP_TX_NEW_DATA_TX_REQUEST`（`:1376,1510`）、`AT_CMD_START_THROUGHPUTMODE`（`subfunc:107`）、`AT_CMD_START_CHANQUALITY_STATISTICS`（`:170`）、`AT_CMD_START_PDU_RECV_STATISTICS`（`:233`）、`AT_CMD_SET_FIX_MCS`（`:296`）、`AT_CMD_START_SDURECV_STATISTICS`（`handlers:1663`）、`AT_CMD_SCFG`（`:1911`）。这是"命令受理 OK / 结果另报"的典型异步语义。
3. **延后处理**：`AT+SCFG` 是唯一两段式——`AT_Handle_SCFG_excute` 把子命令参数灌进 `AT_scfgParams_Table`、做 `tm` 与 `antenna` 的交叉校验（`:1894-1907`），发 `AT_CMD_SCFG` 给 app 后**不回应答**（`:1912` 的 `AT_send_result(OK)` 被注释）；`AT_process_scfg_params()`（`:1931-2430`）才是执行体，末尾统一 `AT_send_result(ret)`（`:2429`）。本仓库未找到它的调用点（app task 源码不在本次快照），按命名与 `AT_CMD_SCFG` 推断由 app 收消息后调用。

由此形成一条明确的责任边界：**AT 任务只保证"命令语法/取值合法"，业务是否成功由 app/nw 决定并另报**。因此典型失败模式是——`+OK` 已回但配置未生效（消息队列满 `ps_SendMsg` 返回失败时 AT 侧并不检查）、或 `AT+SCFG` 的第二条命令覆盖了第一条尚未执行的参数；调试时应先看 `ps_SendMsg` 的 `TX_SUCCESS` 与 app 侧日志，而不是只看串口回的 OK。

**D. 主动上报（结果/事件回送）**：`AT_activeReport_appMsg(msgId,body)`（`handlers:742-764`）按 msgId 分派：`L1C_APP_DSP_STARTED`、`L1C_APP_ERROR_REPORT`、`NW_APP_NODE_PARAM_CONFIG_RESULT` 走 `AT_activeReport_normalMsg` 用 `charcopy` 打印整包；`RX_APP_UM/AM_SDU_RX_IND` 走 `AT_activeReport_rxAppSduRxInd`（`:817-893`），按 1023B 分片打印 `pData` 后 `osalBlockPutApi` 释放负载。`AT_activeReport_sduStatistics()`（`:1697-1790`）用 10 点滑动窗算吞吐/BLER 并按节点打印。两者在本仓库同样无调用者（推断由 app 调用）。

### 15.6 关键全局变量与宏开关

| 名称 | 值/位置 | 说明 |
|---|---|---|
| `gulAtEchoEnable` | `at_main.c:20`，初值 1 | 回显开关，无 AT 命令可改 |
| `glastAtCmdChannel` | `at_main.c:31`，初值 ETH | 记录最近一次来源，只写不读 |
| `gstAtPktRecvQueue`/`gstAtPktSendQueue` | `at_main.c:28-29` | 收/发环形包队列实例 |
| `AT_scfgParams_Table[]` | `at_cmd_handlers.c:131` | SCFG 参数全局暂存；另有 `dspPrivateReg[8]`、`dsplostreport[32]`（`:132-133`，后者未使用） |
| `AT_CMD_BUFFER_SIZE` | 2048（`at_main.h:23`） | 单包上限/队列槽长 |
| `AT_CMD_CYCLE_BUFFER_COUNT` | 64（`at_main.h:34`） | 收、发各 64×2048B≈128KB，`malloc` 于 `at_main.c:52-77` |
| `NUMBER_OF_SUPPORTED_AT_INTERFACES` | 1（`at_main.c:22`） | 仅建 1 个 AT 实例/监听任务 |
| `MAX_RESULT_STRING_LEN` | 512（`handlers:119`） | SCFG 读结果拼装上限 |
| `AT_CMD_TASK_STACK_SIZE`/`AT_CMD_LISTEN_STACK_SIZE` | 6144 / 10240（`ps_sw_config.h:271,274`） | 两任务栈 |
| `AT_CMD_TASK_PRIORITY` | 15；监听任务硬编码 22（`at_main.c:528`） | 数值越小优先级越高 |
| 条件编译 | `traceport` 仅 `#ifndef ZYNQ7035`（`at_cmd_list.h:33-35`）；SCFG 的 `whiteBoxFlag/rfPlatform/tmMode` 仅 `#ifndef WIN32`、`wdtType` 需 `WDT_ENABLE_*`（`at_cmd_scfg_list.h:44-54`） | 清单与枚举/表必须同条件，否则下标错位 |
| `atCfgCmdSendAllowed` | `handlers:113-114,1908-1910` | 仅 WIN32 仿真用的 SCFG 发送闸门 |
| `MEMORY_POOL_USED` | `at_main.c:472-485` | 决定消息体用 `SYS_MEM_DEALLOC` 还是 `osalBlockPutApi` 归还 |

### 15.7 对外接口（向上/向下/横向）

| 方向 | 接口 |
|---|---|
| 向上（供传输层/其它模块） | `at_recvPushPkt`、`at_sendPushPkt`/`at_sendPopPkt`、`SendATCommand`、`at_PktQueueInit`、`at_commandInit`、`AT_CmdCtrlTaskEntry`、`AT_open`/`AT_close`/`AT_readCommand`、`AT_activeReport_appMsg`、`AT_activeReport_sduStatistics`、`AT_process_scfg_params` |
| 向下（依赖） | `osalTaskCreate/osalMutexCreate/osalSemCreate/osalBlockGetApi/PutApi/osalQueuePend`、`ps_SendMsg`、`plLog`、`ps_nvm_read/write`、`SoftwareReset`、`sd_exportHistoryLogFiles/sd_exportCurrLog/clearSdLogFileSystem`、`trace_control_init/trace_cmdPorc`、`update_intf_param_infos` |
| 横向 | APP（承接全部 `AT_CMD_*` 业务消息并回送主动上报）、NW（`get_local_node_infos`、`get_intf_param_infos`、`update/queryBoardConfigInfo`、`update/queryNodeConfigInfo`、`nw_saveNodeConfigInfo` 已注释）、L1C（`l1c.tm`、`ps_nvm_*`、`APP_L1C_DSPLOG_CONFIG`/`DSP_PRIVATE_REG` 消息）、MAC（统计用 `node_rx_info_t`、`RX_APP_*_SDU_RX_IND`）、dbg（日志等级、SD 卡、异常 dump）、common（`plLog`/`logModuleCfg`/`moduleId[]`） |

### 15.8 阅读要点与代码陷阱

1. **无帧格式**：没有长度字段、校验、转义；一包即一条或多条 `;` 分隔命令，超过 2048B 截断（`at_main.c:94-98`）。`AT_Command_Parse` 只 `strtok` 一次，`AT+E;AT+CGMI` 的第二条会被丢弃（`at_cmd_parser.c:87`）；`pInputStr+=3` 只在首字符恰为 `\n` 时成立，真实的 `"\r\nAT..."` 包会错位两字节（`:78-85`）。
2. **空指针风险**：`pCmd` 未判空即 `*pCmd`（`at_cmd_parser.c:90`），空包/纯分隔符会解引用 NULL；`AT_get_int(NULL,...)` 也直接进 `sscanf`，多处先 `AT_find_token` 再无条件传入。
3. **注册表字段名不副实**：`ctrlFlag`、`paramNum` 从未被读取；`psLogLevel` 在表中声明 1 个参数，实际解析 2 个（`at_cmd_scfg_list.h:30` vs `at_cmd_scfg_handlers.c:703-755`）。
4. **队列满的计数 bug**：满时丢最旧包但 `pkt_num` 不减（`at_main.c:109-118`，发送侧 `214-223` 同构），每次溢出永久少一个可用槽；`at_recvPushPkt` 用 `plLog(WARN,"%s",...)` 打印可能未终止的包。
5. **`malloc` 无失败兜底**：`at_PktQueueInit` 申请 128 块 2KB 缓冲，失败只打印，`pkt_data[i]` 可能为 NULL（`at_main.c:54-77`）。
6. **出站无消费者/无流控**：`at_sendPopPkt` 全工程无调用者；WIN32 下 `AT_send_text` 把收到的文本当格式串传给 `plLog`（`handlers:386`），含 `%` 的应答会解析错位。
7. **跨任务共享无锁**：`AT_scfgParams_Table` 由 AT 任务 `memset`+填充、app 任务读取，连续两条 SCFG 可能互相覆盖（`handlers:1858,1947`）；`AT_process_scfg_params` 的 `ret` 也只反映最后一次 NV 写。
8. **多数配置不落盘**：大量 `//todo,write ... to EEPROM and reset`（`handlers:1955,1971,1986` 等），AT 代码里直接调 `ps_nvm_write` 的只有 `rfPlatform`、`AFC`、`sbus` 三处；`nodeBasicCfgSave` 已被改成空实现（`at_cmd_scfg_handlers.c:1300-1309`）。
9. **`AT+DUMPE` 是危险后门**：`11` 故意写 `0x1000000`、`22` 执行 `ldr pc,=0`、`33` 读 CP15、`44` 跳 `0x10000000`（`at_cmd_handlers.c:2655-2697`），仅 `#ifndef WIN32` 编入，联机测试时务必确认参数。
10. **资源释放靠手写**：多分支 `return` 前都要 `osalBlockPutApi`，容易漏块（`subfunc.c:80-105`、`handlers:1032-1035`）；`AT_Handle_interLayerMsg` 还支持"消息体里嵌最多 5 个指针参数"，失败回滚路径更复杂（`handlers:669-707`）。


---

## 16. 安全与加密（module/security）

### 16.1 职责与定位

本模块不实现算法本体，只做三件事：PL cipher 硬件加速器的寄存器级驱动、密钥/计数参数装配、中断与信号量同步。算法族是 LTE 的 EEA1/2/3（SNOW3G / AES / ZUC）与 EIA1/2/3，`KeyAlgorithmId_E` 仅 AES=0、SNOW3G=1、ZUC=3（module/security/inc/cipher.h:157-162）——既不是 SM4，也不是软件自研分组算法，全工程实际只走 AES 一条路径（EEA2/EIA2）。

保护对象是 MAC 层 RLC UM/AM 重装后的 **SDU payload（用户面数据）**，不含 RLC/MAC 头；网络层控制消息的完整性保护代码完整但被 `if(0)` 关闭。模块依赖 `osal_api` 的信号量/事件组、`hal_misc_drivers` 的 cache 维护，全部实现位于 `#ifndef WIN32` 内（module/security/src/cipher.c:25、:1110），因此 PC 仿真构建下本模块是空壳。

### 16.2 文件清单

| 文件 | 行数 | 内容 |
|---|---|---|
| `module/security/inc/cipher.h` | 266 | 命令/完整性位域联合体、算法与中断枚举、对外 API |
| `module/security/inc/cipher_reg.h` | 84 | 加速器寄存器映射（基址 0x90600000）与中断号 |
| `module/security/inc/cipher_key.h` | 21 | 密钥表访问接口 |
| `module/security/inc/sys_types.h` | 116 | `GET_REG/SET_REG/SET_BIT`、`readl/writel` 等基础宏 |
| `module/security/src/cipher.c` | 1110 | 驱动主体：初始化、中断、投递、批量封装 |
| `module/security/src/cipher_key.c` | 71 | PRBS31 派生每节点密钥、完整性密钥/计数 |

### 16.3 关键数据结构

| 结构 | 关键字段 | 用途 |
|---|---|---|
| `cipher_cmd_type`（cipher.h:56-68） | `keyID:4 / algID:2 / cmdType:3 / cmdEnable:1` | 写 `CIPHER_CMD_TYPE` 的 32bit 命令字 |
| `cipher_crypto`（cipher.h:82-97） | `direction:1 / bearerId:5 / textLen:16 / keyID:4 / threadId:2` | 加解密命令描述符（BUF3） |
| `cipher_integrity`（cipher.h:99-114） | 同上 | 完整性命令描述符 |
| `CipherCommand`（cipher.h:164-175） | `count、BearerId、isDownlink、plainTextData、plainTextDataLen、cipherTextData、keyIndex、threadId` | 一次 (解)加密调用 |
| `IntegrityCommand`（cipher.h:177-188） | `dataBuffer/macResult`（4B SNOW3G、16B AES） | 一次 MAC 计算 |
| 全局密钥表（cipher_key.c:15-19） | `chpherKey[MAX_NODE_NUM][16]`、`cipherKeyMask[16]`、`integirtyKey[16]`、`integirtyCount` | 节点密钥与完整性参数 |

`cmdType` 取值固定：0 写密钥、1 设门限、2/4/6 为 AES/SNOW3G/ZUC 加解密、3/5/7 为对应完整性（cipher.c:318、:337、:357、:383、:410、:436、:464、:491）。

### 16.4 关键函数与调用关系

| 分组 | 函数 | 说明 |
|---|---|---|
| 初始化 | `cipher_init`（cipher.c:171） | 设 4 个门限=1、4 个超时计数、建 4 个信号量+1 个事件组、调 `cipher_intrrupt_init` |
| 中断 | `cipher_irq_handler`（cipher.c:55）、`cipher_intrrupt_*`（cipher.c:204-281） | 只放行 THREAD_CMD0..3 与 4 个 TIMEOUT（cipher.c:216-235），可写 W1C |
| 密钥 | `cipher_set_key`（cipher.c:310）、`SetKey`（cipher.c:621） | 16B 密钥拆 4 个字写 CMD_BUF3..0；队列满时挂 NOTFULL 中断等空位 |
| 算法投递 | `cipher_aes/zuc/snow3g_crypto`、`*_integrity`（cipher.c:350-508） | 严格串行：`osalSemPend(cipherCmdSem)`→写 BUF0..3→写 CMD_TYPE→`Post` |
| 批量封装 | `CipherDecipherEEA1/2/3_HW`、`CalculateIntegirtyEIA1/2/3_HW`（cipher.c:695-1071） | 4 线程、每算法一信号量，最多 15 条命令，最后一条带 `intr_flag=1` 触发中断 |
| 参数装配 | `crypto_cfg`（cipher.c:1073）、`integrity_cfg`（cipher.c:1089） | 刷/失效 D-Cache 后填 `CipherCommand` |

调用链：

- 启动期：`psSwPlatformFunc()` 在 `#if !defined(ZYNQ7S)` 内调 `cipher_init()`（src/main.c:1383-1385，与 brief §1 一致）；`init_cipher_key()` 在 `sonInitTaskEntry()` 中无条件下调用（src/main.c:749）。即 ZYNQ7S 构型不初始化 cipher（推断该构型 PL 无此 IP），ZYNQ7035/ZynqMP 才用。
- 收方向：`mac_rlc_um_rx`（module/mac/src/mac_rlc_um_rx.c:391-399）、`mac_rlc_am_rx`（:2716）在 `cipherMode != 0` 时把重装好的 SDU 交给 `addNewSduDataToDecrySduPendingList`，txMacData 任务 `cipher_decry_sdu_data_hdl`（module/mac/src/tx_mac_data_task.c:843）里用本节点密钥 `SetKey(AES,4,…)` + `cipher_complex_convert` 生成 count，再 `CipherDecipherEEA2_HW(&cmd,1)`（:285-299）。
- 发方向：`sdu_data_encry` 用 `encryNodeId` 取密钥、`SetKey(AES,3,…)`、`CipherDecipherEEA2_HW`（:207-226），由 `L1C_TXMACDATA_SDU_LONG/SHORT_HDL_IND` 以 32/16 条批量驱动（:842-848）。
- 控制面：`put_ctlmsg_inbuff` 的 EIA2 完整性（module/nw/src/nw_access.c:629-641）与 `rx_mac_task` 的校验（:639-645）都被 `if(0)` 短路；`cipherMode` 默认 1（cipher.c:23），可被 AT `scfg cipherMode` 改写并读回（module/at/src/at_cmd_handlers.c:2338-2348）。

### 16.5 核心流程（一个 SDU 的 EEA2）

1. `crypto_cfg` 先 `hal_DCacheFlushRange(明文)`、`hal_DCacheInvalidateRange(密文)`（cipher.c:1075-1076），保证硬件看到一致内存；
2. `SetKey` 把 16B 密钥写入 4 个 BUF 寄存器，`cmdEnable=0/cmdType=0` 表示纯写密钥、不触发运算（:317-326）；
3. 逐条填 `CipherCommand`，线程号 0..3 由调用者按优先级挑（encry 用 0、decry 用 1，keyIndex 分别 3/4）；
4. 前 N-1 条 `intr_flag=0`，第 N 条 `intr_flag=1`，硬件完成后拉高 `THREAD_CMDx`；
5. 驱动 `osalEventFlagsGet(ThreadCmdxFinished | ThreadCmdxTimeOut, TX_OR_CLEAR)` 阻塞等待（:857-873），超时值由 `CIPHER_TIMEROUT0..3` 定为 0x20000000/0x10000000（:179-182）；
6. 中断服务程序逐位 `cipher_intrrupt_clear` 后 `tx_event_flags_set` 唤醒（:142-166）。

```c
/* module/security/src/cipher.c:356-370 —— EEA2 单条投递 */
cmd_type.bits.cmdEnable = intr_flag;   /* 1 enable, 0 disable */
cmd_type.bits.cmdType = 2;
crypto.bits.threadId = CipherCmd.threadId;
crypto.bits.textLen  = CipherCmd.plainTextDataLen;
osalSemPend(&cipherCmdSem);
SET_REG(CIPHER_CMD_BUF0, CipherCmd.plainTextData);
SET_REG(CIPHER_CMD_BUF1, CipherCmd.cipherTextData);
SET_REG(CIPHER_CMD_BUF2, CipherCmd.count);
SET_REG(CIPHER_CMD_BUF3, crypto.val);
SET_REG(CIPHER_CMD_TYPE, cmd_type.val);
osalSemPost(&cipherCmdSem);
```

### 16.6 关键全局变量与宏开关

| 名称 | 位置 | 作用 |
|---|---|---|
| `cipherMode` | cipher.c:23，cipher.h:10 | 0 关闭、1 点到点、2 端到端 |
| `cipherCmdSem`/`threadCmdSemAES/ZUC/SNOW` | cipher.c:19-22 | 命令口互斥 + 每算法串行化 |
| `cipherEventFlag` | cipher.c:47 | 完成/超时/NOTFULL 事件组 |
| `CIPHER_HW_ACCELER_BASE` | cipher_reg.h:7 | 0x90600000，Key0..9 各 4 个 DW |
| `CIPHER_INTR_ID` | cipher_reg.h:82 | GIC 中断号 142 |
| `CIPHER_DEBUG` | module/mac/inc/mac_common.h:59 | =1 才编译 TX 加密与 RX 解密入队 |
| `WIN32` | cipher.c:25 | 整个驱动体被裁掉，仅保留 `cipherMode` |
| `ZYNQ7S` | src/main.c:1383 | 跳过 `cipher_init` |

### 16.7 对外接口

- 向上：`cipher_init/SetKey/crypto_cfg/integrity_cfg/CipherDecipherEEA*_HW/CalculateIntegirtyEIA*_HW`（cipher.h:228-262）；MAC 的 `cipher_encry_sdu_data_hdl/cipher_decry_sdu_data_hdl` 再包一层（tx_mac_data_task.h）。
- 向下：`GET_REG/SET_REG` 直写 0x90600000 段（sys_types.h:72-82），`OSALIsrCreate/Enable` 注册 142 号中断，`osalSem*`/`osalEventFlags*` 做同步。
- 横向：MAC 提供 `cipher_generate_base`（mac_common.c:411）与 `cipher_complex_convert`（:444，含 32 项 `cipher_node_base_map` 与多组 nibble 映射表）把 (srcId,dstId,cipherInfo) 变成 32bit count；`cipherInfo` 由发送端 `rand() & 0xFF` 生成（tx_mac_data_task.c:683）。
- AT：`at+scfg` 的 `cipherMode` 读写（at_cmd_handlers.c:2338-2348），注释明说“todo，写 EEPROM 并复位”，说明当前掉电不保存。

### 16.8 阅读要点与代码陷阱

1. **密钥不来自 OTP/efuse**：`init_cipher_key` 用节点号做 6 段移位拼成 LFSR 种子（cipher_key.c:52），PRBS31 出 16 字节后与常量 `cipherKeyMask` 按位或（:43）。全工程 grep `efuse/OTP` 只命中 L1 的开环功控宏，**未见任何安全存储读取**。任何人知道 nodeId 即可复算密钥，且 `integirtyKey`、`integirtyCount=0x12345678` 直接硬编码（:17-18）。
2. **`get_cipher_key(nodeId)` 用 `nodeId-1` 索引**（cipher_key.c:59），nodeId=0 时越界读 `chpherKey[-1][16]`，属于未校验入参。
3. **方向不对称，疑似未接线**：`addNewSduDataToEncrySduPendingList`（tx_mac_data_task.c:637）在全工程只有定义与声明、没有调用点，发送加密队列始终为空；而接收侧只要 `cipherMode != 0` 就入队解密。若属实，实际链路是“发明文、收端却解密”，联调时必须实测确认（也可能是本仓库未包含的 RLC TX 代码在喂队列）。
4. **`cipherMode` 判断缺失**：`sdu_data_encry` 只受 `CIPHER_DEBUG` 控制，不看 `cipherMode`（:207-226）；`cipherMode==0` 时接收直接送 app（mac_rlc_um_rx.c:398-414），一旦 TX 路径恢复就会明文/密文错配。
5. **完整性是死代码**：nw_access.c:631 与 rx_mac_task.c:639 均为 `if(0){…}`，EIA2 永不执行，重放/篡改无防护；`integirtyResult` 长度也未参与判据。
6. **先查空位后加锁**：`CalculateIntegirtyEIA2_HW` 在 `osalSemPend` 之前读 `freeentry`（:757-758），存在竞态；同类竞态在 EEA1/EEA3 中不存在（先 pend）。
7. **性能**：硬件 4 线程，每次提交 ≤15 条（:816、:890、:1019 直接 `return 0`），MAC 侧每批最多 32 个 SDU，但每个 SDU 都重复 `SetKey`+提交+等中断，密钥寄存器被反复重写，是明显可优化点（同密钥批量提交本可省掉 3/4 的寄存器访问）。

## 17. 仿真与单机调试（module/simu）

### 17.1 用途与定位

这不是信道级/多节点仿真器，而是一套 **PC（WIN32）侧的协议栈测试台**：用文本用例脚本驱动真实 PS 任务，用消息探针观察任务间消息，用寄存器桩替换 DSP/PHY。它不产生空口波形、不实例化第二个节点；所谓“对端”靠用例直接注入消息、改 `topo/father_map` 伪造（simu_common.c:1924-1950）。

三类替身：

| 替身 | 实现 | 替换对象 |
|---|---|---|
| 消息探针 | `simuMsgQ` + `simu_sendMsgToSimuTask`（psinterface.c:65-79、:104-107） | 任务间消息总线（只镜像，不改变投递） |
| DSP/PHY 桩 | `g_rxindbuffer`/`g_test_dsp_rx_reg2`（l1drv.c:24-30、:98-105）+ 7 个 `test_add_dsp_rxind_*` | FPGA 的 RX_IND 中断与 DMA 缓冲 |
| 任务级替换 | `test_switch` → `NW_TEST_TASK_ID` | NW 发往 L1C 的消息改投 nwtest 任务，绕开真实 PHY |

### 17.2 文件清单

| 文件 | 行数 | 内容 |
|---|---|---|
| `module/simu/inc/simu_common.h` | 291 | 7 种命令的联合体、任务/常量表、对外接口 |
| `module/simu/src/simu_common.c` | 4609 | 用例解析、命令执行、消息收发、PHY 桩、日志 |

关联文件：`src/main.c`（建 `simuMsgQ`、建 simu 任务、1ms 定时器）、`module/l1c/src/psinterface.c`（钩子）、`module/l1c/src/l1drv.c`（寄存器桩）、工程根 `case/`（`useCase_list.run`、`*.case`、`log/`）。

### 17.3 关键数据结构

| 结构 | 关键字段 | 用途 |
|---|---|---|
| `tSimuCmdParaInfo`（simu_common.h:95-118） | `cmdType、length、pdata、aBitSize/aOffsize、memoryType/pMemory` + 6 种命令联合体 | 一条用例命令 |
| `ACTION_CMD_TYPE_E`（:120-131） | `Const-init/Send-msg/Receive-msg/Const-match/Call-Sub-Proc/Call-func/Task-cmd` | 7 种动作 |
| `tSimuSendMsg`（:42-49） | `srcId/destId/msgId/memoryType/pMemory` | 注入消息 |
| `tSimuReveiveMsg`（:73-83） | `msgCnt、seqNum、msgId、failContinue、waitTime` | 期望消息 |
| `tSimuTaskInfo`（:175-185） | `thread_ptr、entry_function、taskId、stack、priority、taskStatus` | 任务暂停/恢复/删除/重建 |
| `simu_const_info_t`（:190-197） | 512 个 `名称/地址/长度` | 全局变量快照比对 |

### 17.4 关键函数与调用关系

| 分组 | 函数 | 说明 |
|---|---|---|
| 入口 | `SimuTaskEntry`（simu_common.c:4299） | 用例总循环 |
| 装载 | `simu_loadTaskIdInfo`（:1660）、`simu_loadMsgIdInfo`（:1786） | 直接解析 `ps_sw_config.h`、`psinterface.h` 的枚举，任务名/消息名→ID |
| 解析 | `simu_parsCaseCfgFile`（:1347）、`pras_CmdStr`（:541）、`pars_cmdPara`（:570）、`pars_CmdBody`（:923） | 逐行关键字状态机 |
| 执行 | `simu_doCase`（:3854）按 `cmdType` 分派到 `simu_constInitProc`（:1908）、`simu_sendMsgProc`（:3515）、`simu_receiveMsgProc`（:3541）、`simu_constMatchProc`（:3688）、`simu_callFuncProc`（:2337）、`simu_TaskCmdProc`（:3274） | 一条命令一个处理函数 |
| 探针 | `simu_sendMsgToSimuTask`（:3445） | 所有 `ps_SendMsg` 的副本入 `simuMsgQ` |
| PHY 桩 | `test_add_dsp_rxind_startconfirm/rf_config_status/nodesinfo/nodesync/sfn_sf_report/meas_report/ta_report`（:2061-2336） | 按 L1 API 结构体拼 RX_IND 写进 `g_rxindbuffer`，累加长度到 `g_test_dsp_rx_reg2` |

### 17.5 核心流程（`SimuTaskEntry` 的“消息循环”）

严格说它不是常驻消息泵，而是**用例驱动的主循环 + 按需阻塞收消息**：

1. `simu_constInfo_Init()` 清空常量表；
2. 从 `../../include/ps_sw_config.h` 与 `../../module/l1c/inc/psinterface.h` 装载任务/消息 ID 映射（:4317-4327）；任一失败直接 return；
3. `parsCasePara()` 读 `useCase_list.run` 的 `CasePara:` 行，得到 `failContinue/exitFlag`（:4231-4286）；
4. 打开 `useCase_list.run` 与 `useCase.result`，置 `gulSimuRunningFlag=1`、`test_switch=true`（:4366-4369）；
5. 逐个 `case:` 行执行：`set_traceLogFile`→`clearPenddingMsg`→`simu_doCase`→`releaseSimuCmdMemory`，结果写 `result` 文件（:4370-4436）；
6. `simu_doCase` 顺序执行命令数组（最多 128 条，`SIMU_CMD_MAX_SUPPORT_CNT`）：`Task-cmd` 失败即终止；`Receive-msg` 失败时按 `failContinue` 决定是否继续；`Const-match` 同理（:3872-3951）；
7. `Receive-msg` 内部才是真正的“消息循环”：按 `waitTime` 累加 tick，循环 `osalQueueReceive(&simuMsgQ, &msg, waitTicks)`，对每条消息扫期望列表，比 `msgId` 并用 `compare_CmdBody` 逐字段比 body，命中则置 `receiveSucc`，收齐或超时返回（:3554-3674）；
8. 全部用例结束：汇总 `totalCnt/runCnt/succCnt/failCnt` 写文件（:4472-4475），随后每 500 tick 空转；若 `exitFlag` 非 0，转 4 次后 `exit(failCnt)`（:4479-4499）。

### 17.6 关键全局变量与宏开关

| 名称 | 位置 | 作用 |
|---|---|---|
| `SON_SIMU_TEST_ENABLE` | simu_common.h:17-19 | 仅 `WIN32` 自动定义；控制探针与 simu 任务 |
| `WIN32`/`PC_TEST`/`PS_TEST` | main.c、各驱动 | PC 构建形态，`PC_TEST/PS_TEST` 在 `WIN32` 下自动打开 |
| `SIMU_EXAMPLE_ENABLE` | simu_common.h:21（默认注释） | 额外编 `SimuStub_TaskEntry` 假节点 |
| `SIMU_PRESS_TEST` | simu_common.c:62（注释） | 同一批用例连跑 20 轮压测 |
| `GTEST` | simu_common.c:2427/4462 | 与 gtest 框架共存时关掉 `test_switch` 收尾 |
| `test_switch` | simu_common.c:4369 | NW→L1C 消息改投 `NW_TEST_TASK_ID`（nw_access.c:1168、:1843） |
| `gulSimuRunningFlag` | simu_common.c:64 | 用例运行标志，控制探针是否工作 |
| `tick_expand` | src/main.c:73 | =5，把 1ms 定时器周期拉长，给 PC 侧留余量 |
| `simu_sleep_time` | simu_common.c:117 | `Call-func: sleep` 的休眠 tick |

任务/消息常量：`SIMU_TEST_ID=13`、`SIMU_STUB_ID=14`、`NW_TEST_TASK_ID=12`（include/ps_sw_config.h:88-90）；simu 任务优先级 29（src/main.c:1096），比 print（28）还低。

### 17.7 对外接口

- 对用例：`Cmd:` / `CmdPara:` / `Body: N` / `<CmdEnd>` 四段式；Body 每行 `名字,type:u8|u8_bit|u16|u16_bit|u32|u32_bit|s8|hexStream,bitSize:N,offSize:M,value:V`（simu_common.h:237-252 有完整示例）。
- 对协议栈：`simu_sendMsgProc` 把 `srcId` 强改为 `SIMU_TEST_ID` 后调 `ps_SendMsg`（:3523-3524）；`simu_sendMsgToSimuTask` 只过滤 `srcId==SIMU_TEST_ID` 的自身消息（:3454）；`GLOBAL_VAR_ADDRESS(name)` 宏注册待比对全局变量（simu_common.h:285）。
- 对硬件：`l1drv_read_dsp_rx_reg2` 在 `PC_TEST` 下返回 `g_test_dsp_rx_reg2`（l1drv.c:98-105），`l1drv_buffer_init` 把 DMA 缓冲换成 `g_rxindbuffer/g_apibuffer`（:65-86）。

### 17.8 单机联调操作步骤与陷阱

**操作步骤**

1. 用 VS 打开 `project/ps.sln`，选 `Debug|Win32`（`OutDir=.\Debug`，project/ps/ps.vcxproj:45）。`WIN32` 下自动带 `PC_TEST/PS_TEST`，`main()` 走 `ps_task_init()` 而不做 `fpga_intr_init/Dma_Init/cipher_init`（src/main.c:1372-1373、:1383-1385）。
2. **把调试工作目录设为 `$(ProjectDir)`（即 `project\ps`）**。代码里写死 `../../case/…`、`../../include/ps_sw_config.h`、`../../module/l1c/inc/psinterface.h`（simu_common.c:4317-4333），从 `project\ps` 出发 `../..` 正好是工程根。
3. 在 `case/useCase_list.run` 里加一行 `N.case:your.case`（首行 `CasePara: failContinue,exitFlag`）；用例文件按 `Cmd/CmdPara/Body/<CmdEnd>` 书写，任务名、消息名可直接写宏名，运行时从两个头文件解析。
4. 造“空口收到的东西”：`Cmd:Call-func` + `CmdPara: dsp_start | rf_config_done | node_info_get | sfn_rxind_sync | meas_report`。这些函数把 L1 RX_IND 写进 `g_rxindbuffer` 并把长度累加到 `g_test_dsp_rx_reg2`（simu_common.c:2083），l1c 任务在 1ms 定时器（src/main.c:465-495，`tick_expand=5`）驱动下当作真中断消费。
5. 不想让 NW 的 L1C 消息进真实 PHY：靠 `SimuTaskEntry` 自动置 `test_switch=true`，或用例里 `Const-init: test_switch` 显式写；NW 侧 5 处发往 L1C 的消息会改投 `NW_TEST_TASK_ID`（nw_access.c:1168、1843 等）。
6. F5 运行；看 `case/useCase.result` 的 `beginTick/endTick/result`，以及 `case/log/<case名><时间>_succ.log|_fail.log`（simu_common.c:4128-4183）。CI 可用进程退出码（=failCnt）。

**陷阱**

- `SIMU_TEST_ENABLE` 只在 `WIN32` 生效，非 PC 构建里 `simuMsgQ`、simu 任务都不存在，`ps_SendMsg` 的钩子也不编译。
- simu 任务依赖 `psSwPlatformFunc` 先建好 `simuMsgQ`（src/main.c:1329-1331），再在 `ps_task_init` 创建任务（:1094-1097），顺序颠倒会拿空队列。
- **PC 上不加密**：`cipher.c` 整体被 `#ifndef WIN32` 掏空、`cipher_init` 不调用、`sdu_data_encry/decry` 也被 `#ifndef WIN32` 裁掉，仿真全程明文，不能用它验证安全功能。
- 用例解析是逐行关键字状态机：`//` 注释位置会影响 `Cmd:`/`CmdPara:`/`Body:` 的识别（simu_common.c:1395-1401），`<CmdEnd>` 必须独占一行且不被注释提前截断。
- `Receive-msg` 的 `msgCnt/seqNum` 必须自洽，否则 `simu_receiveMsgProc` 直接返回 -1（:3560-3564）；`waitTime` 以 tick 计，过小会误判超时。
- 探针会把每条 `ps_SendMsg` 复制进 `simuMsgQ`（队列深度 `MSG_Q_SIZE=512`），长用例或高流量场景容易塞满并丢消息，表现为偶发 receive 失败。
- `Task-cmd` 的挂起/删除状态跨用例保留（`gastSimuTaskInfo`），停掉的任务必须在同一用例里恢复，否则后续用例全部超时。
- `exitFlag=1` 时进程在用例结束后约 4×500 tick 才 `exit`，脚本里要留足等待时间。


---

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
