/**************************************************************************/
/*                                                                        */
/*       Copyright (c) Inspur. All rights reserved.                       */
/*                                                                        */
/**************************************************************************/

#include    <stdio.h>
#include    "psinterface.h"
#include    "nw_access.h"
#include    "mtc_route.h"
#include    "nw_mtc.h"
#include    "os_porting.h"
#include    "node_infos_base.h"

#undef THIS_MODULE
#define THIS_MODULE MODULE_MTC_ROUTE

nwMtcRouteNegoReqCtx_t  g_nwMtcRouteNegoReqCxt;
nwMtcRouteNegoRespCtx_t g_nwMtcRouteNegoResqCxt[MAX_VERTICES];

extern RouteEntry  route_table[MAX_VERTICES][MAX_PATHS];
extern int         route_counts[MAX_VERTICES];

void nw_mtc_route_init()
{
    memset(&g_nwMtcRouteNegoReqCxt,  0, sizeof(nwMtcRouteNegoReqCtx_t));
    memset(&g_nwMtcRouteNegoResqCxt, 0, sizeof(nwMtcRouteNegoRespCtx_t) * MAX_VERTICES);
}

void nw_mtc_set_route_resp_ctxt(    nwMtcRouteNegoInfoHead_t        *pRouteReqHead, nwMtcRouteNegoInfo_t *pRouteReqInfo, u32 negoStatus)
{
    u8 nodeId = 0;
    u16 num = 0;
    
    if(NULL == pRouteReqHead || NULL == pRouteReqInfo)
    {
        return;
    }

    nodeId = pRouteReqHead->nodeId;

    if(nodeId == UNASSIGNED_NODE_ID || nodeId > MAX_NODE_NUM)
    {
        plLog(ERR, "nw mtc resp ctxt invalid nodeId %d", nodeId);
        return;
    }

    if(!g_nwMtcRouteNegoResqCxt[nodeId - 1].used)
    {
        g_nwMtcRouteNegoResqCxt[nodeId - 1].used = 1;
        g_nwMtcRouteNegoResqCxt[nodeId - 1].nodeId = nodeId;
        g_nwMtcRouteNegoResqCxt[nodeId - 1].mtcSeq = pRouteReqHead->mtcSeq;
    }

    num = g_nwMtcRouteNegoResqCxt[nodeId - 1].num;

    if(num >= MAX_TOTAL_ROUTE_PATH_NUM)
    {
        plLog(ERR, "nw mtc resp ctxt num overstep %d", num);
        return;
    }

    g_nwMtcRouteNegoResqCxt[nodeId - 1].routeNegoResp[num].dstNodeId = pRouteReqInfo->dstNodeId;
    g_nwMtcRouteNegoResqCxt[nodeId - 1].routeNegoResp[num].nextNodeId = pRouteReqInfo->nextNodeId;
    g_nwMtcRouteNegoResqCxt[nodeId - 1].routeNegoResp[num].hops = pRouteReqInfo->hops;
    g_nwMtcRouteNegoResqCxt[nodeId - 1].routeNegoResp[num].status = negoStatus;
    g_nwMtcRouteNegoResqCxt[nodeId - 1].routeNegoResp[num].pathBitMap = pRouteReqInfo->pathBitMap;

    g_nwMtcRouteNegoResqCxt[nodeId - 1].num++;

    return;
    
}

int nw_mtc_seq_is_new(u8 nodeId, u16 newSeq)
{
    u16 oldSeq = get_node_mtc_seq(nodeId);
        
    if(newSeq == oldSeq)
    {
        return NW_ERR;
    }

    if(newSeq > oldSeq)
    {
        set_node_mtc_seq(nodeId, newSeq);
        return NW_OK;
    }

    if(newSeq < oldSeq && (newSeq + MAX_MTC_SEQ_NUM - oldSeq) <= MTC_SEQ_WIN_THRESH)
    {
        set_node_mtc_seq(nodeId, newSeq);    
        return NW_OK;
    }

    return NW_ERR;
}



int nw_mtc_route_nego_req_proc(nwMtcRouteNegoInfo_t *pRouteNegoReq, u8 srcNodeID)
{
    mtcRouteEntry   *pMtcRouteEntry = NULL;
    nodeMtcRouteEntryList       *pLocalNodeMtcRouteList = NULL;
    u8  selectRouteEntryNum = 0;
    u8  routeCongestionResult = NEGOTIATION_UNAVAILABLE_UNKNOW;   /* 默认无法判定，避免误放行(E20) */
    u8  ownNodeId = get_own_node_id();
    u8  i = 0;
    u8  dstNodeId = 0;

    if(NULL == pRouteNegoReq)
    {
        return NEGOTIATION_UNAVAILABLE_UNKNOW;
    }

    pLocalNodeMtcRouteList = get_node_mtc_route_list(ownNodeId);
    if(NULL == pLocalNodeMtcRouteList)
    {
		plLog(ERR, "nw mtc route list is NULL ");        
        return NW_ERR;        
    }

    if(!pLocalNodeMtcRouteList->used)
    {
		plLog(ERR, "nw mtc route list used flag error ");        
        return NW_ERR;
    }

    if(ownNodeId == pRouteNegoReq->dstNodeId)
    {   
        return pRouteNegoReq->status;
    }
    
    dstNodeId = pRouteNegoReq->dstNodeId;

    if(dstNodeId >= MAX_VERTICES)
    {
        plLog(ERR, "nw mtc req dstNodeId invalid %d", dstNodeId);
        return NEGOTIATION_UNAVAILABLE_UNKNOW;
    }

    selectRouteEntryNum = pLocalNodeMtcRouteList->routeCount[dstNodeId];

    if(!selectRouteEntryNum)
    {
        return NEGOTIATION_UNAVAILABLE_UNREACHABLE;
    }
    
    for(i = 0; i < selectRouteEntryNum; i++)
    {
        pMtcRouteEntry = &pLocalNodeMtcRouteList->nodeRouteEntry[dstNodeId][i];

        if(pMtcRouteEntry->negotiation_status == NEGOTIATION_DEFAULT_AVAILABLE || 
           pMtcRouteEntry->negotiation_status == NEGOTIATION_IN_PROGRESS)
        {
            if((srcNodeID >= 1 && srcNodeID <= MAX_VERTICES) &&
               (pMtcRouteEntry->pathBitMap & (1u << (srcNodeID - 1))))
            {
                if(pRouteNegoReq->hops > pMtcRouteEntry->hops)
                {
                    routeCongestionResult = NEGOTIATION_UNAVAILABLE_LOOP;
                }
                else if(pRouteNegoReq->hops == pMtcRouteEntry->hops)
                {
                    if(srcNodeID > ownNodeId)
                    {
                        routeCongestionResult = NEGOTIATION_UNAVAILABLE_LOOP;                        
                    }
                    else
                    {
                        routeCongestionResult = NEGOTIATION_AVAILABLE;
                    }
                }
            }            
        }
    }

    return routeCongestionResult;
}

int nw_mtc_route_nego_resp_proc(u8 nodeId, nwMtcRouteNegoInfo_t *pRouteNegoResp)
{
    nodeMtcRouteEntryList   *pNodeRouteEntryList = NULL;
    mtcRouteEntry   *pMtcRouteEntry = NULL;
    int i = 0;
    u8  dstNodeId = 0;
    u8  ownNodeId = get_own_node_id();
    
    if(NULL == pRouteNegoResp)
    {
		plLog(ERR, "pRouteNegoResp is NULL");        
        return NW_ERR;
    }

    pNodeRouteEntryList = get_node_mtc_route_list(ownNodeId);
    if(NULL == pNodeRouteEntryList)
    {
		plLog(ERR, "pNodeRouteEntryList is NULL");    
        return NW_ERR; 
    }

    if(!pNodeRouteEntryList->used)
    {
		plLog(ERR, "pNodeRouteEntryList not used");    
        return NW_ERR;         
    }

    dstNodeId = pRouteNegoResp->dstNodeId;

    if(dstNodeId >= MAX_VERTICES)
    {
        plLog(ERR, "nw mtc resp dstNodeId invalid %d", dstNodeId);
        return NW_ERR;
    }

    for(i = 0; i < pNodeRouteEntryList->routeCount[dstNodeId]; i++)
    {
        pMtcRouteEntry = &pNodeRouteEntryList->nodeRouteEntry[dstNodeId][i];
        if(pRouteNegoResp->dstNodeId == pMtcRouteEntry->dst_node_id &&
           pRouteNegoResp->hops == pMtcRouteEntry->hops && 
           pRouteNegoResp->nextNodeId ==  pMtcRouteEntry->next_hop &&
           pRouteNegoResp->pathBitMap == pMtcRouteEntry->pathBitMap)
        {
            pMtcRouteEntry->negotiation_status = pRouteNegoResp->status;

            if(NEGOTIATION_DEFAULT_AVAILABLE != pMtcRouteEntry->negotiation_status &&
               NEGOTIATION_AVAILABLE        != pMtcRouteEntry->negotiation_status)
            {
                 pMtcRouteEntry->isValid = 0;
                 pNodeRouteEntryList->routeCount[dstNodeId]--;
                 set_route_entry_status(dstNodeId, pMtcRouteEntry->roueteEntryIdx, pMtcRouteEntry->negotiation_status);
            }
        }
    }

    return NW_OK;
    
}

int nw_mtc_tx_ctlmsg(u32 ctlMsgType, u32 msgLen, void *pMsg)
{
	u8* ppmsgbody = NULL;
	s32 status = -1;
	status = osalBlockGetApi((void **)&ppmsgbody, SDU_BLOCK, sizeof(ctrl_msg_t) + msgLen, 0, __func__,__LINE__);
	if (status != TX_SUCCESS)
	{
		plLog(ERR, "memory apply failed");
		return NW_ERR;
	}
    
	ctrl_msg_t* sdubody = (ctrl_msg_t*)ppmsgbody;
 	if (status != 0)
	{
		plLog(ERR, "sdubody apply failed");
		return NW_ERR;
	}   

	sdubody->msg_type = ctlMsgType;

    memcpy(sdubody->msgbody, pMsg, msgLen);
   
	put_ctlmsg_inbuff(ctlMsgType, sdubody, msgLen + sizeof(ctrl_msg_t));

	get_local_node_infos()->ctrlDataTxByte += msgLen;
    get_local_node_infos()->ctrlDataClear = 0;

    return NW_OK;

}

int nw_mtc_check_rx_ctlmsg(void *sduptr)
{
    u8 peer_node = 0;
    
    if(NULL == sduptr)
    {
		plLog(ERR,"sduptr is NULL");
		return NW_ERR;        
    }
    
	peer_node = (u8)(((nwSduIndMsg_t*)sduptr)->stMacRxhdr.srcID);
	if (0 == check_is_1hop_nbr(peer_node))
	{
		plLog(ERR,"invalid NODE ID\n");
		return NW_ERR;
	}
        
	u8 nw_st = get_nw_ra_state();
	if ((nw_st != NW_BE_RUNNING) && (nw_st != NW_CENTRAL_SENDING_BEACON))
	{
		plLog(ERR, "wrong status %d %s", nw_st, __FUNCTION__);
		return NW_ERR;
	}

    return NW_OK;
}

int nw_mtc_tx_net_congestion_msg()
{
    nwMtcNetNodeCongStsMsg_t    netNodeCongStsMsgData;
    nwMtcNodeCongSts_t          *pMtcNodeCongSts = NULL;
    int msg_len = 0;
    int i = 0;
    
    memset(&netNodeCongStsMsgData, 0, sizeof(nwMtcNetNodeCongStsMsg_t));

    msg_len += sizeof(u32);

    for(i = 0; i < MAX_NODE_NUM; i++)
    {
        if(!check_node_is_exist(i))
        {
            continue;
        }

        pMtcNodeCongSts = &netNodeCongStsMsgData.nodeCongSts[netNodeCongStsMsgData.nodeNum];
        
        pMtcNodeCongSts->nodeId = i + 1;
        pMtcNodeCongSts->nodeMtcSeq = get_node_mtc_seq(i + 1);
        pMtcNodeCongSts->nodeCongSts = get_node_congestion_status(i);
        
        netNodeCongStsMsgData.nodeNum++;
        msg_len += sizeof(nwMtcNodeCongSts_t);
    }
    
    plLog(INF, "mtc_route: tx cong nodeNum=%d", netNodeCongStsMsgData.nodeNum);

    if(NW_OK != nw_mtc_tx_ctlmsg(NW_MTC_NET_CONGESTIION_IND, msg_len, &netNodeCongStsMsgData))
    {
		plLog(ERR, "nw mtc tx ctlmsg(%d) failed", NW_MTC_NET_CONGESTIION_IND);        
        return NW_ERR;
    }

    return NW_OK;
}

int mw_mtc_tx_route_nego_msg()
{
    u8  msgBuff[2048] = {0};
    u16 msgLen = 0;
    u8  ownNodeId = get_own_node_id();
    u8  routeNegoReqNum = 0;
    u8  routeNegoRespNum = 0;
    u8  routeNegoReqNodeNum = 0;
    u8  routeNegoRespNodeNum = 0;
    nwMtcRouteNegoMsgHead_t     *pRouteNegoMsgHead = NULL;
    nwMtcRouteNegoInfoHead_t    *pRouteNegoReqHead = NULL;
    nwMtcRouteNegoInfo_t        *pRouteNegoReqInfo = NULL;
    nwMtcRouteNegoInfoHead_t    *pRouteNegoRespHead = NULL;
    nwMtcRouteNegoInfo_t        *pRouteNegoRespInfo = NULL;
    nodeMtcRouteEntryList       *pLocalNodeMtcRouteList = NULL;

    pLocalNodeMtcRouteList = get_node_mtc_route_list(ownNodeId);
    if(NULL == pLocalNodeMtcRouteList)
    {
		plLog(ERR, "nw mtc route list is NULL ");        
        return NW_ERR;        
    }

    if(!pLocalNodeMtcRouteList->used)
    {
		plLog(ERR, "nw mtc route list used flag error ");        
        return NW_ERR;
    }

    mtc_select_nego_route();

    routeNegoReqNodeNum = 1;

    pRouteNegoMsgHead = (nwMtcRouteNegoMsgHead_t *)msgBuff;
    msgLen += sizeof(nwMtcRouteNegoMsgHead_t);
    
    pRouteNegoReqHead = (nwMtcRouteNegoInfoHead_t *)(msgBuff + msgLen);
    pRouteNegoReqHead->nodeId = ownNodeId;
    pRouteNegoReqHead->mtcSeq = pLocalNodeMtcRouteList->nodeMtcSeq;
    msgLen += sizeof(nwMtcRouteNegoInfoHead_t);

    for(int i = 0; i < MAX_VERTICES; i++)
    {
        for(int j = 0; j < pLocalNodeMtcRouteList->routeCount[i]; j++)
        {
            if (msgLen + sizeof(nwMtcRouteNegoInfo_t) > sizeof(msgBuff))
            {
                plLog(ERR, "nw mtc nego req msg over size");
                return NW_ERR;
            }
            pRouteNegoReqInfo = (nwMtcRouteNegoInfo_t *)(msgBuff + msgLen);
            pRouteNegoReqInfo->dstNodeId = i;
            pRouteNegoReqInfo->nextNodeId = pLocalNodeMtcRouteList->nodeRouteEntry[i][j].next_hop;
            pRouteNegoReqInfo->hops = pLocalNodeMtcRouteList->nodeRouteEntry[i][j].hops;
            pRouteNegoReqInfo->status = pLocalNodeMtcRouteList->nodeRouteEntry[i][j].negotiation_status;
            pRouteNegoReqInfo->pathBitMap = pLocalNodeMtcRouteList->nodeRouteEntry[i][j].pathBitMap;
            
            msgLen += sizeof(nwMtcRouteNegoInfo_t);
            routeNegoReqNum++;
        }
    }

    pRouteNegoReqHead->num = routeNegoReqNum;
    
    for(int i = 0; i < MAX_VERTICES; i++)
    {
        if(!g_nwMtcRouteNegoResqCxt[i].used)
        {
            continue;
        }
        
        if(!g_nwMtcRouteNegoResqCxt[i].num)
        {
            continue;
        }
        
        if (msgLen + sizeof(nwMtcRouteNegoInfoHead_t) > sizeof(msgBuff))
        {
            plLog(ERR, "nw mtc nego resp msg over size");
            return NW_ERR;
        }

        routeNegoRespNum = 0;
        pRouteNegoRespHead = (nwMtcRouteNegoInfoHead_t *)(msgBuff + msgLen);
        pRouteNegoRespHead->nodeId = g_nwMtcRouteNegoResqCxt[i].nodeId;
        pRouteNegoRespHead->mtcSeq = g_nwMtcRouteNegoResqCxt[i].mtcSeq;
        msgLen += sizeof(nwMtcRouteNegoInfoHead_t);
        
        for(int j = 0; j < g_nwMtcRouteNegoResqCxt[i].num; j++)
        {
            if (msgLen + sizeof(nwMtcRouteNegoInfo_t) > sizeof(msgBuff))
            {
                plLog(ERR, "nw mtc nego resp msg over size");
                return NW_ERR;
            }
            pRouteNegoRespInfo = (nwMtcRouteNegoInfo_t *)(msgBuff + msgLen);
            pRouteNegoRespInfo->dstNodeId = g_nwMtcRouteNegoResqCxt[i].routeNegoResp[j].dstNodeId;
            pRouteNegoRespInfo->nextNodeId = g_nwMtcRouteNegoResqCxt[i].routeNegoResp[j].nextNodeId;
            pRouteNegoRespInfo->hops = g_nwMtcRouteNegoResqCxt[i].routeNegoResp[j].hops;
            pRouteNegoRespInfo->status = g_nwMtcRouteNegoResqCxt[i].routeNegoResp[j].status;
            pRouteNegoRespInfo->pathBitMap = g_nwMtcRouteNegoResqCxt[i].routeNegoResp[j].pathBitMap;
            
            msgLen += sizeof(nwMtcRouteNegoInfo_t);
            routeNegoRespNum++;
        }
        pRouteNegoRespHead->num = routeNegoRespNum;

        /* 已打包发送，复位计数与 used，避免重复发送与 num 越界 */
        g_nwMtcRouteNegoResqCxt[i].num = 0;
        g_nwMtcRouteNegoResqCxt[i].used = 0;

        routeNegoRespNodeNum++;
    }    
    

    pRouteNegoMsgHead->routeNegoReqNodeNum = routeNegoReqNodeNum;
    pRouteNegoMsgHead->routeNegoRespNodeNum = routeNegoRespNodeNum;

    plLog(INF, "mtc_route: tx nego reqNode=%d respNode=%d len=%d", routeNegoReqNodeNum, routeNegoRespNodeNum, msgLen);

    if(NW_OK != nw_mtc_tx_ctlmsg(NW_MTC_ROUTE_NEGO_MSG, msgLen, msgBuff))
    {
		plLog(ERR, "nw mtc tx ctlmsg(%d) failed", NW_MTC_ROUTE_NEGO_MSG);        
        return NW_ERR;
    }

    return NW_OK;

}

void nw_mtc_rx_node_congestion_ind(void* pMsg)
{
    TX_NW_NODE_CONGESTION_IND_MSG_S* pMsgBody = NULL;
    u16 nodeCurCongestionStatus = 0;
    u8  ownNodeId = get_own_node_id();

    if(NULL == pMsg)
    {
		plLog(ERR, "pMsgBody is NULL\n");
        return;
    }

    pMsgBody = (TX_NW_NODE_CONGESTION_IND_MSG_S *)pMsg;

    if(!pMsgBody->totalSfNum)
    {
		plLog(ERR, "totalSfNum %d error\n", pMsgBody->totalSfNum);
        return;        
    }

    nodeCurCongestionStatus = (pMsgBody->txSfNum * 100) / pMsgBody->totalSfNum;
    if(nodeCurCongestionStatus >= NODE_NET_CONGESTION_THRESHOLD)
    {
        set_congested_node(ownNodeId - 1, NODE_NET_CONGESTION);
    }
    else
    {
        set_congested_node(ownNodeId - 1, NODE_NET_FREE);
    }

    plLog(INF, "mtc_route: local cong own=%d status=%d", ownNodeId, get_node_congestion_status(ownNodeId - 1));

#ifdef NW_MTC_ROUTE_ENABLE
    mtc_route_refresh_for_congestion();
#endif

    return;
}

void nw_mtc_rx_net_congestion_ind(void *sduptr)
{
    u32 i = 0;
	nwMtcNetNodeCongStsMsg_t    *pMtcNetCongestionIndMsg = NULL;
    nwMtcNodeCongSts_t          *pMtcNodeCongSts = NULL;
    
    u8  ownNodeId = get_own_node_id();
    
    if(NW_OK != nw_mtc_check_rx_ctlmsg(sduptr))
    {
		plLog(ERR, "nw_mtc_check_rx_ctlmsg error\n");        
        return;
    }
    
	pMtcNetCongestionIndMsg  = (nwMtcNetNodeCongStsMsg_t*)(((nwSduIndMsg_t*)sduptr)->aucData+1);

    for(i = 0; i < pMtcNetCongestionIndMsg->nodeNum; i++)
    {
        pMtcNodeCongSts = &pMtcNetCongestionIndMsg->nodeCongSts[i];

        if(pMtcNodeCongSts->nodeId == ownNodeId)
        {
            continue;
        }

        if(NW_OK != nw_mtc_seq_is_new(pMtcNodeCongSts->nodeId, pMtcNodeCongSts->nodeMtcSeq))
        {
            continue;
        }
        set_congested_node(pMtcNodeCongSts->nodeId - 1, pMtcNodeCongSts->nodeCongSts);
    }

    plLog(INF, "mtc_route: rx cong nodeNum=%d", pMtcNetCongestionIndMsg->nodeNum);

#ifdef NW_MTC_ROUTE_ENABLE
    mtc_route_refresh_for_congestion();
#endif

	return;

}

void nw_mtc_rx_route_nego_msg(void *sduptr)
{
    u16 msgLen = 0;
    u16  routeNegoReqNodeNum = 0;
    u16  routeNegoRespNodeNum = 0;
    nwMtcRouteNegoMsgHead_t     *pRouteNegoMsgHead = NULL;
    nwMtcRouteNegoInfoHead_t    *pRouteNegoReqHead = NULL;
    nwMtcRouteNegoInfo_t        *pRouteNegoReqInfo = NULL;
    nwMtcRouteNegoInfoHead_t    *pRouteNegoRespHead = NULL;
    nwMtcRouteNegoInfo_t        *pRouteNegoRespInfo = NULL;
    u8  ownNodeId = get_own_node_id();
    u8  *pMsgBuff = NULL;
    u8  routeCongestionResult = 0;
#ifdef NW_MTC_ROUTE_ENABLE
    u8  respCached = 0;
#endif
    
    if(NW_OK != nw_mtc_check_rx_ctlmsg(sduptr))
    {
		plLog(ERR, "nw_mtc_check_rx_ctlmsg error\n");        
        return;
    }

    pMsgBuff = (((nwSduIndMsg_t*)sduptr)->aucData+1);
    
	pRouteNegoMsgHead  = (nwMtcRouteNegoMsgHead_t*)pMsgBuff;

    msgLen += sizeof(nwMtcRouteNegoMsgHead_t);
    
    routeNegoReqNodeNum     = pRouteNegoMsgHead->routeNegoReqNodeNum;
    routeNegoRespNodeNum    = pRouteNegoMsgHead->routeNegoRespNodeNum;

    plLog(INF, "mtc_route: rx nego reqNode=%d respNode=%d", routeNegoReqNodeNum, routeNegoRespNodeNum);

    for(int i = 0; i < routeNegoReqNodeNum; i++)
    {
        pRouteNegoReqHead = (nwMtcRouteNegoInfoHead_t *)(pMsgBuff + msgLen);
        msgLen += sizeof(nwMtcRouteNegoInfoHead_t);

        if(NW_OK != nw_mtc_seq_is_new(pRouteNegoReqHead->nodeId, pRouteNegoReqHead->mtcSeq))
        {
            /* 序号重复：仍需跳过该节点的 num 个信息体，否则后续解析错位 */
            msgLen += sizeof(nwMtcRouteNegoInfo_t) * pRouteNegoReqHead->num;
            continue;
        }
        
        for(int j = 0; j < pRouteNegoReqHead->num; j++)
        {   
            pRouteNegoReqInfo = (nwMtcRouteNegoInfo_t *)(pMsgBuff + msgLen);
            msgLen += sizeof(nwMtcRouteNegoInfo_t);
            
            if((ownNodeId >= 1 && ownNodeId <= MAX_VERTICES) &&
               (pRouteNegoReqInfo->pathBitMap & (1u << (ownNodeId - 1))))
            {
                routeCongestionResult = nw_mtc_route_nego_req_proc(pRouteNegoReqInfo, pRouteNegoReqHead->nodeId);
                nw_mtc_set_route_resp_ctxt(pRouteNegoReqHead, pRouteNegoReqInfo, routeCongestionResult);
#ifdef NW_MTC_ROUTE_ENABLE
                respCached = 1;
#endif                       
            }

        }

    }


#ifdef NW_MTC_ROUTE_ENABLE
    /* 即时响应：收到新请求并缓存了响应后，立即发送，降低协商延迟 */
    if (respCached)
    {
        mw_mtc_tx_route_nego_msg();
    }
#endif

    for(int i = 0; i < routeNegoRespNodeNum; i++)
    {
        pRouteNegoRespHead  = (nwMtcRouteNegoInfoHead_t*)(pMsgBuff + msgLen);
        msgLen += sizeof(nwMtcRouteNegoInfoHead_t);

        if(ownNodeId == pRouteNegoRespHead->nodeId)
        {
            if(g_nwMtcRouteNegoReqCxt.curMtcSeq == pRouteNegoRespHead->mtcSeq)
            {
                for(int j = 0; j < pRouteNegoRespHead->num; j++)
                {
                    pRouteNegoRespInfo = (nwMtcRouteNegoInfo_t *)(pMsgBuff + msgLen);
                    nw_mtc_route_nego_resp_proc(pRouteNegoRespHead->nodeId, pRouteNegoRespInfo);
                    msgLen += sizeof(nwMtcRouteNegoInfo_t);
                } 
            }
            else
            {
                 msgLen += sizeof(nwMtcRouteNegoInfo_t) * pRouteNegoRespHead->num;
            }
        }
        else
        {
             msgLen += sizeof(nwMtcRouteNegoInfo_t) * pRouteNegoRespHead->num;           
        }
        

    }    

    return;
        
}
