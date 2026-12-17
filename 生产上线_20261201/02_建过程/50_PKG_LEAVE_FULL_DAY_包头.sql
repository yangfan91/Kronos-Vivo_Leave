-- ============================================================================
-- 65.1 单日单假全删路由包 pkg_leave_full_day —— 72号 71列重构修复版
-- 生成：2026-11-26（在 65.1 基础上仅修承载付码取数，其余逐字未动）
-- 修复点：原 f_kronos_unique 查 BPM_LEAVE_TYPE_MAP.VERIFY_PAYCODE（71号已删列）
--   → ORA-00904 → S06X 报 ORA-04063 → 批次 FAILED。
--   按 67/71 号定案：明细.KRONOS_PAYCODE 已是 M2 按工作日历派生的真实付码，
--   自身即承载小时，核对直接取自身（与 05 包 pr_m5_verify_paycode 恒等函数同口径）。
-- 编译：① 包头整段 F8 → ② 包体整段 F8（一次一个对象，选完整 CREATE...END 含 /）
-- ----------------------------------------------------------------------------
-- 作用：取消/修改单里，若"当天该员工只有这一条请假"（本地 A ∧ Kronos B 双重判定），
--       则跳过 M3 精确删付码，改走 Delete 清空当天 + M4 插回原班（2 次 API）。
-- ----------------------------------------------------------------------------
-- 🔒 核心安全设计（勿改）：
--   1. 判定失败 / 查询异常 / 查不到员工 → 一律回退精确删路线，本过程什么都不做。
--      本包不做"保守放行"——全删不可逆，回退才是安全侧。
--   2. 命中时：CANCEL_PAYCODE 打标 full_delete_route + 调 05 包公开过程
--      sp_mark_result(M3, TRUE) 派生 RESTORE_SHIFT（复用四级班次快照取值），
--      **不写 M3_TARGET_TIME** → S07 取数 0 行 → 不发 M3 的 XML。
--   3. 🔴 不自己派生 DELETE_CUT_SHIFT！打标要传到 RESTORE_SHIFT 上，由 50 号
--      S09B 的扩展分支统一派生清空任务 + 复位 RESTORE_SHIFT（破解 S09 早判）。
--      若在此提前派生 DELETE_CUT_SHIFT，会命中 50 号 sp_claim 的
--      NOT EXISTS 条件 → 不复位 RESTORE → S10 取不到 → 原班插不回。
--   4. 幂等：已打标的明细跳过，不重复派生。
--   5. 只碰本包 + 05 包公开过程 sp_mark_result，不重写 05 包派生逻辑。
-- ----------------------------------------------------------------------------
-- 依赖：LEAVE_DAILY_DETAIL / VP_EMPLOYEEV42 / vp_totals / SHIFTASSIGNMNT(动态SQL) /
--       PKG_LEAVE_CONST / pkg_leave_task.sp_mark_result
--       （72号起不再依赖 BPM_LEAVE_TYPE_MAP，该表已无 VERIFY_PAYCODE 列）
-- ⚠ 全部字面量，不用 &var 替换变量。
-- ============================================================================


-- ###########################################################################
-- 【§1】包头
-- ###########################################################################
CREATE OR REPLACE PACKAGE pkg_leave_full_day IS

  -- 判定+路由主过程：S06X 调用，传批次号。
  -- 返回写进 LEAVE_PROCESS_LOG；f_run 只看是否抛异常。
  PROCEDURE sp_full_day_route(p_batch_id IN VARCHAR2);

  -- 单条判定（供探针 SQL/调试调用）：Y=可走全删 / N=回退精确删 / NV=查不到或异常
  FUNCTION f_can_full_delete(p_detail_id IN NUMBER) RETURN VARCHAR2;

END pkg_leave_full_day;
/
