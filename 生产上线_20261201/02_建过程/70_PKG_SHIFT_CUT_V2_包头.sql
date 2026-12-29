CREATE OR REPLACE PACKAGE pkg_shift_cut_v2 IS

  -- S17/S19/S20 共用。MATCH 唯一归属，MISSING 未发现，CONFLICT 冲突，UNKNOWN 查询失败。
  FUNCTION f_check_hide(p_detail_id IN NUMBER, p_info OUT VARCHAR2) RETURN VARCHAR2;

  -- S17：核验 + 同日多笔合并 + 算隐藏段参数（StartTime / HideHours）
  --   需求4：当前有效班次 != SHIFT_BEFORE -> 转人工，绝不用历史快照覆盖
  --   需求3：同人同日多笔 WRITE_PAYCODE 的 ACT 区间取并集
  --   需求1：班次真实起止取自 SHIFTASSIGNMNT，不再写死 08:00-18:00
  -- 结果写入 SHIFT_AFTER 供 KNI 取用：
  --   'HIDE:HH24:MI:时长'        单段请假 -> 可自动下发隐藏段（阶段B）
  --   'LINK:主明细号:HIDE:HH24:MI:时长' 合并明细，S18 不下发，S19 跟随主明细
  --   'FULL_CUT'                 请假覆盖整班 -> 走现有删整班链路（阶段A）
  --   'HOLD:HIDE:HH24:MI:时长'   已算出但开关未开，S19 转 RETRY 等启用（阶段A）
  --   'MANUAL:xxx'               多段/无交集/核验不符/时段不可得 -> FAILED+转人工
  FUNCTION sp_prepare_cut(p_batch_id IN VARCHAR2) RETURN VARCHAR2;

  -- S19：KNI 下发后的写后核验
  FUNCTION sp_after_kni_cut_v2(p_batch_id IN VARCHAR2) RETURN VARCHAR2;

  -- S11：M4 整班还原之后的【重算】入口（需求2）
  --   取消请假不能简单"整班还原"：当天若还有其他未取消的请假，
  --   整班还原会把这些请假的切割效果一并抹掉（该请的时段又变回上班）。
  --   本过程对每条已还原的 RESTORE_SHIFT 明细：
  --     当天仍有有效请假 -> 生成一条 SHIFT_CUT 明细（PENDING），交 S16/S17/S18 重切
  --     当天已无有效请假 -> 整班还原即为正确结果，不动
  --   只写明细表，不碰 Kronos、不发 XML。
  FUNCTION sp_recalc_after_restore(p_batch_id IN VARCHAR2) RETURN VARCHAR2;

  -- 74号新增：无排班历史明细的「等待重算」跨批补偿入口（S02 建批时调用）
  --   扫全库 STATUS='WAIT_RECALC' 的历史明细：
  --     ① 当前已能查到有效班次 → 重挂到 p_batch_id 当前批 + 状态回 PENDING + 清标记，
  --        本轮 S16 sp_claim 即可领取、S17 按当前班次重算切割（不用历史快照，不覆盖人工改班）
  --     ② 仍查不到班次 / 员工已不在主数据 / 查询报错 → 保持 WAIT_RECALC 继续等
  --   只写 LEAVE_DAILY_DETAIL + LEAVE_PROCESS_LOG，不碰 Kronos、不发 XML。
  --   幂等：重挂后状态变 PENDING，下次扫描不再命中。
  PROCEDURE sp_recalc_wait(p_batch_id IN VARCHAR2);

END pkg_shift_cut_v2;
/
