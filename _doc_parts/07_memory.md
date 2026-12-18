## 7. 内存管理（module/memory）

### 7.1 职责与定位

module/memory 是一套**全静态的定长块池（fixed-size block pool）管理器**，不是通用 heap：报文路径上只有"池内取块/还块"，没有 malloc/free（唯一 malloc 是一次性向 OS 要池底和监控任务栈）。实际托管三套独立机制：

| 机制 | 位置 | 定位 |
|---|---|---|
| 一级通用池 sysmem | `memory/src/sysmem.c` | 38 个定长池，按请求 size 在同类池中首次适配；给 L1C/MAC/日志等提供通用块 |
| 二级（本地）池 sysmem_second | `memory/src/sysmem_second.c` | 只服务数据面 UL/DL，按 `MEM_POOL_PAGE_SIZE=512` 块为一"页"向一级池整页批发，再零售给 rx_mac |
| 池监控 sysmem_monitoring | `memory/src/sysmem_monitoring.c` | 可选任务，周期扫描池做三维统计与溢出检查 |

初始化入口是 `System_memInit()`（`module/memory/src/sys_mem_init.c:63`），它在 `sonInitTaskEntry()`（`module/main.c:744-757`）中被调用，但调用点被 `#ifdef WIN32` 包住（`module/main.c:752-754`）——**真机构建下这套池根本不会初始化**，而 `psSwPlatformFunc()`（`module/main.c:1136`）里的 `mem_block_init()`（`module/main.c:1250`）和 `osalBlockPoolCreate*`（`module/main.c:1254`-`module/main.c:1317`）则照常建 ThreadX 块池。两套池没有内存复用关系，是两份互不相干的账本（见 7.7、7.8 第 1 条）。

### 7.2 文件清单

| 文件 | 行数 | 职责 |
|---|---|---|
| `memory/inc/sys_mem_pools.h` | 252 | 池清单，`MEM_POOL_DEF(block_size,num_blocks,pool_type)` 被重复 include 6 次 |
| `memory/inc/sysmem.h` | 416 | `SysMemHeader`/`SysMemPool`/`tData_Unit`、池类型枚举、全部分配/引用计数宏 |
| `memory/inc/sysmem_second.h` | 288 | `tSysMemPoolSecondary`、二级池指针、`SYS_LOCAL_*` 宏族 |
| `memory/inc/sysmem_monitoring.h` | 130 | 监控结构体与三个统计维度开关 |
| `memory/src/sys_mem_init.c` | 170 | 池表实例化 + 池底申请 + 页链表划分 |
| `memory/src/sysmem.c` | 1891 | 一级池：配置、分配、释放、引用计数、数据面分片、页批发 |
| `memory/src/sysmem_second.c` | 1465 | 二级池：本地池创建、按页补充、UL/DL 块链分配与归还 |
| `memory/src/sysmem_monitoring.c` | 855 | 监控/检查任务、按模块/线程/池统计与打印 |

### 7.3 关键数据结构

块头是唯一的元数据，紧贴载荷之前，长度 `SYS_MEM_HEADER_LENGTH = sizeof(SysMemHeader)`（`module/memory/inc/sysmem.h:207`）：

```c
typedef struct tSysMemHeader {
    SysBlockLink link;            /* next 指针 + 所属 pool 指针 */
    u32          numAllocations;  /* 引用计数，0 = 空闲 */
    u8*          pFirstBlock;
} SysMemHeader;                   /* module/memory/inc/sysmem.h:160-183 */
```

| 结构 | 关键字段 | 用途 |
|---|---|---|
| `SysMemHeader` | `link.next`/`link.top`、`numAllocations`、`pFirstBlock` | 空闲链节点 + 引用计数；`link.top` 反查所属池，释放时靠它定位锁 |
| `SysMemPool` | `poolType`、`blockSize`、`totalBlocks`、`numAllocBlocks`、`mem.freeList`、`pPoolPageNext` | 一个定长池的账本（`sysmem.h:120-134`） |
| `SysMemPoolLink` | `startOfPhysicalMemory`、`freeList`、`tag` | 池底首址与空闲链头（`sysmem.h:112-118`） |
| `SysMemDataPoolList` | `freeList`、`pPoolPageNext` | 数据面"页"（512 块）链表节点，节点本身用 `osal_MemAlloc` 动态申请（`sysmem.c:1631`） |
| `tSysMemPoolSecondary` | `blockList`、`totalBlocks`、`blocksAllocs`、`isAllocPool` | 二级池：`isAllocPool=1` 是零售池，`0` 是回收池（`sysmem_second.h:20-34`、`sysmem.c:814`） |
| `tData_Unit` | `Start`、`length`、`pDataSeg`、`pNext` | 一块 ≤512B 载荷的"分片描述符"，串成链表表示一个大缓冲（`sysmem.h:196-203`） |

关闭 `DEBUG_ENABLED` 时块头为 16B；打开后追加 `threadName[32]`、`size`、`file`、`line`、`timestamp`，变成 64B（`sysmem.h:175-181`），68616 个块要多耗约 3.1MiB。

### 7.4 关键函数与调用关系

| 函数 | 位置 | 作用 |
|---|---|---|
| `SysMemConfig` | `sysmem.c:1674` | 建 9 把池锁、建 `PoolIndexTable`/`poolTypeLUT`、把每池物理内存串成空闲链 |
| `SysCreatePoolPageList` | `sysmem.c:1605` | 只对 4 个数据面池生效，把连续块切成 512 块/页的页链 |
| `SysAllocateMemory` | `sysmem.c:661` | 加锁 → 查 LUT → 首次适配扫描 → 取块、清链、计数 |
| `SysAllocateMemoryWithoutMutex` | `sysmem.c:597` | 不加锁版本，供 MAC TX/RX 专用池（`sysmem.h:345-357`） |
| `SysDeallocateMemory` | `sysmem.c:1422` | 由载荷回退 16B 找块头 → 计数减一 → 归零则头插空闲链 |
| `SysMemoryAddAlloc` / `...Blk` / `...BlkSeg` | `sysmem.c:1316`/`1123`/`1211` | 引用计数加一（单块 / 分片链 / 按字节长度截断的链） |
| `SysDeallocateMemoryBlkAllList` | `sysmem.c:1531` | 批量归还一个分片链（最多 `MAX_DEALLOC_BUFFER_LIST=64` 个） |
| `SysLocalMemInit` | `sysmem_second.c:111` | 建 8 个二级池：UL/DL × Data/DataUnit × 零售/回收 |
| `SysLocalAllocateMemoryBlk` | `sysmem_second.c:270` | 数据面核心：一次取 N 个 DataUnit + N 个 Data 块，串成链返回 |
| `SysAddBlocksfromMemoryPool` | `sysmem.c:842` | 二级池从当前页摘一整页（512 块）补充，页空则 `SYS_ASSERT(0)` |
| `SysFlushIntoMemoryPool` | `sysmem.c:894` | 二级池整页归还到空页链 |

调用链（典型）：

```
l1c/psinterface.c  ──SYS_HIP_GEN_MEM_ALLOC──▶ SysAllocateMemory ──▶ HI 池，失败回落 LO 池
rx_mac_task.c      ──SYS_LOCAL_MEM_ALLOC_DL_BLK_LOCK──▶ SysLocalAllocateMemoryBlkLocked
                                                          └─▶ SysLocalAllocateMemoryBlk
                                                               └─ page 空 → SysAddBlocksfromMemoryPool → 一级 UL/DL_DATA(_UNIT) 池页链
nw/nw_access.c     ──osalBlockGetApi(SDU_BLOCK)──▶ ThreadX block pool（不经 module/memory）
```

### 7.5 核心流程

**(1) 池划分与建池（sys_mem_init.c:25-113）**。`sys_mem_pools.h` 在 `sys_mem_init.c` 里被 include 6 次、每次重定义 `MEM_POOL_DEF` 后展开：先生成枚举 `SYS_NUM_MEM_POOLS`，再生成 `SysMemPool memPools[]` 初值表，再生成 `static u32 *memBank_*` 指针，最后生成"申请池底 + 挂到 `startOfPhysicalMemory`"的代码（`sysmem.c:53` 还有一次空展开）。`totalPoolSize` 由 `SYS_CALC_POOL_SIZE(block,num) = (block + 16) * num` 算出并向上取整到 4B（`sys_mem_init.c:37`）。本工程用 MEDIUM 配置（`sys_mem_pools.h:8`、`sys_mem_pools.h:133-175`），38 个池、68616 块、合计约 23.9MiB（按 16B 块头估算）；其中数据面 4 个池（12B×10240 两个 + 512B×10240 两个）占 10.9MiB，64KB×128 的 LO 单池又占 8.0MiB。最后 `SysCreatePoolPageList()` 只为 `MEM_POOL_DL_DATA_UNIT`…`MEM_POOL_UL_DATA` 建页链（`sys_mem_init.c:105-113`），`SysLocalMemInit()` 建二级池（`sys_mem_init.c:115`）。

**(2) 分配算法：首次适配（first-fit），不是位图也不是 TLSF**。请求先经 `poolTypeLUT` 折算池类型，再经 `PoolIndexTable` 跳到该类池在 `memPools[]` 中的第一个（`sysmem.c:673-681`），然后在"同类连续池"里顺序扫描，取第一个 `size <= blockSize` 且空闲链非空的池：

```c
while(thisPool->poolType == poolType) {
    if((size <= thisPool->blockSize) && (thisPool->mem.freeList != NULL)) {
        newBlock = thisPool->mem.freeList;                 /* 首次适配 */
        thisPool->mem.freeList = newBlock->memHeader.link.next;
        thisPool->numAllocBlocks++;
        pMem = (void*)((u8*)newBlock + SYS_MEM_HEADER_LENGTH);  /* 跳过块头 */
```

（`module/memory/src/sysmem.c:618-630`）因为是定长池，**不存在外部碎片**，代价是内部浪费：请求 200B 会拿到 308B 的块。`sizeType = (size >> 10) && 1`（`sysmem.c:673`）只是一次"≥1KB"判断，`MEM_POOL_ANY` 因此只有 0/1 两档映射：<1KB 走 HI 池、≥1KB 走 LO 池（`sysmem.c:1698-1707`）。

**(3) 释放与引用计数**。`SysDeallocateMemory` 由载荷减 16B 得到块头，把 `numAllocations` 减一，归零才头插回 `freeList` 并 `numAllocBlocks--`（`sysmem.c:1440`、`sysmem.c:1483-1496`）。数据面分片链用 `SYS_MEM_ALLOC_INC_REF_BLK` 整链加一（`sysmem.c:1146-1158`），因此同一缓冲区可被 MAC 与 NW 同时持有。

**(4) 二级池的两级批发/零售**。二级池自己只有 512 块容量（`SysAllocateMemoryPool` 摘页时 `pLocalPool->totalBlocks=MEM_POOL_PAGE_SIZE`，`sysmem.c:811`）；用完就 `SysAddBlocksfromMemoryPool()` 再摘一页，页链在 `pListCurrentDataPage[]`/`pListEmptyDataPage[]` 之间倒手（`sysmem.c:850-858`）；整页 512 块全部还回来时 `SysLocalDeallocateMemory()` 触发 `SysFlushIntoMemoryPool()` 把页退回一级池（`sysmem_second.c:1453-1457`）。这就是"一次/二次"的真实含义：一级按需零售任意 size，二级按页批发给数据面、按块零售给 512B 分片。

**(5) 大块分片**。`SysLocalAllocateMemoryBlk` 把 `size` 拆成 `ceil(size/512)` 个 512B 块（`sysmem_second.c:288-292`），每块配一个 `tData_Unit` 描述符，最后一块用 `length` 修正余数（`sysmem_second.c:432-434`）。一级池的同名功能是 `MemAllocAndCpyIntoBlks()`（`sysmem.c:962-1108`），它会先检查两池剩余块数是否够，再逐块 `memcpy`。

**(6) 泄漏与溢出检测**。手段有三种，全部靠宏开关：①`numAllocBlocks`/`totalBlocks` 与 `CountMemAllocations()` 逐块扫描（`sysmem.c:353-398`）；②`SYS_MEM_CNFG_PROTECTION` 在块头写 `0xFEC8137F`、在载荷尾部写保护字，`CheckMemOverflow()` 每 20 tick 扫一遍并 `SYS_ASSERT`（`sysmem.c:437-486`、`sysmem.h:23`）；③`DEBUG_ENABLED` 记录 `file/line/threadName/timestamp`，`SysMemLogAllocations()` 能打印"哪个文件的哪一行没还"（`sysmem.c:262-327`）。**三项默认全关**（见 7.6），生产版本实际只有二级池的 `totalBlocks` 断言可用。

### 7.6 关键全局变量与宏开关

| 宏 | 状态 | 影响 |
|---|---|---|
| `SYS_MEM_POOL_CONFIG_MEDIUM` | **打开**（`sys_mem_pools.h:8`） | 决定 38 个池的尺寸/数量；共 TINY/SMALL/MEDIUM/LARGE/HUGE 五套配置 |
| `DEBUG_ENABLED` | 注释掉（`sysmem.h:26`） | 关：无 file/line/thread，块头 16B；开：块头 64B，可回溯泄漏点 |
| `SYS_MEM_MONITOR_ENABLED` | 注释掉（`sysmem.h:27`） | 关：不建 MemMonTask，`maxNumAllocBlocks`/`maxAllocSize` 字段都不存在 |
| `SYS_MEM_CNFG_PROTECTION` | 注释掉（`sysmem.h:25`） | 关：无头/尾保护字、无越界检查任务 |
| `SECOND_MUTEX` / `PAGE_DEBUG_ENABLED` | 注释掉（`sysmem_second.h:14-15`） | 关：二级池无锁，靠调用方 `MUTEX_TAKE(&gastSecondPoolMutex[...])` 保护 |
| `BLOCK_CHECK`（OS 侧） | **打开**（`os_porting.h:23`） | 块池的头/尾检查和哈希统计生效 |

| 全局变量 | 位置 | 说明 |
|---|---|---|
| `SysMemConfigInfo` | `sysmem.c:58` | 池表基址与池数，所有分配入口的锚点 |
| `PoolIndexTable[]` / `poolTypeLUT[][]` | `sysmem.c:28-29` | 池类型→池表下标 / (类型,size 档)→类型的二级查表 |
| `MemLocks[LAST_MEM_POOL]` | `sysmem.c:65` | 每池一把 ThreadX mutex（`MUTEX_TAKE` 封装 `osalMutexPend`） |
| `pListCurrentDataPage[4]` / `pListEmptyDataPage[4]` | `sysmem.c:61-62` | 数据面可用页链 / 空页链 |
| `allocated[4]` | `sysmem.c:503` | 已借出的页数，`SysULDataBufUtilisation()` 用它算剩余页 |
| `g_HI_Byte_Num` / `g_LO_Byte_Num` | `sysmem.c:36-37` | HI/LO 池字节水位，只在分配/释放时加减，**无人读取** |
| `g_UL_DATA_NUM`/`g_UL_DATAUNIT_NUM` 等 | `sysmem.c:31-34` | 各类数据面池已借出块计数 |

### 7.7 对外接口（向上/向下/横向）

向上以宏族为主，调用方无需感知实现（`sysmem.h:284-341`、`sysmem.h:345-412`、`sysmem_second.h:92-285`）：

| 宏 | 实际调用 | 使用者 |
|---|---|---|
| `SYS_HIP_GEN_MEM_ALLOC` / `SYS_LOP_GEN_MEM_ALLOC` | `SysAllocateMemory`（HI 失败自动回落 LO） | `l1c/src/psinterface.c` |
| `SYS_MAC_TX_GEN_MEM_ALLOC` / `SYS_MAC_RX_GEN_MEM_ALLOC` | `SysAllocateMemoryWithoutMutex`，失败再走 HI/LO | MAC TX/RX 专用池 |
| `SYS_LOG_MEM_ALLOC` | `SysAllocateMemory(MEM_POOL_LOGGING)` | 日志块 |
| `SYS_LOCAL_MEM_ALLOC_UL/DL_BLK_LOCK` | `SysLocalAllocateMemoryBlkLocked` | `mac/src/rx_mac_task.c`、`mac/src/mac_common.c`、`simu/src/simu_common.c` |
| `SYS_MEM_DEALLOC` / `SYS_MEM_ALLOC_INC_REF` / `SYS_MEM_DEALLOC_PDU_SDU_BULK` | 释放 / 引用计数 / 整链归还 | 上述模块的配对路径 |

**与 os/os_porting.c 的关系（引用方口径）**：SDU/LOG/MSG/NW_SDU/RXMAC_RLC 五类"块池"**不走 module/memory**，而是 ThreadX block pool + `mem_block_t` 统计壳（`os_porting.c:455-661` 的 `osalBlockGetApi`，调用点约 nw 27 处、l1c 15 处、mac 14 处、at 12 处、pl_log 7 处、dbg 3 处）。统计口径分三层：①单池静态参数 `blocklen`/`maxBlockNum` 来自 `main.c:266-358` 的 `mem_block_t` 初值表，`blockAlloclen = blocklen + BLOCK_CHECK_SIZE + 4`（`os_porting.h:336`）；②水位门限 `blockThreshNum = maxBlockNum * 9 / 10`（`os_porting.c:102`，90% 即视为逼近耗尽）；③运行期 `blockAllocNum`/`blockFreeNum` 与哈希表 `g_memStatsHashTable[1023]`（`os_porting.c:73`、`os_porting.h:335`）按 `hash = *func + line` 记录每个申请点的 `allocCnt/freeCnt`，`osaMemBlockPoolStatsDebug()` 用 `diff = allocCnt - freeCnt` 与门限比较后 `plLog` 报警（`os_porting.c:1114-1150`）。`osalBlockGetApi` 在 `MULTI_SIZE_BLOCK` 下按尺寸分档首次适配（SDU 从 512 或 1024 档起、MSG 从 64 或 128 档起，`os_porting.c:478-506`、`os_porting.c:557-585`）；每块前后还写 `BLOCK_CHECK_BITS`/`BLOCK_CHECK_WORD` 检查字（`os_porting.h:407-431`）。注意 `MULTI_SIZE_BLOCK` 在本工程是注释掉的（`os_porting.h:27`），走的是单尺寸分支（`os_porting.c:663`）。

`sysmem_monitoring` 的监控任务用 `MEM_MONITOR_ID`/`MEM_CHECKER_ID`（`ps_sw_config.h:85-86`），栈 2048、优先级 30，`SysMem_Monitor` 每 10 tick 扫一次（`sysmem_monitoring.c:165`），按文件名 `strstr` 归类到 L1c/MAC/Nw/App/Route，未识别的落 `gMiscModInfo[16]` 表（`sysmem_monitoring.c:604-666`）；每 `MEM_MONITOR_PRINT_PERIOD_MULTIPLE` 个周期汇总打印并清零峰值（`sysmem_monitoring.c:338-494`）。**它没有任何超时/卡死检测**，只借用 `THREAD_STATS_ENTER/EXIT` 累计本任务耗时（`sysmem_monitoring.c:167`、`include/ps_time_consuming.h:62-73`）；真正的心跳/超时在 dbg 的看门狗里（`module/main.c:759` 起，10s），代码中未找到 sysmem 侧的 hang 检测，疑似由 WDT 兜底。

### 7.8 阅读要点与代码陷阱

1. **真机构建下 sysmem 从不初始化**（最需要确认的一条）。`System_memInit()` 全工程只有两处出现：定义（`sys_mem_init.c:63`）和 `main.c:753` 的调用，而后者在 `sonInitTaskEntry()` 里被 `#ifdef WIN32` 包住（`module/main.c:752-754`）。也就是说 `SysMemConfigInfo.MemConfig` 在 ZYNQ7S/ZYNQ7035 下是 0，任何 `SysAllocateMemory`/`SysLocalAllocateMemoryBlk` 都会先在 `PoolIndexTable`/`poolType` 上取空指针。而 `mac/src/rx_mac_task.c:580`、`mac/src/rx_mac_task.c:2217` 等处**没有** `#ifdef WIN32` 保护，仍在调用二级池。代码中未找到第二处 `System_memInit()` 调用，判断真机或未触发这些路径、或依赖 module 外的平台初始化，属重点排查项。
2. **`TOTAL_BYTE_POOL_x` 与 sysmem 无关**。它们只是 `staticBytePoolN[]` 静态数组的尺寸（`ps_sw_config.h:302-333`、`main.c:210-242`），供 `osalBlockPoolCreate*` 建 ThreadX 块池；sysmem 的池底来自 `osal_MemAllocAligned`（`sys_mem_init.c:74`）。两套池都会吃 DDR，估内存时必须相加。
3. **`PRINT(...)` 是空宏**（`common/inc/pl_log.h:180`，`#define PRINT(...) //printf`），所以 sysmem_monitoring 的 30 多处打印、`SysMem_StartMonitoringTask` 的建任务日志全部编译为空；要看内存统计只能用 `plLog` 的路径。
4. **`osal_MemAllocAligned` 只有 WIN32 实现**（`sysmem.c:86-105`），非 WIN32 靠 `extern` 声明（`sysmem.h:279`）链接平台层，module 树内找不到定义，移植时需特别注意。
5. **`SYS_MEM_ALIGNMENT` 只有 4 字节**（`sysmem.h:206`），而 R5 cache line 是 32B、PL FPGA DMA 要 64B（`os_porting.c:75` 注释）。sysmem 的块**不能**直接给 DMA 用；64B 对齐只在 `osalBlockPoolCreateAlign`（`os_porting.c:274-278`，块大小 +64+sizeof(void*)）和 `osalBlockPoolCreate_cacheLineAligned`（`os_porting.c:1046`）里做，且后者内部写死 `addr_aligned_size = 32`，与注释的 64B 不符，只有 `sduPool_1536` 走这条路（`main.c:1254`）。
6. **池表是"一个头文件 include 6 次"的宏魔法**，改 `sys_mem_pools.h` 就等于同时改枚举、初值表、`memBank_*` 变量和初始化代码；如果新增两个 `(pool_type, block_size)` 完全相同的池，`BLK_##pool_type##block_size` 会重定义枚举而编译失败（作者用 `block_size` 作枚举名就是为了强制唯一）。
7. **`sizeType = (size >> 10) && 1`**（`sysmem.c:607`、`sysmem.c:673`）是逻辑与比较，不是位与，结果只能是 0/1；`MEM_POOL_ANY` 的语义因此是"<1KB 走 HI，≥1KB 走 LO"，与字面直觉相反。
8. **`MEM_MONITOR_PERIOD_MS=50` 与 `osalTaskSleep(10)` 不一致**（`sysmem_monitoring.h:22`、`sysmem_monitoring.c:165`），`MEM_PRINT_PERIOD_MS=1000` 除以 50 得 20 个周期，实际打印间隔约 200ms 而非 1s。
9. **按线程统计有分支 bug**：`SysMem_LogAlloc_Thread` 里 `TASK_NAME_TOPO_ROUTE` 被判断两次（`sysmem_monitoring.c:708-715`），`App_TaskAllocSize` 永远为 0；`L1C_RX` 用的是独立 `if` 而非 `else if`，会与 L1C 重复累加（`sysmem_monitoring.c:687-694`）。
10. **`SysMemLogHeapUsage()` 只有声明**（`sysmem.h:249`），全工程无实现，一旦被调用就链接失败。
11. **返回值语义不统一**：`SysAllocateMemory` 失败返回 `NULL`，`SysDeallocateMemory` 成功返回 `RET_SUCCESS` 并把 `*ppMem` 置 `NULL`（`sysmem.c:1520`），而 `SYS_MEM_DEALLOC` 宏里用 `SysDeallocateMemory((void**)&(pMem))` 取地址——传参必须是左值，不能是表达式。
12. **`osalBlockGetApi` 返回 `TX_NO_MEMORY` 时已把 `*blkPtr` 置空**（`os_porting.c:654-658`），调用方无需二次置空，但必须判返回码，不能只判指针。
