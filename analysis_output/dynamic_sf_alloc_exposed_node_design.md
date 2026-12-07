# 改进版 DYNAMIC_SF_ALLOC 方案设计

## 1. 设计目标与边界

本方案目标是在现有 `DYNAMIC_SF_ALLOC` 的 FI 结构上增加方向感知的资源复用能力，解决典型暴露终端问题，同时保持：

- 不增加 `rxNodeBitmap`；
- 不增加 FI 结构大小；
- 不增加额外 FI 帧，提案、选择和确认复用现有周期 FI；
- 尽量兼容原有 `frameResourceInfos_t` 和 MAC 控制队列；
- 保留隐藏终端保护，不因提高复用率而放松为无条件并发。

本方案复用现有：

- `resourceUnitStatus.srcNodeId/dstNodeId`；
- `resourceUnitStatus.busy` 的 2 bit 编码空间；
- `resourceUnitStatus.reserved` 的 3 bit；
- 节点已有的一跳邻居和链路质量信息；
- `twoHopBitmap`，但其语义仅限于报告集合和保守占用提示，不再把它当作完整 TX/RX 方向表。

这里的“无新增开销”是指**不增加空口消息字节和消息数量**，不代表本地不增加状态存储和计算量。

## 2. 现有 FI 字段的复用

原结构：

```c
typedef struct
{
    u8 busy      : 2;
    u8 priority  : 2;
    u8 ptpFlag   : 1;
    u8 reserved  : 3;

    u8 srcNodeId;
    u8 dstNodeId;
}resourceUnitStatus_t;
```

改进后的语义如下，字段尺寸不变：

| 字段 | 改进后的用途 |
|------|--------------|
| `busy` | 表示 FREE/TX_PROPOSED/CONFIRMED/RX_SELECTED |
| `priority` | 保留业务优先级 |
| `ptpFlag` | 单播 PTP 链路置 1 |
| `reserved` | 作为 3 bit `epoch`，用于区分相邻协商轮次 |
| `srcNodeId` | 数据发送节点 |
| `dstNodeId` | 数据接收节点 |

`nodeIdOfFI` 继续表示 FI 的发布者，用于区分：

- 发送端发布的 TX 提案或 TX 确认；
- 接收端发布的 RX 选择或 RX 确认；
- 其他节点转发的资源报告。

## 3. 总体设计原则

方案采用以下五条原则：

1. **方向复用，而不是忙闲复用**  
   不再简单要求 `busy==0`，而是检查已有链路的接收者是否受新发送者影响，以及已有发送者是否影响新接收者。

2. **发送端和接收端分别判断**  
   新发送端检查已有接收者，新接收端检查已有发送者，避免单节点凭局部拓扑直接决定并发。

3. **数据邻居与干扰邻居分离**  
   弱信号节点可以不参与正常数据分配，但其 FI 仍参与冲突判断。

4. **未知信息保守处理**  
   如果 RU 有占用报告，却无法恢复完整链路端点，则禁止方向复用，以保留隐藏终端安全性。

5. **FI 预防 + ACK 纠正**  
   FI 尽量预防冲突，ACK/HARQ 统计发现实际接收失败，并通过释放、退避和重选恢复。

## 4. 邻居关系分层

### 4.1 三类邻居集合

建议维护：

```c
discoveredNeighborMap;
dataEligibleNeighborMap;
interferenceNeighborMap;
```

| 集合 | 进入条件 | 主要用途 |
|------|----------|----------|
| `discoveredNeighborMap` | 能收到同步、Beacon 或 FI | 拓扑发现、同步、占用信息接收 |
| `dataEligibleNeighborMap` | 双向质量和最近接收成功率满足数据通信要求 | PTP 分配、路由下一跳、父节点选择 |
| `interferenceNeighborMap` | 根据控制可达性、双向质量和干扰测量形成的保守集合 | 暴露/隐藏终端判断 |

建议满足：

```text
dataEligibleNeighborMap ⊆ interferenceNeighborMap ⊆ discoveredNeighborMap
```

实际实现中，干扰集合可以包含一些不适合数据传输但仍可能造成干扰的节点。

### 4.2 质量判据

数据邻居资格不应只由“收到同步信号”决定，应综合：

- `snrN2L/snrL2N`；
- `rssiN2L/rssiL2N`；
- 最近窗口内 Beacon/数据接收成功率；
- 最低控制 MCS 和数据 MCS 是否可用；
- 连续丢包和链路抖动情况。

进入和退出采用不同门限：

```text
进入数据邻居：
    连续多个周期满足较高质量门限

退出数据邻居：
    连续多个周期低于较低质量门限

两个门限之间：
    保持原状态
```

这样可避免 RU、路由和父子关系随瞬时信号波动频繁变化。

### 4.3 唯一弱父节点

唯一父节点信号弱时，不应直接按普通弱邻居删除，也不能无限期当作正常链路：

```text
正常数据邻居：
    正常参与RU分配和路由

降级保活邻居：
    保留唯一父子关系
    使用健壮MCS和ARQ
    限制业务速率
    持续寻找替代父节点

仅发现、不可调度：
    停止正常PTP分配
    触发重新选父或重新入网
```

## 5. 本地状态与链路占用视图

### 5.1 本地 RU 状态

建议本地每个 RU 保存：

```c
typedef struct
{
    slotState_t state;
    u8 srcNodeId;
    u8 dstNodeId;
    u8 epoch;
    u8 age;
    u8 backoff;
}improvedLocalSlot_t;
```

状态包括：

```text
FREE
TX_PROPOSED
TX_SELECTED
TX_CONFIRMED
RX_SELECTED
RX_CONFIRMED
```

其中：

- `TX_SELECTED`：发送端已收到 RX 选择，但尚未发布最终确认；
- `TX_CONFIRMED`：最终确认已发布，可以进行数据发送；
- `RX_SELECTED`：接收端已接受提案，可以进入监听；
- `RX_CONFIRMED`：接收端已收到发送端最终确认。

### 5.2 每 RU 的已知链路集合

本地可以为每个 RU 保存多条已知链路：

```c
typedef struct
{
    u8 srcNodeId;
    u8 dstNodeId;
    u8 epoch;
    u8 age;
    u8 reporterId;
}knownLink_t;

knownLink_t knownLinks[RU][MAX_KNOWN_LINKS_PER_RU];
BOOL unknownOccupancy[RU];
```

这些只是本地内存，不增加空口开销。

`unknownOccupancy` 用于表示：

- `twoHopBitmap` 表明有报告，但没有足够的 src/dst 信息；
- 已知链路数量超过本地存储上限；
- FI 格式或状态无法识别；
- 多链路转发后方向信息不完整。

只要 `unknownOccupancy==TRUE`，该 RU 就不能进行暴露节点复用，只能按传统忙闲方式处理。

## 6. FI 状态编码

保持 `busy` 为 2 bit：

| `busy` | 名称 | 含义 |
|--------|------|------|
| 0 | FREE / RELEASE | 无占用；当 src/dst 非零时也可表示显式释放 |
| 1 | TX_PROPOSED | 发送端提议使用 RU |
| 2 | CONFIRMED | 发送端或接收端发布确认 |
| 3 | RX_SELECTED | 接收端接受发送端提案 |

`reserved[2:0]` 作为 `epoch`：

- 每次发起新的 TX 提案时递增；
- 建议改进节点使用 1～7；
- 0 可用于标识传统节点或未初始化状态；
- `RX_SELECTED` 和 `CONFIRMED` 必须复制提案中的 `epoch`。

只有以下信息全部匹配时，才能接受协商消息：

```text
RU编号
srcNodeId
dstNodeId
epoch
busy状态
nodeIdOfFI对应的角色
```

3 bit `epoch` 能区分相邻轮次，但会回绕，因此还需要提案超时和 FI 周期号辅助；它不能完全替代更长的协商 ID。

## 7. 状态机

### 7.1 发送端

```text
FREE
  │ 有数据需求，且候选RU通过发送端判别
  ▼
TX_PROPOSED
  │ 收到目的节点的RX_SELECTED
  │ RU、src、dst、epoch全部匹配
  ▼
TX_SELECTED
  │ 下一次周期FI发布CONFIRMED
  ▼
TX_CONFIRMED
  │ 可以进行SF_TX_DATA
  ▼
保持，直到需求下降、冲突、超时或链路失效
```

在 `TX_SELECTED` 阶段仍不发送数据，最终确认发布后才进入 `TX_CONFIRMED`，以缩小确认前的冲突窗口。

### 7.2 接收端

```text
FREE
  │ 收到发给本节点的TX_PROPOSED
  │ RU通过接收端判别
  ▼
RX_SELECTED
  │ 通过下一次周期FI返回RX_SELECTED
  │ 本地进入SF_RX_DATA监听
  ▼
收到发送端CONFIRMED
  ▼
RX_CONFIRMED
```

### 7.3 退出路径

```text
TX_PROPOSED：
    未收到选择、epoch不匹配、出现冲突 → FREE

TX_SELECTED：
    最终确认前检测到新冲突 → FREE

TX_CONFIRMED：
    需求下降、ACK持续失败、其他RX冲突、链路失效 → FREE/BACKOFF

RX_SELECTED：
    未收到最终确认、出现其他TX冲突 → FREE

RX_CONFIRMED：
    发送端失活、出现其他TX冲突、链路失效 → FREE
```

收到显式 RELEASE 时，对应链路可立即释放，无需等待完整超时。

## 8. RU 判别规则

### 8.1 已有链路的抽象

设 RU 上已有确认链路：

```text
S → R
```

新节点 T 希望建立：

```text
T → U
```

两条链路能够并行，需要同时满足：

```text
条件1：R不是T的干扰邻居
条件2：S不是U的干扰邻居
```

即：

```text
T的发送不影响已有接收者R
S的发送不影响新接收者U
```

### 8.2 发送端候选判别

新发送端 T 对候选 RU 执行：

```c
canPropose(T, U, ru):
    if localSlot[ru] != FREE:
        return FALSE;

    if unknownOccupancy[ru]:
        return FALSE;

    for each knownLink(S, R) on ru:
        if R in interferenceNeighborMap(T):
            return FALSE;

    return TRUE;
```

发送端只负责判断“我不会干扰已知接收者”，不能代替 U 判断已有发送者是否干扰 U。

### 8.3 接收端选择判别

接收端 U 收到 T 的提案后执行：

```c
canSelect(U, T, ru):
    if localSlot[ru] != FREE:
        if 本地已经是同一T、同一epoch的RX状态:
            刷新age并返回TRUE;
        return FALSE;

    if unknownOccupancy[ru]:
        return FALSE;

    for each knownLink(S, R) on ru:
        if S != T && S in interferenceNeighborMap(U):
            return FALSE;

    return TRUE;
```

接收端只排除提案者 T，用于匹配当前协商，不允许其他可能干扰自己的发送者。

### 8.4 已确认链路的周期检查

对于本地已确认 TX：

```text
T → U：
    除U以外，如果出现新的R属于T的干扰邻居，则释放或退避。
```

对于本地已确认 RX：

```text
T → U：
    除T以外，如果出现新的S属于U的干扰邻居，则释放或通知对端。
```

多个已知链路必须逐条检查，不能只检查第一条。

### 8.5 未知占用的处理

如果 RU 只有 bitmap 报告，没有完整链路端点：

```text
不允许暴露复用
可以保留传统2-hop忙闲约束
```

这是低开销方案保证隐藏终端安全性的必要保守回退。

## 9. 两轮 RU 搜索

发送端仍可使用两轮搜索，但判据从简单位图改为链路感知。

### 第一遍：完全空闲 RU

```text
本地FREE
没有已知链路
没有unknownOccupancy
没有twoHopBitmap报告
```

### 第二遍：方向可复用 RU

```text
本地FREE
unknownOccupancy == FALSE
每条已知链路(S→R)均满足：
    R不是新发送端T的干扰邻居
```

第二遍通过后只进入 `TX_PROPOSED`，最终仍需 U 完成接收端选择。

如果第一遍已找到足够 RU，则不执行第二遍，避免无必要地占用可复用资源。

## 10. 完整协商过程

以 `C → D` 复用已有 `B → A` 的 RU0 为例：

### 10.1 C 提议

C 知道：

```text
RU0已有B→A
A不是C的干扰邻居
```

C 发送现有周期 FI：

```text
nodeIdOfFI = C
RU0:
    busy = TX_PROPOSED
    srcNodeId = C
    dstNodeId = D
    epoch = n
```

C 本地为 `TX_PROPOSED`，不发送数据。

### 10.2 D 选择

D 检查：

```text
本地RU0可用
B不是D的干扰邻居
epoch=n有效
```

D 接受后进入 `RX_SELECTED`，并通过下一次正常 FI 返回：

```text
nodeIdOfFI = D
RU0:
    busy = RX_SELECTED
    srcNodeId = C
    dstNodeId = D
    epoch = n
```

### 10.3 C 发布最终确认

C 收到匹配的 RX 选择后进入 `TX_SELECTED`，再次检查没有新增冲突，然后在下一次正常 FI 中发布：

```text
nodeIdOfFI = C
RU0:
    busy = CONFIRMED
    srcNodeId = C
    dstNodeId = D
    epoch = n
```

发布后进入 `TX_CONFIRMED`，允许 `SF_TX_DATA`。

### 10.4 D 完成 RX 确认

D 收到 C 的确认后进入 `RX_CONFIRMED`，后续通过自己的 FI 发布同一链路的确认。

最终：

```text
RU0：B → A
RU0：C → D
```

整个协商只复用现有周期 FI，不增加专用控制消息。

## 11. 隐藏终端保护

拓扑：

```text
A → B ← C
```

A、C 互相隐藏，但都在 B 的干扰范围内。

当第二条链路尝试复用同一 RU 时：

- 新发送端会检查已有接收者 B 是否属于自己的干扰邻居；
- B 作为接收端也会检查另一个发送者是否属于自己的干扰邻居。

由于两条链路的接收者都是 B：

```text
B属于新发送端的干扰邻居
```

所以新提案在发送端就会被拒绝；即使由于信息缺失被发出，B 也会拒绝选择。

如果 RU 的方向信息不完整，`unknownOccupancy` 进一步保证保守阻止。

## 12. Used RX 场景

已有：

```text
F → H
```

新增：

```text
J → A
```

需要满足：

```text
H不是J的干扰邻居
F不是A的干扰邻居
```

J 先检查自己不会干扰 H，A 再检查自己不会受到 F 干扰。

因此：

- A 不能因为 H 是已知 RX 就简单禁止所有 RX 复用；
- A 不能作为新发送端干扰 H；
- A 可以作为接收端接受 J，但必须由 J 和 A 分别完成两侧判断。

“J 不是 H 的一跳节点”可以被纳入 J 的发送端判据，而不再只是示例中的口头假设。

## 13. ACK/HARQ 冲突恢复

### 13.1 统计对象

为每个 `(dstNodeId, RU)` 维护：

```text
txAttempts
ackSuccess
ackTimeout
nackCount
consecutiveFailurePeriods
```

### 13.2 处理原则

单次 ACK 失败不能直接证明冲突，也可能是：

- 瞬时衰落；
- 弱链路；
- ACK 帧自身受干扰；
- 时序或收发状态不一致。

因此：

```text
单次失败：
    记录，不立即释放

连续多次失败：
    标记RU可疑，降低再次使用优先级

多个周期成功率持续偏低：
    释放RU并进入随机退避

失败同时出现额外TX/RX报告：
    优先按冲突处理

没有额外占用但长期链路质量差：
    优先调整MCS、路由或父节点
```

ACK 帧冲突应与数据帧冲突区分，避免数据已成功却因 ACK 丢失而不必要地释放 RU。

## 14. 邻居选择公平性

路由表决定最终下一跳，调度器不替代路由选择。对多个有需求的一跳链路，建议采用：

```text
第一层：业务优先级和控制/重传业务
第二层：等待周期数，防止饿死
第三层：积压和需求缺口
同层内部：轮转，避免固定低ID优先
RU需求：按实际MCS换算
```

每条链路记录：

```c
waitPeriods;
backlogBytes;
demandRuNum;
candidateRuNum;
```

资源紧张时可适当优先候选 RU 较少的受限链路，但必须保留等待时间和最小资源保障，避免只偏向强链路。

## 15. 与原方案的兼容策略

FI 结构大小不变，有利于渐进部署，但 `busy=3` 和 `epoch` 属于新语义，仍需要版本约束。

建议：

```text
全网支持改进版本：
    开启方向复用

存在旧版本节点：
    默认保守模式
    新节点仍识别旧FI
    旧节点看到busy=1/2时按原方式保守阻止
    busy=3只在新节点之间生效
```

可以通过网络级能力字段或配置统一开启，而不是假设所有节点天然理解新状态。

旧节点忽略 `RX_SELECTED` 不会造成它主动复用，但会降低新节点的协商成功率，因此混合网络不应默认开启激进复用。

## 16. 调用关系建议

```text
初始化：
    初始化本地RU状态、邻居集合、链路占用视图、epoch和ACK统计

周期处理：
    更新邻居质量与数据/干扰集合
    更新业务需求和链路等待时间
    检查超时、方向冲突和ACK失败
    按公平策略选择目的链路
    执行两轮RU搜索
    发布提案、选择、确认或释放
    更新sfAssignMap
    清理过期FI和未知占用

接收FI：
    校验版本、节点ID、RU范围和状态
    从src/dst恢复已知链路方向
    更新twoHopBitmap对应的保守占用提示
    无法恢复方向时设置unknownOccupancy
    按RU/src/dst/epoch匹配协商状态
    更新本地状态并刷新sfAssignMap
```

## 17. 实现顺序

建议分阶段实施：

```text
阶段1：邻居质量分层
    区分数据邻居、干扰邻居和弱父节点保活

阶段2：FI状态机
    复用busy=3、reserved作为epoch
    实现TX/RX协商和超时

阶段3：方向复用
    实现canPropose/canSelect和unknownOccupancy回退

阶段4：调度与公平性
    轮转、等待时间、实际MCS和积压控制

阶段5：ACK闭环
    按RU统计、失败退避和冲突恢复

阶段6：兼容与压缩评估
    混合网络测试
    评估是否需要可变长度活跃RU项
```

## 18. 验证场景

至少覆盖：

| 场景 | 预期结果 |
|------|----------|
| 单链路 `A → B` | 完成提议、选择、确认并正常收发 |
| 典型暴露 `B → A`、`C → D` | 两侧条件满足时复用同一 RU |
| 隐藏终端 `A → B ← C` | 第二条链路不能获得相同 RU |
| Used RX：`F → H`、`J → A` | 两侧均满足条件时允许并行 |
| 多条已知链路 | 每条都检查，不只检查第一条 |
| 只有 bitmap、没有方向信息 | 设置 unknownOccupancy，保守阻止 |
| 延迟或重复 FI | epoch不匹配时不能完成错误确认 |
| epoch回绕 | 超时和周期号能防止旧状态复活 |
| 连续FI丢失 | 不错误长期保留占用，也不频繁误释放 |
| 唯一弱父节点 | 降级保活并继续选父，不按正常强链路分配 |
| 数据成功但ACK丢失 | 不立即按数据冲突释放RU |
| 多邻居持续不同负载 | 不出现固定低ID长期占优或高ID饿死 |
| 新旧节点混合 | 默认保守模式，不发生不兼容的激进复用 |

## 19. 方案边界

1. 单个 `resourceUnitStatus/RU/FI` 仍不能完整转发多条并行链路，复杂二跳场景必须依靠 `unknownOccupancy` 保守回退。
2. 3 bit `epoch` 只能降低相邻协商混淆，不能完全消除延迟报文和回绕风险。
3. 一跳/干扰邻居关系只是实际无线干扰的近似，非对称信道仍需要 ACK/HARQ 纠正。
4. 不增加 FI 开销的代价是本地需要维护更多链路状态、质量统计和冲突记录。
5. 如果未来主要需求变成同一 RU 多链路并行和复杂二跳传播，应重新评估压缩 TX/RX 位图，而不是继续扩展单状态项的语义。

## 20. 总结

改进版 `DYNAMIC_SF_ALLOC` 的核心不是简单取消 `busy` 限制，而是：

> **利用现有 src/dst 表达链路方向，由新发送端检查已有接收者、由新接收端检查已有发送者，通过现有 FI 完成选择确认，并以未知占用回退和 ACK 反馈保证安全。**

该方案在典型暴露终端场景下可以不增加空口开销地提高空间复用率；在复杂多链路、非对称信道和高动态拓扑下，则需要保守回退、质量评估和 ACK 闭环共同保证可靠性。

## 21. 当前代码落地范围

当前 `nw/src/nw_resource_grant.c` 已实现本方案的轻量核心，用于支持典型暴露节点复用：

1. 新增本地 `resourceLinkReports`，按 FI 发布者保存每个 RU 的 `srcNodeId/dstNodeId`，不增加任何 FI 字段或消息开销。
2. `isExposedResourceReusable()` 使用本节点一跳邻居表和全网 `connectMap`，检查每条已知 `S→R` 与新链路 `T→U`：
   - R 不能是 T 的干扰邻居；
   - S 不能是 U 的干扰邻居；
   - 本节点不能把同一 RU 同时分给不同 TX 链路，也不能同时 TX/RX；
   - 缺少有效方向信息或存在未知两跳占用时，保守禁止复用。
3. `search_available_resource()`、`confirm_preAllocate_resource()` 和 `detect_resource_conflict()` 已统一接入该判据。
4. FI 合并时，可复用的本地 TX 状态不会被邻居占用覆盖；发往本节点的 RX 状态优先保留。
5. `update_tx_rx_sf_schdl()` 仅在 RU 的目的节点是本节点时设置 `SF_RX_DATA`，不再因为任意邻居占用就强制监听。

当前实现依赖拓扑 `connectMap` 判断目的端与已有发送者的关系，因此没有额外引入 `busy=3` 的接收端选择流程。拓扑关系不完整、非对称或过期时，仍可能出现误判，需要按保守配置处理。

以下仍属于后续设计，**尚未包含在本次代码落地中**：

- `busy=3` 的显式 RX_SELECTED 协商；
- `reserved` 作为 3 bit `epoch`；
- 邻居质量分层及唯一弱父节点降级策略；
- ACK/HARQ 按 RU 统计和失败退避；
- 等待时间、业务优先级和公平性改进。
