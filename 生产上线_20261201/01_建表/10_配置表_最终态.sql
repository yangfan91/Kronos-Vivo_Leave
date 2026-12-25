-- ============================================================================
-- 10_配置表_最终态.sql   （生产上线专用 · 一次性建最终结构）
-- 目标库：Kronos 所在 Oracle（11g+），schema TKCSOWNER
-- 口径来源：71.1 + 76.1_配置列回迁_增量DDL与数据迁移.sql（76 号为最终表结构，覆盖 71 号：三列回迁表B）
-- 说明：生产是空库，直接建最终结构。
--       ⛔ 不要在生产执行 01_DDL_配置表.sql → 69.1 → 71.1 这条“先建旧表再改”的迁移链。
-- 依赖：无
-- 执行：SQL 窗口整段 F8（本文件只含 DDL，可整段执行）
-- ============================================================================

-- ---------------------------------------------------------------------------
-- §0 执行前检查（只读）：下面两条都应返回 0 行，才继续
-- ---------------------------------------------------------------------------
SELECT table_name
  FROM user_tables
 WHERE table_name IN ('BPM_LEAVE_TYPE_MAP', 'BPM_PAYCODE_CFG',
                      'BPM_LEAVE_TYPE_MAP_STG', 'BPM_PAYCODE_CFG_STG',
                      'BPM_LEAVE_TYPE_MAP_BAK', 'BPM_PAYCODE_CFG_BAK',
                      'BPM_LEAVE_CFG_SYNC_LOG');

SELECT sequence_name
  FROM user_sequences
 WHERE sequence_name IN ('SEQ_BPM_LEAVE_TYPE_MAP', 'SEQ_BPM_PAYCODE_CFG',
                         'SEQ_BPM_LEAVE_CFG_SYNC_LOG');

-- ---------------------------------------------------------------------------
-- §1 表A：BPM 假种 → KRONOS_LEAVE_CODE（2 业务列 + 3 技术列）
--     业务键：BPM_LEAVE_NAME（唯一）
--     76号：PAYRULE/ENABLED/EFFECTIVE_DATE 已回迁表B，本表不再有这三列
-- ---------------------------------------------------------------------------
CREATE TABLE BPM_LEAVE_TYPE_MAP (
    MAP_ID             NUMBER(10)     NOT NULL,
    BPM_LEAVE_NAME     VARCHAR2(100)  NOT NULL,
    KRONOS_LEAVE_CODE  VARCHAR2(100)  NOT NULL,
    CREATED_TIME       DATE DEFAULT SYSDATE,
    UPDATED_TIME       DATE DEFAULT SYSDATE,
    CONSTRAINT PK_BPM_LEAVE_TYPE_MAP PRIMARY KEY (MAP_ID),
    CONSTRAINT UK_BPM_LEAVE_TYPE_MAP UNIQUE (BPM_LEAVE_NAME)
);
COMMENT ON TABLE  BPM_LEAVE_TYPE_MAP IS '表A(76号):BPM假种→KRONOS_LEAVE_CODE映射(2业务列);PAYRULE/ENABLED/EFFECTIVE_DATE 在表B';
COMMENT ON COLUMN BPM_LEAVE_TYPE_MAP.BPM_LEAVE_NAME IS 'BPM 假期名称,业务键,导入时 TRIM 后唯一';
COMMENT ON COLUMN BPM_LEAVE_TYPE_MAP.KRONOS_LEAVE_CODE IS '逻辑映射名(非真实付码);关联表B BPM_PAYCODE_CFG.KRONOS_LEAVE_CODE';

-- ---------------------------------------------------------------------------
-- §2 表B：KRONOS_LEAVE_CODE → 工作日/休息日/节假日真实付码 + 配置（14 业务列）
--     业务键：KRONOS_LEAVE_CODE（唯一）
--     76号(2026-12-17 同步实配口径)：PAYRULE/ENABLED/EFFECTIVE_DATE 回迁到本表；
--     TBL/C02 列序为 field#2=PAYRULE，field#3..5=WORKDAY/RESTDAY/HOLIDAY_PAYCODE，
--     field#12=ENABLED、field#13=EFFECTIVE_DATE、field#14=REMARK（WFC 按 Column Name 写入 STG，物理列序保持兼容）
-- ---------------------------------------------------------------------------
CREATE TABLE BPM_PAYCODE_CFG (
    CFG_ID             NUMBER(10)     NOT NULL,
    KRONOS_LEAVE_CODE  VARCHAR2(100)  NOT NULL,   -- TBL field 1
    WORKDAY_PAYCODE    VARCHAR2(100)  NOT NULL,   -- TBL field 3
    RESTDAY_PAYCODE    VARCHAR2(100),             -- TBL field 4
    HOLIDAY_PAYCODE    VARCHAR2(100),             -- TBL field 5
    PAYRULE            VARCHAR2(100),             -- TBL field 2
    MIN_HOURS          NUMBER(5,2),               -- field 6
    UNIT               NUMBER(5,2),               -- field 7
    MAX_HOURS          NUMBER(5,2),               -- field 8
    SKIP_HOLIDAY       CHAR(1) DEFAULT 'N',       -- field 9
    CHECK_SCHEDULE     CHAR(1) DEFAULT 'Y',       -- field 10
    DEFAULT_START      VARCHAR2(5) DEFAULT '08:00', -- field 11
    ENABLED            CHAR(1) DEFAULT 'Y',       -- field 12
    EFFECTIVE_DATE     DATE,                      -- field 13
    REMARK             VARCHAR2(500),             -- field 14
    CREATED_TIME       DATE DEFAULT SYSDATE,
    UPDATED_TIME       DATE DEFAULT SYSDATE,
    CONSTRAINT UK_BPM_PAYCODE_CFG_CODE UNIQUE (KRONOS_LEAVE_CODE)
);
COMMENT ON TABLE  BPM_PAYCODE_CFG IS '表B(76号):逻辑映射名→三套真实付码+时数规则+工资规则/启停/生效日(14业务列)';
COMMENT ON COLUMN BPM_PAYCODE_CFG.KRONOS_LEAVE_CODE IS '逻辑映射名,业务键;关联表A';
COMMENT ON COLUMN BPM_PAYCODE_CFG.WORKDAY_PAYCODE IS '工作日真实付码,非空';
COMMENT ON COLUMN BPM_PAYCODE_CFG.RESTDAY_PAYCODE IS '休息日真实付码(原WEEKDAY_PAYCODE);空=同工作日';
COMMENT ON COLUMN BPM_PAYCODE_CFG.HOLIDAY_PAYCODE IS '节假日真实付码(71号新增);空=回落RESTDAY_PAYCODE→WORKDAY_PAYCODE';
COMMENT ON COLUMN BPM_PAYCODE_CFG.UNIT IS '时数粒度(原HOURS_INCREMENT):0.5/4/8;注意不是HOUR/DAY单位';
COMMENT ON COLUMN BPM_PAYCODE_CFG.MAX_HOURS IS '日封顶时数(原MAX_HOURS_PER_DAY)';
COMMENT ON COLUMN BPM_PAYCODE_CFG.CHECK_SCHEDULE IS '是否按班次计算(Y/N);特殊假期配N走连续逐日';
COMMENT ON COLUMN BPM_PAYCODE_CFG.DEFAULT_START IS '无班次时的默认起点(HH24:MI)';
COMMENT ON COLUMN BPM_PAYCODE_CFG.PAYRULE IS '工资规则(76号回迁);空=回退员工视图 VP_EMPLOYEEV42.PAYRULENAME';
COMMENT ON COLUMN BPM_PAYCODE_CFG.ENABLED IS '按KRONOS_LEAVE_CODE整条启停(Y/N,空按Y);共用同逻辑名的BPM假种一起停';
COMMENT ON COLUMN BPM_PAYCODE_CFG.EFFECTIVE_DATE IS '生效日期(76号回迁);当前代码不用它过滤,仅留痕+同步时校验格式';

-- ---------------------------------------------------------------------------
-- §3 序列（表A/表B/日志）
-- ---------------------------------------------------------------------------
CREATE SEQUENCE SEQ_BPM_LEAVE_TYPE_MAP  START WITH 1 INCREMENT BY 1;
CREATE SEQUENCE SEQ_BPM_PAYCODE_CFG     START WITH 1 INCREMENT BY 1;
CREATE SEQUENCE SEQ_BPM_LEAVE_CFG_SYNC_LOG START WITH 1 INCREMENT BY 1;

-- ---------------------------------------------------------------------------
-- §4 两张 STG 中转表（列序 = TBL 的 field# 1..N，全 VARCHAR2，无约束）
--     C01/C02 两个 KNI Link 直接插这两张表
-- ---------------------------------------------------------------------------
CREATE TABLE BPM_LEAVE_TYPE_MAP_STG (
    BPM_LEAVE_NAME     VARCHAR2(100),   -- field 1
    KRONOS_LEAVE_CODE  VARCHAR2(100)    -- field 2
);
COMMENT ON TABLE BPM_LEAVE_TYPE_MAP_STG IS '表A TBL中转,2列全文本,列序=field#1..2(76号)';

CREATE TABLE BPM_PAYCODE_CFG_STG (
    KRONOS_LEAVE_CODE  VARCHAR2(100),   -- TBL field 1
    WORKDAY_PAYCODE    VARCHAR2(100),   -- TBL field 3
    RESTDAY_PAYCODE    VARCHAR2(100),   -- TBL field 4
    HOLIDAY_PAYCODE    VARCHAR2(100),   -- TBL field 5
    PAYRULE            VARCHAR2(100),   -- TBL field 2
    MIN_HOURS          VARCHAR2(20),    -- field 6
    UNIT               VARCHAR2(20),    -- field 7
    MAX_HOURS          VARCHAR2(20),    -- field 8
    SKIP_HOLIDAY       VARCHAR2(2),     -- field 9
    CHECK_SCHEDULE     VARCHAR2(2),     -- field 10
    DEFAULT_START      VARCHAR2(5),     -- field 11
    ENABLED            VARCHAR2(2),     -- field 12  Y/N
    EFFECTIVE_DATE     VARCHAR2(20),    -- field 13  YYYY-MM-DD 文本
    REMARK             VARCHAR2(500)    -- field 14
);
COMMENT ON TABLE BPM_PAYCODE_CFG_STG IS '表B TBL中转,14列全文本,列序=field#1..14(76号)';

-- ---------------------------------------------------------------------------
-- §5 同步前快照表（结构同正式表，由 pkg_leave_cfg_sync 每次同步前刷新）
--     🔴 列结构必须与正式表一致，不能用旧版结构，否则同步包 INSERT 报 ORA-00913
-- ---------------------------------------------------------------------------
CREATE TABLE BPM_LEAVE_TYPE_MAP_BAK AS SELECT * FROM BPM_LEAVE_TYPE_MAP WHERE 1=0;
CREATE TABLE BPM_PAYCODE_CFG_BAK    AS SELECT * FROM BPM_PAYCODE_CFG    WHERE 1=0;

-- ---------------------------------------------------------------------------
-- §6 配置同步日志（每次成功同步写一行）
-- ---------------------------------------------------------------------------
CREATE TABLE BPM_LEAVE_CFG_SYNC_LOG (
    SYNC_ID     NUMBER(12)   NOT NULL,
    SYNC_TIME   DATE         DEFAULT SYSDATE,
    SRC_ROWS_A  NUMBER(8),
    SRC_ROWS_B  NUMBER(8),
    INS_CNT_A   NUMBER(8),
    UPD_CNT_A   NUMBER(8),
    INS_CNT_B   NUMBER(8),
    UPD_CNT_B   NUMBER(8),
    DIS_CNT     NUMBER(8),
    SYNC_MODE   VARCHAR2(10),
    RESULT      VARCHAR2(10),
    ERR_MSG     VARCHAR2(500),
    CONSTRAINT PK_BPM_LEAVE_CFG_SYNC_LOG PRIMARY KEY (SYNC_ID)
);
COMMENT ON TABLE BPM_LEAVE_CFG_SYNC_LOG IS '双表配置TBL同步统计日志:每次成功同步写一行';

-- ---------------------------------------------------------------------------
-- §7 建后验收（只读）：表 7 张、序列 3 个
-- ---------------------------------------------------------------------------
SELECT table_name, num_rows
  FROM user_tables
 WHERE table_name IN ('BPM_LEAVE_TYPE_MAP', 'BPM_PAYCODE_CFG',
                      'BPM_LEAVE_TYPE_MAP_STG', 'BPM_PAYCODE_CFG_STG',
                      'BPM_LEAVE_TYPE_MAP_BAK', 'BPM_PAYCODE_CFG_BAK',
                      'BPM_LEAVE_CFG_SYNC_LOG')
 ORDER BY table_name;

SELECT table_name, column_id, column_name, data_type, data_length
  FROM user_tab_columns
 WHERE table_name IN ('BPM_LEAVE_TYPE_MAP_STG', 'BPM_PAYCODE_CFG_STG')
 ORDER BY table_name, column_id;
-- 判定：表A STG 2 列、表B STG 14 列，顺序与 §4 一致（= TBL 列序 = Link field#）

-- ===== 10 号结束。下一号：20_业务表.sql =====
