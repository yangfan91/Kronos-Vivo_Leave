-- ============================================================================
-- 10_PKG_LEAVE_CONST.sql   （常量包：状态 / 任务类型 / 操作类型 / 数据来源）
-- 来源：01_DDL_配置表.sql §1.3（原样抽出；本包只有包头，无包体，编译后 VALID 即正常）
-- 编译顺序：所有业务包之前，第一个编译
-- ============================================================================

CREATE OR REPLACE PACKAGE PKG_LEAVE_CONST IS
    -- 明细状态(需求9:五态状态机)
    C_STATUS_PENDING    CONSTANT VARCHAR2(20) := 'PENDING';    -- 待处理
    C_STATUS_PROCESSING CONSTANT VARCHAR2(20) := 'PROCESSING'; -- 处理中
    C_STATUS_SUCCESS    CONSTANT VARCHAR2(20) := 'SUCCESS';    -- 处理成功
    C_STATUS_FAILED     CONSTANT VARCHAR2(20) := 'FAILED';     -- 处理失败
    C_STATUS_RETRY      CONSTANT VARCHAR2(20) := 'RETRY';      -- 待重试

    -- 任务类型
    C_TASK_WRITE_PAYCODE  CONSTANT VARCHAR2(30) := 'WRITE_PAYCODE';   -- 写入工资代码(M5)
    C_TASK_CANCEL_PAYCODE CONSTANT VARCHAR2(30) := 'CANCEL_PAYCODE';  -- 删除工资代码(M3)
    C_TASK_RESTORE_SHIFT  CONSTANT VARCHAR2(30) := 'RESTORE_SHIFT';   -- 还原班次(M4)
    C_TASK_SHIFT_CUT      CONSTANT VARCHAR2(30) := 'SHIFT_CUT';       -- 班次切割(M6)

    -- 操作类型(M2 单据识别)
    C_OP_ADD    CONSTANT VARCHAR2(10) := 'ADD';     -- 新增
    C_OP_CANCEL CONSTANT VARCHAR2(10) := 'CANCEL';  -- 取消
    C_OP_MODIFY CONSTANT VARCHAR2(10) := 'MODIFY';  -- 修改(拆为 取消+新增)

    -- 数据来源
    C_SRC_BPM_PUSH      CONSTANT VARCHAR2(20) := 'BPM_PUSH';       -- BPM 推送
    C_SRC_MANUAL_IMPORT CONSTANT VARCHAR2(20) := 'MANUAL_IMPORT';  -- 手工导入

    -- 重试上限(超限转人工)
    C_RETRY_LIMIT CONSTANT NUMBER := 5;
END PKG_LEAVE_CONST;
/

-- 编译后检查：STATUS 应为 VALID（PACKAGE 类型，无 BODY 是设计如此）
SELECT object_name, object_type, status
  FROM user_objects
 WHERE object_name = 'PKG_LEAVE_CONST';
