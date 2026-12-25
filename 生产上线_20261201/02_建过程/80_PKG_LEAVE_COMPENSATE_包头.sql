-- ============================================================================
-- 56.1 pkg_leave_compensate 包头（RETRY 闭环版）
-- 基线：06_PKG_M7_补偿核对_包头.pck（44 号只替换包体，包头未改）
-- 改动：新增 sp_requeue_retry 声明，其余逐字保留
-- 编译：整段选中这一个 CREATE，按 F8
-- ============================================================================
CREATE OR REPLACE PACKAGE pkg_leave_compensate IS

  -- 补偿步骤编码(写入 LEAVE_PROCESS_LOG.STEP_CODE)
  C_STEP_M7 CONSTANT VARCHAR2(30) := 'M7_COMP';

  -- --------------------------------------------------------------------------
  -- 过程:sp_compensate
  -- 用途:M7 补偿——核对 Kronos 实际数据,修正本地状态,避免重复写入/漏写
  -- 需求:需求8
  -- 入参:p_batch_id 批次号
  -- 出参:无(处理结果写入明细五态与 LEAVE_PROCESS_LOG,汇总经 DBMS_OUTPUT 输出)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_compensate(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:api_query_kronos
  -- 用途:API 查询集成点——核对 Kronos 实际数据(本地视图通道)
  -- 入参:p_detail_id  明细 ID
  -- 出参:p_actual_done  Kronos 实际是否已完成写入;
  --      p_actual_state 实际状态描述(NORMAL/CONFLICT/NOT_VERIFIABLE 等)
  -- --------------------------------------------------------------------------
  PROCEDURE api_query_kronos(p_detail_id   IN  NUMBER,
                             p_actual_done OUT BOOLEAN,
                             p_actual_state OUT VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_close_batch
  -- 用途:批次收尾——刷新单据状态并输出批次汇总
  -- 入参:p_batch_id 批次号
  -- --------------------------------------------------------------------------
  PROCEDURE sp_close_batch(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_requeue_retry  【56 号新增 —— RETRY 闭环核心】
  -- 用途:把历史 DONE/FAILED 批中悬空的 RETRY 明细重挂到当前新批,
  --       使下一轮 S06~S19 能重新领取执行(领取游标本就认 PENDING/RETRY,
  --       只因 BATCH_ID 指向已收口旧批而永远取不到)。
  -- 需求:需求8.3「更新对应步骤状态为待重试,由相应接口重新执行」闭环。
  -- 入参:p_new_batch_id 本轮新建的 RUNNING 批号(f_new_batch 返回值)
  -- 出参:无;统计经 DBMS_OUTPUT 输出(REQUEUE=n MANUAL=m)
  -- 规则:
  --   ① 只处理 STATUS=RETRY / EXCEPTION_FLAG='N' / 非本批 的明细;
  --   ② TASK_TYPE 限 WRITE_PAYCODE/CANCEL_PAYCODE/RESTORE_SHIFT/SHIFT_CUT
  --      (DELETE_CUT_SHIFT 的 sp_claim 派生逻辑特殊,暂不纳入);
  --   ③ 重挂保持 STATUS=RETRY(不改成 PENDING),仅迁移 BATCH_ID,不再重复累加 RETRY_COUNT(由各执行/核验步在真实失败时累加);
  --   ④ RETRY_COUNT >= PKG_LEAVE_CONST.C_RETRY_LIMIT(=5) 的转 FAILED+转人工,
  --      不再重挂,避免无限循环;
  --   ⑤ 每条重挂前用 pr_log 写 REQUEUE 日志,API_RESPONSE 记原批次,
  --      保证改 BATCH_ID 后追溯链不断。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_requeue_retry(p_new_batch_id IN VARCHAR2);

END pkg_leave_compensate;
/
