## 16. 安全与加密（module/security）

### 16.1 职责与定位

本模块不实现算法本体，只做三件事：PL cipher 硬件加速器的寄存器级驱动、密钥/计数参数装配、中断与信号量同步。算法族是 LTE 的 EEA1/2/3（SNOW3G / AES / ZUC）与 EIA1/2/3，`KeyAlgorithmId_E` 仅 AES=0、SNOW3G=1、ZUC=3（module/security/inc/cipher.h:157-162）——既不是 SM4，也不是软件自研分组算法，全工程实际只走 AES 一条路径（EEA2/EIA2）。

保护对象是 MAC 层 RLC UM/AM 重装后的 **SDU payload（用户面数据）**，不含 RLC/MAC 头；网络层控制消息的完整性保护代码完整但被 `if(0)` 关闭。模块依赖 `osal_api` 的信号量/事件组、`hal_misc_drivers` 的 cache 维护，全部实现位于 `#ifndef WIN32` 内（module/security/src/cipher.c:25、:1110），因此 PC 仿真构建下本模块是空壳。

### 16.2 文件清单

| 文件 | 行数 | 内容 |
|---|---|---|
| `module/security/inc/cipher.h` | 266 | 命令/完整性位域联合体、算法与中断枚举、对外 API |
| `module/security/inc/cipher_reg.h` | 84 | 加速器寄存器映射（基址 0x90600000）与中断号 |
| `module/security/inc/cipher_key.h` | 21 | 密钥表访问接口 |
| `module/security/inc/sys_types.h` | 116 | `GET_REG/SET_REG/SET_BIT`、`readl/writel` 等基础宏 |
| `module/security/src/cipher.c` | 1110 | 驱动主体：初始化、中断、投递、批量封装 |
| `module/security/src/cipher_key.c` | 71 | PRBS31 派生每节点密钥、完整性密钥/计数 |

### 16.3 关键数据结构

| 结构 | 关键字段 | 用途 |
|---|---|---|
| `cipher_cmd_type`（cipher.h:56-68） | `keyID:4 / algID:2 / cmdType:3 / cmdEnable:1` | 写 `CIPHER_CMD_TYPE` 的 32bit 命令字 |
| `cipher_crypto`（cipher.h:82-97） | `direction:1 / bearerId:5 / textLen:16 / keyID:4 / threadId:2` | 加解密命令描述符（BUF3） |
| `cipher_integrity`（cipher.h:99-114） | 同上 | 完整性命令描述符 |
| `CipherCommand`（cipher.h:164-175） | `count、BearerId、isDownlink、plainTextData、plainTextDataLen、cipherTextData、keyIndex、threadId` | 一次 (解)加密调用 |
| `IntegrityCommand`（cipher.h:177-188） | `dataBuffer/macResult`（4B SNOW3G、16B AES） | 一次 MAC 计算 |
| 全局密钥表（cipher_key.c:15-19） | `chpherKey[MAX_NODE_NUM][16]`、`cipherKeyMask[16]`、`integirtyKey[16]`、`integirtyCount` | 节点密钥与完整性参数 |

`cmdType` 取值固定：0 写密钥、1 设门限、2/4/6 为 AES/SNOW3G/ZUC 加解密、3/5/7 为对应完整性（cipher.c:318、:337、:357、:383、:410、:436、:464、:491）。

### 16.4 关键函数与调用关系

| 分组 | 函数 | 说明 |
|---|---|---|
| 初始化 | `cipher_init`（cipher.c:171） | 设 4 个门限=1、4 个超时计数、建 4 个信号量+1 个事件组、调 `cipher_intrrupt_init` |
| 中断 | `cipher_irq_handler`（cipher.c:55）、`cipher_intrrupt_*`（cipher.c:204-281） | 只放行 THREAD_CMD0..3 与 4 个 TIMEOUT（cipher.c:216-235），可写 W1C |
| 密钥 | `cipher_set_key`（cipher.c:310）、`SetKey`（cipher.c:621） | 16B 密钥拆 4 个字写 CMD_BUF3..0；队列满时挂 NOTFULL 中断等空位 |
| 算法投递 | `cipher_aes/zuc/snow3g_crypto`、`*_integrity`（cipher.c:350-508） | 严格串行：`osalSemPend(cipherCmdSem)`→写 BUF0..3→写 CMD_TYPE→`Post` |
| 批量封装 | `CipherDecipherEEA1/2/3_HW`、`CalculateIntegirtyEIA1/2/3_HW`（cipher.c:695-1071） | 4 线程、每算法一信号量，最多 15 条命令，最后一条带 `intr_flag=1` 触发中断 |
| 参数装配 | `crypto_cfg`（cipher.c:1073）、`integrity_cfg`（cipher.c:1089） | 刷/失效 D-Cache 后填 `CipherCommand` |

调用链：

- 启动期：`psSwPlatformFunc()` 在 `#if !defined(ZYNQ7S)` 内调 `cipher_init()`（src/main.c:1383-1385，与 brief §1 一致）；`init_cipher_key()` 在 `sonInitTaskEntry()` 中无条件下调用（src/main.c:749）。即 ZYNQ7S 构型不初始化 cipher（推断该构型 PL 无此 IP），ZYNQ7035/ZynqMP 才用。
- 收方向：`mac_rlc_um_rx`（module/mac/src/mac_rlc_um_rx.c:391-399）、`mac_rlc_am_rx`（:2716）在 `cipherMode != 0` 时把重装好的 SDU 交给 `addNewSduDataToDecrySduPendingList`，txMacData 任务 `cipher_decry_sdu_data_hdl`（module/mac/src/tx_mac_data_task.c:843）里用本节点密钥 `SetKey(AES,4,…)` + `cipher_complex_convert` 生成 count，再 `CipherDecipherEEA2_HW(&cmd,1)`（:285-299）。
- 发方向：`sdu_data_encry` 用 `encryNodeId` 取密钥、`SetKey(AES,3,…)`、`CipherDecipherEEA2_HW`（:207-226），由 `L1C_TXMACDATA_SDU_LONG/SHORT_HDL_IND` 以 32/16 条批量驱动（:842-848）。
- 控制面：`put_ctlmsg_inbuff` 的 EIA2 完整性（module/nw/src/nw_access.c:629-641）与 `rx_mac_task` 的校验（:639-645）都被 `if(0)` 短路；`cipherMode` 默认 1（cipher.c:23），可被 AT `scfg cipherMode` 改写并读回（module/at/src/at_cmd_handlers.c:2338-2348）。

### 16.5 核心流程（一个 SDU 的 EEA2）

1. `crypto_cfg` 先 `hal_DCacheFlushRange(明文)`、`hal_DCacheInvalidateRange(密文)`（cipher.c:1075-1076），保证硬件看到一致内存；
2. `SetKey` 把 16B 密钥写入 4 个 BUF 寄存器，`cmdEnable=0/cmdType=0` 表示纯写密钥、不触发运算（:317-326）；
3. 逐条填 `CipherCommand`，线程号 0..3 由调用者按优先级挑（encry 用 0、decry 用 1，keyIndex 分别 3/4）；
4. 前 N-1 条 `intr_flag=0`，第 N 条 `intr_flag=1`，硬件完成后拉高 `THREAD_CMDx`；
5. 驱动 `osalEventFlagsGet(ThreadCmdxFinished | ThreadCmdxTimeOut, TX_OR_CLEAR)` 阻塞等待（:857-873），超时值由 `CIPHER_TIMEROUT0..3` 定为 0x20000000/0x10000000（:179-182）；
6. 中断服务程序逐位 `cipher_intrrupt_clear` 后 `tx_event_flags_set` 唤醒（:142-166）。

```c
/* module/security/src/cipher.c:356-370 —— EEA2 单条投递 */
cmd_type.bits.cmdEnable = intr_flag;   /* 1 enable, 0 disable */
cmd_type.bits.cmdType = 2;
crypto.bits.threadId = CipherCmd.threadId;
crypto.bits.textLen  = CipherCmd.plainTextDataLen;
osalSemPend(&cipherCmdSem);
SET_REG(CIPHER_CMD_BUF0, CipherCmd.plainTextData);
SET_REG(CIPHER_CMD_BUF1, CipherCmd.cipherTextData);
SET_REG(CIPHER_CMD_BUF2, CipherCmd.count);
SET_REG(CIPHER_CMD_BUF3, crypto.val);
SET_REG(CIPHER_CMD_TYPE, cmd_type.val);
osalSemPost(&cipherCmdSem);
```

### 16.6 关键全局变量与宏开关

| 名称 | 位置 | 作用 |
|---|---|---|
| `cipherMode` | cipher.c:23，cipher.h:10 | 0 关闭、1 点到点、2 端到端 |
| `cipherCmdSem`/`threadCmdSemAES/ZUC/SNOW` | cipher.c:19-22 | 命令口互斥 + 每算法串行化 |
| `cipherEventFlag` | cipher.c:47 | 完成/超时/NOTFULL 事件组 |
| `CIPHER_HW_ACCELER_BASE` | cipher_reg.h:7 | 0x90600000，Key0..9 各 4 个 DW |
| `CIPHER_INTR_ID` | cipher_reg.h:82 | GIC 中断号 142 |
| `CIPHER_DEBUG` | module/mac/inc/mac_common.h:59 | =1 才编译 TX 加密与 RX 解密入队 |
| `WIN32` | cipher.c:25 | 整个驱动体被裁掉，仅保留 `cipherMode` |
| `ZYNQ7S` | src/main.c:1383 | 跳过 `cipher_init` |

### 16.7 对外接口

- 向上：`cipher_init/SetKey/crypto_cfg/integrity_cfg/CipherDecipherEEA*_HW/CalculateIntegirtyEIA*_HW`（cipher.h:228-262）；MAC 的 `cipher_encry_sdu_data_hdl/cipher_decry_sdu_data_hdl` 再包一层（tx_mac_data_task.h）。
- 向下：`GET_REG/SET_REG` 直写 0x90600000 段（sys_types.h:72-82），`OSALIsrCreate/Enable` 注册 142 号中断，`osalSem*`/`osalEventFlags*` 做同步。
- 横向：MAC 提供 `cipher_generate_base`（mac_common.c:411）与 `cipher_complex_convert`（:444，含 32 项 `cipher_node_base_map` 与多组 nibble 映射表）把 (srcId,dstId,cipherInfo) 变成 32bit count；`cipherInfo` 由发送端 `rand() & 0xFF` 生成（tx_mac_data_task.c:683）。
- AT：`at+scfg` 的 `cipherMode` 读写（at_cmd_handlers.c:2338-2348），注释明说“todo，写 EEPROM 并复位”，说明当前掉电不保存。

### 16.8 阅读要点与代码陷阱

1. **密钥不来自 OTP/efuse**：`init_cipher_key` 用节点号做 6 段移位拼成 LFSR 种子（cipher_key.c:52），PRBS31 出 16 字节后与常量 `cipherKeyMask` 按位或（:43）。全工程 grep `efuse/OTP` 只命中 L1 的开环功控宏，**未见任何安全存储读取**。任何人知道 nodeId 即可复算密钥，且 `integirtyKey`、`integirtyCount=0x12345678` 直接硬编码（:17-18）。
2. **`get_cipher_key(nodeId)` 用 `nodeId-1` 索引**（cipher_key.c:59），nodeId=0 时越界读 `chpherKey[-1][16]`，属于未校验入参。
3. **方向不对称，疑似未接线**：`addNewSduDataToEncrySduPendingList`（tx_mac_data_task.c:637）在全工程只有定义与声明、没有调用点，发送加密队列始终为空；而接收侧只要 `cipherMode != 0` 就入队解密。若属实，实际链路是“发明文、收端却解密”，联调时必须实测确认（也可能是本仓库未包含的 RLC TX 代码在喂队列）。
4. **`cipherMode` 判断缺失**：`sdu_data_encry` 只受 `CIPHER_DEBUG` 控制，不看 `cipherMode`（:207-226）；`cipherMode==0` 时接收直接送 app（mac_rlc_um_rx.c:398-414），一旦 TX 路径恢复就会明文/密文错配。
5. **完整性是死代码**：nw_access.c:631 与 rx_mac_task.c:639 均为 `if(0){…}`，EIA2 永不执行，重放/篡改无防护；`integirtyResult` 长度也未参与判据。
6. **先查空位后加锁**：`CalculateIntegirtyEIA2_HW` 在 `osalSemPend` 之前读 `freeentry`（:757-758），存在竞态；同类竞态在 EEA1/EEA3 中不存在（先 pend）。
7. **性能**：硬件 4 线程，每次提交 ≤15 条（:816、:890、:1019 直接 `return 0`），MAC 侧每批最多 32 个 SDU，但每个 SDU 都重复 `SetKey`+提交+等中断，密钥寄存器被反复重写，是明显可优化点（同密钥批量提交本可省掉 3/4 的寄存器访问）。

## 17. 仿真与单机调试（module/simu）

### 17.1 用途与定位

这不是信道级/多节点仿真器，而是一套 **PC（WIN32）侧的协议栈测试台**：用文本用例脚本驱动真实 PS 任务，用消息探针观察任务间消息，用寄存器桩替换 DSP/PHY。它不产生空口波形、不实例化第二个节点；所谓“对端”靠用例直接注入消息、改 `topo/father_map` 伪造（simu_common.c:1924-1950）。

三类替身：

| 替身 | 实现 | 替换对象 |
|---|---|---|
| 消息探针 | `simuMsgQ` + `simu_sendMsgToSimuTask`（psinterface.c:65-79、:104-107） | 任务间消息总线（只镜像，不改变投递） |
| DSP/PHY 桩 | `g_rxindbuffer`/`g_test_dsp_rx_reg2`（l1drv.c:24-30、:98-105）+ 7 个 `test_add_dsp_rxind_*` | FPGA 的 RX_IND 中断与 DMA 缓冲 |
| 任务级替换 | `test_switch` → `NW_TEST_TASK_ID` | NW 发往 L1C 的消息改投 nwtest 任务，绕开真实 PHY |

### 17.2 文件清单

| 文件 | 行数 | 内容 |
|---|---|---|
| `module/simu/inc/simu_common.h` | 291 | 7 种命令的联合体、任务/常量表、对外接口 |
| `module/simu/src/simu_common.c` | 4609 | 用例解析、命令执行、消息收发、PHY 桩、日志 |

关联文件：`src/main.c`（建 `simuMsgQ`、建 simu 任务、1ms 定时器）、`module/l1c/src/psinterface.c`（钩子）、`module/l1c/src/l1drv.c`（寄存器桩）、工程根 `case/`（`useCase_list.run`、`*.case`、`log/`）。

### 17.3 关键数据结构

| 结构 | 关键字段 | 用途 |
|---|---|---|
| `tSimuCmdParaInfo`（simu_common.h:95-118） | `cmdType、length、pdata、aBitSize/aOffsize、memoryType/pMemory` + 6 种命令联合体 | 一条用例命令 |
| `ACTION_CMD_TYPE_E`（:120-131） | `Const-init/Send-msg/Receive-msg/Const-match/Call-Sub-Proc/Call-func/Task-cmd` | 7 种动作 |
| `tSimuSendMsg`（:42-49） | `srcId/destId/msgId/memoryType/pMemory` | 注入消息 |
| `tSimuReveiveMsg`（:73-83） | `msgCnt、seqNum、msgId、failContinue、waitTime` | 期望消息 |
| `tSimuTaskInfo`（:175-185） | `thread_ptr、entry_function、taskId、stack、priority、taskStatus` | 任务暂停/恢复/删除/重建 |
| `simu_const_info_t`（:190-197） | 512 个 `名称/地址/长度` | 全局变量快照比对 |

### 17.4 关键函数与调用关系

| 分组 | 函数 | 说明 |
|---|---|---|
| 入口 | `SimuTaskEntry`（simu_common.c:4299） | 用例总循环 |
| 装载 | `simu_loadTaskIdInfo`（:1660）、`simu_loadMsgIdInfo`（:1786） | 直接解析 `ps_sw_config.h`、`psinterface.h` 的枚举，任务名/消息名→ID |
| 解析 | `simu_parsCaseCfgFile`（:1347）、`pras_CmdStr`（:541）、`pars_cmdPara`（:570）、`pars_CmdBody`（:923） | 逐行关键字状态机 |
| 执行 | `simu_doCase`（:3854）按 `cmdType` 分派到 `simu_constInitProc`（:1908）、`simu_sendMsgProc`（:3515）、`simu_receiveMsgProc`（:3541）、`simu_constMatchProc`（:3688）、`simu_callFuncProc`（:2337）、`simu_TaskCmdProc`（:3274） | 一条命令一个处理函数 |
| 探针 | `simu_sendMsgToSimuTask`（:3445） | 所有 `ps_SendMsg` 的副本入 `simuMsgQ` |
| PHY 桩 | `test_add_dsp_rxind_startconfirm/rf_config_status/nodesinfo/nodesync/sfn_sf_report/meas_report/ta_report`（:2061-2336） | 按 L1 API 结构体拼 RX_IND 写进 `g_rxindbuffer`，累加长度到 `g_test_dsp_rx_reg2` |

### 17.5 核心流程（`SimuTaskEntry` 的“消息循环”）

严格说它不是常驻消息泵，而是**用例驱动的主循环 + 按需阻塞收消息**：

1. `simu_constInfo_Init()` 清空常量表；
2. 从 `../../include/ps_sw_config.h` 与 `../../module/l1c/inc/psinterface.h` 装载任务/消息 ID 映射（:4317-4327）；任一失败直接 return；
3. `parsCasePara()` 读 `useCase_list.run` 的 `CasePara:` 行，得到 `failContinue/exitFlag`（:4231-4286）；
4. 打开 `useCase_list.run` 与 `useCase.result`，置 `gulSimuRunningFlag=1`、`test_switch=true`（:4366-4369）；
5. 逐个 `case:` 行执行：`set_traceLogFile`→`clearPenddingMsg`→`simu_doCase`→`releaseSimuCmdMemory`，结果写 `result` 文件（:4370-4436）；
6. `simu_doCase` 顺序执行命令数组（最多 128 条，`SIMU_CMD_MAX_SUPPORT_CNT`）：`Task-cmd` 失败即终止；`Receive-msg` 失败时按 `failContinue` 决定是否继续；`Const-match` 同理（:3872-3951）；
7. `Receive-msg` 内部才是真正的“消息循环”：按 `waitTime` 累加 tick，循环 `osalQueueReceive(&simuMsgQ, &msg, waitTicks)`，对每条消息扫期望列表，比 `msgId` 并用 `compare_CmdBody` 逐字段比 body，命中则置 `receiveSucc`，收齐或超时返回（:3554-3674）；
8. 全部用例结束：汇总 `totalCnt/runCnt/succCnt/failCnt` 写文件（:4472-4475），随后每 500 tick 空转；若 `exitFlag` 非 0，转 4 次后 `exit(failCnt)`（:4479-4499）。

### 17.6 关键全局变量与宏开关

| 名称 | 位置 | 作用 |
|---|---|---|
| `SON_SIMU_TEST_ENABLE` | simu_common.h:17-19 | 仅 `WIN32` 自动定义；控制探针与 simu 任务 |
| `WIN32`/`PC_TEST`/`PS_TEST` | main.c、各驱动 | PC 构建形态，`PC_TEST/PS_TEST` 在 `WIN32` 下自动打开 |
| `SIMU_EXAMPLE_ENABLE` | simu_common.h:21（默认注释） | 额外编 `SimuStub_TaskEntry` 假节点 |
| `SIMU_PRESS_TEST` | simu_common.c:62（注释） | 同一批用例连跑 20 轮压测 |
| `GTEST` | simu_common.c:2427/4462 | 与 gtest 框架共存时关掉 `test_switch` 收尾 |
| `test_switch` | simu_common.c:4369 | NW→L1C 消息改投 `NW_TEST_TASK_ID`（nw_access.c:1168、:1843） |
| `gulSimuRunningFlag` | simu_common.c:64 | 用例运行标志，控制探针是否工作 |
| `tick_expand` | src/main.c:73 | =5，把 1ms 定时器周期拉长，给 PC 侧留余量 |
| `simu_sleep_time` | simu_common.c:117 | `Call-func: sleep` 的休眠 tick |

任务/消息常量：`SIMU_TEST_ID=13`、`SIMU_STUB_ID=14`、`NW_TEST_TASK_ID=12`（include/ps_sw_config.h:88-90）；simu 任务优先级 29（src/main.c:1096），比 print（28）还低。

### 17.7 对外接口

- 对用例：`Cmd:` / `CmdPara:` / `Body: N` / `<CmdEnd>` 四段式；Body 每行 `名字,type:u8|u8_bit|u16|u16_bit|u32|u32_bit|s8|hexStream,bitSize:N,offSize:M,value:V`（simu_common.h:237-252 有完整示例）。
- 对协议栈：`simu_sendMsgProc` 把 `srcId` 强改为 `SIMU_TEST_ID` 后调 `ps_SendMsg`（:3523-3524）；`simu_sendMsgToSimuTask` 只过滤 `srcId==SIMU_TEST_ID` 的自身消息（:3454）；`GLOBAL_VAR_ADDRESS(name)` 宏注册待比对全局变量（simu_common.h:285）。
- 对硬件：`l1drv_read_dsp_rx_reg2` 在 `PC_TEST` 下返回 `g_test_dsp_rx_reg2`（l1drv.c:98-105），`l1drv_buffer_init` 把 DMA 缓冲换成 `g_rxindbuffer/g_apibuffer`（:65-86）。

### 17.8 单机联调操作步骤与陷阱

**操作步骤**

1. 用 VS 打开 `project/ps.sln`，选 `Debug|Win32`（`OutDir=.\Debug`，project/ps/ps.vcxproj:45）。`WIN32` 下自动带 `PC_TEST/PS_TEST`，`main()` 走 `ps_task_init()` 而不做 `fpga_intr_init/Dma_Init/cipher_init`（src/main.c:1372-1373、:1383-1385）。
2. **把调试工作目录设为 `$(ProjectDir)`（即 `project\ps`）**。代码里写死 `../../case/…`、`../../include/ps_sw_config.h`、`../../module/l1c/inc/psinterface.h`（simu_common.c:4317-4333），从 `project\ps` 出发 `../..` 正好是工程根。
3. 在 `case/useCase_list.run` 里加一行 `N.case:your.case`（首行 `CasePara: failContinue,exitFlag`）；用例文件按 `Cmd/CmdPara/Body/<CmdEnd>` 书写，任务名、消息名可直接写宏名，运行时从两个头文件解析。
4. 造“空口收到的东西”：`Cmd:Call-func` + `CmdPara: dsp_start | rf_config_done | node_info_get | sfn_rxind_sync | meas_report`。这些函数把 L1 RX_IND 写进 `g_rxindbuffer` 并把长度累加到 `g_test_dsp_rx_reg2`（simu_common.c:2083），l1c 任务在 1ms 定时器（src/main.c:465-495，`tick_expand=5`）驱动下当作真中断消费。
5. 不想让 NW 的 L1C 消息进真实 PHY：靠 `SimuTaskEntry` 自动置 `test_switch=true`，或用例里 `Const-init: test_switch` 显式写；NW 侧 5 处发往 L1C 的消息会改投 `NW_TEST_TASK_ID`（nw_access.c:1168、1843 等）。
6. F5 运行；看 `case/useCase.result` 的 `beginTick/endTick/result`，以及 `case/log/<case名><时间>_succ.log|_fail.log`（simu_common.c:4128-4183）。CI 可用进程退出码（=failCnt）。

**陷阱**

- `SIMU_TEST_ENABLE` 只在 `WIN32` 生效，非 PC 构建里 `simuMsgQ`、simu 任务都不存在，`ps_SendMsg` 的钩子也不编译。
- simu 任务依赖 `psSwPlatformFunc` 先建好 `simuMsgQ`（src/main.c:1329-1331），再在 `ps_task_init` 创建任务（:1094-1097），顺序颠倒会拿空队列。
- **PC 上不加密**：`cipher.c` 整体被 `#ifndef WIN32` 掏空、`cipher_init` 不调用、`sdu_data_encry/decry` 也被 `#ifndef WIN32` 裁掉，仿真全程明文，不能用它验证安全功能。
- 用例解析是逐行关键字状态机：`//` 注释位置会影响 `Cmd:`/`CmdPara:`/`Body:` 的识别（simu_common.c:1395-1401），`<CmdEnd>` 必须独占一行且不被注释提前截断。
- `Receive-msg` 的 `msgCnt/seqNum` 必须自洽，否则 `simu_receiveMsgProc` 直接返回 -1（:3560-3564）；`waitTime` 以 tick 计，过小会误判超时。
- 探针会把每条 `ps_SendMsg` 复制进 `simuMsgQ`（队列深度 `MSG_Q_SIZE=512`），长用例或高流量场景容易塞满并丢消息，表现为偶发 receive 失败。
- `Task-cmd` 的挂起/删除状态跨用例保留（`gastSimuTaskInfo`），停掉的任务必须在同一用例里恢复，否则后续用例全部超时。
- `exitFlag=1` 时进程在用例结束后约 4×500 tick 才 `exit`，脚本里要留足等待时间。
