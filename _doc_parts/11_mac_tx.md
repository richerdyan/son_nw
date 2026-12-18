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
