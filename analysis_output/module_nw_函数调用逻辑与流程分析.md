# module/nw 网络层模块 — 函数调用逻辑与流程分析

> 分析对象：`d:\SON\SON_Work\ps_d2d_rv1\module\nw`（src 16 个 .c 文件 + inc 19 个头文件，约 1.7 万行 C 代码）
>
> 该模块是自组网（SON / D2D Mesh / Star）协议栈的**网络层（NW）**，负责任务消息分发、网络接入（入网状态机）、信标协议、网络定时同步（参考时钟/接收窗/TA）、子帧资源调度（静态表 + 动态按需调度）、路由计算（静态 Dijkstra / MTC 多径）、父节点管理与抗干扰决策管理。

---

## 1. 文件清单与职责总览

| 文件 | 行数 | 职责 | 编译开关 |
|---|---|---|---|
| `nw_task.c` | 504 | NW 任务主循环：初始化 + `nwQ` 消息队列分发（总入口） | - |
| `nw_access.c` | 2637 | 入网状态机（搜网/选父/MSG3/接入确认）、信标监测、每子帧心跳 `done_for_currsf`、NVM 参数加载 | - |
| `nw_network_timing.c` | 748 | 接收窗建立与更新、参考时钟同步、全局 TA 调整 | - |
| `nw_network_timing_util.c` | 465 | 1 跳邻居接收窗维护、系统时钟调整周期/时刻计算 | - |
| `beacon.c` | 1498 | 信标（NW_CONFIG_AND_MAGEMENT SDU）生成与解析、邻居离线检测 | 分 `ANTI_INTERFERE` 两套实现 |
| `nw_sf_scheduler.c` | 6251 | 静态子帧调度表计算、按区域分配收发子帧、向 L1C 提供调度信息、数据需求/HARQ 统计 | `STATIC_SF_ALLOC` |
| `nw_sf_scheduler_dyn.c` | 2733 | 动态子帧调度（中心节点按需分配 + 带宽请求/确认 SDU 交互） | `DYN_SF_SCHDL` |
| `nw_resource_grant.c` | 1414 | 资源单元授权（预分配/冲突检测/资源分配表） | `DYNAMIC_SF_ALLOC`（当前工程未启用） |
| `static_routing.c` | 557 | 静态路由：连接图→邻接矩阵→Dijkstra→路由表 | - |
| `mtc_route.c` | 745 | MTC 多径路由：最小堆多径 Dijkstra、待协商路径选择、拥塞节点标记 | - |
| `nw_father.c` | 348 | 父节点丢失修复：时钟链回溯选新父、UPDATE/ACK 消息处理 | - |
| `node_infos_base.c` | 414 | 节点信息库（localNodeInfos / nList / topo / routeTable）初始化与访问器 | - |
| `nw_mtc_hdl.c` | 574 | MTC 控制面：路由协商请求/响应、网络拥塞消息、mtcSeq 防重 | - |
| `intf_dec_handle.c` | 390 | 抗干扰决策状态机：检测触发、L1C 反馈处理、双缓冲切换时机 | `ANTI_INTERFERE` |
| `intf_param_infos.c` | 646 | 干扰/跳频参数中心：跳频图案计算、向 L1C 提供收发频点/带宽/MCS | `ANTI_INTERFERE` |
| `topo_route_task.c` | 90 | 拓扑路由任务入口 | **函数体整体 `#if 0`，已废弃** |

---

## 2. 整体架构与跨模块关系

```mermaid
flowchart TD
    subgraph 外部模块
        APP[APP 任务<br/>参数配置]
        L1C[L1C 层<br/>搜网结果 测量上报 干扰判决<br/>子帧心跳]
        MAC[MAC 层<br/>收发 SDU 数据需求 HARQ]
        NVM[NVM Flash<br/>参数持久化]
    end

    subgraph NW模块[module/nw 网络层]
        TASK[nw_task.c<br/>nwTaskEntry 消息分发中枢]
        ACC[nw_access.c<br/>入网状态机与每子帧调度]
        BEA[beacon.c<br/>信标生成与解析]
        TIM[nw_network_timing.c<br/>参考时钟 接收窗 TA]
        SCH[nw_sf_scheduler.c<br/>静态调度表]
        DYN[nw_sf_scheduler_dyn.c<br/>动态按需调度]
        RT[static_routing.c + mtc_route.c<br/>路由计算]
        NIB[node_infos_base.c<br/>节点信息库 数据基座]
        FTH[nw_father.c<br/>父节点管理]
        MTC[nw_mtc_hdl.c<br/>MTC 协商与拥塞]
        INTF[intf_dec_handle.c + intf_param_infos.c<br/>抗干扰决策]
    end

    APP -->|APP_NW_NODE_PARAM_CONFIG| TASK
    L1C -->|搜网 测量 心跳 干扰反馈| TASK
    MAC -->|信标SDU 控制SDU 数据需求| TASK
    TASK --> ACC
    TASK --> BEA
    TASK --> MTC
    TASK --> INTF
    TASK -->|拓扑变化| RT
    ACC --> BEA
    ACC --> TIM
    ACC --> SCH
    ACC --> DYN
    ACC --> FTH
    BEA --> TIM
    BEA --> SCH
    BEA --> INTF
    MTC --> RT
    RT --> NIB
    ACC --> NIB
    BEA --> NIB
    TASK -->|NW_L1C 系列消息| L1C
    ACC -->|put_ctlmsg_inbuff 信标 控制面SDU| MAC
    SCH -->|nw_get_sf_schdl_infos 系列| L1C
    INTF -->|get_rx tx IntfDec for_l1c| L1C
    ACC --> NVM
```

**对外关键接口（被其他模块调用）：**

- `nwTaskEntry()` — 由 `src/main.c` 通过 `osalTaskCreate` 创建为 NW 任务（最顶层入口）
- `find_nexthop()` — 被 `mac_common.c` 发数据时查下一跳
- `nw_get_sf_schdl_infos()` / `_dyn()` / `_with_interfer()` / `_with_interfer_opt()` — 被 `l1c_sysctrl.c` 逐子帧查询调度信息（按编译配置四选一）
- `get_rx/txIntfDecOfData_for_l1c()`、`get_rx/txIntfDecOfBeacon_for_l1c()` — 被 `l1c_phyctrl.c` 逐子帧查询收发频点
- `get_own_node_id()`、`get_topology()`、`get_local_node_infos()` 等访问器 — 被 nw/mac/l1c 大量使用
- `get_ps_status()` — 供上层查询网络状态（PS_READY/ONLINE/OFFLINE）

---

## 3. NW 任务主循环与消息分发（nw_task.c）

`nwTaskEntry()` 是模块的总调度器：

1. `nw_init()`（接入初始化、创建 6 个定时器、路由初始化 `rout_process_init`）→ `nw_scheduler_init()`（DYN_SF_SCHDL 时）→ `nw_node_Infos_base_Init()`（节点信息库）
2. 轮询等待 L1C/MAC/AT/APP 等所有任务就绪，置 `NW_IDLE`
3. `while(1)`：`osalQueuePend(&nwQ)` 阻塞取消息 → 按 `msgId` switch 分发 → 释放消息内存

消息分发表（msgId → 处理函数）：

| 消息来源 | msgId | 处理函数 | 所在文件 |
|---|---|---|---|
| APP | APP_NW_NODE_PARAM_CONFIG | `nw_node_param_config()` | node_infos_base.c |
| L1C | SUBFRAME_TIMING_HEARTBEAT | `done_for_currsf()`（每子帧心跳，驱动一切定时行为） | nw_access.c |
| L1C | L1C_NW_SYS_POWER_ON | `nw_sys_power_on()`（上电建网/搜网） | nw_access.c |
| L1C | L1C_NW_NODE_INFO_RECEIVED | `nw_nodeinfo_recv_hdl()`（搜网结果） | nw_access.c |
| L1C | L1C_NW_MEASUREMENT_REPORT | `update_rcvWindowAndDelayN2L_measureReport()` | nw_network_timing.c |
| L1C | L1C_NW_CHANNEL_QUALITY_REPORT | `update_snr_report()` | nw_sf_scheduler.c |
| L1C | L1C_NW_RETX_PDU_DEMAND | `nw_harq_retx_pdu_req_hdl()` | nw_sf_scheduler.c |
| L1C | L1C_NW_INTEFERENCE_DESION_FEEDBACK | `intf_dec_feedback_handle()` | intf_dec_handle.c |
| TxMac | TX_NW_DATA_BYTE_DEMAND_REQ / TX_FINISH | `nw_data_demand_req_hdl()` / `nw_data_tx_finish_hdl()` | nw_sf_scheduler.c |
| TxMac | TX_NW_SF_REQ / TX_NW_SF_TX_FINISH | `nw_sf_req_msg_hdl()` / `nw_sf_tx_fin_msg_hdl()` | nw_sf_scheduler_dyn.c |
| TxMac | TX_NW_MTC_NODE_CONGESTIION_IND | `nw_mtc_rx_node_congestion_ind()` | nw_mtc_hdl.c |
| RxMac | RX_NW_BEACON_RX_IND | `nw_beacon_receive_hdl()` / `_new()` → `nw_beacon_monitor_hdl()` | beacon.c / nw_access.c |
| RxMac | RX_NW_JOIN_IN_NW_REQUEST/CONFIRM_RX_IND | `nw_join_nw_request_recv_hdl()` / `nw_join_nw_conf_recv_hdl()` | nw_access.c |
| RxMac | RX_NW_FATHER_LOST_UPDATE(ACK)_IND | `father_lost_update_msg_hdl()` / `father_lost_update_ack_msg_hdl()` | nw_father.c |
| RxMac | RX_NW_MTC_NET_CONGESTIION_IND / ROUTE_NEGO_MSG | `nw_mtc_rx_net_congestion_ind()` / `nw_mtc_rx_route_nego_msg()` | nw_mtc_hdl.c |
| RxMac | RX_NW_BANDWIDTH_REQUEST/CONFIRM_RX_IND | `nw_sf_req_s_rx_hdl()` / `nw_set_schdl_table()` | nw_sf_scheduler_dyn.c |
| 定时器 | NW_W_JOIN_CONF/NODE_SEARCH/RECV_BEACON/BEA_MON/FATHER_DECISIVE/FLASH_MIRROR_TIMER_ID | `nw_w_join_nw_cnf_tmr()` / `nw_node_search_expire()` / `nw_beacon_recv_expired()` / `bea_mon_tmr_handle()` / `waite_newfather_tmr_expire()` / `nw_write_data2flash()` | nw_access.c / nw_father.c |

> 所有定时器共用回调 `nw_timer_dispos_entry()`，通过 `ps_SendMsg` 把 timerid 当 msgId 发回 nwQ，实现"定时器超时→任务上下文处理"的串行化。

---

## 4. 网络接入状态机（nw_access.c）

### 4.1 状态机（nw_st，ra_st 枚举）

```
NW_INIT → NW_L1C_READY → NW_START_NODE_DETECT → NW_W_BEACON
  → (选父) NW_W_ACCESS_TIMING / NW_W_UPDATE_RECV_WIN
  → (发MSG3后) NW_W_JOIN_IN_NW_CNF → NW_W_UPDATE_RECV_WIN_MSG2
  → NW_BE_RUNNING                    ← 子节点运行态
中心节点路径: NW_L1C_READY → NW_CENTRAL_SENDING_BEACON
异常回流: 超时/信标丢失 → NW_L1C_READY → start_find_net() 重新搜网
```

### 4.2 上电入网全流程

```mermaid
flowchart TD
    A[L1C 上电完成<br/>L1C_NW_SYS_POWER_ON] --> B[nw_sys_power_on]
    B --> C{本节点 nodeId == 1 且非抗干扰模式}
    C -->|是 中心节点| D[centra_node_init 初始化角色与拓扑]
    D --> E[nw_sf_schdl_table_calc + nw_tx_rx_sf_schdl<br/>静态调度表首分配]
    E --> F[create_network]
    F --> F1[create_pack_beacon → nw_beacon_generate<br/>组装信标]
    F1 --> F2[put_ctlmsg_inbuff 交 MAC 发送]
    F2 --> F3[ps_SendMsg NW_L1C_START_BEACON_TX_IND<br/>通知 L1C 发信标]
    F3 --> Z[状态置 NW_CENTRAL_SENDING_BEACON]
    C -->|否 子节点| G[start_find_net<br/>发 NW_L1C_NODE_SEARCH_START 给 L1C]
    G --> H[启动 node_search_tmr<br/>状态 NW_START_NODE_DETECT]
    H --> I{L1C 搜到节点<br/>L1C_NW_NODE_INFO_RECEIVED}
    I --> J[nw_nodeinfo_recv_hdl<br/>estab_rcvWindow_nodeInfoMsg 建接收窗]
    J --> K[状态 NW_W_BEACON 等待信标]
    K --> L[收到信标 nw_beacon_receive_hdl]
    L --> M[nw_beacon_monitor_hdl]
    M --> N[beacon_recv_tmr 超时<br/>nw_beacon_recv_expired → start_join_nw]
    N --> O[select_father_id 按 RSSI 选父]
    O --> P[init_access_action<br/>update_ReferenceClock_selectFatherNode 对时]
    P --> Q{done_for_currsf 到帧内特定时机}
    Q --> R[create_send_msg3 发 NW_JOIN_IN_NW_REQUEST<br/>启动 w_join_nw_cnf_tmr]
    R --> S{父节点侧 nw_join_nw_request_recv_hdl}
    S --> T[取邻居表 TA 值 update_rcvWindow_sendMsg2<br/>回 NW_JOIN_IN_NW_CONFIRM]
    T --> U[子节点 nw_join_nw_conf_recv_hdl<br/>核对 MAC 地址与 rand_value]
    U --> V[set_own_father_node + update_ReferenceClock_rcvMsg2<br/>状态 NW_W_UPDATE_RECV_WIN_MSG2]
    V --> W[sf7 时刻 update_rcvWindow_rcvMsg2<br/>状态 NW_BE_RUNNING]
    W --> X[join_in_nw_succ 通知 L1C 与 APP]
    X --> Y[estab_router 建立路由表 入网完成]
    H -.->|node_search_tmr 超时 10 次| ZZ{search_count 超限}
    ZZ -->|中心节点自建网| D
    R -.->|join_cnf 超时| NW1[nw_w_join_nw_cnf_tmr 重选父重试<br/>超限则 start_find_net ALL_NODES_LOST]
```

### 4.3 每子帧心跳 done_for_currsf(c_sf, c_rf, supf)

由 L1C 的 `SUBFRAME_TIMING_HEARTBEAT` 驱动，是所有"到某个【超帧,帧,子帧】时刻做某事"逻辑的总入口：

| 触发时刻 | 动作 |
|---|---|
| 任意 sf（接入中状态） | 按状态推进接入流程：sf4 发 MSG3、sf7 更新接收窗、入网完成建路由 |
| rf%8==0 且 sf==0（静态调度） | `nw_tx_rx_sf_schdl()` / `_with_interfer()` 更新下一调度区域的发送子帧分配 |
| sf==7 且到系统时钟调整帧 | `update_ReferenceClock_globalSysClkAdj()` + `update_rcvWindow_globalSysClkAdj()` + `calcNextMomentOfSysClkAdj()` |
| sf==3 且下一帧 SF0 为本节点发信标 | `create_pack_beacon()` → `put_ctlmsg_inbuff()` 提前组装信标 |
| DYN_SF_SCHDL：rf==调度点 且 sf==0 | 中心节点 `nw_sf_scheduler(half_flag)`；子节点 `nw_set_fixed_sf_and_act()` |
| DYN_SF_SCHDL：特定 rf 且 sf==4 | 中心节点 `nw_pre_band_conf_sdu()` 预组带宽确认 SDU |
| ANTI_INTERFERE 且运行态 | `intf_dec_timeTrig_handle(supf,rf,sf)` 抗干扰定时触发 |
| 超帧号跳变（supFrameRecStru） | 向 L1C 发 `NW_L1C_SUPERFRAME_NO_UPDATA_REQ` 校正超帧号 |

### 4.4 信标监测与断链重建

- 运行态每收一个信标：`nw_beacon_monitor_hdl()` → `add_to_beacon_monitor_list()` 刷新对应节点的 `life_cycle_abort`
- `bea_mon_tmr` 超时 → `bea_mon_tmr_handle()` → `nw_check_beacon_lst()` 扫描超时节点 → 清 connectMap/1跳邻居位图、置 `topo.updateFlag`（触发路由重算）→ 若父节点在丢失列表：`nw_research_beacon()` → 全部丢失则 `start_find_net(ALL_NODES_LOST)` 重新搜网，部分丢失则 `father_lost_dispose()` 走选新父流程

---

## 5. 网络定时（nw_network_timing.c / nw_network_timing_util.c）

**职责**：维护与邻居（尤其父节点）的接收窗起点 `rxWinStart`、N2L 时延、参考时钟与全局 TA 调整时刻。

| 函数 | 职责 | 主要调用方 |
|---|---|---|
| `estab_rcvWindow_nodeInfoMsg()` | 按搜网结果给新邻居建初始接收窗 | nw_nodeinfo_recv_hdl |
| `update_rcvWindowAndDelayN2L_measureReport()` | 按 L1C 测量上报更新接收窗与时延 | nw_task 消息分发 |
| `update_ReferenceClock_rcvMsg2(ta)` | 收到 MSG2（入网确认）后用 TA 同步参考时钟，通知 L1C | nw_join_nw_conf_recv_hdl |
| `update_ReferenceClock_selectFatherNode()` | 选定父节点后对参考时钟 | init_access_action / done_for_currsf |
| `update_rcvWindow_sendMsg2()` | 父节点回 MSG2 前更新对该子节点的接收窗 | nw_join_nw_request_recv_hdl |
| `update_rcvWindow_rcvMsg2()` / `update_rcvWindow_selectFatherNode()` | sf7 时刻正式生效接收窗 | done_for_currsf |
| `update_ReferenceClock_globalSysClkAdj()` / `update_rcvWindow_globalSysClkAdj()` | 周期性全局 TA/时钟调整 | done_for_currsf |
| `calc_sysClkErrX_rcvBeacon()` / `update_TxTaAdj_rcvBeacon()` | 收信标时估计时钟误差、更新发送 TA | beacon.c 信标解析 |
| `isNwSysClkAdjFrame()` / `calcNextMomentOfSysClkAdj()` / `reviseSysClkUpdatePeriod()` / `getSysClkUpdatePeriod()` | 系统时钟调整周期与下一调整时刻计算 | done_for_currsf 等 |
| `add1hopNodeRxWinStart()` / `update1hopNodeRxWinStart()` / `update1hopNodeRxWinAndDelayN2L()` | 1 跳邻居接收窗字段维护 | 上述各函数 |

---

## 6. 信标协议（beacon.c）

两套实现由 `ANTI_INTERFERE` 宏二选一：

- 未定义（Mesh/D2D 全拓扑版）：`nw_beacon_generate()` / `nw_beacon_receive_hdl()`
- 定义（抗干扰星型/D2D 版）：`nw_beacon_generate_new()` / `nw_beacon_receive_hdl_new()`（多 seg6 干扰决策、seg7 检测参数、定频字段）

### 6.1 信标收发流程

```mermaid
flowchart TD
    subgraph 发送
        A[done_for_currsf sf3 时刻] --> B[create_pack_beacon]
        B --> C[nw_beacon_generate 或 _new]
        C --> C1[seg0 本节点信息 超帧号+1 功率 控制子帧配置]
        C1 --> C2[心跳时间与拓扑段 seg2<br/>父节点 角色 TA 连接图 SNR 时延]
        C2 --> C3[调度段 seg4 与 TA 段 seg5]
        C3 --> C4[抗干扰版追加 seg6 seg7 干扰决策]
        C4 --> D[put_ctlmsg_inbuff 交 TxMac]
    end
    subgraph 接收
        E[RxMac 收信标 RX_NW_BEACON_RX_IND] --> F[nwTaskEntry 分发]
        F --> G[nw_beacon_receive_hdl 或 _new]
        G --> H{发送方是父节点或中心节点}
        H -->|是| I[更新本地配置 检测超帧号跳变 supFrameRecStru]
        I --> J{调度参数变化}
        J -->|是| K[nw_scheduler_init + nw_sf_schdl_table_calc<br/>+ nw_tx_rx_sf_schdl 重算调度]
        H -->|否| L
        K --> L[新邻居则更新 1 跳位图与拓扑]
        L --> M[按心跳新旧合并拓扑 nodeUpgMap 更新 2 跳邻居]
        M --> N[calc_sysClkErrX_rcvBeacon 时钟误差估计]
        N --> O[update_TxTaAdj_rcvBeacon TA 更新]
        O --> P[nw_beacon_monitor_hdl 刷新信标监测]
        G -.->|抗干扰版| Q[intf_dec_beacon_handle 处理对端干扰决策]
        G -.->|失同步| R[release_bea_list + set_nw_ra_state + nw_research_beacon]
    end
```

其他关键函数：`update_local_node_time()`（写本地超帧/帧/子帧号）、`check_neighbor_node_offline()`（按心跳剔除离线邻居，**当前在 nw_task.c 中被注释，实际由 bea_mon_tmr 路径承担**）、`nw_get_length_of_beacon()`（供调度器组信标 PDU 时查长度）。

---

## 7. 子帧调度

存在三套实现，按编译宏互斥：

| 实现 | 宏 | 状态 |
|---|---|---|
| `nw_sf_scheduler.c` 静态调度 | `STATIC_SF_ALLOC`（且非 DYN_SF_SCHDL） | 可用 |
| `nw_sf_scheduler_dyn.c` 动态调度 | `DYN_SF_SCHDL` | 可用（当前工程主用，星型/D2D） |
| `nw_resource_grant.c` 资源授权 | `DYNAMIC_SF_ALLOC` | 未启用 |

### 7.1 静态调度（nw_sf_scheduler.c）

- `nw_sf_schdl_table_calc(max_num)` — 一次性生成 32 帧 × 10 子帧的静态调度表 `sfAssignMap`（控制子帧 SF0/SF1 按节点号分布、测量子帧、数据子帧类型按 gapType 计算 PHY_SF_TYPE，含 `line_swap` 行列置换打散）；由建网、拓扑变化、信标参数变化时调用
- `nw_tx_rx_sf_schdl(regionIdx, rfNumInRegion, isFirst)` — 每个调度区域（8 帧）起点，按本地数据需求（`bandDemandInfos`，来自 `nw_data_demand_req_hdl`）为各邻居分配发送子帧，写入 `sfUsedMap`；`_with_interfer` 为抗干扰版
- 数据需求闭环：TxMac `TX_NW_DATA_BYTE_DEMAND_REQ` → `nw_data_demand_req_hdl()` 更新需求 → 区域起点分配 → `TX_NW_DATA_BYTE_TX_FINISH` → `nw_data_tx_finish_hdl()` 扣减
- HARQ：`L1C_NW_RETX_PDU_DEMAND` → `nw_harq_retx_pdu_req_hdl()` 预留重传子帧；`update_snr_report()` 更新链路 SNR 供 MCS/代价计算
- 查询接口：`nw_get_sf_schdl_infos()`（及 `_with_interfer` / `_with_interfer_opt`）供 L1C 逐子帧取收发动作与 sfType；内部经 `sf_hash()`、`is_mea_sf()`、`nw_get_m_sf()`、`nw_get_sf_type()` 判定

### 7.2 动态调度闭环（nw_sf_scheduler_dyn.c）

星型/D2D 下由中心节点（nodeId==1）集中按需分配，超帧分为两个半帧（half_flag 0/1）调度：

```mermaid
flowchart TD
    A[TxMac 统计各优先级待发数据<br/>TX_NW_SF_REQ] --> B[nw_sf_req_msg_hdl<br/>子节点汇总需求]
    B --> C[组 NW_BANDWIDTH_REQUEST SDU 上报中心节点]
    C --> D[中心节点 nw_sf_req_s_rx_hdl<br/>解析存入 sfReq 表]
    E[done_for_currsf 到半帧调度点 rf 且 sf0] --> F{本节点为中心节点}
    F -->|是| G[nw_sf_scheduler half_flag]
    F -->|否 子节点| H[nw_set_fixed_sf_and_act<br/>只做固定子帧与动作]
    G --> G1[nw_set_fixed_sf_and_act 先扣固定与测量子帧<br/>nw_set_meas_sf]
    G1 --> G2[calc_node_w 按需求与重传算各节点权重<br/>sort_node_by_w 排序]
    G2 --> G3{总需求小于等于剩余子帧}
    G3 -->|是| G4[按需求全部分配]
    G3 -->|否| G5[按权重比例分配并补余量]
    G4 --> G6[ha_sf_check 检查 HARQ 子帧冲突]
    G5 --> G6
    G6 --> G7[结果写入 sfSchdlTab 与 sfAssignMap]
    G7 --> G8[nw_gen_band_confirm_sdu 生成带宽确认 SDU]
    G8 --> I[done_for_currsf 特定帧 sf4<br/>nw_pre_band_conf_sdu 提前入控制缓冲]
    I --> J[子节点收 RX_NW_BANDWIDTH_CONFIRM_RX_IND]
    J --> K[nw_set_schdl_table 按确认 SDU 写本地调度表]
    K --> L[nw_set_sf_type 按 gapType 补各子帧 PHY 类型]
    L --> M[L1C 逐子帧 nw_get_sf_schdl_infos_dyn 查询执行]
```

初始化：`nw_scheduler_init()` 复位调度表并预置固定子帧（中心节点 rf0-3/16-19 的 SF0/SF1 信标位、各节点按 rf 偏移的自有 SF0/SF1），由建网/信标参数变化/重入网时调用。

### 7.3 资源授权（nw_resource_grant.c，未启用）

保留的另一套动态分配：`init_sfType_constant()` → `generate_resourceUnitMapTable()` 建资源单元映射 → `preAllocate_new_resource()` / `confirm_preAllocate_resource()` / `detect_resource_conflict()` 预分配与冲突检测 → `update_resourceAllocateTable*()` 维护分配表 → `update_tx_rx_sf_schdl()` 生效。`search_available_resource()` / `release_granted_resource()` 提供资源查找与释放。

---

## 8. 路由与父节点管理

### 8.1 路由建立（static_routing.c / mtc_route.c）

```mermaid
flowchart TD
    A[触发源 拓扑更新 或 入网完成 或 父节点丢失] --> B[estab_router 路由总入口]
    B --> C{g_route_type}
    C -->|ROUTE_STATIC 默认| D[static_route]
    C -->|ROUTE_MTC| E[mtc_route]
    D --> F[create_adjacent_table<br/>由 connectMap 建邻接矩阵]
    F --> G[eval_cost_func 按链路 SNR 档位映射代价 1 2 4 8]
    G --> H[dijkstra 求本节点到全网最短路]
    E --> F2[create_adjacent_mtc_edges_table 建边表]
    F2 --> H2[mtc_dijkstra 最小堆多径最短路<br/>跳数优先 距离次之]
    H2 --> H3[set_default_available_routes<br/>mtc_select_nego_route 选待协商路径]
    H --> I[est_route_table 回溯 prev 数组生成路由表项]
    H3 --> I2[est_mtc_route_table]
    I --> J[insert_route_entry 写 routeTable]
    I2 --> J
    J --> K[MAC 发数据时 find_nexthop 查下一跳]
```

调用链细节：

```
estab_router() → static_route() | mtc_route()
static_route() → create_adjacent_table() → get_topology(), evalfun(=eval_cost_func)
              → dijkstra() → minDistance()
              → est_route_table() → record_path(), insert_route_entry() → routingTable_entryPtr_put()
find_nexthop(dest) → find_route_entry()
mtc_route() → create_adjacent_mtc_edges_table() → add_edge(), evalfun
           → mtc_dijkstra() → heap_push/heap_pop(), update_route() → array_to_bitmask()
           → set_default_available_routes()
           → mtc_select_nego_route() → first_select_nego_route[_to_dst_node](),
             update_select_nego_route_to_dst_node() → select_need_negotiation_route_entry()
           → est_mtc_route_table() → insert_route_entry()（复用静态路由写表）
```

### 8.2 父节点丢失修复（nw_father.c）

```mermaid
flowchart TD
    A[信标监测发现父节点失联<br/>nw_research_beacon] --> B[father_lost_dispose]
    B --> C[search_new_father<br/>clock_backtrack 回溯时钟链 sel_best_father]
    C --> D[更新 fatherNodeId 并广播 NW_FATHER_LOST_UPDATE]
    D --> E[邻居 nw_task 分发 father_lost_update_msg_hdl]
    E --> F[更新 connectMap 与邻居表<br/>estab_router 重建路由]
    F --> G{本节点可为其推荐新父}
    G -->|是| H[search_new_father 回 ACK 携带推荐父与时钟等级 clk_rank]
    H --> I[失父节点 father_lost_update_ack_msg_hdl 记入候选表]
    I --> J[select_father_tmr 超时<br/>waite_newfather_tmr_expire]
    J --> K[从候选选最小 clk_rank 者定为新父 拓扑恢复]
```

### 8.3 节点信息库（node_infos_base.c）

- 全局数据基座：`localNodeInfos`（本节点）、`nList`（1/2 跳邻居）、`topo`（拓扑/连接图/父节点）、`routeTable`（路由表），配 `topo_sem` 信号量保护
- `nw_node_Infos_base_Init()` — nw 任务启动时清零并填默认参数（`nw_LoadParaCfg()` 从 NVM 镜像加载）
- `nw_node_param_config()` — APP 配置消息按位图更新 nodeId/网络类型/频段/带宽/功率等
- `centra_node_init()` — 中心节点角色初始化（无父、layer=1、写 topo）
- 大量访问器：`get_own_node_id()`、`get_topology()`、`get_neighbour_list()`、`get_local_node_infos()`、`check_is_1hop_nbr()`、`query_1hop_neighbor_map()` 等

---

## 9. MTC 控制面（nw_mtc_hdl.c）

```mermaid
flowchart TD
    A[收 RX_NW_MTC_ROUTE_NEGO_MSG] --> B[nw_mtc_rx_route_nego_msg]
    B --> C[nw_mtc_check_rx_ctlmsg<br/>校验 1 跳邻居与运行态]
    C --> D[nw_mtc_seq_is_new mtcSeq 防重 带回绕窗口]
    D --> E{消息部分}
    E -->|协商请求| F[nw_mtc_route_nego_req_proc<br/>判环路 判不可达]
    F --> G[nw_mtc_set_route_resp_ctxt 缓存待回响应]
    E -->|协商响应| H[nw_mtc_route_nego_resp_proc<br/>set_route_entry_status 回写路由项状态]
    I[TxMac 拥塞指示 TX_NW_MTC_NODE_CONGESTIION_IND] --> J[nw_mtc_rx_node_congestion_ind<br/>按门限 set_congested_node 标记本节点拥塞]
    K[收对端网络拥塞消息] --> L[nw_mtc_rx_net_congestion_ind<br/>更新各节点拥塞状态]
    M[mw_mtc_tx_route_nego_msg] --> N[mtc_select_nego_route 取待协商路径]
    N --> O[nw_mtc_tx_ctlmsg 组控制 SDU]
    O --> P[put_ctlmsg_inbuff 交 MAC]
```

> 注：`nw_mtc_tx_net_congestion_msg()`、`mw_mtc_tx_route_nego_msg()`、`nw_mtc_route_init()` 在当前代码中未见调用方，疑为预留接口。

---

## 10. 抗干扰决策（intf_dec_handle.c / intf_param_infos.c，ANTI_INTERFERE）

以干扰检测周期（N = 2^idxOfIntfAdj 个超帧）为节奏的"触发—反馈—广播—切换"闭环：

```mermaid
flowchart TD
    A[每子帧 done_for_currsf<br/>intf_dec_timeTrig_handle] --> B{到达 帧29 子帧2<br/>或外部事件触发}
    B -->|是| C[ps_SendMsg NW_L1C_GET_INTF_DECISION<br/>请求 L1C 干扰检测]
    C --> D[L1C 检测后回<br/>L1C_NW_INTEFERENCE_DESION_FEEDBACK]
    D --> E[intf_dec_feedback_handle<br/>新判决 bw chan mcs prbMask 写待更新缓冲]
    E --> F{初始化检测态}
    F -->|是| G[节点1 create_network_after_intfdect 建网<br/>子节点 start_find_net 搜网]
    E --> H{到达 帧31 子帧4}
    H -->|是| I[判决拷入 beaconIntDecRlt 待信标广播]
    I --> J[nw_beacon_generate_new 经 get_intfDec_for_beacon 写入 seg6]
    J --> K[对端收信标 intf_dec_beacon_handle<br/>按 uptNum 序号决定是否更新该节点 tx 决策]
    H --> L{到达 帧31 子帧8}
    L -->|是| M[待更新值切换为正式 rx tx 判决 双缓冲生效]
    M --> N[L1C 逐子帧经 get_rx tx IntfDecOfData Beacon_for_l1c<br/>取新频点带宽 MCS 收发]
    A --> O{超帧起点 0 0 0}
    O -->|是| P[复位全部触发与更新标志]
```

参数中心 `intf_param_infos.c`：`nvInit_intfPara()`（NVM 读配置）→ `update_intf_param_infos()` → `calcu_hop_freq_pattern()`（按 networkID + 信道掩码，用 `hop_pattern.h` 的 `hopPattern` 表算 8 跳频点）→ `calcu_numOfSubFrm_perIntfDect()`（算每次检测占用子帧数）→ 同步 RB 资源到节点信息。AT 命令改参后也调 `update_intf_param_infos()` 重算。

---

## 11. 核心数据流小结

| 数据流 | 路径 |
|---|---|
| 下行控制（信标/控制 SDU） | NW 各生成函数 → `put_ctlmsg_inbuff()` → `pmsg_ctl_buff`（tx_mac_buff_sem 保护）→ TxMac → L1C → 空口 |
| 上行控制（收到的 SDU） | L1C → RxMac → `ps_SendMsg` → nwQ → `nwTaskEntry` 分发 → 各 `*_recv_hdl` / `nw_*_rx_*` |
| 调度信息 | NW 调度器写 `sfAssignMap` / `sfSchdlTab` → L1C 经 `nw_get_sf_schdl_infos*()` 拉取执行 |
| 拓扑与路由 | 信标解析更新 `topo`/`nList` → `updateFlag` 置位 → nw_task 调 `estab_router()` → `routeTable` → MAC `find_nexthop()` |
| 定时同步 | 信标/MSG2/测量上报 → `nw_network_timing*` 更新参考时钟与接收窗 → 消息通知 L1C 调整 |
| 参数持久化 | `FLASH_MIRROR_DATA_UPDATE()` 写镜像 → `flash_mirror_mon_tmr` → `nw_write_data2flash()` → `ps_nvm_write()` |

---

## 12. Mesh 组网与多跳通信专项分析

> 本节依据当前工作区 `d2drv1_eb/d2drv1_dengyiyun-eb` 的源码补充。前文分析对象路径为 `ps_d2d_rv1/module/nw`，若两个版本存在差异，应以前文对应版本的源码再次核对。

### 12.1 Mesh 不是独立文件，而是一组跨模块能力

Mesh 能力分散在 NW 的接入、信标、拓扑、调度、路由以及 MAC 的中继转发中：

| 能力 | 主要实现 | 作用 |
|---|---|---|
| 网络类型选择 | `nw_config.h`、`node_infos_base.c` | `NW_MESH=0x04`、`NW_MESH_D2D=0x05`；非抗干扰配置默认 `NW_MESH` |
| 入网与时钟同步 | `nw_access.c`、`nw_network_timing.c` | 搜网、选父、MSG3/MSG2、接收窗与参考时钟维护 |
| 分布式拓扑发现 | `beacon.c` | 通过信标传播心跳和 1 跳连接图，形成全网拓扑 |
| 子帧资源分配 | `nw_sf_scheduler.c` | 普通 Mesh 的静态调度，以及 Mesh D2D 的专用子帧分配 |
| 多跳路由 | `static_routing.c`、`mtc_route.c` | 根据连接图和链路代价计算到目的节点的下一跳 |
| 数据中继 | `mac_rlc_*_rx.c`、`mac_rlc_common.c`、`tx_mac_task.c` | 目的节点上送，非目的节点查路由并继续转发 |

需要特别区分：**父节点主要承担接入和时钟同步关系，不等于所有业务数据的固定下一跳**。业务下一跳由本节点路由表按最终目的节点查询，因此中间节点可以不经过自己的父节点转发数据。

### 12.2 网络类型与编译配置的关系

| 配置 | 默认网络类型 | 主要调度路径 | 分析时的注意事项 |
|---|---|---|---|
| 未定义 `ANTI_INTERFERE` | `NW_MESH` | `STATIC_SF_ALLOC` 静态调度 | 是普通全拓扑 Mesh 的主要分析路径 |
| 定义 `ANTI_INTERFERE` | `NW_D2D` | 当前 zq7035 同时使用 `DYN_SF_SCHDL` | 不应把该固件的默认运行流程直接当成 Mesh 流程 |
| `default_nw_type == NW_MESH_D2D` | Mesh D2D | 静态调度表中的 Mesh D2D 专用分支 | 还需分析 D2D 配比和专用 SF type 计算 |

当前 zq7035 的 NW 编译命令包含 `ANTI_INTERFERE`、`DYN_SF_SCHDL`，见 `build_output_zq7035/module/nw/src/subdir.mk`；源码默认值见 `module/nw/inc/nw_config.h`。因此，阅读或验证 Mesh 功能前必须先确认实际编译宏和运行时的 `default_nw_type`，不能只根据源码中存在 Mesh 分支就认定当前固件正在运行 Mesh。

### 12.3 Mesh 控制面闭环：拓扑发现到路由生效

```mermaid
flowchart TD
    A[节点入网并周期收发信标] --> B[nw_beacon_receive_hdl 解析对端心跳与1跳连接图]
    B --> C{发现新1跳邻居}
    C -->|是| D[更新 nListFor1HopMap heartbeat 与本地 connectMap]
    C -->|否| E[按心跳新旧合并对端携带的其他节点信息]
    D --> F[topo.updateFlag 置位]
    E --> G{对端 connectMap 或节点信息变化}
    G -->|是| F
    G -->|否| H[维持现有拓扑]
    F --> I[nwTaskEntry 后续心跳中检测 updateFlag]
    I --> J[estab_router connectMap 本节点ID]
    J --> K{g_route_type}
    K -->|ROUTE_STATIC| L[static_route Dijkstra 最短路]
    K -->|ROUTE_MTC| M[mtc_route 多径路由与协商]
    L --> N[routeTable 写入目的节点到下一跳映射]
    M --> N
    N --> O[清除 updateFlag 等待下一轮拓扑变化]
```

关键细节：

1. 信标处理不仅发现直接邻居，还会根据对端携带的拓扑信息更新非直连节点；`nodeUpgMap` 与心跳时间用于筛选需要更新的信息。
2. 新邻居出现或对端 `connectMap` 改变都会触发 `topo.updateFlag`，路由重算实际发生在 `nw_task.c` 的子帧心跳处理路径，而不是在信标解析函数中直接执行。
3. 路由重算后清除 `updateFlag`；MAC 后续通过 `getNextHopNodeId()` → `find_nexthop()` 使用新路由。
4. 路由表只保存本节点视角的下一跳，不要求全网节点同时完成计算，因此拓扑变化期间可能出现短暂的各节点路由不一致。

### 12.4 Mesh 子帧调度分支

普通 `NW_MESH` 在非动态调度配置下，由每个调度区域起点的 `done_for_currsf()` 调用 `nw_tx_rx_sf_schdl()`，根据数据需求更新发送子帧分配。其完整链路为：

```text
信标/搜网结果带来节点数或调度参数
  → nw_sf_schdl_table_calc(max_node_cnt)
  → 生成全网一致的静态 sfAssignMap 基础表
  → 每 8 帧调度区域起点执行 nw_tx_rx_sf_schdl()
  → 按邻居和数据需求更新发送子帧
  → L1C 通过 nw_get_sf_schdl_infos() 获取本节点逐子帧动作
```

`NW_MESH_D2D` 还有独立处理：

- 信标 seg0 携带网络类型和 D2D 子帧配置；接收端发现类型或配置变化后更新本地值并触发调度参数更新。
- `nw_sf_schdl_table_calc()` 进入 Mesh D2D 分支后，调用 `nw_alloc_sf_action_and_type_mesh_d2d()`。
- 该函数遍历 32 帧 × 10 子帧，设置信标发送、PSS 检测、数据收发动作及对端节点 ID，随后调用 `nw_calc_sf_type_mesh_d2d()`。
- `nw_calc_sf_type_mesh_d2d()` 根据相邻子帧是否属于同一节点以及 `gapType`，计算首段、中间、末段和独立子帧的 PHY 类型。

因此，`NW_MESH` 与 `NW_MESH_D2D` 共用接入、拓扑和路由基础，但**子帧分配和收发类型不能直接套用同一套说明**。

### 12.5 Mesh 数据面：端到端多跳中继

NW 只负责提供下一跳，真正的中继转发位于 MAC。以节点 A 经节点 B 向节点 C 发送数据为例：

```mermaid
flowchart TD
    A[A 节点收到待发送业务数据] --> B[getNWRouterInfo 设置 routeHopMax 与 routeHopRemains]
    B --> C[getNextHopNodeId 最终目的节点C]
    C --> D[find_nexthop 查询 routeTable 得到下一跳B]
    D --> E[TxMac 组 UM AM PDU 并向B发送]
    E --> F[B 的 RxMac RLC 接收并重组]
    F --> G{最终目的节点是否为本节点}
    G -->|是| H[按 AM UM 路径上送 APP]
    G -->|否 B为中继节点| I[rx_send_data_to_tx]
    I --> J{routeHopRemains 小于等于1}
    J -->|是| K[释放数据并丢弃]
    J -->|否| L[addRelaySduDataToSduaPendingList]
    L --> M[按最终目的C再次查询下一跳]
    M --> N{下一跳有效且中继队列可写入}
    N -->|否| O[返回失败并释放中继数据]
    N -->|是| P[写入对应下一跳的 UM AM 中继优先级队列]
    P --> Q[TxMac 取出中继数据 递减剩余跳数 重新组帧发送]
    Q --> F
```

关键函数与行为：

| 环节 | 函数/位置 | 行为 |
|---|---|---|
| 初始跳数 | `getNWRouterInfo()`，tx_mac_task.c | `routeHopMax`、`routeHopRemains` 均取 `get_net_dist()`，不是按每个目的节点单独计算 |
| 路由查询 | `getNextHopNodeId()`，mac_common.c | 调用 NW 的 `find_nexthop(dest)`；返回 0 表示没有可用下一跳 |
| 目的判定 | `mac_rlc_um_rx.c`、`mac_rlc_am_rx.c` | `ucTarNodeId == getSelfNodeId()` 时上送，否则进入中继 |
| 中继入口 | `rx_send_data_to_tx()`，mac_rlc_common.c | 剩余跳数小于等于 1 时直接丢弃，避免无限转发 |
| 中继排队 | `addRelaySduDataToSduaPendingList()`，tx_mac_task.c | 再查下一跳，按 UM/AM、下一跳和中继优先级写入对应队列 |
| 继续发送 | UM/AM 组头路径，tx_mac_task.c | 中继数据保留原始源、最终目的和序列号，并递减 `routeHopRemains` |

> 路由字段中的“源节点/目的节点”是端到端标识，空口每一跳的发送节点和接收节点则由 MAC/调度信息决定；中继时不能将最终目的节点误当成本跳的物理接收节点。

### 12.6 链路断开与故障传播

Mesh 中需要区分两类故障：

- **父节点失联**：除拓扑更新外，还会影响时钟同步和接入关系，进入 `father_lost_dispose()`、重新选父或重新搜网流程。
- **非父邻居或中间链路失联**：主要清除相应连接关系并触发路由重算，不一定需要重新选父或重新入网。

一般故障传播路径为：

```text
信标监测超时
  → 清除离线节点的邻居/拓扑连接信息
  → topo.updateFlag = 1
  → estab_router() 重算路由
  → 后续业务使用新下一跳
```

已明确存在的失败处理：

1. 中继时查不到下一跳，`addRelaySduDataToSduaPendingList()` 返回失败，接收侧释放数据。
2. 剩余跳数不足时，`rx_send_data_to_tx()` 丢弃数据，这是防止环路的最后一道限制，不代表路由本身能够完全避免短时环路。
3. 中继队列写入失败同样会释放数据；因此 Mesh 多跳吞吐还受中继队列深度和调度资源影响。
4. `find_bakup_route()` 当前为空实现，静态路由没有已完成的备用路由切换接口；拓扑重算与独立备份路由不能混为一谈。

### 12.7 Mesh 功能验证建议

| 场景 | 重点观察 | 通过判据 |
|---|---|---|
| 三节点 A—B—C，A/C 不直连 | A 到 C 的路由、B 的中继队列、逐跳跳数 | C 收到原始 A→C 数据，B 不上送该业务到本地 APP |
| 增加节点 D | 信标拓扑扩散、`updateFlag`、各节点路由表 | 新节点可被既有节点到达，路由最终一致 |
| 断开中间节点 B | 信标超时、连接图更新、替代路径 | 有替代路径时业务恢复；无路径时按无路由丢弃而非持续占用队列 |
| 父节点失联但仍有其他邻居 | 选新父、时钟链与业务路由 | 接入/同步恢复，路由按新拓扑重建 |
| 构造过长路径或异常跳数 | `routeHopRemains` 递减和丢弃日志 | 不出现无限中继和队列持续增长 |
| 持续多跳 UM/AM 业务 | 中继队列、HARQ、吞吐和丢包 | 无异常内存增长，失败路径均释放数据 |
| 分别运行 `NW_MESH` 与 `NW_MESH_D2D` | 静态表、D2D 配比、SF action/SF type | 两种模式均符合各自调度表，无跨模式误配 |

---

## 13. 备注与存疑点

1. `topo_route_task.c` 的 `topoAndRouteTaskEntry()` 函数体整体在 `#if 0` 内，对应任务队列定义也已注释，**该任务已废弃**，属遗留代码。
2. `nw_resource_grant.c` 整体在 `DYNAMIC_SF_ALLOC` 宏下，当前工程未定义该宏，未参与编译。
3. `static_routing.c` 中 `floydWarshall()` 仅被测试函数调用；`find_bakup_route()` 为空实现（TODO）。
4. `nw_mtc_hdl.c` 的 `nw_mtc_tx_net_congestion_msg()`、`mw_mtc_tx_route_nego_msg()`、`nw_mtc_route_init()` 未检索到调用方，疑为预留。
5. `beacon.c` 的 `check_neighbor_node_offline()` 在 nw_task.c 中被注释掉，邻居离线检测实际由 `bea_mon_tmr_handle()` / `beacon_lost()` 路径承担。
6. `nw_father.c` 的 `back_trace_clk_rank()` 中条件 `(father != check_node) || (father != prefather)` 恒真场景较多；`clock_backtrack()` 用 `1 << i` 当节点 ID，与文件内其他处 node-1 索引约定不一致，疑似缺陷或有意设计，建议复核。
7. beacon / 调度 / 接入多处代码按 `ANTI_INTERFERE`、`DYN_SF_SCHDL`、`STATIC_SF_ALLOC`、`COEXIST_OPTI_EN`、`WIN32` 等宏分支编译，阅读具体行为前需先确认工程宏配置。
