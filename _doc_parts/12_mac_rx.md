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
