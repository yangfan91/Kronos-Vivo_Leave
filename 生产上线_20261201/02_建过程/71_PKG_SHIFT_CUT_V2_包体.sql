CREATE OR REPLACE PACKAGE BODY pkg_shift_cut_v2 IS

  -- 碎片阈值：与班次有交集但不足 30 分钟的请假段丢弃
  C_MIN_SEG_MIN CONSTANT NUMBER := 30;

  -- ★开关1：隐藏段（部分切割）是否已可下发
  --   FALSE = 阶段A：全日请假仍走"删整班"，部分请假只算参数写 HOLD，S19 转 RETRY 等启用
  --           —— KNI 的 AmountInTime 映射没配好时，部分切割不会假成功。
  --   TRUE  = 阶段B：KNI 配好并验收后改 TRUE 重编译，才真下发隐藏段。
  -- 2026-12-17 修复: 生产 IF5 仅配了 S18_M6_HideShift(筛选 SHIFT_AFTER LIKE 'HIDE:%'),
  -- 必须置 TRUE 才下发隐藏段, 否则全日/半天切割均被 S18 跳过。
  G_HIDE_ENABLED CONSTANT BOOLEAN := TRUE;

  -- ★开关2：HideHours 口径
  --   FALSE = 实际请假时长（ACT_END-ACT_START），不含午休
  --   TRUE  = 排除午休口径（2026-12-18 实测拍板）：上半天藏到用餐结束、下半天从用餐开始藏
  G_USE_MEAL     CONSTANT BOOLEAN := TRUE;

  -- S18 隐藏段写入的 Kronos 排班付码名（与 VIVO_Leave_S18_M6_HideShift.KNX 一致）
  C_HIDE_PAYCODE CONSTANT VARCHAR2(40) := '休息时间';

  -- 私有：核验 HIDE 隐藏付码。
  -- S17 写前防重允许按员工/日期/起点/时长识别已有旧付码；S19 写后核验必须带
  -- 本次 S18 写入的 Notes.Note.Text，避免把历史同值付码误认成本次写入。
  FUNCTION f_verify_hide_paycode(p_emp        IN VARCHAR2,
                                 p_date       IN DATE,
                                 p_hide_after IN VARCHAR2,
                                 p_marker     IN VARCHAR2,
                                 p_info       OUT VARCHAR2) RETURN BOOLEAN IS
    v_trim      VARCHAR2(200) := TRIM(p_hide_after);
    v_start_hm  VARCHAR2(5);
    v_hours_txt VARCHAR2(40);
    v_expect_s  NUMBER := 0;
    v_cnt       NUMBER := 0;
    v_sec       NUMBER := 0;
    v_start_at  DATE;
    v_assign_id NUMBER;
    v_sql       VARCHAR2(4000);
  BEGIN
    IF REGEXP_LIKE(v_trim, '^HIDE:[0-9]{2}:[0-9]{2}:') THEN
      v_start_hm := SUBSTR(v_trim, 6, 5);
    END IF;
    v_hours_txt := REGEXP_SUBSTR(v_trim, '[^:]+$', 1, 1);
    BEGIN
      v_expect_s := ROUND(TO_NUMBER(v_hours_txt, '9990.99', 'NLS_NUMERIC_CHARACTERS=''.,''') * 3600);
    EXCEPTION
      WHEN OTHERS THEN
        v_expect_s := 0;
    END;

    -- S17 写前防重：旧付码没有本项目标记时仍可按精确起点+时长跳过重复下发。
    IF TRIM(p_marker) IS NULL THEN
      BEGIN
        v_sql :=
          'SELECT COUNT(*), NVL(MAX(s.PCETIMEINSECONDS), 0) ' ||
          '  FROM vp_paycodeeditschd s ' ||
          ' WHERE s.PERSONNUM = :1 ' ||
          '   AND TRUNC(s.SHIFTSTARTDATE) = TRUNC(:2) ' ||
          '   AND s.PAYCODENAME = :3 ' ||
          '   AND (:4 IS NULL OR TO_CHAR(s.SHIFTSTARTDATE, ''HH24:MI'') = :4) ' ||
          '   AND (:5 <= 0 OR ABS(s.PCETIMEINSECONDS - :5) <= 60)';
        EXECUTE IMMEDIATE v_sql INTO v_cnt, v_sec
          USING p_emp, p_date, C_HIDE_PAYCODE, v_start_hm, v_start_hm,
                v_expect_s, v_expect_s;
      EXCEPTION
        WHEN OTHERS THEN
          p_info := 'NOT_VERIFIABLE:LEGACY_HIDE_QUERY:' || SUBSTR(SQLERRM, 1, 180);
          RETURN FALSE;
      END;
      IF v_cnt > 0 THEN
        p_info := 'SCHD_EXISTING_OK:hm=' || NVL(v_start_hm, '*') || ',cnt=' || v_cnt || ',sec=' || v_sec || ',exp=' || v_expect_s;
        RETURN TRUE;
      END IF;

      -- 写前防重的汇总视图兜底，保持原有跨周期/未汇总路径。
      BEGIN
        v_sql :=
          'SELECT COUNT(*), NVL(MAX(g.GRP_SEC), 0) ' ||
          '  FROM (SELECT t.WFCTOTALID, MAX(t.TIMEINSECONDS) AS GRP_SEC ' ||
          '          FROM vp_totals t ' ||
          '         WHERE t.PERSONNUM = :1 ' ||
          '           AND t.WFCTOTALID IS NOT NULL ' ||
          '           AND t.APPLYDATE >= TRUNC(:2) ' ||
          '           AND t.APPLYDATE < TRUNC(:3) + 1 ' ||
          '           AND t.PAYCODENAME = :4 ' ||
          '           AND (:5 IS NULL OR TO_CHAR(t.STARTDTM, ''HH24:MI'') = :5) ' ||
          '         GROUP BY t.WFCTOTALID) g ' ||
          ' WHERE (:6 <= 0 OR ABS(g.GRP_SEC - :6) <= 60)';
        EXECUTE IMMEDIATE v_sql INTO v_cnt, v_sec
          USING p_emp, p_date, p_date, C_HIDE_PAYCODE, v_start_hm, v_start_hm,
                v_expect_s, v_expect_s;
      EXCEPTION
        WHEN OTHERS THEN
          p_info := 'NOT_VERIFIABLE:LEGACY_TOTALS_QUERY:' || SUBSTR(SQLERRM, 1, 180);
          RETURN FALSE;
      END;
      IF v_cnt > 0 THEN
        p_info := 'TOTALS_EXISTING_OK:hm=' || NVL(v_start_hm, '*') || ',cnt=' || v_cnt || ',sec=' || v_sec || ',exp=' || v_expect_s;
        RETURN TRUE;
      END IF;
      p_info := 'NOT_FOUND_EXISTING:hm=' || NVL(v_start_hm, '*') || ',exp=' || v_expect_s;
      RETURN FALSE;
    END IF;

    -- S19：SHIFTID 可以为空。用 SHIFTASSIGNID 关联同一付码上的有效备注。
    -- COMMENTTEXT 是预定义注释，批次号/明细号保存在 COMNTNOTETXT。
    IF NOT REGEXP_LIKE(v_trim, '^HIDE:([01][0-9]|2[0-3]):[0-5][0-9]:[0-9]{1,4}([.][0-9]{1,2})?$')
       OR NVL(v_expect_s, 0) <= 0 THEN
      p_info := 'NOT_VERIFIABLE:INVALID_HIDE';
      RETURN FALSE;
    END IF;
    v_start_at := TRUNC(p_date) + TO_NUMBER(SUBSTR(v_start_hm, 1, 2)) / 24
                                + TO_NUMBER(SUBSTR(v_start_hm, 4, 2)) / 1440;
    BEGIN
      v_sql := q'~
        SELECT COUNT(DISTINCT sa.SHIFTASSIGNID), MIN(sa.SHIFTASSIGNID), MAX(sc.PCESECSQTY)
          FROM SHIFTASSIGNMNT sa
          JOIN JAIDS j ON j.EMPLOYEEID = sa.EMPLOYEEID
          JOIN PERSON p ON p.PERSONID = j.PERSONID
          JOIN SHIFTCODE sc ON sc.SHIFTCODEID = sa.SHIFTCODEID
          JOIN PAYCODE pc ON pc.PAYCODEID = sc.PAYCODEID
         WHERE p.PERSONNUM = :1
           AND sa.DELETEDSW = 0 AND sa.SHIFTTYPEID = 4
           AND sa.SHIFTSTARTDATE >= :2 AND sa.SHIFTSTARTDATE < :3
           AND pc.NAME = :4 AND ABS(sc.PCESECSQTY - :5) <= 60
           AND EXISTS (
                 SELECT 1
                   FROM SHFTASGNCOMNTMM sm
                   JOIN COMNTNOTEDTL nd ON nd.COMNTNOTEID = sm.COMNTNOTEID
                  WHERE sm.SHIFTASSIGNID = sa.SHIFTASSIGNID
                    AND nd.DELETEDSW = 0
                    AND TRIM(nd.COMNTNOTETXT) = TRIM(:6))~';
      EXECUTE IMMEDIATE v_sql INTO v_cnt, v_assign_id, v_sec
        USING p_emp, v_start_at, v_start_at + 1/1440, C_HIDE_PAYCODE, v_expect_s, p_marker;
    EXCEPTION
      WHEN OTHERS THEN
        p_info := 'NOT_VERIFIABLE:COMNTNOTE_QUERY:' || SUBSTRB(SQLERRM, 1, 160);
        RETURN FALSE;
    END;

    IF v_cnt = 1 THEN
      p_info := 'SCHD_MARKED_OK:assign=' || v_assign_id || ',hm=' || v_start_hm ||
                ',sec=' || v_sec || ',marker=' || p_marker;
      RETURN TRUE;
    ELSIF v_cnt > 1 THEN
      p_info := 'AMBIGUOUS_MARKED:cnt=' || v_cnt || ',marker=' || p_marker;
      RETURN FALSE;
    END IF;

    p_info := 'NOT_FOUND_MARKED:hm=' || NVL(v_start_hm, '*') || ',exp=' || v_expect_s || ',marker=' || SUBSTR(p_marker, 1, 80);
    RETURN FALSE;
  END f_verify_hide_paycode;

  -- 私有：员工是否存在于人员主数据视图
  -- 测试环境命中率极低（已定案跨环境差异），不能因此把整批 SHIFT_CUT 判 FAILED。
  FUNCTION f_emp_exists(p_emp IN VARCHAR2) RETURN BOOLEAN IS
    v_id VARCHAR2(100);
  BEGIN
    SELECT TO_CHAR(MAX(personid)) INTO v_id
      FROM vp_employeev42 WHERE personnum = p_emp;
    RETURN v_id IS NOT NULL;
  EXCEPTION
    WHEN OTHERS THEN RETURN TRUE;
  END f_emp_exists;

  -- 私有：当前有效班次号（SHIFTCODEID 数值文本）；查不到返回 NULL
  FUNCTION f_cur_shift(p_emp IN VARCHAR2, p_date IN DATE) RETURN VARCHAR2 IS
    v_ret VARCHAR2(200);
  BEGIN
    EXECUTE IMMEDIATE
      'SELECT CASE ' ||
      '       WHEN COUNT(DISTINCT sa.shiftcodeid) > 1 THEN ''ERR:MULTIPLE_SHIFTS'' ' ||
      '       WHEN COUNT(DISTINCT sa.shiftcodeid) = 1 THEN TO_CHAR(MIN(sa.shiftcodeid)) ' ||
      '       ELSE NULL END FROM shiftassignmnt sa ' ||
      ' WHERE sa.employeeid = (SELECT personid FROM vp_employeev42 WHERE personnum = :1) ' ||
      '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
      '   AND sa.deletedsw = 0 AND sa.shifttypeid = 1'
      INTO v_ret USING p_emp, p_date;
    RETURN v_ret;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN RETURN NULL;
    WHEN OTHERS THEN RETURN 'ERR:' || SQLCODE;
  END f_cur_shift;

  -- 私有：班次真实起止（跨零点：end <= start 视为次日）
  PROCEDURE pr_shift_span(p_emp   IN  VARCHAR2,
                          p_date  IN  DATE,
                          p_shift IN  VARCHAR2,
                          p_lo    OUT DATE,
                          p_hi    OUT DATE,
                          p_err   OUT VARCHAR2) IS
  BEGIN
    p_err := NULL;
    EXECUTE IMMEDIATE
      'SELECT MIN(sa.shiftstartdate), MAX(sa.shiftenddate) FROM shiftassignmnt sa ' ||
      ' WHERE sa.employeeid = (SELECT personid FROM vp_employeev42 WHERE personnum = :1) ' ||
      '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
      '   AND TO_CHAR(sa.shiftcodeid) = :3 ' ||
      '   AND sa.deletedsw = 0 AND sa.shifttypeid = 1'
      INTO p_lo, p_hi USING p_emp, p_date, p_shift;
    IF p_hi IS NOT NULL AND p_lo IS NOT NULL AND p_hi <= p_lo THEN
      p_hi := p_hi + 1;
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      p_lo := NULL; p_hi := NULL;
      p_err := SQLCODE || ':' || SUBSTR(SQLERRM, 1, 150);
  END pr_shift_span;

  -- 私有：固定用餐段（仅 G_USE_MEAL=TRUE 用；表不可见时返回 NULL 由调用方兜底）
  -- 2026-12-18 修复: 对齐 21 包口径——补 workrule 生效期过滤、限定餐起落在班次区间内(排除20:00晚餐)、
  -- 并对负值 deductrule.amount 取 ABS(实测 -6300s = 1.75h, 12:15→14:00)。
  PROCEDURE pr_meal_span(p_emp   IN  VARCHAR2,
                         p_date  IN  DATE,
                         p_shift IN  VARCHAR2,
                         p_lo    IN  DATE,
                         p_hi    IN  DATE,
                         p_m1    OUT DATE,
                         p_m2    OUT DATE) IS
    v_fix NUMBER;
    v_amt NUMBER;
  BEGIN
    p_m1 := NULL; p_m2 := NULL;
    EXECUTE IMMEDIATE
      'SELECT MIN(dr.fix_meal_start), MIN(dr.amount) ' ||
      '  FROM shiftsegment ss ' ||
      '  JOIN workrule wr         ON wr.workruleid = ss.workruleid ' ||
      '  JOIN workruledeductmm dm ON dm.effworkruleid = wr.effworkruleid ' ||
      '  JOIN deductrule dr       ON dr.deductruleid = dm.deductruleid AND dr.type = ''F'' ' ||
      ' WHERE TO_CHAR(ss.shiftcodeid) = :1 ' ||
      '   AND TRUNC(:2) >= wr.effectivedtm ' ||
      '   AND TRUNC(:2) <  wr.expirationdtm ' ||
      '   AND NVL(dr.amount, 0) <= 0 ' ||
      '   AND dr.fix_meal_start IS NOT NULL ' ||
      '   AND dr.fix_meal_start >= :3 ' ||
      '   AND dr.fix_meal_start <= :4'
      INTO v_fix, v_amt
      USING p_shift, p_date, p_date,
            (p_lo - TRUNC(p_lo)) * 86400,
            (p_hi - TRUNC(p_lo)) * 86400;
    IF v_fix IS NOT NULL THEN
      p_m1 := TRUNC(p_lo) + v_fix / 86400;
      p_m2 := p_m1 + ABS(NVL(v_amt, 0)) / 86400;
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      p_m1 := NULL; p_m2 := NULL;
  END pr_meal_span;

  -- 私有：处理记录日志（同外层事务，由外层统一提交）
  PROCEDURE pr_log2(p_detail IN NUMBER, p_status IN VARCHAR2, p_batch IN VARCHAR2,
                    p_retry  IN NUMBER, p_err IN VARCHAR2, p_resp IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    INSERT INTO LEAVE_PROCESS_LOG
      (LOG_ID, DETAIL_ID, STEP_CODE, STATUS, BATCH_ID, EXEC_TIME,
       RETRY_COUNT, ERROR_MESSAGE, API_RESPONSE)
    VALUES
      (SEQ_LEAVE_PROCESS_LOG.NEXTVAL, p_detail, 'M6_CUT', p_status, p_batch, SYSDATE,
       NVL(p_retry, 0), SUBSTR(p_err, 1, 4000), SUBSTR(p_resp, 1, 4000));
  END pr_log2;

  PROCEDURE pr_set_shift_after(p_detail_id IN NUMBER, p_shift_after IN VARCHAR2) IS
  BEGIN
    MERGE INTO LEAVE_TASK_SHIFT_EXT t
    USING (SELECT p_detail_id AS DETAIL_ID, p_shift_after AS SHIFT_AFTER FROM DUAL) s
       ON (t.DETAIL_ID = s.DETAIL_ID)
    WHEN MATCHED THEN
      UPDATE SET t.SHIFT_AFTER  = s.SHIFT_AFTER,
                 t.UPDATED_TIME = SYSDATE
    WHEN NOT MATCHED THEN
      INSERT (DETAIL_ID, SHIFT_AFTER, CREATED_TIME, UPDATED_TIME)
      VALUES (s.DETAIL_ID, s.SHIFT_AFTER, SYSDATE, SYSDATE);
  END pr_set_shift_after;

  -- --------------------------------------------------------------------------
  -- S17
  -- --------------------------------------------------------------------------
  FUNCTION sp_prepare_cut(p_batch_id IN VARCHAR2) RETURN VARCHAR2 IS
    -- KNI DB Step 以 SELECT ... FROM DUAL 调用（与 pkg_leave_batch.f_run 同构），
    -- 查询内做 DML 必须声明自治事务，否则 ORA-14551。
    PRAGMA AUTONOMOUS_TRANSACTION;
    CURSOR c_cut IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, s.SHIFT_BEFORE,
             d.RETRY_COUNT, d.ACTION_ORDER, d.REF_DETAIL_ID, d.KRONOS_PAYCODE
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID;
    TYPE t_cut IS TABLE OF c_cut%ROWTYPE;
    v_rows t_cut;

    TYPE t_seg IS TABLE OF DATE;
    v_fr  t_seg := t_seg();     -- 请假原始区间：起
    v_to  t_seg := t_seg();     -- 请假原始区间：止
    v_ms  t_seg := t_seg();     -- 合并后：起
    v_me  t_seg := t_seg();     -- 合并后：止
    v_as  t_seg := t_seg();     -- 裁到班次内：起
    v_ae  t_seg := t_seg();     -- 裁到班次内：止

    v_cur   VARCHAR2(200);
    v_lo    DATE;
    v_hi    DATE;
    v_err   VARCHAR2(400);
    v_cs    DATE;
    v_ce    DATE;
    v_have  BOOLEAN;
    v_start VARCHAR2(5);
    v_hours NUMBER;
    v_after VARCHAR2(200);
    v_basis VARCHAR2(4000);
    v_full  BOOLEAN;
    v_m1    DATE;
    v_m2    DATE;
    v_ok_auto NUMBER := 0;
    v_ok_full NUMBER := 0;
    v_manual  NUMBER := 0;
    v_skip    NUMBER := 0;
    v_hold    NUMBER := 0;
    v_wait    NUMBER := 0;   -- 74号：进等待重算队列条数
  BEGIN
    OPEN c_cut;
    FETCH c_cut BULK COLLECT INTO v_rows;
    CLOSE c_cut;

    IF NVL(v_rows.COUNT, 0) = 0 THEN
      RETURN 'M6V2-PREP:no-row';
    END IF;

    FOR i IN 1 .. v_rows.COUNT LOOP
      DECLARE
        r c_cut%ROWTYPE := v_rows(i);
        -- PL/SQL 集合方法（v_as.COUNT）和 SQLERRM 都不能直接出现在静态 SQL 里，
        -- 否则 ORA-00904（V_AS.COUNT / SQLERRM: invalid identifier）。先落到变量再用。
        v_nseg NUMBER;
        v_emsg VARCHAR2(400);
      BEGIN
        v_fr.DELETE; v_to.DELETE; v_ms.DELETE; v_me.DELETE;
        v_as.DELETE; v_ae.DELETE;
        v_have := FALSE;
        v_nseg := 0;
        v_emsg := NULL;

        -- ---------- 需求4-①：人员主数据缺失 -> 标记 FAILED+转人工，避免遗留在途 PROCESSING 阻断 S21 收口 ----------
        IF NOT f_emp_exists(r.EMPLOYEE_NO) THEN
          v_skip := v_skip + 1;
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:员工主数据缺失');
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS           = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 EXCEPTION_FLAG   = 'Y',
                 EXCEPTION_REASON = SUBSTRB(NVL(EXCEPTION_REASON || ';', '') ||
                   'S17员工不在vp_employeev42主数据中，无法核验排班，转人工', 1, 4000),
                 UPDATED_TIME     = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  'NOT_VERIFIABLE:员工不在vp_employeev42,标记失败转人工',
                  'emp=' || r.EMPLOYEE_NO);
          CONTINUE;
        END IF;

        -- ---------- 需求4-②：核验当前有效班次 ----------
        v_cur := f_cur_shift(r.EMPLOYEE_NO, r.LEAVE_DATE);

        IF v_cur IS NULL THEN
          -- 休息日/节假日无排班（且无处理前班次快照）：正常无需切割班次，标记 SUCCESS 避免告警噪音
          IF r.SHIFT_BEFORE IS NULL THEN
            DECLARE
              v_dtype VARCHAR2(50);
              v_ref_basis VARCHAR2(4000);
            BEGIN
              IF r.REF_DETAIL_ID IS NOT NULL THEN
                BEGIN
                  SELECT CALC_BASIS INTO v_ref_basis
                    FROM LEAVE_DAILY_DETAIL
                   WHERE DETAIL_ID = r.REF_DETAIL_ID;
                EXCEPTION
                  WHEN NO_DATA_FOUND THEN v_ref_basis := NULL;
                END;
              END IF;
              BEGIN
                SELECT MAX(DTYPE) INTO v_dtype
                  FROM vivo_calendardtm
                 WHERE TRUNC(CALENDARDTM) = TRUNC(r.LEAVE_DATE);
              EXCEPTION
                WHEN OTHERS THEN v_dtype := NULL;
              END;
              IF UPPER(NVL(v_dtype, 'Work')) IN ('REST', 'HOLIDAY')
                 OR INSTR(NVL(v_ref_basis, ''), '"date_type":"Rest"') > 0
                 OR INSTR(NVL(v_ref_basis, ''), '"date_type":"Holiday"') > 0
                 OR INSTR(NVL(r.KRONOS_PAYCODE, ''), '休息日') > 0
                 OR INSTR(NVL(r.KRONOS_PAYCODE, ''), '节假日') > 0 THEN
                v_skip := v_skip + 1;
                UPDATE LEAVE_DAILY_DETAIL
                   SET EXCEPTION_FLAG = 'N',
                       EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                         '休息日/节假日无排班且无原班快照,无需切割班次(正常跳过)', 1, 4000),
                       STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                       UPDATED_TIME = SYSDATE
                 WHERE DETAIL_ID = r.DETAIL_ID;
                pr_set_shift_after(r.DETAIL_ID, 'SKIP:休息日无排班');
                pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, r.RETRY_COUNT,
                        '休息日/节假日无排班,跳过班次切割',
                        'emp=' || r.EMPLOYEE_NO || ' dtype=' || NVL(v_dtype, 'NULL') ||
                        ' paycode=' || NVL(r.KRONOS_PAYCODE, 'NULL'));
                CONTINUE;
              END IF;
            END;
          END IF;

          -- 74号：90天前历史明细不直接转人工，进「等待重算」队列，
          --   由 sp_recalc_wait 在后续批次检测到排班补上后自动重挂重算。
          -- 🔒 安全边界：
          --   ① 仅 LEAVE_DATE < SYSDATE-90（近期数据仍按需求4转人工）
          --   ② SHIFT_BEFORE 为空（无历史班次快照；有快照的=人工改过班，仍转人工）
          --   ③ 人员主数据存在（f_emp_exists 已在上方通过）
          IF TRUNC(r.LEAVE_DATE) < TRUNC(SYSDATE) - 90
             AND r.SHIFT_BEFORE IS NULL THEN
            v_wait := v_wait + 1;
            UPDATE LEAVE_DAILY_DETAIL
               SET EXCEPTION_FLAG = 'N',
                   EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                     '90天前历史数据当天无班次且无原班快照,进入等待重算,排班补上后自动重下发(74号)', 1, 4000),
                   STATUS = 'WAIT_RECALC',
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_set_shift_after(r.DETAIL_ID, 'WAIT_RECALC:无排班待补');
            pr_log2(r.DETAIL_ID, 'WAIT_RECALC', p_batch_id, r.RETRY_COUNT,
                    '90天前无排班无快照,进等待重算队列', 'emp=' || r.EMPLOYEE_NO || ' dt=' || TO_CHAR(r.LEAVE_DATE, 'YYYY-MM-DD'));
            CONTINUE;
          END IF;

          -- 90天内 或 有原班快照但当前查不到：维持需求4转人工，不用历史快照覆盖。
          v_manual := v_manual + 1;
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:当天无有效班次');
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '员工存在但当天查不到有效班次,原班次疑被人工/其他流程改动,不得用历史班次覆盖,转人工(需求4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '当天无有效班次,转人工', 'emp=' || r.EMPLOYEE_NO || ' before=' || r.SHIFT_BEFORE);
          CONTINUE;
        END IF;

        IF v_cur LIKE 'ERR:%' THEN
          v_manual := v_manual + 1;
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:排班查询失败');
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   'M6执行前排班查询失败(' || SUBSTR(v_cur, 5) || '),转人工(需求4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '执行前排班查询失败,转人工', v_cur);
          CONTINUE;
        END IF;

        IF r.SHIFT_BEFORE IS NULL OR TRIM(r.SHIFT_BEFORE) = '' THEN
          v_manual := v_manual + 1;
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:缺SHIFT_BEFORE');
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '缺少处理前班次快照(SHIFT_BEFORE),无法执行前核验,转人工(需求4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '缺SHIFT_BEFORE,转人工', 'current=' || v_cur);
          CONTINUE;
        END IF;

        IF TRIM(v_cur) <> TRIM(r.SHIFT_BEFORE) THEN
          v_manual := v_manual + 1;
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:班次已变');
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '当前班次(' || TRIM(v_cur) || ')与处理前快照(' || TRIM(r.SHIFT_BEFORE) ||
                   ')不符,疑似人工/其他流程改班,不得用历史班次覆盖,转人工(需求4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '班次核验不符,转人工',
                  'current=' || v_cur || ' before=' || r.SHIFT_BEFORE);
          CONTINUE;
        END IF;

        -- ---------- 需求1：读班次真实起止 ----------
        pr_shift_span(r.EMPLOYEE_NO, r.LEAVE_DATE, TRIM(r.SHIFT_BEFORE), v_lo, v_hi, v_err);
        IF v_err IS NOT NULL OR v_lo IS NULL OR v_hi IS NULL THEN
          v_manual := v_manual + 1;
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:班次时刻不可得');
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '无法读取原班次真实起止时刻,不按默认时段切割,转人工(需求1/4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '班次时段不可得,转人工', NVL(v_err, 'span is null'));
          CONTINUE;
        END IF;

        -- ---------- 需求3：同人同日全部有效请假并集 ----------
        -- 需求2 修正：本批【已被取消】的原写入明细不是"有效请假"，必须排除。
        --   取消单只生成 CANCEL_PAYCODE + RESTORE_SHIFT，原 WRITE_PAYCODE 明细的
        --   STATUS 仍是 SUCCESS（M3 删的是 Kronos 付码，不改本地状态），
        --   不排除就会把已取消的请假再次算进并集 -> 重切出来还是错的。
        SELECT t.s, t.e BULK COLLECT INTO v_fr, v_to
          FROM (SELECT d.ACT_START s, d.ACT_END e
                  FROM LEAVE_DAILY_DETAIL d
                 WHERE d.EMPLOYEE_NO = r.EMPLOYEE_NO
                   AND TRUNC(d.LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
                   AND d.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                   AND d.STATUS IN (PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                                    PKG_LEAVE_CONST.C_STATUS_PROCESSING)
                   AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
                   AND d.ACT_START IS NOT NULL
                   AND d.ACT_END   IS NOT NULL
                   AND d.ACT_END   > d.ACT_START
                   AND NOT EXISTS (
                         SELECT 1 FROM LEAVE_DAILY_DETAIL c
                          WHERE c.REF_DETAIL_ID = d.DETAIL_ID
                            AND c.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                            AND NVL(c.EXCEPTION_FLAG, 'N') = 'N'
                            AND (c.BATCH_ID = p_batch_id
                                 OR c.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS))
                 ORDER BY d.ACT_START, d.ACT_END) t;

        IF NVL(v_fr.COUNT, 0) = 0 THEN
          v_manual := v_manual + 1;
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:无有效请假时段');
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '同人同日查不到有效请假时段(ACT_START/ACT_END),无法计算切割区间,转人工(需求1)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '无有效请假时段,转人工', 'emp=' || r.EMPLOYEE_NO);
          CONTINUE;
        END IF;

        -- 2026-12-22 修复(同日「上午假+下午假」跨午休合并):
        --   提前查本班午休段 [v_m1, v_m2];若两笔请假之间的空隙完全落在午休内
        --   (如上午 08:15-12:15 + 下午 14:00-18:00,空隙 12:15-14:00 就是午休),
        --   则自动桥接午休合并为连续全天段,不再误判为 MANUAL:多段请假(2)。
        v_m1 := NULL;
        v_m2 := NULL;
        IF G_USE_MEAL THEN
          pr_meal_span(r.EMPLOYEE_NO, r.LEAVE_DATE, TRIM(r.SHIFT_BEFORE), v_lo, v_hi, v_m1, v_m2);
          IF v_m1 IS NULL THEN
            v_m1 := TRUNC(r.LEAVE_DATE) + 12 / 24;   -- 兜底 12:00-14:00
            v_m2 := v_m1 + 2 / 24;
          END IF;
        END IF;

        -- ---------- 合并重叠区间(含纯午休桥接) ----------
        FOR j IN 1 .. v_fr.COUNT LOOP
          IF NOT v_have THEN
            v_cs := v_fr(j); v_ce := v_to(j); v_have := TRUE;
          ELSIF v_fr(j) <= v_ce
             OR (G_USE_MEAL AND v_m1 IS NOT NULL AND v_m2 IS NOT NULL
                 AND v_ce >= v_m1 - 1 / 1440 AND v_fr(j) <= v_m2 + 1 / 1440) THEN
            IF v_to(j) > v_ce THEN v_ce := v_to(j); END IF;
          ELSE
            v_ms.EXTEND; v_ms(v_ms.COUNT) := v_cs;
            v_me.EXTEND; v_me(v_me.COUNT) := v_ce;
            v_cs := v_fr(j); v_ce := v_to(j);
          END IF;
        END LOOP;
        IF v_have THEN
          v_ms.EXTEND; v_ms(v_ms.COUNT) := v_cs;
          v_me.EXTEND; v_me(v_me.COUNT) := v_ce;
        END IF;

        -- ---------- 裁到班次区间，丢弃无交集/过短 ----------
        FOR j IN 1 .. NVL(v_ms.COUNT, 0) LOOP
          v_cs := GREATEST(v_ms(j), v_lo);
          v_ce := LEAST(v_me(j), v_hi);
          IF v_ce > v_cs AND (v_ce - v_cs) * 1440 >= C_MIN_SEG_MIN THEN
            v_as.EXTEND; v_as(v_as.COUNT) := v_cs;
            v_ae.EXTEND; v_ae(v_ae.COUNT) := v_ce;
          END IF;
        END LOOP;

        IF NVL(v_as.COUNT, 0) = 0 THEN
          v_manual := v_manual + 1;
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:请假与班次无交集');
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '请假时段与当天班次无交集,数据不一致,转人工核对(需求1)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '请假与班次无交集,转人工',
                  'shift=' || TO_CHAR(v_lo, 'HH24:MI') || '-' || TO_CHAR(v_hi, 'HH24:MI'));
          CONTINUE;
        END IF;

        IF v_as.COUNT > 1 THEN
          -- 同日多笔不连续请假：KNI 一行只能表达一个隐藏段 -> 转人工
          v_manual := v_manual + 1;
          v_nseg := v_as.COUNT;          -- 集合方法先落变量，静态 SQL 里不能写 v_as.COUNT
          pr_set_shift_after(r.DETAIL_ID, 'MANUAL:多段请假(' || v_nseg || ')');
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '同日' || v_nseg || '笔不连续请假,KNI单行只能表达一个隐藏段,转人工(需求1/3)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '多段请假,转人工', 'segs=' || v_as.COUNT);
          CONTINUE;
        END IF;

        -- ---------- 单段：算 StartTime + HideHours ----------
        v_start := TO_CHAR(v_as(1), 'HH24:MI');
        v_hours := ROUND((v_ae(1) - v_as(1)) * 24, 2);
        v_full  := (v_as(1) <= v_lo AND v_ae(1) >= v_hi);

        -- 可选：按旧接口口径扩到用餐边界（G_USE_MEAL=TRUE 才生效，v_m1/v_m2 已在上方查好）
        IF G_USE_MEAL AND v_m1 IS NOT NULL AND v_m2 IS NOT NULL THEN
          -- 仅当请假边界紧贴午休段时才把午休一并隐藏（避免 2 小时短假误吞午休）
          IF v_as(1) <= v_lo AND v_ae(1) >= v_m1 AND v_ae(1) <= v_m2 THEN
            v_start := TO_CHAR(v_lo, 'HH24:MI');           -- 上半天：隐藏到用餐结束(剩下午班次)
            v_hours := ROUND((v_m2 - v_lo) * 24, 2);
          ELSIF v_as(1) >= v_m1 AND v_as(1) <= v_m2 AND v_ae(1) >= v_hi THEN
            v_start := TO_CHAR(v_m1, 'HH24:MI');           -- 下半天：从用餐开始隐藏到班次结束(剩上午班次)
            v_hours := ROUND((v_hi - v_m1) * 24, 2);
          END IF;
        END IF;

        v_after := 'HIDE:' || v_start || ':' ||
                   TRIM(TO_CHAR(v_hours, 'FM9990D00',
                                'NLS_NUMERIC_CHARACTERS=''.,'''));
        v_basis := 'M6V2;班次=' || TRIM(r.SHIFT_BEFORE) ||
                   ' 区间=' || TO_CHAR(v_lo, 'HH24:MI') || '-' || TO_CHAR(v_hi, 'HH24:MI') ||
                   ' 请假=' || TO_CHAR(v_as(1), 'HH24:MI') || '-' || TO_CHAR(v_ae(1), 'HH24:MI');

        IF G_HIDE_ENABLED THEN
          -- 阶段B：写前防重（避免 RETRY 重领时 S18 重复下发同起点同时长隐藏付码）
          DECLARE
            v_pre_hide_info VARCHAR2(200);
          BEGIN
            v_ok_auto := v_ok_auto + 1;
            pr_set_shift_after(r.DETAIL_ID, v_after);
            IF f_verify_hide_paycode(r.EMPLOYEE_NO, r.LEAVE_DATE, v_after,
                                     NULL,
                                     v_pre_hide_info) THEN
              UPDATE LEAVE_DAILY_DETAIL
                 SET STATUS       = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                     CALC_BASIS   = SUBSTR(v_basis || ' 结论=隐藏段写前防重跳过=' || v_after, 1, 4000),
                     UPDATED_TIME = SYSDATE
               WHERE DETAIL_ID = r.DETAIL_ID;
              pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, r.RETRY_COUNT,
                      'S17写前防重:Kronos已存在同起点同时长休息时间付码,跳过S18下发',
                      v_after || '|' || v_pre_hide_info);
            ELSE
              UPDATE LEAVE_DAILY_DETAIL
                 SET CALC_BASIS   = SUBSTR(v_basis || ' 结论=隐藏段=' || v_after, 1, 4000),
                     UPDATED_TIME = SYSDATE
               WHERE DETAIL_ID = r.DETAIL_ID;
              pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PROCESSING, p_batch_id, r.RETRY_COUNT,
                      '隐藏段参数已算出,待KNI下发', v_after);
            END IF;
          END;
        ELSE
          IF v_full THEN
            -- 阶段A：全日请假走现有删整班链路（行为与第一版一致）
            v_ok_full := v_ok_full + 1;
            UPDATE LEAVE_DAILY_DETAIL
               SET CALC_BASIS  = SUBSTR(v_basis || ' 结论=全日切除(阶段A)', 1, 4000),
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_set_shift_after(r.DETAIL_ID, 'FULL_CUT');
          ELSE
            -- 阶段A：部分请假只算参数，写 HOLD；S19 统一转 RETRY，避免 PROCESSING 悬挂
            v_hold := v_hold + 1;
            UPDATE LEAVE_DAILY_DETAIL
               SET CALC_BASIS  = SUBSTR(v_basis || ' 结论=部分切割待启用 ' || v_after, 1, 4000),
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_set_shift_after(r.DETAIL_ID, 'HOLD:' || v_after);
            pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PROCESSING, p_batch_id, r.RETRY_COUNT,
                    '部分切割待启用(G_HIDE_ENABLED=FALSE),参数已算出未下发', v_after);
          END IF;
        END IF;

      EXCEPTION
        WHEN OTHERS THEN
          v_manual := v_manual + 1;
          v_emsg := SUBSTR(SQLERRM, 1, 200);   -- SQLERRM 不能出现在静态 SQL 里
          BEGIN
            pr_set_shift_after(r.DETAIL_ID, 'MANUAL:异常');
            UPDATE LEAVE_DAILY_DETAIL
               SET EXCEPTION_FLAG = 'Y',
                   EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                     'M6准备阶段异常:' || v_emsg || ',转人工', 1, 4000),
                   STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id,
                  0, 'M6准备阶段异常', v_emsg);
      END;
    END LOOP;

    COMMIT;
    RETURN 'M6V2-PREP:auto=' || v_ok_auto || ' full=' || v_ok_full ||
           ' hold=' || v_hold || ' manual=' || v_manual || ' skip=' || v_skip ||
           ' wait=' || v_wait;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RETURN 'M6V2-PREP:ERR:' || SUBSTR(SQLERRM, 1, 300);
  END sp_prepare_cut;

  -- --------------------------------------------------------------------------
  -- S19：写后核验
  -- --------------------------------------------------------------------------
  FUNCTION sp_after_kni_cut_v2(p_batch_id IN VARCHAR2) RETURN VARCHAR2 IS
    PRAGMA AUTONOMOUS_TRANSACTION;
    CURSOR c_ck IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, s.SHIFT_BEFORE, s.SHIFT_AFTER, d.RETRY_COUNT
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID;
    TYPE t_ck IS TABLE OF c_ck%ROWTYPE;
    v_rows t_ck;

    v_cur     VARCHAR2(200);
    v_ok      NUMBER := 0;
    v_ng      NUMBER := 0;
    v_null_af NUMBER := 0;
    v_hold    NUMBER := 0;
    v_hide    NUMBER := 0;
  BEGIN
    OPEN c_ck;
    FETCH c_ck BULK COLLECT INTO v_rows;
    CLOSE c_ck;

    IF NVL(v_rows.COUNT, 0) = 0 THEN
      RETURN 'M6V2-AFTER:no-row';
    END IF;

    FOR i IN 1 .. v_rows.COUNT LOOP
      DECLARE
        r c_ck%ROWTYPE := v_rows(i);
        v_err_msg VARCHAR2(4000);
      BEGIN
        IF r.SHIFT_AFTER IS NULL OR TRIM(r.SHIFT_AFTER) = '' THEN
          v_null_af := v_null_af + 1;
          v_ng := v_ng + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                 RETRY_COUNT = NVL(RETRY_COUNT, 0) + 1,
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   'SHIFT_AFTER为空，S17未完成，转RETRY', 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_RETRY, p_batch_id, r.RETRY_COUNT,
                  'SHIFT_AFTER为空,S17未完成,转RETRY', NULL);
          CONTINUE;
        END IF;

        IF TRIM(r.SHIFT_AFTER) LIKE 'HOLD%' THEN
          v_hold := v_hold + 1;
          v_ng := v_ng + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                 RETRY_COUNT = NVL(RETRY_COUNT, 0) + 1,
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '部分切割开关未启用，转RETRY等待G_HIDE_ENABLED=TRUE', 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_RETRY, p_batch_id, r.RETRY_COUNT,
                  '部分切割开关未启用,转RETRY等待G_HIDE_ENABLED=TRUE', r.SHIFT_AFTER);
          CONTINUE;
        END IF;

        -- HIDE 隐藏段必须在 f_cur_shift 之前核验：
        -- S18 写入「休息时间」排班付码不删原班次，同日可能出现多段排班，不能被 f_cur_shift 的 MULTIPLE_SHIFTS 提前拦截。
        IF TRIM(r.SHIFT_AFTER) LIKE 'HIDE:%' THEN
          DECLARE
            v_hide_info VARCHAR2(200);
          BEGIN
            v_hide := v_hide + 1;
            IF f_verify_hide_paycode(r.EMPLOYEE_NO, r.LEAVE_DATE, r.SHIFT_AFTER,
                                     p_batch_id || '/' || r.DETAIL_ID,
                                     v_hide_info) THEN
              UPDATE LEAVE_DAILY_DETAIL
                 SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                     UPDATED_TIME = SYSDATE
               WHERE DETAIL_ID = r.DETAIL_ID;
              pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, r.RETRY_COUNT,
                      '隐藏段已按本次排班备注标记、起点和时长核验',
                      r.SHIFT_AFTER || '|' || v_hide_info);
              v_ok := v_ok + 1;
            ELSE
              UPDATE LEAVE_DAILY_DETAIL
                 SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                     RETRY_COUNT = NVL(RETRY_COUNT, 0) + 1,
                     UPDATED_TIME = SYSDATE
               WHERE DETAIL_ID = r.DETAIL_ID;
              pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_RETRY, p_batch_id, r.RETRY_COUNT,
                      '隐藏段写后未能唯一确认本次休息时间付码,转RETRY',
                      r.SHIFT_AFTER || '|' || v_hide_info);
              v_ng := v_ng + 1;
            END IF;
          END;
          CONTINUE;
        END IF;

        v_cur := f_cur_shift(r.EMPLOYEE_NO, r.LEAVE_DATE);

        IF v_cur LIKE 'ERR:%' THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                 RETRY_COUNT = NVL(RETRY_COUNT, 0) + 1,
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   'S19排班查询失败，未确认切割结果:' || v_cur, 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_RETRY, p_batch_id,
                  r.RETRY_COUNT, 'S19排班查询失败，转重试', v_cur);
          v_ng := v_ng + 1;
          CONTINUE;
        END IF;

        IF TRIM(r.SHIFT_AFTER) = 'FULL_CUT' OR TRIM(r.SHIFT_AFTER) LIKE 'MANUAL%' THEN
          IF v_cur IS NULL OR TRIM(v_cur) <> TRIM(NVL(r.SHIFT_BEFORE, '~')) THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, r.RETRY_COUNT,
                    '整段切除已核验(原班次已不在有效排班)',
                    'before=' || r.SHIFT_BEFORE || ' current=' || NVL(v_cur, 'NULL'));
            v_ok := v_ok + 1;
          ELSE
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                   RETRY_COUNT = NVL(RETRY_COUNT, 0) + 1,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_RETRY, p_batch_id, r.RETRY_COUNT,
                    '整段切除未生效:原班次仍存在', 'current=' || v_cur);
            v_ng := v_ng + 1;
          END IF;
        ELSE
          v_null_af := v_null_af + 1;
          v_ng := v_ng + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   'SHIFT_AFTER格式未识别，无法安全核验，转人工', 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  'SHIFT_AFTER格式未识别,已标记失败并转人工', r.SHIFT_AFTER);
        END IF;

      EXCEPTION
        WHEN OTHERS THEN
          v_ng := v_ng + 1;
          v_err_msg := SUBSTR(SQLERRM, 1, 4000);
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   'M6写后核验异常:' || v_err_msg, 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id,
                  r.RETRY_COUNT, '写后核验异常，已标记失败并转人工', v_err_msg);
      END;
    END LOOP;

    pkg_leave_parse.refresh_doc_status(p_batch_id);

    COMMIT;
    RETURN 'M6V2-AFTER:ok=' || v_ok || ' hide=' || v_hide || ' ng=' || v_ng ||
           ' hold=' || v_hold || ' noshift=' || v_null_af;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RETURN 'M6V2-AFTER:ERR:' || SUBSTR(SQLERRM, 1, 300);
  END sp_after_kni_cut_v2;

  -- --------------------------------------------------------------------------
  -- sp_recalc_after_restore：需求2 —— M4 整班还原后的"重新计算"
  -- --------------------------------------------------------------------------
  -- 场景：某员工某天有两笔请假 A(08:00-12:00) 与 B(14:00-18:00)，都已 SUCCESS 并切割。
  --   现在取消 A。M4 把原班次整个加回来 -> B 的切割效果被一并抹掉（14:00-18:00 又变上班）。
  -- 本过程在 M4 还原完成后运行：
  --   ① 查当天【剩余有效请假】（排除本批已被取消的原明细）
  --   ② 有剩余 -> 生成一条 SHIFT_CUT 明细（PENDING），S16 认领后由 S17 用同一套
  --      并集/差集逻辑重算，S18/S18b 重新下发
  --   ③ 无剩余 -> 整班还原就是正确答案，不动
  -- 只写明细表；不调 API、不改 Kronos。
  -- --------------------------------------------------------------------------
  FUNCTION sp_recalc_after_restore(p_batch_id IN VARCHAR2) RETURN VARCHAR2 IS
    -- KNI 的 DB Step 用 SELECT ... FROM DUAL 调函数，函数内做 DML/COMMIT
    -- 必须自治事务，否则 ORA-14551；也与 S11 外层事务解耦（S11 由 sp_after_kni_restore 收口）
    PRAGMA AUTONOMOUS_TRANSACTION;
    CURSOR c_rest IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.DOC_NO, d.DOC_VERSION,
             d.KRONOS_PAYCODE, s.SHIFT_BEFORE
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.DETAIL_ID;
    TYPE t_rest IS TABLE OF c_rest%ROWTYPE;
    v_rows t_rest;
    v_gen  NUMBER := 0;   -- 生成的 SHIFT_CUT 明细数
    v_none NUMBER := 0;   -- 无剩余请假，整班还原即正确
    v_has  NUMBER := 0;   -- 本批已有同人同日的切割明细，跳过
    v_bad  NUMBER := 0;   -- 异常
  BEGIN
    OPEN c_rest;
    FETCH c_rest BULK COLLECT INTO v_rows;
    CLOSE c_rest;

    FOR i IN 1 .. NVL(v_rows.COUNT, 0) LOOP
      DECLARE
        r    c_rest%ROWTYPE := v_rows(i);
        v_n  NUMBER;
        v_s  DATE;
        v_e  DATE;
        v_ex NUMBER;
        v_new_id NUMBER;
        v_err_msg VARCHAR2(4000);
      BEGIN
        -- 当天剩余有效请假：SUCCESS 的写入明细，且不在本批"已取消"之列
        SELECT COUNT(*), MIN(d.ACT_START), MAX(d.ACT_END)
          INTO v_n, v_s, v_e
          FROM LEAVE_DAILY_DETAIL d
         WHERE d.EMPLOYEE_NO = r.EMPLOYEE_NO
           AND TRUNC(d.LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
           AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
           AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
           AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
           AND d.ACT_START IS NOT NULL
           AND d.ACT_END   IS NOT NULL
           AND d.ACT_END   > d.ACT_START
           AND NOT EXISTS (
                 SELECT 1 FROM LEAVE_DAILY_DETAIL c
                  WHERE c.REF_DETAIL_ID = d.DETAIL_ID
                    AND c.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                    AND NVL(c.EXCEPTION_FLAG, 'N') = 'N'
                    AND (c.BATCH_ID = p_batch_id
                         OR c.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS));

        IF NVL(v_n, 0) = 0 THEN
          v_none := v_none + 1;
          CONTINUE;
        END IF;

        -- 防重复生成（两种来源都要挡）：
        --   ① 本批该人该日有【新增写入】明细 -> S15(sp_mark_result) 会逐条派生 SHIFT_CUT，
        --      S17 处理时按"当天全部有效请假"重算，覆盖范围已经完整，这里不再插
        --   ② 本批该人该日已有 SHIFT_CUT 明细（含 S15 已派生 / 前面循环已生成）
        SELECT COUNT(*) INTO v_ex
          FROM LEAVE_DAILY_DETAIL w
         WHERE w.BATCH_ID = p_batch_id
           AND w.EMPLOYEE_NO = r.EMPLOYEE_NO
           AND TRUNC(w.LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
           AND NVL(w.EXCEPTION_FLAG, 'N') = 'N'
           AND ( w.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
              OR w.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT );
        IF v_ex > 0 THEN
          v_has := v_has + 1;
          CONTINUE;
        END IF;

        INSERT INTO LEAVE_DAILY_DETAIL
            (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
             TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE, REF_DETAIL_ID,
             ACT_START, ACT_END, CALC_BASIS, STATUS)
        VALUES
            (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, r.DOC_NO, r.DOC_VERSION,
             r.EMPLOYEE_NO, r.LEAVE_DATE,
             PKG_LEAVE_CONST.C_TASK_SHIFT_CUT, 9, r.KRONOS_PAYCODE, r.DETAIL_ID,
             v_s, v_e,
             SUBSTR('{"derive":"M4还原后按剩余有效请假重算切割(需求2)",' ||
                    '"restore_detail":' || r.DETAIL_ID ||
                    ',"remain_cnt":' || v_n || '}', 1, 4000),
             PKG_LEAVE_CONST.C_STATUS_PENDING)
        RETURNING DETAIL_ID INTO v_new_id;

        IF r.SHIFT_BEFORE IS NOT NULL THEN
          INSERT INTO LEAVE_TASK_SHIFT_EXT (DETAIL_ID, SHIFT_BEFORE, CREATED_TIME, UPDATED_TIME)
          VALUES (v_new_id, r.SHIFT_BEFORE, SYSDATE, SYSDATE);
        END IF;

        v_gen := v_gen + 1;
        pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, 0,
                '还原后仍有' || v_n || '笔有效请假,已生成重算切割明细交S16',
                'shift=' || NVL(r.SHIFT_BEFORE, 'NULL') ||
                ' remain=' || NVL(v_n, 0));
      EXCEPTION
        WHEN OTHERS THEN
          v_bad := v_bad + 1;
          v_err_msg := SUBSTR(SQLERRM, 1, 4000);
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '重算切割明细生成失败:' || v_err_msg, 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          BEGIN
            pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, 0,
                    '重算切割明细生成失败，保留整班还原结果并阻断批次收口',
                    SUBSTR(v_err_msg, 1, 300));
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
      END;
    END LOOP;

    COMMIT;
    -- 单行重算失败已置 FAILED + EXCEPTION_FLAG='Y'，不返回 ERR: 避免中断后续 IF4/IF5/IF6；
    -- 仅顶层致命异常在 WHEN OTHERS 返回 'M6V2-RECALC:ERR:'。
    RETURN 'M6V2-RECALC:gen=' || v_gen || ' fullrestore=' || v_none ||
           ' exists=' || v_has || ' err=' || v_bad;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RETURN 'M6V2-RECALC:ERR:' || SUBSTR(SQLERRM, 1, 300);
  END sp_recalc_after_restore;

  -- --------------------------------------------------------------------------
  -- 74号新增：sp_recalc_wait —— 无排班历史明细的跨批补偿重挂
  -- 由 S02 建批后调用（见 74.3）。扫全库 WAIT_RECALC 明细，当前已能查到
  -- 有效班次的重挂到新批 + 状态回 PENDING，交本轮 S16/S17 按当前班次重算。
  -- 🔒 全程只写明细表和日志，不碰 Kronos；幂等（重挂后状态变 PENDING 不再命中）。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_recalc_wait(p_batch_id IN VARCHAR2) IS
    PRAGMA AUTONOMOUS_TRANSACTION;   -- KNI DB Step 内做 DML 必须自治，否则 ORA-14551
    v_cnt       NUMBER := 0;
    v_skip      NUMBER := 0;
    v_cur       VARCHAR2(200);
    v_isrunning NUMBER := 0;
  BEGIN
    -- 防御：目标批必须是当前 RUNNING 批，避免挂到不存在/DONE 批造成二次悬空
    SELECT COUNT(*) INTO v_isrunning
      FROM LEAVE_BATCH
     WHERE BATCH_ID = p_batch_id AND BATCH_STATUS = 'RUNNING';
    IF v_isrunning = 0 THEN
      RETURN;
    END IF;

    FOR r IN (
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.BATCH_ID AS OLD_BATCH,
             d.RETRY_COUNT, d.EXCEPTION_REASON
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.STATUS = 'WAIT_RECALC'
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
         AND TRUNC(d.LEAVE_DATE) < TRUNC(SYSDATE) - 90
       ORDER BY d.LEAVE_DATE, d.DETAIL_ID
    ) LOOP
      BEGIN
        -- 人员主数据缺失 → 环境差异，继续等（不转人工、不重挂）
        IF NOT f_emp_exists(r.EMPLOYEE_NO) THEN
          v_skip := v_skip + 1;
          CONTINUE;
        END IF;

        -- 重新校验当前排班：仍无班次 / 查询报错 → 继续等
        v_cur := f_cur_shift(r.EMPLOYEE_NO, r.LEAVE_DATE);
        IF v_cur IS NULL OR v_cur LIKE 'ERR:%' THEN
          v_skip := v_skip + 1;
          CONTINUE;
        END IF;

        -- 排班已补：重挂到当前批 + 回 PENDING + 清等待标记
        -- SHIFT_AFTER 留空，由 S17 按当前班次重新算出 HIDE/FULL_CUT
        UPDATE LEAVE_DAILY_DETAIL
           SET BATCH_ID = p_batch_id,
               STATUS = PKG_LEAVE_CONST.C_STATUS_PENDING,
               EXCEPTION_REASON = SUBSTR(NVL(r.EXCEPTION_REASON || ';', '') ||
                 '排班已补(' || v_cur || '),重挂批次' || p_batch_id || '待重算(74号)', 1, 4000),
               UPDATED_TIME = SYSDATE
         WHERE DETAIL_ID = r.DETAIL_ID;
        pr_set_shift_after(r.DETAIL_ID, NULL);
        pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PENDING, p_batch_id, r.RETRY_COUNT,
                'WAIT_RECALC:排班已补,重挂待重算',
                'shift=' || v_cur || ' from=' || r.OLD_BATCH);
        v_cnt := v_cnt + 1;
      EXCEPTION
        WHEN OTHERS THEN
          pr_log2(r.DETAIL_ID, 'WAIT_RECALC', p_batch_id, r.RETRY_COUNT,
                  '等待重算重挂异常:' || SUBSTR(SQLERRM, 1, 200));
      END;
    END LOOP;

    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_recalc_wait 批次' || p_batch_id ||
                         ' 重挂=' || v_cnt || ' 继续等待=' || v_skip);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_recalc_wait;

END pkg_shift_cut_v2;
/
