# module/nw 代码审查报告

> 审查对象：`d:\SON\SON_Work\ps_d2d_rv1\module\nw`（src 16 个 .c 文件，约 1.7 万行）
> 审查方式：5 组并行人工级审查，所有条目均在代码中确认，不含猜测项
> 严重程度约定：**高** = 内存破坏/任务挂死/协议功能失效；**中** = 并发竞态/健壮性/边界缺陷；**低** = 可维护性/性能/死代码

---

## 一、nw_task.c / nw_access.c（任务分发与入网状态机）

### 高

**A1. `nw_task.c:480-483` — dstId 不匹配的消息内存泄漏**
`msg.dstId != taskInPara` 时只打印错误日志，`msg.msgBody` 未释放（正常路径在 460-477 释放）。
建议：else 分支补 `osalBlockPutApi(msg.msgBody, ...)`。

**A2. `nw_access.c:195-203` `get_father_id` — 信号量判断写反**
`osalSemPend` 成功返回 `TX_SUCCESS(0)`，`if (osalSemPend(&topo_sem))` 为真意味着失败 → 函数永远返回 `UNASSIGNED_NODE_ID(0)`；201 行 `osalSemPost` 无条件执行造成计数失衡。nodeId 为 0 时 `fatherNodeId[-1]` 越界读。
建议：改 `if (TX_SUCCESS == osalSemPend(...))`，post 放入同一 if，并防护 nodeId==0。（`static_routing.c:444` 注释块内有同样写法。）

**A3. `nw_access.c:344-345, 361, 365-371` `nw_join_nw_request_recv_hdl` — temp_id 无校验越界写**
`temp_id` 是 6 bit 位域（可达 63），直接用作 `sfSchdlPtr[temp_id-1]`、`cached_join_cnf[temp_id-1]` 下标；`1L << (temp_id-1)` 在 temp_id>32 时移位 UB。
建议：入口校验 `temp_id >= 1 && temp_id <= MAX_NODE_NUM`，并用消息长度字段校验后再解析。

**A4. `nw_access.c:501-531` `nw_join_nw_conf_recv_hdl`（ANTI_INTERFERE）— node_num 无校验越界读**
`node_num` 是 u8（可达 255），`acc_info` 是柔性数组，循环未与消息实际长度比对。
建议：用消息长度计算实际条目数，取 `min(node_num, 实际条目数)` 且上限 `MAX_NODES_IN_SON`。

**A5. `nw_access.c:1466-1474, 2180-2187, 2543-2564` — 循环 off-by-one + 移位 UB + 越界**
`for (i = 0; i <= MAX_NODE_NUM; i++)` 与 `i <= max_node_cnt` 都迭代到 i=32：`id_lst >> 32` 是 UB（ARM 移位量取模 32），bit0 置位时会执行 `get_1_hop_neighbour_infos(33)`、`memset(&dataSfDemand[32])` 等越界写。
建议：统一改为 `i < MAX_NODE_NUM` / `i < max_node_cnt`。

**A6. `nw_access.c:679, 709-719, 737` `create_send_msg3`（非 ANTI）— 分配长度与写入长度不符**
分配不含 `meas` 柔性数组空间，却写入最多 32×5=160 字节；发送长度按 `sizeof(meas_item_t)`(4B) 计、写入步长按 `sizeof(node_meas_t)`(5B)，对端按错误长度解析。
建议：分配与发送长度统一为 `CTRL_MSG_SIZE(...) + num*sizeof(node_meas_t)`。

**A7. `nw_access.c:2299-2358` `pack_join_cnf_msg` — node_num 计数不一致**
`node_num` 在拷贝循环之前赋值，循环内对重传耗尽节点 `node_num--` 跳过拷贝，发出的消息 node_num 仍是旧值，尾部为垃圾内存；`nw_access.c:370-372` 同一节点重发 join request 时 node_map 位已置位仍 `node_num++`。
建议：循环结束后按实际拷贝数重赋 `conf_msg->node_num`；写 cached_join_cnf 前先查位图。

### 中

**A8. `nw_access.c:608-616` `put_ctlmsg_inbuff` — 信号量 post 无配对**
post 在 `if (TX_SUCCESS == pend)` 之外，pend 失败也 post，计数只增不减，长期运行后 tx_mac_buff_sem 失去互斥作用。

**A9. `nw_access.c:1665-1666, 2507-2508` — "盲 post" 复位信号量**
`nw_init`/`nw_rlf_clear` 无条件 post `tx_mac_buff_sem`/`topo_sem`，若 TX_MAC 正持有信号量，post 使计数变 2，两任务可同时进临界区。

**A10. `nw_access.c:1316-1320` `nw_research_beacon` — father 为 0 时移位 UB**
未入网时 father 为 0，`1 << (father-1)` = `1 << -1` UB；local==0 时 `fatherNodeId[-1]` 越界。建议加 `father == UNASSIGNED_NODE_ID` 提前返回。

**A11. `nw_access.c:2139-2151` `FLASH_MIRROR_DATA_UPDATE` — 边界检查不完整**
应为 `dest >= base`；未校验 `dest+len` 越界，memcpy 可部分写出镜像区。

**A12. `nw_access.c:1212-1232` `get_bea_mon_dura` — 空链表返回 UINT32_MAX**
分配失败等空表场景返回 UINT32_MAX，调用方以此调度定时器 → 信标监控失效。建议空表返回 0 或默认值并特判。

**A13. `nw_access.c:1438-1442` `nw_check_beacon_lst` — status==false 节点泄漏**
`*nodes_online==false` 时直接 `bea_lst = NULL`，链上节点未释放。

**A14. `nw_access.c:985-1054` `nw_node_search_expire` — 重试上限不可达**
`search_count++ < 10` 内部未入网时计数永远清零，`SoftwareReset()` 只在"曾入网后丢网"才能触达，与"搜网 10 次失败复位"意图不符；魔数 10 应命名。

**A15. `nw_access.c:2256-2282` `get_ps_status` / 全局 `nw_st` — 跨任务访问无保护**
被 main.c 其他任务调用，读 `nw_st`、topo connectMap 无同步，缺 volatile/内存屏障。

### 低

- **A16** 热点日志：`nw_access.c:1845`(TRC)、`:1908`(INF) 在 done_for_currsf 中每子帧打印（约 2000 次/秒）；`nw_task.c:169-175` 每条 DEMAND/FINISH 消息打印。建议降级或节流。
- **A17** 死代码：`beacon_res_sche`(805)、`insert_bea_elem`(1196，且 1202 行 `life_cycle_abort` 漏加 `osalTimeGet()` 潜伏 bug)、`nw_random_access_respone_recv_hdl`(278，唯一调用点在 #if 0 内)、`send_empty_msg`(931)、`create_resolution_id`(133)、`test_timers_oper`、`disable_bea_mon_tmr`、`nw_link_reestablish_handler`(2610)；大段注释代码 `nw_task.c:45-61, 487-497`、`nw_access.c:210-273, 641-651`。
- **A18** `nw_access.c:763-781` `collect_nodeid_from_map`：变量 `i` 两次自增但全程未使用。
- **A19** `nw_task.c:160-164`：SIMU_EXAMPLE_ENABLE 分支 `continue` 跳过 `THREAD_STATS_EXIT`，与 ENTER 不配对。
- **A20** `nw_task.c:173-174`：`(bandDemandInfos_t*)(demandPtr0+1)->tatalDemandDataByteNum` 中 `->` 优先级高于 cast，语义混乱，应为 `demandPtr0[1].tatalDemandDataByteNum`。
- **A21** `nw_task.c:130-135`：启动等待读 10 个跨任务 extern BOOL 标志（main.c 中非 volatile），建议声明 volatile。
- **A22** 杂项：`nw_access.c:137-138` 对 u8[6] 做未对齐 `*(u32*)` 写；`:1246-1262` static `expect_fn` 多节点统计互相干扰；`nw_task.c:75` 重复 extern；魔数 `:1175` `TIME_TO_TICKS(32*2*10)`、`:1259` `& 0x3ff`、`:1488` 用 `ALL_NODES_LOST+1` 当枚举值；`:2303` 参数里赋值。

---

## 二、nw_sf_scheduler.c（静态子帧调度，6251 行）

### 高

**B1. `:5027-5094, :5279-5293, :5630-5645` — 跨任务查询接口回写调度表，无锁竞态**
`nw_get_sf_schdl_infos*` 由 L1C 任务每子帧调用（`l1c_sysctrl.c:822/830/832`），名为 get 却写 `sfAssignMap`（SF_DETECT_PSS→SF_RX_BEACON 迁移）；NW 任务在 `nw_tx_rx_sf_schdl*`、`:6102`、`nw_sf_schdl_table_calc`（整表 memset+重建）中并发写同一张表。本文件全程无 `topo_sem`。
建议：查询接口改纯读（迁移收敛到 NW 任务），或对 sfAssignMap 读写统一加锁。

**B2. `:4992, :5250, :5612` — `connectMap[myNodeId-1]` 在 nodeId==0 时越界读**
函数在接入完成前就会被 L1C 每子帧调用，`get_own_node_id()` 返回 0 时读 `connectMap[-1]`。
建议：入口判 `myNodeId == 0` 直接返回 `SF_NO_ACTION`。

**B3. 空口 beacon 的 `maxNodeNum` 未校验 → `sfNums[-1]` 越界写（与 beacon.c 联动）**
`beacon.c:422/870` 直接赋值 `max_node_cnt` 并调 `nw_sf_schdl_table_calc`；通用 Mesh 路径 `:3626-3693` 对非法值只打日志继续走，`data_sf_stat()`(`:137`) 执行 `sfNums[-1]++` 共 320 次越界写，查询路径 `1L<<(nodeId-1)` 移位 UB。
建议：beacon 处校验 `2 <= maxNodeNum <= 32`，非法丢弃不重建表；calc 的 else 分支 return。

**B4. `:6108-6117` `nw_data_tx_finish_hdl` — 消息字段零校验即作数组下标**
`demandPtr[nodeId-1]`、`sfSchdlPtr[rfIdx][sfIdx]` 未校验范围，MAC 状态异常时越界写 BSS。同类：`:6204` `nw_harq_pdu_retx_finish_hdl`（调用点当前被注释，启用前必须补校验）。

### 中

**B5. `:313-424` `nw_calc_alloc_tx_sf_num` — 不清零 `allocSfNum`，重初始化累计错误**
对比 `:434` 的 `_with_interfer` 版有 memset。`nw_sf_schdl_table_calc` 会被多次调用，通用 Mesh 路径每次重复累计 → allocSfNum 虚高。

**B6. `nw_sf_schdl_init_flag` 在 D2D/STAR/MESH_D2D 路径永不置 1**
仅 `:3706` 设置；三个提前 return 分支不置位 → `nw_tx_rx_sf_schdl`(`:4421`) 每次调用重算 `nw_calc_byte_num_in_2sf_base_mcs()`（29×3 次 getMaxTbsize）。

**B7. `:194-201` `upd_sf_stat_anti` — intv 逻辑疑似错误 + measP 可为 0 除零**
`numOfDectPerSupFrm==1`（半帧率）应右移 1 位却走 off[2] 不移位，统计偏差一倍；`:170` `measP = 1<<idxOfIntfAdj`（u8）截断为 0 → `:209` 除零。同隐患 `:824/:5616` 的 `measPeriod` → `:826` `% 0`。

**B8. `:736` `is_mea_sf` — surSf==0 时 `% 0` 崩溃（RAND_M_SF_ALLOC）**
surSf 全局初值 0，首次建表前 L1C 查询路径可触发。建议入口 `if (surSf == 0) return 0;`。

**B9. `ctrlDataTxByte`/`ctrlDataClear` 跨任务读写竞争**
L1C 写 ctrlDataClear（`:5383/:5738`），NW 清/增减 ctrlDataTxByte（`:4440/:6091-6097`），无保护。

### 低

- **B10** `:3837` 恒真冗余条件 `(myNodeId == 0) || (myNodeId != 1)`。
- **B11** `data_sf_stat` 统计下溢（`:143/147/154` u32 直接减，回绕成巨大值，仅影响日志）。
- **B12** 死代码：`reTxSfNum` 计算后未使用（`:3994/:4576`）；`sf1Cnt_noAnti[1]` 未用。
- **B13** `:3753/:6169` 指针先算后校验（`demandPtr = demandPtr0 + (nodeId-1)` 在校验之前）。
- **B14** 热点日志过重：`:5431` INF、`:5228/5605/6037` TRC 每子帧打印；`:761` 配置错误时每子帧刷 ERR。
- **B15** 可维护性：`nw_sf_schdl_table_calc`（约 1280 行）；`nw_tx_rx_sf_schdl` 与 `_with_interfer` 约 600 行近整体复制；`switch(gapType)` 同款映射 6 处（应抽 `get_sf_type_by_gap()`）；PEAK_TEST_MODE 逐字复制 120 行×3；`nw_assigned_interfer_meas_sf`（约 250 行手写查表可压到 30 行）；魔数 320/32/10；`0xff`/`0x3f`/0 三种"无效"记号混用。

---

## 三、nw_sf_scheduler_dyn.c（动态按需调度，2733 行，当前工程主用）

### 高

**C1. `:2305-2365` `nw_set_schdl_table` — 空口 SDU 零校验，多处越界写**
不用 `stMacRxhdr.dataLen` 校验；`alloc_sf[sfSchdlTab[rfi][sfi].nodeId - 1]++` 中 alloc_sf 仅 [24]，nodeId 来自空口（0 → 写 [-1] 栈损坏）；位图可覆盖固定时隙（信标 SF0/SF1）配置。
建议：校验 dataLen 与 popcount 匹配；nodeId 范围检查；跳过 isFxSf 时隙；alloc_sf 改 `[MAX_NODE_NUM]`。

**C2. `:2442-2457` `nw_sf_req_msg_hdl` — 消息字段不校验越界写**
`sfReq[1][tNodeId-1]`，tNodeId=0 写下标 -1；`dstNodeNum` 未对 `sfReqEle[MAX_NODE_NUM]` 上限校验。
建议：入口 `if(nodeCnt > MAX_NODE_NUM) return;`，循环内 `if(tNodeId < 2 || tNodeId > max_node_cnt) continue;`。

**C3. `:2484-2721` — 跨任务竞态：L1C 直接读写调度表无保护 + 查询函数回写**
`nw_get_sf_schdl_infos_dyn` 被 L1C 每子帧调用，`:2503/:2515` 回写 action，与 NW 任务的整表 memset（`:1734-1747`）/重写并发。
建议：查询侧加 `nodeInfosBaseSem` 或临界区；action 迁移移到 NW 任务侧，查询改纯读。

**C4. `:257` — `measPeriod` 移位截断除零**
`u8 measPeriod = 1<<idxOfIntfAdj`，idxOfIntfAdj 来自空口 beacon seg7（beacon.c:1045 无校验）或 AT（允许 0..31），≥8 时截断为 0 → `:260/268` `% 0` 硬件 fault。
建议：measPeriod 用 u32；`idxOfIntfAdj > 7` 拒绝/钳位；beacon.c:1045 同步校验。

### 中

**C5. `:1106/:2305` 非对齐 u32 访问**（基址+7 处 `|=`/读，严格对齐平台 fault）。建议改 memcpy 或调整 SDU 布局（位图在前头在后）。

**C6. `nw_scheduler_init` 与 `nw_set_fixed_sf_and_act` 对同一时隙赋的 action 不一致**（`:1593-1628` vs `:1828-1863`，SF1 一个 SF_TX_DATA 一个 SF_TX_CTRL_DATA）。需确认是否有意；否则统一。

**C7. `:2476` `nw_sf_tx_fin_msg_hdl` — ctrlSfNum 计数器下溢**
无下限检查，消息不配对时 u32 下溢。另 `nw_pre_band_conf_sdu` 连续 4 次调用不清 `sdu_buff[0]`，同一 grant 重复入队 4 次、ctrlSfNum++ 4 次，需确认是否与 tx_finish 回收配对。

**C8. `:1674-1684/:1922` `fixSfNumHalf` 在 max_node_cnt 运行时变化后过期**
max_node_cnt 可被 beacon/AT 改变（AT 无上限校验甚至 >32 → 本文件所有 `[MAX_NODE_NUM]` 数组越界），fixSfNumHalf/freeSfTotal 不更新 → 调度基数错误。

**C9. `:1420-1441` `nw_set_sf_type` 跨半帧边界探测读陈旧数据**（目前碰巧正确，隐式依赖固定时隙布局）。建议边界显式 nextFlag=1。

**C10. `:1946-1949` `nw_sf_scheduler` 提前 return 不清理 sfReq**（当前配置下不可达，潜在缺陷）。

**C11. `:1943` `remain_subframe` u8 减法下溢**（measSfCnt 可配，free < meas 时回绕）。建议 s16 或先判。

**C12. `:1261-1314` `ha_sf_check` 两分支计数不一致**（else 分支消耗空时隙却不 totSf--，大概率漏写）；`chSfCnt` 为 s8 极端可溢出，建议 s16。

### 低

- **C13** 恒真/死代码：`:2270` u8 `>=0` 恒真；`:159` 同理且 `get_half_idx` 对非法 rf 默认返回 0 掩盖错误；`:2583` `if(1)` else 不可达；约 250 行 #if 0 死代码；未用宏 GET_RF_SF/GET_SF_IND/NODE_TRUE；`freeSfTotal` 只写不读；`ctrlSfNum` 无消费者。
- **C14** 超长函数：`nw_set_meas_sf`（约 620 行，4 层 switch、魔数下标，改"配置→时隙位置表"查表法可压到几十行，**性价比最高的重构**）；`nw_scheduler_init` 与 `nw_set_fixed_sf_and_act` 固定时隙段 90% 重复（已出现 C6 漂移）。
- **C15** 魔数：`:121` `320*sizeof(sf_schdl_t)` 应为 `sizeof(sfAssignMap)`；`:2168` 字面量 23；`:2471/:2513` 字面量 1 应为 CENTER_NODE_ID；`:2426` 日志参数 tot/sfcnt 写反；`:2200` .c 内 extern `put_ctlmsg_inbuff` 应放头文件。
- **C16** 日志：`:2717` TRC 在 L1C 热点路径；`:2226-2229` 正常场景打 ERR 日志风暴；`bConfCnt` 若错过清零时机后续 grant 全被丢弃，建议接收侧按超帧号自行过期。
- **C17** `nw_c_tx_schdl` 游标跨时隙保留，优先级偏序下可能跳过空闲时隙（分配率损失，非死循环），可复查收尾逻辑。

---

## 四、beacon.c / nw_network_timing.c / nw_network_timing_util.c

### 高

**D1. `beacon.c:419-424, 867-871` — max_node_cnt 被对端 beacon 无上限改写 → 数组越界**
`maxNodeNum` 是 6 bit 字段（可达 63），本地数组按 32 定义；后续 `:509/:562` 循环、`:187` `memcpy(octetPtr, ..., max_node_cnt<<1)` 全部越界。
建议：`if (seg0->maxNodeNum == 0 || > MAX_NODE_NUM) return DECODE_FIELD_ERR;`。

**D2. `beacon.c:326-743, 755-1068` — 接收解析全程不做长度校验，length 形参形同虚设**
sdu 指针按报文字段推进，截断/畸形报文越界读并把垃圾写入全局拓扑。
建议：维护剩余长度，每消费字段前校验。

**D3. `beacon.c:776-796` — NULL 检查之前先解引用（ANTI 分支）**
776 行先读 `body->stMacRxhdr.srcID`，796 行才判 NULL。建议 NULL/类型检查移到函数开头。

**D4. `nw_network_timing_util.c:116, 154` — `|` 误用为 `&`，成员判断恒真**
`if((nListFor1HopMap) | (1 << (nodeId-1)))` 恒非零，会对不在列表的节点改写 rxWinStart/delayN2L；nodeId==0 时 `node1Hop[-1]` 越界写。建议改 `&` 并加 isNodeIdValid 校验。

**D5. `nw_network_timing.c:119-130` — 测量上报 nodeId 未校验越界写**
nodeId==0 时 `1L<<(nodeId-1)` UB、`get_1_hop_neighbour_infos(0)` 返回 `&node1Hop[-1]`。建议入口 `if (!isNodeIdValid(nodeId)) return;`。

**D6. `beacon.c:115/1081` — beacon 生成无输出缓冲区长度限制，最坏情况超 MAX_NW_SDU_SIZE(3600)**
32 节点全在线全互连时约 4.8KB > 3600 → 堆块溢出写。建议 generate 加 bufSize 形参逐次检查，或按 max_node_cnt 算上界并钳制。

### 中

- **D7** `nw_network_timing_util.c:318/:372` — `nextRadioFrameAdj` 自增后未 `% 32`，超过 31 后 `isNwSysClkAdjFrame()` 永假，系统时钟调整永不触发。
- **D8** `nw_network_timing_util.c:264-265/274-276/410/418` — 把 `MAX_NODE_NUM` 当"每超帧帧数"用（靠 32==32 巧合正确），应改 `MAX_FRAME_NUM`。
- **D9** `beacon.c:192/274-275/506/950/983/993-994/1060/1177/1190-1191` — 报文缓冲区强转 u32/u16 读写：未对齐访问 + 与 snr 手工小端拼接端序不一致。建议统一 memcpy 并明确线上字节序。
- **D10** 并发保护形同虚设：`beacon.c:134/1105` mutex 被注释；`nw_network_timing.c` 的 `WR_PROTECT` 未定义（所有 nodeInfosBaseSem 调用被编译剔除），而 `nw_task.c:488` 仍在操作同一信号量。建议统一启用或明确"仅 NW 任务写"契约后删除死代码。
- **D11** `nw_network_timing.c:218` — fatherId==0 时 `node1Hop[-1]` 越界读参与 TA 计算。
- **D12** `beacon.c:474/917` 用 `% 32` vs `:1287` 用 `% 256` — `nListUpgIdx` 回绕周期不一致。
- **D13** `nw_network_timing_util.c:267-270` — 除零保护被注释，应恢复。
- **D14** `nw_network_timing.c:235-237/414-419/620-625` — txTaAdj workaround 重复 3 次，且 `targetSubframe = subframe+1` 在 sf7 时为 8 越界。建议抽函数并钳制。
- **D15** `beacon.c:506` — 用本地 `max_node_cnt` 解释对端节拍数组，未同步前整段错位解析（与 D1 联动放大）。
- **D16** `nw_network_timing.c:556-563` — rxWinStart 调整被注释但仍刷新 delayN2L、置 flag、打日志，半完成状态易误导定位。

### 低

- **D17** 死代码：`check_neighbor_node_offline`（约 120 行，唯一调用点已注释，内有 `if(1)` 占位）；`#if 1` 死分支；未用变量 nodeNum；死宏 SUBFRAME_OF_SYSCLK_ADJ、DEBUG_TALOG_LEVEL*；重复 include；`nw_network_timing.c:612` 重复赋值。
- **D18** 超长/重复：`nw_beacon_receive_hdl`（约 418 行）与 `_new`（约 314 行）大段重复（supFrameRecStru 填写等完全重复）；`calcNextMomentOfSysClkAdj` 两分支各约 55 行 while 查找逐字重复。
- **D19** `nw_network_timing.c:426-427` — 测试钩子 test_switch 留在生产路径（把消息发 NW_TEST_TASK_ID），建议编译宏隔离。
- **D20** 日志滥用：`beacon.c:238/606` 循环内 ERR 级打正常路径；`:303/1231/1395` 每次 beacon 打 INF。
- **D21** 杂项：`beacon.c:1309` 用 `+` 代替 `|` 清两位（脆弱）；`beacon_len` static 被两个 generate 变体共用；`:1227` vs `:1060` Tx/Rx 命名颠倒；`:173/:462` 刻意错位 1 字节省线上空间，无静态断言保护（建议 `_Static_assert(sizeof(beacon_segment0_stru)==8)`）；`:1221` GBK 乱码注释。

---

## 五、路由 / 父节点 / 信息库 / MTC / 抗干扰

### nw_father.c —— 问题最集中的文件

**E1. `:135-139` `clock_backtrack()` 把比特位当节点 ID 用，越界读写【高】**
`back_trace_clk_rank(1 << i, ...)`、`candidates[(1<<i)-1]`：全工程约定 ID 1~32、下标 id-1，这里传位掩码。i≥6 时 `fatherNodeId[(1<<i)-1]` OOB 读，i=10 时写 `candidates[1023]`。
建议：改 `back_trace_clk_rank(i+1, ...)`、`candidates[i].nodeid = i+1`。

**E2. `:97` `back_trace_clk_rank()` 入口条件逻辑完全反了【高】**
`if ((father != check_node) || (father != prefather))` 恒真（除非 check_node==prefather），几乎总返回 false；唯一放行的情况恰是该剔除的坏情况。应为 `==`/`&&`。与 E1 叠加后选新父功能实际不可用。

**E3. `:195-203` `father_lost_update_msg_hdl()` 空口字段零校验 OOB 写【高】**
`peer_node` 6bit 可达 63，`connectMap[peer_node-1] &= ~idlist` 越界；idlist 未掩码。对比 ack 处理函数有校验，此处遗漏。

**E4. `:275` `father_lost_dispose()` 候选为 0 时越界读【高】**
255 行已处理 cand_node==0，275 行仍用 `candidates[-1]` 并把垃圾 clock_rank 发到空口。

**E5. `:312` `father_lost_update_ack_msg_hdl()` 字段写错【高】**
`candidates[peer_node-1].nodeid = lost->clock_rank` 把时钟等级写进 nodeid，导致 `waite_newfather_tmr_expire()` 用 clock_rank 当节点 ID 选父。应为 `.nodeid = peer_node`。

**E6. `:68-80/:101-114` 父链成环死循环【高】**
`while (father != CLOCK_RANK_0)` 只检自环，A↔B 双节点环（数据来自空口不可信）无限循环挂死 NW 任务。建议加迭代上限并校验 father 范围。

### mtc_route.c

**E7. `:13-14` `head[]`/`edge_count` 从不初始化/复位，MTC 首次使用即死循环【高】**
head 零初始化为 0 而 INVALID_INDEX=-1，首个 add_edge 形成自环，mtc_dijkstra 遍历永不退出；重复建图累积陈旧边直至耗尽 MAX_EDGES。当前 g_route_type=STATIC 未触发，切 MTC 即踩雷。
建议：`create_adjacent_mtc_edges_table()` 开头 `memset(head, 0xff, ...)`、`edge_count = 0`。

**E8. `:528` `mtc_select_nego_route()` 条件恒假【高】**
`if(!routeCount)` 对数组恒假（应为 `!routeCount[i]`）→ `first_select_nego_route_to_dst_node()` 永远走不到。

**E9. `:379/:388` `update_select_nego_route_to_dst_node()` 传错目的节点【高】**
i 是表项槽位循环变量，应传 dstNodeId；`:365` 检查 `routeCount[dstNodeId]` 却从不递增。

**E10. `:545-553` `set_route_entry_status()` 下标用错变量且无界【高】**
`route_counts[routeIdx]` 应为 `[dstNodeID]`；routeIdx 未校验 `< MAX_PATHS(16)`、dstNodeID 未校验 `< MAX_VERTICES`，两处可 OOB 写。

**E11. 查询接口缺边界检查【中】** `get_node_congestion_status()`/`select_need_negotiation_route_entry()` 无 `< MAX_VERTICES` 校验（655 行的 get_node_mtc_route_list 有，不一致）。

**E12. `:259` 每次重算路由全量 memset 约 100KB+ route_table【低】** 可只清 route_counts。

### nw_mtc_hdl.c

**E13. `:198-199` `nw_mtc_route_nego_resp_proc()` 条件恒真【高】**
`if(NEGOTIATION_DEFAULT_AVAILABLE != st || NEGOTIATION_AVAILABLE != st)` 恒真，应为 `&&`。后果：协商成功的路由也被作废，协商机制自我破坏。

**E14. 空口字段未校验多处 OOB【高】**
`:119/:130/:188-190` dstNodeId（u8 可达 255）直接索引；`:39-54` `nw_mtc_set_route_resp_ctxt` nodeId 未限界索引 `g_nwMtcRouteNegoResqCxt`，num 只增不减超 96 后 OOB 且 u8 回绕；`:464-466` nodeNum（u32 空口）未限界循环读越出 SDU。可用 MAC 头 dataLen 校验，目前没用。

**E15. `:473` `nw_mtc_rx_net_congestion_ind()` 参数传错【高】**
`nw_mtc_seq_is_new` 第一个参数应为 nodeId，却传了拥塞状态值 → 序号去重失效。

**E16. `:518-521` 序号重复时解析错位【高】**
`continue` 时未跳过该节点的 num 个信息体（msgLen 未前进），后续全部 head 解析错位；计数字段与剩余报文长度无交叉校验。

**E17. `:135/:528` pathBitMap 位序与节点 ID 差一【中】** bitmap 按 0 基置位而 nodeId 1 基，应为 `1u << (id-1)`；nodeId=32 时 `1<<32` UB。

**E18. `:224-232` `nw_mtc_tx_ctlmsg()` 死代码 + 长度未校验【中】** `if (status != 0)` 恒假死分支（且会泄漏 block）；memcpy 未校验 `msgLen + sizeof(ctrl_msg_t) <= MAX_SDU_SIZE`。

**E19. `mw_mtc_tx_route_nego_msg()` 响应段逻辑反了 + 栈上大数组【中】**（无调用方，预留）`:368-376` 把有待发响应的上下文全跳过；`:387-391` 内层用 `[0]` 应为 `[i]`；`:309` 栈上 `u8 msgBuff[2048]` 且无运行时边界检查。

**E20. `:91/:156` 默认返回值语义可疑【低】** 无表项命中时按"默认可用"回复，建议默认 `NEGOTIATION_UNAVAILABLE_UNKNOW`。

### static_routing.c

**E21. `:334` `record_path()` curr_node 基准混用（0 基 vs 1 基），路径被提前截断【高】**
prev[] 链 0 基，curr_node 传 1 基 ID：路径中某前驱的 0 基下标恰等于本节点 1 基 ID（即"own+1"节点在链中）时提前退出，少记一跳、hopCount/next_hop 错误。应传 `get_own_node_id() - 1`。

**E22. `:134` `dijkstra()` 拷贝长度错误【中】** `memcpy(cost[src], dist, V)` 应为 `V * sizeof(u16)`（只拷一半；cost 目前仅注释代码读，潜伏 bug）。

**E23. `create_adjacent_table()` 无锁读 topo + evalfun 空指针风险【中】** `:476-482` 旧版有 topo_sem 现行版没有；evalfun 仅在 rout_process_init 赋值，建议判空。

**E24. `find_nexthop()`/`find_route_entry()` 边界脆弱【中】** dest=0 时回绕 255 碰巧匹配 UNUSED 表项，属巧合非设计；建议入口校验并跳过无效表项。

**E25. 低**：`:36` `MAXTRIX_SIZE (MAX_NODES_IN_SON^2)` 中 `^` 是异或（宏未使用）；`record_path` 的 p/`get_path_hop` 的 while 无上限；拼写 MAXTRIX/SUPPER_STAUS/SUPPER_LEVEL。

### node_infos_base.c

**E26. `:222-233` `centra_node_init()` 对 nodeId==0 无防护【高】**
注释写"未配置则设 1"但赋值行被注释 → `role[nodeId-1]` 越界写、`1L<<(nodeId-1)` 负移位 UB。建议恢复默认赋值或校验返回。

**E27. 热点 getter 无参数校验【中】** `get_1_hop_neighbour_infos()`/`get_2_hop_neighbour_infos()`（`:139-147`）、`get_own_connectMap()`（`:300-304`）nodeId=0 越界读；同文件其他校验函数风格不一致。

**E28. 低**：`:164-179` PS_TEST 分支硬编码返回 0x0a；`:246` `MAX_NODE_NUM * 2` 应为 `sizeof(topo.heartBeatTim)`；`:406-412` setLockFreqPara u32→u8 静默截断。

### intf_dec_handle.c / intf_param_infos.c

**E29. `intf_dec_handle.c:186/:232`、`intf_param_infos.c:461` — nodeId==0 防护缺失（`nodeId < 0` 对 u8 恒假）【高】**
nodeId==0 漏过，`txIntfDecRlt[nodeId-1]` 等全部下标 -1 OOB 写（beacon/join 消息来自空口）。改 `nodeId == 0 || nodeId > MAX_NODE_NUM`。

**E30. `intf_dec_handle.c:37-52` 帧/子帧号与注释不一致【中】** `SUBFRAME_INTFDEC_BEACON_UPDATE=2` 但注释写 {31,4}，若设计是子帧 4 则交接时序错乱，需与协议设计核对。

**E31. `idxOfIntfAdj` 来自 NVM 未限幅【中】** `1 << idxOfIntfAdj` 赋 u8，≥8 截断为 0（nvInit_intfPara 未检查）。建议加载时钳制 1~7。

**E32. `intf_param_infos.c:149-183` `calcu_hop_freq_pattern()` 除零与掩码失效【高】**
chanNum 来自 NVM 未限幅，==0 时 `% valChanNum` 除零；`:154` chanMask 判断被注释 → NVM 配置的 chanMask 完全失效，与加载代码矛盾。

**E33. `intf_param_infos.c:527-538/:586-597` DYN_SF_SCHDL 下 chan 可能未赋值【中】** 帧号不在 [0,3]/[16,19] 时 pIntfDecRlt->chan 保持随机值，L1C 按垃圾信道收发。建议 else 兜底默认信道。

**E34. 重复且互相矛盾的 RB 配置【中】** `syns_params_to_nodeInfos()`(`:276-307`) 与 `node_infos_base.c:339-365` 是同一配置两份拷贝，数值矛盾（5M 时 5/20 vs 10/15；10M 时 5/45 vs 15/35），**必有一处是错的**，应收敛为一份。

**E35. 低**：`:186` WIN32 下打印 `hopFreq[4..7]` OOB 读栈；prbMask/dwellChanOrder 魔数应复用 PRBMASKSIZE 宏；`:33` gaus_rssilist[13] 未使用；`get_curTxRxFreq_for_report` 与 `calcu_numOfSubFrm_perIntfDect` chanInterval switch 重复。

### 并发一致性综合

**E36. topo_sem 形同虚设**：仅 nw_access.c 3 处使用；father_lost_update_msg_hdl（写 connectMap）、estab_router→create_adjacent_table（读 topoEle）、选父函数（读写 fatherNodeId）均未持锁，而 get_topology()/get_neighbour_list() 暴露给 L1C/MAC 跨任务读。建议明确"topo 仅 NW 任务写、跨任务只读快照"契约并文档化，或所有写路径统一持锁。

---

## 六、修复优先级路线图

| 批次 | 内容 | 条目 |
|---|---|---|
| 第 1 批（内存破坏类） | 空口消息入口字段校验（temp_id/node_num/dstNodeId/maxNodeNum/peer_node 范围 + dataLen 核对）；clock_backtrack 的 `1<<i`；msg3 分配长度；nodeId==0 防护 | A3/A4/A5/A6, B2/B3/B4, C1/C2, D1/D2/D3/D5/D6, E1/E3/E4/E26/E29 |
| 第 2 批（协议逻辑错误） | back_trace_clk_rank 条件、ack 字段写错、resp_proc 恒真、record_path 基准混用、`|`→`&`、head[] 初始化、routeCount 恒假、seq 参数传错、解析错位 | E2/E5/E13/E21, D4, E7/E8/E9/E10/E15/E16, A2/A7 |
| 第 3 批（并发与除零） | sfAssignMap/sfSchdlTab 锁策略或纯读化；信号量配对修复；1<<idxOfIntfAdj 截断、surSf/chanNum 除零、父链环上限 | B1, C3, A8/A9, D10, E36; B7/B8, C4, D7/D13, E6/E31/E32 |
| 第 4 批（重构） | nw_set_meas_sf 查表化；tx_rx_sf_schdl 双版本合并；gapType 映射抽函数；beacon 收发公共子函数；死代码清理；热点日志降级；RB 配置收敛 | B15, C14, D18, A17, B14, C16, D20, E34 |

---

## 七、核实后排除的疑点（不计入问题）

- `getMaxMcsSnr(1, 0xff/0x3f)` 不越界：`l1c_txctrl.c:1038` 有 targetNodeId 保护。
- `byteReqPtr`/`snr` 数组与 nodeNum 校验上限匹配。
- L1C 调用侧 `l1c_sysctrl.c:810-811` 对 rf/sf 已做 `&0x1f`/`%10`（但 NW 接口本身无防御，见 B2）。
- `SF_AGC_DMRS_TX` 映射为 SUBFRAME_WITHOUT_DATA，不以 dataType=0 触发越界路径。
- `decode_coexist_IE_and_conf` 中 `beacon_sent_count < 0` 合法（s8 类型），但 else 分支每帧重置为 -1 并持续 valid=1 发送的行为建议确认是否预期。
