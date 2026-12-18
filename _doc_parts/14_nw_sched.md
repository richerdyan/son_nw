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


