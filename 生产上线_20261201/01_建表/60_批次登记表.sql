-- ============================================================================
-- 38.1_DDL_LEAVE_BATCH.sql
-- 用途:M0 批次登记表 —— 解决「谁生成批次号」的缺口
-- 背景:pkg_leave_parse 的五个入口只消费 p_batch_id,从不生成(见 38 号 §1);
--       当前测试库能跑是因为 31.2 手工 INSERT 了 JTM3M4R1。
--       配了调度却没有建批入口 → 取数恒 0 行、不报错、静默空转。
-- 依赖:无
-- 幂等:重复执行会报 ORA-00955(name is already used)。执行前先跑下面的存在性检查。
-- 影响:Kronos 无任何影响(纯新建表)
-- ⚠ 2026-11-12 建表前修正:BATCH_ID 由 VARCHAR2(32) 对齐为 VARCHAR2(64),
--   与 02_DDL_业务表.sql 的 LEAVE_DAILY_DETAIL.BATCH_ID / LEAVE_EXTRACT_TMP.BATCH_ID
--   / LEAVE_PROCESS_LOG.BATCH_ID 保持一致(38.3 的局部变量同步放宽)。
--   生成的批次号只有十几位,本次不修也能跑;但表还没建,现在改零成本。
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 0. 执行前检查:表是否已存在(有输出就别往下执行)
--    ⚠ 2026-11-12 修正:原写法 `SELECT table_name, TO_CHAR(created,...) FROM user_tables`
--      报 ORA-00904: "CREATED": invalid identifier —— **USER_TABLES 没有 CREATED 列**,
--      创建时间在 USER_OBJECTS.CREATED。存在性检查根本不需要创建时间,直接去掉。
--      想看时间改用下面第二段(USER_OBJECTS,顺带能看 STATUS)。
-- ---------------------------------------------------------------------------
SELECT table_name
  FROM user_tables
 WHERE table_name = 'LEAVE_BATCH';

-- 可选:连创建时间/状态一起看(注意这里查的是 USER_OBJECTS,不是 USER_TABLES)
SELECT object_name AS table_name, object_type, status,
       TO_CHAR(created, 'YYYY-MM-DD HH24:MI') AS 创建时间
  FROM user_objects
 WHERE object_type = 'TABLE'
   AND object_name = 'LEAVE_BATCH';

-- ---------------------------------------------------------------------------
-- 1. 建表
-- ---------------------------------------------------------------------------
CREATE TABLE LEAVE_BATCH (
    BATCH_ID      VARCHAR2(64)  NOT NULL,                      -- B+YYYYMMDD+R|T+序号(序号不补零);与业务表 BATCH_ID 同宽
    BATCH_TYPE    CHAR(1)       DEFAULT 'R'    NOT NULL,       -- R=真实  T=测试
    BATCH_DATE    DATE          DEFAULT TRUNC(SYSDATE) NOT NULL,
    SEQ_NO        NUMBER(6)     NOT NULL,                      -- 当天同类型序号,1 起递增
    BATCH_STATUS  VARCHAR2(16)  DEFAULT 'RUNNING' NOT NULL,    -- RUNNING/DONE/FAILED/CANCELLED
    STAGE_CODE    VARCHAR2(24),                                -- 最后进入的阶段(S02..S21),排错用
    DETAIL_CNT    NUMBER(8)     DEFAULT 0,                     -- 本批明细条数(S05 解析后回写)
    TRIGGER_SRC   VARCHAR2(64),                                -- KNI / MANUAL / RETRY
    CREATED_TIME  DATE          DEFAULT SYSDATE NOT NULL,
    FINISH_TIME   DATE,
    REMARK        VARCHAR2(500),                               -- 失败原因 / 跳过原因
    CONSTRAINT PK_LEAVE_BATCH      PRIMARY KEY (BATCH_ID),
    CONSTRAINT CK_LEAVE_BATCH_TYPE CHECK (BATCH_TYPE   IN ('R','T')),
    CONSTRAINT CK_LEAVE_BATCH_STAT CHECK (BATCH_STATUS IN ('RUNNING','DONE','FAILED','CANCELLED'))
);

CREATE INDEX IX_LEAVE_BATCH_SEQ  ON LEAVE_BATCH (BATCH_DATE, BATCH_TYPE, SEQ_NO);
CREATE INDEX IX_LEAVE_BATCH_STAT ON LEAVE_BATCH (BATCH_STATUS, CREATED_TIME);
CREATE UNIQUE INDEX UX_LEAVE_BATCH_ONE_RUN ON LEAVE_BATCH (CASE WHEN BATCH_STATUS = 'RUNNING' THEN 1 END);

COMMENT ON TABLE  LEAVE_BATCH                IS 'M0 批次登记:每轮调度建一批,供各环节取当前批次';
COMMENT ON COLUMN LEAVE_BATCH.BATCH_ID       IS '批次号 = B+YYYYMMDD+类型+序号,如 B20261111R1;序号当天递增且不补零';
COMMENT ON COLUMN LEAVE_BATCH.BATCH_TYPE     IS 'R=真实数据 T=测试数据(沿用历史命名 B20261029T3)';
COMMENT ON COLUMN LEAVE_BATCH.SEQ_NO         IS '当天同类型序号;取最大值的唯一可靠来源(禁止从 BATCH_ID 字符串解析,否则 R10<R2)';
COMMENT ON COLUMN LEAVE_BATCH.BATCH_STATUS   IS 'RUNNING/DONE/FAILED/CANCELLED;同一时刻只允许 1 个 RUNNING(串行门)';
COMMENT ON COLUMN LEAVE_BATCH.STAGE_CODE     IS 'S02..S21 中最后完成的阶段码';
COMMENT ON COLUMN LEAVE_BATCH.DETAIL_CNT     IS '本批明细条数,由 S05 解析后回写';
COMMENT ON COLUMN LEAVE_BATCH.TRIGGER_SRC    IS '触发来源:KNI=调度 MANUAL=手工执行 RETRY=补跑';
COMMENT ON COLUMN LEAVE_BATCH.REMARK         IS '失败/跳过原因,由 f_run 在异常时写入';

-- ---------------------------------------------------------------------------
-- 2. 执行后验证:表结构与约束
-- ---------------------------------------------------------------------------
SELECT c.column_name, c.data_type, c.data_length, c.nullable, c.data_default
  FROM user_tab_columns c
 WHERE c.table_name = 'LEAVE_BATCH'
 ORDER BY c.column_id;

SELECT constraint_name, constraint_type, search_condition
  FROM user_constraints
 WHERE table_name = 'LEAVE_BATCH'
 ORDER BY constraint_type, constraint_name;

-- ---------------------------------------------------------------------------
-- 3. 巡检:卡住的 RUNNING(本表最重要的一条运维 SQL)
--    "停不下来的 RUNNING" 会让调度永久跳过后续所有轮次,而 KNI 每轮都显示成功。
-- ---------------------------------------------------------------------------
SELECT BATCH_ID, STAGE_CODE,
       TO_CHAR(CREATED_TIME,'MM-DD HH24:MI')                AS 建批时间,
       ROUND((SYSDATE - CREATED_TIME) * 24 * 60)            AS 已运行分钟
  FROM LEAVE_BATCH
 WHERE BATCH_STATUS = 'RUNNING'
   AND CREATED_TIME < SYSDATE - 360/1440         -- ✅ 18:06 定案 360 分钟(6h):实测单轮 04:29→07:04 = 2.57722h
 ORDER BY CREATED_TIME;

-- 人工处置(确认该轮确实死了之后):
-- UPDATE LEAVE_BATCH
--    SET BATCH_STATUS = 'FAILED', FINISH_TIME = SYSDATE,
--        REMARK = '人工置失败:' || REMARK
--  WHERE BATCH_ID = '&待处理的批次';
-- COMMIT;
