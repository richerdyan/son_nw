# nw_resource_grant.c 状态机与 RU 调度过程

> 分析对象：`nw/src/nw_resource_grant.c`、`nw/inc/nw_resource_grant.h`
>
> 适用模式：`DYNAMIC_SF_ALLOC`，且 `SUPPORT_PTP_OPTIMIZE` 关闭。
>
> 本文按当前代码的实际执行路径，整理 RU 状态机、FI 周期调度过程，以及 local 节点如何通过 1-hop/2-hop 信息更新和使用 RU。
>
> 后续改进说明：当前代码已新增 `resourceLinkReports` 和 `isExposedResourceReusable()`，在典型暴露节点场景下使用 `srcNodeId/dstNodeId + connectMap` 进行方向复用。本文中“只按 busy/nodeId/twoHopNodeMap 判断”的内容用于理解基础流程；实际搜索、确认和 Granted 冲突检测还会执行上述方向判据，目的不是本节点的 RU 不再强制映射为 `SF_RX_DATA`。完整落地范围见 `analysis_output/dynamic_sf_alloc_exposed_node_design.md` 第 21 节。

## 1. 核心数据结构

| 数据 | 粒度 | 作用 |
|------|------|------|
| `bandInfosOfLocalNode` | 每条本地 PTP 链路 | 记录本节点真正拥有的 `granted/waiting` RU，是本地授权状态的主要依据 |
| `resourceAllocateTable` | 每个 RU | 合并本地和收到的 FI 信息，用于冲突检测、预分配确认和空闲 RU 搜索 |
| `frameResourceInfos` | 每个 RU | 既用于构造待发送 FI，也用于合并直接邻居的资源状态 |
| `sfAssignMap` | 每个 RF/SF | 最终交给 MAC/L1C 执行的 TX/RX/NO_ACTION 调度表 |
| `dataSfDemand` | 每个目的节点 | 保存本地到各邻居的数据需求及换算后的 RU 需求 |

结构定义见：

- `nw/inc/nw_resource_grant.h:64-108`
- `nw/src/nw_resource_grant.c:77-83`

本地每条目的链路维护两个 RU 位图：

```c
resourceOfUsedMap       // Granted：已确认、可以使用
resourceOfWaitUsedMap   // Waiting：已预占、等待下一周期确认
```

因此，RU 的状态机首先体现在 `bandInfosOfLocalNode`，不是单独体现在 FI 的 `busy` 字段中。

## 2. RU 状态机

### 2.1 三种状态

| RU 状态 | 本地链路位图 | FI `busy` | 本节点对该 RU 的使用 |
|---------|--------------|-----------|----------------------|
| Free | Used=0，Waiting=0 | 0 | 不参与发送 |
| Waiting / Pre-allocated | Waiting=1 | 1 | 已声明预占，但本周期不能发送 |
| Granted / Allocated | Used=1 | 2 | 可以作为本地 TX RU 使用 |

状态转换如下：

```text
                         busy==0
                    且 twoHopNodeMap==0
                ┌──────────────────────────┐
                │                          │
                ▼                          │
             Free ──────预分配──────────> Waiting
              ▲                            │    │
              │                            │    │ 下一周期：
              │                            │    │ nodeId==本节点
              │                            │    │ 且 twoHopNodeMap==0
              │                            │    ▼
              │                            │  Granted
              │                            │    │
              │             确认失败        │    │
              └────────────────────────────┘    │
              │                                 │
              │ 其他owner、二跳占用，或需求下降  │
              └─────────────────────────────────┘
```

### 2.2 Free → Waiting

本节点对某个一跳目的节点有数据需求，并且候选 RU 满足：

```c
busy == 0 && twoHopNodeMap == 0
```

才允许预分配，见 `nw/src/nw_resource_grant.c:687-767`。

成功后同时更新：

```text
bandInfosOfLocalNode:
    resourceOfWaitUsedMap 置位
    waitingForGrantResourceUnitNum 增加

frameResourceInfos:
    busy=1
    srcNodeId=本节点
    dstNodeId=目的邻居

resourceAllocateTable:
    busy=1
    nodeId=本节点
    newFlag=1
    reportFiNodeMap 包含本节点
```

RU 搜索起点按源、目的节点 ID 打散：

```c
resourceIdx = (u8)(((myNodeId + dstNodeId) * 7U) % (u8)resourceUnitNum);
```

随后循环扫描全部 RU，直到找到足够资源或扫描结束。

### 2.3 Waiting → Granted

下一 FI 周期调用 `confirm_preAllocate_resource()`，成功条件是：

```c
nodeId == myNodeId && twoHopNodeMap == 0
```

见 `nw/src/nw_resource_grant.c:495-579`。

成功后：

- 清除 Waiting 位图；
- 设置 Used 位图；
- `grantedResourceUnitNum++`；
- FI 中改为 `busy=2`；
- 后续可映射为本地 `SF_TX_DATA`。

### 2.4 Waiting → Free

出现以下任一情况，预分配确认失败：

- `nodeId` 被其他节点的 FI 改成其他 owner；
- `twoHopNodeMap != 0`。

失败后：

- 清除本地 Waiting 位图；
- FI 状态清为 `busy=0`；
- 本周期不会获得该 RU 的发送权；
- 后续可重新搜索其他 RU。

### 2.5 Granted → Free

有两条主要路径：

1. **资源冲突**

   `detect_resource_conflict()` 发现其他 owner 或任意二跳占用：

   ```c
   isConflict = (resourceAllocateTable[ru].nodeId != myNodeId) ||
                (resourceAllocateTable[ru].twoHopNodeMap != 0);
   ```

   则删除本地 Granted RU，见 `nw/src/nw_resource_grant.c:411-482`。

2. **需求下降**

   `preAllocate_new_resource()` 根据需求和当前授权数量的差值，调用 `release_resource_with_jitter()` 或 `release_granted_resource()` 释放资源。

因此，直接邻居声明其他 owner 或二跳视图出现占用时，已确认 RU 都会在下一周期被释放。

## 3. RU 与无线帧的映射

初始化时，`generate_resourceUnitMapTable()` 将 RU 映射到调度周期内的具体 RF/SF，见 `nw/src/nw_resource_grant.c:139-192`。

默认配置下：

- 1 个无线帧为 10 ms，包含 10 个子帧；
- 1 个调度周期为 8 个无线帧，即 80 ms；
- SF0/SF1 用于 Beacon；
- 默认 SF2/SF3 用于控制消息；
- 数据区从 SF4 开始；
- 通常每 2 个子帧组成一个 RU；
- 默认每个无线帧有 3 个 RU，每个调度周期共有 24 个 RU。

一个 RU 在 8 帧调度周期内定义一次，在 32 帧超帧中重复 4 次。

## 4. 1-hop 信息的两种用途

“1-hop 信息”在当前实现中不能只理解为一种信息。

### 4.1 一跳拓扑：决定可以给谁分配 RU

每个周期首先执行：

```c
oneHopMap = get_neighbour_list()->nListFor1HopMap;
bandInfosOfLocalNode.ptpLinkValidMap =
    oneHopMap & ~bit(myNodeId);
```

见 `nw/src/nw_resource_grant.c:1557-1569`。

它决定：

- 本地哪些目的节点是有效 PTP 链路；
- 只能向直接一跳邻居分配 RU；
- 多跳目的节点要先转换成路由下一跳。

这是**链路有效性信息**，不直接说明某个 RU 是否空闲。

### 4.2 一跳 FI：决定哪些 RU 已被邻居声明

直接邻居 B 发来 FI：

```text
nodeIdOfFI = B
RU k:
    busy=2
    srcNodeId=B
    dstNodeId=A
```

local 节点收到后，入口为：

```text
RX_NW_BANDWIDTH_FI_RX_IND
    → nw_resource_grant_fi_rx_hdl()
        → update_resourceAllocateTable_rcvFI()
        → update_frameInformation_rcvFI()
```

见：

- `nw/src/nw_task.c:340-343`
- `nw/src/nw_resource_grant.c:1662-1674`

两个函数更新的是不同视图。

## 5. 收到一跳 FI 后的表更新

### 5.1 更新 resourceAllocateTable

`update_resourceAllocateTable_rcvFI()` 处理 FI 中所有 `busy=1/2` 的 RU，见 `nw/src/nw_resource_grant.c:1085-1200`。

对于 `busy=2`：

- 将本地表的 `busy` 提升为 2；
- 设置 `newFlag=1`；
- 必要时将 `nodeId` 改为 FI 中的 `srcNodeId`；
- 在 `reportFiNodeMap` 中记录 FI 发送者。

对于 `busy=1`：

- 空闲表项可以变成 `busy=1`；
- 已经 `busy=2` 的表项不会被降级；
- 本地也在 Waiting 时，邻居的声明可能把 `nodeId` 改为邻居；
- 同样记录 FI 发送者。

因此，直接邻居 B 声明 RU k 后，local 的典型视图是：

```text
resourceAllocateTable[k]:
    busy=2
    nodeId=B
    reportFiNodeMap 包含 B
```

后续 local 搜索新 RU 时，RU k 会因为 `busy!=0` 被排除。

**严格来说，该函数没有要求 `srcNodeId==nodeIdOfFI`。** 所以邻居转发的其他节点资源状态也可能进入这张表；它并不是一张绝对纯净的一跳表。

### 5.2 更新 frameResourceInfos

`update_frameInformation_rcvFI()` 只接受：

```c
busy > 0 && srcNodeId == nodeIdOfFI
```

见 `nw/src/nw_resource_grant.c:327-373`。

也就是说，它只合并“**FI 发送者自己声明的资源**”，不把邻居转发的二跳资源直接合并进本地 FI 收发视图。

合并优先级为：

| 收到的状态 | 本地处理 |
|------------|----------|
| 邻居 `busy=2` | 无条件覆盖本地对应 FI 项 |
| 邻居 `busy=1` | 仅当本地对应项 `busy=0` 时写入 |
| 邻居 `busy=0` | 不用来清除本地状态 |

因此：

- 正式分配 `busy=2` 的优先级高于本地已有状态；
- 预分配 `busy=1` 不能覆盖本地已有的 Waiting/Granted；
- 多个邻居依次声明同一 RU 时，后处理的高优先级 FI 可能覆盖之前的 FI 状态。

## 6. 2-hop 信息的生成和使用

### 6.1 local 节点生成 twoHopBitmap

发送 FI 时，对每个 RU 执行：

```c
twoHopBitmap[idx] =
    resourceAllocateTable[idx].reportFiNodeMap;
```

见 `nw/src/nw_resource_grant.c:909-935`。

例如：

```text
local = L
直接邻居 = B
二跳节点 = C
拓扑：L ↔ B ↔ C
```

如果 B 的 FI 告诉 L：“RU m 被使用”，L 会在 `reportFiNodeMap[m]` 中记录 B。L 下次发送 FI 时，再把包含 B 的位图广播出去。

严格来说，`reportFiNodeMap` 记录的是**报告该 RU 的 FI 发送者**，不一定总是实际数据传输的 owner；但当前算法把它作为二跳占用信息继续传播。

### 6.2 local 节点接收 twoHopBitmap

假设 L 收到 B 的 FI：

```c
twoHopMap = pMsg->twoHopBitmap[i]
          & ~bit(nodeIdOfFI)
          & ~bit(myNodeId);
```

然后：

```c
resourceAllocateTable[i].twoHopNodeMap |= twoHopMap;
newFlag = 1;
```

见 `nw/src/nw_resource_grant.c:1188-1200`。

排除 B 的原因是：B 是 L 的直接邻居，其占用已经属于一跳信息；去掉 B 后，剩余集合被当作二跳信息。同时排除 L 自身，避免邻居回传 L 的报告位后，L 把自己的 RU 误判为二跳冲突。

例如 B 报告：

```text
twoHopBitmap[RU n] = {B, C}
```

L 处理后：

```text
去掉直接邻居 B
twoHopNodeMap[RU n] |= {C}
```

### 6.3 2-hop 信息在哪里影响 RU

它主要用于三个决策点：

1. **搜索新 RU**

   ```c
   busy == 0 && twoHopNodeMap == 0
   ```

   即使一跳视图中 `busy=0`，只要二跳非空，也不能预分配。

2. **Waiting → Granted 确认**

   ```c
   nodeId == myNodeId && twoHopNodeMap == 0
   ```

   即使 RU 的 `nodeId` 仍是本节点，只要出现二跳信息，预分配也确认失败。

3. **Granted RU 周期冲突检测**

   ```c
   isConflict = (nodeId != myNodeId) || (twoHopNodeMap != 0);
   ```

   已确认 RU 出现二跳占用时，下一周期会释放。

它**不直接修改 `sfAssignMap`**，而是通过阻止新预分配、使预分配确认失败或释放冲突的 Granted RU，间接决定 local 最终能使用哪些 RU。

## 7. 一个完整的 FI 周期

周期入口是 `nw_resource_grant_periodic_update()`，见 `nw/src/nw_resource_grant.c:1687-1700`。默认每 8 个无线帧，即 80 ms 执行一次。

### 7.1 更新链路和数据需求

```text
nListFor1HopMap
    → ptpLinkValidMap
    → 确定可分配的目的邻居

tatalDemandDataByteNum
    → totalDemandDataSfNum
    → 得到每条链路需要的 RU 数
```

MAC 通过 `TX_NW_DATA_BYTE_DEMAND_REQ` 上报需求，`nw_data_demand_req_hdl()` 累加或覆盖 `tatalDemandDataByteNum`；数据发送完成后，`nw_data_tx_finish_hdl()` 扣减已发送字节数。

周期更新时使用固定 `mcs=6` 进行字节到 RU 的换算，见 `nw/src/nw_resource_grant.c:1580-1605`。

### 7.2 处理资源表中的旧状态

调用：

```c
update_resourceAllocateTable_befSendFI();
```

它先清除 `newFlag==0` 的失效表项，再将保留表项的 `newFlag` 从 1 清为 0，要求后续 FI 刷新才能继续保持有效，见 `nw/src/nw_resource_grant.c:1295-1316`。

发送 FI 后，`init_resourceAllocateTable()` 还会按本地 Granted/Waiting 位图重建资源表；新收到的邻居 FI 会再次把对应表项的 `newFlag` 置为 1。

### 7.3 检查已有 Granted RU

```c
detect_resource_conflict();
```

只遍历本地 Used 位图：

- `nodeId==本节点` 且 `twoHopNodeMap==0`：保留；
- `nodeId!=本节点` 或 `twoHopNodeMap!=0`：释放。

### 7.4 确认上一周期的 Waiting RU

```c
confirm_preAllocate_resource();
```

同时检查：

- 一跳/合并资源视图中的 owner；
- 二跳位图。

无论成功还是失败，处理后都会清除该链路的 Waiting 位图。

### 7.5 根据需求新增或释放 RU

```c
preAllocate_new_resource();
```

设：

```text
diff = 需求RU数 - 当前granted/waiting总数
```

当前迟滞策略为：

| `diff` | 动作 |
|--------|------|
| `diff > 2` | 积压加速，本周期最多新增 2 个 RU |
| `diff > 1` | 正常新增，本周期最多新增 1 个 RU |
| `-1 ≤ diff ≤ 1` | 保持不变 |
| `diff < -1` | 本周期最多释放 1 个 RU |

新增 RU 时必须同时通过一跳和二跳空闲检查。

### 7.6 发送 FI

```c
send_frameInformation();
```

FI 携带：

- 当前 `frameResourceInfos`；
- 每个 RU 的 `twoHopBitmap=reportFiNodeMap`。

由于 `frameResourceInfos` 在周期内可能合并过直接邻居状态，所以发送时不一定只含本节点资源；发送后才进行本地重建。

### 7.7 按合并后的 FI 更新 sfAssignMap

发送 FI 后立即调用 `update_tx_rx_sf_schdl()`，此时 `frameResourceInfos` 仍包含本节点和已合并的直接邻居状态。函数将 RU 展开到具体 RF/SF，见 `nw/src/nw_resource_grant.c:1436-1543`。

映射规则为：

| FI 状态 | `sfAssignMap` 动作 |
|---------|--------------------|
| `busy=0` | `SF_NO_ACTION` |
| `busy=1 && src==本节点` | `SF_NO_ACTION`，等待确认 |
| `busy=1 && src!=本节点` | `SF_RX_DATA` |
| `busy=2 && src==本节点` | `SF_TX_DATA`，目的为 `dstNodeId` |
| `busy=2 && src!=本节点` | `SF_RX_DATA`，监听该邻居 |

每次收到邻居 FI 并更新两张资源视图后，也会立即调用 `update_tx_rx_sf_schdl()`，使邻居 RX 状态及时生效。

### 7.8 按本地授权状态重建两张表

刷新 `sfAssignMap` 后，依次执行：

```c
init_frameInformation();
init_resourceAllocateTable();
```

两者都会先清空 RU 状态，然后只根据本节点的：

- `resourceOfUsedMap`
- `resourceOfWaitUsedMap`

重建。

因此重建后的状态为：

```text
本地 Granted RU → busy=2，nodeId=本节点
本地 Waiting RU → busy=1，nodeId=本节点
其他 RU         → busy=0，nodeId=0
邻居和二跳信息   → 暂时清空，等待本周期重新接收FI
```

这就是每个 FI 周期的视图边界。重建只影响后续 FI 处理和冲突判断，不会清除已经生成的 `sfAssignMap`。

## 8. 完整示例：1-hop/2-hop 如何共同限制 RU

假设：

```text
local = L
L ↔ B ↔ C
```

已知：

- B 使用 RU2；
- C 使用 RU3；
- L 需要向 B 发送数据。

### 8.1 周期 0：接收 FI

L 收到 B 的 FI 后：

```text
RU2:
    busy=2
    nodeId=B
    → 一跳直接占用

RU3:
    busy可能为0
    twoHopNodeMap包含C
    → 二跳占用
```

L 搜索 `L → B` 的资源：

```text
RU2：busy!=0             → 不可用
RU3：twoHopNodeMap!=0    → 不可用
RU4：busy=0且二跳为空     → 可以预占
```

于是：

```text
L 的 RU4：Free → Waiting
FI：busy=1，src=L，dst=B
实际发送动作：NO_ACTION
```

### 8.2 周期 1：确认 RU4

如果周期内没有收到其他节点对 RU4 的声明：

```text
nodeId=L
twoHopNodeMap=0
```

则：

```text
RU4：Waiting → Granted
FI：busy=2
sfAssignMap：SF_TX_DATA，dst=B
```

此后 L 才能用 RU4 发送数据。

如果 B 直接声明 RU4：

```text
nodeId=B
```

则 Waiting 确认失败；如果 L 已经是 Granted，下一周期也会被 `detect_resource_conflict()` 释放。

如果只是 C 通过 B 的二跳位图声明 RU4：

- 对 Waiting：确认失败；
- 对已经 Granted 的 RU：下一周期 `detect_resource_conflict()` 检测到 `twoHopNodeMap!=0`，同样释放。

## 9. 修复后的关键行为

### 9.1 三个阶段均纳入 1-hop/2-hop 冲突信息

```text
新资源搜索：检查 busy + twoHopNodeMap
Waiting确认：检查 nodeId + twoHopNodeMap
Granted检测：检查 nodeId + twoHopNodeMap
```

因此，二跳信息既能阻止新分配和预分配确认，也能使已经 Granted 的冲突 RU 在下一周期释放。

### 9.2 二跳位图同时排除发送者和本节点

接收时排除 FI 发送者和 `myNodeId`。邻居回传本节点的报告位不会再使本节点产生二跳自冲突，其他真实二跳节点仍正常保留在 `twoHopNodeMap` 中。

### 9.3 newFlag 按周期老化

`update_resourceAllocateTable_befSendFI()` 清除 `newFlag==0` 的失效项，并将保留项的 `newFlag` 清为 0。后续 FI 会把刷新的表项重新置为 1；发送 FI 后仍通过 `init_resourceAllocateTable()` 按本地授权状态重建视图。

### 9.4 邻居 RU 状态及时刷新到 sfAssignMap

周期调度在发送 FI 后，先根据合并后的 `frameResourceInfos` 调用 `update_tx_rx_sf_schdl()`，再重建本地 FI 和资源表。收到邻居 FI 时，也在更新两张资源视图后立即刷新 `sfAssignMap`，因此邻居 RU 的 `SF_RX_DATA` 能实际生效。

## 10. 总结

整个机制可以概括为：

> **本地授权位图决定“我拥有什么 RU”；一跳 FI 决定“邻居声明了什么 RU”；二跳位图决定“邻居还听到了什么 RU”；后两者共同限制新预分配、Waiting 确认和 Granted 冲突释放，最终再由合并后的 FI 状态生成实际收发调度。**

核心调用关系如下：

```text
周期调度：
nw_resource_grant_periodic_update()
    ├─ 更新一跳链路和RU需求
    ├─ 清理部分旧资源状态
    ├─ detect_resource_conflict()
    │    └─ 检查本地Granted RU的nodeId
    ├─ confirm_preAllocate_resource()
    │    └─ 根据nodeId和twoHopNodeMap确认Waiting RU
    ├─ preAllocate_new_resource()
    │    └─ 根据需求、busy和twoHopNodeMap新增/释放RU
    ├─ send_frameInformation()
    │    └─ 发送RU状态和twoHopBitmap
    ├─ update_tx_rx_sf_schdl()
    │    └─ 将合并后的FI状态展开为sfAssignMap
    ├─ init_frameInformation()
    └─ init_resourceAllocateTable()
         └─ 按本地Granted/Waiting位图重建视图

接收调度：
RX_NW_BANDWIDTH_FI_RX_IND
    └─ nw_resource_grant_fi_rx_hdl()
         ├─ update_resourceAllocateTable_rcvFI()
         │    ├─ 更新busy/nodeId/reportFiNodeMap
         │    └─ 过滤发送者和本节点后合并twoHopNodeMap
         ├─ update_frameInformation_rcvFI()
         │    └─ 只合并FI发送者自己的RU状态
         └─ update_tx_rx_sf_schdl()
              └─ 立即刷新本地TX/RX调度
```
