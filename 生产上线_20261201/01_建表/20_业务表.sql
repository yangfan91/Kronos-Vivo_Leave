-- ============================================================================
-- 02_DDL_业务表.sql
-- 重构后业务层:原始记录表 / 抽取临时表 / 逐日明细任务表 / 处理日志 / 单据状态
-- 对应需求:第2条(两层取数)、第3条(逐日明细)、第9条(状态与追踪)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 2.1 请假原始记录表:只记录,不做处理(需求2)
--     数据来源:BPM 推送或手工导入;支持同一单据多版本
-- ----------------------------------------------------------------------------
CREATE TABLE LEAVE_RAW_RECORD (
    RAW_ID          NUMBER(12)     NOT NULL,
    SOURCE_TYPE     VARCHAR2(20)   NOT NULL,              -- BPM_PUSH / MANUAL_IMPORT
    DOC_NO          VARCHAR2(64)   NOT NULL,              -- 来源单据编号(FBPMDOCSN / BUSINESS_CODE)
    DOC_VERSION     NUMBER(6)      DEFAULT 1 NOT NULL,    -- 单据版本
    OPERATION_TYPE  VARCHAR2(10),                         -- ADD / CANCEL / MODIFY
    EMPLOYEE_NO     VARCHAR2(32)   NOT NULL,              -- 员工工号
    LEAVE_TYPE_BPM  VARCHAR2(100),                        -- BPM 假期类型
    APPLY_START     DATE,                                 -- 申请时段起
    APPLY_END       DATE,                                 -- 申请时段止
    APPLY_DURATION  NUMBER(8,2),                          -- 申请时长
    DURATION_UNIT   VARCHAR2(10),                         -- 单位:HOUR / DAY
    LEAVE_START_SLOT VARCHAR2(2),                         -- BPM 原始起始上/下午槽位
    LEAVE_END_SLOT   VARCHAR2(2),                         -- BPM 原始截止上/下午槽位
    RAISE_TIME      DATE,                                 -- 单据发起时间
    APPROVE_TIME    DATE,                                 -- 最后审批日期时间(同日裁决依据,需求3.10)
    IMPORT_BATCH    VARCHAR2(64),                         -- 导入/抽取批次
    CREATED_TIME    DATE DEFAULT SYSDATE,
    CONSTRAINT PK_LEAVE_RAW_RECORD PRIMARY KEY (RAW_ID),
    CONSTRAINT UK_LEAVE_RAW_RECORD UNIQUE (DOC_NO, DOC_VERSION)
);
COMMENT ON TABLE  LEAVE_RAW_RECORD             IS '请假原始记录表:标准化原始数据,只记录不处理(需求2)';
COMMENT ON COLUMN LEAVE_RAW_RECORD.SOURCE_TYPE IS '数据来源:BPM_PUSH=BPM推送 / MANUAL_IMPORT=手工导入';
COMMENT ON COLUMN LEAVE_RAW_RECORD.DOC_VERSION IS '单据版本;修改单递增';
COMMENT ON COLUMN LEAVE_RAW_RECORD.APPROVE_TIME IS '最后审批日期;同一日同批次多操作时以此为准裁决(需求3.10)';
COMMENT ON COLUMN LEAVE_RAW_RECORD.LEAVE_START_SLOT IS 'BPM 原始起始上/下午槽位;日期型单解析依据';
COMMENT ON COLUMN LEAVE_RAW_RECORD.LEAVE_END_SLOT IS 'BPM 原始截止上/下午槽位;日期型单解析依据';

CREATE SEQUENCE SEQ_LEAVE_RAW_RECORD START WITH 1 INCREMENT BY 1;

-- ----------------------------------------------------------------------------
-- 2.2 抽取临时表:记录本次抽取数据,与原始记录表比较、增量获取(需求2.1)
--     由 pkg_leave_parse.sp_extract 按批次锁定后重建，不跨批次清表
-- ----------------------------------------------------------------------------
CREATE TABLE LEAVE_EXTRACT_TMP (
    TMP_ID          NUMBER(12)     NOT NULL,
    RAW_ID          NUMBER(12)     NOT NULL,
    DOC_NO          VARCHAR2(64)   NOT NULL,
    DOC_VERSION     NUMBER(6)      NOT NULL,
    OPERATION_TYPE  VARCHAR2(10),
    EMPLOYEE_NO     VARCHAR2(32)   NOT NULL,
    LEAVE_TYPE_BPM  VARCHAR2(100),
    APPLY_START     DATE,
    APPLY_END       DATE,
    APPLY_DURATION  NUMBER(8,2),
    DURATION_UNIT   VARCHAR2(10),
    LEAVE_START_SLOT VARCHAR2(2),
    LEAVE_END_SLOT   VARCHAR2(2),
    APPROVE_TIME    DATE,
    BATCH_ID        VARCHAR2(64)   NOT NULL,              -- 本次解析批次号
    CONSTRAINT PK_LEAVE_EXTRACT_TMP PRIMARY KEY (TMP_ID),
    CONSTRAINT UK_LEAVE_EXTRACT_BATCH_RAW UNIQUE (BATCH_ID, RAW_ID)
);
CREATE INDEX IDX_EXTRACT_TMP_EMP ON LEAVE_EXTRACT_TMP (EMPLOYEE_NO, APPLY_START);
COMMENT ON TABLE LEAVE_EXTRACT_TMP IS '抽取临时表:本次待解析数据(原始记录中尚未生成任务的增量,需求2.1)';
COMMENT ON COLUMN LEAVE_EXTRACT_TMP.LEAVE_START_SLOT IS '从原始记录透传的 BPM 原始起始槽位';
COMMENT ON COLUMN LEAVE_EXTRACT_TMP.LEAVE_END_SLOT IS '从原始记录透传的 BPM 原始截止槽位';

CREATE SEQUENCE SEQ_LEAVE_EXTRACT_TMP START WITH 1 INCREMENT BY 1;

-- ----------------------------------------------------------------------------
-- 2.3 逐日明细任务表(核心,需求3 处理结果)
--     解析拆分产物:一行 = 员工 × 日期 × 动作
-- ----------------------------------------------------------------------------
CREATE TABLE LEAVE_DAILY_DETAIL (
    DETAIL_ID         NUMBER(12)    NOT NULL,
    BATCH_ID          VARCHAR2(64)  NOT NULL,             -- 解析批次号
    DOC_NO            VARCHAR2(64)  NOT NULL,             -- 原单据关联
    DOC_VERSION       NUMBER(6)     NOT NULL,
    EMPLOYEE_NO       VARCHAR2(32)  NOT NULL,
    LEAVE_DATE        DATE          NOT NULL,             -- 请假日期(跨天拆成一行一天)
    TASK_TYPE         VARCHAR2(30)  NOT NULL,             -- WRITE_PAYCODE/CANCEL_PAYCODE/RESTORE_SHIFT/SHIFT_CUT
    ACTION_ORDER      NUMBER(3)     DEFAULT 1,            -- 执行顺序(修改单:取消=1 新增=2)
    KRONOS_PAYCODE    VARCHAR2(100),                      -- 计算出的工资代码
    -- 原始申请(保留核对,需求3.6)
    ORIG_START        DATE,
    ORIG_END          DATE,
    ORIG_DURATION     NUMBER(8,2),
    -- 实际写入 Kronos(保留核对,需求3.6)
    ACT_START         DATE,
    ACT_END           DATE,
    ACT_DURATION      NUMBER(8,2),
    CALC_BASIS        VARCHAR2(4000),                     -- 计算字段依据(工资规则/日期属性/排班/规则ID)
    REF_DETAIL_ID     NUMBER(12),                         -- 取消任务 → 关联的原成功写入明细(需求3.7)
    SHIFT_BEFORE      VARCHAR2(200),                      -- 调整前班次及关联信息(需求3.7/7.5)
    SHIFT_AFTER       VARCHAR2(200),                      -- 调整后班次
    EXCEPTION_FLAG    CHAR(1) DEFAULT 'N',                -- 异常标记(解析阶段)
    EXCEPTION_REASON  VARCHAR2(4000),                     -- 异常原因
    STATUS            VARCHAR2(20) DEFAULT 'PENDING',     -- 五态(需求9)
    RETRY_COUNT       NUMBER(3) DEFAULT 0,
    KRONOS_RECORD_ID  VARCHAR2(200),                      -- 成功写入的 Kronos 标识(需求6.4)
    CREATED_TIME      DATE DEFAULT SYSDATE,
    UPDATED_TIME      DATE DEFAULT SYSDATE,
    CONSTRAINT PK_LEAVE_DAILY_DETAIL PRIMARY KEY (DETAIL_ID),
    CONSTRAINT FK_DETAIL_REF FOREIGN KEY (REF_DETAIL_ID)
        REFERENCES LEAVE_DAILY_DETAIL (DETAIL_ID)
);
CREATE INDEX IDX_DETAIL_STATUS ON LEAVE_DAILY_DETAIL (STATUS, TASK_TYPE);
CREATE INDEX IDX_DETAIL_DOC    ON LEAVE_DAILY_DETAIL (DOC_NO, DOC_VERSION);
CREATE INDEX IDX_DETAIL_EMP_DT ON LEAVE_DAILY_DETAIL (EMPLOYEE_NO, LEAVE_DATE);
CREATE INDEX IDX_DETAIL_BATCH_TASK_STAT ON LEAVE_DAILY_DETAIL (BATCH_ID, TASK_TYPE, STATUS);
CREATE INDEX IDX_DETAIL_REF_ID ON LEAVE_DAILY_DETAIL (REF_DETAIL_ID);
COMMENT ON TABLE  LEAVE_DAILY_DETAIL            IS '逐日明细任务表:解析拆分产物,每行=员工×日期×动作(需求3)';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.STATUS     IS '五态:PENDING/PROCESSING/SUCCESS/FAILED/RETRY(需求9)';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.REF_DETAIL_ID IS '取消任务关联的原成功写入明细(需求3.7)';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.CALC_BASIS IS '计算依据:工资规则/日期属性/排班数据/规则ID(需求3.3/3.4)';

CREATE SEQUENCE SEQ_LEAVE_DAILY_DETAIL START WITH 1 INCREMENT BY 1;

-- ----------------------------------------------------------------------------
-- 2.4 处理记录表:按明细、按步骤独立记录(需求9)
-- ----------------------------------------------------------------------------
CREATE TABLE LEAVE_PROCESS_LOG (
    LOG_ID            NUMBER(14)    NOT NULL,
    DETAIL_ID         NUMBER(12)    NOT NULL,
    STEP_CODE         VARCHAR2(30)  NOT NULL,             -- M3_CANCEL_PAYCODE / M4_RESTORE_SHIFT / M5_WRITE / M6_CUT / M7_COMP
    STATUS            VARCHAR2(20)  NOT NULL,             -- 五态
    BATCH_ID          VARCHAR2(64),
    EXEC_TIME         DATE DEFAULT SYSDATE,               -- 执行时间
    RETRY_COUNT       NUMBER(3) DEFAULT 0,
    ERROR_MESSAGE     VARCHAR2(4000),                     -- 错误信息
    KRONOS_RECORD_ID  VARCHAR2(200),                      -- Kronos 记录标识
    API_RESPONSE      VARCHAR2(4000),                     -- API 返回结果
    CONSTRAINT PK_LEAVE_PROCESS_LOG PRIMARY KEY (LOG_ID),
    CONSTRAINT FK_LOG_DETAIL FOREIGN KEY (DETAIL_ID)
        REFERENCES LEAVE_DAILY_DETAIL (DETAIL_ID)
);
CREATE INDEX IDX_LOG_DETAIL ON LEAVE_PROCESS_LOG (DETAIL_ID, STEP_CODE, EXEC_TIME);
COMMENT ON TABLE LEAVE_PROCESS_LOG IS '处理记录表:批次/执行时间/重试次数/错误信息/API结果(需求9)';

CREATE SEQUENCE SEQ_LEAVE_PROCESS_LOG START WITH 1 INCREMENT BY 1;

-- ----------------------------------------------------------------------------
-- 2.5 单据状态表:单据级聚合;全部明细成功才标记完成(需求7处理结果)
-- ----------------------------------------------------------------------------
CREATE TABLE LEAVE_DOC_STATUS (
    DOC_NO        VARCHAR2(64)  NOT NULL,
    DOC_VERSION   NUMBER(6)     NOT NULL,
    EMPLOYEE_NO   VARCHAR2(32),
    TOTAL_CNT     NUMBER(6) DEFAULT 0,                    -- 明细任务总数
    SUCCESS_CNT   NUMBER(6) DEFAULT 0,                    -- 成功数
    DOC_STATUS    VARCHAR2(20) DEFAULT 'PROCESSING',      -- PROCESSING / COMPLETED / PARTIAL / MANUAL
    CREATED_TIME  DATE DEFAULT SYSDATE,
    UPDATED_TIME  DATE DEFAULT SYSDATE,
    CONSTRAINT PK_LEAVE_DOC_STATUS PRIMARY KEY (DOC_NO, DOC_VERSION)
);
COMMENT ON TABLE LEAVE_DOC_STATUS IS '单据状态表:相关工资代码和班次任务全部成功才标记 COMPLETED(需求7)';
