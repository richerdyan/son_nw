# nw_resource_grant_mftdma.c 状态机、调用关系与 RU 判别过程

> 分析对象：`nw/src/nw_resource_grant_mftdma.c`
>
> 启动宏：`DYNAMIC_SF_ALLOC_MFTDMA`
>
> 本文描述当前代码的实际实现。该方案在现有 RU 时间资源上移植 MfTDMA 的 TX 提议、RX 选择、双方确认和 TX/RX 分向复用机制；当前空口没有独立频点槽接口，因此没有新增频率维度。

## 1. 实现接入关系

`nw/inc/nw_config.h` 中定义：

```c
#define DYNAMIC_SF_ALLOC_MFTDMA
```

该宏同时启用兼容的 `DYNAMIC_SF_ALLOC`，从而复用已有 FI 消息、MAC 控制队列和 NW 调用入口。

原始 `nw_resource_grant.c` 在 MfTDMA 宏下不再编译原算法，而是在文件末尾包含：

```c
#include "nw_resource_grant_mftdma.c"
```

对外保持三个统一接口：

```c
void nw_resource_grant_init(u8 maxNodeNum);
void nw_resource_grant_fi_rx_hdl(void *msgBody);
void nw_resource_grant_periodic_update(void);
```

因此，上层 Beacon、NW 周期任务和 FI 接收任务不需要区分原调度器与 MfTDMA 调度器。

## 2. 核心数据结构

### 2.1 本地 RU 状态

每个 RU 对应一个 `mftdmaLocalSlot_t`：

```c
typedef struct
{
    mftdmaSlotState_t state;
    u8 srcNodeId;
    u8 dstNodeId;
    u8 age;
}mftdmaLocalSlot_t;
```

定义位置：`nw/src/nw_resource_grant_mftdma.c:54-69`。

各字段含义：

| 字段 | 含义 |
|------|------|
| `state` | 本地 RU 的协商和确认状态 |
| `srcNodeId` | 该 RU 上数据发送节点 |
| `dstNodeId` | 该 RU 上数据接收节点 |
| `age` | 以 FI 调度周期计数的存活时间，用于提案超时和 RX 失活释放 |

本地状态数组：

```c
static mftdmaLocalSlot_t mftdmaLocalSlots[MAX_RESOURCE_UNIT_NUM];
```

一个本地 RU 同时只能处于一种状态，因此同一节点不能在同一个 RU 上既 TX 又 RX。

### 2.2 本地 TX 链路授权信息

`mftdmaBandInfos` 按目的节点保存本节点发起的 TX 资源：

| 字段 | 含义 |
|------|------|
| `resourceOfWaitUsedMap` | 已提议、尚未被接收端选择的 TX RU |
| `resourceOfUsedMap` | 已被接收端选择、可以发送的 TX RU |
| `waitingForGrantResourceUnitNum` | TX_PROPOSED 数量 |
| `grantedResourceUnitNum` | TX_CONFIRMED 数量 |
| `ptpLinkValidMap` | 当前一跳邻居形成的有效 PTP 链路集合 |

RX 状态不在这套链路位图中，而是直接保存在 `mftdmaLocalSlots`。

### 2.3 外部方向占用信息

每个 RU 维护两个节点位图：

```c
static u32 mftdmaExternalTxMap[MAX_RESOURCE_UNIT_NUM];
static u32 mftdmaExternalRxMap[MAX_RESOURCE_UNIT_NUM];
```

含义为：

- `mftdmaExternalTxMap[r]`：local 从收到的 FI 中得知，哪些外部节点在 RU r 上作为发送端；
- `mftdmaExternalRxMap[r]`：local 从收到的 FI 中得知，哪些外部节点在 RU r 上作为接收端。

位图中的 bit `nodeId-1` 对应一个节点。合并 FI 时会清除 local 自身 bit，避免自报告形成伪冲突。

这两个位图是 RU 判别和暴露节点复用的核心。

### 2.4 外部节点与冲突节点示例

**外部节点是相对于 local 节点而言的：除本节点以外，通过直接 FI 或转发 FI 出现在当前资源视图中的其他节点。** 它不是“外部网络的节点”，也不只指二跳节点；一跳邻居、二跳节点和本链路对端都可以是外部节点。

#### 例 1：直接收到其他节点的 FI

```text
                 RU k 数据
             B ───────────────→ A
             │                  │
             │ FI：我是TX        │ FI：我是RX
             │ TX位图包含B       │ RX位图包含A
             ▼                  ▼
             └──────→ C ←───────┘
                      │
                      │ 拟使用RU k
                      ▼
                      D
```

以 C 为 local 节点：

```text
local节点：C
外部节点：A、B、D
```

其中，B 是 C 的一跳邻居，A 是另一条链路的接收者，D 是 C 的目的节点；它们都是 C 之外的其他节点。

C 收到 B 和 A 的 FI 后形成：

```text
C.externalTxMap[RU k] = {B}
C.externalRxMap[RU k] = {A}
```

其含义是：B 是 RU k 上的外部发送节点，A 是 RU k 上的外部接收节点。C 自己不会进入自己的外部位图，因为合并 FI 时会过滤 C 的 bit：

```c
txMap & ~mftdmaNodeBit(C);
rxMap & ~mftdmaNodeBit(C);
```

#### 例 2：通过邻居得知二跳节点

假设 C 不能直接听到 A，但能通过 B 得知 A 的确认占用：

```text
A 的FI              B 转发占用信息
A ─────────────→ B ─────────────→ C

拓扑距离：
A ←──一跳──→ B ←──一跳──→ C
A ←──────二跳──────→ C
```

对 C 来说：

```text
B：一跳外部节点
A：二跳外部节点
C：local，不属于外部节点
```

因此，“外部节点”同时涵盖一跳和通过 FI 转发得知的二跳节点，不等于二跳节点。

#### 例 3：外部节点不一定是冲突节点

假设 C 已经与 D 建立确认链路：

```text
                 RU k 数据
             C ───────────────→ D
             │                  │
             │ FI：TX=C          │ FI：RX=D
             │                  │
             └──── 双方确认 ─────┘
```

D 会广播 RX 报告，C 收到后可能形成：

```text
C.externalTxMap[RU k] = 0       // C自己的bit被过滤
C.externalRxMap[RU k] = {D}
```

D 虽然属于外部节点，但它是 C 的预期接收者，不是冲突节点。因此，C 检查自己的 `C → D` 链路时会排除 D：

```text
externalRxMap = {D}
排除目的节点D
冲突集合 = {}
```

如果此时又出现另一个接收节点 E：

```text
                 已确认链路
             C ───────────────→ D

             其他节点 ─────────→ E
                               │
                               │ FI：RX=E
                               ▼
                               C
```

则 C 的视图变成：

```text
externalRxMap[RU k] = {D, E}
排除自己的目的节点D后，冲突集合 = {E}
```

此时 E 才是需要关注的潜在冲突接收者。

总体而言：

```text
                    其他节点E
                       │ RX报告
                       ▼
 B ──TX报告──→      local C       ←──RX报告── D
                   │     │
                   │     └── 自己：不属于外部节点
                   │
                   └── A、B、D、E：只要出现在FI资源视图中，
                                  都是外部节点
```

**外部节点不等于冲突节点。** TX 侧排除自己的目的接收者后检查其他 RX；RX 侧排除自己的数据发送者后检查其他 TX。只有完成方向和链路对端筛选后，才能判断剩余节点是否构成潜在冲突。

## 3. 本地状态机与 FI 编码

### 3.1 本地五种状态

```c
MFTDMA_SLOT_FREE
MFTDMA_SLOT_TX_PROPOSED
MFTDMA_SLOT_TX_CONFIRMED
MFTDMA_SLOT_RX_SELECTED
MFTDMA_SLOT_RX_CONFIRMED
```

| 本地状态 | 所在角色 | 含义 | 实际数据动作 |
|----------|----------|------|--------------|
| `FREE` | 任意 | RU 未被本地使用 | `SF_NO_ACTION` |
| `TX_PROPOSED` | 发送端 | 已向目的节点提议该 RU，等待 RX 选择 | `SF_NO_ACTION` |
| `TX_CONFIRMED` | 发送端 | 目的节点已选择该 RU，可以发送 | `SF_TX_DATA` |
| `RX_SELECTED` | 接收端 | 已选择发送端提议的 RU，等待发送端最终确认 | `SF_RX_DATA` |
| `RX_CONFIRMED` | 接收端 | 已收到发送端确认，RX 链路完全建立 | `SF_RX_DATA` |

注意：`RX_SELECTED` 虽然没有收到最终确认，但已经映射为 `SF_RX_DATA`，用于等待发送端的数据或后续确认。

### 3.2 FI 中四种 busy 编码

```c
MFTDMA_FI_FREE         = 0
MFTDMA_FI_TX_PROPOSED  = 1
MFTDMA_FI_CONFIRMED    = 2
MFTDMA_FI_RX_SELECTED  = 3
```

本地状态到 FI 的映射：

| 本地状态 | FI `busy` | FI `srcNodeId/dstNodeId` |
|----------|-----------|---------------------------|
| `FREE` | 0 | 不使用 |
| `TX_PROPOSED` | 1 | 本节点 → 目的节点 |
| `RX_SELECTED` | 3 | 提案发送者 → 本节点 |
| `TX_CONFIRMED` | 2 | 本节点 → 目的节点 |
| `RX_CONFIRMED` | 2 | 数据发送者 → 本节点 |

`busy=2` 同时表示 TX 和 RX 的确认状态，必须结合 `nodeIdOfFI` 判断：

- `nodeIdOfFI == srcNodeId`：FI 由数据发送端发出，是 TX 确认；
- `nodeIdOfFI == dstNodeId`：FI 由数据接收端发出，是 RX 确认。

### 3.3 状态转换总图

```text
发送端：
FREE
  │ 本地有数据需求，RU通过TX候选判别
  ▼
TX_PROPOSED
  │ 收到目的节点的RX_SELECTED，且其他RX冲突集合为空
  ▼
TX_CONFIRMED
  │ 后续周期持续广播TX确认
  ▼
保持TX_CONFIRMED

接收端：
FREE
  │ 收到发给本节点的TX_PROPOSED，RU通过RX选择判别
  ▼
RX_SELECTED
  │ 收到发送端的TX_CONFIRMED
  ▼
RX_CONFIRMED
  │ 后续收到发送端确认则刷新age
  ▼
保持RX_CONFIRMED

退出路径：
TX_PROPOSED  ──超时或外部RX冲突──> FREE
TX_CONFIRMED ──其他RX冲突/需求下降/链路失效──> FREE
RX_SELECTED  ──超时或其他TX冲突──> FREE
RX_CONFIRMED ──超时/其他TX冲突/链路失效──> FREE
```

## 4. 总体调用关系

### 4.1 初始化调用链

```text
Beacon/节点信息触发
    └─ nw_resource_grant_init()
         ├─ 清空本地链路、RU和外部TX/RX位图
         ├─ mftdmaInitSfTypes()
         ├─ mftdmaGenerateRuMap()
         │    └─ 建立RU到RF/SF的映射
         ├─ mftdmaInitStaticSchedule()
         │    └─ 初始化Beacon和控制子帧
         ├─ mftdmaUpdateLinkInfos()
         │    └─ 根据一跳邻居表更新有效PTP链路
         ├─ mftdmaUpdateDemand()
         │    └─ 将字节需求换算成RU需求
         └─ mftdmaUpdateSchedule()
              └─ 初始化数据区sfAssignMap
```

代码位置：`nw/src/nw_resource_grant_mftdma.c:657-682`。

### 4.2 周期调度调用链

每 8 个无线帧，即默认 80 ms，调用一次：

```text
nw_resource_grant_periodic_update()
    ├─ mftdmaUpdateLinkInfos()
    │    ├─ 更新一跳链路有效性
    │    └─ 清除目的/源邻居已经失效的本地RU
    ├─ mftdmaUpdateDemand()
    │    └─ 更新每条链路的RU需求
    ├─ mftdmaAgeAndCheckSlots()
    │    ├─ 增加age
    │    ├─ 清理超时提案和失效RX
    │    └─ 按TX/RX方向检查已确认RU冲突
    ├─ mftdmaAdjustTxDemand()
    │    ├─ 需求增加：mftdmaProposeTxSlots()
    │    └─ 需求下降：mftdmaReleaseTxSlots()
    ├─ mftdmaSendFrameInformation()
    │    ├─ 填TX_PROPOSED/RX_SELECTED/CONFIRMED
    │    ├─ 填TX/RX占用位图
    │    └─ 将FI放入MAC控制队列
    ├─ mftdmaUpdateSchedule()
    │    └─ 将本地RU状态展开到sfAssignMap
    └─ 清空外部TX/RX位图，等待下一周期FI重新填充
```

代码位置：`nw/src/nw_resource_grant_mftdma.c:696-707`。

外部 TX/RX 位图在发送 FI 后才清空，因此：

1. 本周期的冲突检测使用上一周期收到的 FI 信息；
2. 本节点发出的 FI 可以转发当前已知的外部占用；
3. 发送后清空，避免下一周期无限累积陈旧占用。

### 4.3 FI 接收调用链

```text
RX_NW_BANDWIDTH_FI_RX_IND
    └─ nw_resource_grant_fi_rx_hdl()
         └─ mftdmaHandleFrameInformation()
              ├─ 第一遍遍历RU
              │    ├─ 合并外部TX/RX位图
              │    ├─ 对CONFIRMED链路补充src/dst方向信息
              │    └─ 排除local自身bit
              ├─ 第二遍遍历RU
              │    ├─ TX_PROPOSED → mftdmaAcceptTxProposal()
              │    ├─ RX_SELECTED → mftdmaAcceptRxSelection()
              │    └─ CONFIRMED   → 处理双方确认及重同步
              └─ mftdmaUpdateSchedule()
                   └─ 立即刷新本地TX/RX动作
```

代码位置：`nw/src/nw_resource_grant_mftdma.c:604-655`。

先合并外部占用、再处理协商消息的顺序很重要：接收端在选择 RU 时可以使用这份 FI 带来的最新方向信息。

## 5. FI 的发送和外部占用传播

### 5.1 FI 中的方向位图

MfTDMA 下：

- `twoHopBitmap[r]` 被复用为 **TX 占用报告位图**；
- `rxNodeBitmap[r]` 是新增的 **RX 占用报告位图**，定义见 `nw/inc/nw_resource_grant.h:40-49`。

发送 FI 时，先复制当前外部视图：

```c
twoHopBitmap[r] = mftdmaExternalTxMap[r];
rxNodeBitmap[r] = mftdmaExternalRxMap[r];
```

然后补充本地已确认角色：

- `TX_CONFIRMED`：向 TX 位图加入本节点；
- `RX_CONFIRMED`：向 RX 位图加入本节点；
- `TX_PROPOSED` 和 `RX_SELECTED` 不加入已确认占用位图。

因此，方向位图表示的是**已确认资源占用和转发的已确认占用**，不是提案占用。

### 5.2 接收 FI 时的位图合并

对每个 RU：

```c
txMap = pMsg->twoHopBitmap[i];
rxMap = pMsg->rxNodeBitmap[i];
```

如果该 RU 的 FI 状态为 `CONFIRMED`，还会补充：

```c
txMap |= bit(srcNodeId);
rxMap |= bit(dstNodeId);
```

最后：

```c
externalTxMap[i] |= txMap & ~bit(myNodeId);
externalRxMap[i] |= rxMap & ~bit(myNodeId);
```

这样既保留直接邻居和转发的二跳信息，又不会把 local 自身当成外部冲突节点。

## 6. 发送端 TX 候选 RU 判别

入口：

```c
mftdmaProposeTxSlots(dstNodeId, number)
```

代码位置：`nw/src/nw_resource_grant_mftdma.c:330-369`。

### 6.1 搜索起点

```c
startIdx = ((myNodeId + dstNodeId) * 7) % resourceUnitNum;
```

从不同起点循环扫描，降低不同链路集中竞争前部 RU 的概率。

### 6.2 两遍扫描

第一遍优先寻找完全空闲 RU：

```text
本地状态 == FREE
外部TX位图 == 0
外部RX位图 == 0
```

第二遍允许暴露节点复用：

```text
本地状态 == FREE
外部RX位图 == 0
外部TX位图不做限制
```

可归纳为：

| 扫描轮次 | 本地 FREE | 外部 TX | 外部 RX | 用途 |
|----------|-----------|---------|---------|------|
| 第一遍 | 必须为真 | 必须为 0 | 必须为 0 | 优先使用完全空闲资源 |
| 第二遍 | 必须为真 | 可以非 0 | 必须为 0 | 复用只有外部发送者的 RU |

第二遍的含义是：

> 本节点知道其他节点正在该 RU 上发送，但没有听到相应接收端，因此本节点也可能作为发送端复用该 RU。最终是否可用仍由目的接收端进行 RX 判别。

选中后：

```text
FREE → TX_PROPOSED
srcNodeId = 本节点
dstNodeId = 目的邻居
age = 0
```

同时设置目的链路的 `resourceOfWaitUsedMap`，但本节点此时仍不能发送数据。

### 6.3 第一遍和第二遍具体指什么

“第一遍、第二遍”是指 `mftdmaProposeTxSlots()` 在**一次函数调用中，对 RU 集合进行两轮扫描**。它们不是：

- 两个无线帧或两个 FI 周期；
- 两次空口发送；
- `TX_PROPOSED → RX_SELECTED` 的两个协商阶段。

它们只是发送端在本地连续执行的两次资源搜索。核心循环为：

```c
for(pass = 0; (pass < 2) && (proposed < number); pass++){
    resourceIdx = startIdx;

    for(scanned = 0;
        (scanned < mftdmaResourceUnitNum) && (proposed < number);
        scanned++){

        BOOL isAvailable =
            (localSlot[resourceIdx].state == MFTDMA_SLOT_FREE) &&
            (mftdmaExternalRxMap[resourceIdx] == 0);

        if(pass == 0){
            isAvailable = isAvailable &&
                          (mftdmaExternalTxMap[resourceIdx] == 0);
        }

        if(isAvailable){
            /* 将RU设置为TX_PROPOSED */
            proposed++;
        }

        /* 继续扫描下一个RU */
    }
}
```

其中：

- `pass==0`：第一遍，严格搜索完全空闲 RU；
- `pass==1`：第二遍，放宽外部 TX 条件；
- `number`：本次希望提议的 RU 数量；
- `proposed`：已经提议成功的数量。

#### 第一遍：优先选择完全空闲 RU

第一遍要求：

```text
本节点没有使用该RU
没有听到其他节点在该RU发送
没有听到其他节点在该RU接收
```

其目的是优先选择最干净、冲突风险最低的资源。

以红线 Slot 2 为例：

```text
A.externalTxMap[Slot 2] = {C}
A.externalRxMap[Slot 2] = 0
```

由于存在外部发送者 C，第一遍不会选择 Slot 2。

#### 第二遍：数量不足时允许方向复用

只有第一遍结束后仍然满足 `proposed < number`，才执行第二遍。第二遍不再要求外部 TX 为空，因此 Slot 2 满足：

```text
A.localSlots[Slot 2] = FREE       ✓
A.externalRxMap[Slot 2] = 0       ✓
A.externalTxMap[Slot 2] = {C}     // 第二遍允许
```

A 因而可以把 Slot 2 设置为 `TX_PROPOSED`，再向 D 发送 TX 提案。第二遍只代表 A 可以发起提议，最终仍需 D 完成接收端冲突判别。

#### 两轮扫描的执行顺序

```text
开始一次RU分配
        │
        ▼
第一遍：扫描所有RU
只接受 TX=0、RX=0 的完全空闲RU
        │
        ├─ 已找到足够数量 → 结束，不执行第二遍
        │
        ▼ 数量不足
第二遍：重新扫描RU
允许 TX≠0，但仍要求 RX=0
        │
        ▼
结束本轮搜索
        │
        ▼
将选中的RU设置为TX_PROPOSED
通过FI向目的节点提议
```

第一遍已经选中的 RU 会立即变为 `TX_PROPOSED`，不再是 `FREE`，所以第二遍不会重复选择同一个 RU。

#### 为什么不能只保留第二遍

如果直接使用第二遍，发送端可能优先复用已经有外部 TX 的 RU，而把完全空闲的 RU 留给其他节点，增加不必要的干扰风险。两遍搜索实现了：

```text
第一优先：完全空闲RU
第二优先：可以安全尝试的暴露节点复用RU
禁止使用：存在已知外部RX的RU
```

所以它是一种**先保守、后放宽**的候选资源排序机制。

## 7. 接收端 RX 候选 RU 判别

入口：

```c
mftdmaAcceptTxProposal(resourceIdx, srcNodeId)
```

代码位置：`nw/src/nw_resource_grant_mftdma.c:541-562`。

只有满足以下 FI 条件才进入该函数：

```text
busy == TX_PROPOSED
dstNodeId == 本节点
nodeIdOfFI == srcNodeId
```

这保证提案确实来自数据发送端，并且目的节点是本节点。

### 7.1 新 RX 选择条件

```c
localSlot.state == FREE
(externalTxMap[ru] & ~bit(srcNodeId)) == 0
```

即：

1. 本地没有在该 RU 上进行其他 TX/RX；
2. 排除提案发送者后，不存在其他外部发送节点。

这里不限制 `externalRxMap`，因为多个接收端可以在没有额外发送端干扰的情况下共存。

如果接受：

```text
FREE → RX_SELECTED
srcNodeId = 提案发送者
dstNodeId = 本节点
age = 0
```

下一次本地 FI 将以 `busy=3` 广播 RX 选择结果。

### 7.2 同一提案的刷新

如果本地已经是同一发送者对应的 `RX_SELECTED` 或 `RX_CONFIRMED`，收到重复提案时将 `age` 清零，不重复创建状态。

周期性冲突检查仍会处理后来出现的其他 TX 冲突。

## 8. 发送端如何接受 RX 选择

入口：

```c
mftdmaAcceptRxSelection(resourceIdx, dstNodeId)
```

代码位置：`nw/src/nw_resource_grant_mftdma.c:564-590`。

正常 RX 选择消息必须满足：

```text
busy == RX_SELECTED
srcNodeId == 本节点
nodeIdOfFI == dstNodeId
```

即目的接收端确实选择了“本节点 → 目的节点”的提案。

进一步检查：

```text
本地状态 == TX_PROPOSED
本地目的节点 == FI中的dstNodeId
(externalRxMap[ru] & ~bit(dstNodeId)) == 0
```

最后一项排除本次目的接收端，只检查其他接收者是否可能受到本节点发送影响。

成功后：

1. 清除该链路的 Waiting RU 位图和计数；
2. 设置 Granted RU 位图并增加计数；
3. `TX_PROPOSED → TX_CONFIRMED`；
4. `age=0`；
5. 下一次 `mftdmaUpdateSchedule()` 将 RU 映射为 `SF_TX_DATA`。

如果检测到其他 RX 冲突，则删除该 TX 提案并回到 FREE。

### 8.1 已确认 RX 对重同步的处理

如果发送端处于 `TX_PROPOSED`，但接收端已经是 `RX_CONFIRMED`，接收端会继续广播 `busy=2`。

发送端收到来自目的节点的该确认时，也会调用 `mftdmaAcceptRxSelection()`，使本地重新进入 `TX_CONFIRMED`，避免一端状态丢失后无法恢复。

## 9. 接收端如何接受最终 TX 确认

入口：

```c
mftdmaAcceptTxConfirmation(resourceIdx, srcNodeId)
```

处理条件：

```text
busy == CONFIRMED
nodeIdOfFI == srcNodeId
本地为同一src对应的RX_SELECTED或RX_CONFIRMED
```

成功后：

```text
RX_SELECTED → RX_CONFIRMED
age = 0
```

此后本地持续以 `busy=2` 和 RX 位图声明自己的接收占用。

## 10. 周期性的 RU 冲突和超时判别

入口：`mftdmaAgeAndCheckSlots()`，代码位置 `nw/src/nw_resource_grant_mftdma.c:435-480`。

每周期先将非 FREE RU 的 `age` 加 1，再按状态处理。

| 本地状态 | 释放条件 |
|----------|----------|
| `TX_PROPOSED` | `age >= 2`，或 `externalRxMap != 0` |
| `TX_CONFIRMED` | `externalRxMap & ~bit(dstNodeId)` 非 0 |
| `RX_SELECTED` | `age >= 2`，或 `externalTxMap & ~bit(srcNodeId)` 非 0 |
| `RX_CONFIRMED` | `age >= 2`，或 `externalTxMap & ~bit(srcNodeId)` 非 0 |

关键区别：

- TX 侧关注“除自己的目的接收者外，是否还有其他 RX”；
- RX 侧关注“除自己的发送者外，是否还有其他 TX”；
- 不能简单地把任何同 RU 外部节点都当成冲突。

此外，`mftdmaUpdateLinkInfos()` 会在以下情况下直接清除本地 RU：

- TX 的目的节点不再是一跳邻居；
- RX 的源节点不再是一跳邻居。

## 11. 需求如何触发 RU 增加和释放

入口：`mftdmaAdjustTxDemand()`。

对每条一跳 PTP 链路计算：

```text
allocatedTotal = TX_CONFIRMED数 + TX_PROPOSED数
diff = 需求RU数 - allocatedTotal
```

| `diff` | 动作 |
|--------|------|
| `diff > 2` | 积压加速，本周期最多提议 2 个 RU |
| `diff > 1` | 正常增加，本周期最多提议 1 个 RU |
| `-1 ≤ diff ≤ 1` | 保持不变 |
| `diff < -1` | 本周期最多释放 1 个 RU |

释放时优先取消 `TX_PROPOSED`，再释放 `TX_CONFIRMED`，避免刚确认的 RU 因小幅需求波动立即被撤销。

## 12. 完整协商示例

假设节点 A 希望使用 RU k 向节点 B 发送数据。

### 12.1 A 提议

A 的候选判别通过：

```text
A.localSlots[k] = TX_PROPOSED
FI:
    nodeIdOfFI = A
    busy = 1
    srcNodeId = A
    dstNodeId = B
```

A 此时为 `SF_NO_ACTION`，不能发送数据。

### 12.2 B 选择

B 收到提案后：

```text
RU k 本地FREE
排除A后，没有其他外部TX
```

于是：

```text
B.localSlots[k] = RX_SELECTED
B.sfAssignMap   = SF_RX_DATA，监听A
```

B 下一次发送：

```text
FI:
    nodeIdOfFI = B
    busy = 3
    srcNodeId = A
    dstNodeId = B
```

### 12.3 A 确认 TX

A 收到 B 的选择，且排除 B 后没有其他 RX 冲突：

```text
A.localSlots[k] = TX_CONFIRMED
A.sfAssignMap   = SF_TX_DATA，目的B
```

A 下一次发送：

```text
FI:
    nodeIdOfFI = A
    busy = 2
    srcNodeId = A
    dstNodeId = B
TX位图包含A
```

### 12.4 B 确认 RX

B 收到 A 的确认：

```text
B.localSlots[k] = RX_CONFIRMED
```

B 后续 FI：

```text
nodeIdOfFI = B
busy = 2
srcNodeId = A
dstNodeId = B
RX位图包含B
```

至此，A 和 B 都持续广播该 RU 的确认信息，外部节点可以同时获得 TX=A、RX=B 的方向视图。

## 13. 暴露节点复用示例

拓扑：

```text
A ← B    C → D
    B ↔ C
```

已有链路为 `B → A`，C 希望建立 `C → D`。

假设：

- C 能听到 B 的 TX 报告；
- C 听不到 A 的 RX 报告；
- D 听不到 B 的 TX。

则 C 的资源视图为：

```text
externalTxMap[RU k] 包含B
externalRxMap[RU k] = 0
```

第一遍完全空闲搜索不会选择 RU k，但第二遍允许：

```text
localSlot == FREE
externalRxMap == 0
externalTxMap包含B    // 不阻止第二遍TX复用
```

C 因而可以向 D 提议 RU k。D 在接收端排除 C 后也没有听到其他 TX，因此可以选择该 RU。

最终：

```text
RU k：B → A
RU k：C → D
```

两条链路可以并行，因为：

- C 的发送不会到 A；
- B 的发送不会到 D。

### 13.1 C 同时听到 A 的 RX 报告

“C 听到 A 的 RX 报告”是指：**C 能收到 A 发出的 FI 控制消息，并从中得知 A 是 RU k 上的接收节点。** 它不表示 A 在 RU 上发送数据；A 的 RX 报告通过控制子帧中的 FI 传播。

对于已有链路 `B → A`，当 A 收到 B 的最终 TX 确认后：

```text
A.localSlots[k].state     = RX_CONFIRMED
A.localSlots[k].srcNodeId = B
A.localSlots[k].dstNodeId = A
```

A 后续广播的 FI 包含：

```text
nodeIdOfFI = A
RU k:
    busy      = CONFIRMED
    srcNodeId = B
    dstNodeId = A
```

同时，因为 A 是 `RX_CONFIRMED`，`mftdmaSendFrameInformation()` 会执行：

```c
rxNodeBitmap[k] |= mftdmaNodeBit(A);
```

见 `nw/src/nw_resource_grant_mftdma.c:523-533`。因此，A 通过 `dstNodeId=A` 和 `rxNodeBitmap` 同时声明自己是 RU k 的接收端。

C 收到 A 的 FI 后，`mftdmaHandleFrameInformation()` 按以下过程更新：

```c
rxMap = pMsg->rxNodeBitmap[k];          // 得到包含A的RX位图

if(pStatus->busy == MFTDMA_FI_CONFIRMED){
    rxMap |= mftdmaNodeBit(pStatus->dstNodeId);  // 再加入dstNodeId=A
}

mftdmaExternalRxMap[k] |= rxMap & ~mftdmaNodeBit(C);
```

见 `nw/src/nw_resource_grant_mftdma.c:618-629`。合并时只过滤 C 自身，不过滤 A，因此：

```text
C.externalRxMap[RU k] 包含A
C.externalRxMap[RU k] != 0
```

其直观含义是：**C 知道至少一个外部节点正在该 RU 上接收数据；在这个例子里，该节点就是 A。**

此时 C 的完整方向视图为：

```text
externalTxMap[RU k] 包含B
externalRxMap[RU k] 包含A
```

如果 C 仍在 RU k 上执行 `C → D`，虽然 D 可能不受 B 影响，但 C 的发送可能干扰 A 接收 B。因此，TX 搜索要求外部 RX 集合为空：

- 第一遍要求 `externalTxMap==0 && externalRxMap==0`，不满足；
- 第二遍允许外部 TX 非空，但仍要求 `externalRxMap==0`，同样不满足。

对应 `nw/src/nw_resource_grant_mftdma.c:342-349`。两种情况对比如下：

| C 收到的报告 | C 的方向视图 | TX 搜索结果 |
|--------------|--------------|-------------|
| 只听到 B 的 TX 报告 | `TX={B}, RX={}` | 第二遍允许复用 |
| 同时听到 A 的 RX 报告 | `TX={B}, RX={A}` | 两遍均不能选择 RU k |

需要注意，这是一种**基于 FI 控制消息可达性的保守干扰判断**，不是精确的 SINR 证明。C 能听到 A 的 FI，并不严格证明 C 的数据发送一定干扰 A；当前算法选择放弃这次复用，以降低 A 接收失败的风险。

### 13.2 结合拓扑图的红线和紫线示例

图中的 `Used TX / Used RX / Used` 是节点对外部资源占用的理解，不是当前代码中 `mftdmaLocalSlots` 的状态名。当前代码通过 `mftdmaExternalTxMap`、`mftdmaExternalRxMap` 和本地 RU 状态共同表示这些含义。

在本地 RU 为 `FREE` 的前提下，可近似对应为：

| 图中标记 | 当前代码的外部视图 | 本节点可否 TX | 本节点可否 RX |
|----------|--------------------|---------------|---------------|
| Empty | `externalTx=0, externalRx=0` | 可以 | 可以 |
| Used TX | `externalTx≠0, externalRx=0` | 可以走第二遍 TX 复用 | 不能接受其他发送者 |
| Used RX | `externalTx=0, externalRx≠0` | 不可以 | 可以接受新的发送者 |
| Used | 两个位图均非 0 | 不可以 | 不可以 |

#### 红线 Slot 2：C → G 与 A → D

红线的已有链路和候选链路为：

```text
已有链路：C → G
候选链路：A → D

C 是 A 的一跳节点
G 是 A 的二跳节点
```

拓扑及 FI 报告关系可简化为：

```text
                已有数据链路
             C ───────────────→ G
             │                  │
             │ C的FI：TX=C       │ G的FI：RX=G
             ▼                  ▼
             A ←────────────────┘
             │     A听不到G的RX报告
             │
             │ A → D的新业务
             ▼
             D
```

`C → G` 已确认后，C 的 FI 在 Slot 2 上声明 `srcNodeId=C`、`dstNodeId=G`，并在 TX 位图中包含 C。A 能听到 C、听不到 G 的 RX 报告，因此：

```text
A.externalTxMap[Slot 2] = {C}
A.externalRxMap[Slot 2] = 0
```

这对应图中的 **Used TX**：A 知道 Slot 2 有外部发送者 C，但不知道存在外部接收者。

A 出现 `A → D` 的业务后，调用 `mftdmaProposeTxSlots(D,1)`：

1. 第一遍要求外部 TX/RX 都为空，由于 `externalTxMap={C}`，不能选择 Slot 2；
2. 第二遍只要求本地 FREE 且外部 RX 为空，因此允许 A 提议复用 Slot 2。

A 此时进入协商状态，而不是直接获得最终 TX：

```text
A.localSlots[Slot 2] = TX_PROPOSED
A.sfAssignMap        = SF_NO_ACTION

FI：
    nodeIdOfFI = A
    busy       = TX_PROPOSED
    srcNodeId  = A
    dstNodeId  = D
```

D 收到提案后，还需要满足：

```text
D.localSlots[Slot 2] == FREE
(D.externalTxMap[Slot 2] & ~bit(A)) == 0
```

即排除提案者 A 后，D 不能听到其他 TX，特别是不能听到 C。如果满足，D 进入 `RX_SELECTED` 并开始监听 A；D 广播 RX 选择后，A 进入 `TX_CONFIRMED`；D 收到 A 的最终确认后进入 `RX_CONFIRMED`。

最终形成：

```text
Slot 2：C → G
Slot 2：A → D
```

两条链路能够并行的物理条件是：A 的发送不影响 G，C 的发送不影响 D。

Used TX 还意味着 A 不能接受其他发送者复用 Slot 2。例如 J 请求 `J → A` 时，A 的 RX 判据为：

```c
A.externalTxMap[Slot 2] & ~bit(J)
```

由于 `J≠C`，排除 J 后仍剩下 C，因此 A 拒绝该 RX 提案。

所以红线的完整结论是：**A 听到外部 TX=C、未听到外部 RX 时，可以作为新发送端提议复用，但不能接受其他发送者向 A 发起同 RU 的 RX 协商。**

#### 紫线 Slot 3：F → H 与 J → A

紫线的已有链路和候选链路为：

```text
已有链路：F → H
候选链路：J → A

F 是 A 的二跳节点
A 能听到 H 的RX报告，但听不到F的TX报告
```

拓扑及 FI 报告关系可简化为：

```text
已有数据链路：F ───────────────→ H
               │                │
               │ F的FI：TX=F     │ H的FI：RX=H
               │                ▼
               │                A
               │                ▲
               │                │ J → A的新业务
               │                │
               └────────        J
                  A听不到F
```

A 听不到 F，但能听到 H 的 RX 报告，因此：

```text
A.externalTxMap[Slot 3] = 0
A.externalRxMap[Slot 3] = {H}
```

这对应图中的 **Used RX**。A 知道 H 正在该资源上接收，但不知道存在可能干扰 A 自己接收的其他外部发送者。

A 不能作为发送端复用 Slot 3，因为两遍 TX 搜索都要求 `externalRxMap==0`，而当前该集合包含 H。如果 A 同时发送，可能干扰 H 接收 F。

当 J 有 `J → A` 的业务时，J 广播 `TX_PROPOSED`。A 检查：

```text
A.localSlots[Slot 3] == FREE
(A.externalTxMap[Slot 3] & ~bit(J)) == 0
```

当前外部 TX 集合为空，排除 J 后仍为空，因此 A 接受提案：

```text
A.localSlots[Slot 3] = RX_SELECTED
A.sfAssignMap        = SF_RX_DATA，监听J
```

随后，A 广播 RX 选择，J 进入 `TX_CONFIRMED`；A 收到 J 的最终确认后进入 `RX_CONFIRMED`。最终形成：

```text
Slot 3：F → H
Slot 3：J → A
```

两条链路能够并行的物理条件是：F 的发送不干扰 A，J 的发送不干扰 H。

#### 紫线条件的当前实现边界

图中文字包含条件“只要 J 不是 H 的一跳节点”，用于避免 J 的发送干扰 H。但当前代码没有在 A 上显式检查 J 与 H 的邻居关系；A 的 RX 选择只检查：

```c
A.externalTxMap[Slot 3] & ~bit(J)
```

因此，“J 不是 H 的一跳节点”是该示例成立所需的物理假设，不是 `mftdmaAcceptTxProposal()` 已经实现的显式判据。

如果 J 实际是 H 的邻居，J 的发送可能干扰 H。当前实现只能在后续确认传播后，由 H 根据：

```c
H.externalTxMap[Slot 3] & ~bit(F)
```

发现 J 的额外 TX 占用并释放 RX。这属于事后冲突恢复，不能完全避免第一次数据碰撞。

#### 红线和紫线的本质区别

```text
红线 Used TX：
A听到发送者C，但没听到接收者G
    → A可以加入“发送者集合”
    → A→D可能与C→G并行

紫线 Used RX：
A听到接收者H，但没听到发送者F
    → A不能加入“发送者集合”
    → A可以加入“接收者集合”
    → J→A可能与F→H并行
```

一句话概括：**Used TX 允许共享发送，Used RX 允许共享接收；真正能否复用，还要由新链路的接收端再次检查其外部 TX 视图。**

## 14. RU 到实际收发动作的映射

`mftdmaUpdateSchedule()` 将每个 RU 展开到 32 帧超帧中的对应位置，见 `nw/src/nw_resource_grant_mftdma.c:210-250`。

| 本地 RU 状态 | `sfAssignMap.action` | `nodeId` |
|--------------|----------------------|----------|
| `FREE` | `SF_NO_ACTION` | 0 |
| `TX_PROPOSED` | `SF_NO_ACTION` | 0 |
| `TX_CONFIRMED` | `SF_TX_DATA` | 目的节点 |
| `RX_SELECTED` | `SF_RX_DATA` | 数据发送者 |
| `RX_CONFIRMED` | `SF_RX_DATA` | 数据发送者 |

与原 FI 调度器不同，MfTDMA 不会仅因为听到任意邻居使用 RU 就把本节点设置为 RX；只有本节点作为该链路的接收端时才进入 RX。

## 15. 核心调用关系汇总

```text
初始化：
nw_resource_grant_init
    ├─ mftdmaInitSfTypes
    ├─ mftdmaGenerateRuMap
    ├─ mftdmaInitStaticSchedule
    ├─ mftdmaUpdateLinkInfos
    ├─ mftdmaUpdateDemand
    └─ mftdmaUpdateSchedule

周期处理：
nw_resource_grant_periodic_update
    ├─ mftdmaUpdateLinkInfos
    │    └─ mftdmaClearSlot（邻居失效）
    ├─ mftdmaUpdateDemand
    ├─ mftdmaAgeAndCheckSlots
    │    └─ mftdmaClearSlot（超时/方向冲突）
    ├─ mftdmaAdjustTxDemand
    │    ├─ mftdmaProposeTxSlots
    │    └─ mftdmaReleaseTxSlots
    │         └─ mftdmaClearSlot
    ├─ mftdmaSendFrameInformation
    ├─ mftdmaUpdateSchedule
    └─ 清空外部TX/RX位图

FI接收：
nw_resource_grant_fi_rx_hdl
    └─ mftdmaHandleFrameInformation
         ├─ 合并externalTxMap/externalRxMap
         ├─ mftdmaAcceptTxProposal
         │    └─ FREE → RX_SELECTED
         ├─ mftdmaAcceptRxSelection
         │    └─ TX_PROPOSED → TX_CONFIRMED
         ├─ mftdmaAcceptTxConfirmation
         │    └─ RX_SELECTED → RX_CONFIRMED
         └─ mftdmaUpdateSchedule
```

## 16. 实现边界

1. 当前 RU 仍然是原有时间资源，没有新增频率槽。
2. 当前冲突维护依赖 FI 方向视图、提案超时和 RX 失活超时，没有实现独立 ACK 成功率驱动的 RU 删除策略。
3. 提案和 RX 选择不进入已确认 TX/RX 位图；只有双方确认后的占用才持续对外传播。
4. 外部位图每周期清空并重新收集，因此 FI 丢失会影响冲突视图的完整性和 RX 状态存活时间。
