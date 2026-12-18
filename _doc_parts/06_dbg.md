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
