### 对象关系与主要调用方向

```mermaid
classDiagram
    class MFTDMAHelper
    class MFTDMAMacNetDevice
    class MFTDMAMac
    class MFTDMAController
    class DarpaWirelessChannel
    class TDMA_table
    class TDMA_slot
    class TDMA_queue
    class Acknowledgment
    class RandomSlotSelection
    class SlotSelectionAIModule
    class MFTDMASlotGrid
    class MFTDMAExternalSlotGrid

    MFTDMAHelper --> MFTDMAMacNetDevice : 创建并安装
    MFTDMAHelper --> DarpaWirelessChannel : 创建共享信道
    MFTDMAMacNetDevice *-- MFTDMAMac : 构造时创建
    MFTDMAMacNetDevice *-- MFTDMAController : 构造时创建
    MFTDMAMacNetDevice *-- RandomSlotSelection : 构造时创建
    MFTDMAMacNetDevice --> DarpaWirelessChannel : SetChannel/Add
    MFTDMAMac --> TDMA_table : 实际超帧
    MFTDMAMac --> MFTDMAController : 周期调度
    MFTDMAMac --> DarpaWirelessChannel : AddPacket
    MFTDMAMac *-- Acknowledgment : ACK 状态
    TDMA_table *-- TDMA_slot : 每信道每时隙一个
    TDMA_table *-- TDMA_queue : 广播队列和目的队列
    RandomSlotSelection --|> SlotSelectionAIModule : 实现随机策略
    SlotSelectionAIModule --> MFTDMASlotGrid : 本地占用
    SlotSelectionAIModule --> MFTDMAExternalSlotGrid : 外部占用
    MFTDMAController --> MFTDMAMac : tx_MAC/process_other_MAC
    MFTDMAController --> RandomSlotSelection : interloop_steps
    DarpaWirelessChannel --> MFTDMAMac : Receive
```


### (`tdma_table.cpp` ns-3 / MFTDMA MAC 资源表)的结构与调度逻

```mermaid
flowchart TB
    TB["TDMA_table 超帧资源网格"]
    subgraph GRID["table: map 键为 通道 × 时隙"]
        S1["TDMA_slot ch0 slot0 UNUSED"]
        S2["TDMA_slot ch0 slot3 CONTROL_BROADCAST"]
        S3["TDMA_slot ch2 slot5 UNICAST_SEND 指向 MAC_A"]
        S4["TDMA_slot ch0 slot5 RECEIVE 来自 MAC_A"]
    end
    subgraph QS["table_queues: map 键为 目的 MAC"]
        Q1["广播控制队列 BROADCAST / CONTROL / AI"]
        Q2["单播队列 MAC_A"]
    end
    MAC["MFTDMAMac 负责 PHY 调度与 ACK 生成"]
    TB --> GRID
    TB --> QS
    TB -->|SetMac| MAC
    MAC -->|table_add_packet 入队| QS
    MAC -->|table_get_next_tx_message 取包| TB
    Q2 -->|聚合或按 MCS 取数| S3
    S4 -->|反向搭载 ACK| Q1
```
- `三层对象模型`

```mermaid
flowchart LR
    SF["超帧 T_sframe"] --> SL["时隙 k 长度 T_slot = T_sframe 除以 N_slot"]
    SL --> G["0 到 GUARD_MS_COUNT 保护间隔 禁止发射"]
    G --> D["GUARD 到 T_slot 减 ACK_QUEUE_SIZE 数据窗 广播或单播发送"]
    D --> K["末尾 ACK_QUEUE_SIZE 毫秒 ACK 窗 二次切信道收对端 ACK"]
```
- 时隙内部时间结构

```mermaid
flowchart TB
    TB["TDMA_table 超帧资源网格"]
    subgraph GRID["table: map 键为 通道 × 时隙"]
        S1["TDMA_slot ch0 slot0 UNUSED"]
        S2["TDMA_slot ch0 slot3 CONTROL_BROADCAST"]
        S3["TDMA_slot ch2 slot5 UNICAST_SEND 指向 MAC_A"]
        S4["TDMA_slot ch0 slot5 RECEIVE 来自 MAC_A"]
    end
    subgraph QS["table_queues: map 键为 目的 MAC"]
        Q1["广播控制队列 BROADCAST / CONTROL / AI"]
        Q2["单播队列 MAC_A"]
    end
    MAC["MFTDMAMac 负责 PHY 调度与 ACK 生成"]
    TB --> GRID
    TB --> QS
    TB -->|SetMac| MAC
    MAC -->|table_add_packet 入队| QS
    MAC -->|table_get_next_tx_message 取包| TB
    Q2 -->|聚合或按 MCS 取数| S3
    S4 -->|反向搭载 ACK| Q1
```
- TX 决策流水线` table_get_next_tx_message`