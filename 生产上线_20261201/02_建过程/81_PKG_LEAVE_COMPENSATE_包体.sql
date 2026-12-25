-- ============================================================================
-- 56.2 pkg_leave_compensate 包体 —— 72号 71列重构修复版
-- 生成：2026-11-26（在 56.2 基础上仅修承载付码取数，其余逐字未动）
-- 修复点：原 api_query_kronos 第80/83行查
--   BPM_LEAVE_TYPE_MAP.VERIFY_PAYCODE / .KRONOS_PAYCODE（71号已删两列）
--   → ORA-00904 "M"."KRONOS_PAYCODE" → 包体 INVALID → IF6/S20 不可用。
--   按 67/71 号定案：明细.KRONOS_PAYCODE 已是 M2 按工作日历派生的真实付码，
--   自身即承载小时，核对直接取自身（与 05 包 pr_m5_verify_paycode 恒等函数同口径）。
-- 编译：整段选中 CREATE OR REPLACE PACKAGE BODY ... END; / 一次 F8。
-- ============================================================================
CREATE OR REPLACE PACKAGE BODY pkg_leave_compensate IS

  -- 本地视图核对总开关：TRUE=走本地视图核对；FALSE=退回未配置(全部保守处理)
  -- 本轮上线置 TRUE。若需临时停用，改此值重编译本包体即可，无需改其他对象。
  G_LOCAL_VERIFY BOOLEAN := TRUE;

  -- --------------------------------------------------------------------------
  -- 自治事务日志(需求9) —— 与 06 号原包一致，未改动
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

  -- --------------------------------------------------------------------------
  -- api_query_kronos：Kronos 实际数据核对（本地视图通道）
  -- 判据与 M3~M6 写后核对同源，按 TASK_TYPE 分派；出参语义见 44 号说明。
  -- --------------------------------------------------------------------------
  PROCEDURE api_query_kronos(p_detail_id    IN  NUMBER,
                             p_actual_done  OUT BOOLEAN,
                             p_actual_state OUT VARCHAR2) IS
    v_d          LEAVE_DAILY_DETAIL%ROWTYPE;
    v_personid   VARCHAR2(50);
    v_vpay       VARCHAR2(100);
    v_expect     NUMBER;
    v_cnt        NUMBER := 0;
    v_sum_sec    NUMBER := 0;
    v_target_wft VARCHAR2(100);
    v_shift_ids  VARCHAR2(2000);
    v_want_shift VARCHAR2(100);
  BEGIN
    p_actual_done  := FALSE;
    p_actual_state := 'NOT_VERIFIABLE';

    IF NOT G_LOCAL_VERIFY THEN
      p_actual_state := 'API_QUERY_NOT_CONFIGURED';
      RETURN;
    END IF;

    BEGIN
      SELECT * INTO v_d FROM LEAVE_DAILY_DETAIL WHERE DETAIL_ID = p_detail_id;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        p_actual_state := 'NO_DETAIL';
        RETURN;
    END;

    -- 跨环境不同源保护：人员主数据必须能在 Kronos 视图查到 PERSONID
    BEGIN
      EXECUTE IMMEDIATE
        'SELECT MAX(personid) FROM vp_employeev42 WHERE personnum = :1'
        INTO v_personid USING v_d.EMPLOYEE_NO;
    EXCEPTION
      WHEN OTHERS THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
    END;
    IF v_personid IS NULL OR LENGTH(v_personid) = 0 THEN
      p_actual_state := 'NOT_VERIFIABLE';
      RETURN;
    END IF;

    -- M5 写入：承载付码当日去重合计 vs 期望时长
    -- 72号修复：71号删了 BPM_LEAVE_TYPE_MAP.VERIFY_PAYCODE/.KRONOS_PAYCODE，
    --   且 67号起核对统一按明细真实付码（05 包 pr_m5_verify_paycode 恒等），
    --   直接取明细付码，不再查映射表。
    IF v_d.TASK_TYPE = 'WRITE_PAYCODE' THEN
      v_vpay := v_d.KRONOS_PAYCODE;
      IF v_vpay IS NULL THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
      END IF;

      -- 2026-12-22 修复: 同人同日同付码多段(如上午4h+下午4h)按当日有效写入合计校验，避免误判 CONFLICT
      SELECT GREATEST(
               ROUND(NVL(v_d.ACT_DURATION, 0) * 3600),
               NVL(SUM(ROUND(NVL(w.ACT_DURATION, 0) * 3600)), 0)
             )
        INTO v_expect
        FROM LEAVE_DAILY_DETAIL w
       WHERE w.EMPLOYEE_NO = v_d.EMPLOYEE_NO
         AND TRUNC(w.LEAVE_DATE) = TRUNC(v_d.LEAVE_DATE)
         AND w.TASK_TYPE = 'WRITE_PAYCODE'
         AND NVL(w.EXCEPTION_FLAG, 'N') = 'N'
         AND w.KRONOS_PAYCODE = v_vpay
         AND (
              w.DETAIL_ID = v_d.DETAIL_ID
              OR w.STATUS IN ('PROCESSING', 'RETRY')
              OR (w.STATUS = 'SUCCESS'
                  AND NOT EXISTS (
                        SELECT 1 FROM LEAVE_DAILY_DETAIL c
                         WHERE c.REF_DETAIL_ID = w.DETAIL_ID
                           AND c.TASK_TYPE = 'CANCEL_PAYCODE'
                           AND c.STATUS = 'SUCCESS'
                      ))
             );
      BEGIN
        EXECUTE IMMEDIATE
          'SELECT COUNT(*), NVL(SUM(g.sec), 0) FROM ( ' ||
          '  SELECT t.WFCTOTALID, MAX(t.TIMEINSECONDS) AS sec ' ||
          '    FROM vp_totals t ' ||
          '   WHERE t.PERSONNUM = :1 ' ||
          '     AND TRUNC(t.APPLYDATE) = TRUNC(:2) ' ||
          '     AND t.PAYCODENAME = :3 ' ||
          '   GROUP BY t.WFCTOTALID ) g'
          INTO v_cnt, v_sum_sec
          USING v_d.EMPLOYEE_NO, v_d.LEAVE_DATE, v_vpay;
      EXCEPTION
        WHEN OTHERS THEN
          p_actual_state := 'NOT_VERIFIABLE';
          RETURN;
      END;

      -- 2026-12-22 修复: 与 M5(pr_verify_m5) 同口径, vp_totals 无记录时兜底查
      -- VP_PAYCODEEDITSCHD(远期/跨周期/未汇总进 vp_totals 的排班付码),避免 M7 误把
      -- M5 已成功核对的明细覆写为 FAILED。
      IF v_cnt = 0 THEN
        BEGIN
          EXECUTE IMMEDIATE
            'SELECT COUNT(*), NVL(SUM(s.PCETIMEINSECONDS), 0) ' ||
            '  FROM vp_paycodeeditschd s ' ||
            ' WHERE s.PERSONNUM = :1 ' ||
            '   AND s.SHIFTSTARTDATE >= TRUNC(:2) ' ||
            '   AND s.SHIFTSTARTDATE <  TRUNC(:2) + 1 ' ||
            '   AND s.PAYCODENAME = :3'
            INTO v_cnt, v_sum_sec
            USING v_d.EMPLOYEE_NO, v_d.LEAVE_DATE, v_d.LEAVE_DATE, v_vpay;
        EXCEPTION
          WHEN OTHERS THEN
            v_cnt := 0;
        END;
      END IF;

      p_actual_state := 'NORMAL';
      IF v_cnt = 0 THEN
        p_actual_done := FALSE;
      ELSIF v_sum_sec + 60 >= v_expect AND v_sum_sec - 60 <= v_expect THEN
        p_actual_done := TRUE;
      ELSIF v_sum_sec + 60 < v_expect THEN
        p_actual_done := FALSE;
      ELSE
        p_actual_state := 'CONFLICT';
      END IF;

    -- M3 取消：目标发生是否已消失
    ELSIF v_d.TASK_TYPE = 'CANCEL_PAYCODE' THEN
      DECLARE
        v_m3_target_ids VARCHAR2(1000);
      BEGIN
        SELECT MAX(TARGET_IDS) INTO v_m3_target_ids
          FROM LEAVE_TASK_VERIFY_EXT
         WHERE DETAIL_ID = v_d.DETAIL_ID
           AND STEP_CODE = 'M3';
        IF v_m3_target_ids IS NULL THEN
          p_actual_state := 'NOT_VERIFIABLE';
          RETURN;
        END IF;
        v_target_wft := TRIM(SUBSTR(v_m3_target_ids, 1,
                                    INSTR(v_m3_target_ids || '/', '/') - 1));
      END;
      IF v_target_wft IS NULL OR LENGTH(v_target_wft) = 0 THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
      END IF;
      IF v_target_wft = 'SCHD' THEN
        BEGIN
          EXECUTE IMMEDIATE
            'SELECT COUNT(*) FROM vp_paycodeeditschd s ' ||
            ' WHERE s.PERSONNUM = :1 ' ||
            '   AND s.SHIFTSTARTDATE >= TRUNC(:2) ' ||
            '   AND s.SHIFTSTARTDATE <  TRUNC(:2) + 1 ' ||
            '   AND s.PAYCODENAME = :3'
            INTO v_cnt
            USING v_d.EMPLOYEE_NO, v_d.LEAVE_DATE, v_d.LEAVE_DATE, v_d.KRONOS_PAYCODE;
        EXCEPTION
          WHEN OTHERS THEN
            p_actual_state := 'NOT_VERIFIABLE';
            RETURN;
        END;
      ELSE
        BEGIN
          EXECUTE IMMEDIATE
            'SELECT COUNT(*) FROM vp_totals t ' ||
            ' WHERE TO_CHAR(t.WFCTOTALID) = :1 ' ||
            '   AND t.PERSONNUM = :2 ' ||
            '   AND TRUNC(t.APPLYDATE) = TRUNC(:3)'
            INTO v_cnt
            USING v_target_wft, v_d.EMPLOYEE_NO, v_d.LEAVE_DATE;
        EXCEPTION
          WHEN OTHERS THEN
            p_actual_state := 'NOT_VERIFIABLE';
            RETURN;
        END;
      END IF;
      p_actual_state := 'NORMAL';
      p_actual_done  := (v_cnt = 0);

    -- M4 还原 / M6 切割：当日有效排班与 SHIFT_BEFORE 的关系
    ELSIF v_d.TASK_TYPE IN ('RESTORE_SHIFT', 'SHIFT_CUT') THEN
      DECLARE
        v_shift_before VARCHAR2(200);
        v_shift_after  VARCHAR2(200);
      BEGIN
        SELECT MAX(SHIFT_BEFORE), MAX(SHIFT_AFTER)
          INTO v_shift_before, v_shift_after
          FROM LEAVE_TASK_SHIFT_EXT
         WHERE DETAIL_ID = v_d.DETAIL_ID;
        -- 隐藏段模式(HIDE:%)通过 S18 写入「休息时间」排班付码：
        -- 回读 VP_PAYCODEEDITSCHD / VP_TOTALS 核对真实写入结果，不再盲目返回 NOT_VERIFIABLE
        IF v_d.TASK_TYPE = 'SHIFT_CUT' AND TRIM(NVL(v_shift_after, '')) LIKE 'HIDE:%' THEN
          DECLARE
            v_h_trim VARCHAR2(200) := TRIM(v_shift_after);
            v_h_hm   VARCHAR2(5);
            v_h_txt  VARCHAR2(40) := REGEXP_SUBSTR(v_h_trim, '[^:]+$', 1, 1);
            v_h_exp  NUMBER := 0;
            v_h_cnt  NUMBER := 0;
          BEGIN
            IF REGEXP_LIKE(v_h_trim, '^HIDE:[0-9]{2}:[0-9]{2}:') THEN
              v_h_hm := SUBSTR(v_h_trim, 6, 5);
            END IF;
            BEGIN
              v_h_exp := ROUND(TO_NUMBER(v_h_txt, '9990.99', 'NLS_NUMERIC_CHARACTERS=''.,''') * 3600);
            EXCEPTION
              WHEN OTHERS THEN v_h_exp := 0;
            END;
            SELECT COUNT(*)
              INTO v_h_cnt
              FROM vp_paycodeeditschd s
             WHERE s.PERSONNUM = v_d.EMPLOYEE_NO
               AND s.SHIFTSTARTDATE >= TRUNC(v_d.LEAVE_DATE)
               AND s.SHIFTSTARTDATE <  TRUNC(v_d.LEAVE_DATE) + 1
               AND s.PAYCODENAME = '休息时间'
               AND (v_h_hm IS NULL OR TO_CHAR(s.SHIFTSTARTDATE, 'HH24:MI') = v_h_hm)
               AND (v_h_exp <= 0 OR ABS(s.PCETIMEINSECONDS - v_h_exp) <= 60);
            IF v_h_cnt = 0 THEN
              SELECT COUNT(*)
                INTO v_h_cnt
                FROM (SELECT t.WFCTOTALID, MAX(t.TIMEINSECONDS) AS GRP_SEC
                        FROM vp_totals t
                       WHERE t.PERSONNUM = v_d.EMPLOYEE_NO
                         AND t.WFCTOTALID IS NOT NULL
                         AND t.APPLYDATE >= TRUNC(v_d.LEAVE_DATE)
                         AND t.APPLYDATE <  TRUNC(v_d.LEAVE_DATE) + 1
                         AND t.PAYCODENAME = '休息时间'
                         AND (v_h_hm IS NULL OR TO_CHAR(t.STARTDTM, 'HH24:MI') = v_h_hm)
                       GROUP BY t.WFCTOTALID) g
               WHERE (v_h_exp <= 0 OR ABS(g.GRP_SEC - v_h_exp) <= 60);
            END IF;
            p_actual_state := 'NORMAL';
            p_actual_done  := (v_h_cnt > 0);
            RETURN;
          EXCEPTION
            WHEN OTHERS THEN
              p_actual_state := 'NOT_VERIFIABLE';
              RETURN;
          END;
        END IF;
        IF v_shift_before IS NULL THEN
          p_actual_state := 'NOT_VERIFIABLE';
          RETURN;
        END IF;
        v_want_shift := TRIM(v_shift_before);
      END;
      BEGIN
        EXECUTE IMMEDIATE
          'SELECT LISTAGG(sa.shiftcodeid, '','') WITHIN GROUP (ORDER BY sa.shiftcodeid) ' ||
          '  FROM shiftassignmnt sa ' ||
          ' WHERE sa.employeeid = :1 ' ||
          '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
          '   AND sa.deletedsw = 0 AND sa.shifttypeid = 1'
          INTO v_shift_ids
          USING v_personid, v_d.LEAVE_DATE;
      EXCEPTION
        WHEN OTHERS THEN
          p_actual_state := 'NOT_VERIFIABLE';
          RETURN;
      END;
      p_actual_state := 'NORMAL';
      IF v_d.TASK_TYPE = 'RESTORE_SHIFT' THEN
        p_actual_done := (v_shift_ids IS NOT NULL AND
                          INSTR(',' || v_shift_ids || ',',
                                ',' || v_want_shift || ',') > 0);
      ELSE
        p_actual_done := (v_shift_ids IS NULL OR
                          INSTR(',' || v_shift_ids || ',',
                                ',' || v_want_shift || ',') = 0);
      END IF;

    ELSE
      p_actual_state := 'NOT_VERIFIABLE';
    END IF;

  EXCEPTION
    WHEN OTHERS THEN
      p_actual_done  := FALSE;
      p_actual_state := 'NOT_VERIFIABLE';
  END api_query_kronos;

  -- --------------------------------------------------------------------------
  -- sp_compensate ：与 44.1 逐字一致，未改动
  -- --------------------------------------------------------------------------
  PROCEDURE sp_compensate(p_batch_id IN VARCHAR2) IS
    v_done    BOOLEAN;
    v_state   VARCHAR2(200);
    v_fixed   NUMBER := 0;
    v_retry   NUMBER := 0;
    v_conf    NUMBER := 0;
    v_skipped NUMBER := 0;
  BEGIN
    FOR r IN (
      SELECT d.*
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.BATCH_ID = p_batch_id
         AND ( d.STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED
            OR (d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
                AND d.UPDATED_TIME < SYSDATE - 10 / 1440)
            OR (d.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                AND EXISTS (SELECT 1
                              FROM LEAVE_DOC_STATUS s
                             WHERE s.DOC_NO      = d.DOC_NO
                               AND s.DOC_VERSION = d.DOC_VERSION
                               AND s.DOC_STATUS  <> 'COMPLETED')) )
       ORDER BY EMPLOYEE_NO, LEAVE_DATE, DETAIL_ID)
    LOOP
      BEGIN
        api_query_kronos(r.DETAIL_ID, v_done, v_state);

        IF v_state = 'NOT_VERIFIABLE' THEN
          pr_log(r.DETAIL_ID, C_STEP_M7, 'SKIP', p_batch_id, r.RETRY_COUNT,
                 '补偿:Kronos本地视图不可核对(跨环境/主数据缺失/异常),保守跳过不改状态',
                 r.KRONOS_RECORD_ID, v_state);
          v_skipped := v_skipped + 1;
          CONTINUE;
        END IF;

        IF v_state IN ('API_QUERY_NOT_CONFIGURED', 'NOT_IMPLEMENTED', 'NO_DETAIL') THEN
          IF r.STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                   RETRY_COUNT = CASE WHEN STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY
                                      THEN NVL(RETRY_COUNT, 0)
                                      ELSE NVL(RETRY_COUNT, 0) + 1 END,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_RETRY,
                   p_batch_id,
                   CASE WHEN r.STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY
                        THEN NVL(r.RETRY_COUNT, 0)
                        ELSE NVL(r.RETRY_COUNT, 0) + 1 END,
                   '补偿:查询通道不可用,置待重试(需求8)', NULL, v_state);
            v_retry := v_retry + 1;
          ELSE
            v_skipped := v_skipped + 1;
          END IF;
          CONTINUE;
        END IF;

        IF v_state = 'CONFLICT' THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                                    '补偿核对:Kronos 实际数据与本地状态冲突,转人工(需求8)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_FAILED,
                 p_batch_id, r.RETRY_COUNT, '补偿核对:实际与本地冲突,转人工',
                 r.KRONOS_RECORD_ID, v_state);
          v_conf := v_conf + 1;
        ELSIF v_done AND r.STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                                    '补偿修正:Kronos 实际已符合预期,本地状态修正为成功,避免重复写入(需求8)', 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 p_batch_id, r.RETRY_COUNT,
                 '补偿修正:实际已符合预期,本地修正为成功', r.KRONOS_RECORD_ID, v_state);
          v_fixed := v_fixed + 1;
        ELSIF v_done AND r.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
          NULL;
        ELSE
          IF r.STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                   RETRY_COUNT = CASE WHEN STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY
                                      THEN NVL(RETRY_COUNT, 0)
                                      ELSE NVL(RETRY_COUNT, 0) + 1 END,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_RETRY,
                   p_batch_id,
                   CASE WHEN r.STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY
                        THEN NVL(r.RETRY_COUNT, 0)
                        ELSE NVL(r.RETRY_COUNT, 0) + 1 END,
                   '补偿:Kronos 实际未符合预期,置待重试(需求8)', NULL, v_state);
            v_retry := v_retry + 1;
          ELSE
            UPDATE LEAVE_DAILY_DETAIL
               SET EXCEPTION_FLAG = 'Y',
                   EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                                      '补偿核对:本地成功但 Kronos 实际无记录,转人工(需求8)', 1, 4000),
                   STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_FAILED,
                   p_batch_id, r.RETRY_COUNT, '补偿核对:本地成功但 Kronos 无记录,转人工',
                   r.KRONOS_RECORD_ID, v_state);
            v_conf := v_conf + 1;
          END IF;
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_FAILED,
                 p_batch_id, r.RETRY_COUNT, SQLERRM);
      END;
    END LOOP;

    pkg_leave_parse.refresh_doc_status(p_batch_id);
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_compensate 批次 ' || p_batch_id ||
                         ' 修正成功 ' || v_fixed || ' / 置待重试 ' || v_retry ||
                         ' / 冲突转人工 ' || v_conf || ' / 保守跳过 ' || v_skipped);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_compensate;

  -- --------------------------------------------------------------------------
  -- sp_close_batch ：与 44.1 逐字一致，未改动
  -- --------------------------------------------------------------------------
  PROCEDURE sp_close_batch(p_batch_id IN VARCHAR2) IS
    v_doc   NUMBER;
    v_total NUMBER;
    v_ok    NUMBER;
    v_fail  NUMBER;
    v_retry NUMBER;
    v_exc   NUMBER;
  BEGIN
    pkg_leave_parse.refresh_doc_status(p_batch_id);

    SELECT COUNT(DISTINCT DOC_NO || '#' || TO_CHAR(DOC_VERSION))
      INTO v_doc
      FROM LEAVE_DAILY_DETAIL
     WHERE BATCH_ID = p_batch_id;

    SELECT COUNT(*),
           NVL(SUM(CASE WHEN STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN 1 ELSE 0 END), 0),
           NVL(SUM(CASE WHEN STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED  THEN 1 ELSE 0 END), 0),
           NVL(SUM(CASE WHEN STATUS IN (PKG_LEAVE_CONST.C_STATUS_RETRY,
                                        PKG_LEAVE_CONST.C_STATUS_PENDING) THEN 1 ELSE 0 END), 0),
           NVL(SUM(CASE WHEN EXCEPTION_FLAG = 'Y' THEN 1 ELSE 0 END), 0)
      INTO v_total, v_ok, v_fail, v_retry, v_exc
      FROM LEAVE_DAILY_DETAIL
     WHERE BATCH_ID = p_batch_id;

    DBMS_OUTPUT.PUT_LINE('======== 批次 ' || p_batch_id || ' 收尾汇总 ========');
    DBMS_OUTPUT.PUT_LINE('涉及单据数 : ' || v_doc);
    DBMS_OUTPUT.PUT_LINE('明细总数   : ' || v_total);
    DBMS_OUTPUT.PUT_LINE('处理成功   : ' || v_ok);
    DBMS_OUTPUT.PUT_LINE('处理失败   : ' || v_fail);
    DBMS_OUTPUT.PUT_LINE('待处理/待重试: ' || v_retry);
    DBMS_OUTPUT.PUT_LINE('异常转人工 : ' || v_exc);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_close_batch;

  -- ==========================================================================
  -- 56 号新增：sp_requeue_retry —— RETRY 闭环核心
  -- ==========================================================================
  PROCEDURE sp_requeue_retry(p_new_batch_id IN VARCHAR2) IS
    v_cnt       NUMBER := 0;
    v_pend      NUMBER := 0;
    v_manual    NUMBER := 0;
    v_new_retry NUMBER;
    v_is_running NUMBER := 0;
  BEGIN
    -- 空批号保护（f_new_batch 撞串行门返回 NULL 时，S02 分支会在调用前就 RETURN，
    -- 这里再做一层防御，避免误把历史 RETRY 挂到 NULL 批）
    IF p_new_batch_id IS NULL OR LENGTH(p_new_batch_id) = 0 THEN
      DBMS_OUTPUT.PUT_LINE('sp_requeue_retry 跳过：新批号为空');
      RETURN;
    END IF;

    -- 🔴 目标批必须是当前 RUNNING 批（防御）：
    --   ① 游标条件是 BATCH_ID <> p_new_batch_id，若传入的是假批号/DONE批，
    --      会把历史 RETRY 全量重挂过去 → 误挂到不存在的批，链路取不到、二次悬空；
    --   ② 有了这道闸，才能用一个不存在的批号做"零写库通道自检"（见 56.3 V2）。
    SELECT COUNT(*) INTO v_is_running
      FROM LEAVE_BATCH
     WHERE BATCH_ID = p_new_batch_id
       AND BATCH_STATUS = 'RUNNING';
    IF v_is_running = 0 THEN
      DBMS_OUTPUT.PUT_LINE('sp_requeue_retry 跳过：批 ' || p_new_batch_id ||
                           ' 不是当前 RUNNING 批，不重挂');
      RETURN;
    END IF;

    -- ------------------------------------------------------------------------
    -- ① 达上限的 RETRY → FAILED + 转人工，不再重挂（避免无限循环）
    --    失败次数由各执行/核验步骤(M3/M5/M6/M7)在真实失败时累加，此处不再重复 +1
    -- ------------------------------------------------------------------------
    FOR r IN (
      SELECT d.DETAIL_ID, d.RETRY_COUNT, d.BATCH_ID
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY
         AND d.EXCEPTION_FLAG = 'N'
         AND NVL(d.RETRY_COUNT, 0) >= PKG_LEAVE_CONST.C_RETRY_LIMIT
         AND (d.BATCH_ID IS NULL OR d.BATCH_ID <> p_new_batch_id)
         AND d.TASK_TYPE IN ('WRITE_PAYCODE', 'CANCEL_PAYCODE',
                             'RESTORE_SHIFT', 'SHIFT_CUT', 'DELETE_CUT_SHIFT')
    ) LOOP
      UPDATE LEAVE_DAILY_DETAIL
         SET STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
             EXCEPTION_FLAG = 'Y',
             EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
               'RETRY累计失败' || NVL(r.RETRY_COUNT, 0) ||
               '次达上限,转人工(56号RETRY闭环)', 1, 4000),
             UPDATED_TIME = SYSDATE
       WHERE DETAIL_ID = r.DETAIL_ID;
      pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_FAILED,
             p_new_batch_id, NVL(r.RETRY_COUNT, 0),
             'RETRY闭环:累计失败达上限转人工,原批次=' || NVL(r.BATCH_ID, '(空)'),
             NULL, NVL(r.BATCH_ID, '(空)'));
      v_manual := v_manual + 1;
    END LOOP;

    -- ------------------------------------------------------------------------
    -- ② 未达上限的 RETRY → 仅重挂到新批、不重复累加 RETRY_COUNT、状态保持 RETRY
    --    ⚠ 不改成 PENDING：sp_claim 本就认 PENDING/RETRY，保持 RETRY 可使
    --      本轮未跑到该步时下轮仍能再次重挂；改 PENDING 反而使重挂条件失效。
    --    每次重挂前写 REQUEUE 日志，API_RESPONSE 存原批次 → 追溯链不断。
    -- ------------------------------------------------------------------------
    FOR r IN (
      SELECT d.DETAIL_ID, d.RETRY_COUNT, d.BATCH_ID
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY
         AND d.EXCEPTION_FLAG = 'N'
         AND NVL(d.RETRY_COUNT, 0) < PKG_LEAVE_CONST.C_RETRY_LIMIT
         AND (d.BATCH_ID IS NULL OR d.BATCH_ID <> p_new_batch_id)
         AND d.TASK_TYPE IN ('WRITE_PAYCODE', 'CANCEL_PAYCODE',
                             'RESTORE_SHIFT', 'SHIFT_CUT', 'DELETE_CUT_SHIFT')
       ORDER BY d.DETAIL_ID
    ) LOOP
      v_new_retry := NVL(r.RETRY_COUNT, 0);
      pr_log(r.DETAIL_ID, C_STEP_M7, 'REQUEUE', p_new_batch_id, v_new_retry,
             'RETRY跨批重挂:原批次=' || NVL(r.BATCH_ID, '(空)') ||
             ' → 新批次=' || p_new_batch_id || ',交本轮各Step重新领取',
             NULL, NVL(r.BATCH_ID, '(空)'));
      UPDATE LEAVE_DAILY_DETAIL
         SET BATCH_ID = p_new_batch_id,
             UPDATED_TIME = SYSDATE
       WHERE DETAIL_ID = r.DETAIL_ID;
      v_cnt := v_cnt + 1;
    END LOOP;

    -- ------------------------------------------------------------------------
    -- ③ 2026-12-18 新增：遗留正常 PENDING（EXCEPTION_FLAG='N'）自动跨批结转
    --    背景：若上一批正常待办超过 sp_claim 单批限流（或批次异常中断），
    --    遗留在已收口批次中的 PENDING 正常明细若不重挂会永久漏发。
    --    结转不增加 RETRY_COUNT（本身并非失败重试），状态保持 PENDING。
    -- ------------------------------------------------------------------------
    FOR r IN (
      SELECT d.DETAIL_ID, d.RETRY_COUNT, d.BATCH_ID
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.STATUS = PKG_LEAVE_CONST.C_STATUS_PENDING
         AND d.EXCEPTION_FLAG = 'N'
         AND (d.BATCH_ID IS NULL OR d.BATCH_ID <> p_new_batch_id)
         AND d.TASK_TYPE IN ('WRITE_PAYCODE', 'CANCEL_PAYCODE',
                             'RESTORE_SHIFT', 'SHIFT_CUT', 'DELETE_CUT_SHIFT')
       ORDER BY d.DETAIL_ID
    ) LOOP
      pr_log(r.DETAIL_ID, C_STEP_M7, 'REQUEUE', p_new_batch_id, NVL(r.RETRY_COUNT, 0),
             'PENDING跨批结转:原批次=' || NVL(r.BATCH_ID, '(空)') ||
             ' → 新批次=' || p_new_batch_id || ',交本轮各Step正常领取',
             NULL, NVL(r.BATCH_ID, '(空)'));
      UPDATE LEAVE_DAILY_DETAIL
         SET BATCH_ID = p_new_batch_id,
             UPDATED_TIME = SYSDATE
       WHERE DETAIL_ID = r.DETAIL_ID;
      v_pend := v_pend + 1;
    END LOOP;

    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_requeue_retry 批次 ' || p_new_batch_id ||
                         ' REQUEUE=' || v_cnt || ' PENDING=' || v_pend || ' MANUAL=' || v_manual);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_requeue_retry;

END pkg_leave_compensate;
/
