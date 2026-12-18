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
