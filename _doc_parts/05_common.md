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
