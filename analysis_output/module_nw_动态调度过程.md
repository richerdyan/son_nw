# module/nw 动态子帧调度过程

> 分析对象：`module/nw/src/nw_sf_scheduler_dyn.c`、`module/nw/inc/nw_sf_scheduler_dyn.h`
>
> 编译开关：`DYN_SF_SCHDL`
>
> 动态调度采用**中心节点（Center Node，ID=1）集中决策、子节点（Sub Node）接收执行**的架构，按**半帧（half_flag=0/1）**为周期进行资源分配。

---

## 1. 核心概念与数据结构

### 1.1 关键常量

| 常量 | 值 | 说明 |
|------|-----|------|
| `CENTER_NODE_ID` | 1 | 中心节点 ID |
| `MAX_NODE_CNT` | 25 | 最大节点数（1 中心 + 24 子节点） |
| `PRIORITY_CNT` | 3 | 业务优先级数：P0（最高）、P1、P2（最低） |
| `PRI0/1/2_WEIGHT` | 5 / 3 / 1 | 各优先级权重 |
| `HARQ_RTT` | 19 | HARQ 往返时延阈值，用于上下行方向翻转 |
| `HALF1_START_RF / HALF1_END_RF` | 4 / 19 | 前半帧无线帧范围 |
| `HALF2_START_RF / HALF2_END_RF` | 20 / 3 | 后半帧无线帧范围 |

### 1.2 核心数据结构

```c
// 子帧请求：按优先级统计请求子帧数与重传次数
typedef struct {
    u8  retxCnt[PRIORITY_CNT];   // 各优先级重传次数
    u16 reqSfNum[PRIORITY_CNT];  // 各优先级请求子帧数
} sfReq_t;

// 调度表项
typedef struct {
    u8 nodeId;        // 发送节点 ID
    u8 targetN;       // 目标节点 ID
    u8 isFxSf;        // 是否为固定子帧
    u8 srNodeId[3];   // 可发送 SR 的节点
} sfSchdlTab_t;
```

全局数组：

- `sfReq[2][MAX_NODE_NUM]`：`[0]` 存放上行请求（子节点→中心），`[1]` 存放下行请求（中心→子节点）。
- `sfSchdlTab[32][10]`：32 个无线帧 × 10 个子帧的调度结果表。
- `sfAssignMap`：本地节点信息中的子帧分配图，记录每个子帧的动作（`SF_TX_DATA`、`SF_RX_DATA` 等）和 PHY 子帧类型。

---

## 2. 初始化：`nw_scheduler_init()`

位置：`module/nw/src/nw_sf_scheduler_dyn.c:1480`

主要工作：

1. 清空调度表、子帧分配图和请求统计。
2. 为每个无线帧的 SF0/SF1 预分配固定资源：
   - **RF0~3、RF16~19**：中心节点发送 Beacon，子节点接收。
   - **RF4~15、RF20~31**：各子节点按固定偏移占用 SF0 发送 Beacon、SF1 发送控制数据。
3. 统计空闲子帧总数 `freeSfTotal` 和各半帧固定子帧数 `fixSfNumHalf`。

---

## 3. 中心节点半帧调度：`nw_sf_scheduler(half_flag)`

位置：`module/nw/src/nw_sf_scheduler_dyn.c:1918`

每个半帧执行一次，完整流程如下。

### 3.1 重建固定资源与干扰测量配置

调用 `nw_set_fixed_sf_and_act()`（`:1691`）：

- 清空当前半帧的调度表和分配图。
- 重新写入 Beacon、控制数据等固定子帧。
- 调用 `nw_set_meas_sf()`（`:224`）根据 `intfParamInfos` 配置干扰测量子帧（`SF_INTF_MEAS0~3`），并标记为固定子帧。

剩余可动态分配子帧数：

```c
remain_subframe = fixSfNumHalf[half_flag] - measSfCnt;
```

### 3.2 汇总带宽请求

- **上行请求**：通过 `nw_sf_req_s_rx_hdl()`（`:2386`）接收子节点发来的 `NW_BANDWIDTH_REQUEST`，写入 `sfReq[0][nodeId-1]`。
- **下行请求**：通过 `nw_sf_req_msg_hdl()`（`:2433`）接收本地 MAC 的带宽需求消息，写入 `sfReq[1][tNodeId-1]`。

### 3.3 计算权重并分配子帧

权重计算函数 `calc_node_w()`（`:171`）：

```c
weight = Σ (priority_weight[p] × (5 + min(retxCnt[p], 4)))
// priority_weight = {5, 3, 1}
```

分配策略（`:1983~2031`）：

- 若总请求数 ≤ 剩余资源：全部满足。
- 否则：先按权重比例分配，再将剩余子帧按节点权重从高到低逐一补齐。
- 使用 `sort_node_by_w()`（`:189`）对节点按权重降序排序。

### 3.4 上行子帧分配

遍历当前半帧的空闲子帧（`:2065~2121`）：

- 按优先级 P0→P1→P2 的顺序。
- 同一优先级内按节点权重从高到低分配。
- 分配结果写入 `sfSchdlTab`，中心节点本地动作标记为 `SF_RX_DATA`。

### 3.5 下行子帧分配：`nw_c_tx_schdl()`

位置：`:856`

- 单独为中心节点的下行数据分配子帧。
- 同样采用权重比例分配 + 剩余补齐策略。
- 中心节点动作标记为 `SF_TX_DATA`，目标为对应子节点。

### 3.6 HARQ 方向调整：`ha_sf_check()`

位置：`:1164`

- 检查连续分配给同一节点的子帧。
- 当某一方向（上行或下行）连续子帧数达到 `HARQ_RTT = 19` 时，翻转该节点的上下行方向，避免 HARQ 反馈超时。
- 利用剩余空闲子帧补偿被翻转的节点，保持总分配数不变。

### 3.7 生成调度广播：`nw_gen_band_confirm_sdu()`

位置：`:1074`

生成 `NW_BANDWIDTH_GRANT` SDU，格式包括：

1. 消息类型、无线帧号、半帧标志、广播方式。
2. 160 bit 位图：标记当前半帧中哪些子帧被动态分配。
3. 每个被分配子帧的 `{nodeId, targetN}` 列表。

SDU 暂存于 `sdu_buff`，由 `nw_pre_band_conf_sdu()`（`:2201`）在合适时机通过 `put_ctlmsg_inbuff()` 交给 MAC 层发送。

### 3.8 设置 PHY 子帧类型：`nw_set_sf_type()`

位置：`:1333`

根据子帧是否连续分配，设置 PHY 子帧类型：

| 场景 | 子帧类型 |
|------|----------|
| 单独子帧 | `singleSfType` |
| 连续块首 | `firstSfType` |
| 连续块中 | `midSfType` |
| 连续块尾 | `lastSfType` |

### 3.9 清理

清空 `sfReq`，准备下一半帧调度。

---

## 4. 子节点接收调度：`nw_set_schdl_table()`

位置：`module/nw/src/nw_sf_scheduler_dyn.c:2235`

处理流程：

1. 仅子节点处理，且 SDU 来源必须为中心节点。
2. 校验半帧标志与当前无线帧是否匹配。
3. 通过 `bConfCnt` 防止重复处理同一次调度。
4. 解析位图和分配列表，逐个子帧设置本地动作：

| 条件 | 本地动作 |
|------|----------|
| 自己是发送方 | `SF_TX_DATA` |
| 中心节点发给自己 | `SF_RX_DATA` |
| 其他节点间传输 | `SF_RX_NO_ACTION` |

---

## 5. 请求与反馈接口

| 接口 | 位置 | 说明 |
|------|------|------|
| `nw_sf_req_s_rx_hdl()` | `:2386` | 中心节点接收子节点上行带宽请求 |
| `nw_sf_req_msg_hdl()` | `:2433` | 中心节点接收本地 MAC 下行带宽需求 |
| `nw_sf_tx_fin_msg_hdl()` | `:2466` | 控制子帧发送完成，更新 `ctrlSfNum` |
| `nw_clr_bConfCnt()` | `:2379` | 清除调度接收计数 |

---

## 6. 运行时查询：`nw_get_sf_schdl_infos_dyn()`

位置：`:2484`

供 L1C 在每个子帧查询最终执行动作。会根据当前网络状态、邻居表、干扰测量开关等动态修正：

- 未入网或目标不在一跳邻居内时，将 `SF_TX_DATA` / `SF_RX_DATA` 降级为 `SF_RX_NO_ACTION`。
- 中心节点的 `SF_TX_BEACON_SF1` 在有控制数据时切换为 `SF_TX_CTRL_DATA`。
- 干扰测量功能关闭时，测量子帧动作设为 `SF_RX_NO_ACTION`。

---

## 7. 整体流程图

```mermaid
flowchart TD
    subgraph 子节点
        A[产生上行数据需求] --> B[发送 NW_BANDWIDTH_REQUEST]
        C[接收 NW_BANDWIDTH_GRANT] --> D[nw_set_schdl_table 解析调度表]
        D --> E[按表执行 SF_TX_DATA / SF_RX_DATA]
    end

    subgraph 中心节点
        F[nw_sf_req_s_rx_hdl 接收上行请求] --> G[nw_sf_req_msg_hdl 接收本地下行需求]
        G --> H[nw_sf_scheduler 半帧调度入口]
        H --> I[重建固定子帧 + 干扰测量配置]
        I --> J[计算节点权重]
        J --> K[按比例分配上行/下行子帧]
        K --> L[ha_sf_check HARQ 方向调整]
        L --> M[nw_gen_band_confirm_sdu 生成调度广播]
        M --> N[nw_set_sf_type 设置 PHY 子帧类型]
        N --> O[通过 MAC 广播 NW_BANDWIDTH_GRANT]
    end

    B --> F
    O --> C
```

---

## 8. 调度算法要点总结

1. **集中式调度**：仅中心节点执行资源分配，子节点被动接收。
2. **半帧粒度**：以 16 个无线帧为一个调度周期，分为前半帧（RF4~19）和后半帧（RF20~3）。
3. **优先级 + 重传权重**：P0 > P1 > P2，重传次数越多权重越高，但重传计数上限为 4。
4. **比例分配 + 补齐**：先按权重比例分配，剩余资源按权重顺序补齐，避免资源浪费。
5. **HARQ 保护**：连续同向子帧达到 19 个时强制翻转方向，保证 HARQ 反馈及时。
6. **固定资源优先**：Beacon、控制数据、干扰测量子帧优先占用，剩余资源才用于动态数据调度。
