-- ============================================================================
-- 55_垂直拆表_扩展表与迁移.sql
-- 用途:对 LEAVE_DAILY_DETAIL 实施物理垂直拆表（方案二·第一阶段：建扩展表+迁移+视图）
-- 目标:
--   1) 新建 LEAVE_TASK_VERIFY_EXT —— 收口原 M3/M4/M5 共 10 个核对基线与结果列
--   2) 新建 LEAVE_TASK_SHIFT_EXT  —— 收口原 SHIFT_BEFORE / SHIFT_AFTER 2 个班次列
--   3) 幂等回填存量历史数据（仅当主表仍含旧列时自动执行，重复执行安全）
--   4) 新建兼容视图 V_LEAVE_DAILY_DETAIL_FULL 与 3 个运维排查视图
-- 执行顺序:
--   本脚本(阶段1) → 重编译 7 个业务包 → 更新 3 个 KNX → 全链路回归验收
--   → 观察稳定后执行 56_垂直拆表_删除旧列.sql(阶段2)
-- 兼容:Oracle 11g / 19c 均可幂等执行
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. 核对扩展表 LEAVE_TASK_VERIFY_EXT（1:1 对应 LEAVE_DAILY_DETAIL）
-- ----------------------------------------------------------------------------
DECLARE
    v_cnt NUMBER;
BEGIN
    SELECT COUNT(*) INTO v_cnt
      FROM USER_TABLES
     WHERE TABLE_NAME = 'LEAVE_TASK_VERIFY_EXT';

    IF v_cnt = 0 THEN
        EXECUTE IMMEDIATE '
            CREATE TABLE LEAVE_TASK_VERIFY_EXT (
                DETAIL_ID      NUMBER(12)     NOT NULL,
                STEP_CODE      VARCHAR2(10)   NOT NULL,
                TARGET_IDS     VARCHAR2(1000),
                TARGET_TIME    VARCHAR2(20),
                BASELINE_IDS   VARCHAR2(4000),
                BASELINE_CNT   NUMBER(6),
                BASELINE_TIME  NUMBER(12),
                VERIFY_RESULT  VARCHAR2(500),
                CREATED_TIME   DATE DEFAULT SYSDATE NOT NULL,
                UPDATED_TIME   DATE DEFAULT SYSDATE NOT NULL,
                CONSTRAINT PK_LEAVE_TASK_VERIFY_EXT PRIMARY KEY (DETAIL_ID),
                CONSTRAINT FK_VERIFY_EXT_DETAIL FOREIGN KEY (DETAIL_ID)
                    REFERENCES LEAVE_DAILY_DETAIL (DETAIL_ID),
                CONSTRAINT CK_VERIFY_EXT_STEP CHECK (STEP_CODE IN (''M3'', ''M4'', ''M5''))
            )';
        EXECUTE IMMEDIATE 'CREATE INDEX IX_VERIFY_EXT_STEP_TIME ON LEAVE_TASK_VERIFY_EXT (STEP_CODE, TARGET_TIME)';
        DBMS_OUTPUT.PUT_LINE('已创建 LEAVE_TASK_VERIFY_EXT');
    ELSE
        DBMS_OUTPUT.PUT_LINE('LEAVE_TASK_VERIFY_EXT 已存在,跳过建表');
    END IF;
END;
/

COMMENT ON TABLE  LEAVE_TASK_VERIFY_EXT               IS '明细核对扩展表(1:1):统一收口 M3/M4/M5 执行前定位、基线快照与写后核对结果';
COMMENT ON COLUMN LEAVE_TASK_VERIFY_EXT.DETAIL_ID     IS '主键/外键,关联 LEAVE_DAILY_DETAIL.DETAIL_ID';
COMMENT ON COLUMN LEAVE_TASK_VERIFY_EXT.STEP_CODE     IS '核对阶段:M3(取消付码)/M4(还原班次)/M5(写入付码)';
COMMENT ON COLUMN LEAVE_TASK_VERIFY_EXT.TARGET_IDS    IS 'M3待撤销目标 WFCTOTALID/TIMESHEETITEMID 或 SCHD/<cnt>';
COMMENT ON COLUMN LEAVE_TASK_VERIFY_EXT.TARGET_TIME   IS 'M3精确删除发生时刻(HH24:MI),供 S07 KNX 取数';
COMMENT ON COLUMN LEAVE_TASK_VERIFY_EXT.BASELINE_IDS  IS '执行前基线ID集合:M3/M5为WFCTOTALID列表,M4为排班SHIFTCODEID列表';
COMMENT ON COLUMN LEAVE_TASK_VERIFY_EXT.BASELINE_CNT  IS '执行前基线发生个数(M5)';
COMMENT ON COLUMN LEAVE_TASK_VERIFY_EXT.BASELINE_TIME IS '执行前基线去重时长合计(秒,M3/M5)';
COMMENT ON COLUMN LEAVE_TASK_VERIFY_EXT.VERIFY_RESULT IS '最近一次核对结果指纹(M3V=.../M4V=.../VPAY=...)';

-- ----------------------------------------------------------------------------
-- 2. 班次扩展表 LEAVE_TASK_SHIFT_EXT（1:1 对应 LEAVE_DAILY_DETAIL）
-- ----------------------------------------------------------------------------
DECLARE
    v_cnt NUMBER;
BEGIN
    SELECT COUNT(*) INTO v_cnt
      FROM USER_TABLES
     WHERE TABLE_NAME = 'LEAVE_TASK_SHIFT_EXT';

    IF v_cnt = 0 THEN
        EXECUTE IMMEDIATE '
            CREATE TABLE LEAVE_TASK_SHIFT_EXT (
                DETAIL_ID      NUMBER(12)     NOT NULL,
                SHIFT_BEFORE   VARCHAR2(200),
                SHIFT_AFTER    VARCHAR2(200),
                CREATED_TIME   DATE DEFAULT SYSDATE NOT NULL,
                UPDATED_TIME   DATE DEFAULT SYSDATE NOT NULL,
                CONSTRAINT PK_LEAVE_TASK_SHIFT_EXT PRIMARY KEY (DETAIL_ID),
                CONSTRAINT FK_SHIFT_EXT_DETAIL FOREIGN KEY (DETAIL_ID)
                    REFERENCES LEAVE_DAILY_DETAIL (DETAIL_ID)
            )';
        EXECUTE IMMEDIATE 'CREATE INDEX IX_SHIFT_EXT_AFTER ON LEAVE_TASK_SHIFT_EXT (SHIFT_AFTER)';
        DBMS_OUTPUT.PUT_LINE('已创建 LEAVE_TASK_SHIFT_EXT');
    ELSE
        DBMS_OUTPUT.PUT_LINE('LEAVE_TASK_SHIFT_EXT 已存在,跳过建表');
    END IF;
END;
/

COMMENT ON TABLE  LEAVE_TASK_SHIFT_EXT              IS '明细班次扩展表(1:1):仅记录涉及班次快照或班次切割/还原的明细';
COMMENT ON COLUMN LEAVE_TASK_SHIFT_EXT.DETAIL_ID    IS '主键/外键,关联 LEAVE_DAILY_DETAIL.DETAIL_ID';
COMMENT ON COLUMN LEAVE_TASK_SHIFT_EXT.SHIFT_BEFORE IS '处理前原班次 SHIFTCODEID(数值文本)';
COMMENT ON COLUMN LEAVE_TASK_SHIFT_EXT.SHIFT_AFTER  IS '处理后班次形态(HIDE:HH:MI:H / FULL_CUT / SKIP:... / MANUAL:... / ID:...)';

-- ----------------------------------------------------------------------------
-- 3. 存量历史数据幂等回填（动态 SQL，旧列已删时自动跳过）
-- ----------------------------------------------------------------------------
DECLARE
    v_has_shift  NUMBER := 0;
    v_has_m3     NUMBER := 0;
    v_has_m5     NUMBER := 0;
    v_cnt        NUMBER := 0;
BEGIN
    SELECT COUNT(*) INTO v_has_shift
      FROM USER_TAB_COLUMNS
     WHERE TABLE_NAME = 'LEAVE_DAILY_DETAIL'
       AND COLUMN_NAME IN ('SHIFT_BEFORE', 'SHIFT_AFTER');

    IF v_has_shift = 2 THEN
        EXECUTE IMMEDIATE '
            MERGE INTO LEAVE_TASK_SHIFT_EXT t
            USING (
                SELECT DETAIL_ID, SHIFT_BEFORE, SHIFT_AFTER, CREATED_TIME, UPDATED_TIME
                  FROM LEAVE_DAILY_DETAIL
                 WHERE SHIFT_BEFORE IS NOT NULL OR SHIFT_AFTER IS NOT NULL
            ) s
               ON (t.DETAIL_ID = s.DETAIL_ID)
            WHEN MATCHED THEN
              UPDATE SET t.SHIFT_BEFORE = NVL(t.SHIFT_BEFORE, s.SHIFT_BEFORE),
                         t.SHIFT_AFTER  = NVL(t.SHIFT_AFTER,  s.SHIFT_AFTER),
                         t.UPDATED_TIME = GREATEST(t.UPDATED_TIME, NVL(s.UPDATED_TIME, SYSDATE))
            WHEN NOT MATCHED THEN
              INSERT (DETAIL_ID, SHIFT_BEFORE, SHIFT_AFTER, CREATED_TIME, UPDATED_TIME)
              VALUES (s.DETAIL_ID, s.SHIFT_BEFORE, s.SHIFT_AFTER,
                      NVL(s.CREATED_TIME, SYSDATE), NVL(s.UPDATED_TIME, SYSDATE))';
        v_cnt := SQL%ROWCOUNT;
        DBMS_OUTPUT.PUT_LINE('回填 LEAVE_TASK_SHIFT_EXT 行数=' || v_cnt);
    ELSE
        DBMS_OUTPUT.PUT_LINE('主表旧班次列已移除,跳过 LEAVE_TASK_SHIFT_EXT 回填');
    END IF;

    SELECT COUNT(*) INTO v_has_m3
      FROM USER_TAB_COLUMNS
     WHERE TABLE_NAME = 'LEAVE_DAILY_DETAIL'
       AND COLUMN_NAME IN ('M3_TARGET_IDS', 'M3_TARGET_TIME', 'M3_BASELINE_IDS',
                           'M3_BASELINE_SUM', 'M3_VERIFY_RESULT', 'M4_BASELINE');

    SELECT COUNT(*) INTO v_has_m5
      FROM USER_TAB_COLUMNS
     WHERE TABLE_NAME = 'LEAVE_DAILY_DETAIL'
       AND COLUMN_NAME IN ('M5_BASELINE_IDS', 'M5_BASELINE_CNT', 'M5_BASELINE_TIME', 'M5_VERIFY_RESULT');

    IF v_has_m3 = 6 AND v_has_m5 = 4 THEN
        -- M5 写入核对行
        EXECUTE IMMEDIATE '
            MERGE INTO LEAVE_TASK_VERIFY_EXT t
            USING (
                SELECT DETAIL_ID,
                       ''M5'' AS STEP_CODE,
                       M5_BASELINE_IDS  AS BASELINE_IDS,
                       M5_BASELINE_CNT  AS BASELINE_CNT,
                       M5_BASELINE_TIME AS BASELINE_TIME,
                       M5_VERIFY_RESULT AS VERIFY_RESULT,
                       CREATED_TIME, UPDATED_TIME
                  FROM LEAVE_DAILY_DETAIL
                 WHERE TASK_TYPE = ''WRITE_PAYCODE''
                   AND (M5_BASELINE_IDS IS NOT NULL OR M5_BASELINE_CNT IS NOT NULL
                        OR M5_BASELINE_TIME IS NOT NULL OR M5_VERIFY_RESULT IS NOT NULL)
            ) s
               ON (t.DETAIL_ID = s.DETAIL_ID)
            WHEN MATCHED THEN
              UPDATE SET t.BASELINE_IDS  = NVL(t.BASELINE_IDS,  s.BASELINE_IDS),
                         t.BASELINE_CNT  = NVL(t.BASELINE_CNT,  s.BASELINE_CNT),
                         t.BASELINE_TIME = NVL(t.BASELINE_TIME, s.BASELINE_TIME),
                         t.VERIFY_RESULT = NVL(t.VERIFY_RESULT, s.VERIFY_RESULT),
                         t.UPDATED_TIME  = GREATEST(t.UPDATED_TIME, NVL(s.UPDATED_TIME, SYSDATE))
            WHEN NOT MATCHED THEN
              INSERT (DETAIL_ID, STEP_CODE, BASELINE_IDS, BASELINE_CNT, BASELINE_TIME,
                      VERIFY_RESULT, CREATED_TIME, UPDATED_TIME)
              VALUES (s.DETAIL_ID, s.STEP_CODE, s.BASELINE_IDS, s.BASELINE_CNT, s.BASELINE_TIME,
                      s.VERIFY_RESULT, NVL(s.CREATED_TIME, SYSDATE), NVL(s.UPDATED_TIME, SYSDATE))';
        DBMS_OUTPUT.PUT_LINE('回填 LEAVE_TASK_VERIFY_EXT(M5) 行数=' || SQL%ROWCOUNT);

        -- M3 取消核对行
        EXECUTE IMMEDIATE '
            MERGE INTO LEAVE_TASK_VERIFY_EXT t
            USING (
                SELECT DETAIL_ID,
                       ''M3'' AS STEP_CODE,
                       M3_TARGET_IDS    AS TARGET_IDS,
                       M3_TARGET_TIME   AS TARGET_TIME,
                       M3_BASELINE_IDS  AS BASELINE_IDS,
                       M3_BASELINE_SUM  AS BASELINE_TIME,
                       M3_VERIFY_RESULT AS VERIFY_RESULT,
                       CREATED_TIME, UPDATED_TIME
                  FROM LEAVE_DAILY_DETAIL
                 WHERE TASK_TYPE = ''CANCEL_PAYCODE''
                   AND (M3_TARGET_IDS IS NOT NULL OR M3_TARGET_TIME IS NOT NULL
                        OR M3_BASELINE_IDS IS NOT NULL OR M3_BASELINE_SUM IS NOT NULL
                        OR M3_VERIFY_RESULT IS NOT NULL)
            ) s
               ON (t.DETAIL_ID = s.DETAIL_ID)
            WHEN MATCHED THEN
              UPDATE SET t.TARGET_IDS    = NVL(t.TARGET_IDS,    s.TARGET_IDS),
                         t.TARGET_TIME   = NVL(t.TARGET_TIME,   s.TARGET_TIME),
                         t.BASELINE_IDS  = NVL(t.BASELINE_IDS,  s.BASELINE_IDS),
                         t.BASELINE_TIME = NVL(t.BASELINE_TIME, s.BASELINE_TIME),
                         t.VERIFY_RESULT = NVL(t.VERIFY_RESULT, s.VERIFY_RESULT),
                         t.UPDATED_TIME  = GREATEST(t.UPDATED_TIME, NVL(s.UPDATED_TIME, SYSDATE))
            WHEN NOT MATCHED THEN
              INSERT (DETAIL_ID, STEP_CODE, TARGET_IDS, TARGET_TIME, BASELINE_IDS,
                      BASELINE_TIME, VERIFY_RESULT, CREATED_TIME, UPDATED_TIME)
              VALUES (s.DETAIL_ID, s.STEP_CODE, s.TARGET_IDS, s.TARGET_TIME, s.BASELINE_IDS,
                      s.BASELINE_TIME, s.VERIFY_RESULT, NVL(s.CREATED_TIME, SYSDATE), NVL(s.UPDATED_TIME, SYSDATE))';
        DBMS_OUTPUT.PUT_LINE('回填 LEAVE_TASK_VERIFY_EXT(M3) 行数=' || SQL%ROWCOUNT);

        -- M4 还原班次核对行
        EXECUTE IMMEDIATE '
            MERGE INTO LEAVE_TASK_VERIFY_EXT t
            USING (
                SELECT DETAIL_ID,
                       ''M4'' AS STEP_CODE,
                       M4_BASELINE      AS BASELINE_IDS,
                       M3_VERIFY_RESULT AS VERIFY_RESULT,
                       CREATED_TIME, UPDATED_TIME
                  FROM LEAVE_DAILY_DETAIL
                 WHERE TASK_TYPE = ''RESTORE_SHIFT''
                   AND (M4_BASELINE IS NOT NULL OR M3_VERIFY_RESULT IS NOT NULL)
            ) s
               ON (t.DETAIL_ID = s.DETAIL_ID)
            WHEN MATCHED THEN
              UPDATE SET t.BASELINE_IDS  = NVL(t.BASELINE_IDS,  s.BASELINE_IDS),
                         t.VERIFY_RESULT = NVL(t.VERIFY_RESULT, s.VERIFY_RESULT),
                         t.UPDATED_TIME  = GREATEST(t.UPDATED_TIME, NVL(s.UPDATED_TIME, SYSDATE))
            WHEN NOT MATCHED THEN
              INSERT (DETAIL_ID, STEP_CODE, BASELINE_IDS, VERIFY_RESULT, CREATED_TIME, UPDATED_TIME)
              VALUES (s.DETAIL_ID, s.STEP_CODE, s.BASELINE_IDS, s.VERIFY_RESULT,
                      NVL(s.CREATED_TIME, SYSDATE), NVL(s.UPDATED_TIME, SYSDATE))';
        DBMS_OUTPUT.PUT_LINE('回填 LEAVE_TASK_VERIFY_EXT(M4) 行数=' || SQL%ROWCOUNT);
    ELSE
        DBMS_OUTPUT.PUT_LINE('主表旧 M3/M4/M5 核对列已移除,跳过 LEAVE_TASK_VERIFY_EXT 回填');
    END IF;

    COMMIT;
END;
/

-- ----------------------------------------------------------------------------
-- 4. 兼容视图 + 运维排查视图
-- ----------------------------------------------------------------------------

-- 4.1 兼容全量视图：保持原 36 列别名，供 KNX 或旧排查 SQL 平滑过渡
CREATE OR REPLACE VIEW V_LEAVE_DAILY_DETAIL_FULL AS
SELECT d.DETAIL_ID,
       d.BATCH_ID,
       d.DOC_NO,
       d.DOC_VERSION,
       d.EMPLOYEE_NO,
       d.LEAVE_DATE,
       d.TASK_TYPE,
       d.ACTION_ORDER,
       d.KRONOS_PAYCODE,
       d.ORIG_START,
       d.ORIG_END,
       d.ORIG_DURATION,
       d.ACT_START,
       d.ACT_END,
       d.ACT_DURATION,
       d.CALC_BASIS,
       d.REF_DETAIL_ID,
       s.SHIFT_BEFORE,
       s.SHIFT_AFTER,
       d.EXCEPTION_FLAG,
       d.EXCEPTION_REASON,
       d.STATUS,
       d.RETRY_COUNT,
       d.KRONOS_RECORD_ID,
       d.CREATED_TIME,
       d.UPDATED_TIME,
       CASE WHEN v.STEP_CODE = 'M3' THEN v.TARGET_IDS    END AS M3_TARGET_IDS,
       CASE WHEN v.STEP_CODE = 'M3' THEN v.TARGET_TIME   END AS M3_TARGET_TIME,
       CASE WHEN v.STEP_CODE = 'M3' THEN v.BASELINE_IDS  END AS M3_BASELINE_IDS,
       CASE WHEN v.STEP_CODE = 'M3' THEN v.BASELINE_TIME END AS M3_BASELINE_SUM,
       CASE WHEN v.STEP_CODE IN ('M3', 'M4') THEN v.VERIFY_RESULT END AS M3_VERIFY_RESULT,
       CASE WHEN v.STEP_CODE = 'M4' THEN v.BASELINE_IDS  END AS M4_BASELINE,
       CASE WHEN v.STEP_CODE = 'M5' THEN v.BASELINE_IDS  END AS M5_BASELINE_IDS,
       CASE WHEN v.STEP_CODE = 'M5' THEN v.BASELINE_CNT  END AS M5_BASELINE_CNT,
       CASE WHEN v.STEP_CODE = 'M5' THEN v.BASELINE_TIME END AS M5_BASELINE_TIME,
       CASE WHEN v.STEP_CODE = 'M5' THEN v.VERIFY_RESULT END AS M5_VERIFY_RESULT
  FROM LEAVE_DAILY_DETAIL d
  LEFT JOIN LEAVE_TASK_SHIFT_EXT  s ON s.DETAIL_ID = d.DETAIL_ID
  LEFT JOIN LEAVE_TASK_VERIFY_EXT v ON v.DETAIL_ID = d.DETAIL_ID;

-- 4.2 人工排障总览视图（精简 15 列，一眼看清状态/班次/核对结果）
CREATE OR REPLACE VIEW V_LEAVE_DAILY_OVERVIEW AS
SELECT d.DETAIL_ID,
       d.BATCH_ID,
       d.DOC_NO,
       d.DOC_VERSION,
       d.EMPLOYEE_NO,
       d.LEAVE_DATE,
       d.TASK_TYPE,
       d.KRONOS_PAYCODE,
       CASE WHEN d.ACT_START IS NOT NULL AND d.ACT_END IS NOT NULL
            THEN TO_CHAR(d.ACT_START, 'HH24:MI') || '-' || TO_CHAR(d.ACT_END, 'HH24:MI')
            END AS ACT_SPAN,
       d.ACT_DURATION,
       d.STATUS,
       d.EXCEPTION_FLAG,
       CASE WHEN s.SHIFT_BEFORE IS NOT NULL OR s.SHIFT_AFTER IS NOT NULL
            THEN NVL(s.SHIFT_BEFORE, '-') || ' -> ' || NVL(s.SHIFT_AFTER, '-')
            END AS SHIFT_CHANGE,
       v.VERIFY_RESULT,
       d.EXCEPTION_REASON,
       d.UPDATED_TIME
  FROM LEAVE_DAILY_DETAIL d
  LEFT JOIN LEAVE_TASK_SHIFT_EXT  s ON s.DETAIL_ID = d.DETAIL_ID
  LEFT JOIN LEAVE_TASK_VERIFY_EXT v ON v.DETAIL_ID = d.DETAIL_ID;

-- 4.3 付码任务专用视图（仅 WRITE_PAYCODE / CANCEL_PAYCODE）
CREATE OR REPLACE VIEW V_LEAVE_TASK_PAYCODE AS
SELECT d.DETAIL_ID,
       d.BATCH_ID,
       d.DOC_NO,
       d.DOC_VERSION,
       d.EMPLOYEE_NO,
       d.LEAVE_DATE,
       d.TASK_TYPE,
       d.KRONOS_PAYCODE,
       d.ACT_START,
       d.ACT_END,
       d.ACT_DURATION,
       d.STATUS,
       d.EXCEPTION_FLAG,
       v.STEP_CODE,
       v.TARGET_IDS,
       v.TARGET_TIME,
       v.BASELINE_IDS,
       v.BASELINE_CNT,
       v.BASELINE_TIME,
       v.VERIFY_RESULT,
       d.EXCEPTION_REASON,
       d.UPDATED_TIME
  FROM LEAVE_DAILY_DETAIL d
  LEFT JOIN LEAVE_TASK_VERIFY_EXT v ON v.DETAIL_ID = d.DETAIL_ID
 WHERE d.TASK_TYPE IN ('WRITE_PAYCODE', 'CANCEL_PAYCODE');

-- 4.4 班次任务专用视图（仅 SHIFT_CUT / RESTORE_SHIFT / DELETE_CUT_SHIFT）
CREATE OR REPLACE VIEW V_LEAVE_TASK_SHIFT AS
SELECT d.DETAIL_ID,
       d.BATCH_ID,
       d.DOC_NO,
       d.DOC_VERSION,
       d.EMPLOYEE_NO,
       d.LEAVE_DATE,
       d.TASK_TYPE,
       d.STATUS,
       d.EXCEPTION_FLAG,
       s.SHIFT_BEFORE,
       s.SHIFT_AFTER,
       v.BASELINE_IDS  AS M4_BASELINE,
       v.VERIFY_RESULT AS M4_VERIFY_RESULT,
       d.EXCEPTION_REASON,
       d.UPDATED_TIME
  FROM LEAVE_DAILY_DETAIL d
  LEFT JOIN LEAVE_TASK_SHIFT_EXT  s ON s.DETAIL_ID = d.DETAIL_ID
  LEFT JOIN LEAVE_TASK_VERIFY_EXT v ON v.DETAIL_ID = d.DETAIL_ID
 WHERE d.TASK_TYPE IN ('SHIFT_CUT', 'RESTORE_SHIFT', 'DELETE_CUT_SHIFT');

-- ----------------------------------------------------------------------------
-- 5. 建表与回填验收（只读）
-- ----------------------------------------------------------------------------
SELECT 'LEAVE_DAILY_DETAIL'    AS OBJ, COUNT(*) AS ROW_CNT FROM LEAVE_DAILY_DETAIL
UNION ALL
SELECT 'LEAVE_TASK_SHIFT_EXT'  AS OBJ, COUNT(*) AS ROW_CNT FROM LEAVE_TASK_SHIFT_EXT
UNION ALL
SELECT 'LEAVE_TASK_VERIFY_EXT' AS OBJ, COUNT(*) AS ROW_CNT FROM LEAVE_TASK_VERIFY_EXT;

SELECT OBJECT_NAME, OBJECT_TYPE, STATUS
  FROM USER_OBJECTS
 WHERE OBJECT_NAME IN ('LEAVE_TASK_VERIFY_EXT', 'LEAVE_TASK_SHIFT_EXT',
                       'V_LEAVE_DAILY_DETAIL_FULL', 'V_LEAVE_DAILY_OVERVIEW',
                       'V_LEAVE_TASK_PAYCODE', 'V_LEAVE_TASK_SHIFT')
 ORDER BY OBJECT_TYPE, OBJECT_NAME;
