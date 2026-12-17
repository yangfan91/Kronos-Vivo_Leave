-- ============================================================================
-- 05_PKG_M3M6_任务执行与状态机.pck
-- 包名:pkg_leave_task —— M3(取消付码) / M4(还原班次) / M5(写入付码) / M6(班次切割)
-- 对应需求:需求4(取消删除假期)、需求5(取消还原班次)、需求6(请假写入)、
--           需求7(班次切割、同人同日串行、执行前核验)、需求9(状态机与日志)
-- 编译前提:先编译 01(PKG_LEAVE_CONST) 与 04(pkg_leave_parse,refresh_doc_status)。
-- 依赖说明:
--   * vp_totals / vp_employeev42 / vivo_calendardtm 为 Kronos 侧既有对象;
--     vp_totals 列名已按现状接口确认:PERSONNUM / PAYCODENAME / APPLYDATE(DATE);
--     vp_employeev42 列名 PERSONNUM / PAYRULENAME 生产已用,保持静态引用。
--   * shiftassignmnt 班次表通过动态 SQL 访问(表或列名不一致不影响本包编译)。
--   * Kronos WFC 8.1 XML API 集成点(api_post_envelope)默认未启用,
--     绝不返回假成功;启用前须配置包体常量,见该过程注释。
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 包头
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PACKAGE pkg_leave_task IS

  -- 步骤编码(写入 LEAVE_PROCESS_LOG.STEP_CODE)
  C_STEP_M3 CONSTANT VARCHAR2(30) := 'M3_CANCEL_PAYCODE';  -- 需求4
  C_STEP_M4 CONSTANT VARCHAR2(30) := 'M4_RESTORE_SHIFT';   -- 需求5
  C_STEP_M5 CONSTANT VARCHAR2(30) := 'M5_WRITE';           -- 需求6
  C_STEP_M6 CONSTANT VARCHAR2(30) := 'M6_CUT';             -- 需求7
  C_STEP_M7 CONSTANT VARCHAR2(30) := 'M7_COMP';            -- 需求8(补偿,06 包)

  -- --------------------------------------------------------------------------
  -- 过程:sp_claim
  -- 用途:任务领取——把某步骤对应 TASK_TYPE 的 PENDING/RETRY 明细置 PROCESSING
  -- 需求:需求7.3(同人同日串行)、需求9(五态流转)
  -- 入参:p_step_code  步骤编码(M3_CANCEL_PAYCODE/M4_RESTORE_SHIFT/M5_WRITE/
  --                    M6_CUT;也接受短名 M3/M4/M5/M6);p_batch_id 批次号;
  --      p_limit      本次最多领取条数(默认 100)
  -- 出参:无
  -- 说明:SELECT ... FOR UPDATE SKIP LOCKED,多实例并发安全;
  --       按 EMPLOYEE_NO, LEAVE_DATE, ACTION_ORDER 排序领取,同人同日按序执行。
  --       M5 领取时额外采集 vp_totals 基线(M5_BASELINE_IDS 等列 + LEAVE_M5_BASELINE
  --       历史表),供 sp_after_kni_write 做增量核对,防止历史数据造成假成功。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_claim(p_step_code IN VARCHAR2,
                     p_batch_id  IN VARCHAR2,
                     p_limit     IN NUMBER DEFAULT 100);

  -- --------------------------------------------------------------------------
  -- 过程:sp_mark_result
  -- 用途:结果登记(写日志 + 五态流转 + 派生后续任务 + 刷新单据状态)
  -- 需求:需求6(记录成功写入标识、派生班次任务)、需求9(重试次数/错误信息)
  -- 入参:p_detail_id        明细 ID;p_step_code 步骤编码;
  --      p_success          成功/失败;p_err_msg 错误信息;
  --      p_kronos_record_id 成功写入的 Kronos 标识(需求6.4);
  --      p_api_response     API 返回结果
  -- 出参:无
  -- 说明:成功→SUCCESS 并记 KRONOS_RECORD_ID;失败→RETRY_COUNT+1,未超限 RETRY、
  --       超限 FAILED;WRITE_PAYCODE 成功自动派生 SHIFT_CUT(班次切割)任务;
  --       CANCEL_PAYCODE 成功自动派生 RESTORE_SHIFT(班次还原)任务;
  --       最后调 pkg_leave_parse.refresh_doc_status。
  --       状态机守卫:已是 SUCCESS 的明细拒绝再登记失败(只写日志),防止终态回退;
  --       确需纠错请走 M7 补偿或人工处理。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_mark_result(p_detail_id        IN NUMBER,
                           p_step_code        IN VARCHAR2,
                           p_success          IN BOOLEAN,
                           p_err_msg          IN VARCHAR2 DEFAULT NULL,
                           p_kronos_record_id IN VARCHAR2 DEFAULT NULL,
                           p_api_response     IN VARCHAR2 DEFAULT NULL);

  -- --------------------------------------------------------------------------
  -- 过程:sp_write_paycode
  -- 用途:M5 请假写入——按逐日明细调 Kronos API 写入工资代码/日期/时段/时长
  -- 需求:需求6(写前校验解析状态、修改单校验、防重、报文、记录标识、按明细记结果)
  -- 入参:p_batch_id 批次号(处理 PROCESSING 且 TASK_TYPE='WRITE_PAYCODE' 的明细)
  -- 出参:无
  -- --------------------------------------------------------------------------
  PROCEDURE sp_write_paycode(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_delete_paycode
  -- 用途:M3 取消删除假期——先把"本次待撤销的那一次发生"定位出来并记基线
  -- 需求:需求4(仅处理本次取消/修改涉及的记录)
  -- 入参:p_batch_id 批次号(处理 PENDING/RETRY 且 TASK_TYPE='CANCEL_PAYCODE' 的明细)
  -- 出参:无
  -- 说明:经 REF_DETAIL_ID 取原成功写入明细的人/日/付码/发生时刻,按
  --       "承载付码 + 发生时刻"在 vp_totals 中精确定位该次发生(WFCTOTALID/
  --       TIMESHEETITEMID),写入 M3_TARGET_IDS/M3_TARGET_TIME,并记录当日
  --       承载付码基线(M3_BASELINE_IDS/M3_BASELINE_SUM),随后置 PROCESSING。
  --       执行后必须调 sp_after_kni_delete 核对,才判 SUCCESS 并派生 M4。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_delete_paycode(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_after_kni_delete
  -- 用途:M3 KNI 删除付码后的实际结果登记——按 vp_totals 增量核对
  -- 需求:需求4.2(不得影响其他请假或人工维护的数据)、需求9
  -- 入参:p_batch_id 批次号(处理 PROCESSING 且 TASK_TYPE='CANCEL_PAYCODE' 的明细)
  -- 出参:无
  -- 说明:三道闸全部通过才 SUCCESS:闸1 基线内的目标发生已从 vp_totals 消失;
  --       闸2 承载付码去重总量 = 基线 - ACT_DURATION×3600(容差 60 秒);
  --       闸3 没有出现基线外的新发生(出现即为误增,转 M7)。
  --       无基线(未经过 sp_delete_paycode 定位)或定位失败 → 降级核对,
  --       并标注 NO_BASELINE(降级) 交 M7 复核。
  --       删除成功自动派生 RESTORE_SHIFT(班次还原)任务。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_after_kni_delete(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_restore_shift
  -- 用途:M4 取消还原班次——查重后置 PROCESSING,供 KNI 重新插入原班次
  -- 需求:需求5、需求5.2(仅处理本次涉及记录)
  -- 入参:p_batch_id 批次号(处理 PENDING/RETRY 且 TASK_TYPE='RESTORE_SHIFT' 的明细)
  -- 出参:无
  -- 说明:ShiftCodeName 取 SHIFT_BEFORE 快照(调整前班次及关联信息,需求3.7)。
  --       执行前记录当日排班基线(M4_BASELINE),若该班次已在其位则不重复插入,
  --       直接按幂等成功登记(防止重跑产生两条班次)。
  --       执行后必须调 sp_after_kni_restore 核对,才判 SUCCESS。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_restore_shift(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_after_kni_restore
  -- 用途:M4 KNI 添加班次后的实际结果登记——按当前排班核验
  -- 需求:需求5、需求9
  -- 入参:p_batch_id 批次号(处理 PROCESSING 且 TASK_TYPE='RESTORE_SHIFT' 的明细)
  -- 出参:无
  -- 说明:当日有效排班中重新出现 SHIFT_BEFORE 班次才判 SUCCESS;仍未出现 →
  --       RETRY/FAILED。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_after_kni_restore(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_cut_shift
  -- 用途:M6 班次切割——新增成功后按实际请假时段切割/调整班次
  -- 需求:需求7.3(同人同日多笔综合取并集、串行)、需求7.4(执行前核验当前班次,
  --       被人工/其他流程修改时不得用历史班次覆盖,转人工)、需求7.5(保存处理
  --       前后班次及 API 结果)
  -- 入参:p_batch_id 批次号(处理 PROCESSING 且 TASK_TYPE='SHIFT_CUT' 的明细)
  -- 出参:无
  -- --------------------------------------------------------------------------
  PROCEDURE sp_cut_shift(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_after_kni_write
  -- 用途:M5 KNI 写卡后的实际结果登记——仅按 Kronos 可见结果回写状态
  -- 需求:需求6.6/需求9
  -- 入参:p_batch_id 批次号(处理 PROCESSING 且 TASK_TYPE='WRITE_PAYCODE' 的明细)
  -- 出参:无
  -- 说明:用 vp_totals 做【增量】核对(四道闸,详见 pr_verify_m5):67号改造后
  --       明细付码即真实承载付码(配置表拆 WORKDAY/WEEKDAY 两真实付码,不走级联),
  --       pr_m5_verify_paycode 恒等返回,按 WFCTOTALID
  --       统计"新发生":闸1 新发生恰好 1 次;闸2 单次时长 = ACT_DURATION×3600;
  --       闸3 当日该付码去重合计 = 期望;三闸全部通过才判成功,否则 RETRY/FAILED。
  --       无基线时退化为"存在且当日合计不超过期望",并在 M5_VERIFY_RESULT 标注降级。
  --       KNI 的 :StatusUpdate 不应用作成功依据。
  --       修正历史:2026-11-04 前仅按"存在同人同日同付码"判定,曾在 Kronos 拒绝
  --       (WTK-08244 / 调休余额透支)时误判 SUCCESS。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_after_kni_write(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_after_kni_cut
  -- 用途:M6 KNI 班次删除后的实际结果登记——仅按当前排班核验回写状态
  -- 需求:需求7.5/需求9
  -- 入参:p_batch_id 批次号(处理 PROCESSING 且 TASK_TYPE='SHIFT_CUT' 的明细)
  -- 出参:无
  -- 说明:当前班次已不存在才调用 sp_mark_result 成功;仍存在则按失败走 RETRY/FAILED。
  --       第一版只支持全日覆盖班次删除,部分时段切割另行实现。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_after_kni_cut(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:api_post_envelope
  -- 用途:API 集成点——utl_http 调 Kronos WFC 8.1 XML API(完整骨架见包体)
  -- 需求:需求6/4/5/7 共用的执行通道
  -- 入参:p_envelope  XML 请求报文(CLOB)
  -- 出参:p_success   是否成功;p_response 响应内容;p_record_id Kronos 记录标识
  -- 说明:默认未配置,返回 p_success=FALSE 且明确提示;
  --       【绝不允许在未真实调用时返回成功,防止假写卡】。
  -- --------------------------------------------------------------------------
  PROCEDURE api_post_envelope(p_envelope  IN  CLOB,
                              p_success   OUT BOOLEAN,
                              p_response  OUT CLOB,
                              p_record_id OUT VARCHAR2);

END pkg_leave_task;
