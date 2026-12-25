
-- ----------------------------------------------------------------------------
-- 包体
-- 【架构说明】sp_load_raw 已废弃(取数改由 Connect + sp_stage_to_raw,保留仅
-- 供参考);当前取数链路:LoadBPMToSTG.KNX → BPM_LEAVE_STG → sp_stage_to_raw。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PACKAGE BODY pkg_leave_parse IS

  -- BPM 库 dblink 名(仅已废弃的 sp_load_raw 使用;sp_stage_to_raw 不经过 dblink)
  G_DBLINK CONSTANT VARCHAR2(30) := 'BPM_DB';  -- TODO(部署):按环境修改 dblink 名

  -- 最近写入/处理的明细 ID,供批级异常时定位日志(FK 要求日志必须挂到真实明细)
  g_last_detail_id NUMBER;

  TYPE t_shift_ctx IS RECORD (
    shift_code_id NUMBER,
    shift_start   DATE,
    shift_end     DATE,
    break_start   DATE,
    break_end     DATE,
    workrule_id   NUMBER,
    workrule_name VARCHAR2(200),
    basis         VARCHAR2(1000));

  -- --------------------------------------------------------------------------
  -- 自治事务日志:无论业务是否回滚,日志均落库(需求9)
  -- --------------------------------------------------------------------------
  PROCEDURE pr_log(p_detail_id IN NUMBER,
                   p_step_code IN VARCHAR2,
                   p_status    IN VARCHAR2,
                   p_batch_id  IN VARCHAR2,
                   p_retry     IN NUMBER DEFAULT 0,
                   p_err       IN VARCHAR2 DEFAULT NULL,
                   p_rec_id    IN VARCHAR2 DEFAULT NULL,
                   p_resp      IN VARCHAR2 DEFAULT NULL) IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    INSERT INTO LEAVE_PROCESS_LOG
        (LOG_ID, DETAIL_ID, STEP_CODE, STATUS, BATCH_ID, RETRY_COUNT,
         ERROR_MESSAGE, KRONOS_RECORD_ID, API_RESPONSE)
    VALUES
        (SEQ_LEAVE_PROCESS_LOG.NEXTVAL, p_detail_id, p_step_code, p_status,
         p_batch_id, p_retry, p_err, p_rec_id, p_resp);
    COMMIT;
  END pr_log;

  PROCEDURE pr_log_stage_error(p_batch_id IN VARCHAR2,
                               p_rowid    IN ROWID,
                               p_doc_no   IN VARCHAR2,
                               p_emp_no   IN VARCHAR2,
                               p_leave_type IN VARCHAR2,
                               p_error    IN VARCHAR2) IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    INSERT INTO LEAVE_STAGE_ERROR_LOG
        (ERROR_ID, BATCH_ID, STG_ROWID, BPM_DOC_NO, EMPLOYEE_NO,
         LEAVE_TYPE_BPM, ERROR_MESSAGE)
    VALUES
        (SEQ_LEAVE_STAGE_ERROR_LOG.NEXTVAL, SUBSTRB(p_batch_id, 1, 64),
         SUBSTRB(ROWIDTOCHAR(p_rowid), 1, 18),
         SUBSTRB(p_doc_no, 1, 64), SUBSTRB(p_emp_no, 1, 32),
         SUBSTRB(p_leave_type, 1, 100), SUBSTRB(p_error, 1, 4000));
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      DECLARE
        v_log_err VARCHAR2(200) := SUBSTR(SQLERRM, 1, 120);
      BEGIN
        ROLLBACK;
        -- 写错误日志本身失败不得反杀主流程；将失败告警持久化到 LEAVE_BATCH.REMARK 保留可观测性
        IF p_batch_id IS NOT NULL THEN
          UPDATE LEAVE_BATCH
             SET REMARK = SUBSTRB(
                            SUBSTRB('STG错误日志写入失败(DOC=' || SUBSTRB(NVL(p_doc_no, 'NULL'), 1, 30) ||
                                    '):' || v_log_err, 1, 200) ||
                            CASE WHEN REMARK IS NOT NULL THEN '; ' || SUBSTRB(REMARK, 1, 290) ELSE '' END,
                            1, 500)
           WHERE BATCH_ID = p_batch_id;
          COMMIT;
        END IF;
        DBMS_OUTPUT.PUT_LINE('pr_log_stage_error 写入失败(已记入LEAVE_BATCH.REMARK): ' || v_log_err);
      EXCEPTION
        WHEN OTHERS THEN
          ROLLBACK;
          DBMS_OUTPUT.PUT_LINE('pr_log_stage_error 兜底写入REMARK亦失败: ' || SUBSTR(SQLERRM, 1, 200));
      END;
  END pr_log_stage_error;

  -- --------------------------------------------------------------------------
  -- 逐日付码派生(71号三分支:查付码配置表 BPM_PAYCODE_CFG)
  -- (函数说明见下方 71号 注释)
  -- 旧版两分支函数已由 71号升级为下方三分支函数
  -- 新函数按日历 DTYPE 三分支取付码,回落链见下
  -- --------------------------------------------------------------------------
  -- 71号:付码三分支(工作日WORKDAY/节假日HOLIDAY/其他非工作日RESTDAY)
  -- 入参 p_workday = 表B WORKDAY_PAYCODE(工作日真实付码)
  --      p_dtype   = 工作日历 vivo_calendardtm.DTYPE
  -- 回落链:HOLIDAY 空→RESTDAY→WORKDAY; RESTDAY 空→WORKDAY; WORKDAY 空→NULL
  FUNCTION pr_paycode_by_dtype(p_workday IN VARCHAR2,
                               p_dtype   IN VARCHAR2) RETURN VARCHAR2 IS
    C_DTYPE_HOLIDAY CONSTANT VARCHAR2(10) := 'HOLI%';   -- 命中客户机 Holiday(全表42行)
    v_rest    BPM_PAYCODE_CFG.RESTDAY_PAYCODE%TYPE;
    v_holiday BPM_PAYCODE_CFG.HOLIDAY_PAYCODE%TYPE;
  BEGIN
    IF p_workday IS NULL THEN
      RETURN NULL;
    END IF;
    IF p_dtype IS NULL OR UPPER(p_dtype) = 'WORK' THEN
      RETURN p_workday;
    END IF;
    BEGIN
      SELECT MAX(m.RESTDAY_PAYCODE), MAX(m.HOLIDAY_PAYCODE)
        INTO v_rest, v_holiday
        FROM BPM_PAYCODE_CFG m
       WHERE TRIM(m.WORKDAY_PAYCODE) = TRIM(p_workday);
    EXCEPTION
      WHEN OTHERS THEN
        v_rest := NULL;
        v_holiday := NULL;
    END;
    IF UPPER(p_dtype) LIKE C_DTYPE_HOLIDAY THEN
      RETURN NVL(v_holiday, NVL(v_rest, p_workday));
    END IF;
    RETURN NVL(v_rest, p_workday);
  END pr_paycode_by_dtype;

  -- --------------------------------------------------------------------------
  -- 插入一条异常明细:标记 EXCEPTION_FLAG='Y' 并记录原因,不进入后续写入(需求3.8)
  -- --------------------------------------------------------------------------
  PROCEDURE pr_insert_exception(p_batch_id   IN VARCHAR2,
                                p_tmp        IN LEAVE_EXTRACT_TMP%ROWTYPE,
                                p_leave_date IN DATE,
                                p_reason     IN VARCHAR2,
                                p_task_type  IN VARCHAR2 DEFAULT PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                                p_ref_id     IN NUMBER DEFAULT NULL,
                                p_calc_basis IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    INSERT INTO LEAVE_DAILY_DETAIL
        (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
         TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
         ORIG_START, ORIG_END, ORIG_DURATION, REF_DETAIL_ID, CALC_BASIS,
         EXCEPTION_FLAG, EXCEPTION_REASON, STATUS)
    VALUES
        (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
         p_tmp.EMPLOYEE_NO, p_leave_date, p_task_type, 1, NULL,
         p_tmp.APPLY_START, p_tmp.APPLY_END, p_tmp.APPLY_DURATION, p_ref_id,
         SUBSTR(p_calc_basis, 1, 4000),
         'Y', SUBSTR(p_reason, 1, 4000), PKG_LEAVE_CONST.C_STATUS_PENDING)
    RETURNING DETAIL_ID INTO g_last_detail_id;
  END pr_insert_exception;

  -- 2026-12-22 经生产 Kronos 实证确认:
  --   1/2 = 白班上半天/下半天; 3/4 = 夜班上半夜/下半夜(如 20:00-05:30)
  FUNCTION pr_slot_kind(p_slot IN VARCHAR2) RETURN NUMBER IS
  BEGIN
    IF TRIM(p_slot) IN ('1', '3') THEN
      RETURN 1;
    ELSIF TRIM(p_slot) IN ('2', '4') THEN
      RETURN 2;
    ELSE
      RETURN NULL;
    END IF;
  END pr_slot_kind;

  -- 班次以 SHIFTASSIGNMNT.shiftstartdate 的归属日为准;休息偏移沿用旧 V3 关系。
  -- 无有效固定休息段的全天单仍可用班次边界;半天单必须取得完整休息段。
  PROCEDURE pr_shift_context(p_employee_no    IN VARCHAR2,
                             p_leave_date     IN DATE,
                             p_need_break     IN BOOLEAN,
                             p_ctx            OUT t_shift_ctx,
                             p_error          OUT VARCHAR2,
                             p_doc_no         IN VARCHAR2 DEFAULT NULL,
                             p_doc_version    IN NUMBER   DEFAULT NULL) IS
    v_break_count NUMBER;
    v_meal_start  NUMBER;
    v_deduction   NUMBER;
    -- 2026-11-19:班次边界来源标记。正常取 SHIFTASSIGNMNT.deletedsw=0;
    -- 查不到或当天班次仍处于未还原切割态时,回退未切割原班快照,便于事后区分口径。
    v_shift_src   VARCHAR2(40) := 'SHIFTASSIGNMNT';
    v_cut_active  NUMBER := 0;
    v_snap_basis  VARCHAR2(4000);
    v_snap_sc     VARCHAR2(64);
    v_snap_s      VARCHAR2(30);
    v_snap_e      VARCHAR2(30);

    PROCEDURE pr_set_basis(p_message IN VARCHAR2 DEFAULT NULL) IS
    BEGIN
      IF p_ctx.shift_start IS NULL THEN
        p_ctx.basis := '"shift":null';
      ELSE
        p_ctx.basis :=
          '"shift_code_id":' || NVL(TO_CHAR(p_ctx.shift_code_id), 'null') ||
          ',"shift_src":"' || v_shift_src || '"' ||
          ',"shift_start":"' || TO_CHAR(p_ctx.shift_start, 'YYYY-MM-DD HH24:MI:SS') ||
          '","shift_end":"' || TO_CHAR(p_ctx.shift_end, 'YYYY-MM-DD HH24:MI:SS') ||
          '","break_start":"' || NVL(TO_CHAR(p_ctx.break_start, 'YYYY-MM-DD HH24:MI:SS'), '') ||
          '","break_end":"' || NVL(TO_CHAR(p_ctx.break_end, 'YYYY-MM-DD HH24:MI:SS'), '') ||
          '","workrule_id":"' || NVL(TO_CHAR(p_ctx.workrule_id), '') ||
          '","workrule":"' || REPLACE(NVL(p_ctx.workrule_name, ''), '"', ' ') || '"';
      END IF;
      IF p_message IS NOT NULL THEN
        p_error := SUBSTR(p_message, 1, 4000);
      END IF;
    END pr_set_basis;
  BEGIN
    -- 2026-12-18 修复(同日修改单「先请半天再改全天/另一半天」及跨批同日二笔半天假):
    --   S05 解析早于 IF3 班次还原,若当天已有未还原的 SHIFT_CUT,
    --   此时 SHIFTASSIGNMNT 里是已切割的残班(如 14:00-18:00),直接读会算错新假起止时段。
    --   先从原 WRITE_PAYCODE 的 CALC_BASIS 快照还原完整未切割班次(shift_code_id/shift_start/shift_end)。
    SELECT COUNT(*) INTO v_cut_active
      FROM LEAVE_DAILY_DETAIL sc
     WHERE sc.EMPLOYEE_NO = p_employee_no
       AND TRUNC(sc.LEAVE_DATE) = TRUNC(p_leave_date)
       AND sc.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
       AND sc.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
       AND NVL(sc.EXCEPTION_FLAG, 'N') = 'N'
       AND NOT EXISTS (
             SELECT 1 FROM LEAVE_DAILY_DETAIL rs
              WHERE rs.EMPLOYEE_NO = sc.EMPLOYEE_NO
                AND TRUNC(rs.LEAVE_DATE) = TRUNC(sc.LEAVE_DATE)
                AND rs.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
                AND rs.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                AND NVL(rs.EXCEPTION_FLAG, 'N') = 'N'
                AND rs.DETAIL_ID > sc.DETAIL_ID
           );

    IF v_cut_active > 0 THEN
      BEGIN
        SELECT x.CALC_BASIS INTO v_snap_basis
          FROM (SELECT d.CALC_BASIS
                  FROM LEAVE_DAILY_DETAIL d
                 WHERE d.EMPLOYEE_NO = p_employee_no
                   AND TRUNC(d.LEAVE_DATE) = TRUNC(p_leave_date)
                   AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                   AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                   AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
                   AND d.CALC_BASIS LIKE '%"shift_start":"%'
                   AND d.CALC_BASIS LIKE '%"shift_end":"%'
                 ORDER BY CASE WHEN d.CALC_BASIS LIKE '%"shift_src":"SHIFTASSIGNMNT"%' THEN 0 ELSE 1 END,
                          d.DETAIL_ID DESC) x
         WHERE ROWNUM = 1;

        v_snap_sc := REGEXP_SUBSTR(v_snap_basis, '"shift_code_id":([0-9]+)', 1, 1, NULL, 1);
        v_snap_s  := REGEXP_SUBSTR(v_snap_basis, '"shift_start":"([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2})"', 1, 1, NULL, 1);
        v_snap_e  := REGEXP_SUBSTR(v_snap_basis, '"shift_end":"([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2})"', 1, 1, NULL, 1);

        IF v_snap_sc IS NOT NULL AND v_snap_s IS NOT NULL AND v_snap_e IS NOT NULL THEN
          p_ctx.shift_code_id := TO_NUMBER(v_snap_sc);
          p_ctx.shift_start   := TO_DATE(v_snap_s, 'YYYY-MM-DD HH24:MI:SS');
          p_ctx.shift_end     := TO_DATE(v_snap_e, 'YYYY-MM-DD HH24:MI:SS');
          v_shift_src         := 'UNCUT_SHIFT_SNAPSHOT';
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          p_ctx.shift_code_id := NULL;
          p_ctx.shift_start   := NULL;
          p_ctx.shift_end     := NULL;
      END;
    END IF;

    IF p_ctx.shift_start IS NULL THEN
    BEGIN
      SELECT shiftcodeid, shiftstartdate, shiftenddate
        INTO p_ctx.shift_code_id, p_ctx.shift_start, p_ctx.shift_end
        FROM (SELECT sa.shiftcodeid, sa.shiftstartdate, sa.shiftenddate
                FROM vp_employeev42 e
                JOIN shiftassignmnt sa
                  ON sa.employeeid = e.personid
                 AND sa.deletedsw = 0
                 AND sa.shifttypeid = 1
               WHERE e.personnum = p_employee_no
                 AND TRUNC(sa.shiftstartdate) = TRUNC(p_leave_date)
                 AND sa.shiftcodeid IS NOT NULL
                 AND sa.shiftstartdate IS NOT NULL
                 AND sa.shiftenddate IS NOT NULL
               ORDER BY sa.shiftstartdate, sa.shiftenddate, sa.shiftcodeid)
       WHERE ROWNUM = 1;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        -- 2026-11-19 兜底(修"先请整天、再改半天"必失败):
        --   v1 整天请假由 M6 隐藏段把原班次置 DELETEDSW=1,而 M4 还原班次在 S09(Step 10),
        --   晚于 S05(Step 5)的派生时点 —— 派生"要班次"、班次却还在 M4 手里,必然转人工。
        --   此处回退取本单据低版本 SHIFT_CUT 明细的切割前快照(SHIFT_BEFORE + ACT_START/ACT_END)
        --   重建班次边界;严格限定同单据/低版本/同员工/同日,别单一律不用,
        --   避免把"真的取消了排班"误判成有班次可用。
        IF p_doc_no IS NOT NULL AND p_doc_version IS NOT NULL THEN
          BEGIN
            SELECT TO_NUMBER(TRIM(x.SHIFT_BEFORE)), x.ACT_START, x.ACT_END
              INTO p_ctx.shift_code_id, p_ctx.shift_start, p_ctx.shift_end
              FROM (SELECT s.SHIFT_BEFORE, d.ACT_START, d.ACT_END
                      FROM LEAVE_DAILY_DETAIL d
                      JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
                     WHERE d.DOC_NO      = p_doc_no
                       AND d.DOC_VERSION < p_doc_version
                       AND d.EMPLOYEE_NO = p_employee_no
                       AND d.LEAVE_DATE  = TRUNC(p_leave_date)
                       AND d.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
                       AND d.EXCEPTION_FLAG = 'N'
                       AND s.SHIFT_BEFORE IS NOT NULL
                       AND REGEXP_LIKE(TRIM(s.SHIFT_BEFORE), '^[0-9]+$')
                       AND d.ACT_START IS NOT NULL
                       AND d.ACT_END   IS NOT NULL
                     ORDER BY d.DOC_VERSION DESC, d.DETAIL_ID DESC) x
             WHERE ROWNUM = 1;
            v_shift_src := 'SHIFT_CUT_SNAPSHOT';
          EXCEPTION
            WHEN NO_DATA_FOUND THEN
              pr_set_basis('未找到当日有效普通班次(SHIFTASSIGNMNT.deletedsw=0,shifttypeid=1),' ||
                           '且本单上一版本无 SHIFT_CUT 班次快照可用');
              RETURN;
          END;
        ELSE
          pr_set_basis('未找到当日有效普通班次(SHIFTASSIGNMNT.deletedsw=0,shifttypeid=1)');
          RETURN;
        END IF;
    END;
    END IF;

    IF p_ctx.shift_end < p_ctx.shift_start
       AND TRUNC(p_ctx.shift_end) = TRUNC(p_ctx.shift_start) THEN
      p_ctx.shift_end := p_ctx.shift_end + 1;
    END IF;
    IF p_ctx.shift_end <= p_ctx.shift_start THEN
      pr_set_basis('排班起止无效:' || TO_CHAR(p_ctx.shift_start, 'YYYY-MM-DD HH24:MI:SS') ||
                   ' 至 ' || TO_CHAR(p_ctx.shift_end, 'YYYY-MM-DD HH24:MI:SS'));
      RETURN;
    END IF;

    SELECT COUNT(DISTINCT dr.deductruleid),
           MIN(dr.fix_meal_start), MIN(dr.amount),
           MIN(wi.name), MIN(ss.workruleid)
      INTO v_break_count, v_meal_start, v_deduction,
           p_ctx.workrule_name, p_ctx.workrule_id
      FROM shiftsegment ss
      JOIN workruleids wi ON wi.workruleid = ss.workruleid
      JOIN workrule wr ON wr.workruleid = ss.workruleid
      JOIN workruledeductmm dm ON dm.effworkruleid = wr.effworkruleid
      JOIN deductrule dr ON dr.deductruleid = dm.deductruleid AND dr.type = 'F'
     WHERE ss.shiftcodeid = p_ctx.shift_code_id
       AND TRUNC(p_leave_date) >= wr.effectivedtm
       AND TRUNC(p_leave_date) < wr.expirationdtm
       AND NVL(dr.amount, 0) <= 0
       -- 2026-11-19:只取餐起落在班次时段内的固定段。
       -- 实测 944119 同时配了 12:15/-1.75h 与 20:00/-1h 两段,
       -- 20:00 在 08:15-18:00 之外(夜间段),不能参与半天边界;
       -- 不过滤会让 v_break_count=2 而直接转人工,整天单因不需要休息段才一直没暴露。
       AND dr.fix_meal_start IS NOT NULL
       AND dr.fix_meal_start >= (p_ctx.shift_start - TRUNC(p_ctx.shift_start)) * 86400
       AND dr.fix_meal_start <= (p_ctx.shift_end   - TRUNC(p_ctx.shift_start)) * 86400;

    IF v_break_count > 1 AND p_need_break THEN
      pr_set_basis('同一班次存在多个固定休息段,当前不支持自动判定半天边界');
      RETURN;
    ELSIF v_break_count = 0 AND p_need_break THEN
      pr_set_basis('未找到有效工作规则的固定休息段(deductrule.type=F)');
      RETURN;
    ELSIF v_break_count = 1 THEN
      p_ctx.break_start := TRUNC(p_ctx.shift_start) + v_meal_start / 86400;
      p_ctx.break_end := TRUNC(p_ctx.shift_start) +
                         (v_meal_start - NVL(v_deduction, 0)) / 86400;
      IF p_ctx.break_start < p_ctx.shift_start THEN
        p_ctx.break_start := p_ctx.break_start + 1;
      END IF;
      IF p_ctx.break_end < p_ctx.shift_start THEN
        p_ctx.break_end := p_ctx.break_end + 1;
      END IF;
      IF p_ctx.break_start <= p_ctx.shift_start
         OR p_ctx.break_start >= p_ctx.shift_end
         OR p_ctx.break_end <= p_ctx.break_start
         OR p_ctx.break_end >= p_ctx.shift_end THEN
        IF p_need_break THEN
          pr_set_basis('固定休息段不在有效班次内部,无法计算半天边界');
          RETURN;
        END IF;
        p_ctx.break_start := NULL;
        p_ctx.break_end := NULL;
      END IF;
    END IF;

    IF p_ctx.workrule_id IS NULL THEN
      SELECT MIN(wi.name), MIN(ss.workruleid)
        INTO p_ctx.workrule_name, p_ctx.workrule_id
        FROM shiftsegment ss
        JOIN workruleids wi ON wi.workruleid = ss.workruleid
        JOIN workrule wr ON wr.workruleid = ss.workruleid
       WHERE ss.shiftcodeid = p_ctx.shift_code_id
         AND TRUNC(p_leave_date) >= wr.effectivedtm
         AND TRUNC(p_leave_date) < wr.expirationdtm;
    END IF;

    pr_set_basis;
  EXCEPTION
    WHEN OTHERS THEN
      pr_set_basis('读取班次/休息段失败:' || SQLERRM);
  END pr_shift_context;

  -- 起止均为日期零点的单据按 V3 槽位计算;单据 DURATION_UNIT=HOUR 不代表真实小时单。
  -- 68号:删 p_rule_id/p_skip_unscheduled 入参,增 p_default_start 供无班次兜底。
  PROCEDURE pr_gen_date_tasks(p_tmp              IN LEAVE_EXTRACT_TMP%ROWTYPE,
                              p_batch_id         IN VARCHAR2,
                              p_paycode          IN VARCHAR2,
                              p_payrule          IN VARCHAR2,
                              p_max_hours        IN NUMBER,
                              p_action           IN NUMBER,
                              p_default_start    IN VARCHAR2,
                              p_skip_holiday     IN VARCHAR2) IS
    v_start_kind NUMBER;
    v_end_kind   NUMBER;
    v_start_sec  NUMBER;   -- 68号:DEFAULT_START 解析出的秒数(无班次兜底用)
    v_days       NUMBER;
    v_day        DATE;
    v_role       VARCHAR2(10);
    v_mode       VARCHAR2(5);
    v_hours      NUMBER;
    v_day_hours  NUMBER;
    v_act_start  DATE;
    v_act_end    DATE;
    v_dtype      vivo_calendardtm.DTYPE%TYPE;
    v_paycode_day VARCHAR2(100);
    v_conflict   NUMBER;
    v_shift      t_shift_ctx;
    v_shift_error VARCHAR2(4000);
    v_basis      VARCHAR2(4000);
    v_slot_basis VARCHAR2(1000);
  BEGIN
    v_start_kind := pr_slot_kind(p_tmp.LEAVE_START_SLOT);
    v_end_kind   := pr_slot_kind(p_tmp.LEAVE_END_SLOT);
    v_slot_basis := '"start_slot_raw":"' ||
                    REPLACE(NVL(p_tmp.LEAVE_START_SLOT, ''), '"', ' ') ||
                    '","end_slot_raw":"' ||
                    REPLACE(NVL(p_tmp.LEAVE_END_SLOT, ''), '"', ' ') ||
                    '","start_slot_kind":' || NVL(TO_CHAR(v_start_kind), 'null') ||
                    ',"end_slot_kind":' || NVL(TO_CHAR(v_end_kind), 'null');

    IF v_start_kind IS NULL OR v_end_kind IS NULL THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '日期型单槽位缺失或不支持(仅识别原始值1/3=前半班,2/4=后半班;0/空值不得猜测),转人工',
                          p_calc_basis => '{"derive":"DATE_SLOT_ERROR",' || v_slot_basis || '}');
      RETURN;
    END IF;
    IF TRUNC(p_tmp.APPLY_START) = TRUNC(p_tmp.APPLY_END)
       AND v_start_kind = 2 AND v_end_kind = 1 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '单日槽位顺序无效:开始为下午、结束为上午,转人工',
                          p_calc_basis => '{"derive":"DATE_SLOT_ERROR",' || v_slot_basis || '}');
      RETURN;
    END IF;
    IF p_max_hours IS NOT NULL AND p_max_hours <= 0 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '假种 MAX_HOURS 配置必须大于0或为空,转人工',
                          p_calc_basis => '{"derive":"DATE_SLOT_ERROR",' || v_slot_basis || '}');
      RETURN;
    END IF;

    v_days := TRUNC(p_tmp.APPLY_END) - TRUNC(p_tmp.APPLY_START) + 1;
    IF v_days < 1 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '申请开始日期晚于结束日期,转人工',
                          p_calc_basis => '{"derive":"DATE_SLOT_ERROR",' || v_slot_basis || '}');
      RETURN;
    END IF;

    v_day := TRUNC(p_tmp.APPLY_START);
    WHILE v_day <= TRUNC(p_tmp.APPLY_END) LOOP
      v_role := CASE
                  WHEN v_days = 1 THEN 'SINGLE'
                  WHEN v_day = TRUNC(p_tmp.APPLY_START) THEN 'FIRST'
                  WHEN v_day = TRUNC(p_tmp.APPLY_END) THEN 'LAST'
                  ELSE 'MIDDLE'
                END;
      v_mode := CASE
                  WHEN v_role = 'SINGLE' AND v_start_kind = 1 AND v_end_kind = 1 THEN 'AM'
                  WHEN v_role = 'SINGLE' AND v_start_kind = 2 AND v_end_kind = 2 THEN 'PM'
                  WHEN v_role = 'FIRST' AND v_start_kind = 2 THEN 'PM'
                  WHEN v_role = 'LAST' AND v_end_kind = 1 THEN 'AM'
                  ELSE 'FULL'
                END;
      v_hours := CASE WHEN v_mode IN ('AM', 'PM') THEN 4 ELSE 8 END;
      v_shift_error := NULL;
      pr_shift_context(p_employee_no => p_tmp.EMPLOYEE_NO,
                       p_leave_date  => v_day,
                       p_need_break  => (v_mode IN ('AM', 'PM')),
                       p_ctx         => v_shift,
                       p_error       => v_shift_error,
                       p_doc_no      => p_tmp.DOC_NO,
                       p_doc_version => p_tmp.DOC_VERSION);
      v_basis := '{"derive":"DATE_SLOT_' || v_mode ||
                 '","day_role":"' || v_role || '",' || v_slot_basis || ',' ||
                 NVL(v_shift.basis, '"shift":null') || '}';

      IF v_shift_error IS NOT NULL AND v_shift.shift_start IS NOT NULL THEN
        -- 有班次但休息段依据不足(非纯无班次):维持转人工,不擅自造时段
        pr_insert_exception(p_batch_id, p_tmp, v_day,
                            '日期型单班次存在但休息段依据不足,规则不匹配转人工:' || v_shift_error,
                            p_calc_basis => v_basis);
      ELSE
        IF v_shift_error IS NOT NULL THEN
          -- 68号:纯无班次(shift_start IS NULL)→按 CHECK_SCHEDULE=Y 语义,
          --       用 DEFAULT_START 推导时段起点,不再"跳过/转人工"(SKIP_UNSCHEDULED 列已删)。
          v_start_sec := 8 * 3600;
          IF p_default_start IS NOT NULL AND LENGTH(p_default_start) = 5
             AND SUBSTR(p_default_start, 3, 1) = ':' THEN
            BEGIN
              v_start_sec := TO_NUMBER(SUBSTR(p_default_start, 1, 2)) * 3600
                           + TO_NUMBER(SUBSTR(p_default_start, 4, 2)) * 60;
              IF TO_NUMBER(SUBSTR(p_default_start, 1, 2)) > 23
                 OR TO_NUMBER(SUBSTR(p_default_start, 4, 2)) > 59 THEN
                v_start_sec := 8 * 3600;
              END IF;
            EXCEPTION
              WHEN OTHERS THEN v_start_sec := 8 * 3600;
            END;
          END IF;
          v_act_start := v_day + v_start_sec / 86400;
          v_basis := SUBSTR(v_basis, 1, LENGTH(v_basis) - 1) ||
                     ',"slot_src":"CONFIG_START"}';
        ELSE
          IF v_mode = 'AM' THEN
            v_act_start := v_shift.shift_start;
            v_act_end   := v_shift.break_start;
          ELSIF v_mode = 'PM' THEN
            v_act_start := v_shift.break_end;
            v_act_end   := v_shift.shift_end;
          ELSE
            v_act_start := v_shift.shift_start;
            v_act_end   := v_shift.shift_end;
          END IF;
        END IF;
        v_day_hours := v_hours;
        IF p_max_hours IS NOT NULL AND v_day_hours > p_max_hours THEN
          v_day_hours := p_max_hours;
        END IF;
        IF v_shift_error IS NOT NULL THEN
          -- 无班次兜底:结束时刻 = 配置起点 + 封顶后时长(与59号小时型口径一致)
          v_act_end := v_act_start + v_day_hours / 24;
        END IF;

        BEGIN
          SELECT MAX(DTYPE) INTO v_dtype FROM vivo_calendardtm
           WHERE TRUNC(CALENDARDTM) = v_day;
        EXCEPTION
          WHEN OTHERS THEN v_dtype := NULL;
        END;
        IF v_dtype IS NULL THEN
          v_dtype := 'Work';
        END IF;
        v_paycode_day := pr_paycode_by_dtype(p_paycode, v_dtype);
        v_basis := SUBSTR(v_basis, 1, LENGTH(v_basis) - 1) ||
                   ',"slot_hours":' || TO_CHAR(v_hours, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,''') ||
                   ',"act_hours":' || TO_CHAR(v_day_hours, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,''') ||
                   ',"payrule":"' || REPLACE(NVL(p_payrule, ''), '"', ' ') ||
                   '","date_type":"' || v_dtype ||
                   '","schedule_src":"SHIFTASSIGNMNT+SHIFTSEGMENT+WORKRULEIDS+WORKRULE+WORKRULEDEDUCTMM+DEDUCTRULE[F]' ||
                   '","batch":"' || p_batch_id || '"}';

        IF v_dtype <> 'Work' AND p_skip_holiday = 'Y' THEN
          pr_insert_exception(p_batch_id, p_tmp, v_day,
                              '配置跳过非工作日(SKIP_HOLIDAY=Y),不执行',
                              p_calc_basis => v_basis);
        ELSE
          SELECT COUNT(*) INTO v_conflict
            FROM LEAVE_DAILY_DETAIL dd
           WHERE dd.EMPLOYEE_NO = p_tmp.EMPLOYEE_NO
             AND dd.LEAVE_DATE = v_day
             AND dd.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
             AND dd.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
             AND dd.EXCEPTION_FLAG = 'N'
             AND dd.ACT_START IS NOT NULL
             -- 修改单同日改时长:同单据低版本是本单取消侧正要撤销的旧申请,
             -- 不算冲突(否则新增侧永远转人工);不同单据号之间的冲突仍按需求3.8拦截
             AND NOT (dd.DOC_NO = p_tmp.DOC_NO
                      AND dd.DOC_VERSION < p_tmp.DOC_VERSION)
             -- 排除已被 CANCEL_PAYCODE 成功撤销的历史写入明细(取消后再请假不算冲突)
             AND NOT EXISTS (
                   SELECT 1 FROM LEAVE_DAILY_DETAIL cc
                    WHERE cc.REF_DETAIL_ID  = dd.DETAIL_ID
                      AND cc.TASK_TYPE      = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                      AND cc.STATUS         = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                      AND cc.EXCEPTION_FLAG = 'N'
                 )
             AND NOT (dd.ACT_END < v_act_start OR dd.ACT_START > v_act_end);
          IF v_conflict > 0 THEN
            pr_insert_exception(p_batch_id, p_tmp, v_day,
                                '同人同日时段冲突:已存在处理成功的付码明细且时段重叠,转人工(需求3.8)',
                                p_calc_basis => v_basis);
          ELSE
            INSERT INTO LEAVE_DAILY_DETAIL
                (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
                 TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
                 ORIG_START, ORIG_END, ORIG_DURATION,
                 ACT_START, ACT_END, ACT_DURATION, CALC_BASIS, STATUS)
            VALUES
                (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
                 p_tmp.EMPLOYEE_NO, v_day,
                 PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE, p_action, v_paycode_day,
                 p_tmp.APPLY_START, p_tmp.APPLY_END, p_tmp.APPLY_DURATION,
                 v_act_start, v_act_end, v_day_hours, SUBSTR(v_basis, 1, 4000),
                 PKG_LEAVE_CONST.C_STATUS_PENDING)
            RETURNING DETAIL_ID INTO g_last_detail_id;
          END IF;
        END IF;
      END IF;
      v_day := v_day + 1;
    END LOOP;
  END pr_gen_date_tasks;

  -- --------------------------------------------------------------------------
  -- 58号【时间段型特殊假期】逐日生成(产假/流产假/难产假/工伤/婚假/丧假/陪产假)
  -- 触发:假种映射 CHECK_SCHEDULE='N' —— 这是一个"时间段假",不是按班次切分的时段假。
  -- 全部参数来自配置表(读配置判断,不写死规则):
  --   起点   = DEFAULT_START (HH24:MI),默认08:00
  --   每日时长= UNIT(增量) 与 MIN_HOURS(下限)取大,再受 MAX_HOURS 封顶;
  --             配置全空时按需求3.11整天 8 小时兜底
  --   跳周末 = SKIP_HOLIDAY='Y' 时,非工作日(日历 DTYPE<>'Work')不生成可执行明细,
  --             留一条异常痕迹(需求3.8 可追溯)
  --   付码   = 工作日/节假日/非工作日按 pr_paycode_by_dtype 派生(71号);产假类多为原付码
  -- 与 M3/M4/M5/M6 完全兼容:产出的仍是 WRITE_PAYCODE 明细,后续取消/还原/切割链路不变。
  -- ⚠ 取消侧(pr_gen_cancel_tasks)照旧按上一版 SUCCESS 明细生成,无需改。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_gen_time_span_tasks(p_tmp           IN LEAVE_EXTRACT_TMP%ROWTYPE,
                                   p_batch_id      IN VARCHAR2,
                                   p_paycode       IN VARCHAR2,
                                   p_payrule       IN VARCHAR2,
                                   p_min_hours     IN NUMBER,
                                   p_inc_hours     IN NUMBER,
                                   p_max_hours     IN NUMBER,
                                   p_default_start IN VARCHAR2,
                                   p_skip_holiday  IN VARCHAR2,
                                   p_action        IN NUMBER) IS
    v_day         DATE;
    v_dtype       vivo_calendardtm.DTYPE%TYPE;
    v_hours       NUMBER;
    v_start_sec   NUMBER;
    v_act_start   DATE;
    v_act_end     DATE;
    v_paycode_day VARCHAR2(100);
    v_basis       VARCHAR2(4000);
    v_conflict    NUMBER;
    v_start_txt   VARCHAR2(5);
    v_ts_shift    t_shift_ctx;
    v_ts_sh_err   VARCHAR2(400);
  BEGIN
    -- 配置合法性:日最大时数配了但<=0 → 需求3.8 规则不匹配转人工
    IF p_max_hours IS NOT NULL AND p_max_hours <= 0 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '时间段假 MAX_HOURS 配置必须大于0或为空,规则不匹配转人工(需求3.8)',
                          p_calc_basis => '{"derive":"TIME_SPAN_CONFIG_ERROR"}');
      RETURN;
    END IF;

    -- 起点:DEFAULT_START 必须形如 HH24:MI,非法则回退 08:00 并留痕在 basis
    v_start_txt := NVL(p_default_start, '08:00');
    BEGIN
      v_start_sec := TO_NUMBER(SUBSTR(v_start_txt, 1, 2)) * 3600
                   + TO_NUMBER(SUBSTR(v_start_txt, 4, 2)) * 60;
      IF LENGTH(v_start_txt) <> 5 OR SUBSTR(v_start_txt, 3, 1) <> ':'
         OR TO_NUMBER(SUBSTR(v_start_txt, 1, 2)) > 23
         OR TO_NUMBER(SUBSTR(v_start_txt, 4, 2)) > 59 THEN
        v_start_sec := 8 * 3600;
      END IF;
    EXCEPTION
      WHEN OTHERS THEN v_start_sec := 8 * 3600;
    END;

    -- 每日时长=max(增量,下限),再按日最大封顶;配置全空→8h(需求3.11整天)
    v_hours := GREATEST(NVL(p_inc_hours, 0), NVL(p_min_hours, 0));
    IF v_hours <= 0 THEN v_hours := 8; END IF;
    IF p_max_hours IS NOT NULL AND v_hours > p_max_hours THEN v_hours := p_max_hours; END IF;

    v_day := TRUNC(p_tmp.APPLY_START);
    WHILE v_day <= TRUNC(p_tmp.APPLY_END) LOOP
      -- 日期属性(工作日历);查不到按工作日防御,与日期型单口径一致
      BEGIN
        SELECT MAX(DTYPE) INTO v_dtype FROM vivo_calendardtm
         WHERE TRUNC(CALENDARDTM) = v_day;
      EXCEPTION
        WHEN OTHERS THEN v_dtype := NULL;
      END;
      v_dtype := NVL(v_dtype, 'Work');

      v_basis := '{"derive":"TIME_SPAN",' ||
                 '"start":"' || v_start_txt ||
                 '","hours":' || TO_CHAR(v_hours, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,''') ||
                 ',"day_role":"FULL",' ||
                 '"date_type":"' || v_dtype ||
                 '","schedule_src":"CONFIG_ONLY[no shift check]",' ||
                 '"payrule":"' || REPLACE(NVL(p_payrule, ''), '"', ' ') ||
                 '","check_schedule":"N"}';

      IF v_dtype <> 'Work' AND NVL(p_skip_holiday, 'N') = 'Y' THEN
        -- 配置跳节假日:不生成可执行明细,留异常痕迹(可追溯,不进后续 Step)
        pr_insert_exception(p_batch_id, p_tmp, v_day,
                            '时间段假配置跳过非工作日(SKIP_HOLIDAY=Y),本日不生成',
                            p_calc_basis => v_basis);
      ELSE
        -- 2026-12-22 修复时间段假(婚假/产假/丧假等)残班问题:
        --   不因无班次阻断(仍保持 CHECK_SCHEDULE='N' 语义),但若员工当日存在真实排班
        --   (如 08:15-18:00 或 07:50-19:50),将 ACT_START/ACT_END 对齐真实班次全段,
        --   确保 M6 切班完整隐藏整班、不遗留 16:00-18:00 鬼影排班。
        v_act_start := v_day + v_start_sec / 86400;
        v_act_end   := v_act_start + v_hours / 24;
        pr_shift_context(p_employee_no => p_tmp.EMPLOYEE_NO,
                         p_leave_date  => v_day,
                         p_need_break  => FALSE,
                         p_ctx         => v_ts_shift,
                         p_error       => v_ts_sh_err,
                         p_doc_no      => p_tmp.DOC_NO,
                         p_doc_version => p_tmp.DOC_VERSION);
        IF v_ts_sh_err IS NULL
           AND v_ts_shift.shift_start IS NOT NULL
           AND v_ts_shift.shift_end   IS NOT NULL THEN
          v_act_start := v_ts_shift.shift_start;
          v_act_end   := v_ts_shift.shift_end;
        END IF;
        v_paycode_day := pr_paycode_by_dtype(p_paycode, v_dtype);

        -- 时段冲突(同人同日已有 SUCCESS 付码明细且时段重叠)→ 需求3.8转人工
        SELECT COUNT(*) INTO v_conflict
          FROM LEAVE_DAILY_DETAIL dd
         WHERE dd.EMPLOYEE_NO = p_tmp.EMPLOYEE_NO
           AND dd.LEAVE_DATE  = v_day
           AND dd.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
           AND dd.STATUS      = PKG_LEAVE_CONST.C_STATUS_SUCCESS
           AND dd.EXCEPTION_FLAG = 'N'
           AND dd.ACT_START IS NOT NULL
           AND NOT (dd.DOC_NO = p_tmp.DOC_NO AND dd.DOC_VERSION < p_tmp.DOC_VERSION)
           -- 排除已被 CANCEL_PAYCODE 成功撤销的历史写入明细(取消后再请假不算冲突)
           AND NOT EXISTS (
                 SELECT 1 FROM LEAVE_DAILY_DETAIL cc
                  WHERE cc.REF_DETAIL_ID  = dd.DETAIL_ID
                    AND cc.TASK_TYPE      = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                    AND cc.STATUS         = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                    AND cc.EXCEPTION_FLAG = 'N'
               )
           AND NOT (dd.ACT_END < v_act_start OR dd.ACT_START > v_act_end);
        IF v_conflict > 0 THEN
          pr_insert_exception(p_batch_id, p_tmp, v_day,
                              '同人同日时段冲突:已存在处理成功的付码明细且时段重叠,转人工(需求3.8)',
                              p_calc_basis => v_basis);
        ELSE
          INSERT INTO LEAVE_DAILY_DETAIL
              (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
               TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
               ORIG_START, ORIG_END, ORIG_DURATION,
               ACT_START, ACT_END, ACT_DURATION, CALC_BASIS, STATUS)
          VALUES
              (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
               p_tmp.EMPLOYEE_NO, v_day,
               PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE, p_action, v_paycode_day,
               p_tmp.APPLY_START, p_tmp.APPLY_END, p_tmp.APPLY_DURATION,
               v_act_start, v_act_end, v_hours, SUBSTR(v_basis, 1, 4000),
               PKG_LEAVE_CONST.C_STATUS_PENDING)
          RETURNING DETAIL_ID INTO g_last_detail_id;
        END IF;
      END IF;
      v_day := v_day + 1;
    END LOOP;
  END pr_gen_time_span_tasks;

  -- --------------------------------------------------------------------------
  -- 为修改/取消单据生成 CANCEL_PAYCODE 任务(需求3.1、3.7)
  -- 取上一版本该单据 SUCCESS 状态的 WRITE_PAYCODE 明细,逐条生成取消任务:
  -- REF_DETAIL_ID 指向原明细,SHIFT_BEFORE 取原明细 SHIFT_AFTER(原班次),
  -- 原/实际时段时长沿用原明细,便于撤销与还原。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_gen_cancel_tasks(p_tmp       IN LEAVE_EXTRACT_TMP%ROWTYPE,
                                p_batch_id  IN VARCHAR2) IS
    v_found BOOLEAN := FALSE;
    CURSOR c_prev IS
      SELECT d.*, s.SHIFT_AFTER AS PREV_SHIFT_AFTER
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
       WHERE d.DOC_NO     = p_tmp.DOC_NO
         AND d.TASK_TYPE  = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
         AND d.STATUS     = PKG_LEAVE_CONST.C_STATUS_SUCCESS
         AND d.EXCEPTION_FLAG = 'N'
         AND d.DOC_VERSION = (
               SELECT MAX(d2.DOC_VERSION)
                 FROM LEAVE_DAILY_DETAIL d2
                WHERE d2.DOC_NO      = p_tmp.DOC_NO
                  AND d2.DOC_VERSION < p_tmp.DOC_VERSION
                  AND d2.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                  AND d2.STATUS      = PKG_LEAVE_CONST.C_STATUS_SUCCESS);
  BEGIN
    FOR d IN c_prev LOOP
      v_found := TRUE;
      INSERT INTO LEAVE_DAILY_DETAIL
          (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
           TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
           ORIG_START, ORIG_END, ORIG_DURATION,
           ACT_START, ACT_END, ACT_DURATION,
           CALC_BASIS, REF_DETAIL_ID, STATUS)
      VALUES
          (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
           d.EMPLOYEE_NO, d.LEAVE_DATE,
           PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE, 1, d.KRONOS_PAYCODE,
           d.ORIG_START, d.ORIG_END, d.ORIG_DURATION,
           d.ACT_START, d.ACT_END, d.ACT_DURATION,
           '{"derive":"' || p_tmp.OPERATION_TYPE || '单派生取消任务","src_detail":' || d.DETAIL_ID || '}',
           d.DETAIL_ID,
           PKG_LEAVE_CONST.C_STATUS_PENDING)
      RETURNING DETAIL_ID INTO g_last_detail_id;

      INSERT INTO LEAVE_TASK_SHIFT_EXT (DETAIL_ID, SHIFT_BEFORE, CREATED_TIME, UPDATED_TIME)
      VALUES (g_last_detail_id, NVL(d.PREV_SHIFT_AFTER, '原班次见原明细' || d.DETAIL_ID), SYSDATE, SYSDATE);
    END LOOP;

    IF NOT v_found THEN
      -- 原申请未成功写入,无可取消对象,按数据缺失转人工(需求3.8)
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '未找到上一版本成功写入的付码明细,无法生成取消任务,转人工(需求3.8)',
                          PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE);
    END IF;
  END pr_gen_cancel_tasks;

  -- --------------------------------------------------------------------------
  -- 为新增(及修改单的 ADD 侧)生成 WRITE_PAYCODE 逐日任务(需求3.2~3.6、3.9~3.11)
  -- --------------------------------------------------------------------------
  PROCEDURE pr_gen_add_tasks(p_tmp      IN LEAVE_EXTRACT_TMP%ROWTYPE,
                             p_batch_id IN VARCHAR2) IS
    v_emp_cnt     NUMBER;
    v_payrule     vp_employeev42.PAYRULENAME%TYPE;  -- 最终工资规则(配置优先,员工视图兜底)
    v_cfg_payrule BPM_PAYCODE_CFG.PAYRULE%TYPE;      -- 58号补:付码配置表工资规则(空则回退员工视图);76号随列回迁表B
    v_paycode     BPM_PAYCODE_CFG.WORKDAY_PAYCODE%TYPE;  -- 67号:工作日真实付码(69号起从表B BPM_PAYCODE_CFG 取)
    v_paycode_day VARCHAR2(100);
    v_max_hours   BPM_PAYCODE_CFG.MAX_HOURS%TYPE;
    -- 68号:配置表精简——删除 SPECIAL_RULE_ID / DURATION_UNIT / SKIP_UNSCHEDULED 三列
    --   · 单位改取暂存行 p_tmp.DURATION_UNIT，空值才按 HOUR 兜底，并校验 HOUR/DAY
    --   · 未排班日不再"跳过/转人工"二选一,统一按 DEFAULT_START 兜底生成时段
    v_skip_holiday     BPM_PAYCODE_CFG.SKIP_HOLIDAY%TYPE;
    -- 58号:特殊假期(时间段型)配置化——是否检查排班/默认起点/最小时数/时数增量
    v_check_sched  BPM_PAYCODE_CFG.CHECK_SCHEDULE%TYPE;
    v_default_start BPM_PAYCODE_CFG.DEFAULT_START%TYPE;
    v_min_hours    BPM_PAYCODE_CFG.MIN_HOURS%TYPE;
    v_inc_hours    BPM_PAYCODE_CFG.UNIT%TYPE;
    v_dtype       vivo_calendardtm.DTYPE%TYPE;
    v_day         DATE;
    v_seg_start   DATE;
    v_seg_end     DATE;
    v_total_hours NUMBER;
    v_days        NUMBER;
    v_day_hours   NUMBER;
    v_act_start   DATE;
    v_act_end     DATE;
    v_conflict    NUMBER;
    v_unit        VARCHAR2(10);
    v_basis       VARCHAR2(4000);
    v_action      NUMBER;
    -- 59号:0.5天粒度——时长按配置粒度规整 + 时段按班次/配置生成
    v_shift       t_shift_ctx;
    v_shift_error VARCHAR2(4000);
    v_start_sec   NUMBER;
    v_slot_src    VARCHAR2(20);
  BEGIN
    -- 需求3.8:数据缺失(申请时段为空)转人工
    IF p_tmp.APPLY_START IS NULL OR p_tmp.APPLY_END IS NULL THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(NVL(p_tmp.APPLY_START, SYSDATE)),
                          '申请时段缺失(APPLY_START/APPLY_END 为空),数据缺失转人工(需求3.8)');
      RETURN;
    END IF;

    -- 2026-12-22 脏数据拦截:起止时间倒挂或申请时长<=0/为空,不得静默丢弃或被 MIN_HOURS 抬升为 0.5h 误写付码
    IF p_tmp.APPLY_START > p_tmp.APPLY_END THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '申请起止时间倒挂(APPLY_START > APPLY_END),异常数据转人工(需求3.8)');
      RETURN;
    END IF;
    IF p_tmp.APPLY_DURATION IS NULL OR p_tmp.APPLY_DURATION <= 0 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '申请时长无效(APPLY_DURATION=' || NVL(TO_CHAR(p_tmp.APPLY_DURATION), 'NULL') ||
                          '),异常数据转人工(需求3.8)');
      RETURN;
    END IF;

    -- 需求3.3:员工存在性及工资规则(员工查不到 → 异常,不生成可执行任务)
    SELECT COUNT(*) INTO v_emp_cnt FROM vp_employeev42 WHERE personnum = p_tmp.EMPLOYEE_NO;
    IF v_emp_cnt = 0 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '员工不存在(vp_employeev42 查不到工号 ' || p_tmp.EMPLOYEE_NO || '),数据缺失转人工(需求3.8)');
      RETURN;
    END IF;
    BEGIN
      SELECT PAYRULENAME INTO v_payrule FROM vp_employeev42
       WHERE personnum = p_tmp.EMPLOYEE_NO AND ROWNUM = 1;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN v_payrule := NULL;
    END;

    -- 需求3.4/3.5:假种映射(映射缺失 → 异常)
    BEGIN
      -- 76号(三列回迁表B):BPM→KRONOS_LEAVE_CODE 查表A(2列),
      --   KRONOS_LEAVE_CODE→付码+配置+PAYRULE/ENABLED 查表B(14列),两表按 KRONOS_LEAVE_CODE 关联。
      --   PAYRULE 配置优先覆盖员工视图;ENABLED 按 KRONOS_LEAVE_CODE 整条停(NVL空=Y)。
      SELECT b.WORKDAY_PAYCODE, b.MAX_HOURS, b.SKIP_HOLIDAY,
             b.CHECK_SCHEDULE, b.DEFAULT_START, b.MIN_HOURS, b.UNIT, b.PAYRULE
        INTO v_paycode, v_max_hours, v_skip_holiday,
             v_check_sched, v_default_start, v_min_hours, v_inc_hours, v_cfg_payrule
        FROM BPM_LEAVE_TYPE_MAP a
        JOIN BPM_PAYCODE_CFG b ON b.KRONOS_LEAVE_CODE = a.KRONOS_LEAVE_CODE
       WHERE a.BPM_LEAVE_NAME = p_tmp.LEAVE_TYPE_BPM
         AND NVL(b.ENABLED, 'Y') = 'Y'
         AND ROWNUM = 1;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                            '假种映射缺失(表A BPM_LEAVE_TYPE_MAP 无 ' || p_tmp.LEAVE_TYPE_BPM ||
                            ' 或表B BPM_PAYCODE_CFG 无对应映射/已停用),规则不匹配转人工(需求3.8)');
        RETURN;
    END;

    -- 58号补:工资规则「配置优先、员工视图兜底」——配置表 PAYRULE 有值则覆盖
    --   vp_employeev42.PAYRULENAME;为空则保留员工视图值(现状兼容,不同员工各自规则)。
    --   值域参考 VP_EMPLOYEEV42.PAYRULENAME(如 CN-工时制/CN-DIR)。
    --   ⚠ M5 写入报文当前不带 payrule(仅留痕 CALC_BASIS),填值不直接改变 Kronos 写卡。
    IF v_cfg_payrule IS NOT NULL THEN
      v_payrule := v_cfg_payrule;
    END IF;

    -- 68号:配置表 DURATION_UNIT 列已删,单位只取暂存行值;空值按 HOUR 兜底
    v_unit   := NVL(p_tmp.DURATION_UNIT, 'HOUR');
    v_action := CASE WHEN p_tmp.OPERATION_TYPE = PKG_LEAVE_CONST.C_OP_MODIFY THEN 2 ELSE 1 END;

    -- 58号【时间段型特殊假期】分流(产假/流产假等 CHECK_SCHEDULE='N'):
    --   不查班次,按配置(DEFAULT_START 起点 + 每日 MIN_HOURS/UNIT,
    --   受 MAX_HOURS 封顶)连续逐自然日生成,跳不跳周末按 SKIP_HOLIDAY 配置。
    --   ⚠ 仅 CHECK_SCHEDULE='N' 命中;其余假种保持原来的日期型/小时型路径,零影响。
    --   异常(如规则矛盾)由新过程内部按需求3.8转人工,不抛错中断整批。
    -- 68号:N 路径语义不变(产假专用);Y(默认)=按班次推导时段,无班次按 DEFAULT_START 兜底。
    IF NVL(v_check_sched, 'Y') = 'N' THEN
      pr_gen_time_span_tasks(p_tmp, p_batch_id, v_paycode, v_payrule,
                             v_min_hours, v_inc_hours, v_max_hours,
                             v_default_start, v_skip_holiday,
                             v_action);
      RETURN;
    END IF;

    -- 68号:日期型单(起止零点)改带 DEFAULT_START 入参,供无班次兜底推导时段
    IF p_tmp.APPLY_START = TRUNC(p_tmp.APPLY_START)
       AND p_tmp.APPLY_END = TRUNC(p_tmp.APPLY_END) THEN
      pr_gen_date_tasks(p_tmp, p_batch_id, v_paycode, v_payrule, v_max_hours,
                        v_action, v_default_start, v_skip_holiday);
      RETURN;
    END IF;

    -- 2026-12-22 修复跨零点单班次误拆:
    --   若请假起止跨 1 个自然日(如 12-10 21:00 ~ 12-11 01:00),且起始日存在跨零点班次
    --   完整覆盖该请假区间(shift_start <= APPLY_START 且 APPLY_END <= shift_end),
    --   则整体归属起始日单条明细(不按零点切成两天,避免次日无班次报错)。
    v_day := TRUNC(p_tmp.APPLY_START);
    DECLARE
      v_loop_end     DATE := TRUNC(p_tmp.APPLY_END);
      v_cross_single BOOLEAN := FALSE;
      -- 2026-12-22 修复多天不等长小时假(如 12-10 13:30 ~ 12-11 17:30 共12h 应拆为 4h+8h,而非均分 6h+6h):
      TYPE t_num_arr IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
      v_w_arr        t_num_arr;
      v_h_arr        t_num_arr;
      v_use_weighted BOOLEAN := FALSE;
      v_day_idx      PLS_INTEGER := 0;
      v_k            PLS_INTEGER;
      v_d_k          DATE;
      v_day_cap      NUMBER;
      v_gran         NUMBER;
      v_wsum         NUMBER := 0;
      v_alloc_sum    NUMBER := 0;
      v_total_units  PLS_INTEGER;
      v_alloc_units  PLS_INTEGER;
      v_remaining_units PLS_INTEGER;
      v_min_units    PLS_INTEGER;
      v_max_units    PLS_INTEGER;
      v_lower_units  PLS_INTEGER;
      v_upper_units  PLS_INTEGER;
      v_target_units PLS_INTEGER;
      v_net_h        NUMBER;
      v_ov_h         NUMBER;
      v_brk_ov       NUMBER;
      v_st_hr        NUMBER;
      v_et_hr        NUMBER;
      v_w_k          NUMBER;
      v_sh_k         t_shift_ctx;
      v_sh_err_k     VARCHAR2(400);
    BEGIN
      IF TRUNC(p_tmp.APPLY_END) = TRUNC(p_tmp.APPLY_START) + 1 THEN
        pr_shift_context(p_employee_no => p_tmp.EMPLOYEE_NO,
                         p_leave_date  => v_day,
                         p_need_break  => FALSE,
                         p_ctx         => v_shift,
                         p_error       => v_shift_error,
                         p_doc_no      => p_tmp.DOC_NO,
                         p_doc_version => p_tmp.DOC_VERSION);
        IF v_shift_error IS NULL
           AND v_shift.shift_start IS NOT NULL
           AND v_shift.shift_end   IS NOT NULL
           AND TRUNC(v_shift.shift_end) > TRUNC(v_shift.shift_start)
           AND p_tmp.APPLY_START >= v_shift.shift_start - 1 / 1440
           AND p_tmp.APPLY_END   <= v_shift.shift_end   + 1 / 1440 THEN
          v_loop_end     := v_day;
          v_cross_single := TRUE;
        END IF;
      END IF;

      -- 计算总时长与天数;多天不等长小时假按每日实际覆盖班次(或标准8h工作日)权重分摊
      IF v_unit = 'DAY' THEN
        v_total_hours := NVL(p_tmp.APPLY_DURATION, 0) * 8;
      ELSE
        v_total_hours := NVL(p_tmp.APPLY_DURATION, 0);
      END IF;
      v_days    := v_loop_end - TRUNC(p_tmp.APPLY_START) + 1;
      v_day_cap := NVL(v_max_hours, 8);
      v_gran    := CASE WHEN v_inc_hours IS NOT NULL AND v_inc_hours > 0 THEN v_inc_hours ELSE 0.5 END;

      IF v_days > 1 AND NOT v_cross_single
         AND v_total_hours > 0
         AND ABS(v_total_hours - v_days * v_day_cap) > 0.01 THEN
        v_wsum := 0;
        FOR k IN 1 .. v_days LOOP
          v_d_k := TRUNC(p_tmp.APPLY_START) + (k - 1);
          IF k > 1 AND k < v_days THEN
            v_w_k := v_day_cap;
          ELSE
            pr_shift_context(p_employee_no => p_tmp.EMPLOYEE_NO,
                             p_leave_date  => v_d_k,
                             p_need_break  => FALSE,
                             p_ctx         => v_sh_k,
                             p_error       => v_sh_err_k,
                             p_doc_no      => p_tmp.DOC_NO,
                             p_doc_version => p_tmp.DOC_VERSION);
            IF v_sh_err_k IS NULL AND v_sh_k.shift_start IS NOT NULL AND v_sh_k.shift_end IS NOT NULL THEN
              v_net_h := (v_sh_k.shift_end - v_sh_k.shift_start) * 24;
              IF v_sh_k.break_start IS NOT NULL AND v_sh_k.break_end IS NOT NULL THEN
                v_net_h := GREATEST(0.5, v_net_h - (v_sh_k.break_end - v_sh_k.break_start) * 24);
              END IF;
              IF k = 1 THEN
                IF p_tmp.APPLY_START <= v_sh_k.shift_start + 5 / 1440 THEN
                  v_w_k := v_day_cap;
                ELSE
                  v_ov_h := GREATEST(0, (v_sh_k.shift_end - GREATEST(p_tmp.APPLY_START, v_sh_k.shift_start)) * 24);
                  v_brk_ov := 0;
                  IF v_sh_k.break_start IS NOT NULL AND v_sh_k.break_end IS NOT NULL THEN
                    v_brk_ov := GREATEST(0, (LEAST(v_sh_k.shift_end, v_sh_k.break_end)
                                           - GREATEST(p_tmp.APPLY_START, v_sh_k.break_start)) * 24);
                  END IF;
                  v_w_k := GREATEST(0.5, LEAST(v_day_cap, (v_ov_h - v_brk_ov) * v_day_cap / GREATEST(v_net_h, 0.5)));
                END IF;
              ELSE
                IF p_tmp.APPLY_END >= v_sh_k.shift_end - 5 / 1440 THEN
                  v_w_k := v_day_cap;
                ELSE
                  v_ov_h := GREATEST(0, (LEAST(p_tmp.APPLY_END, v_sh_k.shift_end) - v_sh_k.shift_start) * 24);
                  v_brk_ov := 0;
                  IF v_sh_k.break_start IS NOT NULL AND v_sh_k.break_end IS NOT NULL THEN
                    v_brk_ov := GREATEST(0, (LEAST(p_tmp.APPLY_END, v_sh_k.break_end)
                                           - GREATEST(v_sh_k.shift_start, v_sh_k.break_start)) * 24);
                  END IF;
                  v_w_k := GREATEST(0.5, LEAST(v_day_cap, (v_ov_h - v_brk_ov) * v_day_cap / GREATEST(v_net_h, 0.5)));
                END IF;
              END IF;
            ELSE
              -- 无班次(如休息日跨天年假):按标准白班 08:00-12:00 / 13:30-17:30 估算首尾权重
              IF k = 1 THEN
                v_st_hr := (p_tmp.APPLY_START - TRUNC(p_tmp.APPLY_START)) * 24;
                IF v_st_hr <= 9.0 THEN
                  v_w_k := v_day_cap;
                ELSIF v_st_hr >= 11.5 THEN
                  v_w_k := GREATEST(0.5, LEAST(v_day_cap, 17.5 - GREATEST(v_st_hr, 13.5)));
                ELSE
                  v_w_k := GREATEST(0.5, LEAST(v_day_cap, (17.5 - v_st_hr) - 1.5));
                END IF;
              ELSE
                v_et_hr := (p_tmp.APPLY_END - TRUNC(p_tmp.APPLY_END)) * 24;
                IF v_et_hr >= 17.0 THEN
                  v_w_k := v_day_cap;
                ELSIF v_et_hr <= 13.5 THEN
                  v_w_k := GREATEST(0.5, LEAST(v_day_cap, LEAST(v_et_hr, 12.0) - 8.0));
                ELSE
                  v_w_k := GREATEST(0.5, LEAST(v_day_cap, (v_et_hr - 8.0) - 1.5));
                END IF;
              END IF;
            END IF;
          END IF;
          v_w_arr(k) := v_w_k;
          v_wsum     := v_wsum + v_w_k;
        END LOOP;

        IF v_wsum > 0 THEN
          v_total_units := ROUND(v_total_hours / v_gran);
          v_min_units := CEIL(NVL(v_min_hours, v_gran) / v_gran);
          v_max_units := FLOOR(v_day_cap / v_gran);
          IF ABS(v_total_hours - v_total_units * v_gran) > 0.01 THEN
            RAISE_APPLICATION_ERROR(-20107,
              '申请总时数不符合配置粒度，无法守恒分摊，转人工');
          END IF;
          IF v_max_units < v_min_units OR v_total_units < v_min_units * v_days THEN
            RAISE_APPLICATION_ERROR(-20108,
              '申请总时数小于逐日最小时数之和，转人工以避免超额分摊');
          END IF;
          v_alloc_units := 0;
          FOR k IN 1 .. v_days - 1 LOOP
            v_remaining_units := v_total_units - v_alloc_units;
            v_lower_units := GREATEST(v_min_units,
              v_remaining_units - v_max_units * (v_days - k));
            v_upper_units := LEAST(v_max_units,
              v_remaining_units - v_min_units * (v_days - k));
            IF v_lower_units > v_upper_units THEN
              RAISE_APPLICATION_ERROR(-20109,
                '申请时数无法满足逐日最小/最大时数约束，转人工');
            END IF;
            v_target_units := ROUND(v_total_units * v_w_arr(k) / v_wsum);
            v_target_units := GREATEST(v_lower_units,
                                       LEAST(v_upper_units, v_target_units));
            v_h_arr(k) := v_target_units * v_gran;
            v_alloc_units := v_alloc_units + v_target_units;
          END LOOP;
          v_remaining_units := v_total_units - v_alloc_units;
          IF v_remaining_units < v_min_units OR v_remaining_units > v_max_units THEN
            RAISE_APPLICATION_ERROR(-20110,
              '最后一天时数超出逐日上下限，转人工以保持申请总量');
          END IF;
          v_h_arr(v_days) := v_remaining_units * v_gran;
          v_use_weighted := TRUE;
        END IF;
      END IF;

    WHILE v_day <= v_loop_end LOOP
      v_day_idx := v_day_idx + 1;
      IF v_cross_single THEN
        v_seg_start := p_tmp.APPLY_START;
        v_seg_end   := p_tmp.APPLY_END;
      ELSE
        v_seg_start := GREATEST(p_tmp.APPLY_START, v_day);
        v_seg_end   := LEAST(p_tmp.APPLY_END, v_day + 1 - 1 / 86400);
      END IF;

      IF v_seg_start <= v_seg_end THEN
        IF v_use_weighted AND v_h_arr.EXISTS(v_day_idx) THEN
          v_day_hours := v_h_arr(v_day_idx);
        ELSE
          v_day_hours := v_total_hours / v_days;
        END IF;

        -- 需求3.4:超过 MAX_HOURS 封顶
        IF v_max_hours IS NOT NULL AND v_day_hours > v_max_hours THEN
          v_day_hours := v_max_hours;
        END IF;

        -- ####################################################################
        -- 59号:0.5 天粒度——时长按配置粒度规整 + 时段按实际班次推导
        --   · 时长:v_day_hours 按 UNIT(粒度)向下取整,不低于 MIN_HOURS,
        --         再受 MAX_HOURS 封顶(上方已封顶一次,此处取整后再封顶一次)
        --   · 时段:先尝试按班次(全天=整班;半天=上午 shift_start~break_start /
        --         下午 break_end~shift_end);无有效班次才回退 DEFAULT_START+时长。
        --   · 向后兼容:HOUR 单位且无班次时,仍从申请起点推导(与已验证场景一致);
        --     DAY 单位整天继续用配置班次,不再写死 08-12/14-18/08-18。
        -- ####################################################################
        IF v_inc_hours IS NOT NULL AND v_inc_hours > 0 THEN
          v_day_hours := FLOOR(v_day_hours / v_inc_hours) * v_inc_hours;
        END IF;
        IF v_min_hours IS NOT NULL AND v_day_hours < v_min_hours THEN
          v_day_hours := v_min_hours;
        END IF;
        IF v_max_hours IS NOT NULL AND v_day_hours > v_max_hours THEN
          v_day_hours := v_max_hours;
        END IF;

        -- 半天/全天判定:以整班净时长为基准,<=一半视为半天,用申请起点落在上午/下午
        pr_shift_context(p_employee_no => p_tmp.EMPLOYEE_NO,
                         p_leave_date  => v_day,
                         p_need_break  => FALSE,
                         p_ctx         => v_shift,
                         p_error       => v_shift_error,
                         p_doc_no      => p_tmp.DOC_NO,
                         p_doc_version => p_tmp.DOC_VERSION);

        IF v_shift_error IS NULL AND v_shift.shift_start IS NOT NULL
           AND v_shift.break_start IS NOT NULL AND v_shift.break_end IS NOT NULL THEN
          -- 2026-12-25 修复 P0: 小时型带精确时刻请假(DURATION_UNIT<>'DAY')不得强行吸附成
          --   整个半天/全天(SHIFT_AM/SHIFT_PM/SHIFT_FULL),否则请 1h/2h/6h 会导致 M6 误隐藏整半天/整天班次;
          --   改为保留实际请假区间并裁齐到班次起止内(APPLY_SPAN),由 M6 按真实区间精准隐藏
          --   (半天假边界紧贴午休时 M6 仍会自动扩吞午休段,零回归)。
          --   仅 DAY 单位(无精确子时段)沿用半天/全天班次推导。
          IF v_unit <> 'DAY' AND v_seg_start IS NOT NULL AND v_seg_end IS NOT NULL
             AND v_seg_end > v_seg_start THEN
            v_act_start := GREATEST(v_seg_start, v_shift.shift_start);
            v_act_end   := LEAST(v_seg_end, v_shift.shift_end);
            IF v_act_end > v_act_start THEN
              v_slot_src := 'APPLY_SPAN';
            ELSE
              -- 请假时刻与班次无交集时保留原始区间,交 M6 安全转人工
              v_act_start := v_seg_start;
              v_act_end   := v_seg_end;
              v_slot_src  := 'APPLY_START';
            END IF;
          ELSIF NVL((v_shift.shift_end - v_shift.shift_start) * 24, 8) > 0
             AND v_day_hours <= NVL((v_shift.shift_end - v_shift.shift_start) * 24, 8) / 2 + 0.001 THEN
            IF v_seg_start < v_shift.break_start THEN
              v_act_start := v_shift.shift_start;
              v_act_end   := v_shift.break_start;
              v_slot_src  := 'SHIFT_AM';
            ELSE
              v_act_start := v_shift.break_end;
              v_act_end   := v_shift.shift_end;
              v_slot_src  := 'SHIFT_PM';
            END IF;
          ELSE
            v_act_start := v_shift.shift_start;
            v_act_end   := v_shift.shift_end;
            v_slot_src  := 'SHIFT_FULL';
          END IF;
        ELSE
          -- 无有效班次:回退配置起点 DEFAULT_START(默认08:00)+时长
          v_start_sec := 8 * 3600;
          IF v_default_start IS NOT NULL AND LENGTH(v_default_start) = 5
             AND SUBSTR(v_default_start, 3, 1) = ':' THEN
            BEGIN
              v_start_sec := TO_NUMBER(SUBSTR(v_default_start, 1, 2)) * 3600
                           + TO_NUMBER(SUBSTR(v_default_start, 4, 2)) * 60;
              IF TO_NUMBER(SUBSTR(v_default_start, 1, 2)) > 23
                 OR TO_NUMBER(SUBSTR(v_default_start, 4, 2)) > 59 THEN
                v_start_sec := 8 * 3600;
              END IF;
            EXCEPTION
              WHEN OTHERS THEN v_start_sec := 8 * 3600;
            END;
          END IF;
          v_act_start := v_day + v_start_sec / 86400;
          v_act_end   := v_act_start + v_day_hours / 24;
          -- 59号口径:HOUR 单位无班次时仍沿用申请起点,保持已验证场景零变化
          IF v_unit <> 'DAY' AND v_seg_start IS NOT NULL THEN
            v_act_start := v_seg_start;
            v_act_end   := v_seg_start + v_day_hours / 24;
            v_slot_src  := 'APPLY_START';
          ELSE
            v_slot_src  := 'CONFIG_START';
          END IF;
        END IF;

        -- 需求3.3:日期属性(工作日历);查不到日历行时按工作日防御处理
        BEGIN
          SELECT MAX(DTYPE) INTO v_dtype FROM vivo_calendardtm WHERE TRUNC(CALENDARDTM) = v_day;
        EXCEPTION
          WHEN OTHERS THEN v_dtype := NULL;
        END;
        IF v_dtype IS NULL THEN
          v_dtype := 'Work';
        END IF;
        v_paycode_day := pr_paycode_by_dtype(v_paycode, v_dtype);

        -- 需求3.8:时段冲突(同人同日已有 SUCCESS 付码明细且时段重叠)转人工
        SELECT COUNT(*) INTO v_conflict
          FROM LEAVE_DAILY_DETAIL dd
         WHERE dd.EMPLOYEE_NO = p_tmp.EMPLOYEE_NO
           AND dd.LEAVE_DATE  = v_day
           AND dd.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
           AND dd.STATUS      = PKG_LEAVE_CONST.C_STATUS_SUCCESS
           AND dd.EXCEPTION_FLAG = 'N'
           AND dd.ACT_START IS NOT NULL
           -- 修改单同日改时长:同单据低版本是本单取消侧正要撤销的旧申请,
           -- 不算冲突(否则新增侧永远转人工);不同单据号之间的冲突仍按需求3.8拦截
           AND NOT (dd.DOC_NO = p_tmp.DOC_NO
                    AND dd.DOC_VERSION < p_tmp.DOC_VERSION)
           -- 排除已被 CANCEL_PAYCODE 成功撤销的历史写入明细(取消后再请假不算冲突)
           AND NOT EXISTS (
                 SELECT 1 FROM LEAVE_DAILY_DETAIL cc
                  WHERE cc.REF_DETAIL_ID  = dd.DETAIL_ID
                    AND cc.TASK_TYPE      = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                    AND cc.STATUS         = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                    AND cc.EXCEPTION_FLAG = 'N'
               )
           AND NOT (dd.ACT_END < v_act_start OR dd.ACT_START > v_act_end);
        IF v_conflict > 0 THEN
          pr_insert_exception(p_batch_id, p_tmp, v_day,
                              '同人同日时段冲突:已存在处理成功的付码明细且时段重叠,转人工(需求3.8)');
        ELSE
          -- 需求3.6:分别保留原始申请时段/时长与实际写入时段/时长
          -- 需求3.3/3.4:CALC_BASIS 记录工资规则/日期属性/排班数据来源/规则ID
          -- 59号:derive/slot_src/粒度留痕,区分新逻辑与已验证的小时单路径
          v_basis := '{"derive":"HOUR_GRAN",' ||
                     '"slot_src":"' || NVL(v_slot_src, 'APPLY_START') ||
                   '","inc_hours":' || NVL(TO_CHAR(v_inc_hours, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,'''), 'null') ||
                   ',"min_hours":' || NVL(TO_CHAR(v_min_hours, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,'''), 'null') ||
                   ',"hours":' || TO_CHAR(v_day_hours, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,''') ||
                     ',"payrule":"' || REPLACE(NVL(v_payrule, ''), '"', ' ') ||
                     '","date_type":"' || v_dtype ||
                     '","schedule_src":"vp_employeev42+vivo_calendardtm+SHIFTASSIGNMNT[F]' ||
                     '","batch":"' || p_batch_id || '"}';
          INSERT INTO LEAVE_DAILY_DETAIL
              (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
               TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
               ORIG_START, ORIG_END, ORIG_DURATION,
               ACT_START, ACT_END, ACT_DURATION,
               CALC_BASIS, STATUS)
          VALUES
              (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
               p_tmp.EMPLOYEE_NO, v_day,
               PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE, v_action, v_paycode_day,
               p_tmp.APPLY_START, p_tmp.APPLY_END, p_tmp.APPLY_DURATION,
               v_act_start, v_act_end, v_day_hours,
               v_basis, PKG_LEAVE_CONST.C_STATUS_PENDING)
          RETURNING DETAIL_ID INTO g_last_detail_id;
        END IF;
      END IF;
      v_day := v_day + 1;
    END LOOP;
    END;
  END pr_gen_add_tasks;

  -- --------------------------------------------------------------------------
  -- sp_load_raw 实现【已废弃,保留仅供参考】——取数改由 Connect + sp_stage_to_raw
  -- --------------------------------------------------------------------------
  PROCEDURE sp_load_raw(p_batch_id IN VARCHAR2) IS
    -- BPM 抽取行集合(动态 SQL BULK COLLECT,包体编译不依赖 dblink)
    TYPE t_bpm_row IS RECORD (
      FBPMDOCSN      VARCHAR2(64),
      APPLYER_NUMBER VARCHAR2(32),
      leave_type     VARCHAR2(100),
      start_time     DATE,
      end_time       DATE,
      duration       NUMBER,
      ISVALID        VARCHAR2(10),
      PUSHNODE       NUMBER,
      SyncCreateDate DATE,
      DOC_VERSION    NUMBER);
    TYPE t_bpm_tab IS TABLE OF t_bpm_row;
    v_rows t_bpm_tab;
    v_cnt  NUMBER := 0;
    v_sql  VARCHAR2(4000);
    -- dblink 缺失专项异常(动态 SQL 运行期才可能出现)
    e_dblink_tab_missing EXCEPTION;                    -- ORA-00942 表/视图不存在(多为 dblink 未建)
    PRAGMA EXCEPTION_INIT(e_dblink_tab_missing, -942);
    e_dblink_undefined   EXCEPTION;                    -- ORA-02019 dblink 名未定义
    PRAGMA EXCEPTION_INIT(e_dblink_undefined, -2019);
  BEGIN
    -- 需求2.3:记录来源单据编号;DOC_VERSION = 同单据按回执时间排序的 ROW_NUMBER;
    -- 动态 SQL 拼接 G_DBLINK(dblink 不存在不影响本包编译)
    v_sql :=
      'SELECT x.FBPMDOCSN, x.APPLYER_NUMBER, x.leave_type, ' ||
      '       x.start_time, x.end_time, x.duration, ' ||
      '       x.ISVALID, x.PUSHNODE, x.SyncCreateDate, x.DOC_VERSION ' ||
      '  FROM (SELECT t.FBPMDOCSN, t.APPLYER_NUMBER, t.leave_type, ' ||
      '               t.start_time, t.end_time, t.duration, ' ||
      '               t.ISVALID, t.PUSHNODE, t2.SyncCreateDate, ' ||
      '               ROW_NUMBER() OVER (PARTITION BY t.FBPMDOCSN ' ||
      '                                   ORDER BY t2.SyncCreateDate) AS DOC_VERSION ' ||
      '          FROM tb_bpmtokronos_leave@' || G_DBLINK || ' t ' ||
      '          JOIN tb_bpmtokronos_processreturn@' || G_DBLINK || ' t2 ' ||
      '            ON t2.fid = t.fheadid ' ||
      '         WHERE t.ticket_type    = 1 ' ||
      '           AND t2.syncbpmflag   = 0 ' ||
      '           AND t2.approveresult = 1 ' ||
      '           AND t2.source        = ''TB_BPMToKronos_Leave'') x ' ||
      ' WHERE NOT EXISTS (SELECT 1 ' ||                  -- 幂等:已入库的 (单据,版本) 不重复插入
      '                     FROM LEAVE_RAW_RECORD r ' ||
      '                    WHERE r.DOC_NO      = x.FBPMDOCSN ' ||
      '                      AND r.DOC_VERSION = x.DOC_VERSION)';
    EXECUTE IMMEDIATE v_sql BULK COLLECT INTO v_rows;

    FOR i IN 1 .. v_rows.COUNT LOOP
      INSERT INTO LEAVE_RAW_RECORD
          (RAW_ID, SOURCE_TYPE, DOC_NO, DOC_VERSION, OPERATION_TYPE,
           EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
           DURATION_UNIT, RAISE_TIME, APPROVE_TIME, IMPORT_BATCH)
      VALUES
          (SEQ_LEAVE_RAW_RECORD.NEXTVAL,
           PKG_LEAVE_CONST.C_SRC_BPM_PUSH,
           v_rows(i).FBPMDOCSN,
           v_rows(i).DOC_VERSION,
           -- 需求3.1:单据识别(推送节点 + 有效标志推导操作类型)
           CASE
             WHEN v_rows(i).PUSHNODE = 1 AND v_rows(i).ISVALID = 'Y' THEN PKG_LEAVE_CONST.C_OP_ADD
             WHEN v_rows(i).ISVALID = 'N'                            THEN PKG_LEAVE_CONST.C_OP_CANCEL
             WHEN v_rows(i).PUSHNODE IN (2, 3)                       THEN PKG_LEAVE_CONST.C_OP_MODIFY
             ELSE NULL
           END,
           v_rows(i).APPLYER_NUMBER,
           v_rows(i).leave_type,
           -- 日期格式字面 'yyyy/mm/dd hh24:mi:ss' 容错归一;
           -- 注:若旧库 start_time/end_time 为分开的日期列+时间列,
           --     请改为 to_date(日期列||' '||时间列,'yyyy/mm/dd hh24:mi:ss') 拼接
           TO_DATE(TO_CHAR(v_rows(i).start_time, 'yyyy/mm/dd hh24:mi:ss'), 'yyyy/mm/dd hh24:mi:ss'),
           TO_DATE(TO_CHAR(v_rows(i).end_time,   'yyyy/mm/dd hh24:mi:ss'), 'yyyy/mm/dd hh24:mi:ss'),
           v_rows(i).duration,
           'HOUR',
           v_rows(i).SyncCreateDate,   -- BPM 侧无独立发起时间列时,以回执创建时间近似
           v_rows(i).SyncCreateDate,   -- 最后审批时间(同日裁决依据,需求3.10)
           p_batch_id);
      v_cnt := v_cnt + 1;
    END LOOP;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_load_raw 批次 ' || p_batch_id || ' 入库 ' || v_cnt || ' 行');
  EXCEPTION
    WHEN e_dblink_tab_missing OR e_dblink_undefined THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20101,
        '未创建 ' || G_DBLINK || ' dblink,请先执行:' ||
        'CREATE DATABASE LINK ' || G_DBLINK ||
        ' CONNECT TO <bpm_user> IDENTIFIED BY <pwd> USING ''<bpm_tns>'';');
    WHEN OTHERS THEN
      ROLLBACK;
      IF g_last_detail_id IS NOT NULL THEN
        pr_log(g_last_detail_id, 'M1_LOAD', PKG_LEAVE_CONST.C_STATUS_FAILED,
               p_batch_id, 0, SQLERRM);
      END IF;
      RAISE;
  END sp_load_raw;

  -- --------------------------------------------------------------------------
  -- 私有函数:多格式日期字符串解析(复用 08 存量迁移脚本 to_dt 的格式表)
  --   yyyy/mm/dd[ hh24:mi:ss[.小数秒]]、yyyy-mm-dd[ hh24:mi:ss[.小数秒]]
  --   DATE 仅精确到秒,转换时去掉小数秒;兜底 TO_DATE 依赖 NLS
  -- 【PLS-00231 教训】本函数只能在 PL/SQL 赋值中调用,
  --   禁止出现在任何 SQL(含 WHERE/ORDER BY/INSERT)中
  -- --------------------------------------------------------------------------
  FUNCTION fn_to_dt(p_str IN VARCHAR2) RETURN DATE IS
  BEGIN
    IF p_str IS NULL THEN
      RETURN NULL;
    ELSIF REGEXP_LIKE(p_str, '^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}(\.\d+)?$') THEN
      RETURN TO_DATE(SUBSTR(p_str, 1, 19), 'yyyy/mm/dd hh24:mi:ss');
    ELSIF REGEXP_LIKE(p_str, '^\d{4}/\d{2}/\d{2}$') THEN
      RETURN TO_DATE(p_str, 'yyyy/mm/dd');
    ELSIF REGEXP_LIKE(p_str, '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(\.\d+)?$') THEN
      RETURN TO_DATE(SUBSTR(p_str, 1, 19), 'yyyy-mm-dd hh24:mi:ss');
    ELSIF REGEXP_LIKE(p_str, '^\d{4}-\d{2}-\d{2}$') THEN
      RETURN TO_DATE(p_str, 'yyyy-mm-dd');
    ELSE
      RAISE_APPLICATION_ERROR(-20041,
        '不支持的日期格式:' || SUBSTR(p_str, 1, 50));
    END IF;
  END fn_to_dt;

  -- --------------------------------------------------------------------------
  -- sp_stage_to_raw 实现:见包头注释(M1 Connect 方案,替代 sp_load_raw)
  -- 2026-12-22 升级(支持 BPM「一单多人 / 同人多假种」及修改单删人自动取消):
  --   1. DOC_NO 统一按「FBPMDOCSN#APPLYER_NUMBER#LEAVE_TYPE_BPM」拆分为人×假种独立键
  --      (同快照内同人同假种多段再拼 #MMDDHH24MI),原 BPM 单号存入 MAP_DOC_NO;
  --   2. 修改单(PUSHNODE IN ('2','3') AND ISVALID='Y')按全量快照语义处理:
  --      · 新增人员(无历史有效版)自动降级为 ADD,不再误报无上版本;
  --      · 未变更人员(假种/起止/时长/槽位全一致)直接跳过,避免无谓删卡重写;
  --      · 被删人员(同 MAP_DOC_NO 历史有效但不在本轮快照中)自动补插 CANCEL 记录。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_stage_to_raw(p_batch_id IN VARCHAR2) IS
    v_scan        NUMBER := 0;
    v_insert      NUMBER := 0;
    v_skip        NUMBER := 0;
    v_auto_cancel NUMBER := 0;
    v_err         NUMBER := 0;
    v_dup         NUMBER;
    v_version     NUMBER;
    v_start       DATE;
    v_end         DATE;
    v_app         DATE;
    v_op          VARCHAR2(10);
    v_bpm_doc     VARCHAR2(64);
    v_emp_no      VARCHAR2(32);
    v_lt_key      VARCHAR2(30);
    v_doc_no      VARCHAR2(64);
    v_doc_candidate VARCHAR2(4000);
    v_app_key     VARCHAR2(20);

    v_has_prev    BOOLEAN;
    v_prev_ver    NUMBER;
    v_prev_op     VARCHAR2(10);
    v_prev_lt     VARCHAR2(100);
    v_prev_s      DATE;
    v_prev_e      DATE;
    v_prev_dur    NUMBER(8,2);
    v_prev_unit   VARCHAR2(10);
    v_prev_ss     VARCHAR2(2);
    v_prev_es     VARCHAR2(2);
    v_prev_app    DATE;

    TYPE t_date_map IS TABLE OF DATE INDEX BY VARCHAR2(64);
    TYPE t_flag_map IS TABLE OF CHAR(1) INDEX BY VARCHAR2(200);
    v_mod_docs    t_date_map;
    v_mod_seen    t_flag_map;
    v_can_docs    t_date_map;
    v_key_doc     VARCHAR2(64);
    v_latest_app  DATE;

    CURSOR c_stg IS
      SELECT s.ROWID AS stg_rowid,
             s.FBPMDOCSN, s.MAPBPMDOCSN, s.APPLYER_NUMBER, s.LEAVE_TYPE_BPM,
              s.START_TIME, s.END_TIME, s.DURATION, s.DURATION_UNIT,
              s.PUSHNODE, s.ISVALID,
             s.LEAVESTARTTIMESLOT, s.LEAVEENDTIMESLOT, s.APPROVE_TIME,
             COUNT(*) OVER (
               PARTITION BY TRIM(s.FBPMDOCSN),
                            TRIM(s.APPLYER_NUMBER),
                            TRIM(s.LEAVE_TYPE_BPM),
                            s.APPROVE_TIME
             ) AS same_key_cnt
        FROM BPM_LEAVE_STG s
       ORDER BY s.APPROVE_TIME NULLS LAST,
                s.FBPMDOCSN,
                CASE WHEN s.ISVALID = 'N' THEN 3
                     WHEN s.PUSHNODE IN ('2', '3') THEN 2
                     ELSE 1 END,
                s.APPLYER_NUMBER,
                s.LEAVE_TYPE_BPM,
                s.START_TIME;
  BEGIN
    FOR r IN c_stg LOOP
      v_scan := v_scan + 1;
      SAVEPOINT sp_stg_row;
      BEGIN
        IF r.ISVALID = 'N' THEN
          v_op := PKG_LEAVE_CONST.C_OP_CANCEL;
        ELSIF r.PUSHNODE IN ('2', '3') THEN
          v_op := PKG_LEAVE_CONST.C_OP_MODIFY;
        ELSE
          v_op := PKG_LEAVE_CONST.C_OP_ADD;
        END IF;

        v_start   := fn_to_dt(r.START_TIME);
        v_end     := fn_to_dt(r.END_TIME);
        v_app     := fn_to_dt(r.APPROVE_TIME);
        v_bpm_doc := TRIM(r.FBPMDOCSN);
        v_emp_no  := TRIM(r.APPLYER_NUMBER);
        v_lt_key  := SUBSTR(REPLACE(TRIM(NVL(r.LEAVE_TYPE_BPM, 'NA')), '#', '_'), 1, 20);

        IF r.same_key_cnt > 1 AND v_start IS NOT NULL THEN
          v_doc_candidate := v_bpm_doc || '#' || v_emp_no || '#' ||
                             SUBSTR(v_lt_key, 1, 10) || '#' || TO_CHAR(v_start, 'MMDDHH24MI');
        ELSE
          v_doc_candidate := v_bpm_doc || '#' || v_emp_no || '#' || v_lt_key;
        END IF;
        IF LENGTHB(v_doc_candidate) > 64 THEN
          RAISE_APPLICATION_ERROR(-20104,
            '组合DOC_NO超过64字节，转人工以避免截断碰撞，BPM单号=' ||
            SUBSTR(v_bpm_doc, 1, 40));
        END IF;
        v_doc_no := v_doc_candidate;
        IF r.DURATION_UNIT IS NOT NULL AND
           UPPER(TRIM(r.DURATION_UNIT)) NOT IN ('HOUR', 'DAY') THEN
          RAISE_APPLICATION_ERROR(-20105,
            '非法DURATION_UNIT:' || SUBSTR(r.DURATION_UNIT, 1, 20));
        END IF;

        v_app_key := NVL(TO_CHAR(v_app, 'YYYYMMDDHH24MISS'), 'NULL');

        -- 先登记本轮快照成员(无论下方是否跳过,都要确保被留用人员不被误判为删人)
        IF r.ISVALID = 'Y' AND r.PUSHNODE IN ('2', '3') THEN
          IF NOT v_mod_docs.EXISTS(v_bpm_doc)
             OR (v_app IS NOT NULL AND (v_mod_docs(v_bpm_doc) IS NULL OR v_app > v_mod_docs(v_bpm_doc))) THEN
            v_mod_docs(v_bpm_doc) := v_app;
          END IF;
          v_mod_seen(v_bpm_doc || '|' || v_app_key || '|' || v_doc_no) := 'Y';
        ELSIF r.ISVALID = 'N' THEN
          IF NOT v_can_docs.EXISTS(v_bpm_doc)
             OR (v_app IS NOT NULL AND (v_can_docs(v_bpm_doc) IS NULL OR v_app > v_can_docs(v_bpm_doc))) THEN
            v_can_docs(v_bpm_doc) := v_app;
          END IF;
        END IF;

        -- 查询该人×假种的最新历史版本
        v_has_prev := FALSE;
        v_prev_ver := 0;
        v_prev_app := NULL;
        BEGIN
          SELECT DOC_VERSION, OPERATION_TYPE, LEAVE_TYPE_BPM,
                 APPLY_START, APPLY_END, APPLY_DURATION, DURATION_UNIT,
                 LEAVE_START_SLOT, LEAVE_END_SLOT, APPROVE_TIME
            INTO v_prev_ver, v_prev_op, v_prev_lt,
                 v_prev_s, v_prev_e, v_prev_dur, v_prev_unit,
                 v_prev_ss, v_prev_es, v_prev_app
            FROM (SELECT DOC_VERSION, OPERATION_TYPE, LEAVE_TYPE_BPM,
                         APPLY_START, APPLY_END, APPLY_DURATION, DURATION_UNIT,
                         LEAVE_START_SLOT, LEAVE_END_SLOT, APPROVE_TIME
                    FROM LEAVE_RAW_RECORD
                   WHERE DOC_NO = v_doc_no
                   ORDER BY DOC_VERSION DESC)
           WHERE ROWNUM = 1;
          v_has_prev := TRUE;
        EXCEPTION
          WHEN NO_DATA_FOUND THEN
            v_has_prev := FALSE;
            v_prev_ver := 0;
        END;

        -- 2026-12-22 修复 S01 5天滚动重拉复活已取消修改单 Bug:
        --   必须在 MODIFY->ADD 降级之前完成两道幂等闸门:
        --   1) 同一 (DOC_NO, APPROVE_TIME) 无论曾落库为 ADD/MODIFY/CANCEL 均跳过;
        --   2) 早于库内最新 APPROVE_TIME 的历史旧快照(如已取消单据的第2天修改快照)直接跳过。
        SELECT COUNT(*) INTO v_dup
          FROM LEAVE_RAW_RECORD
         WHERE DOC_NO = v_doc_no
           AND (APPROVE_TIME = v_app OR (APPROVE_TIME IS NULL AND v_app IS NULL));
        IF v_dup > 0
           OR (v_has_prev AND v_prev_app IS NOT NULL AND v_app IS NOT NULL AND v_app < v_prev_app) THEN
          v_skip := v_skip + 1;
          DELETE FROM BPM_LEAVE_STG WHERE ROWID = r.stg_rowid;
          CONTINUE;
        END IF;

        -- 修改单全量快照智能归一:
        --   1) 本人在历史中无有效记录(新加入或曾取消) -> 按 ADD 处理
        --   2) 本人内容与上一有效版完全一致 -> 跳过,不重复折腾 Kronos
        IF v_op = PKG_LEAVE_CONST.C_OP_MODIFY THEN
          IF (NOT v_has_prev) OR v_prev_op = PKG_LEAVE_CONST.C_OP_CANCEL THEN
            v_op := PKG_LEAVE_CONST.C_OP_ADD;
          ELSIF NVL(TRIM(v_prev_lt), '~') = NVL(TRIM(r.LEAVE_TYPE_BPM), '~')
            AND NVL(v_prev_s, DATE '1900-01-01') = NVL(v_start, DATE '1900-01-01')
            AND NVL(v_prev_e, DATE '1900-01-01') = NVL(v_end, DATE '1900-01-01')
            AND NVL(v_prev_dur, -1) = NVL(r.DURATION, -1)
            AND NVL(UPPER(TRIM(v_prev_unit)), 'HOUR') =
                NVL(UPPER(TRIM(r.DURATION_UNIT)), 'HOUR')
            AND NVL(TRIM(v_prev_ss), '~') = NVL(TRIM(r.LEAVESTARTTIMESLOT), '~')
            AND NVL(TRIM(v_prev_es), '~') = NVL(TRIM(r.LEAVEENDTIMESLOT), '~') THEN
            v_skip := v_skip + 1;
            DELETE FROM BPM_LEAVE_STG WHERE ROWID = r.stg_rowid;
            CONTINUE;
          END IF;
        END IF;

        v_version := v_prev_ver + 1;

        INSERT INTO LEAVE_RAW_RECORD
            (RAW_ID, SOURCE_TYPE, DOC_NO, DOC_VERSION, OPERATION_TYPE,
             EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
             DURATION_UNIT, LEAVE_START_SLOT, LEAVE_END_SLOT,
             APPROVE_TIME, MAP_DOC_NO, IMPORT_BATCH)
        VALUES
            (SEQ_LEAVE_RAW_RECORD.NEXTVAL,
             PKG_LEAVE_CONST.C_SRC_BPM_PUSH,
             v_doc_no,
             v_version,
             v_op,
             v_emp_no,
             r.LEAVE_TYPE_BPM,
             v_start,
             v_end,
             r.DURATION,
             NVL(UPPER(TRIM(r.DURATION_UNIT)), 'HOUR'),
             r.LEAVESTARTTIMESLOT,
             r.LEAVEENDTIMESLOT,
             v_app,
             v_bpm_doc,
             p_batch_id);

        DELETE FROM BPM_LEAVE_STG WHERE ROWID = r.stg_rowid;
        v_insert := v_insert + 1;
      EXCEPTION
        WHEN OTHERS THEN
          ROLLBACK TO sp_stg_row;
          v_err := v_err + 1;
          pr_log_stage_error(p_batch_id, r.stg_rowid, r.FBPMDOCSN,
                             r.APPLYER_NUMBER, r.LEAVE_TYPE_BPM, SQLERRM);
          DBMS_OUTPUT.PUT_LINE('sp_stage_to_raw 行异常跳过 DOC=' ||
                               NVL(r.FBPMDOCSN, 'NULL') || ' EMP=' ||
                               NVL(r.APPLYER_NUMBER, 'NULL') || ' ERR=' || SUBSTR(SQLERRM, 1, 200));
      END;
    END LOOP;

    -- 单行脏数据已通过 ROLLBACK TO sp_stg_row 隔离并由自治事务写入 LEAVE_STAGE_ERROR_LOG，
    -- 不做整批回滚，避免单条脏数据连坐阻断全批正常请假单。

    -- ------------------------------------------------------------------------
    -- Phase 2: 修改单全量快照差集 -> 自动给「被删除的人员/假种行」补插 CANCEL
    -- ------------------------------------------------------------------------
    v_key_doc := v_mod_docs.FIRST;
    WHILE v_key_doc IS NOT NULL LOOP
      v_latest_app := v_mod_docs(v_key_doc);
      v_app_key    := NVL(TO_CHAR(v_latest_app, 'YYYYMMDDHH24MISS'), 'NULL');

      FOR p IN (
        SELECT r1.DOC_NO, r1.DOC_VERSION, r1.EMPLOYEE_NO, r1.LEAVE_TYPE_BPM,
               r1.APPLY_START, r1.APPLY_END, r1.APPLY_DURATION,
               r1.DURATION_UNIT, r1.LEAVE_START_SLOT, r1.LEAVE_END_SLOT
          FROM LEAVE_RAW_RECORD r1
         WHERE r1.MAP_DOC_NO = v_key_doc
           AND r1.DOC_VERSION = (
                 SELECT MAX(r2.DOC_VERSION)
                   FROM LEAVE_RAW_RECORD r2
                  WHERE r2.DOC_NO = r1.DOC_NO
               )
           AND r1.OPERATION_TYPE <> PKG_LEAVE_CONST.C_OP_CANCEL
      ) LOOP
        IF NOT v_mod_seen.EXISTS(v_key_doc || '|' || v_app_key || '|' || p.DOC_NO) THEN
          SELECT COUNT(*) INTO v_dup
            FROM LEAVE_RAW_RECORD
           WHERE DOC_NO         = p.DOC_NO
             AND OPERATION_TYPE = PKG_LEAVE_CONST.C_OP_CANCEL
             AND (APPROVE_TIME = v_latest_app OR (APPROVE_TIME IS NULL AND v_latest_app IS NULL));
          IF v_dup = 0 THEN
            INSERT INTO LEAVE_RAW_RECORD
                (RAW_ID, SOURCE_TYPE, DOC_NO, DOC_VERSION, OPERATION_TYPE,
                 EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
                 DURATION_UNIT, LEAVE_START_SLOT, LEAVE_END_SLOT,
                 APPROVE_TIME, MAP_DOC_NO, IMPORT_BATCH)
            VALUES
                (SEQ_LEAVE_RAW_RECORD.NEXTVAL,
                 PKG_LEAVE_CONST.C_SRC_BPM_PUSH,
                 p.DOC_NO,
                 p.DOC_VERSION + 1,
                 PKG_LEAVE_CONST.C_OP_CANCEL,
                 p.EMPLOYEE_NO,
                 p.LEAVE_TYPE_BPM,
                 p.APPLY_START,
                 p.APPLY_END,
                 p.APPLY_DURATION,
                 NVL(p.DURATION_UNIT, 'HOUR'),
                 p.LEAVE_START_SLOT,
                 p.LEAVE_END_SLOT,
                 v_latest_app,
                 v_key_doc,
                 p_batch_id);
            v_auto_cancel := v_auto_cancel + 1;
          END IF;
        END IF;
      END LOOP;

      v_key_doc := v_mod_docs.NEXT(v_key_doc);
    END LOOP;

    -- ------------------------------------------------------------------------
    -- Phase 3: 整单取消(ISVALID='N')兜底 -> 同 MAP_DOC_NO 下其余在途行一并 CANCEL
    -- ------------------------------------------------------------------------
    v_key_doc := v_can_docs.FIRST;
    WHILE v_key_doc IS NOT NULL LOOP
      v_latest_app := v_can_docs(v_key_doc);
      FOR p IN (
        SELECT r1.DOC_NO, r1.DOC_VERSION, r1.EMPLOYEE_NO, r1.LEAVE_TYPE_BPM,
               r1.APPLY_START, r1.APPLY_END, r1.APPLY_DURATION,
               r1.DURATION_UNIT, r1.LEAVE_START_SLOT, r1.LEAVE_END_SLOT
          FROM LEAVE_RAW_RECORD r1
         WHERE r1.MAP_DOC_NO = v_key_doc
           AND r1.DOC_VERSION = (
                 SELECT MAX(r2.DOC_VERSION)
                   FROM LEAVE_RAW_RECORD r2
                  WHERE r2.DOC_NO = r1.DOC_NO
               )
           AND r1.OPERATION_TYPE <> PKG_LEAVE_CONST.C_OP_CANCEL
      ) LOOP
        SELECT COUNT(*) INTO v_dup
          FROM LEAVE_RAW_RECORD
         WHERE DOC_NO         = p.DOC_NO
           AND OPERATION_TYPE = PKG_LEAVE_CONST.C_OP_CANCEL
           AND (APPROVE_TIME = v_latest_app OR (APPROVE_TIME IS NULL AND v_latest_app IS NULL));
        IF v_dup = 0 THEN
          INSERT INTO LEAVE_RAW_RECORD
              (RAW_ID, SOURCE_TYPE, DOC_NO, DOC_VERSION, OPERATION_TYPE,
               EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
               DURATION_UNIT, LEAVE_START_SLOT, LEAVE_END_SLOT,
               APPROVE_TIME, MAP_DOC_NO, IMPORT_BATCH)
          VALUES
              (SEQ_LEAVE_RAW_RECORD.NEXTVAL,
               PKG_LEAVE_CONST.C_SRC_BPM_PUSH,
               p.DOC_NO,
               p.DOC_VERSION + 1,
               PKG_LEAVE_CONST.C_OP_CANCEL,
               p.EMPLOYEE_NO,
               p.LEAVE_TYPE_BPM,
               p.APPLY_START,
               p.APPLY_END,
               p.APPLY_DURATION,
               NVL(p.DURATION_UNIT, 'HOUR'),
               p.LEAVE_START_SLOT,
               p.LEAVE_END_SLOT,
               v_latest_app,
               v_key_doc,
               p_batch_id);
          v_auto_cancel := v_auto_cancel + 1;
        END IF;
      END LOOP;

      v_key_doc := v_can_docs.NEXT(v_key_doc);
    END LOOP;

    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_stage_to_raw 批次 ' || p_batch_id ||
                         ' 扫描 ' || v_scan || ' / 插入 ' || v_insert ||
                         ' / 跳过 ' || v_skip || ' / 自动补取消 ' || v_auto_cancel ||
                         ' / 行异常保留在STG ' || v_err);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20102,
        'sp_stage_to_raw 处理失败,已整体回滚:' || SQLERRM);
  END sp_stage_to_raw;

  -- --------------------------------------------------------------------------
  -- sp_import_raw 实现:见包头注释
  -- --------------------------------------------------------------------------
  PROCEDURE sp_import_raw(p_doc_no          IN VARCHAR2,
                          p_operation_type  IN VARCHAR2,
                          p_employee_no     IN VARCHAR2,
                          p_leave_type_bpm  IN VARCHAR2,
                          p_apply_start     IN DATE,
                          p_apply_end       IN DATE,
                          p_apply_duration  IN NUMBER,
                          p_duration_unit   IN VARCHAR2,
                          p_approve_time    IN DATE,
                          p_leave_start_slot IN VARCHAR2,
                          p_leave_end_slot   IN VARCHAR2) IS
    v_version NUMBER;
  BEGIN
    -- 参数校验:操作类型非法 / 时段起>止 → 应用错误(需求2.2)
    IF p_operation_type NOT IN (PKG_LEAVE_CONST.C_OP_ADD,
                                PKG_LEAVE_CONST.C_OP_CANCEL,
                                PKG_LEAVE_CONST.C_OP_MODIFY) THEN
      RAISE_APPLICATION_ERROR(-20001,
        '非法操作类型:' || p_operation_type || ',仅支持 ADD/CANCEL/MODIFY');
    END IF;
    IF p_apply_start IS NOT NULL AND p_apply_end IS NOT NULL
       AND p_apply_start > p_apply_end THEN
      RAISE_APPLICATION_ERROR(-20002, '申请时段起大于止,请检查参数');
    END IF;

    -- 需求2.3:支持同一单据多版本,版本 = 现有最大版本 + 1
    SELECT NVL(MAX(DOC_VERSION), 0) + 1
      INTO v_version
      FROM LEAVE_RAW_RECORD
     WHERE DOC_NO = p_doc_no;

    INSERT INTO LEAVE_RAW_RECORD
        (RAW_ID, SOURCE_TYPE, DOC_NO, DOC_VERSION, OPERATION_TYPE,
         EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
         DURATION_UNIT, LEAVE_START_SLOT, LEAVE_END_SLOT, APPROVE_TIME, IMPORT_BATCH)
    VALUES
        (SEQ_LEAVE_RAW_RECORD.NEXTVAL,
         PKG_LEAVE_CONST.C_SRC_MANUAL_IMPORT,
         p_doc_no, v_version, p_operation_type,
         p_employee_no, p_leave_type_bpm, p_apply_start, p_apply_end, p_apply_duration,
         p_duration_unit, p_leave_start_slot, p_leave_end_slot,
         NVL(p_approve_time, SYSDATE),
         'MANUAL_' || TO_CHAR(SYSTIMESTAMP, 'yyyymmddhh24missff3'));
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_import_raw;

  -- --------------------------------------------------------------------------
  -- sp_import_raw_batch 实现:见包头注释
  -- staging 表(不在本次 DDL 范围,启用批量导入前请创建):
  --   CREATE TABLE LEAVE_IMPORT_STG (
  --     STG_ID NUMBER PRIMARY KEY, STG_BATCH VARCHAR2(64),
  --     PROCESSED_FLAG CHAR(1) DEFAULT 'N', PROCESSED_TIME DATE,
  --     ERROR_MESSAGE VARCHAR2(4000),
  --     DOC_NO VARCHAR2(120), OPERATION_TYPE VARCHAR2(10),
  --     EMPLOYEE_NO VARCHAR2(64), LEAVE_TYPE_BPM VARCHAR2(120),
  --     APPLY_START VARCHAR2(30), APPLY_END VARCHAR2(30), APPLY_DURATION VARCHAR2(30),
  --     DURATION_UNIT VARCHAR2(10) DEFAULT 'HOUR', APPROVE_TIME VARCHAR2(30),
  --     LEAVE_START_SLOT VARCHAR2(2), LEAVE_END_SLOT VARCHAR2(2));
  -- 已存在的 LEAVE_IMPORT_STG 由 10_DDL_请假日时段修正.sql 补充槽位列。
  -- 2026-11-26 口径:
  --   三个日期列必须是 VARCHAR2(30) 存原始文本,由本包 fn_to_dt 转换
  --   (WIM 直接写 DATE 列会把 2026/12/01 隐式转换改写成 2169/10/12)。
  --   导入模板只映射 10 列(STG_BATCH / DURATION_UNIT 已从模板删除):
  --   STG_BATCH 留空 → 调 sp_import_raw_batch 不传参即可;
  --   DURATION_UNIT 留空 → 列默认 'HOUR',游标里再 NVL 兜底。
  -- 用动态 SQL 访问:staging 表不存在不影响本包编译。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_import_raw_batch(p_batch_id IN VARCHAR2 DEFAULT NULL) IS
    TYPE t_stg_row IS RECORD (
      stg_id           NUMBER,
      doc_no           VARCHAR2(120),
      operation_type   VARCHAR2(40),
      employee_no      VARCHAR2(64),
      leave_type_bpm   VARCHAR2(120),
      apply_start      VARCHAR2(30),  -- 2026-11-26 改:STG 改字符串存原始文本
      apply_end        VARCHAR2(30),  --   由 fn_to_dt 包内转换,避开 DATE 隐式转换
      apply_duration   VARCHAR2(30),  -- 2026-11-26 改:字符串接收,落 RAW 前 TO_NUMBER
      duration_unit    VARCHAR2(40),
      approve_time     VARCHAR2(30),  -- 2026-11-26 改:字符串接收
      leave_start_slot VARCHAR2(40),
      leave_end_slot   VARCHAR2(40));
    v_stg  t_stg_row;
    c_stg  SYS_REFCURSOR;
    v_sql  VARCHAR2(2000);
    v_rows PLS_INTEGER := 0;
  BEGIN
    -- 2026-11-26 改:导入模板已删除 STG_BATCH / DURATION_UNIT 两列
    --   · STG_BATCH 不再由文件携带:p_batch_id 允许为空(空 = 消费全部待处理行),
    --     传入时仍按 STG_BATCH 精确过滤,兼容手工插表造数与分批消费。
    --   · DURATION_UNIT 不再映射:表列已设 DEFAULT 'HOUR',此处 NVL 再兜底一次。
    v_sql := 'SELECT STG_ID, DOC_NO, OPERATION_TYPE, EMPLOYEE_NO, LEAVE_TYPE_BPM, ' ||
             '       APPLY_START, APPLY_END, APPLY_DURATION, ' ||
             '       NVL(DURATION_UNIT, ''HOUR''), APPROVE_TIME, ' ||
             '       LEAVE_START_SLOT, LEAVE_END_SLOT ' ||
             '  FROM LEAVE_IMPORT_STG ' ||
             ' WHERE PROCESSED_FLAG = ''N'' ';
    IF p_batch_id IS NOT NULL THEN
      OPEN c_stg FOR v_sql || ' AND STG_BATCH = :1 ORDER BY STG_ID' USING p_batch_id;
    ELSE
      OPEN c_stg FOR v_sql || ' ORDER BY STG_ID';
    END IF;
    LOOP
      FETCH c_stg INTO v_stg;
      EXIT WHEN c_stg%NOTFOUND;
      v_rows := v_rows + 1;
      BEGIN
        -- 2026-11-26 改:STG 三个日期列已改 VARCHAR2 存原始文本
        --   实测 WIM 写 DATE 列时 2026/12/01 被隐式转换改写成 2169/10/12
        --   统一用 fn_to_dt 显式转换(支持 yyyy/mm/dd hh24:mi:ss 等格式,NULL 安全)
        sp_import_raw(v_stg.doc_no, v_stg.operation_type, v_stg.employee_no,
                      v_stg.leave_type_bpm,
                      fn_to_dt(v_stg.apply_start),
                      fn_to_dt(v_stg.apply_end),
                      TO_NUMBER(v_stg.apply_duration),
                      v_stg.duration_unit,
                      fn_to_dt(v_stg.approve_time),
                      v_stg.leave_start_slot, v_stg.leave_end_slot);
        EXECUTE IMMEDIATE
          'UPDATE LEAVE_IMPORT_STG SET PROCESSED_FLAG = ''Y'', PROCESSED_TIME = SYSDATE ' ||
          ' WHERE STG_ID = :1'
          USING v_stg.stg_id;
        COMMIT;   -- 逐行提交:单行失败不影响其余行
      EXCEPTION
        WHEN OTHERS THEN
          ROLLBACK;
          EXECUTE IMMEDIATE
            'UPDATE LEAVE_IMPORT_STG SET PROCESSED_FLAG = ''E'', ' ||
            '       ERROR_MESSAGE = :1, PROCESSED_TIME = SYSDATE WHERE STG_ID = :2'
            USING SQLERRM, v_stg.stg_id;
          COMMIT;
      END;
    END LOOP;
    CLOSE c_stg;
    -- 2026-11-26 补:空批次守卫。原实现命中 0 行时游标直接 NOTFOUND 退出,
    --   不报错、不告警、返回成功;批次号打错或 STG_BATCH 映射为空时表现为
    --   "导入成功但什么都没发生",极难排查。此处显式报错。
    IF v_rows = 0 THEN
      RAISE_APPLICATION_ERROR(-20003,
        'LEAVE_IMPORT_STG 无待处理行(批次=' || NVL(p_batch_id, '(全部)') ||
        ',PROCESSED_FLAG=N),请核对导入是否成功或批次号是否正确');
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      IF c_stg%ISOPEN THEN
        CLOSE c_stg;
      END IF;
      ROLLBACK;
      RAISE;
  END sp_import_raw_batch;

  -- --------------------------------------------------------------------------
  -- sp_extract 实现:见包头注释(需求2.1)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_extract(p_batch_id IN VARCHAR2) IS
    v_cnt NUMBER;
    v_lock_batch VARCHAR2(64);
  BEGIN
    SELECT BATCH_ID
      INTO v_lock_batch
      FROM LEAVE_BATCH
     WHERE BATCH_ID = p_batch_id
       FOR UPDATE;
    DELETE FROM LEAVE_EXTRACT_TMP WHERE BATCH_ID = p_batch_id;
    INSERT INTO LEAVE_EXTRACT_TMP
        (TMP_ID, RAW_ID, DOC_NO, DOC_VERSION, OPERATION_TYPE,
         EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
         DURATION_UNIT, LEAVE_START_SLOT, LEAVE_END_SLOT, APPROVE_TIME, BATCH_ID)
    SELECT SEQ_LEAVE_EXTRACT_TMP.NEXTVAL,
           r.RAW_ID, r.DOC_NO, r.DOC_VERSION, r.OPERATION_TYPE,
           r.EMPLOYEE_NO, r.LEAVE_TYPE_BPM, r.APPLY_START, r.APPLY_END, r.APPLY_DURATION,
           r.DURATION_UNIT, r.LEAVE_START_SLOT, r.LEAVE_END_SLOT, r.APPROVE_TIME, p_batch_id
      FROM LEAVE_RAW_RECORD r
     WHERE NOT EXISTS (SELECT 1                       -- 增量:处理表已有同单据同版本则不重复抽取
                         FROM LEAVE_DAILY_DETAIL d
                        WHERE d.DOC_NO      = r.DOC_NO
                          AND d.DOC_VERSION = r.DOC_VERSION);
    v_cnt := SQL%ROWCOUNT;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_extract 批次 ' || p_batch_id || ' 抽取 ' || v_cnt || ' 行');
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      IF g_last_detail_id IS NOT NULL THEN
        pr_log(g_last_detail_id, 'M2_EXTRACT', PKG_LEAVE_CONST.C_STATUS_FAILED,
               p_batch_id, 0, SQLERRM);
      END IF;
      RAISE;
  END sp_extract;

  -- --------------------------------------------------------------------------
  -- sp_parse 实现:见包头注释(需求3.1~3.11)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_parse(p_batch_id IN VARCHAR2) IS
    v_lock_batch VARCHAR2(64);
  BEGIN
    SELECT BATCH_ID
      INTO v_lock_batch
      FROM LEAVE_BATCH
     WHERE BATCH_ID = p_batch_id
       FOR UPDATE;
    -- 2026-11-19 版本去重(必须):同一单据在同一批里出现多个 DOC_VERSION 时
    -- (如 v9/v10 两次推送落在同一批),旧实现给每个版本各派生一整套
    -- CANCEL + RESTORE + WRITE,而 pr_gen_cancel_tasks 的 c_prev 又都指向同一个
    -- 历史成功基线 → Kronos 侧同一动作执行两次:付码删两次(第二次 WFP-01409
    -- not found)、班次插两条(界面出现两条相同排班)、付费写两次(假翻倍)、
    -- 明细被 S15 判"重复写入"全部 RETRY。
    -- BPM 推的是整单快照,最高版本即最终态:删原始 + 写最新 = 正确结果。
    -- 故只处理本批同 DOC_NO 的最高版本;低版本在循环后逐行留痕,不进后续 Step。
    FOR r IN (SELECT *
                FROM LEAVE_EXTRACT_TMP t
               WHERE t.BATCH_ID = p_batch_id
                 AND t.DOC_VERSION = (SELECT MAX(t2.DOC_VERSION)
                                        FROM LEAVE_EXTRACT_TMP t2
                                       WHERE t2.BATCH_ID = p_batch_id
                                         AND t2.DOC_NO  = t.DOC_NO)
               ORDER BY t.DOC_NO, t.DOC_VERSION, t.EMPLOYEE_NO)
    LOOP
      BEGIN
        -- 需求3.1:识别新增/取消/修改;修改单拆分为取消原申请 + 新增申请
        IF r.OPERATION_TYPE IN (PKG_LEAVE_CONST.C_OP_CANCEL,
                                PKG_LEAVE_CONST.C_OP_MODIFY) THEN
          pr_gen_cancel_tasks(r, p_batch_id);      -- ACTION_ORDER=1 取消侧
        END IF;
        IF r.OPERATION_TYPE IN (PKG_LEAVE_CONST.C_OP_ADD,
                                PKG_LEAVE_CONST.C_OP_MODIFY) THEN
          pr_gen_add_tasks(r, p_batch_id);         -- ACTION_ORDER=2 新增侧(ADD 为 1)
        END IF;
        IF r.OPERATION_TYPE NOT IN (PKG_LEAVE_CONST.C_OP_ADD,
                                    PKG_LEAVE_CONST.C_OP_CANCEL,
                                    PKG_LEAVE_CONST.C_OP_MODIFY) THEN
          pr_insert_exception(p_batch_id, r, TRUNC(NVL(r.APPLY_START, SYSDATE)),
                              '操作类型无法识别:' || NVL(r.OPERATION_TYPE, '空') || ',转人工(需求3.1)');
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          -- 行级隔离:单行解析异常不影响同批次其他单据
          pr_insert_exception(p_batch_id, r, TRUNC(NVL(r.APPLY_START, SYSDATE)),
                              '行解析异常:' || SQLERRM);
      END;
    END LOOP;

    -- 2026-11-19 版本去重留痕:被上方游标过滤掉的低版本(本批同单据有更高版本)
    -- 逐行写一条 EXCEPTION_FLAG='Y' 的明细。作用有两个:
    --   ① 可追溯:数据进了 STG/RAW 却没有动作时,能查到是"版本去重跳过"而不是漏处理;
    --   ② 天然不执行:M3~M6 所有 Step 与四个 Link 都只取 EXCEPTION_FLAG='N',
    --      这些行不会进任何下发动作。STATUS 留 PENDING,不参与成功统计。
    FOR s IN (SELECT t.*
                FROM LEAVE_EXTRACT_TMP t
               WHERE t.BATCH_ID = p_batch_id
                 AND EXISTS (SELECT 1
                               FROM LEAVE_EXTRACT_TMP t2
                              WHERE t2.BATCH_ID = p_batch_id
                                AND t2.DOC_NO     = t.DOC_NO
                                AND t2.DOC_VERSION > t.DOC_VERSION))
    LOOP
      DECLARE
        v_old  LEAVE_EXTRACT_TMP%ROWTYPE;
        v_maxv NUMBER;
      BEGIN
        -- 逐行显式赋值:pr_insert_exception 的形参是 LEAVE_EXTRACT_TMP%ROWTYPE,
        -- 用游标隐式记录直接传会因类型不等价报 PLS-00306,这里转一次。
        SELECT * INTO v_old FROM LEAVE_EXTRACT_TMP WHERE TMP_ID = s.TMP_ID;

        SELECT MAX(t3.DOC_VERSION) INTO v_maxv
          FROM LEAVE_EXTRACT_TMP t3
         WHERE t3.BATCH_ID = p_batch_id
           AND t3.DOC_NO  = v_old.DOC_NO;

        pr_insert_exception(
            p_batch_id, v_old, TRUNC(NVL(v_old.APPLY_START, SYSDATE)),
            '同单据在本批存在更高版本(最高 v' || v_maxv || '),本版本 v' ||
            v_old.DOC_VERSION || ' 不执行:版本去重,避免同一动作重复下发(非故障)',
            CASE WHEN v_old.OPERATION_TYPE = PKG_LEAVE_CONST.C_OP_ADD
                 THEN PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                 ELSE PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE END);
      EXCEPTION
        WHEN OTHERS THEN
          -- 留痕失败不得影响解析主流程(只是可追溯性降级)
          NULL;
      END;
    END LOOP;

    -- NULL 审批时间无法建立可靠先后关系。同人同日有多张单据且任一时间为空时，
    -- 将冲突组全部转人工，避免 Oracle 三值逻辑让旧单和新单同时可执行。
    UPDATE LEAVE_DAILY_DETAIL d
       SET EXCEPTION_FLAG = 'Y',
           EXCEPTION_REASON = SUBSTR(NVL(d.EXCEPTION_REASON || ';', '') ||
             '同人同日多单且审批时间为空，无法安全裁决，转人工', 1, 4000),
           UPDATED_TIME = SYSDATE
     WHERE d.BATCH_ID = p_batch_id
       AND d.EXCEPTION_FLAG = 'N'
       AND d.TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                           PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
       AND EXISTS (
             SELECT 1
               FROM LEAVE_DAILY_DETAIL x
              WHERE x.BATCH_ID = d.BATCH_ID
                AND x.DETAIL_ID <> d.DETAIL_ID
                AND x.DOC_NO <> d.DOC_NO
                AND x.EMPLOYEE_NO = d.EMPLOYEE_NO
                AND x.LEAVE_DATE = d.LEAVE_DATE
                AND x.EXCEPTION_FLAG = 'N'
                AND x.TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                                    PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
                AND (
                  EXISTS (
                    SELECT 1
                      FROM LEAVE_RAW_RECORD rd
                     WHERE rd.DOC_NO = d.DOC_NO
                       AND rd.DOC_VERSION = d.DOC_VERSION
                       AND rd.APPROVE_TIME IS NULL
                  )
                  OR EXISTS (
                    SELECT 1
                      FROM LEAVE_RAW_RECORD rx
                     WHERE rx.DOC_NO = x.DOC_NO
                       AND rx.DOC_VERSION = x.DOC_VERSION
                       AND rx.APPROVE_TIME IS NULL
                  )
                )
           );

    -- 需求3.10:同一批次同人同日多笔 ADD/CANCEL 任务,以最后审批日期为准裁决。
    -- NULL 冲突组已在上一步转人工，这里只比较双方均有审批时间的记录。
    UPDATE LEAVE_DAILY_DETAIL d
       SET EXCEPTION_FLAG   = 'Y',
           EXCEPTION_REASON = SUBSTR(NVL(d.EXCEPTION_REASON || ';', '') ||
                              '同一批次同人同日存在更晚审批的单据,本任务被裁决不执行(需求3.10)', 1, 4000),
           UPDATED_TIME     = SYSDATE
     WHERE d.BATCH_ID = p_batch_id
       AND d.EXCEPTION_FLAG = 'N'
       AND d.TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                           PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
       AND EXISTS (SELECT 1
                     FROM LEAVE_DAILY_DETAIL x
                    WHERE x.BATCH_ID     = d.BATCH_ID
                      AND x.DETAIL_ID   <> d.DETAIL_ID
                      AND x.DOC_NO      <> d.DOC_NO
                      AND x.EMPLOYEE_NO  = d.EMPLOYEE_NO
                      AND x.LEAVE_DATE   = d.LEAVE_DATE
                      AND x.EXCEPTION_FLAG = 'N'
                      AND x.TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                                          PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
                      AND EXISTS (
                            SELECT 1
                              FROM LEAVE_RAW_RECORD rr,
                                   LEAVE_RAW_RECORD r2
                             WHERE rr.DOC_NO = x.DOC_NO
                               AND rr.DOC_VERSION = x.DOC_VERSION
                               AND r2.DOC_NO = d.DOC_NO
                               AND r2.DOC_VERSION = d.DOC_VERSION
                               AND rr.APPROVE_TIME > r2.APPROVE_TIME
                          ));

    refresh_doc_status(p_batch_id);
    DELETE FROM LEAVE_EXTRACT_TMP WHERE BATCH_ID = p_batch_id;  -- 清除已处理行
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      IF g_last_detail_id IS NOT NULL THEN
        pr_log(g_last_detail_id, 'M2_PARSE', PKG_LEAVE_CONST.C_STATUS_FAILED,
               p_batch_id, 0, SQLERRM);
      END IF;
      RAISE;
  END sp_parse;

  -- --------------------------------------------------------------------------
  -- refresh_doc_status 实现:见包头注释(需求7、需求9)
  -- --------------------------------------------------------------------------
  PROCEDURE refresh_doc_status(p_batch_id IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    -- 2026-12-18 性能优化: 拆分为 IF/ELSE 两条独立 MERGE，消除 `p_batch_id IS NULL OR EXISTS`
    -- 导致的 Oracle 全表扫描 + 逐行回表退化，确保传 p_batch_id 时稳定走 BATCH_ID + IDX_DETAIL_DOC 索引。
    IF p_batch_id IS NULL THEN
      MERGE INTO LEAVE_DOC_STATUS s
      USING (SELECT d1.DOC_NO, d1.DOC_VERSION,
                    MAX(d1.EMPLOYEE_NO) AS EMPLOYEE_NO,
                    COUNT(CASE WHEN NVL(d1.EXCEPTION_FLAG, 'N') = 'N' THEN 1 END) AS TOTAL_CNT,
                    SUM(CASE WHEN NVL(d1.EXCEPTION_FLAG, 'N') = 'Y'
                             THEN 1 ELSE 0 END) AS EXCEPTION_CNT,
                    SUM(CASE WHEN NVL(d1.EXCEPTION_FLAG, 'N') = 'N'
                              AND d1.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                             THEN 1 ELSE 0 END) AS SUCCESS_CNT
               FROM LEAVE_DAILY_DETAIL d1
              GROUP BY d1.DOC_NO, d1.DOC_VERSION) d
      ON (s.DOC_NO = d.DOC_NO AND s.DOC_VERSION = d.DOC_VERSION)
      WHEN MATCHED THEN
        UPDATE SET
          s.EMPLOYEE_NO  = d.EMPLOYEE_NO,
          s.TOTAL_CNT    = d.TOTAL_CNT,
          s.SUCCESS_CNT  = d.SUCCESS_CNT,
          s.DOC_STATUS   = CASE
                             WHEN d.EXCEPTION_CNT > 0 THEN 'MANUAL'
                             WHEN d.TOTAL_CNT = d.SUCCESS_CNT THEN 'COMPLETED'  -- 需求7:全部成功才完成
                             WHEN d.SUCCESS_CNT > 0          THEN 'PARTIAL'
                             ELSE 'PROCESSING'
                           END,
          s.UPDATED_TIME = SYSDATE
      WHEN NOT MATCHED THEN
        INSERT (DOC_NO, DOC_VERSION, EMPLOYEE_NO, TOTAL_CNT, SUCCESS_CNT, DOC_STATUS)
        VALUES (d.DOC_NO, d.DOC_VERSION, d.EMPLOYEE_NO, d.TOTAL_CNT, d.SUCCESS_CNT,
                CASE
                  WHEN d.EXCEPTION_CNT > 0 THEN 'MANUAL'
                  WHEN d.TOTAL_CNT = d.SUCCESS_CNT THEN 'COMPLETED'
                  WHEN d.SUCCESS_CNT > 0          THEN 'PARTIAL'
                  ELSE 'PROCESSING'
                END);
    ELSE
      MERGE INTO LEAVE_DOC_STATUS s
      USING (SELECT d1.DOC_NO, d1.DOC_VERSION,
                    MAX(d1.EMPLOYEE_NO) AS EMPLOYEE_NO,
                    COUNT(CASE WHEN NVL(d1.EXCEPTION_FLAG, 'N') = 'N' THEN 1 END) AS TOTAL_CNT,
                    SUM(CASE WHEN NVL(d1.EXCEPTION_FLAG, 'N') = 'Y'
                             THEN 1 ELSE 0 END) AS EXCEPTION_CNT,
                    SUM(CASE WHEN NVL(d1.EXCEPTION_FLAG, 'N') = 'N'
                              AND d1.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                             THEN 1 ELSE 0 END) AS SUCCESS_CNT
               FROM LEAVE_DAILY_DETAIL d1
              WHERE (d1.DOC_NO, d1.DOC_VERSION) IN (
                      SELECT DISTINCT db.DOC_NO, db.DOC_VERSION
                        FROM LEAVE_DAILY_DETAIL db
                       WHERE db.BATCH_ID = p_batch_id)
              GROUP BY d1.DOC_NO, d1.DOC_VERSION) d
      ON (s.DOC_NO = d.DOC_NO AND s.DOC_VERSION = d.DOC_VERSION)
      WHEN MATCHED THEN
        UPDATE SET
          s.EMPLOYEE_NO  = d.EMPLOYEE_NO,
          s.TOTAL_CNT    = d.TOTAL_CNT,
          s.SUCCESS_CNT  = d.SUCCESS_CNT,
          s.DOC_STATUS   = CASE
                             WHEN d.EXCEPTION_CNT > 0 THEN 'MANUAL'
                             WHEN d.TOTAL_CNT = d.SUCCESS_CNT THEN 'COMPLETED'  -- 需求7:全部成功才完成
                             WHEN d.SUCCESS_CNT > 0          THEN 'PARTIAL'
                             ELSE 'PROCESSING'
                           END,
          s.UPDATED_TIME = SYSDATE
      WHEN NOT MATCHED THEN
        INSERT (DOC_NO, DOC_VERSION, EMPLOYEE_NO, TOTAL_CNT, SUCCESS_CNT, DOC_STATUS)
        VALUES (d.DOC_NO, d.DOC_VERSION, d.EMPLOYEE_NO, d.TOTAL_CNT, d.SUCCESS_CNT,
                CASE
                  WHEN d.EXCEPTION_CNT > 0 THEN 'MANUAL'
                  WHEN d.TOTAL_CNT = d.SUCCESS_CNT THEN 'COMPLETED'
                  WHEN d.SUCCESS_CNT > 0          THEN 'PARTIAL'
                  ELSE 'PROCESSING'
                END);
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      -- 状态刷新失败向上抛由调用方登记日志(日志 FK 必须挂在真实明细上,
      -- 本过程无明细上下文,故不自写日志)
      RAISE;
  END refresh_doc_status;

END pkg_leave_parse;
