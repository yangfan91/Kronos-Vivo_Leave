-- ============================================================================
-- 38.2_PKG_LEAVE_BATCH_包头.pck
-- 包名:pkg_leave_batch —— M0 建批入口 + KNI DB Step 统一入口(f_run)
-- 对应缺口:M0(建批) + 21 步 Process 的数据库步骤调用方式
-- 编译前提:
--   1) 已执行 38.1_DDL_LEAVE_BATCH.sql
--   2) 已编译 01(PKG_LEAVE_CONST) / 04(pkg_leave_parse) /
--      05(pkg_leave_task) / 06(pkg_leave_compensate)
-- 设计要点(与 38 号设计文档对应):
--   * f_new_batch 用自治事务:后续 Step 失败回滚不能把批次记录带走;
--   * 有 RUNNING 批次即返回 NULL(串行门),整轮跳过;
--   * f_run 用自治事务 + 显式解析批次 → **现有包一行都不用改**
--     (不需要给五个入口加 p_batch_id DEFAULT NULL,也不需要给 sp_claim 加取批逻辑)
-- ============================================================================

CREATE OR REPLACE PACKAGE pkg_leave_batch IS

  -- ------------------------------------------------------------------------
  -- 取当前批次(最新 RUNNING);无则 NULL
  -- ------------------------------------------------------------------------
  FUNCTION f_curr_batch RETURN VARCHAR2;

  -- ------------------------------------------------------------------------
  -- 新建批次;已有 RUNNING 批次时返回 NULL(本轮跳过)
  --   p_type    'R' 真实 / 'T' 测试
  --   p_trigger 'KNI' / 'MANUAL' / 'RETRY'
  -- ------------------------------------------------------------------------
  FUNCTION f_new_batch(p_type    IN CHAR     DEFAULT 'R',
                       p_trigger IN VARCHAR2 DEFAULT NULL) RETURN VARCHAR2;

  -- ------------------------------------------------------------------------
  -- 更新阶段码/明细数(排错用;失败不影响主流程)
  -- ------------------------------------------------------------------------
  PROCEDURE sp_set_stage(p_batch_id IN VARCHAR2,
                         p_stage    IN VARCHAR2,
                         p_cnt      IN NUMBER DEFAULT NULL);

  -- ------------------------------------------------------------------------
  -- 批次收尾
  -- ------------------------------------------------------------------------
  PROCEDURE sp_finish_batch(p_batch_id IN VARCHAR2,
                            p_status   IN VARCHAR2 DEFAULT 'DONE',
                            p_remark   IN VARCHAR2 DEFAULT NULL);

  -- ------------------------------------------------------------------------
  -- KNI DB Step 统一入口
  --   Link 的 Source 写:SELECT pkg_leave_batch.f_run('S03') AS R FROM DUAL
  --   p_step : S02..S21(见 38 号 §7 编排表)
  --   p_batch: 传 NULL 时自动取当前 RUNNING 批次
  --   返回   : 'OK:S03' / 'OK:S05:DETAIL=123' / 'SKIP:no-batch' / 'SKIP:running-exists'
  --           失败时抛异常(让 KNI 标红),同时把原因写进 LEAVE_BATCH.REMARK
  --
  --   ⚠ 必须自治事务:函数被 SELECT 调用时,内部过程会做 INSERT/UPDATE/COMMIT,
  --     非自治会报 ORA-14551(cannot perform a DML operation inside a query)。
  --     自治后每步独立提交,与 KNI 每步独立调用的语义一致。
  -- ------------------------------------------------------------------------
  FUNCTION f_run(p_step  IN VARCHAR2,
                 p_batch IN VARCHAR2 DEFAULT NULL) RETURN VARCHAR2;

END pkg_leave_batch;
/
SHOW ERRORS
