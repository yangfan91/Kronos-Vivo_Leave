-- ============================================================================
-- 50.1 包头：取消半天假（班次已切割）→ 清空当天排班 → M4 还原原班
-- 生成：2026-11-20 15:55
-- 编译：单独选中本文件整段 F8（不要和 50.2 一起 F8）
-- 依赖：01/02 业务表、PKG_LEAVE_CONST、LEAVE_BATCH、SHIFTASSIGNMNT、VP_EMPLOYEEV42
-- ============================================================================
CREATE OR REPLACE PACKAGE pkg_leave_cut_clear IS

  -- S09B：认领「已切割取消」——派生 DELETE_CUT_SHIFT 明细并重置 RESTORE_SHIFT 为 PROCESSING
  --       使原班一定由 S10 重新插入（破解 S09 的 IDEMPOTENT 早判）
  FUNCTION sp_claim(p_batch_id IN VARCHAR2) RETURN VARCHAR2;

  -- S09D：KNI Delete 动作后的收口——本地视图确认当天有效排班已清零；
  --       若仍有行则把 DELETE_CUT_SHIFT 与 RESTORE_SHIFT 一并转人工，阻止 S10 重复插班
  FUNCTION sp_after(p_batch_id IN VARCHAR2) RETURN VARCHAR2;

END pkg_leave_cut_clear;
/
