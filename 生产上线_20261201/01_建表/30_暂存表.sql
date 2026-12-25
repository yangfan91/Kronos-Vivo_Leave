-- ============================================================================
-- 09_DDL_暂存表.sql
-- Connect 抽取落地暂存表 BPM_LEAVE_STG(Kronos Connect Link LoadBPMToSTG.KNX
-- 直接插入)+ LEAVE_RAW_RECORD.MAP_DOC_NO 列
-- 对应需求:需求2(请假单获取,取数维持 Kronos Connect 现状)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 9.1 Connect 落地暂存表:truncate-装载,无任何约束(主键/外键/非空/唯一),
--     Connect 直接插入;STG_ID 由触发器自增(Connect 不写入该列);
--     IMPORT_BATCH 暂由库内过程填写(Connect 不写入,允许为空);
--     CREATED_TIME 由列默认值 SYSDATE 填充
-- ----------------------------------------------------------------------------
CREATE TABLE BPM_LEAVE_STG (
    STG_ID             NUMBER(12),               -- 自增(触发器),Connect 不写入
    FBPMDOCSN          VARCHAR2(64),             -- BPM 单据编号
    MAPBPMDOCSN        VARCHAR2(64),             -- 映射单据编号(修改/取消单关联原单)
    APPLYER_NUMBER     VARCHAR2(32),             -- 申请人(员工工号)
    RAISER_NUMBER      VARCHAR2(32),             -- 起草人
    LEAVE_TYPE_BPM     VARCHAR2(100),            -- BPM 假期类型(原始值,未映射)
    START_TIME         VARCHAR2(50),             -- 申请时段起(BPM 原始格式 'yyyy/mm/dd[ hh24:mi:ss]')
    END_TIME           VARCHAR2(50),             -- 申请时段止(同上)
    DURATION           NUMBER(8,2),              -- 申请时长
    DURATION_UNIT      VARCHAR2(10),             -- 单位 HOUR/DAY
    PUSHNODE           VARCHAR2(2),              -- 推送节点(1=新增 2/3=修改)
    ISVALID            VARCHAR2(2),              -- 有效标志(Y/N,N=取消)
    LEAVESTARTTIMESLOT VARCHAR2(2),              -- 申请起始时段(BPM 原始值)
    LEAVEENDTIMESLOT   VARCHAR2(2),              -- 申请截止时段(BPM 原始值)
    APPROVE_TIME       VARCHAR2(50),             -- 回执创建时间(原串保留,标准化交给库内 fn_to_dt)
    IMPORT_BATCH       VARCHAR2(64),             -- 入库批次(sp_stage_to_raw 填写,Connect 不写入)
    CREATED_TIME       DATE DEFAULT SYSDATE      -- 落地时间(列默认值)
);
CREATE INDEX IDX_BPM_LEAVE_STG_DOC ON BPM_LEAVE_STG (FBPMDOCSN);

COMMENT ON TABLE  BPM_LEAVE_STG              IS 'Connect 抽取落地暂存表:truncate-装载,无约束,Connect 直接插入(需求2)';
COMMENT ON COLUMN BPM_LEAVE_STG.STG_ID       IS '自增主键(触发器 SEQ_BPM_LEAVE_STG),Connect 不写入';
COMMENT ON COLUMN BPM_LEAVE_STG.APPROVE_TIME IS '最后审批时间(BPM SyncCreateDate 原串),同日裁决依据(需求3.10)';

CREATE SEQUENCE SEQ_BPM_LEAVE_STG START WITH 1 INCREMENT BY 1;

-- STG_ID 自增触发器(Connect INSERT 不提供该列时自动填充)
CREATE OR REPLACE TRIGGER TRG_BPM_LEAVE_STG_BI
BEFORE INSERT ON BPM_LEAVE_STG
FOR EACH ROW
BEGIN
    IF :NEW.STG_ID IS NULL THEN
        SELECT SEQ_BPM_LEAVE_STG.NEXTVAL INTO :NEW.STG_ID FROM DUAL;
    END IF;
END;
/

-- 逐行标准化失败留痕独立保存，避免下一次 Connect TRUNCATE 丢失错误上下文。
CREATE TABLE LEAVE_STAGE_ERROR_LOG (
    ERROR_ID       NUMBER(12)     NOT NULL,
    BATCH_ID       VARCHAR2(64)   NOT NULL,
    STG_ROWID      VARCHAR2(18),
    BPM_DOC_NO     VARCHAR2(64),
    EMPLOYEE_NO    VARCHAR2(32),
    LEAVE_TYPE_BPM VARCHAR2(100),
    ERROR_MESSAGE  VARCHAR2(4000) NOT NULL,
    CREATED_TIME   DATE DEFAULT SYSDATE NOT NULL,
    CONSTRAINT PK_LEAVE_STAGE_ERROR_LOG PRIMARY KEY (ERROR_ID)
);
CREATE SEQUENCE SEQ_LEAVE_STAGE_ERROR_LOG START WITH 1 INCREMENT BY 1;
CREATE INDEX IDX_STAGE_ERROR_BATCH ON LEAVE_STAGE_ERROR_LOG (BATCH_ID, CREATED_TIME);
COMMENT ON TABLE LEAVE_STAGE_ERROR_LOG IS 'BPM暂存行标准化失败留痕，供人工修复和重放';

-- ----------------------------------------------------------------------------
-- 9.2 原始记录表扩展:修改/取消单关联原单据编号(BPM MAPBPMDOCSN)
--     跨版本关联语义待 BPM 数据实证确认
-- ----------------------------------------------------------------------------
ALTER TABLE LEAVE_RAW_RECORD ADD (MAP_DOC_NO VARCHAR2(64));
CREATE INDEX IDX_RAW_MAP_DOC ON LEAVE_RAW_RECORD (MAP_DOC_NO);
COMMENT ON COLUMN LEAVE_RAW_RECORD.MAP_DOC_NO IS '修改/取消单关联原单据编号(BPM MAPBPMDOCSN);跨版本关联语义待 BPM 数据实证确认';

-- ----------------------------------------------------------------------------
-- 9.3 手工批量导入暂存表 LEAVE_IMPORT_STG(生产必建)
--     通道:Excel/CSV 模板(63_请假单批量导入模板.xlsx)→ 本表 → pkg_leave_parse.sp_import_raw_batch
--     全部日期/数字列为 VARCHAR2:外部导入的字符串由包体 fn_to_dt 显式转换,
--     用 DATE 列会被隐式转换改写(实测 2026/12/01 08:30 被写成 2169/10/12)。
--     已含 BPM 上/下午槽位列,不必再执行 10_DDL_请假日时段修正.sql。
-- ----------------------------------------------------------------------------
CREATE TABLE LEAVE_IMPORT_STG (
    STG_ID           NUMBER(12)   NOT NULL,
    STG_BATCH        VARCHAR2(64),
    PROCESSED_FLAG   CHAR(1)      DEFAULT 'N',
    PROCESSED_TIME   DATE,
    ERROR_MESSAGE    VARCHAR2(4000),
    DOC_NO           VARCHAR2(120),
    OPERATION_TYPE   VARCHAR2(10),
    EMPLOYEE_NO      VARCHAR2(64),
    LEAVE_TYPE_BPM   VARCHAR2(120),
    APPLY_START      VARCHAR2(30),
    APPLY_END        VARCHAR2(30),
    APPLY_DURATION   VARCHAR2(30),
    DURATION_UNIT    VARCHAR2(10) DEFAULT 'HOUR',
    APPROVE_TIME     VARCHAR2(30),
    LEAVE_START_SLOT VARCHAR2(2),
    LEAVE_END_SLOT   VARCHAR2(2),
    CONSTRAINT PK_LEAVE_IMPORT_STG PRIMARY KEY (STG_ID)
);
CREATE SEQUENCE SEQ_LEAVE_IMPORT_STG START WITH 1 INCREMENT BY 1;
CREATE OR REPLACE TRIGGER TRG_LEAVE_IMPORT_STG
BEFORE INSERT ON LEAVE_IMPORT_STG FOR EACH ROW
WHEN (NEW.STG_ID IS NULL)
BEGIN
  :NEW.STG_ID := SEQ_LEAVE_IMPORT_STG.NEXTVAL;
END;
/
COMMENT ON TABLE LEAVE_IMPORT_STG IS '手工批量导入暂存表:导入模板→本表→sp_import_raw_batch→LEAVE_RAW_RECORD';

-- ----------------------------------------------------------------------------
-- 9.4 建后验收(只读)
-- ----------------------------------------------------------------------------
SELECT table_name, column_id, column_name, data_type
  FROM user_tab_columns
 WHERE table_name IN ('BPM_LEAVE_STG', 'LEAVE_IMPORT_STG')
 ORDER BY table_name, column_id;
-- 判定：BPM_LEAVE_STG 17 列（含 STG_ID/CREATED_TIME）、LEAVE_IMPORT_STG 16 列
