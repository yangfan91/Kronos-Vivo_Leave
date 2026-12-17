-- ============================================================================
-- 12_DDL_M5核对基线修正.sql
-- 用途:为 M5 写入结果核对增加"写前基线"与"派生付码"能力
-- 背景:2026-10-28 B20261026R1 实测发现 sp_after_kni_write 仅凭
--       vp_totals 存在性判定成功,导致 Kronos 实际拒绝(WTK-08244 Cascading
--       Profile / 调休余额透支)时仍标记 SUCCESS。10/29 复查才暴露为 FAILED。
-- 修正思路:
--   1) sp_claim 领取 M5 任务时,记录该人该日 vp_totals 的基线
--      (TIMESHEETITEMID 集合 + 行数),存 LEAVE_DAILY_DETAIL 新列;
--   2) sp_after_kni_write 要求出现基线之外的新 TIMESHEETITEMID,
--      且同 TIMESHEETITEMID 下的有效时长增量 = ACT_DURATION 才判成功;
--   3) 识别 Kronos 级联付码:父付码(TIMESHEETITEMID 对应多行)自身时长为 0,
--      实际时长落在派生付码上,通过 TIMESHEETITEMID 聚合求和后核对。
-- 环境:测试库(与 10 号脚本同策略:幂等、不清数据、不重跑建表)
-- 日期:2026-11-04
-- 执行:SQL 窗口全选按 F8 执行一次即可
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 12.1 明细表增加基线列
--   M5_BASELINE_IDS   : 领取前该人该日 vp_totals 的 TIMESHEETITEMID 列表
--                       (逗号分隔,Oracle 11g 无 LISTAGG 保序问题时可换 JSON)
--   M5_BASELINE_CNT   : 领取前该人该日 vp_totals 行数
--   M5_BASELINE_TIME  : 领取前该人该日该付码的时长合计(秒)
--   M5_VERIFY_RESULT  : 最近一次核对结果(便于排查,如 BASE=3/NEW=1/HOURS=8)
-- ----------------------------------------------------------------------------
DECLARE
    PROCEDURE add_col(p_col VARCHAR2, p_type VARCHAR2, p_comment VARCHAR2) IS
        v_cnt NUMBER;
    BEGIN
        SELECT COUNT(*)
          INTO v_cnt
          FROM USER_TAB_COLUMNS
         WHERE TABLE_NAME  = 'LEAVE_DAILY_DETAIL'
           AND COLUMN_NAME = p_col;

        IF v_cnt = 0 THEN
            EXECUTE IMMEDIATE 'ALTER TABLE LEAVE_DAILY_DETAIL ADD (' ||
                              p_col || ' ' || p_type || ')';
            EXECUTE IMMEDIATE 'COMMENT ON COLUMN LEAVE_DAILY_DETAIL.' ||
                              p_col || ' IS ''' || p_comment || '''';
            DBMS_OUTPUT.PUT_LINE('新增列 LEAVE_DAILY_DETAIL.' || p_col);
        ELSE
            DBMS_OUTPUT.PUT_LINE('已存在,跳过 LEAVE_DAILY_DETAIL.' || p_col);
        END IF;
    END;
BEGIN
    add_col('M5_BASELINE_IDS',  'VARCHAR2(4000)',
            'M5领取前该人该日承载付码的WFCTOTALID集合(逗号分隔,核对基线);2026-11-04由TIMESHEETITEMID改为WFCTOTALID');
    add_col('M5_BASELINE_CNT',  'NUMBER(6)',
            'M5领取前该人该日承载付码的WFCTOTALID个数(核对基线)');
    add_col('M5_BASELINE_TIME', 'NUMBER(12)',
            'M5领取前承载付码各WFCTOTALID的MAX(TIMEINSECONDS)之和(秒)');
    add_col('M5_VERIFY_RESULT', 'VARCHAR2(500)',
            'M5最近一次核对明细:VPAY=承载付码/BASE_CNT/NEW_CNT/NEW_MAX_SEC/ALL_MAX_SEC/EXPECT_SEC');
    COMMIT;
END;
/

-- ----------------------------------------------------------------------------
-- 12.1b 强制刷新列注释(幂等)
--      上面的 add_col 只对"新建的列"写注释;本次基线语义由
--      TIMESHEETITEMID 改为 WFCTOTALID,已存在列的旧注释必须一并更正,
--      否则后来人会按旧口径理解 M5_BASELINE_IDS。
-- ----------------------------------------------------------------------------
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M5_BASELINE_IDS  IS
    'M5领取前该人该日承载付码的WFCTOTALID集合(逗号分隔,核对基线);2026-11-04由TIMESHEETITEMID改为WFCTOTALID';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M5_BASELINE_CNT  IS
    'M5领取前该人该日承载付码的WFCTOTALID个数(核对基线)';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M5_BASELINE_TIME IS
    'M5领取前承载付码各WFCTOTALID的MAX(TIMEINSECONDS)之和(秒)';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M5_VERIFY_RESULT IS
    'M5最近一次核对明细:VPAY=承载付码/BASE_CNT/NEW_CNT/NEW_MAX_SEC/ALL_MAX_SEC/EXPECT_SEC';
COMMIT;

-- ----------------------------------------------------------------------------
-- 12.2 索引:核对时按 人+日+付码 扫 vp_totals,补索引前先确认权限
--     (vp_totals 为 Kronos 视图,无法建索引;此处仅为源表查询提示,不执行)
-- ----------------------------------------------------------------------------

-- ----------------------------------------------------------------------------
-- 12.3 核对基线历史表:记录每次 M5 领取时的基线快照,便于事后追溯
--     明细列只保留最后一次;历史由此表沉淀
-- ----------------------------------------------------------------------------
DECLARE
    v_cnt NUMBER;
BEGIN
    SELECT COUNT(*) INTO v_cnt
      FROM USER_TABLES WHERE TABLE_NAME = 'LEAVE_M5_BASELINE';

    IF v_cnt = 0 THEN
        EXECUTE IMMEDIATE '
            CREATE TABLE LEAVE_M5_BASELINE (
                BASELINE_ID     NUMBER(12)     NOT NULL,
                DETAIL_ID       NUMBER(12)     NOT NULL,
                BATCH_ID        VARCHAR2(64)   NOT NULL,
                EMPLOYEE_NO     VARCHAR2(32)   NOT NULL,
                LEAVE_DATE      DATE           NOT NULL,
                KRONOS_PAYCODE  VARCHAR2(100),
                ITEM_IDS        VARCHAR2(4000),
                ROW_CNT         NUMBER(6),
                TOTAL_SECONDS   NUMBER(12),
                CREATED_TIME    DATE DEFAULT SYSDATE,
                CONSTRAINT PK_LEAVE_M5_BASELINE PRIMARY KEY (BASELINE_ID)
            )';
        EXECUTE IMMEDIATE 'CREATE INDEX IX_M5_BASELINE_DETAIL ON LEAVE_M5_BASELINE (DETAIL_ID)';
        EXECUTE IMMEDIATE 'CREATE SEQUENCE SEQ_LEAVE_M5_BASELINE START WITH 1 INCREMENT BY 1';
        EXECUTE IMMEDIATE 'COMMENT ON TABLE LEAVE_M5_BASELINE IS ''M5领取前的vp_totals基线快照,供写后核对与追溯''';
        DBMS_OUTPUT.PUT_LINE('已创建 LEAVE_M5_BASELINE 及序列');
    ELSE
        DBMS_OUTPUT.PUT_LINE('LEAVE_M5_BASELINE 已存在,跳过');
    END IF;

    -- 序列单独幂等检查(表可能手工建过但序列缺失)
    SELECT COUNT(*) INTO v_cnt FROM USER_SEQUENCES
     WHERE SEQUENCE_NAME = 'SEQ_LEAVE_M5_BASELINE';
    IF v_cnt = 0 THEN
        EXECUTE IMMEDIATE 'CREATE SEQUENCE SEQ_LEAVE_M5_BASELINE START WITH 1 INCREMENT BY 1';
        DBMS_OUTPUT.PUT_LINE('已补建序列 SEQ_LEAVE_M5_BASELINE');
    END IF;
    COMMIT;
END;
/

-- ----------------------------------------------------------------------------
-- 12.4 修正已误判的历史数据(仅测试库,按需执行)
--     2026-10-28 4521/4811 被判 SUCCESS 但 Kronos 当时拒绝,已在 10/29 修正为 FAILED;
--     10/29 与 11/3 的记录保持原样,便于复盘。
--     此段只做标记,不改状态(状态以 Kronos 实际为准)。
-- ----------------------------------------------------------------------------
UPDATE LEAVE_DAILY_DETAIL
   SET M5_VERIFY_RESULT = 'HIST:2026-10-28 误判SUCCESS(Kronos拒绝),已由10/29复查纠正'
 WHERE DETAIL_ID IN (4521, 4811)
   AND M5_VERIFY_RESULT IS NULL;
COMMIT;

-- ----------------------------------------------------------------------------
-- 12.5 验证
-- ----------------------------------------------------------------------------
SELECT COLUMN_NAME, DATA_TYPE, DATA_LENGTH
  FROM USER_TAB_COLUMNS
 WHERE TABLE_NAME = 'LEAVE_DAILY_DETAIL'
   AND COLUMN_NAME LIKE 'M5_%'
 ORDER BY COLUMN_ID;

SELECT DETAIL_ID, M5_VERIFY_RESULT FROM LEAVE_DAILY_DETAIL
 WHERE DETAIL_ID IN (4521, 4811);
