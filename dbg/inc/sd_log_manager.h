#ifndef SD_LOG_MANAGER_H
#define SD_LOG_MANAGER_H

#include <stdio.h>
#include <stdlib.h>
#include "data_type_def.h"
#include "fx_zynq_sd_driver.h"

typedef enum 
{
    LOG_TYPE_PS_PRINT    = 1,
    LOG_TYPE_PS_LAYER    = 2,
    LOG_TYPE_DSP         = 3,
    LOG_TYPE_INVALID
}SD_LOG_TYPE_E;


typedef struct {
    uint32_t logWriteIndex;
    uint32_t magicNum;
    uint32_t seqNum;
    uint32_t crc32;
} LogWriteInfo;

typedef struct
{
    u16 logType;
    u16 logLength;
    u8* logPtr;
}msg_sdcard_head_struct_t;

// 事务头结构
typedef struct {
    uint32_t magic;         // 魔数(0xDEADBEEF)
    uint32_t seq_num;       // 事务序列号
    uint16_t data_size;     // 数据总大小
    uint8_t  logType;       //类型
    uint8_t  status;        // 事务状态(0=未完成, 1=已完成)
    uint32_t crc32;         // 校验和
} TransactionHeader;

typedef struct {
    uint32_t seq_start_num;
    uint32_t magic;
    uint32_t fileIndex;
    uint32_t crc32;
}fileHeader;

extern u32 sd_log_switch;

#define exportSdLogisNotOnGoing() (sd_log_switch)


#define LOG_WRITE_FILE_NAME "logWriteInfo.file"

/*must less than FX_ZYNQ_DIR_ENTRYS/3*/
#define LOG_FILE_MAX_COUNT  (20) //must less than FX_ZYNQ_DIR_ENTRYS/3
/*must less than FX_ZYNQ_DIR_ENTRYS/3*/

#define LOG_FILE_MAX_SPACE  ((SD_TRACE_FILE_SYSTEM_SPACE_SECTORS * FX_ZYNQ_SD_DEFAULT_SECTOR_SIZE)/2)
#define LOG_FILE_MAX_SIZE   ((LOG_FILE_MAX_SPACE)/(LOG_FILE_MAX_COUNT)) //(10*1024*1024)

void sdcard_log_proc(u8 logType,u8 *pdata,u32 dataLen);
void sdcard_log_init();
void sd_exportHistoryLogFiles(int filesCnt);
void sd_printLogFilesInfo();
void sd_exportCurrLog();


#endif // SD_LOG_MANAGER_H
