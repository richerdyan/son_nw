# Mesh 动态时隙调度流程（nw_resource_grant.c）

## 1. 帧结构基础

### 1.1 时域分层

| 层级 | 长度 | 说明 |
|------|------|------|
| 子帧 (subframe, sf) | 1 ms | 最小调度单元 |
| 无线帧 (radio frame, rf) | 10 ms = 10 sf | 编号 0~31 |
| 超帧 (super frame) | 320 ms = 32 rf | 编号累加 |
| 调度周期 (allocation period) | 80 ms = 8 rf | `ALLOCATION_FRAME_PERIOD = 8` |

### 1.2 每帧子帧划分（默认 ctrlSfConf=1）

```
rf = N  (10 ms)
| sf0 | sf1 | sf2 | sf3 | sf4 | sf5 | sf6 | sf7 | sf8 | sf9 |
|  beacon  | ctrl| ctrl|           data 区域（RU）              |
|  SF0/SF1 | SF2 | SF3 | RU0 | RU1 | RU2 | ...                 |
```

- **SF0/SF1**：beacon（每个节点按节点号周期发送，其余节点接收）
- **SF2~SF(2+ctrlSfConf)**：控制子帧，承载 MSG3、FI、join confirm 等控制消息
- **数据区**：从 `sf0Num + controlSubFrameNum` 开始，每 2 个子帧组成一个 **RU（Resource Unit）**

默认 `sf0Num=2`, `controlSubFrameNum=ctrlSfConf+1=2`，因此数据区从 SF4 开始：
- RU0 = SF4~SF5
- RU1 = SF6~SF7
- RU2 = SF8~SF9
- 每帧 3 个 RU，每个调度周期 8 帧 × 3 = 24 个 RU

## 2. 资源单元 RU 与 sfAssignMap 映射

`generate_resourceUnitMapTable()` 建立 RU 到 (rf, sf) 的映射：

```c
resourceUnitMapTable.resourceUnitPos[ruIdx] = {
    .frameNum      = 0..7,        // 在调度周期内的帧号
    .firstSubFrame = 4/6/8,       // RU 起始子帧
    .numOfSubFrame = 2             // 每个 RU 固定 2 sf
};
```

`update_tx_rx_sf_schdl()` 把每个 RU 的状态（free/pre-allocated/allocated）展开到 32 帧的 `sfAssignMap`：

- 同一 RU 在 32 帧内重复 4 次（`32 / 8 = 4`），保证周期性资源。
- `busy=2` 且 `srcNodeId==myNodeId` → `SF_TX_DATA`, `nodeId=dstNodeId`
- `busy=2` 且 `srcNodeId!=myNodeId` → `SF_RX_DATA`, `nodeId=srcNodeId`
- `busy=1` 且 `srcNodeId==myNodeId` → `SF_NO_ACTION`（本节点预占但尚未 confirm，不实际发送）
- `busy=1` 且 `srcNodeId!=myNodeId` → `SF_RX_DATA`, `nodeId=srcNodeId`（监听邻居是否发送）
- `busy=0` → `SF_NO_ACTION`
- （注1）u8  action;///< 0: no action; 1: rx data; 2: tx data; 3: search beacon(detect pss) 4: tx beacon with pss(sf0); 5: otx - （注2）beacon(sf1); 6: rx beacon; 7: tx ctrl data;
- （注2）nodeId;///< when rx, nodeId is rxed; when tx, nodeId is destination node Id. 0x3f is broadcast Id.

> 控制子帧数量：`controlSubFrameNum = ctrlSfConf + 1`。默认 `ctrlSfConf = 1`，所以控制子帧为 SF2/SF3 共 2 个。控制子帧在 `sfAssignMap` 中用 `action=SF_TX_DATA` 且 `nodeId=0xff` 表示本节点发送控制消息，其他节点对应位置为 `SF_RX_DATA`。
   

## 2.1 数据需求上报：`TX_NW_DATA_BYTE_DEMAND_REQ`

### 2.1.1 消息结构

`TX_NW_DATA_BYTE_DEMAND_REQ` 携带每个目的邻居的字节需求：

```c
typedef struct
{
    u8    dstNodeId;   // 目的邻居节点
    u8    type;        // 0: 增量；1: 总量（覆盖之前请求）
    u16   retxNum;     // 重传次数
    u32   byteNum;     // 字节数
}byte_request_t;
```

`type` **不是用来判别调度周期**的，它只决定 NW 如何累加 `tatalDemandDataByteNum`：

| type | 含义 | NW 处理 |
|------|------|---------|
| 0 | 增量上报 | `tatalDemandDataByteNum += byteNum` |
| 1 | 总量上报 | `tatalDemandDataByteNum = byteNum` |

当前 `reportMacTput()` 中固定使用 `type = 0`（增量）。

### 2.1.2 上报触发时机

TxMAC 在 `reportMacTput()`（`mac/src/tx_mac_task.c:2067`）中构造并发送该消息。触发位置有两处：

| 模式 | 触发消息 | 是否发送 `TX_NW_DATA_BYTE_DEMAND_REQ` | 说明 |
|------|---------|--------------------------------------|------|
| 非 `DYN_SF_SCHDL` | `L1C_TXMAC_TTI_IND`（每 TTI） | 是 | 每个 TTI 都调用 `reportMacTput()`，按字节周期上报 |
| `DYN_SF_SCHDL` | `L1C_TXMAC_TTI_IND` / `L1C_TX_SF_TX_IND` | 否 | `reportMacTput()` 被 `#ifndef DYN_SF_SCHDL` 屏蔽 |

由于 `REPORT_TPUT_DIFF = 2`、`MAX_TPUT_NUM = 4`，`reportMacTput()` 实际读取的是 **2 个槽位之前** 的统计值，因此存在约 20 ms 的上报延迟。

### 2.1.3 三种调度模式对比

| 模式 | 使用的资源请求消息 | 触发周期 | 资源分配方式 |
|------|-------------------|---------|-------------|
| 非 `DYN_SF_SCHDL` | `TX_NW_DATA_BYTE_DEMAND_REQ` | 每个 TTI（1 ms） | NW 按需求周期性分配 |
| `DYN_SF_SCHDL` | `TX_NW_SF_REQ` | master 在 rf=13/29，即 **160 ms** | master 集中式分配 |
| `DYNAMIC_SF_ALLOC`（当前 mesh） | `TX_NW_DATA_BYTE_DEMAND_REQ` | 每个 TTI（1 ms）上报 | NW 每 **80 ms** FI 周期统一分配 |

> 关键结论：在当前 mesh 动态调度（`DYNAMIC_SF_ALLOC`）下，**需求上报是 1 ms 级，但资源分配是 80 ms 级**。

## 2.2 初始化流程

`nw_resource_grant_init()`（`nw/src/nw_resource_grant.c:1618`）在 mesh 网络启动时一次性初始化动态调度引擎：

```c
void nw_resource_grant_init(u8 maxNodeNum)
{
    init_sfType_constant(gapNum);                    // 根据 GP 长度初始化 PHY SF 类型常量
    generate_resourceUnitMapTable(sf0Num, controlSubFrameNum);  // 建立 RU 到 (rf,sf) 映射
    init_tx_rx_sf_schdl(sf0Num, controlSubFrameNum, maxNodeNum); // 初始化 beacon/ctrl/data 子帧分配

    memset(&bandInfosOfLocalNode, 0, ...);           // 清空链路分配信息
    memset(&frameResourceInfos, 0, ...);             // 清空本地 FI
    memset(&resourceAllocateTable, 0, ...);          // 清空资源分配表

    frameResourceInfos.resourceNum = resourceUnitNum;
    frameResourceInfos.nodeIdOfFI  = myNodeId;

    nw_resource_grant_update_link_infos();           // 从 1-hop 邻居表初始化 ptpLinkValidMap
    nw_resource_grant_update_demand();               // 把当前字节需求换算为 RU 需求

    update_tx_rx_sf_schdl();                         // 刷新 sfAssignMap
}
```

- `sf0Num = 2`：固定为 2 个 beacon 子帧（SF0/SF1）
- `controlSubFrameNum = ctrlSfConf + 1`：控制子帧数
- `gapNum`：保护间隔长度，1/2/3 分别映射到 1/2/6 个 OFDM 符号
- `nw_resource_grant_update_demand()` 中当前固定使用 `mcs = 6` 计算 `byteNumOf2Sf`

## 3. 调度 Timeline（一个 80 ms 周期）

`nw_resource_grant_periodic_update()`（`nw/src/nw_resource_grant.c:1687`）在每个 80 ms 周期起点被调用，内部顺序如下：

```c
void nw_resource_grant_periodic_update(void)
{
    nw_resource_grant_update_link_infos();   // 1. 从 1-hop 邻居表更新 ptpLinkValidMap
    nw_resource_grant_update_demand();       // 2. 字节需求 → RU 需求 totalDemandDataSfNum

    update_resourceAllocateTable(NULL, 1);   // 3. 清理上一周期未更新的 1-hop/2-hop 视图
    update_frameInformation(NULL, 1);        // 4. detect冲突 / confirm预分配 / 新预分配

    send_frameInformation();                 // 5. 广播 FI（放入 TX_MAC 控制队列）
    init_frameInformation();                 // 6. 根据本地 granted/waiting RU 重建 FI
    init_resourceAllocateTable();            // 7. 根据本地 granted/waiting RU 重建 resourceAllocateTable

    update_tx_rx_sf_schdl();                 // 8. 刷新 sfAssignMap
}
```

### 3.1 一个完整周期

```text
t=0 ms (rf=N, sf=0)    nw_resource_grant_periodic_update() 开始
                       ├── 更新 ptpLinkValidMap（1-hop 邻居）
                       ├── 字节需求 → RU 需求 totalDemandDataSfNum
                       ├── update_resourceAllocateTable_befSendFI(): 清旧 1-hop/2-hop 视图
                       ├── detect_resource_conflict(): 检测已分配 RU 是否被邻居覆盖
                       ├── confirm_preAllocate_resource(): 上一周期预分配无冲突则 busy=1→2
                       ├── preAllocate_new_resource(): 按需求搜索新的空闲 RU
                       ├── send_frameInformation(): 广播 FI
                       ├── init_frameInformation(): 用 granted/waiting RU 重建本地 FI
                       ├── init_resourceAllocateTable(): 用 granted/waiting RU 重建本地视图
                       └── update_tx_rx_sf_schdl(): 刷新 sfAssignMap

t=0~10 ms (rf=N, sf=2/3)  FI 在控制子帧发出

t=0~80 ms                邻居收到 FI，更新 resourceAllocateTable & frameResourceInfos

t=80 ms (rf=N+8, sf=0)   下一周期：检测上一周期预分配是否冲突
                         无冲突 → busy=1→2 正式占用
                         有冲突 → 释放，重新预分配
```

### 3.2 `init_frameInformation()` 和 `init_resourceAllocateTable()` 的作用

`send_frameInformation()` 把当前 FI 发出后，本地 FI 结构 `frameResourceInfos` 和控制表 `resourceAllocateTable` 需要重置为只反映本节点当前实际占用（granted + waiting）的状态，而不是上一周期广播出去的临时状态。这样下一周期重新从"本节点视角"开始：

- **`init_frameInformation()`**：遍历本节点所有链路的 `resourceOfUsedMap`（granted）和 `resourceOfWaitUsedMap`（waiting），把对应 RU 在 `frameResourceInfos` 中标记为 `busy=2` 或 `busy=1`。
- **`init_resourceAllocateTable()`**：同样遍历本节点的 granted/waiting RU，在 `resourceAllocateTable` 中标记 `busy=2/1`、`nodeId=myNodeId`、`newFlag=1`。

## 3.3 随机 RU 搜索起点

为避免多个节点同时从 RU 0 开始扫描、导致前半段 RU 过度拥挤，搜索起点按源/目的节点 ID 打散：

```c
resourceIdx = (u8)(((myNodeId + dstNodeId) * 7U) % (u8)resourceUnitNum);
```

- `myNodeId`：本节点 A 的 ID
- `dstNodeId`：目的邻居 B 的 ID
- 7 与常见 `resourceUnitNum`（8/16/24/32）均互质，能把不同链路的起点均匀分散到整个 RU 空间。

例如 `resourceUnitNum=24`：
- A→B：`((1+2)*7) % 24 = 21`，从 RU21 开始扫描
- A→C：`((1+3)*7) % 24 = 4`，  从 RU4 开始扫描
- 需求超过 1 个 RU 时继续向后循环，直到扫描完全部 RU。

## 4. 单个 RU 的状态转换

```mermaid
stateDiagram-v2
    [*] --> Free : 初始化
    Free --> PreAllocated : 本节点有数据需求且 RU 空闲
    PreAllocated --> Allocated : 下一周期无邻居冲突（confirm）
    PreAllocated --> Free : 邻居也预分配/占用该 RU（conflict）
    Allocated --> Free : 数据发送完成 / 需求下降（release）
```

- **Free (busy=0)**：无节点占用。
- **Pre-allocated (busy=1)**：本节点在 FI 中声明意图占用，但尚需等待一个周期确认是否有冲突。
- **Allocated (busy=2)**：经过一周期 FI 广播后确认无冲突，正式占用。

## 5. 调度主流程图

```mermaid
flowchart TD
    A[MAC 产生 TX_NW_DATA_BYTE_DEMAND_REQ] --> B[nw_data_demand_req_hdl]
    B --> C[累计 tatalDemandDataByteNum]
    C --> D[换算为 totalDemandDataSfNum RU数]
    E[每 80ms 周期起点 rf%8==0 sf==0] --> F[nw_resource_grant_periodic_update]
    F --> G[更新 ptpLinkValidMap]
    G --> H[update_resourceAllocateTable 清旧标志 + 清 2-hop 视图]
    H --> I[detect_resource_conflict]
    I --> J[confirm_preAllocate_resource 检查 1-hop + 2-hop]
    J --> K[preAllocate_new_resource 随机起点搜索空闲 RU]
    K --> L[send_frameInformation 广播 FI + twoHopBitmap]
    L --> M[init_frameInformation]
    M --> N[init_resourceAllocateTable]
    N --> O[update_tx_rx_sf_schdl 刷新 sfAssignMap]
    O --> P[MAC/L1C 按 sfAssignMap 收发]
    Q[RxMac 收到 NW_BANDWIDTH_FI] --> R[RX_NW_BANDWIDTH_FI_RX_IND]
    R --> S[nw_resource_grant_fi_rx_hdl]
    S --> T[更新 resourceAllocateTable、frameResourceInfos 和 twoHopNodeMap]
```

## 6. 分布式握手：Announce / Confirm / Release

当前实现没有独立的握手消息，而是借助 FI 广播完成分布式协商：

| 阶段 | 本地动作 | FI 中标记 | 邻居行为 |
|------|----------|-----------|----------|
| **Announce** | 节点 A 需要给 B 发数据，搜索空闲 RU | `busy=1, src=A, dst=B` | 邻居收到 FI 后在 resourceAllocateTable 中标记该 RU 被 A 预占 |
| **Confirm** | 下一周期发现该 RU 无 1-hop 且无 2-hop 占用 | `busy=2, src=A, dst=B` | 邻居更新为 A 正式占用 |
| **Release** | 数据发完或需求下降 | `busy=0` | 邻居释放该 RU 视图 |

### 6.1 2-hop 视图传播

为抑制隐藏终端，FI 消息额外携带每个 RU 的 **2-hop 占用位图** `twoHopBitmap[32]`：

- **发送 FI 时**：节点把自己听到的 1-hop 声明者集合广播出去。
  ```c
  pFImsg->frameResourceInfos.twoHopBitmap[idx] = resourceAllocateTable[idx].reportFiNodeMap;
  ```
- **接收 FI 时**：发送者是本节点的 1-hop 邻居，因此发送者自己的 bit 不属于 2-hop，需要排除；剩余 bit 就是 2-hop 占用者。
  ```c
  twoHopMap = pMsg->twoHopBitmap[i] & ~(1L << (nodeIdOfFI - 1));
  pResourceAllocateStatus->twoHopNodeMap |= twoHopMap;
  ```

这样每个节点维护的 `resourceAllocateTable` 同时包含：
- `busy/nodeId`：1-hop 视图（谁直接占用了该 RU）
- `twoHopNodeMap`：2-hop 视图（哪些节点被邻居报告占用该 RU）

### 6.2 冲突示例

```text
拓扑：A ←→ B ←→ C（A 与 C 互为 2-hop）

周期 0:
  节点 A: 预占 RU5 (busy=1)
  节点 C: 也预占 RU5 (busy=1)
  节点 B 同时收到 A 和 C 的 FI

周期 8:
  A 收到 B 的 FI，其中 twoHopBitmap[RU5] 包含 C
  → A 发现 RU5 有 2-hop 占用，放弃 RU5
  C 同理放弃 RU5
  两者重新选择不冲突的 RU
```

> 说明：该机制把冲突检测范围从 1-hop 扩展到 2-hop，等效于 MfTDMA 的 2-hop 复用约束。`SUPPORT_PTP_OPTIMIZE` 仍保持关闭，2-hop 通过新增的 bitmap 字段实现。

## 7. 多跳示例：A → B → C

假设静态路由已建立：A 到 C 的下一跳是 B，B 到 C 的下一跳是 C。

### 7.1 数据需求产生

1. A 的上层有到 C 的数据包。
2. 路由表告诉 A：到 C 的下一跳是 B。
3. TxMAC 向 NW 发送 `TX_NW_DATA_BYTE_DEMAND_REQ`，`dstNodeId = B`（不是 C）。
4. 同理，B 收到后需要转发给 C，产生 `dstNodeId = C` 的需求。

> 关键：`nw_resource_grant.c` 中 `ptpLinkValidMap` 只包含 1-hop 邻居，因此 `preAllocate_new_resource()` 只给 B 和 C 分配 RU，不会给非直连的 C（从 A 视角）分配。

### 7.2 时序图

```mermaid
sequenceDiagram
    participant A
    participant B
    participant C

    Note over A,B,C: 周期 0 (rf=N, sf=0)
    A->>A: nw_resource_grant_periodic_update
    A->>A: 预占 RU_A→B
    A->>B: FI (RU_A→B busy=1)

    B->>B: nw_resource_grant_periodic_update
    B->>B: 预占 RU_B→C
    B->>A: FI (RU_B→A? 无)
    B->>C: FI (RU_B→C busy=1)

    C->>C: nw_resource_grant_periodic_update
    C->>B: FI (RU_C→B? 无)

    Note over A,B,C: 周期 8 (rf=N+8, sf=0)
    B->>B: 收到 A 的 FI，确认 RU_A→B 无冲突
    A->>A: busy=1→2 正式占用 RU_A→B
    C->>C: 收到 B 的 FI，确认 RU_B→C 无冲突
    B->>B: busy=1→2 正式占用 RU_B→C

    Note over A,B,C: 后续周期
    A->>B: 在 RU_A→B 上发送数据
    B->>C: 在 RU_B→C 上转发数据
```

## 8. 与 MfTDMA 的对比

| 特性 | 当前实现 | 完整 MfTDMA |
|------|----------|-------------|
| 信息广播 | FI 消息（含 2-hop bitmap） | Beacon + FI |
| 握手 | 无显式握手，靠 FI 广播 | Announce/Confirm/Release |
| 冲突检测范围 | 2-hop | 2-hop（含邻居的邻居视图） |
| 资源释放 | 本地根据需求释放 | 显式 Release 广播 |
| 搜索起点 | 按节点 ID 随机打散 | 通常随机或 hash |
| 抖动抑制 | 无 | 迟滞策略 |

## 9. FI 周期与节点数、控制子帧数的关系

FI 周期不是独立可调的参数，它受**节点数**、**每帧控制子帧数**和**FI 消息大小**共同约束。

### 9.1 控制子帧是 FI 的物理载体

默认帧结构：

```text
rf = N (10 ms)
| SF0 | SF1 | SF2 | SF3 | SF4~SF9 |
| beacon | ctrl | ctrl | data (RU) |
```

- `sf0Num = 2`：SF0/SF1 用于 beacon
- `controlSubFrameNum = 2`：SF2/SF3 用于控制消息
- 每帧只有 **2 个控制子帧**，每个 1 ms

FI 消息通过 `send_frameInformation()` 放入 MAC 控制队列，最终在控制子帧发出。

### 9.2 理论最小 FI 周期

每个节点必须在一个 FI 周期内广播一次自己的 FI，否则邻居无法及时更新资源视图。

假设：
- N 个节点
- 每帧 C 个控制子帧（默认 C=2）
- FI 周期为 T ms

一个 FI 周期内的控制子帧总数为：

```text
控制子帧总数 = (T / 10) × C
```

要让每个节点至少发一次 FI，粗略需要：

```text
(T / 10) × C ≥ N   →   T ≥ N × 10 / C
```

代入默认值 C=2：

| 节点数 N | 理论最小 FI 周期 |
|---------|----------------|
| 4 | 20 ms |
| 8 | 40 ms |
| 16 | 80 ms |
| 32 | 160 ms |

> 例子：8 个节点时，FI 周期降到 20 ms 不够用，因为 20 ms 只有 4 个控制子帧，少于 8 个节点各发一次 FI 的需求。

### 9.3 实际控制子帧分配

`init_tx_rx_sf_schdl()`（`nw/src/nw_resource_grant.c:1195`）中，控制子帧按节点号轮询预分配：

```c
curNodeId = (controlFrameIdx + nodeNumAdj/2) % nodeNumAdj + 1;
```

每个节点在每帧中有一个"偏好"的控制子帧。但 FI 作为广播消息，并不严格绑定到节点专属控制子帧，而是通过 MAC 控制队列竞争任何可用的控制子帧。因此实际控制能力比纯轮询更灵活，但上限仍由每帧控制子帧总数决定。

### 9.4 FI 消息大小进一步压缩空间

加入 2-hop bitmap 后，FI 消息增大：

```text
原始 FI 大小 ≈ 4 + 32 × 4 = 132 字节
加入 twoHopBitmap[32] 后 ≈ 132 + 128 = 260 字节
```

8 个节点、20 ms 周期时，控制信道负载：

```text
FI 总负载 = 8 × 260 = 2080 字节 / 20 ms = 104 字节/ms
```

20 ms 内只有 4 个控制子帧。即使每个控制子帧能承载 200~300 字节，也刚刚够发 FI，但还要考虑 join confirm、ARQ 反馈等其他控制消息以及头部开销。

### 9.5 缩短 FI 周期的其他限制

| 因素 | 影响 |
|------|------|
| 控制信道容量 | N 越大、周期越短，单位时间内 FI 消息越多，越容易拥塞 |
| 邻居处理开销 | 每周期要接收 N 个 FI 并更新 `resourceAllocateTable`，周期越短 CPU 负担越重 |
| 2-hop 视图收敛 | 周期短有利于快速发现冲突，但需要收到 N 个 FI 才能形成完整视图 |
| confirm 延迟 | FI 周期必须 ≥ 一个完整的"发送-接收-再发送"周期，否则无法 confirm |

### 9.6 如果一定要降到 20 ms，需要同时调整什么

对于 8 节点、20 ms FI 周期，必须：

1. **增加控制子帧数量**：把 `controlSubFrameNum` 从 2 增加到 4 或 6，代价是数据区 RU 减少、吞吐量下降。
2. **减小 FI 消息大小**：压缩 2-hop bitmap，比如只携带关键 RU 的 bitmap。
3. **限制 FI 发送节点**：只有活跃节点（有数据需求的节点）才发 FI，减少控制信道负载。
4. **提高控制信道 MCS**：用更高阶 MCS 在 1 ms 控制子帧内传更多字节，但可能影响空口兼容性。

## 10. 当前局限与后续改进点

1. **无显式 Release 消息**：资源释放只靠本地 FI 更新，邻居需等待收到新 FI 才能感知，收敛慢。
2. **需求抖动**：详见 10.1 节。
3. **FI 与控制消息竞争**：详见 10.2 节。
4. **MCS 固定为 6**：`nw_resource_grant_update_demand()`（`nw/src/nw_resource_grant.c:1580`）中固定使用 `mcs = 6` 计算 `byteNumOf2Sf`，没有根据链路 CQI 选择 MCS，字节→RU 换算偏保守。强链路本可以用更高 MCS 减少 RU 需求。
5. **2-hop bitmap 大小**：每个 FI 增加 128 字节（32 RU × 4 字节），控制子帧负载变大，高节点密度时需评估控制信道容量。
6. **预分配 RU 不能立即发送**：`busy=1` 的 RU 在 `sfAssignMap` 中映射为 `SF_NO_ACTION`（srcNodeId==myNodeId 时），必须经过一周期 confirm 成 `busy=2` 后才能发送。这导致新数据到达后平均需要等待约 40~80 ms 才能实际发送。
7. **1-hop 邻居变化未显式处理**：`nw_resource_grant_update_link_infos()` 直接从 1-hop 邻居表更新 `ptpLinkValidMap`，如果邻居突然掉线，已分配给该邻居的 RU 要等到 `detect_resource_conflict()` 或需求下降时才会释放，期间造成资源浪费。
8. **未区分业务优先级**：所有 PTP 链路使用相同的迟滞参数，高优先级业务（如控制信令）和低优先级业务（如背景下载）没有差异化调度策略。

### 10.1 需求抖动（demand jitter）

#### 10.1.1 什么是需求抖动

`totalDemandDataSfNum` 由 `tatalDemandDataByteNum / byteNumOf2Sf` 向上取整得到。业务流量的微小波动会导致需求在每个 80 ms 周期之间跳变：

```text
周期 0: 需求 1500 字节 → ceil(1500/600) = 3 个 RU
周期 1: 需求 1200 字节 → ceil(1200/600) = 2 个 RU
周期 2: 需求 1800 字节 → ceil(1800/600) = 3 个 RU
周期 3: 需求 1000 字节 → ceil(1000/600) = 2 个 RU
```

虽然平均需求稳定在 2~3 个 RU，但每个周期都严格按当前需求重新分配，就会出现频繁抢占/释放。

#### 10.1.2 需求抖动的负面影响

| 影响 | 说明 |
|------|------|
| RU 频繁抢占/释放 | 上一周期刚 confirm 的 RU，下一周期因需求下降被释放，再下一周期又要重新预分配 |
| FI 位图剧烈变化 | 每个 FI 周期 `busy` 位图变化大，控制信道开销增加，邻居视图不稳定 |
| 发送机会不连续 | MAC 刚刚适配在某个 RU 上发送数据，下一周期该 RU 丢失，需重新调度 |
| 端到端时延抖动 | 资源不稳定导致排队时延呈现 80 ms 级别的跳变 |
| 冲突概率增加 | 频繁预分配新 RU，每个新 RU 都要经过 announce→confirm，confirm 失败率上升 |
| 能量效率下降 | 频繁发送 FI、频繁切换收发状态，增加功耗 |

#### 10.1.3 好的解决办法

1. **迟滞策略（hysteresis）**
   新增 RU 的阈值设为 `demand > granted + H`，释放 RU 的阈值设为 `demand < granted - H`。例如 H=1：
   ```text
   当前 granted=2
   demand=3 时不增（3 ≤ 2+1）
   demand=4 时增到 3
   demand=1 时减到 1
   ```
   这样需求在 2~3 之间小幅波动时，RU 数保持稳定。

2. **滑动平均/指数平滑**
   不用当前周期瞬时需求，而是用历史需求的滑动平均值：
   ```c
   smoothedDemand = α * currentDemand + (1-α) * smoothedDemand;
   ```
   α 取 0.3~0.5，可显著平滑突发流量。

3. **最小保留资源（min grant）**
   为每条活跃链路维持至少 1 个 RU，避免从零开始。只有当链路长时间无数据时才完全释放。

4. **增量调整（step=1）**
   每个周期最多只增减 1 个 RU，而不是一次性补齐差额。这样即使需求突变，资源也是渐进变化。

5. **释放延迟（release hold-off）**
   需求下降后不立即释放 RU，而是等待 2~3 个周期确认需求真的下降。适合突发型业务。

6. **按优先级区分策略**
   高优先级业务使用更激进的分配策略（快速增加、慢速释放），低优先级业务使用更保守策略。

7. **双阈值/积压感知策略**
   设置两级门限：小幅波动使用迟滞保持稳定，大幅偏离（说明有严重积压）时快速增加 RU 清空 buffer。这是当前代码采用的策略。

#### 10.1.4 已实现的代码策略

当前代码已在 `nw/src/nw_resource_grant.c` 中实现**迟滞 + 增量调整 + 积压加速 + 优先释放 waiting RU** 的组合策略。

**新增宏定义**（`nw/src/nw_resource_grant.c`）：

```c
#define DEMAND_JITTER_HYSTERESIS           (1)   // 正常迟滞门限
#define DEMAND_JITTER_MAX_STEP             (1)   // 正常模式下每周期最大调整 1 个 RU
#define DEMAND_JITTER_BACKLOG_THRESH       (2)   // 积压判定门限：需求超过分配 2 个 RU
#define DEMAND_JITTER_BACKLOG_MAX_STEP     (2)   // 积压模式下每周期最大调整 2 个 RU
```

**核心逻辑在 `preAllocate_new_resource()`**：

```c
waitingNum     = pBandInfosOfLink->waitingForGrantResourceUnitNum;
allocatedTotal = grantedNum + waitingNum;
demandDiff     = (s16)totalDemandNum - (s16)allocatedTotal;

if(demandDiff > DEMAND_JITTER_BACKLOG_THRESH){
    // 积压模式：需求远超当前分配，快速增加 RU 清积压
    number = (u8)demandDiff;
    if(number > DEMAND_JITTER_BACKLOG_MAX_STEP) number = DEMAND_JITTER_BACKLOG_MAX_STEP;
    search_available_resource(linkId+1, 0, number);
}else if(demandDiff > DEMAND_JITTER_HYSTERESIS){
    // 正常迟滞模式：需求略超当前分配，缓慢增加 RU 保稳定
    number = (u8)(demandDiff - DEMAND_JITTER_HYSTERESIS);
    if(number > DEMAND_JITTER_MAX_STEP) number = DEMAND_JITTER_MAX_STEP;
    search_available_resource(linkId+1, 0, number);
}else if(demandDiff < -DEMAND_JITTER_HYSTERESIS){
    // 释放模式
    number = (u8)(-demandDiff - DEMAND_JITTER_HYSTERESIS);
    if(number > DEMAND_JITTER_MAX_STEP) number = DEMAND_JITTER_MAX_STEP;
    release_resource_with_jitter(linkId+1, number);
}
// else: 需求在 [allocated-1, allocated+1] 范围内，保持不变
```

**新增 `release_resource_with_jitter()` 辅助函数**：

释放 RU 时，先取消还在等待确认（pre-allocated）的 RU，避免把已经 confirm 的资源立即释放；如果 waiting RU 不够，再释放 granted RU。

**效果举例（考虑累计字节/积压）**：

假设每个 RU 承载 600 字节，`tatalDemandDataByteNum` 是累计待发送字节数：

| 周期 | 新到字节 | 累计待发送字节 | 需求 RU | allocated | 模式 | 动作 |
|------|---------|---------------|--------|-----------|------|------|
| 0 | 1500 | 1500 | 3 | 0 | 积压 | 差值 3 > 2，新增 2 → allocated=2 |
| 1 | 300 | 900+300=1200 | 2 | 2 | 迟滞 | 差值 0，保持 |
| 2 | 1800 | 600+1800=2400 | 4 | 2 | 积压 | 差值 2，新增 2 → allocated=4 |
| 3 | 200 | 0+200=200 | 1 | 4 | 释放 | 差值 -3 < -1，释放 1 → allocated=3 |
| 4 | 100 | 0 | 0 | 3 | 释放 | 差值 -3 < -1，释放 1 → allocated=2 |
| 5 | 0 | 0 | 0 | 2 | 释放 | 差值 -2 < -1，释放 1 → allocated=1 |

> 说明：周期 0 需求 3 RU 而 allocated=0，差值 3 超过 `BACKLOG_THRESH=2`，直接进入积压模式新增 2 个 RU，而不是只新增 1 个，从而更快清空 MAC buffer。周期 1 虽然新到字节只有 300，但由于上一周期还有 900 字节没发完，累计需求仍为 2 RU，allocated=2 刚好匹配，保持稳定。

**三个工作模式总结**：

| 需求差 `demandDiff` | 模式 | 行为 |
|-------------------|------|------|
| `diff > BACKLOG_THRESH` | 积压加速 | 快速增加 RU，最多 `BACKLOG_MAX_STEP` |
| `HYSTERESIS < diff ≤ BACKLOG_THRESH` | 正常迟滞 | 缓慢增加 RU，最多 `MAX_STEP` |
| `-HYSTERESIS ≤ diff ≤ HYSTERESIS` | 稳定保持 | 不调整，避免抖动 |
| `diff < -HYSTERESIS` | 释放 | 缓慢释放 RU，最多 `MAX_STEP` |

> 注：`DEMAND_JITTER_HYSTERESIS`、`DEMAND_JITTER_MAX_STEP`、`DEMAND_JITTER_BACKLOG_THRESH`、`DEMAND_JITTER_BACKLOG_MAX_STEP` 可根据业务特征调整。例如视频业务可把 `BACKLOG_MAX_STEP` 调大以快速响应码率突增，而物联网小数据业务可保持所有 step=1。

### 10.2 FI 与控制消息竞争

#### 10.2.1 控制子帧承载哪些消息

`fillControlSdu()`（`mac/src/tx_mac_task.c:4235`）遍历 `nw_sdu_type_t` 枚举，把所有 NW 层控制消息按优先级放入控制子帧。这些消息包括（`nw/inc/nw_buffer.h:30`）：

| 消息类型 | 说明 |
|---------|------|
| `NW_RANDOM_ACCESS_REQUEST` | 随机接入请求 |
| `NW_RANDOM_ACCESS_RESPONSE` | 随机接入响应 |
| `NW_JOIN_IN_NW_REQUEST` | 入网请求 |
| `NW_JOIN_IN_NW_CONFIRM` | 入网确认 |
| `NW_BANDWIDTH_REQUEST` | 带宽请求（DYN_SF_SCHDL） |
| `NW_BANDWIDTH_GRANT` | 带宽授权（DYN_SF_SCHDL） |
| `NW_BANDWIDTH_CONFIRM` | 带宽确认 |
| `NW_BANDWIDTH_USED_UPDATE` | 带宽使用更新 |
| `NW_BANDWIDTH_FI` | 帧信息（DYNAMIC_SF_ALLOC） |
| `NW_ROUTE_REQUEST/RESPONSE/CONFIRM/ERROR` | 路由相关消息 |
| `NW_LINK_CONFIRM_REQUEST/RESPONSE` | 链路确认 |
| `NW_LEAVE_IND` | 离网指示 |
| `NW_HELLO` / `NW_HEART_BEAT_CHECK` | 心跳/保活 |
| `NW_ROUTE_UPDATE` / `NW_BAND_CHANGE` | 路由/频段更新 |
| `NW_TIMING_ADJUST_REQUEST` / `NW_TIMING_CALIBRATION` | 时间同步校准 |
| `NW_FATHER_LOST_UPDATE` / `NW_FATHER_LOST_UPDATE_ACK` | 父节点丢失更新 |
| `NW_MTC_NET_CONGESTIION_IND` / `NW_MTC_ROUTE_NEGO_MSG` | MTC 相关 |

#### 10.2.2 竞争场景举例

场景：网络刚启动，多个节点同时尝试入网。

```text
rf=N, sf=2/3 控制子帧
├── 节点 A 的 NW_JOIN_IN_NW_REQUEST
├── 节点 B 的 NW_JOIN_IN_NW_REQUEST
├── 节点 C 的 NW_JOIN_IN_NW_CONFIRM
├── 节点 A 的 NW_BANDWIDTH_FI
└── 节点 B 的 NW_BANDWIDTH_FI
```

如果多个 join request 和 FI 同时排队，而每个控制子帧只能承载有限字节（取决于控制信道容量），就会出现：
- FI 被推迟到下一个控制子帧发送；
- 入网确认延迟；
- 新节点在还没收到 FI 的情况下就开始发送数据，增加冲突。

#### 10.2.3 缓解办法

1. **FI 独立发送或高优先级队列**
   给 FI 设置更高优先级，确保每个周期至少能发一次，其他非紧急控制消息可延迟。

2. **控制子帧数量动态调整**
   入网阶段或高负载时临时增加 `controlSubFrameNum`，稳定后减少。

3. **控制消息合并/压缩**
   多个小控制消息合并到一个 SDU 中；对 FI 中的空闲 RU 使用压缩编码。

4. **错峰发送 FI**
   不是所有节点都在周期起点发 FI，而是按节点 ID 分散到周期内不同帧，降低单帧控制信道峰值。

5. **限制非关键控制消息频率**
   例如心跳、路由更新等可以降低周期，优先保证 FI、join confirm 等关键消息。

## 11. 关键代码路径索引

| 功能 | 文件 | 函数/位置 |
|------|------|-----------|
| 字节需求上报 | `mac/src/tx_mac_task.c` | `reportMacTput()` |
| 吞吐量统计更新 | `mac/src/tx_mac_task.c` | `updateMacTput()` / `updateMacReTput()` / `updateMacTputArqRpt()` |
| 字节→RU 换算 | `nw/src/nw_sf_scheduler.c` | `nw_data_demand_req_hdl()` |
| 每 RU 字节数 | `nw/src/nw_sf_scheduler.c` | `nw_sf_get_byte_num_of_2sfs()` |
| 动态初始化 | `nw/src/nw_resource_grant.c` | `nw_resource_grant_init()` |
| 控制/beacon/数据子帧初始化 | `nw/src/nw_resource_grant.c` | `init_tx_rx_sf_schdl()` |
| RU 到 (rf,sf) 映射 | `nw/src/nw_resource_grant.c` | `generate_resourceUnitMapTable()` |
| 1-hop 链路视图更新 | `nw/src/nw_resource_grant.c` | `nw_resource_grant_update_link_infos()` |
| 字节需求→RU 需求 | `nw/src/nw_resource_grant.c` | `nw_resource_grant_update_demand()` |
| 周期调度 | `nw/src/nw_resource_grant.c` | `nw_resource_grant_periodic_update()` |
| FI 接收 | `nw/src/nw_resource_grant.c` | `nw_resource_grant_fi_rx_hdl()` |
| FI 发送 | `nw/src/nw_resource_grant.c` | `send_frameInformation()` |
| FI 发送后重置本地 FI | `nw/src/nw_resource_grant.c` | `init_frameInformation()` |
| FI 发送后重置本地视图 | `nw/src/nw_resource_grant.c` | `init_resourceAllocateTable()` |
| RU→sfAssignMap | `nw/src/nw_resource_grant.c` | `update_tx_rx_sf_schdl()` |
| 冲突检测/确认/预分配 | `nw/src/nw_resource_grant.c` | `detect_resource_conflict()` / `confirm_preAllocate_resource()` / `preAllocate_new_resource()` |
| 需求抖动抑制（迟滞/增量/积压/优先释放 waiting） | `nw/src/nw_resource_grant.c` | `preAllocate_new_resource()` / `release_resource_with_jitter()` |
| 空闲 RU 搜索（含随机起点 + 2-hop 判据） | `nw/src/nw_resource_grant.c` | `search_available_resource()` |
| 2-hop bitmap 发送填充 | `nw/src/nw_resource_grant.c` | `send_frameInformation()` |
| 2-hop bitmap 接收解析 | `nw/src/nw_resource_grant.c` | `update_resourceAllocateTable_rcvFI()` |
| FI 空口分发 | `mac/src/rx_mac_task.c` | `get_networkSduType()` |
| FI 消息处理 | `nw/src/nw_task.c` | `case RX_NW_BANDWIDTH_FI_RX_IND` |
| 周期触发 | `nw/src/nw_access.c` | `done_for_currsf()` |
