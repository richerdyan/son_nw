## 9. L1C 物理层控制与驱动（module/l1c：phyctrl/sysctrl/l1drv/testphy）

### 9.1 职责与定位

L1C 夹在 NW 调度器与自研 PHY（Zynq PL 上的 DSP+FPGA）之间，是协议栈里唯一把「调度语义」翻译成「消息+寄存器」的一层。NW 给出的是按 (superframe, frame, subframe) 查表得到的 `sf_schdl_t{sfType, action, nodeId}`（`module/l1c/src/l1c_sysctrl.c:808`）；PHY 只认两种输入：一条 4 字节对齐的 TLV 配置消息（写进 DSP 共享内存窗口），以及 FPGA 寄存器里的若干 bit 域。

有一条容易看错的分层线：**`l1c_phyctrl.c` 全文没有任何一处直接读写寄存器**（无 `l1drv_` 调用、无 0x9xxxxxxx 字面量），它只调 `l1i_set_sys_param()` 往 TLV 表里填值（`module/l1c/src/l1_interface.c:61`）。真正的搬运落在别处：`l1drv.c`（DSP 窗口与子帧计数）、`l1c_txctrl.c:1235`（`IF_PUSCH_CFG` 直写 0x9000C000）、`os/os_porting.c:967`（把 RX 段地址交给 FPGA）。phyctrl 是「配置语义生产者」，l1drv 是「搬运工」，这个分工是理解本章的第一把钥匙。

| 通道 | 载体 | 方向 | 位置 |
|---|---|---|---|
| 配置消息 | TLV 表 → `l1api_request_create` → `l1drv_write_dsp` | L1C→DSP 共享内存 | `module/l1c/src/l1drv.c:242` |
| 子帧参数 | `IF_PUSCH_CFG_S` memcpy 到 0x9000C000 | L1C→FPGA | `module/l1c/inc/l1drv.h:20` |
| 数据面 | HARQ slice DMA、FPGA RX 段地址 | 双向 | `module/l1c/src/l1c_phyctrl.c:1585` |

上行只有一条：DSP 把 rx_ind 写进共享内存 ping/pong 区，L1C 在毫秒节拍里**主动轮询**长度寄存器并解析，没有接收中断（`module/l1c/src/l1c_sysctrl.c:675`）。

L1C 是硬实时任务：优先级 2、仅次于 timer（`module/include/ps_sw_config.h:130`），每 1ms 必须走完「读时间—算调度—发 TLV」全过程，且配置与数据要在同一子帧内交付，否则 DSP 只能按上一拍配置工作。这正是决策被提前到 n-4/n-3/n-2 三拍的全部原因——留给 MAC 填 PDU 的时间只有 1~3ms。

### 9.2 文件清单

| 文件 | 行数 | 职责 |
|---|---|---|
| `src/l1c_phyctrl.c` | 4040 | PHY 控制主体：TLV 生产、启动/同步状态机、rx_ind 处理、HARQ 切片与 TPC |
| `inc/l1c_phyctrl.h` | 367 | 状态枚举、TPC/HARQ 窗口结构、内部 API 声明 |
| `src/l1c_sysctrl.c` | 1300 | 1ms 节拍分发、DSP 消息收发与 rx_ind 解析、n-3/n-4 调度推进、周期上报 |
| `inc/l1c_sysctrl.h` | 25 | 仅 `l1c_sysctrl_t`（sfn/sf 校验快照）与 4 个原型 |
| `src/l1drv.c` | 322 | 寄存器读写宏、DSP ping/pong 消息窗口、`IF_PUSCH_CFG` 组装、子帧计数 |
| `inc/l1drv.h` | 132 | 地址/缓冲区尺寸宏、`IF_PUSCH_CFG_S`、`l1drv_private_t` |
| `src/testphy.c` | 1152 | 已废弃的 PC 仿真 TLV 录制器（见 9.8） |
| `inc/l1c_common.h` | 291 | 全局 `l1c_t`、dsp tx/rx 位图、功率/MCS 统计结构 |
| `inc/utilities_def.h` | 222 | HARQ/节点上限、TLV 无效值、字节序宏、子帧数据类型枚举 |

与本章强耦合但另章负责的四个文件是 `l1c_txctrl.c`、`l1crx_task.c`、`l1_interface.c`、`psinterface.c`：本章只在接口边界处点到，不展开其内部实现。

### 9.3 关键数据结构

| 结构 | 关键字段 | 用途 | 出处 |
|---|---|---|---|
| `l1c_t` | `frame/subframe/superframe`、`action_n3/n4`、`subframe_structure_n3/n4`、`nodeid_n2..n4`、`txbuffer[2]`、`dsp_command/dsp_rx_cmd`、`stIFPUSCHCfg` | 全 L1C 唯一调度上下文，n-4 预置、n-3/n-2 使用 | `module/l1c/inc/l1c_common.h:179` |
| `l1c_phyctrl_t` | `phyctrl_mode`、`phy_next_msg`、`phy_fail_count` | 启动/同步状态机的两个指针 | `module/l1c/inc/l1c_phyctrl.h:97` |
| `l1drv_private_t` | `txfpgaBuffUnitTb[2]`、`dspTxDmaBuff/dspRxDmaBuff`、`rxForfpgaWriteAddr` | 记录当前 DMA 缓冲地址，交给 FPGA/DSP | `module/l1c/inc/l1drv.h:101` |
| `IF_PUSCH_CFG_S` | `ulPuschEncBaddrTb0/1`、`sonPcchSymBitmap:28`、`sonPschTbNum:1`、`ulPuschEncDmaStart:1` | 上行 PSCH 的 FPGA 描述符 | `module/l1c/inc/l1drv.h:81` |
| `l1c_sysctrl_t` | `subframe_check/frame_check` | 记录上一拍时间，用于发现丢中断 | `module/l1c/inc/l1c_sysctrl.h:13` |
| `sliceAllocator_t` | `free_slices[1024]`、`stack_top`、`slice_bitmap` | HARQ PDU 切片 LIFO 分配器 | `module/l1c/inc/l1c_phyctrl.h:114` |
| `l1cTpcManage_t` | `tpcUlDlSyncTick`、`peerTpcMan[32]`、`tpcRes[32]` | 闭环/开环功控时钟与每节点状态 | `module/l1c/inc/l1c_phyctrl.h:235` |

`l1c_t` 里的 `nodeid_n2/n3/n4`、`subframe_datatype_n2..n4`、`action_n3/n4`、`subframe_structure_n3/n4` 不是冗余字段，而是一条三拍流水线的寄存器堆：n-4 预调度写 `*_n4`，进入 n-3 时整体前移（`update_subframe_schedule_n3n4`，`module/l1c/src/l1c_sysctrl.c:815`），n-2 再把节点号与数据类型抄到 `*_n2` 供接收配置使用。任一拍漏拷，都会让某一拍拿着旧值下发配置。

功率与 AGC 是四条相互独立的路径：初始发射功率随节点配置下发（`node_specific_config.tx_power`），AGC 参考电平走 `agc_ref`，增益表分两级下发（`ENUM_TLV_GAIN_TABLE_CONFIG0/1`），动态功控则由 `g_l1cTpcMan` 按每节点开环 `openLoopVal`/闭环 `closeLoopVal` 折算成 `tx_power_ctrl_tlv_t`（`adjust_txPwr_dB`+`ctrl_type`）。注意当前配置是 `L1_CTPC_EN=0`、`L1_OTPC_EN=0`、`TX_PWR_FIXED=1`，即闭环/开环全关、只走固定功率，`tx_adaptive_pwr_ctrl` 在 `txPwrFixMode==e_TX_PWR_VAL_FIXED` 时会直接返回（`l1c_phyctrl.c:884`）；功率上下限为最大 27dB、衰减 0~89dB（7100 平台最小 30dB）（`:949`）。

时间基准来自一个位域联合体，语义是「采样号 / 子帧号 / 帧号同处一个 32 位寄存器」，这解释了为什么 L1C 只读子帧号、帧号靠软件自增：

```c
/* module/l1c/src/l1drv.c:300 */
typedef union { u32 st; struct{
    u32 Sample_Number : 15;  u32 Sub_Frame_Index : 4;
    u32 Frame_Index   : 10;  u32 Rsv : 3; }; } DL_TIMER_STRU;
...
dltimer.st = l1drv_reg_read(LTEUE_SYS_SUBFRAME_REG);   /* 0x9010F018 */
return dltimer.Sub_Frame_Index;
```

### 9.4 关键函数与调用关系

**A. 驱动层（l1drv.c）**

| 函数 | 行 | 说明 |
|---|---|---|
| `l1drv_reg_write` / `l1drv_reg_read` | 116 / 126 | 把地址强转 `VUINT32*`（volatile u32）直接解引用，无屏障、无返回值检查 |
| `l1drv_buffer_init` | 56 | 申请 DSP TX(512B)/RX(1024B) 无 cache 缓冲；PC_TEST 下退化为静态数组 |
| `l1drv_prepare_fpga` | 149 | 把 TB 地址/长度、TB 数、PCCH 符号位图、DMA 启动位填进 `l1c.stIFPUSCHCfg` |
| `l1drv_write_dsp` | 242 | 按子帧奇偶选 ping/pong，写偏移/长度寄存器后临界区 memcpy 报文 |
| `l1drv_get_sys_subframe` | 312 | 读 0x9010F018 取 `Sub_Frame_Index`（PC_TEST 返回 `g_testsfn%10`） |

```c
/* module/l1drv/src/l1drv.c:258 —— 两写一拷即「发一条消息给 DSP」 */
if (L1DRV_PING == ulDspPingPongFlag) ulDspOffsetSize = 4;
else ulDspOffsetSize = 4 + 4 + DSP_TX_DMA_BUFF_SIZE;
l1drv_reg_write(LTEUE_DSP_TX_BASE, ulDspOffsetSize << 16);
l1drv_reg_write(LTEUE_DSP_TX_BASE + ulDspOffsetSize, ulLength << 16);
/* 临界区 */ memcpy((void*)(LTEUE_DSP_TX_BASE + ulDspOffsetSize + 4), buf, ulLength);
```

**B. 配置 TLV 生产（phyctrl）**：`set_data_rx_config_tlv`:1111（n-2 下行接收）、`set_subframe_structure_type_tlv`:1150（n-3 子帧结构与收发类型）、`set_channel_control_tlv`:1412（DETACHED / DL_SYNCHRONIZED / DL_UL_SYNCHRONIZED 三态）、`set_node_specific_config_tlv`:1425（天线/带宽/节点号/AGC 参考/初始功率/AFC/网络 ID）、`set_rf_config_tlv`:1450、`set_gain_table0/1_tlv`:1476/1491、`set_node_search_control_tlv`:1506、`set_fast_lock_tlv`:1523、`set_init_interference_tlv`:1542、`set_dsp_reset_tlv`:1575、`set_tx_pwr_ctrl_config_tlv`:866。

**C. 状态机与调度（phyctrl）**：`l1c_phyctrl_init`:1019、`l1c_msgctrl_phy_start_hdl`:2809、`l1c_msgctrl_start_search_node_hdl`:2905、`l1c_msgctrl_start_beacon_tx_hdl`:3013、`update_subframe_structure`:1361、`l1c_tx_preschedule_process`:2502、`l1c_rx_preschedule_process`:2745、`l1c_set_rx_config`:2771、`send_subframe_tx_ind`:2100、`tx_adaptive_pwr_ctrl`:884 / `tx_abs_pwr_set`:913、`dma_config`/`dma_trigger_transfer`:989/1006。

**D. rx_ind 处理（phyctrl）**：总入口 `l1c_phyctrl_rxind_dsp_hdl`:3777 按位图逐项调 `start_cfm`:3291、`nodeinfo`:3313、`meas_report`:3426、`rf_status_check`:3508、`node_syn_status`:3669、`harq_ack_lost`:3717；`phy_err_report`:3710 与 `nodesearch_stop`:3500 为空实现。

**E. 节拍与系统控制（sysctrl）**：`l1c_sysctrl_interrupt_hdl`:1020、`l1c_sysctrl_process_msg_queue`:262、`l1i_send_dsp`:424、`l1_dsp_tx_dma_start`:390、`l1_dsp_sendCaliCmd`:406、`l1i_dsp_rx_dma_start`:675、`l1_dsp_rx_dma_end`:487、`l1c_sysctrl_dsp_rx_ready_hdl`:727、`l1c_sysctrl_update_timing`:79、`update_subframe_schedule_n3n4`:808、`l1c_sysctrl_schedule_dl_sync`:865 / `_dlul_sync`:893 / `_dsp_init`:951、`l1c_send_period_measment_report`:107、`l1c_send_stat_pdu_report`:172。

**F. testphy.c**：无有效函数（见 9.8）。

按命名即可归类：`set_*_tlv` 是纯配置生产者（不校验硬件、只置 `config_req`），`l1c_msgctrl_*_hdl` 是上层消息入口，`l1c_phyctrl_*_hdl` 是 rx_ind 处理器，`l1c_sysctrl_*` 负责节拍与收包，只有 `l1drv_*` 这几个函数真正碰硬件。

### 9.5 核心流程

**9.5.1 每毫秒主循环**：FPGA 子帧中断（IRQ 138 / ZYNQ7S 为 86）→ `isr_sub_frame_proc` 清 `0x90100080` bit1、读子帧号、`l1c_sem_give()`（`module/os/src/os_porting.c:913`）→ l1c Task 等到 `l1_sem` 后进入 `l1c_sysctrl_interrupt_hdl()`（`module/l1c/src/l1c_task.c:332`），顺序固定为：按 `phyctrl_mode` 归档调度 → 处理 l1cQ 消息 → `l1i_send_dsp()` 把本拍累积的 TLV 装成一条 `ENUM_L1API_CONFIG_REQUEST` 发出（`l1c_sysctrl.c:1020-1061`）。发送优先级是 start > stop > config，互斥于同一子帧（`l1c_sysctrl.c:429-450`）。

**9.5.2 启动与同步状态机**：`phy_next_msg` 与 `phyctrl_mode` 构成「等什么消息 / 到哪一步」的双指针（`l1c_phyctrl.h:35-60`）。

| 触发 | 处理 | 迁移 |
|---|---|---|
| APP_L1C_START_REQUEST | 置 `start_req`，读本地节点 ID/带宽/HARQ 进程数 | → WAIT_START_CFM |
| rxind START_CONFIRM | 下发 RF_CONFIG、NODE_SPECIFIC、CHANNEL_CONTROL(DETACHED) | → WAIT_RF_STATUS_CFM / DSP_START（`:3291`） |
| RF_STATUS=RF_CONFIG / RF_CONFIG_GAIN | 依次下发 gain table0 / table1 | → SETTING_RF（`:3564-3588`） |
| RF_STATUS=RF_OPENED | 置 RF_CONFIG_DONE，向 APP 发 `L1C_APP_DSP_STARTED`、向 NW 发 `L1C_NW_SYS_POWER_ON` | → NO_MSG（`:3522`） |
| NW_L1C_NODE_SEARCH_START | CHANNEL_CONTROL(DETACHED)+NODE_SEARCH_CONTROL(START) | → WAIT_INIT_NODE_INFO（`:2905`） |
| rxind NODE_INFO | 打包 `L1C_NW_NODE_INFO_RECEIVED` 给 NW | → WAIT_NODE_SYNC（`:3313`） |
| rxind NODE_SYN_STATUS=IN_SYNC | 用 DSP 报的 sfn/sf 覆盖本地，置 `is_first_dlsync_sfn` | → DL_SYNC（`:3669`） |
| 下一拍检测到该标志 | CHANNEL_CONTROL(DL_UL_SYNCHRONIZED)，重置 TPC/MCS 统计 | → DL_UL_SYNC（`l1c_sysctrl.c:749`） |
| NW_L1C_START_BEACON_TX（主节点） | 跳过 DL_SYNC 直接 DL_UL_SYNC | → DL_UL_SYNC（`:3013`） |

关键点：**小区/节点同步的权威时钟来自 DSP**。搜网时 DSP 上报每个候选的 `pci`（即 node id）、`celltiming`(Ts)、`norm_rssi/noise` 与 MIB（带宽/sfn/nodetype/networkid），L1C 原样转给 NW（`l1c_phyctrl.c:3337-3343`）；DL 同步后每个子帧的 sfn/sf 由 `ENUM_IND_SFN_SF_REPORT` 校准，`frame_check` 不符即整体重置帧号（`l1c_sysctrl.c:455-484`）。上行定时由 NW 下发 `ENUM_TLV_TIME_ADJ_CONFIG`（TA 范围 ±30720，正为推迟，`module/l1c/inc/l1_interface.h:187`）。

**9.5.3 n-4/n-3/n-2 三拍流水**：n-4 预调度决定「发不发、发多少」——`l1c_tx_preschedule_process` 判断 n 是否为本地 TX 时机（beacon/控制/数据，且拓扑连接有效），算 special PSCH 反馈大小、RA type、MCS 与最大 TB，再 `send_subframe_tx_ind` 通知 MAC_TX 填 PDU（`l1c_phyctrl.c:2502`、`:2100`）。n-3 决定「这一拍是什么结构」——`update_subframe_structure` 归一化 `subframe_tr_type` 为 TX/RX/MEASMENT/NO_TX_RX，并算出 n+3 的 frame/subframe/superframe 交给 `set_subframe_structure_type_tlv`（`:1361-1409`）。n-2 决定「怎么收」——`l1c_set_rx_config` 若见 `phy_rx_flag`，下发目标 fn/sfn、数据类型、源节点、`rx_window_ta`、`pa/pb`（`:2771`、`:1111`）。同一拍内所有 TLV 由 `config_req` 汇总，最后一次性发出。

子帧结构本身由 8 张符号位图描述：一个子帧 14 个符号、每符号 2 bit（0:GAP、1:PSCH、2:PCCH、3:AGC），对应 OneGP/TwoGP/SixGP/ZeroGP 各带/不带 AGC 的 8 种结构，随 `IF_PUSCH_CFG` 写给 FPGA（`module/l1c/src/l1drv.c:145`、`module/l1c/inc/l1_interface.h:228`）。

```c
/* module/l1c/src/l1drv.c:146 —— 按 sfStruType(0~7) 选符号位图 */
static u32 sulPcchSymBitmap[8]={0x155555B,0x1555559,0x55555B,0x555559,
                                 0x555B,0x5559,0x555555B,0x5555559};
```

**9.5.4 测量与上报**：DSP 每 PSCH 接收点报 `ENUM_IND_MEASUREMENT_REPORT`，`l1c_phyctrl_meas_report_hdl` 按 `itemBitmap` 逐项落 `g_meas_report_table`——cqi/ri、snr0/1、rssi0/1、rsrp0/1、agc，均为 Q(16.2)（`module/l1c/inc/l1_interface.h:507`）。命中 `rxWinAdj` 或 `snr` 时立刻向 NW 发 `L1C_NW_MEASUREMENT_REPORT` 做预同步（`l1c_phyctrl.c:3373`）；周期性上报由 AT 配置的 bitmap+interval 驱动，`l1c_send_period_measment_report` 把窗口内累积值打成 `L1C_APP_CHANNEL_QUALITY_REPORT` 并清零（`l1c_sysctrl.c:107`）。SNR 同时是 MCS 选择与闭环功控的输入。

**9.5.5 数据面与异常路径**：发送方向上，MAC 填好的 PDU 通过 `txbuffer[]` 交给 L1C，重传时 `copyHarqSliceToTxBuffer` 用 DMA 把 HARQ 切片成批搬进 TX 缓冲（`l1c_phyctrl.c:1585`）；接收方向上，L1C 提前把 `rxForfpgaWriteAddr` 写进 `RX_FPGA_SEG_REG`，FPGA 三个 TTI 后把 PDU 直接写进该地址（`os_porting.c:967`），L1C 再读 PHICH/PDSCH 控制字判定 CRC 与有效性。异常有两条：PHY 侧异常置位 `gulPhyExceptionFlag` 后，L1C 直接跳过整轮 rx_ind 处理（`l1c_sysctrl.c:730`）；DSP 需软复位时 `l1c_set_dsp_reset` 下发 `ENUM_TLV_DSP_RESET_CONFIG` 并把状态机退回 INIT，等 `dsp_reset_ready` 再重走 RF 配置（`l1c_phyctrl.c:3108`、`:3609`）。

### 9.6 关键全局变量与宏开关

| 名称 | 值 | 含义 |
|---|---|---|
| `MAX_SUBFRAME_NUM` / `MAX_FRAME_NUM` | 10 / 32 | 1 子帧=1ms、1 帧=10ms、superframe=320ms（`utilities_def.h:70`） |
| `bw_table[4]` | {25,50,100} | `bw_index`→PRB 数，即 5/10/20MHz（`l1c_phyctrl.c:33`） |
| `MAX_HARQ_PROC_NUM` / `MAX_NODE_NUM` | 64 / 32 | HARQ 进程与节点上限，63/31 为无效 ID（`utilities_def.h:18`、`sys_common.h:12`） |
| `TOTAL_NUM_OF_HARQ_SLICE_BUFF` | 1024 | HARQ PDU 切片池（`ps_sw_config.h:184`） |
| `LTEUE_DSP_TX_BASE` | 0xFFFFF000 / 0xFFFFC000 | DSP 共享内存基址，按 `ZYNQ7S` 分档（`l1drv.h:28`） |
| `DSP_TX/RX_DMA_BUFF_SIZE` | 512 / 1024 | 单条上行/下行消息上限（`l1drv.h:25`） |
| `NO_CACHE_BUFF_LEN` | 192KB | `.no_cache` 段，供 DMA/FPGA 直访（`l1drv.h:47`） |
| `L1_CTPC_EN` / `L1_OTPC_EN` / `TX_PWR_FIXED` | 0 / 0 / 1 | 闭环/开环功控全关，默认固定功率（`l1c_common.h:30`） |
| `ANTI_INTERFERE`/`COEXIST_OPTI_EN`/`DYN_SF_SCHDL`/`PC_TEST` | 编译期 | 抗干扰、共存、动态子帧、PC 仿真 |

全局变量：`l1c`（唯一上下文，`l1c_task.c:26`）、`l1c_phyctrl`（`l1c_phyctrl.c:84`）、`l1c_sysctrl`（`l1c_sysctrl.c:42`）、`l1drv_private`（`l1drv.c:22`）、`g_harqSliceBuffer/g_harqSliceAllocator`、`g_harqFbWinCtrl[32]`、`g_sharedPduBuffer[4][2]`、`g_rxSourceNode[10]`、`g_l1cTpcMan/g_l1cTxPwrCtrl`、`g_l1_mcs_statistic_*`。

带宽有两套索引：`bw_index` 用于数据子帧（PRB 数由 `bw_table` 映射），`ctrl_bw_index` 用于 beacon 与控制子帧（`set_node_specific_config_tlv` 分别下发 `tx_bw`/`ctrl_bw`）；beacon 与 `SF_TX_CTRL_DATA` 的 RBG 位图取自 `ctrl_bw_index`，其余子帧取 `bw_index`（`l1c_phyctrl.c:2659-2664`）。`l1c_init` 里把两者都置成 0x07「20M」，但 `bw_table[4]` 只有 3 个初值，索引 3 会取到 0——这个默认值必须被 app 的 `PS_DEFAULT_CONFIG` 及时覆盖（`l1c_task.c:243`）。

### 9.7 对外接口

| 方向 | 接口 | 说明 |
|---|---|---|
| 向上(APP) | START_REQUEST、PS_DEFAULT_CONFIG、DSPLOG/DSP_PRIVATE_REG、STATISTICS、SET_FIX_MCS/POWER | 在 `l1c_sysctrl_process_msg_queue` 统一分派（`l1c_sysctrl.c:276-331`） |
| 向上(NW) | NODE_SEARCH_START、START_BEACON_TX、TA_ADJUST、SUPERFRAME_UPDATE、INTERFERENCE_DETECT | 同上；反向上报 NODE_INFO/MEASUREMENT_REPORT/SYS_POWER_ON |
| 向下(PHY) | `l1i_set_sys_param`、`l1drv_reg_read/write`、`l1drv_prepare_fpga`、`l1drv_write_dsp`、`Dma_Data_Transfer` | 见 9.1 三通道 |
| 横向(MAC) | `L1C_TX_SF_TX_IND`、`L1C_TXMAC_TTI_IND`、`txMacDataEntryMsg` | n-4 通知 MAC 备数据（`l1c_phyctrl.c:2721-2738`） |
| 横向(OS) | `l1_sem`、`psch_rx_sem` | 子帧中断给 l1c，PDSCH 就绪给 l1cRx |

### 9.8 阅读要点与代码陷阱

1. **l1drv.c 里没有 `MAC_TX_DMA_ID`/`MAC_RX_DMA_ID`**。这两个 ID 定义在 `module/include/ps_sw_config.h:104`（`DMA_SRC_T`），使用者是 `tx_mac_task.c:1083`/`rx_mac_task.c:229`（`dmaId<<8`）；L1C 自己的 DMA 实例是 `Dma_Instance_Create` 出来的 HARQ 搬入/搬出两路（`l1c_phyctrl.c:1040`）。把两者混为一谈会读错数据面。
2. **`testphy.c` 全部有效代码被禁**：第 23 行 `#if 0` 到第 658 行 `#endif` 包住 `L1C_Dummy_CaseRx20002`，第 707 行 `/*` 到文件尾 `*/` 注释掉 `L1C_Dummy_CaseRx1001` 与 `writeTlvBin`；全工程除 `l1c_task.h:12` 的声明外无调用者，它不是产测/自检代码。其用途是 Windows 仿真下按子帧号手工拼 TLV 并 dump 成 `caseRx1001.bin` 供比对；该能力现由 `module/simu/src/simu_common.c:2203` 的 `test_add_dsp_rxind_sfn_sf_report` 承担。
3. **l1c_sysctrl 不负责时钟/温度/版本**：温度在 `module/src/main.c:998`（XADC），版本号只有 `rxind_start_confirm_t.version_number[5]` 预留而处理函数只取 `node_category`（`l1_interface.h:455` vs `l1c_phyctrl.c:3300`）。sysctrl 的真实职责是毫秒节拍 + DSP 消息泵 + rx_ind 解析。
4. **`l1c_sysctrl_interrupt_hdl` 有两份实现**，旧的一份在 `#if 0`（`l1c_sysctrl.c:1068-1213`），字段名（`subframe_structure_type`）已与新 `l1c_t` 不符，读旧版会被误导。
5. **`l1c_sysctrl_schedule_init_node_search` 是死代码**（`:961`），无任何调用者；且其 `target_frame`/`target_subframe` 两个局部变量算反后传给 `set_subframe_structure_type_tlv`（`:977-985`），与正确写法（`module/l1c/src/l1c_phyctrl.c:1402`）对照，疑似遗留 bug。
6. **增益表实际下发全 0**：`set_gain_table0/1_tlv` 里填表 memcpy 被注释掉，只发一个 `{0}` 结构（`l1c_phyctrl.c:1484-1501`），AGC 实际依赖 DSP 缺省。
7. **ping/pong 错拍**：TX 用 `l1c.subframe & 0x1`（`l1drv.c:244`），RX 用 `(l1c.subframe + 1) & 0x1`（`l1c_sysctrl.c:683`），读的是上一拍的 rx_ind，改时序时必须成对改。
8. **长度校验很硬**：DSP TX 报文长度必须 4 字节对齐且 ≤512B，否则整包丢弃只打日志（`l1drv.c:247-252`）；DSP RX 长度 >1024 或非 4 对齐同样丢弃（`l1c_sysctrl.c:702`）。
9. **`superframe` 只由软件维护**，仅在 `subframe==0 && frame==0` 时自增，DSP 不报 superframe（`l1c_sysctrl.c:95-103`、`:476`）；`l1c_sysctrl_t` 只做校验快照，不纠偏。
10. **头文件保护宏写错**：`l1c_sysctrl.h` 第 7 行判 `L1C_SYSCTRL_H`、第 8 行却 `#define L1C_STSCTRL_H`，重复包含不会被拦住（目前只放声明，暂不出事）。
11. **采样率无宏**：全工程未见采样率定义，只能由 TA 上限 ±30720（±1ms）与 `roottiming` ±307200（±10ms）反推基带 30.72Msps，属推断而非代码事实。
12. `phy_fail_count`/`ns_fail_count` 只被赋值清零，从未参与判断（`l1c_phyctrl.c:1023-1024`、`:3036-3037`），是未完成的失败重试机制。
13. **同名函数两套实现靠 `SLICE_DEBUG` 切换**：`sliceAllocator_init/alloc_batch/free` 在 `l1c_phyctrl.c:3815` 与 `:3955` 各有一份，宏为 1 时用带位图校验的调试版，否则用精简版；`getmaxRbNum` 也有一份被块注释掉的旧版（`:967`）。读时先确认宏取值。
