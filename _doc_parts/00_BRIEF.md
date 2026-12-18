# 写作规范与已确认的骨架事实（所有子任务共用）

## 0. 任务背景

被分析工程：`D:\SON\SON_Work\Golden\ps_clear_golden_1211\module`
（下文用 `module/` 指代；该工程是无线自组网/宽带 mesh 电台的 PS 侧（ARM Cortex-R5）协议栈软件）

**注意：该目录下源文件是 GBK 编码，直接用 read 工具会失败。**
已生成一份 UTF-8 副本，务必只读这份：

```
D:\SON\SON_Work\d2drv1_eb\d2drv1_dengyiyun-eb\module\_ps_golden_src\<模块>\...
```

外部上下文文件（UTF-8 已转换）在：
```
D:\SON\SON_Work\d2drv1_eb\d2drv1_dengyiyun-eb\module\_ps_golden_src\_ext\
    main.c  board_setup.c  ps_sw_config.h  os_porting.h  msg.h  data_type_def.h  rbuf.h  ps_time_consuming.h
```

**文档里引用路径时，一律写原始工程路径**，例如 `module/nw/src/nw_access.c:120`，
不要写 `_ps_golden_src` 副本路径。

## 1. 已确认的骨架事实（可直接引用，不必重复考证）

- 芯片平台：Xilinx Zynq / ZynqMP（Cortex-R5，`son_ps.prj` 中 `cpu="standalone_psu_cortexr5_0"`），
  可执行工程名 `son_ps`，Xilinx SDK 工程；PL 侧为自研 LTE-like PHY（FPGA）。
- 三种构建形态由宏区分：`WIN32`（Windows 仿真 `simu`）、`ZYNQ7S`、`ZYNQ7035`（ZynqMP）；
  宏 `PC_TEST`/`PS_TEST` 在 `WIN32` 下自动打开。
- 软件版本宏：`module/common/inc/version.h` → `SW_PLATFORM_VERSION "3475.2025-11-14"`。
- OS 抽象层：`platform/osal`（target=ThreadX），代码里用 `TX_*` 结构体、
  `osalTaskCreate/osalQueueCreate/osalSemCreate/osalBlockPoolCreate/osalByteGet` 等封装。
- 任务模型（`include/ps_sw_config.h`，优先级数值越小越高，0 留给 timer）：

  | 任务 | 宏/ID | 优先级 | 栈 |
  |---|---|---|---|
  | l1c Task | L1C_TASK_ID=1 | 2 | 20480 |
  | l1cRx Task | L1CRX_TASK_ID=2 | 3 | 20480 |
  | txMac Task | MAC_TX_TASK_ID=3 | 4 | 4096 |
  | rxMac Task | MAC_RX_TASK_ID=4 | 6 | 20480+10240 |
  | nw Task | NW_TASK_ID=5 | 8 | 4096 |
  | topoAndRoute | TOPO_ROUTE_TASK_ID=6 | 10 | 0（已注释，合入 nw） |
  | txMacData Task | MAC_TX_DATA_TASK_ID=16 | 12 | 20480+10240 |
  | AT Cmd | AT_CMD_TASK_ID | 15 | 6144 |
  | app Task | APP_TASK_ID=7 | 16 | 10240 |
  | print Task | PRINT_TASK_ID=8 | 28 | 4096 |

- 启动链（`_ext/main.c`）：
  `main()` → `psSwPlatformFunc(first_unused_memory)`（建队列/信号量/事件/块池/字节池，非 WIN32 下
  `at_PktQueueInit()`、`fpga_intr_init()`、`usb_deviceDevDriverInit()`、`cipher_init()`、`MX_FileX_Init()`）
  → `ps_task_init()`（`osalTaskCreate` 各任务 + `at_commandInit()` + `net_init()` + 看门狗）
  → `idle_taskEntry` / `sonInitTaskEntry`（`son_autoStart`）。
- 消息驱动：每任务一个 `OSAL_QUEUE`（`txMacQ/l1cQ/rxMacQ/nwQ/appQ/printQ/atCmdMsgQ`），
  消息头 `msg_head_struct_t`，队列深度 `MSG_Q_SIZE=512`。
- 缓冲池（`block_pool_t`）：`SDU_BLOCK/LOG_BLOCK/MSG_BLOCK/NW_SDU_BLOCK/RXMAC_RLC_BLOCK`，
  SDU 1536B、NW SDU 4800/2400/1200/600B，`MULTI_SIZE_BLOCK` 宏决定是否多尺寸分级。
- 日志：`pl_log.h` 的 `plLog(level, ...)` + `common/src/pl_log.c`；`trace.h`/`Trace_Msg.c` 为另一套
  带模块号的 trace/格式化日志；`dbg` 里还有 print task、SD 卡日志、异常/Backtrace。

## 2. 每个模块章节必须使用的小节模板

严格用下面的一级/二级标题结构（`##` 为该模块章标题，`###` 为固定小节）：

```markdown
## <N>. <模块中文名>（module/<目录>）

### <N>.1 职责与定位
### <N>.2 文件清单
### <N>.3 关键数据结构
### <N>.4 关键函数与调用关系
### <N>.5 核心流程
### <N>.6 关键全局变量与宏开关
### <N>.7 对外接口（向上/向下/横向）
### <N>.8 阅读要点与代码陷阱
```

## 3. 写作要求

1. **中文写作**，术语保留英文原词（如 superframe、SDU、RLC AM、beacon）。
2. **必须给出证据**：每条结论后用 `module/<path>.c:123` 形式标注行号（行号以 UTF-8 副本为准，
   与原始文件行号一致）。
3. **不要臆测**：不确定的地方写「代码中未找到明确实现，疑似 X」并说明依据。
4. 表格化优先：文件清单、结构体字段、函数分组、状态/消息类型、宏开关都用表格。
5. 结构体只列关键字段（≤12 个），并说明用途，不要整段贴代码；
   必须有选择地贴**极短**（≤15 行）的关键代码片段，用 ```c 围栏，并注明出处行号。
6. 篇幅：见各子任务说明里的目标字数。宁可信息密度高，不要空话。
7. 输出方式：**用 write 工具把该章节写入指定文件**，然后回复一句话确认（不要回贴全文）。

## 4. 建议的阅读方法（省 token）

- 先 `glob` 列目录，再读 `inc/*.h`（结构体/接口在此），最后按需读 `src/*.c` 的关键函数。
- 对超大文件（>3000 行）先看文件头注释、`#define` 区、函数定义列表：
  可用 pwsh `Select-String -Path <file> -Pattern '^[A-Za-z_].*\)\s*$'` 快速列函数。
- 需要看某函数实现时，用 read 的 `offset`/`limit` 精读，不要整文件读。
