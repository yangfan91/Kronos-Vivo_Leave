-- ============================================================================
-- 50.2 包体：pkg_leave_cut_clear
-- 生成：2026-11-20 15:55
-- 编译：单独选中本文件整段 F8（包头 50.1 必须先编译通过）
-- ----------------------------------------------------------------------------
-- 触发条件（只认「已切割的半天假取消」，不碰其它取消单）：
--   本批 RESTORE_SHIFT 明细，同人同日存在 SHIFT_CUT 明细且 SHIFT_AFTER LIKE 'HIDE:%'
-- 动作：
--   S09B 认领 → 插一条 DELETE_CUT_SHIFT(PROCESSING) + 把 RESTORE_SHIFT 复位 PROCESSING
--   S09C KNI Delete（按工号+日期清空该员工当天全部排班项，用户 2026-11-20 拍板口径）
--   S09D 收口 → 当天有效排班=0 才放行 S10 插回原班；否则转人工、S10 自然 0 行
-- 口径说明：
--   * TASK_TYPE 用字面量 'DELETE_CUT_SHIFT'，不改 PKG_LEAVE_CONST，避免重编风暴
--   * 本地视图查不到员工 / 查询失败 → FAILED/RETRY，禁止按「已下发」放行
--   * EXCEPTION_FLAG='Y' 是让 S10 的 L2 Source 自然过滤掉的有效闸门
-- ============================================================================
CREATE OR REPLACE PACKAGE BODY pkg_leave_cut_clear IS

  C_TASK CONSTANT VARCHAR2(30) := 'DELETE_CUT_SHIFT';
  C_STEP CONSTANT VARCHAR2(30) := 'M4_CLEAR_CUT';

  -- 写处理日志（失败不影响主流程）
  PROCEDURE pr_log2(p_detail IN NUMBER,
                    p_status IN VARCHAR2,
                    p_batch  IN VARCHAR2,
                    p_msg    IN VARCHAR2,
                    p_api    IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    INSERT INTO LEAVE_PROCESS_LOG
      (LOG_ID, DETAIL_ID, STEP_CODE, STATUS, BATCH_ID, RETRY_COUNT,
       ERROR_MESSAGE, API_RESPONSE)
    VALUES
      (SEQ_LEAVE_PROCESS_LOG.NEXTVAL, p_detail, C_STEP, p_status, p_batch, 0,
       SUBSTR(p_msg, 1, 4000), SUBSTR(NVL(p_api, ' '), 1, 4000));
  EXCEPTION
    WHEN OTHERS THEN NULL;
  END pr_log2;

  -- 工号 → EMPLOYEEID；查不到返回 NULL（测试环境人员主数据不全属已知差异）
  FUNCTION f_emp_id(p_emp IN VARCHAR2) RETURN NUMBER IS
    v NUMBER;
  BEGIN
    SELECT MAX(PERSONID) INTO v FROM VP_EMPLOYEEV42 WHERE PERSONNUM = p_emp;
    RETURN v;
  EXCEPTION
    WHEN OTHERS THEN RETURN NULL;
  END f_emp_id;

  -- 当天有效排班行数（动态 SQL，与 05/46 包同写法）
  -- 返回 -1 = 查询失败
  FUNCTION f_active_cnt(p_empid IN NUMBER, p_date IN DATE) RETURN NUMBER IS
    v NUMBER := -1;
  BEGIN
    EXECUTE IMMEDIATE
      'SELECT COUNT(*) FROM SHIFTASSIGNMNT ' ||
      ' WHERE EMPLOYEEID = :1 ' ||
      '   AND NVL(DELETEDSW,0) = 0 ' ||
      '   AND SHIFTSTARTDATE >= TRUNC(:2) ' ||
      '   AND SHIFTSTARTDATE <  TRUNC(:2) + 1'
      INTO v USING p_empid, p_date, p_date;
    RETURN v;
  EXCEPTION
    WHEN OTHERS THEN RETURN -1;
  END f_active_cnt;

  -- --------------------------------------------------------------------------
  -- S09B 认领
  -- --------------------------------------------------------------------------
  FUNCTION sp_claim(p_batch_id IN VARCHAR2) RETURN VARCHAR2 IS
    PRAGMA AUTONOMOUS_TRANSACTION;
    CURSOR c IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.DOC_NO, d.DOC_VERSION,
             d.KRONOS_PAYCODE, d.ACTION_ORDER, s.SHIFT_BEFORE, d.STATUS
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = 'RESTORE_SHIFT'
         AND d.STATUS IN ('PENDING', 'PROCESSING', 'RETRY', 'SUCCESS')
         AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
         -- 已切割证据：同人同日存在 HIDE 隐藏段明细（50号原特例）
         -- 65号扩展：单日单假全删路由在 RESTORE_SHIFT 明细的 CALC_BASIS 打了 full_delete_route 标记，
         --           同样要进入 S09B 派生清空任务+复位原班，与 HIDE 特例共用一条链路。
         AND ( EXISTS (
               SELECT 1 FROM LEAVE_DAILY_DETAIL c2
                 JOIN LEAVE_TASK_SHIFT_EXT cs ON cs.DETAIL_ID = c2.DETAIL_ID
                WHERE c2.EMPLOYEE_NO = d.EMPLOYEE_NO
                  AND TRUNC(c2.LEAVE_DATE) = TRUNC(d.LEAVE_DATE)
                  AND c2.TASK_TYPE = 'SHIFT_CUT'
                  AND NVL(c2.EXCEPTION_FLAG, 'N') = 'N'
                  AND cs.SHIFT_AFTER LIKE 'HIDE:%')
               OR NVL(INSTR(NVL(d.CALC_BASIS,''), 'full_delete_route'), 0) > 0 )
         -- 同人同日只清空一次
         AND NOT EXISTS (
               SELECT 1 FROM LEAVE_DAILY_DETAIL x
                WHERE x.BATCH_ID = p_batch_id
                  AND x.TASK_TYPE = C_TASK
                  AND x.EMPLOYEE_NO = d.EMPLOYEE_NO
                  AND TRUNC(x.LEAVE_DATE) = TRUNC(d.LEAVE_DATE))
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.DETAIL_ID;
    -- 2026-12-17 修复: S09D Fail-Closed 置 RETRY 并被 81 包重挂进本批的 DELETE_CUT_SHIFT，
    -- 若不复位为 PROCESSING，S09C(查 STATUS='PROCESSING') 会漏取且上方 NOT EXISTS 会阻止重新派生。
    CURSOR c_retry IS
      SELECT x.DETAIL_ID, x.EMPLOYEE_NO, x.LEAVE_DATE, x.REF_DETAIL_ID
        FROM LEAVE_DAILY_DETAIL x
       WHERE x.BATCH_ID = p_batch_id
         AND x.TASK_TYPE = C_TASK
         AND x.STATUS = 'RETRY'
         AND NVL(x.EXCEPTION_FLAG, 'N') = 'N'
       ORDER BY x.DETAIL_ID;
    v_gen     NUMBER := 0;
    v_reclaim NUMBER := 0;
    v_dedup   NUMBER := 0;
    v_err     NUMBER := 0;
    v_dup     NUMBER := 0;
    v_new_id  NUMBER;
  BEGIN
    -- 先复位本批已重挂的 RETRY 清空任务及对应 RESTORE_SHIFT，确保 S09C 能重新执行
    FOR r2 IN c_retry LOOP
      BEGIN
        UPDATE LEAVE_DAILY_DETAIL
           SET STATUS = 'PROCESSING',
               UPDATED_TIME = SYSDATE
         WHERE DETAIL_ID = r2.DETAIL_ID;

        IF r2.REF_DETAIL_ID IS NOT NULL THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = 'PROCESSING',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r2.REF_DETAIL_ID
             AND TASK_TYPE = 'RESTORE_SHIFT'
             AND NVL(EXCEPTION_FLAG, 'N') = 'N';
          UPDATE LEAVE_TASK_SHIFT_EXT
             SET SHIFT_AFTER = NULL,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r2.REF_DETAIL_ID;
        END IF;

        pr_log2(r2.DETAIL_ID, 'PROCESSING', p_batch_id,
                '重试重挂:复位DELETE_CUT_SHIFT与关联RESTORE_SHIFT为PROCESSING',
                'RECLAIM');
        v_reclaim := v_reclaim + 1;
      EXCEPTION
        WHEN OTHERS THEN
          v_err := v_err + 1;
          BEGIN
            pr_log2(r2.DETAIL_ID, 'FAILED', p_batch_id,
                    '重试复位清空任务失败:' || SUBSTR(SQLERRM, 1, 300), 'RECLAIM-ERR');
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
      END;
    END LOOP;

    FOR r IN c LOOP
      BEGIN
        -- 2026-12-21 修复 Oracle 游标读一致性导致的同人同日重复清空：
        -- CURSOR c 打开时看不到本循环前一次迭代刚插的 DELETE_CUT_SHIFT；
        -- 同批同人同日有多条 RESTORE_SHIFT（如同单双假别整单撤销）时实时去重，
        -- 仅插 1 条 DELETE_CUT_SHIFT + 保留 1 条 RESTORE_SHIFT 走 S10，其余合并收口。
        SELECT COUNT(*) INTO v_dup
          FROM LEAVE_DAILY_DETAIL x
         WHERE x.BATCH_ID = p_batch_id
           AND x.TASK_TYPE = C_TASK
           AND x.EMPLOYEE_NO = r.EMPLOYEE_NO
           AND TRUNC(x.LEAVE_DATE) = TRUNC(r.LEAVE_DATE);

        IF v_dup > 0 THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS         = 'SUCCESS',
                 EXCEPTION_FLAG = 'N',
                 UPDATED_TIME   = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          IF r.SHIFT_BEFORE IS NOT NULL THEN
            MERGE INTO LEAVE_TASK_SHIFT_EXT t
            USING (SELECT r.DETAIL_ID AS DETAIL_ID,
                          'ID:' || r.SHIFT_BEFORE || '(同日合并还原)' AS SA FROM DUAL) s
               ON (t.DETAIL_ID = s.DETAIL_ID)
            WHEN MATCHED THEN
              UPDATE SET t.SHIFT_AFTER = s.SA, t.UPDATED_TIME = SYSDATE
            WHEN NOT MATCHED THEN
              INSERT (DETAIL_ID, SHIFT_AFTER, CREATED_TIME, UPDATED_TIME)
              VALUES (s.DETAIL_ID, s.SA, SYSDATE, SYSDATE);
          END IF;
          pr_log2(r.DETAIL_ID, 'SUCCESS', p_batch_id,
                  '同人同日已有清空与还原任务,本条合并收口(防S09C/S10重复执行)', 'DEDUP');
          v_dedup := v_dedup + 1;
          CONTINUE;
        END IF;

        INSERT INTO LEAVE_DAILY_DETAIL
          (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
           TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE, REF_DETAIL_ID,
           CALC_BASIS, STATUS)
        VALUES
          (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, r.DOC_NO, r.DOC_VERSION,
           r.EMPLOYEE_NO, r.LEAVE_DATE, C_TASK, r.ACTION_ORDER, r.KRONOS_PAYCODE,
           r.DETAIL_ID,
           SUBSTR('{"derive":"取消半天假-班次已切割,先清空当天排班再由M4还原",' ||
                  '"restore_detail":' || r.DETAIL_ID || ',"orig_shift":"' ||
                  NVL(r.SHIFT_BEFORE, '') || '"}', 1, 4000),
           'PROCESSING')
        RETURNING DETAIL_ID INTO v_new_id;

        IF r.SHIFT_BEFORE IS NOT NULL THEN
          INSERT INTO LEAVE_TASK_SHIFT_EXT (DETAIL_ID, SHIFT_BEFORE, CREATED_TIME, UPDATED_TIME)
          VALUES (v_new_id, r.SHIFT_BEFORE, SYSDATE, SYSDATE);
        END IF;

        -- 关键：S09 可能因「原班已在位」把 RESTORE_SHIFT 早判 SUCCESS，
        -- 这里复位成 PROCESSING，保证 S10 一定重新插回原班。
        UPDATE LEAVE_DAILY_DETAIL
           SET STATUS = 'PROCESSING',
               EXCEPTION_FLAG = 'N',
               UPDATED_TIME = SYSDATE
         WHERE DETAIL_ID = r.DETAIL_ID;
        UPDATE LEAVE_TASK_SHIFT_EXT
           SET SHIFT_AFTER = NULL,
               UPDATED_TIME = SYSDATE
         WHERE DETAIL_ID = r.DETAIL_ID;

        pr_log2(r.DETAIL_ID, 'PROCESSING', p_batch_id,
                '已切割取消:领取清空当天排班任务,原班=' || NVL(r.SHIFT_BEFORE, 'NULL'),
                'CLAIM');
        v_gen := v_gen + 1;
      EXCEPTION
        WHEN OTHERS THEN
          v_err := v_err + 1;
          BEGIN
            pr_log2(r.DETAIL_ID, 'FAILED', p_batch_id,
                    '领取清空任务失败:' || SUBSTR(SQLERRM, 1, 300), 'CLAIM-ERR');
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
      END;
    END LOOP;
    COMMIT;
    RETURN 'CUTCLR-CLAIM:gen=' || v_gen || ' reclaim=' || v_reclaim || ' dedup=' || v_dedup || ' err=' || v_err;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RETURN 'CUTCLR-CLAIM:ERR:' || SUBSTR(SQLERRM, 1, 300);
  END sp_claim;

  -- --------------------------------------------------------------------------
  -- S09D KNI 后收口
  -- --------------------------------------------------------------------------
  FUNCTION sp_after(p_batch_id IN VARCHAR2) RETURN VARCHAR2 IS
    PRAGMA AUTONOMOUS_TRANSACTION;
    CURSOR c IS
      SELECT x.DETAIL_ID, x.EMPLOYEE_NO, x.LEAVE_DATE, x.REF_DETAIL_ID
        FROM LEAVE_DAILY_DETAIL x
       WHERE x.BATCH_ID = p_batch_id
         AND x.TASK_TYPE = C_TASK
         AND x.STATUS = 'PROCESSING'
         AND NVL(x.EXCEPTION_FLAG, 'N') = 'N'
       ORDER BY x.DETAIL_ID;
    v_ok  NUMBER := 0;
    v_ng  NUMBER := 0;
    v_nv  NUMBER := 0;
    v_err NUMBER := 0;
  BEGIN
    FOR r IN c LOOP
      DECLARE
        v_empid NUMBER;
        v_cnt   NUMBER;
        v_err_msg VARCHAR2(4000);
      BEGIN
        v_empid := f_emp_id(r.EMPLOYEE_NO);

        IF v_empid IS NULL THEN
          -- 无法查询员工排班时必须阻断 M4，不能把未核验的清空当作成功。
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = 'FAILED', EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = 'S09D无法解析员工ID，排班清空结果不可核验，阻断S10插班',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = 'FAILED', EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = 'S09D员工ID缺失，未确认当天排班已清空，需人工核对后还原',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.REF_DETAIL_ID
             AND TASK_TYPE = 'RESTORE_SHIFT';
          pr_log2(r.DETAIL_ID, 'FAILED', p_batch_id,
                  'NOT_VERIFIABLE:员工ID缺失，阻断S10插班', 'NOT_VERIFIABLE');
          v_nv := v_nv + 1;

        ELSE
          v_cnt := f_active_cnt(v_empid, r.LEAVE_DATE);

          IF v_cnt = 0 THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = 'SUCCESS', UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log2(r.DETAIL_ID, 'SUCCESS', p_batch_id,
                    '当天有效排班已清零,放行S10插回原班', 'ACTIVE=0');
            v_ok := v_ok + 1;

          ELSIF v_cnt > 0 THEN
            -- 没删干净：本任务 + 对应 RESTORE_SHIFT 一起转人工，S10 的 Source 自然 0 行
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = 'FAILED', EXCEPTION_FLAG = 'Y',
                   EXCEPTION_REASON = '清空当天排班后仍有' || v_cnt || '条有效排班,阻止M4重复插班,转人工',
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = 'FAILED', EXCEPTION_FLAG = 'Y',
                   EXCEPTION_REASON = '清空当天排班失败,未还原原班,需人工核对 SHIFTASSIGNMNT',
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.REF_DETAIL_ID
               AND TASK_TYPE = 'RESTORE_SHIFT';
            pr_log2(r.DETAIL_ID, 'FAILED', p_batch_id,
                    '清空后当日仍有' || v_cnt || '条有效排班,已阻止M4插班',
                    'ACTIVE=' || v_cnt);
            v_ng := v_ng + 1;

          ELSE
            -- 2026-12-17 修复(Fail-Closed): 排班视图查询失败(-1)不得直接放行 S10,
            -- 否则若未清干净会导致 S10 重复插班。本任务与对应 RESTORE_SHIFT 同步置 RETRY, 阻断本轮插班。
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = 'RETRY',
                   EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                     'S09D排班视图查询失败(-1),已阻断S10插班待重试', 1, 4000),
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = 'RETRY',
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.REF_DETAIL_ID
               AND TASK_TYPE = 'RESTORE_SHIFT'
               AND STATUS = 'PROCESSING';
            pr_log2(r.DETAIL_ID, 'RETRY', p_batch_id,
                    'Fail-Closed:排班视图查询失败(-1),已阻断S10插班并置RETRY',
                    'ERR:SHIFTASSIGNMNT');
            v_ng := v_ng + 1;
          END IF;
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          v_err := v_err + 1;
          v_err_msg := SUBSTR(SQLERRM, 1, 4000);
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = 'FAILED', EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   'S09D收口异常:' || v_err_msg, 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = 'FAILED', EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = 'S09D收口异常，阻断S10插班，需人工核对',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.REF_DETAIL_ID
             AND TASK_TYPE = 'RESTORE_SHIFT';
          BEGIN
            pr_log2(r.DETAIL_ID, 'FAILED', p_batch_id,
                    '收口异常:' || SUBSTR(v_err_msg, 1, 300), 'AFTER-ERR');
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
      END;
    END LOOP;
    COMMIT;
    RETURN 'CUTCLR-AFTER:ok=' || v_ok || ' ng=' || v_ng ||
           ' nv=' || v_nv || ' err=' || v_err;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RETURN 'CUTCLR-AFTER:ERR:' || SUBSTR(SQLERRM, 1, 300);
  END sp_after;

END pkg_leave_cut_clear;
/
