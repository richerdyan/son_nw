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
