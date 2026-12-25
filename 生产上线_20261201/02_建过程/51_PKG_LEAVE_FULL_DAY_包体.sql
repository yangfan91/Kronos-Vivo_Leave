CREATE OR REPLACE PACKAGE BODY pkg_leave_full_day IS

  C_TAG     CONSTANT VARCHAR2(30) := 'full_delete_route';
  C_STEP    CONSTANT VARCHAR2(30) := 'S06X_FULLDAY';

  -- --------------------------------------------------------------------------
  -- 写日志（失败不影响主流程）
  -- --------------------------------------------------------------------------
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

  -- --------------------------------------------------------------------------
  -- 工号 → EMPLOYEEID（查不到返回 NULL，触发 NV → 回退精确删）
  -- --------------------------------------------------------------------------
  FUNCTION f_emp_id(p_emp IN VARCHAR2) RETURN NUMBER IS
    v NUMBER;
  BEGIN
    SELECT MAX(PERSONID) INTO v FROM VP_EMPLOYEEV42 WHERE PERSONNUM = p_emp;
    RETURN v;
  EXCEPTION
    WHEN OTHERS THEN RETURN NULL;
  END f_emp_id;

  -- --------------------------------------------------------------------------
  -- 条件 A：本地唯一
  --   A2 原明细必须是成功的 WRITE_PAYCODE
  --   A3 同人同日"有效请假写入明细"恰好 1 条（排除已被其它取消单取消的）
  --   A4 同人同日无其它未完结写/删任务（跨单据才算，本单据有序对不互卡）
  -- --------------------------------------------------------------------------
  FUNCTION f_local_unique(p_detail_id IN NUMBER) RETURN BOOLEAN IS
    v_emp    VARCHAR2(32);
    v_dt     DATE;
    v_orig   NUMBER;
    v_doc    VARCHAR2(64);
    v_cnt    NUMBER := 0;
  BEGIN
    SELECT d.EMPLOYEE_NO, d.LEAVE_DATE, d.REF_DETAIL_ID, d.DOC_NO
      INTO v_emp, v_dt, v_orig, v_doc
      FROM LEAVE_DAILY_DETAIL d
     WHERE d.DETAIL_ID = p_detail_id;

    IF v_orig IS NULL THEN
      RETURN FALSE;
    END IF;

    -- A2 原明细是成功 WRITE_PAYCODE
    SELECT COUNT(*) INTO v_cnt
      FROM LEAVE_DAILY_DETAIL o
     WHERE o.DETAIL_ID = v_orig
       AND o.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
       AND o.STATUS   = PKG_LEAVE_CONST.C_STATUS_SUCCESS;
    IF v_cnt = 0 THEN
      RETURN FALSE;
    END IF;

    -- A3 同人同日除原明细外，没有第二条"仍有效"的 WRITE_PAYCODE
    SELECT COUNT(*) INTO v_cnt
      FROM LEAVE_DAILY_DETAIL w
     WHERE w.EMPLOYEE_NO = v_emp
       AND TRUNC(w.LEAVE_DATE) = TRUNC(v_dt)
       AND w.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
       AND w.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
       AND NVL(w.EXCEPTION_FLAG, 'N') = 'N'
       AND w.DETAIL_ID <> v_orig
       AND NOT EXISTS (
             SELECT 1 FROM LEAVE_DAILY_DETAIL cx
              WHERE cx.REF_DETAIL_ID = w.DETAIL_ID
                AND cx.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                AND cx.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS);
    IF v_cnt > 0 THEN
      RETURN FALSE;   -- 当天还有第二条有效请假 → 不满足单日单假
    END IF;

    -- A4 同人同日无其它未完结写/删任务（跨单据才算）
    SELECT COUNT(*) INTO v_cnt
      FROM LEAVE_DAILY_DETAIL x
     WHERE x.EMPLOYEE_NO = v_emp
       AND TRUNC(x.LEAVE_DATE) = TRUNC(v_dt)
       AND x.DETAIL_ID <> p_detail_id
       AND NVL(x.DOC_NO, '~') <> NVL(v_doc, '~')
       AND NVL(x.EXCEPTION_FLAG, 'N') = 'N'
       AND x.TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                           PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
       AND x.STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                        PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                        PKG_LEAVE_CONST.C_STATUS_RETRY);
    IF v_cnt > 0 THEN
      RETURN FALSE;
    END IF;

    RETURN TRUE;
  EXCEPTION
    WHEN OTHERS THEN RETURN FALSE;
  END f_local_unique;

  -- --------------------------------------------------------------------------
  -- 条件 B：Kronos 当天唯一
  --   B1 员工查得到；
  --   B2 vp_totals 当天该员工【带任何付码】的发生 = 恰好 1 次(WFCTOTALID 去重=1)，
  --      且该付码名 = 本次取消的承载付码（说明当天只有这一笔请假、无加班/其它假）；
  --   B3 当天有效排班只有原班。
  -- 🔴 不依赖 KRONOS_RECORD_ID！M5 成功登记时该列存的是 'KNI-<DETAIL_ID>' 占位符
  --    （05 包 :1390-1392），不是真实 WFCTOTALID，取它当目标会永远判 NV。
  -- --------------------------------------------------------------------------
  FUNCTION f_kronos_unique(p_detail_id IN NUMBER) RETURN VARCHAR2 IS
    v_emp      VARCHAR2(32);
    v_dt       DATE;
    v_empid    NUMBER;
    v_pay      VARCHAR2(100);
    v_orig     NUMBER;
    v_vpay     VARCHAR2(100);
    v_wft_cnt  NUMBER := 0;
    v_pay_cnt  NUMBER := 0;
    v_pay_name VARCHAR2(50);
    v_cnt      NUMBER := 0;
    v_shift    VARCHAR2(200);
  BEGIN
    SELECT d.EMPLOYEE_NO, d.LEAVE_DATE, d.REF_DETAIL_ID, d.KRONOS_PAYCODE
      INTO v_emp, v_dt, v_orig, v_pay
      FROM LEAVE_DAILY_DETAIL d
     WHERE d.DETAIL_ID = p_detail_id;

    -- B1
    v_empid := f_emp_id(v_emp);
    IF v_empid IS NULL THEN
      RETURN 'NV';
    END IF;

    -- 承载付码（72号修复：71号删了 BPM_LEAVE_TYPE_MAP.VERIFY_PAYCODE，
    --   且 67号起 M5/M3/M7 核对统一按明细真实付码，05 包 pr_m5_verify_paycode 为恒等函数）
    --   这里直接取明细付码，不再查映射表。
    v_vpay := v_pay;
    IF v_vpay IS NULL THEN
      RETURN 'NV';
    END IF;

    -- 原班（B3 用）
    BEGIN
      SELECT SHIFT_BEFORE INTO v_shift
        FROM LEAVE_TASK_SHIFT_EXT
       WHERE DETAIL_ID = v_orig;
    EXCEPTION
      WHEN OTHERS THEN v_shift := NULL;
    END;

    -- B2：当天该员工 vp_totals 按 WFCTOTALID 去重后，发生次数必须 = 1
    BEGIN
      SELECT COUNT(DISTINCT WFCTOTALID), COUNT(DISTINCT PAYCODENAME), MAX(PAYCODENAME)
        INTO v_wft_cnt, v_pay_cnt, v_pay_name
        FROM vp_totals
       WHERE PERSONNUM = v_emp
         AND TRUNC(APPLYDATE) = TRUNC(v_dt);
    EXCEPTION
      WHEN OTHERS THEN RETURN 'NV';
    END;
    IF v_wft_cnt <> 1 THEN
      RETURN 'N';    -- 当天 0 次或 >1 次付码发生 → 无法证明唯一 → 回退
    END IF;
    -- 付码名必须就是本次承载付码（否则当天是别的付码，删错）
    IF v_pay_cnt <> 1 OR NVL(v_pay_name, '~') <> v_vpay THEN
      RETURN 'N';
    END IF;

    -- B3：SHIFTASSIGNMNT 当天有效排班（DELETEDSW=0），除原班外无其它
    BEGIN
      EXECUTE IMMEDIATE
        'SELECT COUNT(*) FROM SHIFTASSIGNMNT ' ||
        ' WHERE EMPLOYEEID = :1 ' ||
        '   AND NVL(DELETEDSW,0) = 0 ' ||
        '   AND SHIFTSTARTDATE >= TRUNC(:2) ' ||
        '   AND SHIFTSTARTDATE <  TRUNC(:3) + 1 ' ||
        '   AND ( :4 IS NULL OR TO_CHAR(SHIFTCODEID) <> :5 )'
        INTO v_cnt USING v_empid, v_dt, v_dt, v_shift, v_shift;
    EXCEPTION
      WHEN OTHERS THEN RETURN 'NV';
    END;
    IF v_cnt > 0 THEN
      RETURN 'N';    -- 当天还有其它有效班次 → 回退
    END IF;

    RETURN 'Y';
  EXCEPTION
    WHEN OTHERS THEN RETURN 'NV';
  END f_kronos_unique;

  -- --------------------------------------------------------------------------
  -- 单条判定（公开函数）：Y / N / NV
  -- --------------------------------------------------------------------------
  FUNCTION f_can_full_delete(p_detail_id IN NUMBER) RETURN VARCHAR2 IS
  BEGIN
    IF NOT f_local_unique(p_detail_id) THEN
      RETURN 'N';
    END IF;
    RETURN f_kronos_unique(p_detail_id);
  EXCEPTION
    WHEN OTHERS THEN RETURN 'NV';
  END f_can_full_delete;

  -- --------------------------------------------------------------------------
  -- 给明细 CALC_BASIS 追加 full_delete_route 标记（幂等）
  -- --------------------------------------------------------------------------
  PROCEDURE pr_tag(p_detail_id IN NUMBER, p_from IN VARCHAR2) IS
    v_basis VARCHAR2(4000);
  BEGIN
    SELECT CALC_BASIS INTO v_basis
      FROM LEAVE_DAILY_DETAIL WHERE DETAIL_ID = p_detail_id;

    IF NVL(INSTR(NVL(v_basis, ''), C_TAG), 0) = 0 THEN
      -- 原 CALC_BASIS 是 JSON 对象（以 { 开头，如 04/05 包生成的 {"derive":...}），
      -- 追加标记时要去掉尾部 } 再拼，避免生成 '{"derive":...},"tag":...}' 这种非法 JSON。
      UPDATE LEAVE_DAILY_DETAIL
         SET CALC_BASIS = SUBSTR(
               CASE WHEN NVL(v_basis, '') IS NULL OR TRIM(v_basis) IS NULL THEN ''
                    WHEN SUBSTR(TRIM(v_basis), 1, 1) = '{'
                         THEN RTRIM(TRIM(v_basis), ' }')
                    ELSE TRIM(v_basis) END ||
               CASE WHEN NVL(v_basis, '') IS NULL OR TRIM(v_basis) IS NULL THEN '' ELSE ',' END ||
               '"' || C_TAG || '":"Y","route_from":' || p_from || '}', 1, 4000),
             UPDATED_TIME = SYSDATE
       WHERE DETAIL_ID = p_detail_id;
    END IF;
  EXCEPTION
    WHEN OTHERS THEN NULL;
  END pr_tag;

  -- --------------------------------------------------------------------------
  -- 主过程：S06X 调用
  -- --------------------------------------------------------------------------
  PROCEDURE sp_full_day_route(p_batch_id IN VARCHAR2) IS
    CURSOR c IS
      SELECT d.DETAIL_ID
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
         AND d.STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                          PKG_LEAVE_CONST.C_STATUS_RETRY)
         AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.DETAIL_ID;
    v_check VARCHAR2(1);
    v_hit   NUMBER := 0;
    v_skip  NUMBER := 0;
    v_err   NUMBER := 0;
    v_rs    NUMBER;   -- 新派生的 RESTORE_SHIFT 明细ID
    v_id    NUMBER;
  BEGIN
    -- 游标 FOR 循环逐条处理。不用 TYPE ... IS TABLE OF c%ROWTYPE + BULK COLLECT：
    -- 部分 PL/SQL Developer + Oracle 组合会报 PLS-00225 (cursor C out of scope)，
    -- 并连带 v_id 全部失效。50.2 包体同样用 FOR r IN c LOOP 写法。
    FOR r IN c LOOP
      v_id := r.DETAIL_ID;
      BEGIN
        v_check := f_can_full_delete(v_id);

        IF v_check = 'Y' THEN
          -- ① 打标 CANCEL_PAYCODE（清目标，确保 S07 取数 0 行）
          UPDATE LEAVE_TASK_VERIFY_EXT
             SET TARGET_TIME  = NULL,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = v_id
             AND STEP_CODE = 'M3';
          UPDATE LEAVE_DAILY_DETAIL
             SET UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = v_id;
          pr_tag(v_id, v_id);

          -- ② 调 05 包公开过程：按 M3 成功路径派生 RESTORE_SHIFT
          --    复用全部四级班次快照取值 + 五态流转 + 单据状态刷新
          --    M3_TARGET_TIME 已 NULL → S07 取数(M3_TARGET_TIME IS NOT NULL)0 行 → 不发 M3 XML
          -- 注意：p_kronos_record_id 传 NULL，sp_mark_result 内部用 NVL 保留原值，
          --       不用占位符覆盖真实标识（保留追溯链）。
          pkg_leave_task.sp_mark_result(
              p_detail_id        => v_id,
              p_step_code        => pkg_leave_task.C_STEP_M3,
              p_success          => TRUE,
              p_err_msg          => '单日单假全删路由:跳过M3,由S09C Delete清空+S10 M4插回',
              p_kronos_record_id => NULL,
              p_api_response     => NULL);

          -- ③ 找到新派生的 RESTORE_SHIFT 明细，也打标（传给 S09B 扩展分支）
          SELECT MAX(DETAIL_ID) INTO v_rs
            FROM LEAVE_DAILY_DETAIL
           WHERE TASK_TYPE = PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
             AND REF_DETAIL_ID = v_id;
          IF v_rs IS NOT NULL THEN
            pr_tag(v_rs, v_id);
          END IF;

          pr_log2(v_id, 'SUCCESS', p_batch_id,
                  '命中单日单假全删路由,Kronos唯一性通过;已跳过M3并派生RESTORE_SHIFT(待S09B清空)',
                  'HIT');
          v_hit := v_hit + 1;

        ELSE
          -- 回退精确删：什么都不做
          v_skip := v_skip + 1;
          pr_log2(v_id, 'PENDING', p_batch_id,
                  '判定=' || v_check || ',回退精确删路线(M3+M4),全删未触发', 'SKIP');
        END IF;

      EXCEPTION
        WHEN OTHERS THEN
          v_err := v_err + 1;
          BEGIN
            pr_log2(v_id, 'FAILED', p_batch_id,
                    '全删路由异常:' || SUBSTR(SQLERRM, 1, 300) || ',回退精确删', 'ERR');
            -- 清掉可能的半成品标记，保证 S06 能重新领取
            UPDATE LEAVE_TASK_VERIFY_EXT
               SET TARGET_TIME = NULL, UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = v_id
               AND STEP_CODE = 'M3'
               AND EXISTS (SELECT 1 FROM LEAVE_DAILY_DETAIL d
                            WHERE d.DETAIL_ID = v_id
                              AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PENDING);
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
      END;
    END LOOP;

    COMMIT;
    -- 汇总写入一条批级日志（DETAIL_ID 取任一真实明细，规避 FK 空值）
    IF v_hit + v_skip + v_err > 0 THEN
      DECLARE
        v_any NUMBER;
      BEGIN
        SELECT MIN(DETAIL_ID) INTO v_any
          FROM LEAVE_DAILY_DETAIL WHERE BATCH_ID = p_batch_id;
        pr_log2(v_any, 'SUCCESS', p_batch_id,
                'S06X汇总:HIT=' || v_hit || ' SKIP=' || v_skip || ' ERR=' || v_err,
                'SUMMARY');
        COMMIT;
      END;
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;      -- 批级异常不得被 S06X 当作成功步骤吞掉
  END sp_full_day_route;

END pkg_leave_full_day;
/


-- ###########################################################################
-- 【§3】附：50.2 sp_claim 补丁（在客户机改，改完 50.2 整段 F8 重编）
-- -----------------------------------------------------------------------------
-- 文件：50.2_PKG_LEAVE_CUT_CLEAR_包体.sql
-- 位置：sp_claim 游标 c 的 WHERE 里，现有的 EXISTS(HIDE) 条件。
--
-- 原文（约 80-86 行）：
--         AND EXISTS (
--               SELECT 1 FROM LEAVE_DAILY_DETAIL c2
--                WHERE c2.EMPLOYEE_NO = d.EMPLOYEE_NO
--                  AND TRUNC(c2.LEAVE_DATE) = TRUNC(d.LEAVE_DATE)
--                  AND c2.TASK_TYPE = 'SHIFT_CUT'
--                  AND NVL(c2.EXCEPTION_FLAG, 'N') = 'N'
--                  AND c2.SHIFT_AFTER LIKE 'HIDE:%')
--
-- 改为（追加 OR 分支，让 full_delete_route 标记的 RESTORE_SHIFT 也触发清空）：
--         AND ( EXISTS (
--               SELECT 1 FROM LEAVE_DAILY_DETAIL c2
--                WHERE c2.EMPLOYEE_NO = d.EMPLOYEE_NO
--                  AND TRUNC(c2.LEAVE_DATE) = TRUNC(d.LEAVE_DATE)
--                  AND c2.TASK_TYPE = 'SHIFT_CUT'
--                  AND NVL(c2.EXCEPTION_FLAG, 'N') = 'N'
--                  AND c2.SHIFT_AFTER LIKE 'HIDE:%')
--               OR NVL(INSTR(NVL(d.CALC_BASIS,''), 'full_delete_route'), 0) > 0 )
--
-- 其余（派生 DELETE_CUT_SHIFT PROCESSING + 复位 RESTORE_SHIFT PROCESSING）完全不动。
-- 这样：HIDE 特例 与 单日单假全删 共用同一条 S09B→S09C→S09D→S10 链路。
--
-- ⚠ 若不打这个补丁：full_delete_route 的 RESTORE_SHIFT 不会派生 DELETE_CUT_SHIFT，
--   S09C 取数 0 行，当天排班没清、M4 插回会撞原班 → 需求不满足。所以此补丁必做。
-- ###########################################################################
