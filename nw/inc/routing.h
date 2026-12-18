/**************************************************************************/
/*                                                                        */
/*       Copyright (c) Inspur. All rights reserved.                       */
/*                                                                        */
/**************************************************************************/
#ifndef _ROUTING_H_
#define _ROUTING_H_

#include "data_type_def.h"
#include "node_infos_base.h"
#include "nw_config.h"
#include "os_porting.h"
#include "msg.h"
#include "ps_sw_config.h"
#include "node_infos_base.h"


#ifdef __cplusplus
extern "C" {
#endif

#define MAX_NODES_IN_SON  (CONFIG_MAX_NODE_NUM)
#define V MAX_NODES_IN_SON

typedef u16(*evalfunentry)(topo_matrix_ele_t val);
typedef void* Evhandle;
typedef void sFifo;

typedef enum
{
    ROUTE_STATIC,
    ROUTE_MTC
}route_type;

/* ----------------------------------------------------------------------
 * 节点编号约定（统一 0/1 基）
 *   对外 nodeId 为 1 基：1..MAX_NODES_IN_SON，0 表示未分配(UNASSIGNED)。
 *   内部图/路由下标（graph/prev/path/rtable）与 pathBitMap 位为 0 基：0..31。
 *   跨边界一律经 ID2IDX / IDX2ID 转换，禁止手写 ±1。
 * ---------------------------------------------------------------------- */
#define ID2IDX(id)   ((id) - 1)
#define IDX2ID(idx)  ((idx) + 1)

typedef enum Route_Status_Type
{
    ACTIVE = 0,       // Entry is active
    INVALID = 1,      // Entry is invalid
    UNDER_REPAIR = 2  // Entry is under repair. It must not be deleted.
} Route_Status_Type;


#pragma pack(1) 
typedef struct
{
    u8 dest;
    int destSeqNb;
    u8 hopCount;
    int lastHopCount;
    u8 nextHop;
    sFifo* listOfPrecursors;
    double expirationTime;
    double lastExpirationTime;
    Route_Status_Type status;
    Evhandle expiration_evt;
} RoutingTableEntry; // a routing table entry 
#pragma pack() 


/// <summary>
///  to find the next hop ID from dest
/// </summary>
/// <param name="dest"> dest id</param>
/// <returns> 0: not found next hop id
///           others: found next hop id</returns>
u8 find_nexthop(u8 dest);
u8 find_bakup_route(u8 dest);
void set_backup_nexthop(u8 dest, u8 next_hop);   /* dest/next_hop 均为 0 基 */

//routing process initial.
u8 rout_process_init(void);

//only for test purpose.
int test_rout_main(void);

/// <summary>
/// create adjacent matrix upon connection map.
/// </summary>
/// <param name="conn_map"></param>
void create_adjacent_table(u32 conn_map[]);

/// <summary>
/// to copy data from test script to the programing memmory sapce.
/// </summary>
/// <param name="ptr">the sorce data</param>
/// <param name="dst">global variable name</param>
/// <returns>sucess or failure</returns>
u8 test_router_memcpy(u8*,char*);

/// <summary>
///   only for test purpose.
/// </summary>
/// <param name="dst"></param>
/// <returns>the address of variable</returns>
u8* test_router_get_addr(char* dst);

/// <summary>
/// create the router table.
/// </summary>
void est_route_table(void);

/// @brief dijkstra alogrithm implements
/// @param graph the basic neighbor nodes infomation
/// @param src : the current device.
void dijkstra(u16 graph[V][V], int src);

void test_router_table_memcpy(RoutingTableEntry *pDst);

void static_route(u32 graph[], u8 src);

void mtc_route(u32 graph[], u8 src);

void estab_router(u32 conn_map[], u8 src);


#ifdef __cplusplus
}
#endif
#endif
