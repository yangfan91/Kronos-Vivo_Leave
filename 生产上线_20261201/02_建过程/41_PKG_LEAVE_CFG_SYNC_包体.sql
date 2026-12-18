-- ============================================================================
-- 76.2 配置同步包 —— 整段替换 pkg_leave_cfg_sync 包体（三列回迁表B 版）
-- 配套：76_配置列回迁表B_方案与执行单.md
-- 前提：76.1 已跑（表A 2列 / 表B 14列、两 STG 2/14 列、两 _BAK 已重建）
-- 变化点（相对 71.2）：
--   表A STG 2列  → MERGE 表A 2列（不再带三列）
--   表B STG 14列 → MERGE 表B 14列（PAYRULE/ENABLED/EFFECTIVE_DATE 落表B）
--   ENABLED/PAYRULE/EFFECTIVE_DATE 校验改在表B STG
--   ENABLED 停用模式：改停表B（按 KRONOS_LEAVE_CODE 整条停），不再停表A
-- 编译：PL/SQL Developer 整段选中 F8，一次一个对象。STATUS 必须 VALID。
-- 全部字面量，不含替换变量（与号变量）。
-- 日期：2026-12-16
-- ============================================================================

CREATE OR REPLACE PACKAGE BODY pkg_leave_cfg_sync IS

  PROCEDURE sp_sync_from_tbl(p_disable_missing IN VARCHAR2 DEFAULT 'N') IS
    v_src_a      NUMBER := 0;
    v_src_b      NUMBER := 0;
    v_bad        NUMBER := 0;
    v_exist_a    NUMBER := 0;
    v_exist_b    NUMBER := 0;
    v_merge_a    NUMBER := 0;
    v_merge_b    NUMBER := 0;
    v_ins_a      NUMBER := 0;
    v_upd_a      NUMBER := 0;
    v_ins_b      NUMBER := 0;
    v_upd_b      NUMBER := 0;
    v_dis        NUMBER := 0;
    v_mode       VARCHAR2(10) := UPPER(SUBSTR(TRIM(p_disable_missing), 1, 1));
    v_min_rows   NUMBER := 10;
  BEGIN
    -- ---------- 1. 空表保护 ----------
    SELECT COUNT(*) INTO v_src_a FROM BPM_LEAVE_TYPE_MAP_STG;
    SELECT COUNT(*) INTO v_src_b FROM BPM_PAYCODE_CFG_STG;
    IF v_src_a = 0 OR v_src_b = 0 THEN
      RAISE_APPLICATION_ERROR(-20001,
        '配置同步拒绝：STG 为空（表A ' || v_src_a || ' 行 / 表B ' || v_src_b ||
        ' 行）。请检查两个 .TBL 是否有数据、Source Table Name 是否正确、records-to-skip 是否为1。正式表未改动。');
    END IF;
    IF v_mode = 'Y' AND (v_src_a < v_min_rows OR v_src_b < v_min_rows) THEN
      RAISE_APPLICATION_ERROR(-20002,
        '配置同步拒绝：停用模式要求两张 STG 至少 ' || v_min_rows ||
        ' 行，实际 A=' || v_src_a || ' / B=' || v_src_b || '。疑似误删，正式表未改动。');
    END IF;

    -- ---------- 2. 表A 校验：BPM 名不许空/重复、KRONOS_LEAVE_CODE 必填 ----------
    SELECT COUNT(*) INTO v_bad FROM (
      SELECT TRIM(BPM_LEAVE_NAME) k FROM BPM_LEAVE_TYPE_MAP_STG
       WHERE BPM_LEAVE_NAME IS NOT NULL AND TRIM(BPM_LEAVE_NAME) IS NOT NULL
       GROUP BY TRIM(BPM_LEAVE_NAME) HAVING COUNT(*) > 1);
    IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20003, '配置同步拒绝：表A STG 有 ' || v_bad || ' 组重复 BPM_LEAVE_NAME。');
    END IF;
    SELECT COUNT(*) INTO v_bad FROM BPM_LEAVE_TYPE_MAP_STG
     WHERE BPM_LEAVE_NAME IS NULL OR TRIM(BPM_LEAVE_NAME) IS NULL
        OR KRONOS_LEAVE_CODE IS NULL OR TRIM(KRONOS_LEAVE_CODE) IS NULL;
    IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20004,
        '配置同步拒绝：表A STG 有 ' || v_bad || ' 行缺 BPM_LEAVE_NAME 或 KRONOS_LEAVE_CODE（两列必填）。');
    END IF;

    -- ---------- 3. 表B 校验：KRONOS_LEAVE_CODE / WORKDAY 不许空/重复 ----------
    SELECT COUNT(*) INTO v_bad FROM (
      SELECT TRIM(KRONOS_LEAVE_CODE) k FROM BPM_PAYCODE_CFG_STG
       WHERE KRONOS_LEAVE_CODE IS NOT NULL AND TRIM(KRONOS_LEAVE_CODE) IS NOT NULL
       GROUP BY TRIM(KRONOS_LEAVE_CODE) HAVING COUNT(*) > 1);
    IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20005, '配置同步拒绝：表B STG 有 ' || v_bad || ' 组重复 KRONOS_LEAVE_CODE。');
    END IF;
    SELECT COUNT(*) INTO v_bad FROM BPM_PAYCODE_CFG_STG
     WHERE KRONOS_LEAVE_CODE IS NULL OR TRIM(KRONOS_LEAVE_CODE) IS NULL
        OR WORKDAY_PAYCODE IS NULL OR TRIM(WORKDAY_PAYCODE) IS NULL;
    IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20006,
        '配置同步拒绝：表B STG 有 ' || v_bad || ' 行缺 KRONOS_LEAVE_CODE 或 WORKDAY_PAYCODE（两列必填）。');
    END IF;

    -- ---------- 4. 两表关联完整性：表A 的 KRONOS_LEAVE_CODE 必须能在表B 找到 ----------
    SELECT COUNT(*) INTO v_bad
      FROM BPM_LEAVE_TYPE_MAP_STG a
     WHERE NOT EXISTS (SELECT 1 FROM BPM_PAYCODE_CFG_STG b
                        WHERE TRIM(b.KRONOS_LEAVE_CODE) = TRIM(a.KRONOS_LEAVE_CODE));
    IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20007,
        '配置同步拒绝：表A 有 ' || v_bad || ' 行的 KRONOS_LEAVE_CODE 在表B 找不到对应付码配置。两表必须配套。');
    END IF;

    -- ---------- 5. 表B 数值列合法性（MIN_HOURS / UNIT / MAX_HOURS）----------
    SELECT COUNT(*) INTO v_bad FROM BPM_PAYCODE_CFG_STG
     WHERE (MIN_HOURS IS NOT NULL AND TRIM(MIN_HOURS) IS NOT NULL
            AND NOT REGEXP_LIKE(TRIM(MIN_HOURS), '^[0-9]+([.][0-9]+)?$'))
        OR (UNIT IS NOT NULL AND TRIM(UNIT) IS NOT NULL
            AND NOT REGEXP_LIKE(TRIM(UNIT), '^[0-9]+([.][0-9]+)?$'))
        OR (MAX_HOURS IS NOT NULL AND TRIM(MAX_HOURS) IS NOT NULL
            AND NOT REGEXP_LIKE(TRIM(MAX_HOURS), '^[0-9]+([.][0-9]+)?$'));
    IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20008, '配置同步拒绝：表B STG 有 ' || v_bad || ' 行数值列非数字（须写 0.50 不能写 .5）。');
    END IF;

    -- ---------- 6. 表B 三列校验（76号从表A回迁）：ENABLED=Y/N（空按Y）、EFFECTIVE_DATE=YYYY-MM-DD ----------
    SELECT COUNT(*) INTO v_bad FROM BPM_PAYCODE_CFG_STG
     WHERE ENABLED IS NOT NULL AND TRIM(ENABLED) IS NOT NULL
       AND UPPER(SUBSTR(TRIM(ENABLED), 1, 1)) NOT IN ('Y', 'N');
    IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20010, '配置同步拒绝：表B STG 有 ' || v_bad || ' 行 ENABLED 非 Y/N。');
    END IF;
    SELECT COUNT(*) INTO v_bad FROM BPM_PAYCODE_CFG_STG
     WHERE EFFECTIVE_DATE IS NOT NULL AND TRIM(EFFECTIVE_DATE) IS NOT NULL
       AND NOT REGEXP_LIKE(TRIM(EFFECTIVE_DATE), '^[0-9]{4}-[0-9]{2}-[0-9]{2}$');
    IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20011, '配置同步拒绝：表B STG 有 ' || v_bad || ' 行 EFFECTIVE_DATE 不是 YYYY-MM-DD。');
    END IF;

    -- ---------- 7. 同步前快照（同事务，用已重建的 _BAK 表）----------
    DELETE FROM BPM_LEAVE_TYPE_MAP_BAK;
    INSERT INTO BPM_LEAVE_TYPE_MAP_BAK SELECT * FROM BPM_LEAVE_TYPE_MAP;
    DELETE FROM BPM_PAYCODE_CFG_BAK;
    INSERT INTO BPM_PAYCODE_CFG_BAK SELECT * FROM BPM_PAYCODE_CFG;

    SELECT COUNT(*) INTO v_exist_a FROM BPM_LEAVE_TYPE_MAP t
     WHERE EXISTS (SELECT 1 FROM BPM_LEAVE_TYPE_MAP_STG s
                    WHERE TRIM(s.BPM_LEAVE_NAME) = t.BPM_LEAVE_NAME);
    SELECT COUNT(*) INTO v_exist_b FROM BPM_PAYCODE_CFG t
     WHERE EXISTS (SELECT 1 FROM BPM_PAYCODE_CFG_STG s
                    WHERE TRIM(s.KRONOS_LEAVE_CODE) = t.KRONOS_LEAVE_CODE);

    -- ---------- 8. MERGE 表A（2列业务列）----------
    MERGE INTO BPM_LEAVE_TYPE_MAP t
    USING (
      SELECT TRIM(BPM_LEAVE_NAME)    AS BPM_LEAVE_NAME,
             TRIM(KRONOS_LEAVE_CODE) AS KRONOS_LEAVE_CODE
        FROM BPM_LEAVE_TYPE_MAP_STG
    ) s
    ON (t.BPM_LEAVE_NAME = s.BPM_LEAVE_NAME)
    WHEN MATCHED THEN UPDATE SET
         t.KRONOS_LEAVE_CODE = s.KRONOS_LEAVE_CODE,
         t.UPDATED_TIME      = SYSDATE
    WHEN NOT MATCHED THEN INSERT
         (MAP_ID, BPM_LEAVE_NAME, KRONOS_LEAVE_CODE, CREATED_TIME, UPDATED_TIME)
    VALUES
         (SEQ_BPM_LEAVE_TYPE_MAP.NEXTVAL, s.BPM_LEAVE_NAME, s.KRONOS_LEAVE_CODE, SYSDATE, SYSDATE);
    v_merge_a := SQL%ROWCOUNT;

    -- ---------- 9. MERGE 表B（14列业务列）----------
    MERGE INTO BPM_PAYCODE_CFG t
    USING (
      SELECT TRIM(KRONOS_LEAVE_CODE)  AS KRONOS_LEAVE_CODE,
             TRIM(WORKDAY_PAYCODE)    AS WORKDAY_PAYCODE,
             NULLIF(TRIM(RESTDAY_PAYCODE), '')  AS RESTDAY_PAYCODE,
             NULLIF(TRIM(HOLIDAY_PAYCODE), '')  AS HOLIDAY_PAYCODE,
             TO_NUMBER(NULLIF(TRIM(MIN_HOURS), ''))  AS MIN_HOURS,
             TO_NUMBER(NULLIF(TRIM(UNIT), ''))       AS UNIT,
             TO_NUMBER(NULLIF(TRIM(MAX_HOURS), ''))  AS MAX_HOURS,
             NVL(NULLIF(UPPER(SUBSTR(TRIM(SKIP_HOLIDAY), 1, 1)), ''), 'N') AS SKIP_HOLIDAY,
             NVL(NULLIF(UPPER(SUBSTR(TRIM(CHECK_SCHEDULE), 1, 1)), ''), 'Y') AS CHECK_SCHEDULE,
             NVL(NULLIF(TRIM(DEFAULT_START), ''), '08:00') AS DEFAULT_START,
             NULLIF(TRIM(REMARK), '') AS REMARK,
             NULLIF(TRIM(PAYRULE), '') AS PAYRULE,
             NVL(NULLIF(UPPER(SUBSTR(TRIM(ENABLED), 1, 1)), ''), 'Y') AS ENABLED,
             TO_DATE(NULLIF(TRIM(EFFECTIVE_DATE), ''), 'YYYY-MM-DD') AS EFFECTIVE_DATE
        FROM BPM_PAYCODE_CFG_STG
    ) s
    ON (t.KRONOS_LEAVE_CODE = s.KRONOS_LEAVE_CODE)
    WHEN MATCHED THEN UPDATE SET
         t.WORKDAY_PAYCODE   = s.WORKDAY_PAYCODE,
         t.RESTDAY_PAYCODE   = s.RESTDAY_PAYCODE,
         t.HOLIDAY_PAYCODE   = s.HOLIDAY_PAYCODE,
         t.MIN_HOURS         = s.MIN_HOURS,
         t.UNIT              = s.UNIT,
         t.MAX_HOURS         = s.MAX_HOURS,
         t.SKIP_HOLIDAY      = s.SKIP_HOLIDAY,
         t.CHECK_SCHEDULE    = s.CHECK_SCHEDULE,
         t.DEFAULT_START     = s.DEFAULT_START,
         t.REMARK            = s.REMARK,
         t.PAYRULE           = s.PAYRULE,
         t.ENABLED           = s.ENABLED,
         t.EFFECTIVE_DATE    = s.EFFECTIVE_DATE,
         t.UPDATED_TIME      = SYSDATE
    WHEN NOT MATCHED THEN INSERT
         (CFG_ID, KRONOS_LEAVE_CODE, WORKDAY_PAYCODE, RESTDAY_PAYCODE, HOLIDAY_PAYCODE,
          MIN_HOURS, UNIT, MAX_HOURS, SKIP_HOLIDAY, CHECK_SCHEDULE, DEFAULT_START, REMARK,
          PAYRULE, ENABLED, EFFECTIVE_DATE, CREATED_TIME, UPDATED_TIME)
    VALUES
         (SEQ_BPM_PAYCODE_CFG.NEXTVAL, s.KRONOS_LEAVE_CODE, s.WORKDAY_PAYCODE,
          s.RESTDAY_PAYCODE, s.HOLIDAY_PAYCODE, s.MIN_HOURS, s.UNIT, s.MAX_HOURS,
          s.SKIP_HOLIDAY, s.CHECK_SCHEDULE, s.DEFAULT_START, s.REMARK,
          s.PAYRULE, s.ENABLED, s.EFFECTIVE_DATE, SYSDATE, SYSDATE);
    v_merge_b := SQL%ROWCOUNT;

    -- 拆 INS/UPD 两个口径（v_exist 是 MERGE 前将命中 UPDATE 的行数）
    v_upd_a := v_exist_a;
    v_ins_a := v_merge_a - v_exist_a;
    v_upd_b := v_exist_b;
    v_ins_b := v_merge_b - v_exist_b;

    -- ---------- 10. 可选停用：正式表有、STG 无 → 表B.ENABLED='N'（按 KRONOS_LEAVE_CODE 整条停）----------
    IF v_mode = 'Y' THEN
      UPDATE BPM_PAYCODE_CFG t SET t.ENABLED = 'N', t.UPDATED_TIME = SYSDATE
       WHERE NVL(t.ENABLED, 'Y') = 'Y'
         AND NOT EXISTS (SELECT 1 FROM BPM_PAYCODE_CFG_STG s
                          WHERE TRIM(s.KRONOS_LEAVE_CODE) = t.KRONOS_LEAVE_CODE);
      v_dis := SQL%ROWCOUNT;
    END IF;

    -- ---------- 11. 日志 ----------
    INSERT INTO BPM_LEAVE_CFG_SYNC_LOG
      (SYNC_ID, SYNC_TIME, SRC_ROWS_A, SRC_ROWS_B, INS_CNT_A, UPD_CNT_A,
       INS_CNT_B, UPD_CNT_B, DIS_CNT, SYNC_MODE, RESULT)
    VALUES
      (SEQ_BPM_LEAVE_CFG_SYNC_LOG.NEXTVAL, SYSDATE, v_src_a, v_src_b, v_ins_a, v_upd_a,
       v_ins_b, v_upd_b, v_dis, v_mode, 'OK');
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_sync_from_tbl;

  -- 2026-12-18 新增：自治事务包装函数，供 WIM Source SQL Query 以 SELECT ... FROM DUAL 方式调用
  FUNCTION f_sync_from_tbl(p_disable_missing IN VARCHAR2 DEFAULT 'N') RETURN VARCHAR2 IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    sp_sync_from_tbl(p_disable_missing);
    RETURN 'OK';
  END f_sync_from_tbl;
END pkg_leave_cfg_sync;
/

-- 编译后核对
SELECT object_name, object_type, status
  FROM user_objects
 WHERE object_name = 'PKG_LEAVE_CFG_SYNC';
-- 判定：STATUS = VALID；USER_ERRORS 0

-- ===== 76.2 结束。下一步：编译 76.3 04包体 → 重灌两 STG → sp_sync_from_tbl('N') =====
