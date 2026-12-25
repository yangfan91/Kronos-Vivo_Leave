CREATE OR REPLACE PACKAGE pkg_leave_cfg_sync IS
  -- 用途：把 KNI 落到两张 STG 的文本配置，转成两张正式表
  --   A: BPM_LEAVE_TYPE_MAP_STG → BPM_LEAVE_TYPE_MAP
  --   B: BPM_PAYCODE_CFG_STG     → BPM_PAYCODE_CFG
  -- 入参：p_disable_missing='Y' 时把"正式表有、STG 无"的行停用；
  --       默认 'N' 只做新增/更新（安全优先）。
  -- 事务：快照+校验+两表 MERGE+日志 同一事务，失败整体回滚并抛应用错误。
  -- 保护：任一 STG 0 行直接报错；'Y' 模式且行数 < 10 也报错（防误停全量）。
  PROCEDURE sp_sync_from_tbl(p_disable_missing IN VARCHAR2 DEFAULT 'N');

  -- 2026-12-18 新增：供 WIM Source(SQL Query) 通过 SELECT pkg_leave_cfg_sync.f_sync_from_tbl('Y') AS R FROM DUAL 调用，
  -- 规避 WIM 自动剥离 BEGIN...END; 末尾分号导致 ORA-06550/PLS-00103 的问题。
  FUNCTION f_sync_from_tbl(p_disable_missing IN VARCHAR2 DEFAULT 'N') RETURN VARCHAR2;
END pkg_leave_cfg_sync;
/

