-- ============================================================================
-- 38.3_PKG_LEAVE_BATCH_包体.pck
-- 包名:pkg_leave_batch —— 实现见 38.2 包头注释
-- 编译前提:38.1 建表完成;01/04/05/06 四个包已编译且 VALID
-- 编译后检查:SELECT object_name,status FROM user_objects WHERE object_name='PKG_LEAVE_BATCH';
-- 2026-11-12 建表前修正:局部批次变量 VARCHAR2(32) → VARCHAR2(64),
--   与 38.1 的 LEAVE_BATCH.BATCH_ID 及业务表 BATCH_ID 同宽,避免长批次号 ORA-06502。
--   静态预检已核对 04/05/06 包头签名:sp_claim(p_step_code,p_batch_id,p_limit)
--   及其余 13 个过程均为单批次号入参,与 f_run 的调用逐一对得上。
-- ============================================================================

CREATE OR REPLACE PACKAGE BODY pkg_leave_batch IS

  -- --------------------------------------------------------------------------
  -- 私有:失败登记(自治事务)
  -- 为什么单独写:主逻辑回滚后,失败原因不能跟着一起回滚,否则事后完全无迹可查。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_log_fail(p_batch IN VARCHAR2,
                        p_step  IN VARCHAR2,
                        p_err   IN VARCHAR2) IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    IF p_batch IS NOT NULL THEN
      UPDATE LEAVE_BATCH
         SET BATCH_STATUS = 'FAILED',
             STAGE_CODE   = SUBSTR(p_step, 1, 24),
             FINISH_TIME  = SYSDATE,
             REMARK       = SUBSTRB(
                              SUBSTRB('[' || p_step || '] ' || p_err, 1, 260) ||
                              CASE WHEN REMARK IS NOT NULL THEN ' | ' || SUBSTRB(REMARK, 1, 230) ELSE '' END,
                              1, 500)
       WHERE BATCH_ID = p_batch;
    END IF;
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;   -- 登记失败不能掩盖原始错误
  END pr_log_fail;

  -- --------------------------------------------------------------------------
  -- 61号/P1-8:批次收口可观测性汇总(只读统计,纯加法,不改任何状态/不放行闸门)
  -- 背景:需求原文"相关任务全成功后单据才标记完成"——单据层 refresh_doc_status
  --   已达标(TOTAL_CNT=SUCCESS_CNT→COMPLETED);55号P1-8把"完成"延伸到批次层,
  --   仅当 S20 之后仍有未收口 PROCESSING 明细时由 S21 拦停；
  --   已转人工(EXCEPTION_FLAG='Y') / FAILED / RETRY / WAIT_RECALC 属已处置态，
  --   批次照常收口 DONE 并将未成功统计固化到 REMARK，供下轮 S02 重挂 RETRY/WAIT_RECALC。
  -- ⚠ 不写 LEAVE_PROCESS_LOG:DETAIL_ID 是 FK(必挂真实明细),写批级汇总会污染
  --   V_LEAVE_TRACE 的"每明细最新一条日志",掩盖真实最后处理步骤。
  -- --------------------------------------------------------------------------
  FUNCTION f_close_summary(p_batch IN VARCHAR2) RETURN VARCHAR2 IS
    v_total NUMBER := 0;
    v_ok    NUMBER := 0;
    v_fail  NUMBER := 0;
    v_open  NUMBER := 0;   -- PENDING + RETRY(含待下一轮收敛的)
    v_exc   NUMBER := 0;
    v_doc   NUMBER := 0;
    v_tag   VARCHAR2(20);
  BEGIN
    SELECT COUNT(*),
           NVL(SUM(CASE WHEN STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN 1 ELSE 0 END), 0),
           NVL(SUM(CASE WHEN STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED  THEN 1 ELSE 0 END), 0),
            NVL(SUM(CASE WHEN STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                                         PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                                        PKG_LEAVE_CONST.C_STATUS_RETRY,
                                        'WAIT_RECALC') THEN 1 ELSE 0 END), 0),
           NVL(SUM(CASE WHEN NVL(EXCEPTION_FLAG, 'N') = 'Y' THEN 1 ELSE 0 END), 0)
      INTO v_total, v_ok, v_fail, v_open, v_exc
      FROM LEAVE_DAILY_DETAIL
     WHERE BATCH_ID = p_batch;

    SELECT COUNT(DISTINCT DOC_NO || '#' || TO_CHAR(DOC_VERSION)) INTO v_doc
      FROM LEAVE_DAILY_DETAIL
     WHERE BATCH_ID = p_batch;

    IF v_total > 0 AND v_ok = v_total AND v_fail = 0 AND v_open = 0 AND v_exc = 0 THEN
      v_tag := '[全成功]';
    ELSE
      v_tag := '[有未完成]';
    END IF;

    RETURN 'P1-8收口' || v_tag ||
           ' 单' || v_doc || ' 明细' || v_total ||
           ' 成功' || v_ok || ' 失败' || v_fail ||
           ' 待处理/重试' || v_open || ' 异常' || v_exc ||
           ' (批次照常DONE,不影响下轮重挂)';
  EXCEPTION
    WHEN OTHERS THEN
      -- 汇总失败绝不能阻断收口
      RETURN 'P1-8收口[汇总异常,不影响DONE]:' || SUBSTR(SQLERRM, 1, 120);
  END f_close_summary;

  -- --------------------------------------------------------------------------
  -- f_curr_batch:取最新 RUNNING 批次
  -- 排序必须 CREATED_TIME DESC, SEQ_NO DESC —— 禁止 MAX(BATCH_ID),
  -- 因为序号不补零时 B20261026R10 按字符串排序小于 B20261026R2。
  -- --------------------------------------------------------------------------
  FUNCTION f_curr_batch RETURN VARCHAR2 IS
    v_batch VARCHAR2(64);
  BEGIN
    SELECT BATCH_ID
      INTO v_batch
      FROM (SELECT BATCH_ID
              FROM LEAVE_BATCH
             WHERE BATCH_STATUS = 'RUNNING'
             ORDER BY CREATED_TIME DESC, SEQ_NO DESC)
     WHERE ROWNUM = 1;
    RETURN v_batch;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      RETURN NULL;
  END f_curr_batch;

  -- --------------------------------------------------------------------------
  -- f_new_batch:建批
  -- --------------------------------------------------------------------------
  FUNCTION f_new_batch(p_type    IN CHAR     DEFAULT 'R',
                       p_trigger IN VARCHAR2 DEFAULT NULL) RETURN VARCHAR2 IS
    PRAGMA AUTONOMOUS_TRANSACTION;
    v_seq     NUMBER;
    v_batch   VARCHAR2(64);
    v_running NUMBER;
    v_try     PLS_INTEGER := 0;
    e_dup     EXCEPTION;
    PRAGMA EXCEPTION_INIT(e_dup, -1);   -- ORA-00001 唯一约束冲突
  BEGIN
    -- ① 串行门: RUNNING 批次只允许经人工确认无活动后释放。
    --     不按 CREATED_TIME 自动失败，避免旧流程仍在执行时启动第二批。
    --    理由:两轮重叠时,新一轮会插进来,导致上一轮的 f_curr_batch 取到空批次,
    --          上一轮永远跑不完;而 KNI 每轮仍显示成功。
    SELECT COUNT(*) INTO v_running
      FROM LEAVE_BATCH
     WHERE BATCH_STATUS = 'RUNNING';
    IF v_running > 0 THEN
      COMMIT;
      RETURN NULL;
    END IF;

    -- ② 取当天同类型序号 +1;并发撞号重试
    LOOP
      v_try := v_try + 1;

      SELECT NVL(MAX(SEQ_NO), 0) + 1
        INTO v_seq
        FROM LEAVE_BATCH
       WHERE BATCH_DATE = TRUNC(SYSDATE)
         AND BATCH_TYPE = p_type;

      v_batch := 'B' || TO_CHAR(SYSDATE, 'YYYYMMDD') || p_type || v_seq;

      BEGIN
        INSERT INTO LEAVE_BATCH (BATCH_ID, BATCH_TYPE, BATCH_DATE, SEQ_NO,
                                 TRIGGER_SRC, CREATED_TIME)
        VALUES (v_batch, p_type, TRUNC(SYSDATE), v_seq,
                SUBSTR(p_trigger, 1, 64), SYSDATE);
        COMMIT;
        EXIT;
      EXCEPTION
        WHEN e_dup THEN
          ROLLBACK;
          -- 2026-12-17 修复: 撞唯一索引时先复查是否触发 UX_LEAVE_BATCH_ONE_RUN(已有 RUNNING 批),
          -- 若已有 RUNNING 批直接返回 NULL, 严禁循环递增序号再建第二个 RUNNING 批
          SELECT COUNT(*) INTO v_running
            FROM LEAVE_BATCH
           WHERE BATCH_STATUS = 'RUNNING';
          IF v_running > 0 THEN
            COMMIT;
            RETURN NULL;
          END IF;
          IF v_try >= 5 THEN
            RAISE_APPLICATION_ERROR(-20001,
              'f_new_batch 连续 5 次建批撞号,批次 ' || v_batch || ',请检查并发实例');
          END IF;
      END;
    END LOOP;

    RETURN v_batch;

  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END f_new_batch;

  -- --------------------------------------------------------------------------
  -- sp_set_stage:更新阶段码(排错用)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_set_stage(p_batch_id IN VARCHAR2,
                         p_stage    IN VARCHAR2,
                         p_cnt      IN NUMBER DEFAULT NULL) IS
  BEGIN
    UPDATE LEAVE_BATCH
       SET STAGE_CODE = SUBSTR(p_stage, 1, 24),
           DETAIL_CNT = NVL(p_cnt, DETAIL_CNT)
     WHERE BATCH_ID = p_batch_id;
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      -- 阶段码只是排错辅助,不能因为它失败就把主流程打断
      ROLLBACK;
      DBMS_OUTPUT.PUT_LINE('sp_set_stage 失败(忽略):' || SQLERRM);
  END sp_set_stage;

  -- --------------------------------------------------------------------------
  -- sp_finish_batch:批次收尾
  -- --------------------------------------------------------------------------
  PROCEDURE sp_finish_batch(p_batch_id IN VARCHAR2,
                            p_status   IN VARCHAR2 DEFAULT 'DONE',
                            p_remark   IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    UPDATE LEAVE_BATCH
       SET BATCH_STATUS = p_status,
           FINISH_TIME  = SYSDATE,
           REMARK       = SUBSTRB(
                            CASE
                              WHEN REMARK IS NOT NULL AND p_remark IS NOT NULL
                                THEN SUBSTRB(p_remark, 1, 260) || ' | ' || SUBSTRB(REMARK, 1, 230)
                              ELSE SUBSTRB(NVL(p_remark, REMARK), 1, 500)
                            END, 1, 500)
     WHERE BATCH_ID = p_batch_id;
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_finish_batch;

  -- --------------------------------------------------------------------------
  -- f_run:KNI DB Step 统一入口
  -- 关键:**显式解析批次并传给下游** → 04/05/06 三个包一行都不用改
  --       (不需要给五个入口加 DEFAULT NULL,也不需要给 sp_claim 加取批逻辑)
  -- --------------------------------------------------------------------------
  FUNCTION f_run(p_step  IN VARCHAR2,
                 p_batch IN VARCHAR2 DEFAULT NULL) RETURN VARCHAR2 IS
    PRAGMA AUTONOMOUS_TRANSACTION;
    v_step  VARCHAR2(10) := UPPER(TRIM(p_step));
    v_batch VARCHAR2(64) := p_batch;
    v_new   VARCHAR2(64);
    v_cnt   NUMBER;
    v_ret   VARCHAR2(400);   -- 46 号：承接 pkg_shift_cut_v2 的统计字符串
  BEGIN
    -- S02 特殊:它的职责就是建批,不能先去找"当前批次"
    IF v_step = 'S02' THEN
      v_new := f_new_batch('R', 'KNI');
      IF v_new IS NULL THEN
        -- 2026-12-17 修复: 已有 RUNNING 批时必须抛错阻断 IF1, 防止 KNI 继续执行 S03
        -- 将新拉取的 BPM_LEAVE_STG 串批写入旧 RUNNING 批。(此时 v_batch 为 NULL,
        -- pr_log_fail 不会改动已有 RUNNING 批的状态)
        ROLLBACK;
        RAISE_APPLICATION_ERROR(-20002,
          'SKIP:running-exists - 已存在 RUNNING 批次, 已阻断本轮 S02/S03 防止串批');
      END IF;
      -- 建批成功后立即绑定 v_batch，确保后续初始化异常时 pr_log_fail 能把新建批次标 FAILED，不遗留僵死 RUNNING
      v_batch := v_new;
      -- 56 号 RETRY 闭环：把历史 DONE/FAILED 批的悬空 RETRY 明细重挂到本批，
      -- 交由本轮 S06~S19 各 Step 重新领取执行。零 Process 改动、可随 38.3 回滚。
      BEGIN
        pkg_leave_compensate.sp_requeue_retry(v_new);
        v_ret := 'REQUEUE:OK';
      EXCEPTION
        WHEN OTHERS THEN
          -- 重挂失败不能阻断建批主流程；v_ret 带错误标记供盯守发现
          v_ret := 'REQUEUE-ERR:' || SUBSTR(SQLERRM, 1, 80);
      END;
      -- 74号：无排班历史明细的等待重算补偿。排班已补的 WAIT_RECALC 明细
      --   重挂到本批 + 回 PENDING，交本轮 S16/S17 重算。失败同样不阻断建批。
      BEGIN
        pkg_shift_cut_v2.sp_recalc_wait(v_new);
        v_ret := v_ret || ':RECALC-WAIT:OK';
      EXCEPTION
        WHEN OTHERS THEN
          v_ret := v_ret || ':RECALC-WAIT-ERR:' || SUBSTR(SQLERRM, 1, 80);
      END;
      IF INSTR(UPPER(v_ret), 'ERR:') > 0 THEN
        RAISE_APPLICATION_ERROR(-20152, 'S02 初始化失败:' || v_ret);
      END IF;
      COMMIT;
      RETURN 'OK:S02:BATCH=' || v_new || ':' || v_ret;
    END IF;

    IF v_batch IS NULL THEN
      v_batch := f_curr_batch;
    END IF;
    IF v_batch IS NULL THEN
      COMMIT;
      RETURN 'SKIP:no-batch';
    END IF;

    CASE v_step
      -- ---------------- M1 / M2 ----------------
      WHEN 'S03' THEN
        pkg_leave_parse.sp_stage_to_raw(v_batch);
      WHEN 'S04' THEN
        pkg_leave_parse.sp_extract(v_batch);
      WHEN 'S05' THEN
        pkg_leave_parse.sp_parse(v_batch);
        SELECT COUNT(*) INTO v_cnt
          FROM LEAVE_DAILY_DETAIL
         WHERE BATCH_ID = v_batch;
        sp_set_stage(v_batch, v_step, v_cnt);
        COMMIT;
        RETURN 'OK:S05:DETAIL=' || v_cnt;

      -- ---------------- S06X(单日单假全删路由,命中则跳过M3) ----------------
      -- 65号：判定 A∧B 命中的取消单在此打标+派生RESTORE_SHIFT+跳过M3，
      --       sp_full_day_route 是 PROCEDURE 无返回值，与 S06/S08 直接调过程写法一致。
      WHEN 'S06X' THEN
        pkg_leave_full_day.sp_full_day_route(v_batch);

      -- ---------------- M3(取消付码) ----------------
      WHEN 'S06' THEN
        pkg_leave_task.sp_delete_paycode(v_batch);      -- 自领 PENDING→PROCESSING + 记基线
      WHEN 'S08' THEN
        pkg_leave_task.sp_after_kni_delete(v_batch);    -- 三闸核对 + 派生 M4

      -- ---------------- M4(还原班次) ----------------
      WHEN 'S09' THEN
        pkg_leave_task.sp_restore_shift(v_batch);       -- 自领 + 记 M4_BASELINE
      -- 50 号：取消半天假且班次已切割时，先清空当天全部排班项，再由 S10 插回原班。
      -- S09B 认领并复位 RESTORE_SHIFT；S09C 是 XML API 步（不进本 CASE）；S09D 收口。
      WHEN 'S09B' THEN
        v_ret := pkg_leave_cut_clear.sp_claim(v_batch);
      WHEN 'S09D' THEN
        v_ret := pkg_leave_cut_clear.sp_after(v_batch);
      WHEN 'S11' THEN
        pkg_leave_task.sp_after_kni_restore(v_batch);
        -- 46 号 需求2：整班还原后，若当天仍有其他有效请假，生成重算切割明细
        -- 交 S16/S17/S18 重切（只写明细表，不发 XML、不碰 Kronos）
        v_ret := pkg_shift_cut_v2.sp_recalc_after_restore(v_batch);

      -- ---------------- M5(写入付码) ----------------
      WHEN 'S12' THEN
        pkg_leave_task.sp_claim('M5', v_batch, 1000);   -- 🔴 必须:采写前基线 + 需求6.2 校验 + 置 PROCESSING(2026-12-18 放宽单批上限至1000)
      WHEN 'S13' THEN
        pkg_leave_task.sp_write_paycode(v_batch);
      WHEN 'S15' THEN
        pkg_leave_task.sp_after_kni_write(v_batch);     -- 增量核对 + 派生 M6

      -- ---------------- M6(班次切割) ----------------
      WHEN 'S16' THEN
        pkg_leave_task.sp_claim('M6', v_batch, 1000);   -- 🔴 必须(2026-12-18 放宽单批上限至1000)
      WHEN 'S17' THEN
        -- 46 号改造：老 sp_cut_shift 调空壳 api_post_envelope（必失败，会把明细打 RETRY），已停用。
        -- 改由 pkg_shift_cut_v2.sp_prepare_cut 只做【执行前核验 + 同日多笔合并 + 算隐藏段参数】，
        -- 不发 XML、不碰 Kronos；真正写卡仍由 S18 的 XML API Step 完成。
        v_ret := pkg_shift_cut_v2.sp_prepare_cut(v_batch);
      WHEN 'S19' THEN
        -- 46 号改造：写后核验改为 v2（多认 HIDE/HOLD 两种 SHIFT_AFTER 形态）
        v_ret := pkg_shift_cut_v2.sp_after_kni_cut_v2(v_batch);

      -- ---------------- M7(补偿) + 收尾 ----------------
      WHEN 'S20' THEN
        pkg_leave_compensate.sp_compensate(v_batch);
      WHEN 'S21' THEN
        -- 仅拦停 S20 后仍卡在 PROCESSING 且未转人工的在途异常明细；
        -- 正常转人工(EXCEPTION_FLAG='Y')、FAILED、RETRY、WAIT_RECALC 放行收口，
        -- 并将汇总写入 LEAVE_BATCH.REMARK，确保下轮 S02 跨批重挂闭环不断裂。
        SELECT COUNT(*) INTO v_cnt
          FROM LEAVE_DAILY_DETAIL
         WHERE BATCH_ID = v_batch
           AND STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
           AND NVL(EXCEPTION_FLAG, 'N') = 'N';
        IF v_cnt > 0 THEN
          RAISE_APPLICATION_ERROR(-20154,
            'S21拒绝收口:本批仍有 ' || v_cnt || ' 条在途PROCESSING明细未收口');
        END IF;
        pkg_leave_compensate.sp_close_batch(v_batch);
        v_ret := f_close_summary(v_batch);
        sp_finish_batch(v_batch, 'DONE', SUBSTRB(v_ret, 1, 500));
        COMMIT;
        RETURN 'OK:S21:DONE:' || v_ret;

      ELSE
        COMMIT;
        RETURN 'SKIP:unknown-step:' || v_step;
    END CASE;

    -- 下游步骤级致命异常会返回 'ERR:' 标记，必须让 Connect 标红；
    -- 单行核验失败(ng=N/err=N)已在明细表落盘 RETRY/FAILED，不阻断后续 S20/S21 补偿收口。
    IF v_ret IS NOT NULL AND INSTR(UPPER(v_ret), 'ERR:') > 0 THEN
      RAISE_APPLICATION_ERROR(-20153,
        '步骤 ' || v_step || ' 返回失败:' || SUBSTR(v_ret, 1, 300));
    END IF;

    sp_set_stage(v_batch, v_step, NULL);
    COMMIT;
    -- 其他步骤 v_ret 为 NULL，输出与改造前完全一致（如 'OK:S03'）
    RETURN 'OK:' || v_step || CASE WHEN v_ret IS NULL THEN '' ELSE ':' || v_ret END;

  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      pr_log_fail(v_batch, v_step, SQLERRM);
      RAISE;   -- 让 KNI 把这一步标红,而不是静默继续下一步
  END f_run;

END pkg_leave_batch;
/
