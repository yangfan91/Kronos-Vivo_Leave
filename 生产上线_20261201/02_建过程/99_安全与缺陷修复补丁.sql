-- ============================================================================
-- Kronos-Vivo_Leave 生产上线前安全与缺陷修复补丁
-- 生成日期: 2026-12-17
-- 适用版本: 生产上线_20261201 (Oracle 11g+, Schema: TKCSOWNER)
-- 执行方式:
--   1) PL/SQL Developer 中请按分段逐个选中执行(F8), 或在 SQL*Plus 中直接 @本脚本执行。
--   2) 包含: DDL/索引加固 + 6 个包修复(严格按依赖顺序) + 全对象 VALID 自检。
--   3) 配套手工配置修复(不在 SQL 范围内):
--      a. 清理 VIVO_Leave_IF3_CancelWrite.KNI / VIVO_Leave_S09C_M4_ClearCutDay.KNX 中硬编码的 SuperUser 账号与密码;
--      b. 修正 VIVO_Leave_S01_LoadBPMToSTG.KNX 中的硬编码日期 2026/10/21 为 trunc(sysdate - 5);
--      c. 统一 BPM_PAYCODE_CFG.TBL 列序(去 BOM)与 C02 字段映射, 并在 C02 中禁用 :load;
--      d. 在 VIVO_Leave_S18_M6_HideShift.KNX 的 RUNNING 批子查询补齐 ORDER BY CREATED_TIME DESC, SEQ_NO DESC。
-- ============================================================================

-- ============================================================================
-- [PART 1/8] DDL 与索引加固 (幂等可执行)
--   1. UX_LEAVE_BATCH_ONE_RUN: 数据库级强制单 RUNNING 批串行门
--   2. IDX_DETAIL_BATCH_TASK_STAT: 覆盖 S05~S21 按批次+任务类型+状态查询
--   3. IDX_DETAIL_REF_ID: 覆盖外键 REF_DETAIL_ID 及取消/重算关联查询
-- ============================================================================
DECLARE
  v_cnt NUMBER;
BEGIN
  -- 1. 函数唯一索引: 同一时刻最多允许 1 条 BATCH_STATUS='RUNNING'
  SELECT COUNT(*) INTO v_cnt
    FROM user_indexes
   WHERE index_name = 'UX_LEAVE_BATCH_ONE_RUN';
  IF v_cnt = 0 THEN
    EXECUTE IMMEDIATE
      'CREATE UNIQUE INDEX UX_LEAVE_BATCH_ONE_RUN ' ||
      'ON LEAVE_BATCH (CASE WHEN BATCH_STATUS = ''RUNNING'' THEN 1 END)';
  END IF;

  -- 2. LEAVE_DAILY_DETAIL 批次复合索引
  SELECT COUNT(*) INTO v_cnt
    FROM user_indexes
   WHERE index_name = 'IDX_DETAIL_BATCH_TASK_STAT';
  IF v_cnt = 0 THEN
    EXECUTE IMMEDIATE
      'CREATE INDEX IDX_DETAIL_BATCH_TASK_STAT ' ||
      'ON LEAVE_DAILY_DETAIL (BATCH_ID, TASK_TYPE, STATUS)';
  END IF;

  -- 3. LEAVE_DAILY_DETAIL 外键 REF_DETAIL_ID 索引
  SELECT COUNT(*) INTO v_cnt
    FROM user_indexes
   WHERE index_name = 'IDX_DETAIL_REF_ID';
  IF v_cnt = 0 THEN
    EXECUTE IMMEDIATE
      'CREATE INDEX IDX_DETAIL_REF_ID ' ||
      'ON LEAVE_DAILY_DETAIL (REF_DETAIL_ID)';
  END IF;
END;
/

-- ============================================================================
-- [PART 2/8] PKG_LEAVE_PARSE 包头 + 包体
-- ============================================================================

-- ============================================================================
-- 04_PKG_M1M2_取数与解析拆分.pck
-- 包名:pkg_leave_parse —— M1(BPM 推送取数入库) / M2(抽取 + 解析拆分引擎)
-- 对应需求:需求2(请假单获取)、需求3(请假单解析,核心拆分逻辑)
-- 【架构说明】取数维持 Kronos Connect 现状(不建 dblink):
--   sp_load_raw 已废弃(保留仅供参考),改由 Connect 方案——
--   LoadBPMToSTG.KNX 落地 BPM_LEAVE_STG(见 09_DDL_暂存表.sql),
--   再由 sp_stage_to_raw 标准化入库 LEAVE_RAW_RECORD。
-- 编译前提:
--   1) 先编译 01_DDL_配置表.sql 中的 PKG_LEAVE_CONST;
--   2) 先创建 02_DDL_业务表.sql 中的业务表与序列;
--   3) 执行 09_DDL_暂存表.sql(BPM_LEAVE_STG + LEAVE_RAW_RECORD.MAP_DOC_NO);
--   4) 本包被 05 / 06 包调用(refresh_doc_status),须最先编译。
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 包头
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PACKAGE pkg_leave_parse IS

  -- --------------------------------------------------------------------------
  -- 过程:sp_load_raw
  -- 【已废弃,保留仅供参考】取数改由 Connect 方案:LoadBPMToSTG.KNX 落地
  -- BPM_LEAVE_STG,由 sp_stage_to_raw 入库;本过程(dblink 动态 SQL)不再使用。
  -- 用途(历史):M1,从 BPM 库(dblink @G_DBLINK,包体常量,默认 BPM_DB)抽取已审批未同步的请假单入库 LEAVE_RAW_RECORD
  -- 需求:需求2(BPM 推送入库)、需求3.1(新增/取消/修改识别)
  -- 入参:p_batch_id  本次抽取批次号(VARCHAR2)
  -- 出参:无(结果写入 LEAVE_RAW_RECORD,行数经 DBMS_OUTPUT 输出)
  -- 说明:幂等,可重复执行——仅插入 (DOC_NO, DOC_VERSION) 尚不存在的组合;
  --       DOC_VERSION = 同单据号内按回执 SyncCreateDate 排序的 ROW_NUMBER;
  --       BPM 侧查询为动态 SQL(包体编译不依赖 dblink),未创建 dblink 时
  --       运行报错并提示建链语句;详见包体 G_DBLINK 常量注释。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_load_raw(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_stage_to_raw
  -- 用途:M1(Connect 方案),把 Connect 落地到 BPM_LEAVE_STG 的 BPM 推送数据
  --       标准化入库 LEAVE_RAW_RECORD(替代已废弃的 sp_load_raw)
  -- 需求:需求2(BPM 推送入库)、需求3.1(新增/取消/修改识别)
  -- 入参:p_batch_id  本次入库批次号(写入 LEAVE_RAW_RECORD.IMPORT_BATCH)
  -- 出参:无(DBMS_OUTPUT 输出扫描/插入/跳过统计)
  -- 说明:幂等——按 (FBPMDOCSN, OPERATION_TYPE, APPROVE_TIME) 三键判重;
  --       取消/修改单复用原单号(实证),靠 ISVALID/PUSHNODE 区分操作类型,
  --       DOC_VERSION = 同单号现有 MAX+1(取消/修改=v2+),使取消派生能命中上一版 SUCCESS 明细;
  --       START_TIME/END_TIME/APPROVE_TIME 为多格式字符串,经私有函数 fn_to_dt
  --       在 PL/SQL 赋值中标准化(禁止在 SQL 中调用,PLS-00231);
  --       MAPBPMDOCSN 写入 MAP_DOC_NO(2026-11-19 实证=原单号本身,取消派生实际按同单号版本链关联);
  --       LEAVESTARTTIMESLOT/LEAVEENDTIMESLOT 原值写入 LEAVE_START_SLOT/END_SLOT,
  --       供日期型单按班次推导时段;已入库的旧单不会自动回填这两个字段;
  --       完成后清空 BPM_LEAVE_STG(Connect 接口开头已 truncate,双保险)。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_stage_to_raw(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_import_raw
  -- 用途:手工导入通道,单行导入原始记录(需求2.2 支持导入原始记录表)
  -- 需求:需求2.2
  -- 入参:p_doc_no          单据编号;        p_operation_type  ADD/CANCEL/MODIFY;
  --      p_employee_no     员工工号;        p_leave_type_bpm  BPM 假期类型;
  --      p_apply_start     申请时段起;      p_apply_end       申请时段止;
  --      p_apply_duration  申请时长;        p_duration_unit   HOUR/DAY;
  --      p_approve_time    最后审批时间(同日裁决依据,需求3.10)
  --      p_leave_start_slot / p_leave_end_slot  BPM 原始上/下午槽位,可空;
  --      起止均为零点的日期型单必须提供槽位,真实小时单不需要槽位。
  -- 出参:无;DOC_VERSION 自动取该单据现有最大版本 + 1
  -- 异常:OPERATION_TYPE 非法 / 时段起>止 时抛应用错误 -20001/-20002
  -- --------------------------------------------------------------------------
  PROCEDURE sp_import_raw(p_doc_no          IN VARCHAR2,
                          p_operation_type  IN VARCHAR2,
                          p_employee_no     IN VARCHAR2,
                          p_leave_type_bpm  IN VARCHAR2,
                          p_apply_start     IN DATE,
                          p_apply_end       IN DATE,
                          p_apply_duration  IN NUMBER,
                          p_duration_unit   IN VARCHAR2,
                          p_approve_time    IN DATE,
                          p_leave_start_slot IN VARCHAR2 DEFAULT NULL,
                          p_leave_end_slot   IN VARCHAR2 DEFAULT NULL);

  -- --------------------------------------------------------------------------
  -- 过程:sp_import_raw_batch
  -- 用途:批量导入重载版,游标逐行调 sp_import_raw 并逐行提交(需求2.2)
  -- 需求:需求2.2
  -- 入参:p_batch_id  staging 批次号(可为空)
  --       为空 = 消费 LEAVE_IMPORT_STG 中全部 PROCESSED_FLAG='N' 的行
  --              (导入模板已不再携带 STG_BATCH 列,常规调用即传空/不传)
  --       非空 = 仅处理该批次的行(兼容手工插表造数、分批消费)
  -- 出参:无
  -- 说明:数据来自 staging 表 LEAVE_IMPORT_STG(不在本次 DDL 范围,启用前请创建,
  --       建表语句见包体注释)。用动态 SQL 访问,该表不存在不影响本包编译。
  --       待处理行为 0 时抛 -20003,不再静默返回(2026-11-26 补)。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_import_raw_batch(p_batch_id IN VARCHAR2 DEFAULT NULL);

  -- --------------------------------------------------------------------------
  -- 过程:sp_extract
  -- 用途:M2 前置,重建抽取临时表(需求2.1 增量获取)
  -- 需求:需求2.1
  -- 入参:p_batch_id  本次解析批次号(写入 LEAVE_EXTRACT_TMP.BATCH_ID)
  -- 出参:无
  -- 说明:TRUNCATE LEAVE_EXTRACT_TMP 后,插入"在处理表 LEAVE_DAILY_DETAIL 中
  --       不存在同 DOC_NO + DOC_VERSION 记录"的原始记录。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_extract(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:sp_parse
  -- 用途:M2 核心引擎:单据识别、修改单拆分、按天拆分、每日计算、异常标记、
  --       同日裁决,产出 LEAVE_DAILY_DETAIL 逐日明细任务(全部初始 PENDING)
  -- 需求:需求3.1~3.11
  -- 入参:p_batch_id  解析批次号(处理 LEAVE_EXTRACT_TMP 中该批次的行)
  -- 出参:无
  -- 说明:完成后刷新 LEAVE_DOC_STATUS 并删除本批次临时表行。
  --       起止均为零点的日期型单按原始槽位+班次/固定休息段计算首/中/末日;
  --       槽位0/空值、缺排班或休息段不明确时只生成不可执行异常明细,不用默认时刻;
  --       带真实时分秒的小时单仍沿用申请开始时刻,不按日期型单处理。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_parse(p_batch_id IN VARCHAR2);

  -- --------------------------------------------------------------------------
  -- 过程:refresh_doc_status
  -- 用途:按明细汇总刷新单据状态表(供本包及 05/06 包调用)
  -- 需求:需求7(相关工资代码和班次任务全部成功,单据才可标记 COMPLETED)、需求9
  -- 入参/出参:无
  -- 说明:全部明细 SUCCESS → COMPLETED;部分成功 → PARTIAL;否则 PROCESSING。
  --       明细级异常行(EXCEPTION_FLAG='Y')永远不会 SUCCESS,单据因此不会误完成。
  -- --------------------------------------------------------------------------
  -- 2026-12-17 修复: 增加可选入参 p_batch_id(默认 NULL 兼容旧调用), 传批次时仅增量刷新本批单据
  PROCEDURE refresh_doc_status(p_batch_id IN VARCHAR2 DEFAULT NULL);

END pkg_leave_parse;
/


-- ----------------------------------------------------------------------------
-- 包体
-- 【架构说明】sp_load_raw 已废弃(取数改由 Connect + sp_stage_to_raw,保留仅
-- 供参考);当前取数链路:LoadBPMToSTG.KNX → BPM_LEAVE_STG → sp_stage_to_raw。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PACKAGE BODY pkg_leave_parse IS

  -- BPM 库 dblink 名(仅已废弃的 sp_load_raw 使用;sp_stage_to_raw 不经过 dblink)
  G_DBLINK CONSTANT VARCHAR2(30) := 'BPM_DB';  -- TODO(部署):按环境修改 dblink 名

  -- 最近写入/处理的明细 ID,供批级异常时定位日志(FK 要求日志必须挂到真实明细)
  g_last_detail_id NUMBER;

  TYPE t_shift_ctx IS RECORD (
    shift_code_id NUMBER,
    shift_start   DATE,
    shift_end     DATE,
    break_start   DATE,
    break_end     DATE,
    workrule_id   NUMBER,
    workrule_name VARCHAR2(200),
    basis         VARCHAR2(1000));

  -- --------------------------------------------------------------------------
  -- 自治事务日志:无论业务是否回滚,日志均落库(需求9)
  -- --------------------------------------------------------------------------
  PROCEDURE pr_log(p_detail_id IN NUMBER,
                   p_step_code IN VARCHAR2,
                   p_status    IN VARCHAR2,
                   p_batch_id  IN VARCHAR2,
                   p_retry     IN NUMBER DEFAULT 0,
                   p_err       IN VARCHAR2 DEFAULT NULL,
                   p_rec_id    IN VARCHAR2 DEFAULT NULL,
                   p_resp      IN VARCHAR2 DEFAULT NULL) IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    INSERT INTO LEAVE_PROCESS_LOG
        (LOG_ID, DETAIL_ID, STEP_CODE, STATUS, BATCH_ID, RETRY_COUNT,
         ERROR_MESSAGE, KRONOS_RECORD_ID, API_RESPONSE)
    VALUES
        (SEQ_LEAVE_PROCESS_LOG.NEXTVAL, p_detail_id, p_step_code, p_status,
         p_batch_id, p_retry, p_err, p_rec_id, p_resp);
    COMMIT;
  END pr_log;

  -- --------------------------------------------------------------------------
  -- 逐日付码派生(71号三分支:查付码配置表 BPM_PAYCODE_CFG)
  -- (函数说明见下方 71号 注释)
  -- 旧版两分支函数已由 71号升级为下方三分支函数
  -- 新函数按日历 DTYPE 三分支取付码,回落链见下
  -- --------------------------------------------------------------------------
  -- 71号:付码三分支(工作日WORKDAY/节假日HOLIDAY/其他非工作日RESTDAY)
  -- 入参 p_workday = 表B WORKDAY_PAYCODE(工作日真实付码)
  --      p_dtype   = 工作日历 vivo_calendardtm.DTYPE
  -- 回落链:HOLIDAY 空→RESTDAY→WORKDAY; RESTDAY 空→WORKDAY; WORKDAY 空→NULL
  FUNCTION pr_paycode_by_dtype(p_workday IN VARCHAR2,
                               p_dtype   IN VARCHAR2) RETURN VARCHAR2 IS
    C_DTYPE_HOLIDAY CONSTANT VARCHAR2(10) := 'HOLI%';   -- 命中客户机 Holiday(全表42行)
    v_rest    BPM_PAYCODE_CFG.RESTDAY_PAYCODE%TYPE;
    v_holiday BPM_PAYCODE_CFG.HOLIDAY_PAYCODE%TYPE;
  BEGIN
    IF p_workday IS NULL THEN
      RETURN NULL;
    END IF;
    IF p_dtype IS NULL OR UPPER(p_dtype) = 'WORK' THEN
      RETURN p_workday;
    END IF;
    BEGIN
      SELECT MAX(m.RESTDAY_PAYCODE), MAX(m.HOLIDAY_PAYCODE)
        INTO v_rest, v_holiday
        FROM BPM_PAYCODE_CFG m
       WHERE TRIM(m.WORKDAY_PAYCODE) = TRIM(p_workday);
    EXCEPTION
      WHEN OTHERS THEN
        v_rest := NULL;
        v_holiday := NULL;
    END;
    IF UPPER(p_dtype) LIKE C_DTYPE_HOLIDAY THEN
      RETURN NVL(v_holiday, NVL(v_rest, p_workday));
    END IF;
    RETURN NVL(v_rest, p_workday);
  END pr_paycode_by_dtype;

  -- --------------------------------------------------------------------------
  -- 插入一条异常明细:标记 EXCEPTION_FLAG='Y' 并记录原因,不进入后续写入(需求3.8)
  -- --------------------------------------------------------------------------
  PROCEDURE pr_insert_exception(p_batch_id   IN VARCHAR2,
                                p_tmp        IN LEAVE_EXTRACT_TMP%ROWTYPE,
                                p_leave_date IN DATE,
                                p_reason     IN VARCHAR2,
                                p_task_type  IN VARCHAR2 DEFAULT PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                                p_ref_id     IN NUMBER DEFAULT NULL,
                                p_calc_basis IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    INSERT INTO LEAVE_DAILY_DETAIL
        (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
         TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
         ORIG_START, ORIG_END, ORIG_DURATION, REF_DETAIL_ID, CALC_BASIS,
         EXCEPTION_FLAG, EXCEPTION_REASON, STATUS)
    VALUES
        (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
         p_tmp.EMPLOYEE_NO, p_leave_date, p_task_type, 1, NULL,
         p_tmp.APPLY_START, p_tmp.APPLY_END, p_tmp.APPLY_DURATION, p_ref_id,
         SUBSTR(p_calc_basis, 1, 4000),
         'Y', SUBSTR(p_reason, 1, 4000), PKG_LEAVE_CONST.C_STATUS_PENDING)
    RETURNING DETAIL_ID INTO g_last_detail_id;
  END pr_insert_exception;

  FUNCTION pr_slot_kind(p_slot IN VARCHAR2) RETURN NUMBER IS
  BEGIN
    IF TRIM(p_slot) IN ('1', '3') THEN
      RETURN 1;
    ELSIF TRIM(p_slot) = '2' THEN
      RETURN 2;
    ELSE
      RETURN NULL;
    END IF;
  END pr_slot_kind;

  -- 班次以 SHIFTASSIGNMNT.shiftstartdate 的归属日为准;休息偏移沿用旧 V3 关系。
  -- 无有效固定休息段的全天单仍可用班次边界;半天单必须取得完整休息段。
  PROCEDURE pr_shift_context(p_employee_no    IN VARCHAR2,
                             p_leave_date     IN DATE,
                             p_need_break     IN BOOLEAN,
                             p_ctx            OUT t_shift_ctx,
                             p_error          OUT VARCHAR2,
                             p_doc_no         IN VARCHAR2 DEFAULT NULL,
                             p_doc_version    IN NUMBER   DEFAULT NULL) IS
    v_break_count NUMBER;
    v_meal_start  NUMBER;
    v_deduction   NUMBER;
    -- 2026-11-19:班次边界来源标记。正常取 SHIFTASSIGNMNT.deletedsw=0;
    -- 查不到时回退本单上一版本 SHIFT_CUT 的切割前快照,便于事后区分口径。
    v_shift_src   VARCHAR2(40) := 'SHIFTASSIGNMNT';

    PROCEDURE pr_set_basis(p_message IN VARCHAR2 DEFAULT NULL) IS
    BEGIN
      IF p_ctx.shift_start IS NULL THEN
        p_ctx.basis := '"shift":null';
      ELSE
        p_ctx.basis :=
          '"shift_code_id":' || NVL(TO_CHAR(p_ctx.shift_code_id), 'null') ||
          ',"shift_src":"' || v_shift_src || '"' ||
          ',"shift_start":"' || TO_CHAR(p_ctx.shift_start, 'YYYY-MM-DD HH24:MI:SS') ||
          '","shift_end":"' || TO_CHAR(p_ctx.shift_end, 'YYYY-MM-DD HH24:MI:SS') ||
          '","break_start":"' || NVL(TO_CHAR(p_ctx.break_start, 'YYYY-MM-DD HH24:MI:SS'), '') ||
          '","break_end":"' || NVL(TO_CHAR(p_ctx.break_end, 'YYYY-MM-DD HH24:MI:SS'), '') ||
          '","workrule_id":"' || NVL(TO_CHAR(p_ctx.workrule_id), '') ||
          '","workrule":"' || REPLACE(NVL(p_ctx.workrule_name, ''), '"', ' ') || '"';
      END IF;
      IF p_message IS NOT NULL THEN
        p_error := SUBSTR(p_message, 1, 4000);
      END IF;
    END pr_set_basis;
  BEGIN
    BEGIN
      SELECT shiftcodeid, shiftstartdate, shiftenddate
        INTO p_ctx.shift_code_id, p_ctx.shift_start, p_ctx.shift_end
        FROM (SELECT sa.shiftcodeid, sa.shiftstartdate, sa.shiftenddate
                FROM vp_employeev42 e
                JOIN shiftassignmnt sa
                  ON sa.employeeid = e.personid
                 AND sa.deletedsw = 0
                 AND sa.shifttypeid = 1
               WHERE e.personnum = p_employee_no
                 AND TRUNC(sa.shiftstartdate) = TRUNC(p_leave_date)
                 AND sa.shiftcodeid IS NOT NULL
                 AND sa.shiftstartdate IS NOT NULL
                 AND sa.shiftenddate IS NOT NULL
               ORDER BY sa.shiftstartdate, sa.shiftenddate, sa.shiftcodeid)
       WHERE ROWNUM = 1;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        -- 2026-11-19 兜底(修"先请整天、再改半天"必失败):
        --   v1 整天请假由 M6 隐藏段把原班次置 DELETEDSW=1,而 M4 还原班次在 S09(Step 10),
        --   晚于 S05(Step 5)的派生时点 —— 派生"要班次"、班次却还在 M4 手里,必然转人工。
        --   此处回退取本单据低版本 SHIFT_CUT 明细的切割前快照(SHIFT_BEFORE + ACT_START/ACT_END)
        --   重建班次边界;严格限定同单据/低版本/同员工/同日,别单一律不用,
        --   避免把"真的取消了排班"误判成有班次可用。
        IF p_doc_no IS NOT NULL AND p_doc_version IS NOT NULL THEN
          BEGIN
            SELECT TO_NUMBER(TRIM(x.SHIFT_BEFORE)), x.ACT_START, x.ACT_END
              INTO p_ctx.shift_code_id, p_ctx.shift_start, p_ctx.shift_end
              FROM (SELECT d.SHIFT_BEFORE, d.ACT_START, d.ACT_END
                      FROM LEAVE_DAILY_DETAIL d
                     WHERE d.DOC_NO      = p_doc_no
                       AND d.DOC_VERSION < p_doc_version
                       AND d.EMPLOYEE_NO = p_employee_no
                       AND d.LEAVE_DATE  = TRUNC(p_leave_date)
                       AND d.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
                       AND d.EXCEPTION_FLAG = 'N'
                       AND d.SHIFT_BEFORE IS NOT NULL
                       AND REGEXP_LIKE(TRIM(d.SHIFT_BEFORE), '^[0-9]+$')
                       AND d.ACT_START IS NOT NULL
                       AND d.ACT_END   IS NOT NULL
                     ORDER BY d.DOC_VERSION DESC, d.DETAIL_ID DESC) x
             WHERE ROWNUM = 1;
            v_shift_src := 'SHIFT_CUT_SNAPSHOT';
          EXCEPTION
            WHEN NO_DATA_FOUND THEN
              pr_set_basis('未找到当日有效普通班次(SHIFTASSIGNMNT.deletedsw=0,shifttypeid=1),' ||
                           '且本单上一版本无 SHIFT_CUT 班次快照可用');
              RETURN;
          END;
        ELSE
          pr_set_basis('未找到当日有效普通班次(SHIFTASSIGNMNT.deletedsw=0,shifttypeid=1)');
          RETURN;
        END IF;
    END;

    IF p_ctx.shift_end < p_ctx.shift_start
       AND TRUNC(p_ctx.shift_end) = TRUNC(p_ctx.shift_start) THEN
      p_ctx.shift_end := p_ctx.shift_end + 1;
    END IF;
    IF p_ctx.shift_end <= p_ctx.shift_start THEN
      pr_set_basis('排班起止无效:' || TO_CHAR(p_ctx.shift_start, 'YYYY-MM-DD HH24:MI:SS') ||
                   ' 至 ' || TO_CHAR(p_ctx.shift_end, 'YYYY-MM-DD HH24:MI:SS'));
      RETURN;
    END IF;

    SELECT COUNT(DISTINCT dr.deductruleid),
           MIN(dr.fix_meal_start), MIN(dr.amount),
           MIN(wi.name), MIN(ss.workruleid)
      INTO v_break_count, v_meal_start, v_deduction,
           p_ctx.workrule_name, p_ctx.workrule_id
      FROM shiftsegment ss
      JOIN workruleids wi ON wi.workruleid = ss.workruleid
      JOIN workrule wr ON wr.workruleid = ss.workruleid
      JOIN workruledeductmm dm ON dm.effworkruleid = wr.effworkruleid
      JOIN deductrule dr ON dr.deductruleid = dm.deductruleid AND dr.type = 'F'
     WHERE ss.shiftcodeid = p_ctx.shift_code_id
       AND TRUNC(p_leave_date) >= wr.effectivedtm
       AND TRUNC(p_leave_date) < wr.expirationdtm
       AND NVL(dr.amount, 0) <= 0
       -- 2026-11-19:只取餐起落在班次时段内的固定段。
       -- 实测 944119 同时配了 12:15/-1.75h 与 20:00/-1h 两段,
       -- 20:00 在 08:15-18:00 之外(夜间段),不能参与半天边界;
       -- 不过滤会让 v_break_count=2 而直接转人工,整天单因不需要休息段才一直没暴露。
       AND dr.fix_meal_start IS NOT NULL
       AND dr.fix_meal_start >= (p_ctx.shift_start - TRUNC(p_ctx.shift_start)) * 86400
       AND dr.fix_meal_start <= (p_ctx.shift_end   - TRUNC(p_ctx.shift_start)) * 86400;

    IF v_break_count > 1 AND p_need_break THEN
      pr_set_basis('同一班次存在多个固定休息段,当前不支持自动判定半天边界');
      RETURN;
    ELSIF v_break_count = 0 AND p_need_break THEN
      pr_set_basis('未找到有效工作规则的固定休息段(deductrule.type=F)');
      RETURN;
    ELSIF v_break_count = 1 THEN
      p_ctx.break_start := TRUNC(p_ctx.shift_start) + v_meal_start / 86400;
      p_ctx.break_end := TRUNC(p_ctx.shift_start) +
                         (v_meal_start - NVL(v_deduction, 0)) / 86400;
      IF p_ctx.break_start < p_ctx.shift_start THEN
        p_ctx.break_start := p_ctx.break_start + 1;
      END IF;
      IF p_ctx.break_end < p_ctx.shift_start THEN
        p_ctx.break_end := p_ctx.break_end + 1;
      END IF;
      IF p_ctx.break_start <= p_ctx.shift_start
         OR p_ctx.break_start >= p_ctx.shift_end
         OR p_ctx.break_end <= p_ctx.break_start
         OR p_ctx.break_end >= p_ctx.shift_end THEN
        IF p_need_break THEN
          pr_set_basis('固定休息段不在有效班次内部,无法计算半天边界');
          RETURN;
        END IF;
        p_ctx.break_start := NULL;
        p_ctx.break_end := NULL;
      END IF;
    END IF;

    IF p_ctx.workrule_id IS NULL THEN
      SELECT MIN(wi.name), MIN(ss.workruleid)
        INTO p_ctx.workrule_name, p_ctx.workrule_id
        FROM shiftsegment ss
        JOIN workruleids wi ON wi.workruleid = ss.workruleid
        JOIN workrule wr ON wr.workruleid = ss.workruleid
       WHERE ss.shiftcodeid = p_ctx.shift_code_id
         AND TRUNC(p_leave_date) >= wr.effectivedtm
         AND TRUNC(p_leave_date) < wr.expirationdtm;
    END IF;

    pr_set_basis;
  EXCEPTION
    WHEN OTHERS THEN
      pr_set_basis('读取班次/休息段失败:' || SQLERRM);
  END pr_shift_context;

  -- 起止均为日期零点的单据按 V3 槽位计算;单据 DURATION_UNIT=HOUR 不代表真实小时单。
  -- 68号:删 p_rule_id/p_skip_unscheduled 入参,增 p_default_start 供无班次兜底。
  PROCEDURE pr_gen_date_tasks(p_tmp              IN LEAVE_EXTRACT_TMP%ROWTYPE,
                              p_batch_id         IN VARCHAR2,
                              p_paycode          IN VARCHAR2,
                              p_payrule          IN VARCHAR2,
                              p_max_hours        IN NUMBER,
                              p_action           IN NUMBER,
                              p_default_start    IN VARCHAR2,
                              p_skip_holiday     IN VARCHAR2) IS
    v_start_kind NUMBER;
    v_end_kind   NUMBER;
    v_start_sec  NUMBER;   -- 68号:DEFAULT_START 解析出的秒数(无班次兜底用)
    v_days       NUMBER;
    v_day        DATE;
    v_role       VARCHAR2(10);
    v_mode       VARCHAR2(5);
    v_hours      NUMBER;
    v_day_hours  NUMBER;
    v_act_start  DATE;
    v_act_end    DATE;
    v_dtype      vivo_calendardtm.DTYPE%TYPE;
    v_paycode_day VARCHAR2(100);
    v_conflict   NUMBER;
    v_shift      t_shift_ctx;
    v_shift_error VARCHAR2(4000);
    v_basis      VARCHAR2(4000);
    v_slot_basis VARCHAR2(1000);
  BEGIN
    v_start_kind := pr_slot_kind(p_tmp.LEAVE_START_SLOT);
    v_end_kind   := pr_slot_kind(p_tmp.LEAVE_END_SLOT);
    v_slot_basis := '"start_slot_raw":"' ||
                    REPLACE(NVL(p_tmp.LEAVE_START_SLOT, ''), '"', ' ') ||
                    '","end_slot_raw":"' ||
                    REPLACE(NVL(p_tmp.LEAVE_END_SLOT, ''), '"', ' ') ||
                    '","start_slot_kind":' || NVL(TO_CHAR(v_start_kind), 'null') ||
                    ',"end_slot_kind":' || NVL(TO_CHAR(v_end_kind), 'null');

    IF v_start_kind IS NULL OR v_end_kind IS NULL THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '日期型单槽位缺失或不支持(仅识别原始值1/3=上午,2=下午;0/空值不得猜测),转人工',
                          p_calc_basis => '{"derive":"DATE_SLOT_ERROR",' || v_slot_basis || '}');
      RETURN;
    END IF;
    IF TRUNC(p_tmp.APPLY_START) = TRUNC(p_tmp.APPLY_END)
       AND v_start_kind = 2 AND v_end_kind = 1 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '单日槽位顺序无效:开始为下午、结束为上午,转人工',
                          p_calc_basis => '{"derive":"DATE_SLOT_ERROR",' || v_slot_basis || '}');
      RETURN;
    END IF;
    IF p_max_hours IS NOT NULL AND p_max_hours <= 0 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '假种 MAX_HOURS 配置必须大于0或为空,转人工',
                          p_calc_basis => '{"derive":"DATE_SLOT_ERROR",' || v_slot_basis || '}');
      RETURN;
    END IF;

    v_days := TRUNC(p_tmp.APPLY_END) - TRUNC(p_tmp.APPLY_START) + 1;
    IF v_days < 1 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '申请开始日期晚于结束日期,转人工',
                          p_calc_basis => '{"derive":"DATE_SLOT_ERROR",' || v_slot_basis || '}');
      RETURN;
    END IF;

    v_day := TRUNC(p_tmp.APPLY_START);
    WHILE v_day <= TRUNC(p_tmp.APPLY_END) LOOP
      v_role := CASE
                  WHEN v_days = 1 THEN 'SINGLE'
                  WHEN v_day = TRUNC(p_tmp.APPLY_START) THEN 'FIRST'
                  WHEN v_day = TRUNC(p_tmp.APPLY_END) THEN 'LAST'
                  ELSE 'MIDDLE'
                END;
      v_mode := CASE
                  WHEN v_role = 'SINGLE' AND v_start_kind = 1 AND v_end_kind = 1 THEN 'AM'
                  WHEN v_role = 'SINGLE' AND v_start_kind = 2 AND v_end_kind = 2 THEN 'PM'
                  WHEN v_role = 'FIRST' AND v_start_kind = 2 THEN 'PM'
                  WHEN v_role = 'LAST' AND v_end_kind = 1 THEN 'AM'
                  ELSE 'FULL'
                END;
      v_hours := CASE WHEN v_mode IN ('AM', 'PM') THEN 4 ELSE 8 END;
      v_shift_error := NULL;
      pr_shift_context(p_employee_no => p_tmp.EMPLOYEE_NO,
                       p_leave_date  => v_day,
                       p_need_break  => (v_mode IN ('AM', 'PM')),
                       p_ctx         => v_shift,
                       p_error       => v_shift_error,
                       p_doc_no      => p_tmp.DOC_NO,
                       p_doc_version => p_tmp.DOC_VERSION);
      v_basis := '{"derive":"DATE_SLOT_' || v_mode ||
                 '","day_role":"' || v_role || '",' || v_slot_basis || ',' ||
                 NVL(v_shift.basis, '"shift":null') || '}';

      IF v_shift_error IS NOT NULL AND v_shift.shift_start IS NOT NULL THEN
        -- 有班次但休息段依据不足(非纯无班次):维持转人工,不擅自造时段
        pr_insert_exception(p_batch_id, p_tmp, v_day,
                            '日期型单班次存在但休息段依据不足,规则不匹配转人工:' || v_shift_error,
                            p_calc_basis => v_basis);
      ELSE
        IF v_shift_error IS NOT NULL THEN
          -- 68号:纯无班次(shift_start IS NULL)→按 CHECK_SCHEDULE=Y 语义,
          --       用 DEFAULT_START 推导时段起点,不再"跳过/转人工"(SKIP_UNSCHEDULED 列已删)。
          v_start_sec := 8 * 3600;
          IF p_default_start IS NOT NULL AND LENGTH(p_default_start) = 5
             AND SUBSTR(p_default_start, 3, 1) = ':' THEN
            BEGIN
              v_start_sec := TO_NUMBER(SUBSTR(p_default_start, 1, 2)) * 3600
                           + TO_NUMBER(SUBSTR(p_default_start, 4, 2)) * 60;
              IF TO_NUMBER(SUBSTR(p_default_start, 1, 2)) > 23
                 OR TO_NUMBER(SUBSTR(p_default_start, 4, 2)) > 59 THEN
                v_start_sec := 8 * 3600;
              END IF;
            EXCEPTION
              WHEN OTHERS THEN v_start_sec := 8 * 3600;
            END;
          END IF;
          v_act_start := v_day + v_start_sec / 86400;
          v_basis := SUBSTR(v_basis, 1, LENGTH(v_basis) - 1) ||
                     ',"slot_src":"CONFIG_START"}';
        ELSE
          IF v_mode = 'AM' THEN
            v_act_start := v_shift.shift_start;
            v_act_end   := v_shift.break_start;
          ELSIF v_mode = 'PM' THEN
            v_act_start := v_shift.break_end;
            v_act_end   := v_shift.shift_end;
          ELSE
            v_act_start := v_shift.shift_start;
            v_act_end   := v_shift.shift_end;
          END IF;
        END IF;
        v_day_hours := v_hours;
        IF p_max_hours IS NOT NULL AND v_day_hours > p_max_hours THEN
          v_day_hours := p_max_hours;
        END IF;
        IF v_shift_error IS NOT NULL THEN
          -- 无班次兜底:结束时刻 = 配置起点 + 封顶后时长(与59号小时型口径一致)
          v_act_end := v_act_start + v_day_hours / 24;
        END IF;

        BEGIN
          SELECT MAX(DTYPE) INTO v_dtype FROM vivo_calendardtm
           WHERE TRUNC(CALENDARDTM) = v_day;
        EXCEPTION
          WHEN OTHERS THEN v_dtype := NULL;
        END;
        IF v_dtype IS NULL THEN
          v_dtype := 'Work';
        END IF;
        v_paycode_day := pr_paycode_by_dtype(p_paycode, v_dtype);
        v_basis := SUBSTR(v_basis, 1, LENGTH(v_basis) - 1) ||
                   ',"slot_hours":' || TO_CHAR(v_hours) ||
                   ',"act_hours":' || TO_CHAR(v_day_hours) ||
                   ',"payrule":"' || REPLACE(NVL(p_payrule, ''), '"', ' ') ||
                   '","date_type":"' || v_dtype ||
                   '","schedule_src":"SHIFTASSIGNMNT+SHIFTSEGMENT+WORKRULEIDS+WORKRULE+WORKRULEDEDUCTMM+DEDUCTRULE[F]' ||
                   '","batch":"' || p_batch_id || '"}';

        IF v_dtype <> 'Work' AND p_skip_holiday = 'Y' THEN
          pr_insert_exception(p_batch_id, p_tmp, v_day,
                              '配置跳过非工作日(SKIP_HOLIDAY=Y),不执行',
                              p_calc_basis => v_basis);
        ELSE
          SELECT COUNT(*) INTO v_conflict
            FROM LEAVE_DAILY_DETAIL dd
           WHERE dd.EMPLOYEE_NO = p_tmp.EMPLOYEE_NO
             AND dd.LEAVE_DATE = v_day
             AND dd.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
             AND dd.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
             AND dd.EXCEPTION_FLAG = 'N'
             AND dd.ACT_START IS NOT NULL
             -- 修改单同日改时长:同单据低版本是本单取消侧正要撤销的旧申请,
             -- 不算冲突(否则新增侧永远转人工);不同单据号之间的冲突仍按需求3.8拦截
             AND NOT (dd.DOC_NO = p_tmp.DOC_NO
                      AND dd.DOC_VERSION < p_tmp.DOC_VERSION)
             AND NOT (dd.ACT_END < v_act_start OR dd.ACT_START > v_act_end);
          IF v_conflict > 0 THEN
            pr_insert_exception(p_batch_id, p_tmp, v_day,
                                '同人同日时段冲突:已存在处理成功的付码明细且时段重叠,转人工(需求3.8)',
                                p_calc_basis => v_basis);
          ELSE
            INSERT INTO LEAVE_DAILY_DETAIL
                (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
                 TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
                 ORIG_START, ORIG_END, ORIG_DURATION,
                 ACT_START, ACT_END, ACT_DURATION, CALC_BASIS, STATUS)
            VALUES
                (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
                 p_tmp.EMPLOYEE_NO, v_day,
                 PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE, p_action, v_paycode_day,
                 p_tmp.APPLY_START, p_tmp.APPLY_END, p_tmp.APPLY_DURATION,
                 v_act_start, v_act_end, v_day_hours, SUBSTR(v_basis, 1, 4000),
                 PKG_LEAVE_CONST.C_STATUS_PENDING)
            RETURNING DETAIL_ID INTO g_last_detail_id;
          END IF;
        END IF;
      END IF;
      v_day := v_day + 1;
    END LOOP;
  END pr_gen_date_tasks;

  -- --------------------------------------------------------------------------
  -- 58号【时间段型特殊假期】逐日生成(产假/流产假/难产假/工伤/婚假/丧假/陪产假)
  -- 触发:假种映射 CHECK_SCHEDULE='N' —— 这是一个"时间段假",不是按班次切分的时段假。
  -- 全部参数来自配置表(读配置判断,不写死规则):
  --   起点   = DEFAULT_START (HH24:MI),默认08:00
  --   每日时长= UNIT(增量) 与 MIN_HOURS(下限)取大,再受 MAX_HOURS 封顶;
  --             配置全空时按需求3.11整天 8 小时兜底
  --   跳周末 = SKIP_HOLIDAY='Y' 时,非工作日(日历 DTYPE<>'Work')不生成可执行明细,
  --             留一条异常痕迹(需求3.8 可追溯)
  --   付码   = 工作日/节假日/非工作日按 pr_paycode_by_dtype 派生(71号);产假类多为原付码
  -- 与 M3/M4/M5/M6 完全兼容:产出的仍是 WRITE_PAYCODE 明细,后续取消/还原/切割链路不变。
  -- ⚠ 取消侧(pr_gen_cancel_tasks)照旧按上一版 SUCCESS 明细生成,无需改。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_gen_time_span_tasks(p_tmp           IN LEAVE_EXTRACT_TMP%ROWTYPE,
                                   p_batch_id      IN VARCHAR2,
                                   p_paycode       IN VARCHAR2,
                                   p_payrule       IN VARCHAR2,
                                   p_min_hours     IN NUMBER,
                                   p_inc_hours     IN NUMBER,
                                   p_max_hours     IN NUMBER,
                                   p_default_start IN VARCHAR2,
                                   p_skip_holiday  IN VARCHAR2,
                                   p_action        IN NUMBER) IS
    v_day         DATE;
    v_dtype       vivo_calendardtm.DTYPE%TYPE;
    v_hours       NUMBER;
    v_start_sec   NUMBER;
    v_act_start   DATE;
    v_act_end     DATE;
    v_paycode_day VARCHAR2(100);
    v_basis       VARCHAR2(4000);
    v_conflict    NUMBER;
    v_start_txt   VARCHAR2(5);
  BEGIN
    -- 配置合法性:日最大时数配了但<=0 → 需求3.8 规则不匹配转人工
    IF p_max_hours IS NOT NULL AND p_max_hours <= 0 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '时间段假 MAX_HOURS 配置必须大于0或为空,规则不匹配转人工(需求3.8)',
                          p_calc_basis => '{"derive":"TIME_SPAN_CONFIG_ERROR"}');
      RETURN;
    END IF;

    -- 起点:DEFAULT_START 必须形如 HH24:MI,非法则回退 08:00 并留痕在 basis
    v_start_txt := NVL(p_default_start, '08:00');
    BEGIN
      v_start_sec := TO_NUMBER(SUBSTR(v_start_txt, 1, 2)) * 3600
                   + TO_NUMBER(SUBSTR(v_start_txt, 4, 2)) * 60;
      IF LENGTH(v_start_txt) <> 5 OR SUBSTR(v_start_txt, 3, 1) <> ':'
         OR TO_NUMBER(SUBSTR(v_start_txt, 1, 2)) > 23
         OR TO_NUMBER(SUBSTR(v_start_txt, 4, 2)) > 59 THEN
        v_start_sec := 8 * 3600;
      END IF;
    EXCEPTION
      WHEN OTHERS THEN v_start_sec := 8 * 3600;
    END;

    -- 每日时长=max(增量,下限),再按日最大封顶;配置全空→8h(需求3.11整天)
    v_hours := GREATEST(NVL(p_inc_hours, 0), NVL(p_min_hours, 0));
    IF v_hours <= 0 THEN v_hours := 8; END IF;
    IF p_max_hours IS NOT NULL AND v_hours > p_max_hours THEN v_hours := p_max_hours; END IF;

    v_day := TRUNC(p_tmp.APPLY_START);
    WHILE v_day <= TRUNC(p_tmp.APPLY_END) LOOP
      -- 日期属性(工作日历);查不到按工作日防御,与日期型单口径一致
      BEGIN
        SELECT MAX(DTYPE) INTO v_dtype FROM vivo_calendardtm
         WHERE TRUNC(CALENDARDTM) = v_day;
      EXCEPTION
        WHEN OTHERS THEN v_dtype := NULL;
      END;
      v_dtype := NVL(v_dtype, 'Work');

      v_basis := '{"derive":"TIME_SPAN",' ||
                 '"start":"' || v_start_txt ||
                 '","hours":' || TO_CHAR(v_hours) ||
                 ',"day_role":"FULL",' ||
                 '"date_type":"' || v_dtype ||
                 '","schedule_src":"CONFIG_ONLY[no shift check]",' ||
                 '"payrule":"' || REPLACE(NVL(p_payrule, ''), '"', ' ') ||
                 '","check_schedule":"N"}';

      IF v_dtype <> 'Work' AND NVL(p_skip_holiday, 'N') = 'Y' THEN
        -- 配置跳节假日:不生成可执行明细,留异常痕迹(可追溯,不进后续 Step)
        pr_insert_exception(p_batch_id, p_tmp, v_day,
                            '时间段假配置跳过非工作日(SKIP_HOLIDAY=Y),本日不生成',
                            p_calc_basis => v_basis);
      ELSE
        v_act_start := v_day + v_start_sec / 86400;
        v_act_end   := v_act_start + v_hours / 24;
        v_paycode_day := pr_paycode_by_dtype(p_paycode, v_dtype);

        -- 时段冲突(同人同日已有 SUCCESS 付码明细且时段重叠)→ 需求3.8转人工
        SELECT COUNT(*) INTO v_conflict
          FROM LEAVE_DAILY_DETAIL dd
         WHERE dd.EMPLOYEE_NO = p_tmp.EMPLOYEE_NO
           AND dd.LEAVE_DATE  = v_day
           AND dd.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
           AND dd.STATUS      = PKG_LEAVE_CONST.C_STATUS_SUCCESS
           AND dd.EXCEPTION_FLAG = 'N'
           AND dd.ACT_START IS NOT NULL
           AND NOT (dd.DOC_NO = p_tmp.DOC_NO AND dd.DOC_VERSION < p_tmp.DOC_VERSION)
           AND NOT (dd.ACT_END < v_act_start OR dd.ACT_START > v_act_end);
        IF v_conflict > 0 THEN
          pr_insert_exception(p_batch_id, p_tmp, v_day,
                              '同人同日时段冲突:已存在处理成功的付码明细且时段重叠,转人工(需求3.8)',
                              p_calc_basis => v_basis);
        ELSE
          INSERT INTO LEAVE_DAILY_DETAIL
              (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
               TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
               ORIG_START, ORIG_END, ORIG_DURATION,
               ACT_START, ACT_END, ACT_DURATION, CALC_BASIS, STATUS)
          VALUES
              (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
               p_tmp.EMPLOYEE_NO, v_day,
               PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE, p_action, v_paycode_day,
               p_tmp.APPLY_START, p_tmp.APPLY_END, p_tmp.APPLY_DURATION,
               v_act_start, v_act_end, v_hours, SUBSTR(v_basis, 1, 4000),
               PKG_LEAVE_CONST.C_STATUS_PENDING)
          RETURNING DETAIL_ID INTO g_last_detail_id;
        END IF;
      END IF;
      v_day := v_day + 1;
    END LOOP;
  END pr_gen_time_span_tasks;

  -- --------------------------------------------------------------------------
  -- 为修改/取消单据生成 CANCEL_PAYCODE 任务(需求3.1、3.7)
  -- 取上一版本该单据 SUCCESS 状态的 WRITE_PAYCODE 明细,逐条生成取消任务:
  -- REF_DETAIL_ID 指向原明细,SHIFT_BEFORE 取原明细 SHIFT_AFTER(原班次),
  -- 原/实际时段时长沿用原明细,便于撤销与还原。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_gen_cancel_tasks(p_tmp       IN LEAVE_EXTRACT_TMP%ROWTYPE,
                                p_batch_id  IN VARCHAR2) IS
    v_found BOOLEAN := FALSE;
    CURSOR c_prev IS
      SELECT d.*
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.DOC_NO     = p_tmp.DOC_NO
         AND d.TASK_TYPE  = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
         AND d.STATUS     = PKG_LEAVE_CONST.C_STATUS_SUCCESS
         AND d.EXCEPTION_FLAG = 'N'
         AND d.DOC_VERSION = (
               SELECT MAX(d2.DOC_VERSION)
                 FROM LEAVE_DAILY_DETAIL d2
                WHERE d2.DOC_NO      = p_tmp.DOC_NO
                  AND d2.DOC_VERSION < p_tmp.DOC_VERSION
                  AND d2.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                  AND d2.STATUS      = PKG_LEAVE_CONST.C_STATUS_SUCCESS);
  BEGIN
    FOR d IN c_prev LOOP
      v_found := TRUE;
      INSERT INTO LEAVE_DAILY_DETAIL
          (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
           TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
           ORIG_START, ORIG_END, ORIG_DURATION,
           ACT_START, ACT_END, ACT_DURATION,
           CALC_BASIS, REF_DETAIL_ID, SHIFT_BEFORE, STATUS)
      VALUES
          (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
           d.EMPLOYEE_NO, d.LEAVE_DATE,
           PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE, 1, d.KRONOS_PAYCODE,
           d.ORIG_START, d.ORIG_END, d.ORIG_DURATION,
           d.ACT_START, d.ACT_END, d.ACT_DURATION,
           '{"derive":"' || p_tmp.OPERATION_TYPE || '单派生取消任务","src_detail":' || d.DETAIL_ID || '}',
           d.DETAIL_ID,
           NVL(d.SHIFT_AFTER, '原班次见原明细' || d.DETAIL_ID),
           PKG_LEAVE_CONST.C_STATUS_PENDING)
      RETURNING DETAIL_ID INTO g_last_detail_id;
    END LOOP;

    IF NOT v_found THEN
      -- 原申请未成功写入,无可取消对象,按数据缺失转人工(需求3.8)
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '未找到上一版本成功写入的付码明细,无法生成取消任务,转人工(需求3.8)',
                          PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE);
    END IF;
  END pr_gen_cancel_tasks;

  -- --------------------------------------------------------------------------
  -- 为新增(及修改单的 ADD 侧)生成 WRITE_PAYCODE 逐日任务(需求3.2~3.6、3.9~3.11)
  -- --------------------------------------------------------------------------
  PROCEDURE pr_gen_add_tasks(p_tmp      IN LEAVE_EXTRACT_TMP%ROWTYPE,
                             p_batch_id IN VARCHAR2) IS
    v_emp_cnt     NUMBER;
    v_payrule     vp_employeev42.PAYRULENAME%TYPE;  -- 最终工资规则(配置优先,员工视图兜底)
    v_cfg_payrule BPM_PAYCODE_CFG.PAYRULE%TYPE;      -- 58号补:付码配置表工资规则(空则回退员工视图);76号随列回迁表B
    v_paycode     BPM_PAYCODE_CFG.WORKDAY_PAYCODE%TYPE;  -- 67号:工作日真实付码(69号起从表B BPM_PAYCODE_CFG 取)
    v_paycode_day VARCHAR2(100);
    v_max_hours   BPM_PAYCODE_CFG.MAX_HOURS%TYPE;
    -- 68号:配置表精简——删除 SPECIAL_RULE_ID / DURATION_UNIT / SKIP_UNSCHEDULED 三列
    --   · 单位改取单据自带 p_tmp.DURATION_UNIT(配置兜底列已删,BPM 源固定 HOUR)
    --   · 未排班日不再"跳过/转人工"二选一,统一按 DEFAULT_START 兜底生成时段
    v_skip_holiday     BPM_PAYCODE_CFG.SKIP_HOLIDAY%TYPE;
    -- 58号:特殊假期(时间段型)配置化——是否检查排班/默认起点/最小时数/时数增量
    v_check_sched  BPM_PAYCODE_CFG.CHECK_SCHEDULE%TYPE;
    v_default_start BPM_PAYCODE_CFG.DEFAULT_START%TYPE;
    v_min_hours    BPM_PAYCODE_CFG.MIN_HOURS%TYPE;
    v_inc_hours    BPM_PAYCODE_CFG.UNIT%TYPE;
    v_dtype       vivo_calendardtm.DTYPE%TYPE;
    v_day         DATE;
    v_seg_start   DATE;
    v_seg_end     DATE;
    v_total_hours NUMBER;
    v_days        NUMBER;
    v_day_hours   NUMBER;
    v_act_start   DATE;
    v_act_end     DATE;
    v_conflict    NUMBER;
    v_unit        VARCHAR2(10);
    v_basis       VARCHAR2(4000);
    v_action      NUMBER;
    -- 59号:0.5天粒度——时长按配置粒度规整 + 时段按班次/配置生成
    v_shift       t_shift_ctx;
    v_shift_error VARCHAR2(4000);
    v_start_sec   NUMBER;
    v_slot_src    VARCHAR2(20);
  BEGIN
    -- 需求3.8:数据缺失(申请时段为空)转人工
    IF p_tmp.APPLY_START IS NULL OR p_tmp.APPLY_END IS NULL THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(NVL(p_tmp.APPLY_START, SYSDATE)),
                          '申请时段缺失(APPLY_START/APPLY_END 为空),数据缺失转人工(需求3.8)');
      RETURN;
    END IF;

    -- 需求3.3:员工存在性及工资规则(员工查不到 → 异常,不生成可执行任务)
    SELECT COUNT(*) INTO v_emp_cnt FROM vp_employeev42 WHERE personnum = p_tmp.EMPLOYEE_NO;
    IF v_emp_cnt = 0 THEN
      pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                          '员工不存在(vp_employeev42 查不到工号 ' || p_tmp.EMPLOYEE_NO || '),数据缺失转人工(需求3.8)');
      RETURN;
    END IF;
    BEGIN
      SELECT PAYRULENAME INTO v_payrule FROM vp_employeev42
       WHERE personnum = p_tmp.EMPLOYEE_NO AND ROWNUM = 1;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN v_payrule := NULL;
    END;

    -- 需求3.4/3.5:假种映射(映射缺失 → 异常)
    BEGIN
      -- 76号(三列回迁表B):BPM→KRONOS_LEAVE_CODE 查表A(2列),
      --   KRONOS_LEAVE_CODE→付码+配置+PAYRULE/ENABLED 查表B(14列),两表按 KRONOS_LEAVE_CODE 关联。
      --   PAYRULE 配置优先覆盖员工视图;ENABLED 按 KRONOS_LEAVE_CODE 整条停(NVL空=Y)。
      SELECT b.WORKDAY_PAYCODE, b.MAX_HOURS, b.SKIP_HOLIDAY,
             b.CHECK_SCHEDULE, b.DEFAULT_START, b.MIN_HOURS, b.UNIT, b.PAYRULE
        INTO v_paycode, v_max_hours, v_skip_holiday,
             v_check_sched, v_default_start, v_min_hours, v_inc_hours, v_cfg_payrule
        FROM BPM_LEAVE_TYPE_MAP a
        JOIN BPM_PAYCODE_CFG b ON b.KRONOS_LEAVE_CODE = a.KRONOS_LEAVE_CODE
       WHERE a.BPM_LEAVE_NAME = p_tmp.LEAVE_TYPE_BPM
         AND NVL(b.ENABLED, 'Y') = 'Y'
         AND ROWNUM = 1;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        pr_insert_exception(p_batch_id, p_tmp, TRUNC(p_tmp.APPLY_START),
                            '假种映射缺失(表A BPM_LEAVE_TYPE_MAP 无 ' || p_tmp.LEAVE_TYPE_BPM ||
                            ' 或表B BPM_PAYCODE_CFG 无对应映射/已停用),规则不匹配转人工(需求3.8)');
        RETURN;
    END;

    -- 58号补:工资规则「配置优先、员工视图兜底」——配置表 PAYRULE 有值则覆盖
    --   vp_employeev42.PAYRULENAME;为空则保留员工视图值(现状兼容,不同员工各自规则)。
    --   值域参考 VP_EMPLOYEEV42.PAYRULENAME(如 CN-工时制/CN-DIR)。
    --   ⚠ M5 写入报文当前不带 payrule(仅留痕 CALC_BASIS),填值不直接改变 Kronos 写卡。
    IF v_cfg_payrule IS NOT NULL THEN
      v_payrule := v_cfg_payrule;
    END IF;

    -- 68号:配置表 DURATION_UNIT 列已删,单位只取单据自带值;空值按 HOUR 兜底
    v_unit   := NVL(p_tmp.DURATION_UNIT, 'HOUR');
    v_action := CASE WHEN p_tmp.OPERATION_TYPE = PKG_LEAVE_CONST.C_OP_MODIFY THEN 2 ELSE 1 END;

    -- 58号【时间段型特殊假期】分流(产假/流产假等 CHECK_SCHEDULE='N'):
    --   不查班次,按配置(DEFAULT_START 起点 + 每日 MIN_HOURS/UNIT,
    --   受 MAX_HOURS 封顶)连续逐自然日生成,跳不跳周末按 SKIP_HOLIDAY 配置。
    --   ⚠ 仅 CHECK_SCHEDULE='N' 命中;其余假种保持原来的日期型/小时型路径,零影响。
    --   异常(如规则矛盾)由新过程内部按需求3.8转人工,不抛错中断整批。
    -- 68号:N 路径语义不变(产假专用);Y(默认)=按班次推导时段,无班次按 DEFAULT_START 兜底。
    IF NVL(v_check_sched, 'Y') = 'N' THEN
      pr_gen_time_span_tasks(p_tmp, p_batch_id, v_paycode, v_payrule,
                             v_min_hours, v_inc_hours, v_max_hours,
                             v_default_start, v_skip_holiday,
                             v_action);
      RETURN;
    END IF;

    -- 68号:日期型单(起止零点)改带 DEFAULT_START 入参,供无班次兜底推导时段
    IF p_tmp.APPLY_START = TRUNC(p_tmp.APPLY_START)
       AND p_tmp.APPLY_END = TRUNC(p_tmp.APPLY_END) THEN
      pr_gen_date_tasks(p_tmp, p_batch_id, v_paycode, v_payrule, v_max_hours,
                        v_action, v_default_start, v_skip_holiday);
      RETURN;
    END IF;

    -- 需求3.2:跨天拆分为逐日明细;跨零点时段按自然日切分归属对应日期
    v_day := TRUNC(p_tmp.APPLY_START);
    WHILE v_day <= TRUNC(p_tmp.APPLY_END) LOOP
      v_seg_start := GREATEST(p_tmp.APPLY_START, v_day);
      v_seg_end   := LEAST(p_tmp.APPLY_END, v_day + 1 - 1 / 86400);

      IF v_seg_start <= v_seg_end THEN
        -- 需求3.11:单日时长 = 申请时长 / 天数;按天申请 ×8 小时,按小时申请直接取小时数
        IF v_unit = 'DAY' THEN
          v_total_hours := NVL(p_tmp.APPLY_DURATION, 0) * 8;
        ELSE
          v_total_hours := NVL(p_tmp.APPLY_DURATION, 0);
        END IF;
        v_days      := TRUNC(p_tmp.APPLY_END) - TRUNC(p_tmp.APPLY_START) + 1;
        v_day_hours := v_total_hours / v_days;

        -- 需求3.4:超过 MAX_HOURS 封顶
        IF v_max_hours IS NOT NULL AND v_day_hours > v_max_hours THEN
          v_day_hours := v_max_hours;
        END IF;

        -- ####################################################################
        -- 59号:0.5 天粒度——时长按配置粒度规整 + 时段按实际班次推导
        --   · 时长:v_day_hours 按 UNIT(粒度)向下取整,不低于 MIN_HOURS,
        --         再受 MAX_HOURS 封顶(上方已封顶一次,此处取整后再封顶一次)
        --   · 时段:先尝试按班次(全天=整班;半天=上午 shift_start~break_start /
        --         下午 break_end~shift_end);无有效班次才回退 DEFAULT_START+时长。
        --   · 向后兼容:HOUR 单位且无班次时,仍从申请起点推导(与已验证场景一致);
        --     DAY 单位整天继续用配置班次,不再写死 08-12/14-18/08-18。
        -- ####################################################################
        IF v_inc_hours IS NOT NULL AND v_inc_hours > 0 THEN
          v_day_hours := FLOOR(v_day_hours / v_inc_hours) * v_inc_hours;
        END IF;
        IF v_min_hours IS NOT NULL AND v_day_hours < v_min_hours THEN
          v_day_hours := v_min_hours;
        END IF;
        IF v_max_hours IS NOT NULL AND v_day_hours > v_max_hours THEN
          v_day_hours := v_max_hours;
        END IF;

        -- 半天/全天判定:以整班净时长为基准,<=一半视为半天,用申请起点落在上午/下午
        pr_shift_context(p_employee_no => p_tmp.EMPLOYEE_NO,
                         p_leave_date  => v_day,
                         p_need_break  => FALSE,
                         p_ctx         => v_shift,
                         p_error       => v_shift_error,
                         p_doc_no      => p_tmp.DOC_NO,
                         p_doc_version => p_tmp.DOC_VERSION);

        IF v_shift_error IS NULL AND v_shift.shift_start IS NOT NULL
           AND v_shift.break_start IS NOT NULL AND v_shift.break_end IS NOT NULL THEN
          -- 有完整班次(含休息段):按班次推导时段
          IF NVL((v_shift.shift_end - v_shift.shift_start) * 24, 8) > 0
             AND v_day_hours <= NVL((v_shift.shift_end - v_shift.shift_start) * 24, 8) / 2 + 0.001 THEN
            IF v_seg_start < v_shift.break_start THEN
              v_act_start := v_shift.shift_start;
              v_act_end   := v_shift.break_start;
              v_slot_src  := 'SHIFT_AM';
            ELSE
              v_act_start := v_shift.break_end;
              v_act_end   := v_shift.shift_end;
              v_slot_src  := 'SHIFT_PM';
            END IF;
          ELSE
            v_act_start := v_shift.shift_start;
            v_act_end   := v_shift.shift_end;
            v_slot_src  := 'SHIFT_FULL';
          END IF;
        ELSE
          -- 无有效班次:回退配置起点 DEFAULT_START(默认08:00)+时长
          v_start_sec := 8 * 3600;
          IF v_default_start IS NOT NULL AND LENGTH(v_default_start) = 5
             AND SUBSTR(v_default_start, 3, 1) = ':' THEN
            BEGIN
              v_start_sec := TO_NUMBER(SUBSTR(v_default_start, 1, 2)) * 3600
                           + TO_NUMBER(SUBSTR(v_default_start, 4, 2)) * 60;
              IF TO_NUMBER(SUBSTR(v_default_start, 1, 2)) > 23
                 OR TO_NUMBER(SUBSTR(v_default_start, 4, 2)) > 59 THEN
                v_start_sec := 8 * 3600;
              END IF;
            EXCEPTION
              WHEN OTHERS THEN v_start_sec := 8 * 3600;
            END;
          END IF;
          v_act_start := v_day + v_start_sec / 86400;
          v_act_end   := v_act_start + v_day_hours / 24;
          -- 59号口径:HOUR 单位无班次时仍沿用申请起点,保持已验证场景零变化
          IF v_unit <> 'DAY' AND v_seg_start IS NOT NULL THEN
            v_act_start := v_seg_start;
            v_act_end   := v_seg_start + v_day_hours / 24;
            v_slot_src  := 'APPLY_START';
          ELSE
            v_slot_src  := 'CONFIG_START';
          END IF;
        END IF;

        -- 需求3.3:日期属性(工作日历);查不到日历行时按工作日防御处理
        BEGIN
          SELECT MAX(DTYPE) INTO v_dtype FROM vivo_calendardtm WHERE TRUNC(CALENDARDTM) = v_day;
        EXCEPTION
          WHEN OTHERS THEN v_dtype := NULL;
        END;
        IF v_dtype IS NULL THEN
          v_dtype := 'Work';
        END IF;
        v_paycode_day := pr_paycode_by_dtype(v_paycode, v_dtype);

        -- 需求3.8:时段冲突(同人同日已有 SUCCESS 付码明细且时段重叠)转人工
        SELECT COUNT(*) INTO v_conflict
          FROM LEAVE_DAILY_DETAIL dd
         WHERE dd.EMPLOYEE_NO = p_tmp.EMPLOYEE_NO
           AND dd.LEAVE_DATE  = v_day
           AND dd.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
           AND dd.STATUS      = PKG_LEAVE_CONST.C_STATUS_SUCCESS
           AND dd.EXCEPTION_FLAG = 'N'
           AND dd.ACT_START IS NOT NULL
           -- 修改单同日改时长:同单据低版本是本单取消侧正要撤销的旧申请,
           -- 不算冲突(否则新增侧永远转人工);不同单据号之间的冲突仍按需求3.8拦截
           AND NOT (dd.DOC_NO = p_tmp.DOC_NO
                    AND dd.DOC_VERSION < p_tmp.DOC_VERSION)
           AND NOT (dd.ACT_END < v_act_start OR dd.ACT_START > v_act_end);
        IF v_conflict > 0 THEN
          pr_insert_exception(p_batch_id, p_tmp, v_day,
                              '同人同日时段冲突:已存在处理成功的付码明细且时段重叠,转人工(需求3.8)');
        ELSE
          -- 需求3.6:分别保留原始申请时段/时长与实际写入时段/时长
          -- 需求3.3/3.4:CALC_BASIS 记录工资规则/日期属性/排班数据来源/规则ID
          -- 59号:derive/slot_src/粒度留痕,区分新逻辑与已验证的小时单路径
          v_basis := '{"derive":"HOUR_GRAN",' ||
                     '"slot_src":"' || NVL(v_slot_src, 'APPLY_START') ||
                     '","inc_hours":' || NVL(TO_CHAR(v_inc_hours), 'null') ||
                     ',"min_hours":' || NVL(TO_CHAR(v_min_hours), 'null') ||
                     ',"hours":' || TO_CHAR(v_day_hours) ||
                     ',"payrule":"' || REPLACE(NVL(v_payrule, ''), '"', ' ') ||
                     '","date_type":"' || v_dtype ||
                     '","schedule_src":"vp_employeev42+vivo_calendardtm+SHIFTASSIGNMNT[F]' ||
                     '","batch":"' || p_batch_id || '"}';
          INSERT INTO LEAVE_DAILY_DETAIL
              (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
               TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
               ORIG_START, ORIG_END, ORIG_DURATION,
               ACT_START, ACT_END, ACT_DURATION,
               CALC_BASIS, STATUS)
          VALUES
              (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, p_tmp.DOC_NO, p_tmp.DOC_VERSION,
               p_tmp.EMPLOYEE_NO, v_day,
               PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE, v_action, v_paycode_day,
               p_tmp.APPLY_START, p_tmp.APPLY_END, p_tmp.APPLY_DURATION,
               v_act_start, v_act_end, v_day_hours,
               v_basis, PKG_LEAVE_CONST.C_STATUS_PENDING)
          RETURNING DETAIL_ID INTO g_last_detail_id;
        END IF;
      END IF;
      v_day := v_day + 1;
    END LOOP;
  END pr_gen_add_tasks;

  -- --------------------------------------------------------------------------
  -- sp_load_raw 实现【已废弃,保留仅供参考】——取数改由 Connect + sp_stage_to_raw
  -- --------------------------------------------------------------------------
  PROCEDURE sp_load_raw(p_batch_id IN VARCHAR2) IS
    -- BPM 抽取行集合(动态 SQL BULK COLLECT,包体编译不依赖 dblink)
    TYPE t_bpm_row IS RECORD (
      FBPMDOCSN      VARCHAR2(64),
      APPLYER_NUMBER VARCHAR2(32),
      leave_type     VARCHAR2(100),
      start_time     DATE,
      end_time       DATE,
      duration       NUMBER,
      ISVALID        VARCHAR2(10),
      PUSHNODE       NUMBER,
      SyncCreateDate DATE,
      DOC_VERSION    NUMBER);
    TYPE t_bpm_tab IS TABLE OF t_bpm_row;
    v_rows t_bpm_tab;
    v_cnt  NUMBER := 0;
    v_sql  VARCHAR2(4000);
    -- dblink 缺失专项异常(动态 SQL 运行期才可能出现)
    e_dblink_tab_missing EXCEPTION;                    -- ORA-00942 表/视图不存在(多为 dblink 未建)
    PRAGMA EXCEPTION_INIT(e_dblink_tab_missing, -942);
    e_dblink_undefined   EXCEPTION;                    -- ORA-02019 dblink 名未定义
    PRAGMA EXCEPTION_INIT(e_dblink_undefined, -2019);
  BEGIN
    -- 需求2.3:记录来源单据编号;DOC_VERSION = 同单据按回执时间排序的 ROW_NUMBER;
    -- 动态 SQL 拼接 G_DBLINK(dblink 不存在不影响本包编译)
    v_sql :=
      'SELECT x.FBPMDOCSN, x.APPLYER_NUMBER, x.leave_type, ' ||
      '       x.start_time, x.end_time, x.duration, ' ||
      '       x.ISVALID, x.PUSHNODE, x.SyncCreateDate, x.DOC_VERSION ' ||
      '  FROM (SELECT t.FBPMDOCSN, t.APPLYER_NUMBER, t.leave_type, ' ||
      '               t.start_time, t.end_time, t.duration, ' ||
      '               t.ISVALID, t.PUSHNODE, t2.SyncCreateDate, ' ||
      '               ROW_NUMBER() OVER (PARTITION BY t.FBPMDOCSN ' ||
      '                                   ORDER BY t2.SyncCreateDate) AS DOC_VERSION ' ||
      '          FROM tb_bpmtokronos_leave@' || G_DBLINK || ' t ' ||
      '          JOIN tb_bpmtokronos_processreturn@' || G_DBLINK || ' t2 ' ||
      '            ON t2.fid = t.fheadid ' ||
      '         WHERE t.ticket_type    = 1 ' ||
      '           AND t2.syncbpmflag   = 0 ' ||
      '           AND t2.approveresult = 1 ' ||
      '           AND t2.source        = ''TB_BPMToKronos_Leave'') x ' ||
      ' WHERE NOT EXISTS (SELECT 1 ' ||                  -- 幂等:已入库的 (单据,版本) 不重复插入
      '                     FROM LEAVE_RAW_RECORD r ' ||
      '                    WHERE r.DOC_NO      = x.FBPMDOCSN ' ||
      '                      AND r.DOC_VERSION = x.DOC_VERSION)';
    EXECUTE IMMEDIATE v_sql BULK COLLECT INTO v_rows;

    FOR i IN 1 .. v_rows.COUNT LOOP
      INSERT INTO LEAVE_RAW_RECORD
          (RAW_ID, SOURCE_TYPE, DOC_NO, DOC_VERSION, OPERATION_TYPE,
           EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
           DURATION_UNIT, RAISE_TIME, APPROVE_TIME, IMPORT_BATCH)
      VALUES
          (SEQ_LEAVE_RAW_RECORD.NEXTVAL,
           PKG_LEAVE_CONST.C_SRC_BPM_PUSH,
           v_rows(i).FBPMDOCSN,
           v_rows(i).DOC_VERSION,
           -- 需求3.1:单据识别(推送节点 + 有效标志推导操作类型)
           CASE
             WHEN v_rows(i).PUSHNODE = 1 AND v_rows(i).ISVALID = 'Y' THEN PKG_LEAVE_CONST.C_OP_ADD
             WHEN v_rows(i).ISVALID = 'N'                            THEN PKG_LEAVE_CONST.C_OP_CANCEL
             WHEN v_rows(i).PUSHNODE IN (2, 3)                       THEN PKG_LEAVE_CONST.C_OP_MODIFY
             ELSE NULL
           END,
           v_rows(i).APPLYER_NUMBER,
           v_rows(i).leave_type,
           -- 日期格式字面 'yyyy/mm/dd hh24:mi:ss' 容错归一;
           -- 注:若旧库 start_time/end_time 为分开的日期列+时间列,
           --     请改为 to_date(日期列||' '||时间列,'yyyy/mm/dd hh24:mi:ss') 拼接
           TO_DATE(TO_CHAR(v_rows(i).start_time, 'yyyy/mm/dd hh24:mi:ss'), 'yyyy/mm/dd hh24:mi:ss'),
           TO_DATE(TO_CHAR(v_rows(i).end_time,   'yyyy/mm/dd hh24:mi:ss'), 'yyyy/mm/dd hh24:mi:ss'),
           v_rows(i).duration,
           'HOUR',
           v_rows(i).SyncCreateDate,   -- BPM 侧无独立发起时间列时,以回执创建时间近似
           v_rows(i).SyncCreateDate,   -- 最后审批时间(同日裁决依据,需求3.10)
           p_batch_id);
      v_cnt := v_cnt + 1;
    END LOOP;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_load_raw 批次 ' || p_batch_id || ' 入库 ' || v_cnt || ' 行');
  EXCEPTION
    WHEN e_dblink_tab_missing OR e_dblink_undefined THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20101,
        '未创建 ' || G_DBLINK || ' dblink,请先执行:' ||
        'CREATE DATABASE LINK ' || G_DBLINK ||
        ' CONNECT TO <bpm_user> IDENTIFIED BY <pwd> USING ''<bpm_tns>'';');
    WHEN OTHERS THEN
      ROLLBACK;
      IF g_last_detail_id IS NOT NULL THEN
        pr_log(g_last_detail_id, 'M1_LOAD', PKG_LEAVE_CONST.C_STATUS_FAILED,
               p_batch_id, 0, SQLERRM);
      END IF;
      RAISE;
  END sp_load_raw;

  -- --------------------------------------------------------------------------
  -- 私有函数:多格式日期字符串解析(复用 08 存量迁移脚本 to_dt 的格式表)
  --   yyyy/mm/dd[ hh24:mi:ss[.小数秒]]、yyyy-mm-dd[ hh24:mi:ss[.小数秒]]
  --   DATE 仅精确到秒,转换时去掉小数秒;兜底 TO_DATE 依赖 NLS
  -- 【PLS-00231 教训】本函数只能在 PL/SQL 赋值中调用,
  --   禁止出现在任何 SQL(含 WHERE/ORDER BY/INSERT)中
  -- --------------------------------------------------------------------------
  FUNCTION fn_to_dt(p_str IN VARCHAR2) RETURN DATE IS
  BEGIN
    IF p_str IS NULL THEN
      RETURN NULL;
    ELSIF REGEXP_LIKE(p_str, '^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}(\.\d+)?$') THEN
      RETURN TO_DATE(SUBSTR(p_str, 1, 19), 'yyyy/mm/dd hh24:mi:ss');
    ELSIF REGEXP_LIKE(p_str, '^\d{4}/\d{2}/\d{2}$') THEN
      RETURN TO_DATE(p_str, 'yyyy/mm/dd');
    ELSIF REGEXP_LIKE(p_str, '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(\.\d+)?$') THEN
      RETURN TO_DATE(SUBSTR(p_str, 1, 19), 'yyyy-mm-dd hh24:mi:ss');
    ELSIF REGEXP_LIKE(p_str, '^\d{4}-\d{2}-\d{2}$') THEN
      RETURN TO_DATE(p_str, 'yyyy-mm-dd');
    ELSE
      RETURN TO_DATE(p_str);  -- 兜底:依赖会话 NLS(暴露脏数据)
    END IF;
  END fn_to_dt;

  -- --------------------------------------------------------------------------
  -- sp_stage_to_raw 实现:见包头注释(M1 Connect 方案,替代 sp_load_raw)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_stage_to_raw(p_batch_id IN VARCHAR2) IS
    v_scan    NUMBER := 0;
    v_insert  NUMBER := 0;
    v_skip    NUMBER := 0;
    v_err     NUMBER := 0;
    v_dup     NUMBER;
    v_version NUMBER;
    v_start   DATE;
    v_end     DATE;
    v_app     DATE;
    v_op      VARCHAR2(10);
    -- 2026-12-17 修复:
    --   1. 增加确定性排序(同秒内 ADD -> MODIFY -> CANCEL), 避免版本号倒挂;
    --   2. 判重兼容 APPROVE_TIME IS NULL;
    --   3. 行级异常隔离: 单行脏数据不阻塞整批入库, 仅删除已成功/已跳过的 STG 行。
    CURSOR c_stg IS
      SELECT s.ROWID AS stg_rowid,
             s.FBPMDOCSN, s.MAPBPMDOCSN, s.APPLYER_NUMBER, s.LEAVE_TYPE_BPM,
             s.START_TIME, s.END_TIME, s.DURATION, s.PUSHNODE, s.ISVALID,
             s.LEAVESTARTTIMESLOT, s.LEAVEENDTIMESLOT, s.APPROVE_TIME
        FROM BPM_LEAVE_STG s
       ORDER BY s.APPROVE_TIME NULLS LAST,
                s.FBPMDOCSN,
                CASE WHEN s.ISVALID = 'N' THEN 3
                     WHEN s.PUSHNODE IN ('2', '3') THEN 2
                     ELSE 1 END;
  BEGIN
    FOR r IN c_stg LOOP
      v_scan := v_scan + 1;
      SAVEPOINT sp_stg_row;
      BEGIN
        IF r.ISVALID = 'N' THEN
          v_op := PKG_LEAVE_CONST.C_OP_CANCEL;
        ELSIF r.PUSHNODE IN ('2', '3') THEN
          v_op := PKG_LEAVE_CONST.C_OP_MODIFY;
        ELSE
          v_op := PKG_LEAVE_CONST.C_OP_ADD;
        END IF;

        v_start := fn_to_dt(r.START_TIME);
        v_end   := fn_to_dt(r.END_TIME);
        v_app   := fn_to_dt(r.APPROVE_TIME);

        -- 兼容 APPROVE_TIME 为 NULL 的三键幂等判重
        SELECT COUNT(*) INTO v_dup
          FROM LEAVE_RAW_RECORD
         WHERE DOC_NO         = r.FBPMDOCSN
           AND OPERATION_TYPE = v_op
           AND (APPROVE_TIME = v_app OR (APPROVE_TIME IS NULL AND v_app IS NULL));
        IF v_dup > 0 THEN
          v_skip := v_skip + 1;
          DELETE FROM BPM_LEAVE_STG WHERE ROWID = r.stg_rowid;
          CONTINUE;
        END IF;

        SELECT NVL(MAX(DOC_VERSION), 0) + 1 INTO v_version
          FROM LEAVE_RAW_RECORD
         WHERE DOC_NO = r.FBPMDOCSN;

        INSERT INTO LEAVE_RAW_RECORD
            (RAW_ID, SOURCE_TYPE, DOC_NO, DOC_VERSION, OPERATION_TYPE,
             EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
             DURATION_UNIT, LEAVE_START_SLOT, LEAVE_END_SLOT,
             APPROVE_TIME, MAP_DOC_NO, IMPORT_BATCH)
        VALUES
            (SEQ_LEAVE_RAW_RECORD.NEXTVAL,
             PKG_LEAVE_CONST.C_SRC_BPM_PUSH,
             r.FBPMDOCSN,
             v_version,
             v_op,
             r.APPLYER_NUMBER,
             r.LEAVE_TYPE_BPM,
             v_start,
             v_end,
             r.DURATION,
             'HOUR',
             r.LEAVESTARTTIMESLOT,
             r.LEAVEENDTIMESLOT,
             v_app,
             r.MAPBPMDOCSN,
             p_batch_id);

        DELETE FROM BPM_LEAVE_STG WHERE ROWID = r.stg_rowid;
        v_insert := v_insert + 1;
      EXCEPTION
        WHEN OTHERS THEN
          ROLLBACK TO sp_stg_row;
          v_err := v_err + 1;
          DBMS_OUTPUT.PUT_LINE('sp_stage_to_raw 行异常跳过 DOC=' ||
                               NVL(r.FBPMDOCSN, 'NULL') || ' ERR=' || SUBSTR(SQLERRM, 1, 200));
      END;
    END LOOP;

    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_stage_to_raw 批次 ' || p_batch_id ||
                         ' 扫描 ' || v_scan || ' / 插入 ' || v_insert ||
                         ' / 跳过 ' || v_skip || ' / 行异常保留在STG ' || v_err);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20102,
        'sp_stage_to_raw 处理失败,已整体回滚:' || SQLERRM);
  END sp_stage_to_raw;

  -- --------------------------------------------------------------------------
  -- sp_import_raw 实现:见包头注释
  -- --------------------------------------------------------------------------
  PROCEDURE sp_import_raw(p_doc_no          IN VARCHAR2,
                          p_operation_type  IN VARCHAR2,
                          p_employee_no     IN VARCHAR2,
                          p_leave_type_bpm  IN VARCHAR2,
                          p_apply_start     IN DATE,
                          p_apply_end       IN DATE,
                          p_apply_duration  IN NUMBER,
                          p_duration_unit   IN VARCHAR2,
                          p_approve_time    IN DATE,
                          p_leave_start_slot IN VARCHAR2,
                          p_leave_end_slot   IN VARCHAR2) IS
    v_version NUMBER;
  BEGIN
    -- 参数校验:操作类型非法 / 时段起>止 → 应用错误(需求2.2)
    IF p_operation_type NOT IN (PKG_LEAVE_CONST.C_OP_ADD,
                                PKG_LEAVE_CONST.C_OP_CANCEL,
                                PKG_LEAVE_CONST.C_OP_MODIFY) THEN
      RAISE_APPLICATION_ERROR(-20001,
        '非法操作类型:' || p_operation_type || ',仅支持 ADD/CANCEL/MODIFY');
    END IF;
    IF p_apply_start IS NOT NULL AND p_apply_end IS NOT NULL
       AND p_apply_start > p_apply_end THEN
      RAISE_APPLICATION_ERROR(-20002, '申请时段起大于止,请检查参数');
    END IF;

    -- 需求2.3:支持同一单据多版本,版本 = 现有最大版本 + 1
    SELECT NVL(MAX(DOC_VERSION), 0) + 1
      INTO v_version
      FROM LEAVE_RAW_RECORD
     WHERE DOC_NO = p_doc_no;

    INSERT INTO LEAVE_RAW_RECORD
        (RAW_ID, SOURCE_TYPE, DOC_NO, DOC_VERSION, OPERATION_TYPE,
         EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
         DURATION_UNIT, LEAVE_START_SLOT, LEAVE_END_SLOT, APPROVE_TIME, IMPORT_BATCH)
    VALUES
        (SEQ_LEAVE_RAW_RECORD.NEXTVAL,
         PKG_LEAVE_CONST.C_SRC_MANUAL_IMPORT,
         p_doc_no, v_version, p_operation_type,
         p_employee_no, p_leave_type_bpm, p_apply_start, p_apply_end, p_apply_duration,
         p_duration_unit, p_leave_start_slot, p_leave_end_slot,
         NVL(p_approve_time, SYSDATE),
         'MANUAL_' || TO_CHAR(SYSTIMESTAMP, 'yyyymmddhh24missff3'));
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_import_raw;

  -- --------------------------------------------------------------------------
  -- sp_import_raw_batch 实现:见包头注释
  -- staging 表(不在本次 DDL 范围,启用批量导入前请创建):
  --   CREATE TABLE LEAVE_IMPORT_STG (
  --     STG_ID NUMBER PRIMARY KEY, STG_BATCH VARCHAR2(64),
  --     PROCESSED_FLAG CHAR(1) DEFAULT 'N', PROCESSED_TIME DATE,
  --     ERROR_MESSAGE VARCHAR2(4000),
  --     DOC_NO VARCHAR2(120), OPERATION_TYPE VARCHAR2(10),
  --     EMPLOYEE_NO VARCHAR2(64), LEAVE_TYPE_BPM VARCHAR2(120),
  --     APPLY_START VARCHAR2(30), APPLY_END VARCHAR2(30), APPLY_DURATION VARCHAR2(30),
  --     DURATION_UNIT VARCHAR2(10) DEFAULT 'HOUR', APPROVE_TIME VARCHAR2(30),
  --     LEAVE_START_SLOT VARCHAR2(2), LEAVE_END_SLOT VARCHAR2(2));
  -- 已存在的 LEAVE_IMPORT_STG 由 10_DDL_请假日时段修正.sql 补充槽位列。
  -- 2026-11-26 口径:
  --   三个日期列必须是 VARCHAR2(30) 存原始文本,由本包 fn_to_dt 转换
  --   (WIM 直接写 DATE 列会把 2026/12/01 隐式转换改写成 2169/10/12)。
  --   导入模板只映射 10 列(STG_BATCH / DURATION_UNIT 已从模板删除):
  --   STG_BATCH 留空 → 调 sp_import_raw_batch 不传参即可;
  --   DURATION_UNIT 留空 → 列默认 'HOUR',游标里再 NVL 兜底。
  -- 用动态 SQL 访问:staging 表不存在不影响本包编译。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_import_raw_batch(p_batch_id IN VARCHAR2 DEFAULT NULL) IS
    TYPE t_stg_row IS RECORD (
      stg_id           NUMBER,
      doc_no           VARCHAR2(120),
      operation_type   VARCHAR2(40),
      employee_no      VARCHAR2(64),
      leave_type_bpm   VARCHAR2(120),
      apply_start      VARCHAR2(30),  -- 2026-11-26 改:STG 改字符串存原始文本
      apply_end        VARCHAR2(30),  --   由 fn_to_dt 包内转换,避开 DATE 隐式转换
      apply_duration   VARCHAR2(30),  -- 2026-11-26 改:字符串接收,落 RAW 前 TO_NUMBER
      duration_unit    VARCHAR2(40),
      approve_time     VARCHAR2(30),  -- 2026-11-26 改:字符串接收
      leave_start_slot VARCHAR2(40),
      leave_end_slot   VARCHAR2(40));
    v_stg  t_stg_row;
    c_stg  SYS_REFCURSOR;
    v_sql  VARCHAR2(2000);
    v_rows PLS_INTEGER := 0;
  BEGIN
    -- 2026-11-26 改:导入模板已删除 STG_BATCH / DURATION_UNIT 两列
    --   · STG_BATCH 不再由文件携带:p_batch_id 允许为空(空 = 消费全部待处理行),
    --     传入时仍按 STG_BATCH 精确过滤,兼容手工插表造数与分批消费。
    --   · DURATION_UNIT 不再映射:表列已设 DEFAULT 'HOUR',此处 NVL 再兜底一次。
    v_sql := 'SELECT STG_ID, DOC_NO, OPERATION_TYPE, EMPLOYEE_NO, LEAVE_TYPE_BPM, ' ||
             '       APPLY_START, APPLY_END, APPLY_DURATION, ' ||
             '       NVL(DURATION_UNIT, ''HOUR''), APPROVE_TIME, ' ||
             '       LEAVE_START_SLOT, LEAVE_END_SLOT ' ||
             '  FROM LEAVE_IMPORT_STG ' ||
             ' WHERE PROCESSED_FLAG = ''N'' ';
    IF p_batch_id IS NOT NULL THEN
      OPEN c_stg FOR v_sql || ' AND STG_BATCH = :1 ORDER BY STG_ID' USING p_batch_id;
    ELSE
      OPEN c_stg FOR v_sql || ' ORDER BY STG_ID';
    END IF;
    LOOP
      FETCH c_stg INTO v_stg;
      EXIT WHEN c_stg%NOTFOUND;
      v_rows := v_rows + 1;
      BEGIN
        -- 2026-11-26 改:STG 三个日期列已改 VARCHAR2 存原始文本
        --   实测 WIM 写 DATE 列时 2026/12/01 被隐式转换改写成 2169/10/12
        --   统一用 fn_to_dt 显式转换(支持 yyyy/mm/dd hh24:mi:ss 等格式,NULL 安全)
        sp_import_raw(v_stg.doc_no, v_stg.operation_type, v_stg.employee_no,
                      v_stg.leave_type_bpm,
                      fn_to_dt(v_stg.apply_start),
                      fn_to_dt(v_stg.apply_end),
                      TO_NUMBER(v_stg.apply_duration),
                      v_stg.duration_unit,
                      fn_to_dt(v_stg.approve_time),
                      v_stg.leave_start_slot, v_stg.leave_end_slot);
        EXECUTE IMMEDIATE
          'UPDATE LEAVE_IMPORT_STG SET PROCESSED_FLAG = ''Y'', PROCESSED_TIME = SYSDATE ' ||
          ' WHERE STG_ID = :1'
          USING v_stg.stg_id;
        COMMIT;   -- 逐行提交:单行失败不影响其余行
      EXCEPTION
        WHEN OTHERS THEN
          ROLLBACK;
          EXECUTE IMMEDIATE
            'UPDATE LEAVE_IMPORT_STG SET PROCESSED_FLAG = ''E'', ' ||
            '       ERROR_MESSAGE = :1, PROCESSED_TIME = SYSDATE WHERE STG_ID = :2'
            USING SQLERRM, v_stg.stg_id;
          COMMIT;
      END;
    END LOOP;
    CLOSE c_stg;
    -- 2026-11-26 补:空批次守卫。原实现命中 0 行时游标直接 NOTFOUND 退出,
    --   不报错、不告警、返回成功;批次号打错或 STG_BATCH 映射为空时表现为
    --   "导入成功但什么都没发生",极难排查。此处显式报错。
    IF v_rows = 0 THEN
      RAISE_APPLICATION_ERROR(-20003,
        'LEAVE_IMPORT_STG 无待处理行(批次=' || NVL(p_batch_id, '(全部)') ||
        ',PROCESSED_FLAG=N),请核对导入是否成功或批次号是否正确');
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      IF c_stg%ISOPEN THEN
        CLOSE c_stg;
      END IF;
      ROLLBACK;
      RAISE;
  END sp_import_raw_batch;

  -- --------------------------------------------------------------------------
  -- sp_extract 实现:见包头注释(需求2.1)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_extract(p_batch_id IN VARCHAR2) IS
    v_cnt NUMBER;
  BEGIN
    EXECUTE IMMEDIATE 'TRUNCATE TABLE LEAVE_EXTRACT_TMP';
    INSERT INTO LEAVE_EXTRACT_TMP
        (TMP_ID, RAW_ID, DOC_NO, DOC_VERSION, OPERATION_TYPE,
         EMPLOYEE_NO, LEAVE_TYPE_BPM, APPLY_START, APPLY_END, APPLY_DURATION,
         DURATION_UNIT, LEAVE_START_SLOT, LEAVE_END_SLOT, APPROVE_TIME, BATCH_ID)
    SELECT SEQ_LEAVE_EXTRACT_TMP.NEXTVAL,
           r.RAW_ID, r.DOC_NO, r.DOC_VERSION, r.OPERATION_TYPE,
           r.EMPLOYEE_NO, r.LEAVE_TYPE_BPM, r.APPLY_START, r.APPLY_END, r.APPLY_DURATION,
           r.DURATION_UNIT, r.LEAVE_START_SLOT, r.LEAVE_END_SLOT, r.APPROVE_TIME, p_batch_id
      FROM LEAVE_RAW_RECORD r
     WHERE NOT EXISTS (SELECT 1                       -- 增量:处理表已有同单据同版本则不重复抽取
                         FROM LEAVE_DAILY_DETAIL d
                        WHERE d.DOC_NO      = r.DOC_NO
                          AND d.DOC_VERSION = r.DOC_VERSION);
    v_cnt := SQL%ROWCOUNT;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_extract 批次 ' || p_batch_id || ' 抽取 ' || v_cnt || ' 行');
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      IF g_last_detail_id IS NOT NULL THEN
        pr_log(g_last_detail_id, 'M2_EXTRACT', PKG_LEAVE_CONST.C_STATUS_FAILED,
               p_batch_id, 0, SQLERRM);
      END IF;
      RAISE;
  END sp_extract;

  -- --------------------------------------------------------------------------
  -- sp_parse 实现:见包头注释(需求3.1~3.11)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_parse(p_batch_id IN VARCHAR2) IS
  BEGIN
    -- 2026-11-19 版本去重(必须):同一单据在同一批里出现多个 DOC_VERSION 时
    -- (如 v9/v10 两次推送落在同一批),旧实现给每个版本各派生一整套
    -- CANCEL + RESTORE + WRITE,而 pr_gen_cancel_tasks 的 c_prev 又都指向同一个
    -- 历史成功基线 → Kronos 侧同一动作执行两次:付码删两次(第二次 WFP-01409
    -- not found)、班次插两条(界面出现两条相同排班)、付费写两次(假翻倍)、
    -- 明细被 S15 判"重复写入"全部 RETRY。
    -- BPM 推的是整单快照,最高版本即最终态:删原始 + 写最新 = 正确结果。
    -- 故只处理本批同 DOC_NO 的最高版本;低版本在循环后逐行留痕,不进后续 Step。
    FOR r IN (SELECT *
                FROM LEAVE_EXTRACT_TMP t
               WHERE t.BATCH_ID = p_batch_id
                 AND t.DOC_VERSION = (SELECT MAX(t2.DOC_VERSION)
                                        FROM LEAVE_EXTRACT_TMP t2
                                       WHERE t2.BATCH_ID = p_batch_id
                                         AND t2.DOC_NO  = t.DOC_NO)
               ORDER BY t.DOC_NO, t.DOC_VERSION, t.EMPLOYEE_NO)
    LOOP
      BEGIN
        -- 需求3.1:识别新增/取消/修改;修改单拆分为取消原申请 + 新增申请
        IF r.OPERATION_TYPE IN (PKG_LEAVE_CONST.C_OP_CANCEL,
                                PKG_LEAVE_CONST.C_OP_MODIFY) THEN
          pr_gen_cancel_tasks(r, p_batch_id);      -- ACTION_ORDER=1 取消侧
        END IF;
        IF r.OPERATION_TYPE IN (PKG_LEAVE_CONST.C_OP_ADD,
                                PKG_LEAVE_CONST.C_OP_MODIFY) THEN
          pr_gen_add_tasks(r, p_batch_id);         -- ACTION_ORDER=2 新增侧(ADD 为 1)
        END IF;
        IF r.OPERATION_TYPE NOT IN (PKG_LEAVE_CONST.C_OP_ADD,
                                    PKG_LEAVE_CONST.C_OP_CANCEL,
                                    PKG_LEAVE_CONST.C_OP_MODIFY) THEN
          pr_insert_exception(p_batch_id, r, TRUNC(NVL(r.APPLY_START, SYSDATE)),
                              '操作类型无法识别:' || NVL(r.OPERATION_TYPE, '空') || ',转人工(需求3.1)');
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          -- 行级隔离:单行解析异常不影响同批次其他单据
          pr_insert_exception(p_batch_id, r, TRUNC(NVL(r.APPLY_START, SYSDATE)),
                              '行解析异常:' || SQLERRM);
      END;
    END LOOP;

    -- 2026-11-19 版本去重留痕:被上方游标过滤掉的低版本(本批同单据有更高版本)
    -- 逐行写一条 EXCEPTION_FLAG='Y' 的明细。作用有两个:
    --   ① 可追溯:数据进了 STG/RAW 却没有动作时,能查到是"版本去重跳过"而不是漏处理;
    --   ② 天然不执行:M3~M6 所有 Step 与四个 Link 都只取 EXCEPTION_FLAG='N',
    --      这些行不会进任何下发动作。STATUS 留 PENDING,不参与成功统计。
    FOR s IN (SELECT t.*
                FROM LEAVE_EXTRACT_TMP t
               WHERE t.BATCH_ID = p_batch_id
                 AND EXISTS (SELECT 1
                               FROM LEAVE_EXTRACT_TMP t2
                              WHERE t2.BATCH_ID = p_batch_id
                                AND t2.DOC_NO     = t.DOC_NO
                                AND t2.DOC_VERSION > t.DOC_VERSION))
    LOOP
      DECLARE
        v_old  LEAVE_EXTRACT_TMP%ROWTYPE;
        v_maxv NUMBER;
      BEGIN
        -- 逐行显式赋值:pr_insert_exception 的形参是 LEAVE_EXTRACT_TMP%ROWTYPE,
        -- 用游标隐式记录直接传会因类型不等价报 PLS-00306,这里转一次。
        SELECT * INTO v_old FROM LEAVE_EXTRACT_TMP WHERE TMP_ID = s.TMP_ID;

        SELECT MAX(t3.DOC_VERSION) INTO v_maxv
          FROM LEAVE_EXTRACT_TMP t3
         WHERE t3.BATCH_ID = p_batch_id
           AND t3.DOC_NO  = v_old.DOC_NO;

        pr_insert_exception(
            p_batch_id, v_old, TRUNC(NVL(v_old.APPLY_START, SYSDATE)),
            '同单据在本批存在更高版本(最高 v' || v_maxv || '),本版本 v' ||
            v_old.DOC_VERSION || ' 不执行:版本去重,避免同一动作重复下发(非故障)',
            CASE WHEN v_old.OPERATION_TYPE = PKG_LEAVE_CONST.C_OP_ADD
                 THEN PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                 ELSE PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE END);
      EXCEPTION
        WHEN OTHERS THEN
          -- 留痕失败不得影响解析主流程(只是可追溯性降级)
          NULL;
      END;
    END LOOP;

    -- 需求3.10:同一批次同人同日多笔 ADD/CANCEL 任务,以最后审批日期为准裁决——
    -- 仅保留 APPROVE_TIME 最新单据的任务可执行,其余置异常(不同单据之间裁决)
    UPDATE LEAVE_DAILY_DETAIL d
       SET EXCEPTION_FLAG   = 'Y',
           EXCEPTION_REASON = SUBSTR(NVL(d.EXCEPTION_REASON || ';', '') ||
                              '同一批次同人同日存在更晚审批的单据,本任务被裁决不执行(需求3.10)', 1, 4000),
           UPDATED_TIME     = SYSDATE
     WHERE d.BATCH_ID = p_batch_id
       AND d.EXCEPTION_FLAG = 'N'
       AND d.TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                           PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
       AND EXISTS (SELECT 1
                     FROM LEAVE_DAILY_DETAIL x
                    WHERE x.BATCH_ID     = d.BATCH_ID
                      AND x.DETAIL_ID   <> d.DETAIL_ID
                      AND x.DOC_NO      <> d.DOC_NO
                      AND x.EMPLOYEE_NO  = d.EMPLOYEE_NO
                      AND x.LEAVE_DATE   = d.LEAVE_DATE
                      AND x.EXCEPTION_FLAG = 'N'
                      AND x.TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                                          PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
                      AND (SELECT rr.APPROVE_TIME
                             FROM LEAVE_RAW_RECORD rr
                            WHERE rr.DOC_NO = x.DOC_NO
                              AND rr.DOC_VERSION = x.DOC_VERSION)
                          > (SELECT r2.APPROVE_TIME
                               FROM LEAVE_RAW_RECORD r2
                              WHERE r2.DOC_NO = d.DOC_NO
                                AND r2.DOC_VERSION = d.DOC_VERSION));

    refresh_doc_status(p_batch_id);
    DELETE FROM LEAVE_EXTRACT_TMP WHERE BATCH_ID = p_batch_id;  -- 清除已处理行
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      IF g_last_detail_id IS NOT NULL THEN
        pr_log(g_last_detail_id, 'M2_PARSE', PKG_LEAVE_CONST.C_STATUS_FAILED,
               p_batch_id, 0, SQLERRM);
      END IF;
      RAISE;
  END sp_parse;

  -- --------------------------------------------------------------------------
  -- refresh_doc_status 实现:见包头注释(需求7、需求9)
  -- --------------------------------------------------------------------------
  PROCEDURE refresh_doc_status(p_batch_id IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    -- 2026-12-17 修复: 传入 p_batch_id 时仅聚合本批涉及的单据(DOC_NO, DOC_VERSION),
    -- 避免每轮多次全表扫描历史 LEAVE_DAILY_DETAIL
    MERGE INTO LEAVE_DOC_STATUS s
    USING (SELECT d1.DOC_NO, d1.DOC_VERSION,
                  MAX(d1.EMPLOYEE_NO) AS EMPLOYEE_NO,
                  COUNT(*) AS TOTAL_CNT,
                  SUM(CASE WHEN d1.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                           THEN 1 ELSE 0 END) AS SUCCESS_CNT
             FROM LEAVE_DAILY_DETAIL d1
            WHERE p_batch_id IS NULL
               OR EXISTS (SELECT 1
                            FROM LEAVE_DAILY_DETAIL db
                           WHERE db.BATCH_ID    = p_batch_id
                             AND db.DOC_NO      = d1.DOC_NO
                             AND db.DOC_VERSION = d1.DOC_VERSION)
            GROUP BY d1.DOC_NO, d1.DOC_VERSION) d
    ON (s.DOC_NO = d.DOC_NO AND s.DOC_VERSION = d.DOC_VERSION)
    WHEN MATCHED THEN
      UPDATE SET
        s.EMPLOYEE_NO  = d.EMPLOYEE_NO,
        s.TOTAL_CNT    = d.TOTAL_CNT,
        s.SUCCESS_CNT  = d.SUCCESS_CNT,
        s.DOC_STATUS   = CASE
                           WHEN d.TOTAL_CNT = d.SUCCESS_CNT THEN 'COMPLETED'  -- 需求7:全部成功才完成
                           WHEN d.SUCCESS_CNT > 0          THEN 'PARTIAL'
                           ELSE 'PROCESSING'
                         END,
        s.UPDATED_TIME = SYSDATE
    WHEN NOT MATCHED THEN
      INSERT (DOC_NO, DOC_VERSION, EMPLOYEE_NO, TOTAL_CNT, SUCCESS_CNT, DOC_STATUS)
      VALUES (d.DOC_NO, d.DOC_VERSION, d.EMPLOYEE_NO, d.TOTAL_CNT, d.SUCCESS_CNT,
              CASE
                WHEN d.TOTAL_CNT = d.SUCCESS_CNT THEN 'COMPLETED'
                WHEN d.SUCCESS_CNT > 0          THEN 'PARTIAL'
                ELSE 'PROCESSING'
              END);
  EXCEPTION
    WHEN OTHERS THEN
      -- 状态刷新失败向上抛由调用方登记日志(日志 FK 必须挂在真实明细上,
      -- 本过程无明细上下文,故不自写日志)
      RAISE;
  END refresh_doc_status;

END pkg_leave_parse;
/

-- ============================================================================
-- [PART 3/8] PKG_LEAVE_TASK 包体 (XML 实体转义加固)
-- ============================================================================


-- ============================================================================
-- 05_PKG_M3M6 包体 —— 72号 71列重构修复版
-- 生成：2026-11-26（在 11-24 签收的 05 包体基础上，未改一行代码）
-- 背景：客户机 pkg_leave_task DDL_TIME=11-21，其 pr_m5_verify_paycode 仍是旧版
--   查 BPM_LEAVE_TYPE_MAP.VERIFY_PAYCODE / .KRONOS_PAYCODE（71号已删两列）
--   → 编译报 ORA-00904 "M"."KRONOS_PAYCODE"（截图第330行）。
-- 本文件里该函数已是 67 号定案的恒等版（见下文 315~324 行）：
--   FUNCTION pr_m5_verify_paycode(p_paycode IN VARCHAR2) RETURN VARCHAR2 IS
--   BEGIN
--     RETURN p_paycode;
--   END pr_m5_verify_paycode;
-- 整段 F8 重编即可，包头不用动。其余逐字为 11-24 签收版（含 57 号写前防重）。
-- ⚠ 一次只编译这一个对象；全选多个 CREATE 会报 PLS-00103。
-- ============================================================================
-- ----------------------------------------------------------------------------
-- 包体
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PACKAGE BODY pkg_leave_task IS

  -- --------------------------------------------------------------------------
  -- API 执行通道说明:按当前架构,Kronos 写卡仍由 KNI/KNX 的
  -- [Default XML API Connection] 执行;数据库包不做 UTL_HTTP 直连写卡。
  -- 下列常量仅作占位保留,api_post_envelope 默认禁用并始终返回失败。
  -- --------------------------------------------------------------------------
  G_API_ENABLED  BOOLEAN := FALSE;                       -- 未配置前绝不真实调用
  G_API_ENDPOINT CONSTANT VARCHAR2(500) := '';           -- 占位,当前不使用
  G_WALLET_PATH  CONSTANT VARCHAR2(500) := '';           -- 占位,当前不使用
  G_WALLET_PWD   CONSTANT VARCHAR2(200) := '';           -- 占位,当前不使用
  G_API_USER     CONSTANT VARCHAR2(100) := '';           -- 占位,当前不使用
  G_API_PWD      CONSTANT VARCHAR2(100) := '';           -- 占位,当前不使用

  -- --------------------------------------------------------------------------
  -- 自治事务日志(需求9)
  -- --------------------------------------------------------------------------
  PROCEDURE pr_log(p_detail_id IN NUMBER,
                   p_step_code IN VARCHAR2,
                   p_status    IN VARCHAR2,
                   p_batch_id  IN VARCHAR2,
                   p_retry     IN NUMBER DEFAULT 0,
                   p_err       IN VARCHAR2 DEFAULT NULL,
                   p_rec_id    IN VARCHAR2 DEFAULT NULL,
                   p_resp      IN VARCHAR2 DEFAULT NULL) IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    INSERT INTO LEAVE_PROCESS_LOG
        (LOG_ID, DETAIL_ID, STEP_CODE, STATUS, BATCH_ID, RETRY_COUNT,
         ERROR_MESSAGE, KRONOS_RECORD_ID, API_RESPONSE)
    VALUES
        (SEQ_LEAVE_PROCESS_LOG.NEXTVAL, p_detail_id, p_step_code, p_status,
         p_batch_id, p_retry, p_err, p_rec_id, p_resp);
    COMMIT;
  END pr_log;

  -- --------------------------------------------------------------------------
  -- 步骤编码 → 任务类型
  -- --------------------------------------------------------------------------
  FUNCTION pr_task_type(p_step_code IN VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    RETURN CASE p_step_code
             WHEN C_STEP_M3 THEN PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
             WHEN C_STEP_M4 THEN PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
             WHEN C_STEP_M5 THEN PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
             WHEN C_STEP_M6 THEN PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
             ELSE NULL
           END;
  END pr_task_type;

  -- --------------------------------------------------------------------------
  -- 当前班次快照(动态 SQL,防表/列不存在导致编译失败;查不到返回 NULL)
  -- 关系:vp_employeev42.PERSONID = SHIFTASSIGNMNT.EMPLOYEEID;
  --       SHIFTASSIGNMNT.SHIFTSTARTDATE 为班次归属日;班次简称取 SHIFTCODE.SHORTNM。
  -- 列名已于 2026-11-04 用 USER_TAB_COLUMNS 核实:
  --   SHIFTASSIGNMNT(EMPLOYEEID, SHIFTCODEID, SHIFTSTARTDATE, SHIFTENDDATE,
  --                   DELETEDSW, SHIFTTYPEID)
  --   SHIFTCODE(SHIFTCODEID, SHIFTTYPEID, SHORTNM)、VP_EMPLOYEEV42(PERSONID, PERSONNUM)
  -- 注意:shifttypeid 一律取排班表的 sa.shifttypeid,不要写成裸列名,否则两表同名列
  --       会让动态 SQL 报 ORA-00918。
  -- pr_shift_snapshot 返回 NULL 有两种含义:"确实没班次"和"查询失败"。调用方若要把
  --   NULL 当"没班次"用(sp_restore_shift 会据此决定插入),必须传 p_strict=TRUE,
  --   失败时返回 'ERR:' + 错误码,避免把查询故障当成"班次不存在"而重复插入。
  -- --------------------------------------------------------------------------
  FUNCTION pr_shift_snapshot(p_employee_no IN VARCHAR2,
                             p_leave_date  IN DATE,
                             p_strict      IN BOOLEAN DEFAULT FALSE) RETURN VARCHAR2 IS
    v_sql VARCHAR2(1000);
    v_ret VARCHAR2(400);
  BEGIN
    -- 返回的是 SHIFTCODEID(数值文本),不是班次名称。
    -- 2026-11-04 实测:SHIFTCODE.SHORTNM 是 NVARCHAR2,在 AL32UTF8 库上无论
    -- INTO VARCHAR2 还是 INTO NVARCHAR2 都会读出乱码,N'…' 字面量传进来也已损坏,
    -- 因此班次名称不能参与任何判定或持久化;统一用 SHIFTCODEID。
    v_sql := 'SELECT TO_CHAR(MAX(sa.shiftcodeid)) ' ||
             '  FROM shiftassignmnt sa ' ||
             ' WHERE sa.employeeid = (SELECT personid FROM vp_employeev42 ' ||
             '                         WHERE personnum = :1) ' ||
             '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
             '   AND sa.deletedsw = 0 ' ||
             '   AND sa.shifttypeid = 1';
    EXECUTE IMMEDIATE v_sql INTO v_ret USING p_employee_no, p_leave_date;
    RETURN v_ret;
  EXCEPTION
    WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('pr_shift_snapshot ERR ' || SQLCODE || ': ' ||
                           SUBSTR(SQLERRM, 1, 200));
      IF p_strict THEN
        RETURN 'ERR:' || SQLCODE;
      END IF;
      RETURN NULL;
  END pr_shift_snapshot;

  -- --------------------------------------------------------------------------
  -- 当日"已被切割/删除"的班次快照(2026-11-11 新增,取消请假的兜底来源)
  -- 背景:取消请假场景下,M3 执行时原班次早已被 M6 切割置 DELETEDSW=1,
  --   pr_shift_snapshot 带 deletedsw=0,必然返回 NULL → 派生 M4 无原班次可还原。
  --   现场实测(11123551 / 2026-10-26):当天两行排班 deletedsw 全为 1,
  --   原班次 944119(SHIFTTYPEID=1) 已被切割,替换班次 1273257(SHIFTTYPEID=4)
  --   同样为已删,因此"当前有效班次"在该场景下必然是空。
  -- 为何限定 SHIFTTYPEID=1:切割后的替换班次类型不是 1。不加限定会把替换班次
  --   当成"原班次"插回,造成班次时间/时长不符。
  -- 多条时取开始时间最近的一条(同日多次切割取最后一次的原班次)。
  -- 取不到返回 NULL(调用方按"无原班次转人工"),查询失败返回 'ERR:'+SQLCODE。
  -- --------------------------------------------------------------------------
  FUNCTION pr_shift_deleted_snapshot(p_employee_no IN VARCHAR2,
                                     p_leave_date  IN DATE,
                                     p_strict      IN BOOLEAN DEFAULT TRUE)
    RETURN VARCHAR2 IS
    v_sql VARCHAR2(1200);
    v_ret VARCHAR2(400);
  BEGIN
    v_sql := 'SELECT shiftcodeid FROM (' ||
             '  SELECT TO_CHAR(sa.shiftcodeid) AS shiftcodeid' ||
             '    FROM shiftassignmnt sa' ||
             '   WHERE sa.employeeid = (SELECT personid FROM vp_employeev42' ||
             '                           WHERE personnum = :1)' ||
             '     AND TRUNC(sa.shiftstartdate) = TRUNC(:2)' ||
             '     AND sa.deletedsw = 1' ||
             '     AND sa.shifttypeid = 1' ||
             '   ORDER BY sa.shiftstartdate DESC, sa.shiftcodeid DESC)' ||
             ' WHERE ROWNUM = 1';
    EXECUTE IMMEDIATE v_sql INTO v_ret USING p_employee_no, p_leave_date;
    RETURN v_ret;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      RETURN NULL;
    WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('pr_shift_deleted_snapshot ERR ' || SQLCODE || ': ' ||
                           SUBSTR(SQLERRM, 1, 200));
      IF p_strict THEN
        RETURN 'ERR:' || SQLCODE;
      END IF;
      RETURN NULL;
  END pr_shift_deleted_snapshot;

  -- --------------------------------------------------------------------------
  -- 当日有效排班:以 SHIFTCODEID 为准(纯数值,不经过任何字符集转换)
  -- 背景(2026-11-04 实测):SHIFTCODE.SHORTNM 是 NVARCHAR2,库里 RAW_HEX 完好
  --   (4EBA 529B 8D44 … 即"人力资源部排班1"),但在 AL32UTF8 库上:
  --     * INTO VARCHAR2 读出乱码;
  --     * INTO NVARCHAR2 读出乱码;
  --     * N'人力资源…' 字面量在客户端传输时也已损坏(等宽比较结果为不等)。
  --   因此**任何以班次名称字符串为判据的逻辑都不可靠**,统一改为按 SHIFTCODEID。
  --   班次简称只用于展示,写库时通过 SQL 侧关联 SHIFTCODE 取(由数据库自己转),
  --   或直接留空,绝不参与判定。
  -- --------------------------------------------------------------------------
  FUNCTION pr_shift_ids(p_employee_no IN VARCHAR2,
                        p_leave_date  IN DATE) RETURN VARCHAR2 IS
    v_sql VARCHAR2(1000);
    v_ret VARCHAR2(1000);
  BEGIN
    v_sql := 'SELECT LISTAGG(sa.shiftcodeid, '','') WITHIN GROUP (ORDER BY sa.shiftcodeid) ' ||
             '  FROM shiftassignmnt sa ' ||
             ' WHERE sa.employeeid = (SELECT personid FROM vp_employeev42 ' ||
             '                         WHERE personnum = :1) ' ||
             '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
             '   AND sa.deletedsw = 0 ' ||
             '   AND sa.shifttypeid = 1';
    EXECUTE IMMEDIATE v_sql INTO v_ret USING p_employee_no, p_leave_date;
    RETURN v_ret;
  EXCEPTION
    WHEN OTHERS THEN
      -- 读取失败不能当成"无排班",否则 M4 会重复插入班次
      DBMS_OUTPUT.PUT_LINE('pr_shift_ids ERR ' || SQLCODE || ': ' || SUBSTR(SQLERRM, 1, 200));
      RETURN 'ERR:' || SQLCODE;
  END pr_shift_ids;

  -- 展示用:班次简称(只做展示,判据一律用 pr_shift_ids)
  FUNCTION pr_shift_names(p_employee_no IN VARCHAR2,
                          p_leave_date  IN DATE) RETURN VARCHAR2 IS
    v_sql VARCHAR2(1000);
    v_ret VARCHAR2(1000);
  BEGIN
    v_sql := 'SELECT LISTAGG(TO_CHAR(sc.shortnm), '','') WITHIN GROUP (ORDER BY sc.shiftcodeid) ' ||
             '  FROM shiftassignmnt sa ' ||
             '  JOIN shiftcode sc ON sc.shiftcodeid = sa.shiftcodeid ' ||
             ' WHERE sa.employeeid = (SELECT personid FROM vp_employeev42 ' ||
             '                         WHERE personnum = :1) ' ||
             '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
             '   AND sa.deletedsw = 0 ' ||
             '   AND sa.shifttypeid = 1';
    EXECUTE IMMEDIATE v_sql INTO v_ret USING p_employee_no, p_leave_date;
    RETURN v_ret;
  EXCEPTION
    WHEN OTHERS THEN
      RETURN NULL;   -- 仅展示用,取不到不影响判定
  END pr_shift_names;

  -- 当日某班次代码的简称(仅展示;查不到返回 NULL)
  FUNCTION pr_shift_name_of(p_shiftcode_id IN NUMBER) RETURN VARCHAR2 IS
    v_sql VARCHAR2(1000);
    v_ret VARCHAR2(400);
  BEGIN
    v_sql := 'SELECT TO_CHAR(shortnm) FROM shiftcode WHERE shiftcodeid = :1';
    EXECUTE IMMEDIATE v_sql INTO v_ret USING p_shiftcode_id;
    RETURN v_ret;
  EXCEPTION
    WHEN OTHERS THEN
      RETURN NULL;
  END pr_shift_name_of;

  -- --------------------------------------------------------------------------
  -- pr_shift_deleted:该员工该日是否还留着某班次的"已删残留"(DELETEDSW=1)
  -- 用途:M4 判断"已在位"是不是同一件事。Kronos 会按排班生成同号班次,
  --   次日同号班次自动在位时说"已还原"是错的——被删的那条还在原地。
  -- 返回:'Y' 有残留 / 'N' 无残留 / 'ERR:<code>' 查询失败(调用方不得当成 N)
  -- --------------------------------------------------------------------------
  FUNCTION pr_shift_deleted(p_employee_no IN VARCHAR2,
                            p_leave_date  IN DATE,
                            p_shift_code  IN VARCHAR2) RETURN VARCHAR2 IS
    v_sql VARCHAR2(1000);
    v_cnt NUMBER;
  BEGIN
    v_sql := 'SELECT COUNT(*) ' ||
             '  FROM shiftassignmnt sa ' ||
             ' WHERE sa.employeeid = (SELECT personid FROM vp_employeev42 ' ||
             '                         WHERE personnum = :1) ' ||
             '   AND TO_CHAR(sa.shiftcodeid) = :2 ' ||
             '   AND TRUNC(sa.shiftstartdate) = TRUNC(:3) ' ||
             '   AND sa.deletedsw = 1';
    EXECUTE IMMEDIATE v_sql INTO v_cnt USING p_employee_no, p_shift_code, p_leave_date;
    RETURN CASE WHEN v_cnt > 0 THEN 'Y' ELSE 'N' END;
  EXCEPTION
    WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('pr_shift_deleted ERR ' || SQLCODE || ': ' || SUBSTR(SQLERRM, 1, 200));
      RETURN 'ERR:' || SQLCODE;
  END pr_shift_deleted;

  -- --------------------------------------------------------------------------
  -- XML 报文组装:写入付码 SchedulePayCodeEdit(需求6.3 报文结构)
  -- --------------------------------------------------------------------------
  FUNCTION pr_build_paycode_xml(p_employee_no IN VARCHAR2,
                                p_paycode     IN VARCHAR2,
                                p_leave_date  IN DATE,
                                p_display_time IN VARCHAR2,   -- 单一开始时刻,如 '08:00'
                                p_amount_time IN VARCHAR2) RETURN CLOB IS
  BEGIN
    RETURN
      '<?xml version="1.0" encoding="UTF-8"?>' ||
      '<Kronos_WFC Version="8.1">' ||
        '<Request Action="AddScheduleItems">' ||
          '<ScheduleItems>' ||
            '<SchedulePayCodeEdit>' ||
              '<Employees>' ||
                '<PersonIdentity PersonNumber="' || DBMS_XMLGEN.CONVERT(p_employee_no) || '"/>' ||
              '</Employees>' ||
              '<PayCodeName>' || DBMS_XMLGEN.CONVERT(p_paycode) || '</PayCodeName>' ||
              '<StartDate>' || TO_CHAR(p_leave_date, 'MM/DD/YYYY') || '</StartDate>' ||
              '<DisplayTime>' || DBMS_XMLGEN.CONVERT(p_display_time) || '</DisplayTime>' ||
              '<AmountInTime>' || DBMS_XMLGEN.CONVERT(p_amount_time) || '</AmountInTime>' ||
            '</SchedulePayCodeEdit>' ||
          '</ScheduleItems>' ||
        '</Request>' ||
      '</Kronos_WFC>';
  END pr_build_paycode_xml;

  -- --------------------------------------------------------------------------
  -- XML 报文组装:删除付码 DeleteScheduleItems(需求4,按人+日期跨度)
  -- --------------------------------------------------------------------------
  FUNCTION pr_build_delete_xml(p_employee_no IN VARCHAR2,
                               p_paycode     IN VARCHAR2,
                               p_date_from   IN DATE,
                               p_date_to     IN DATE) RETURN CLOB IS
  BEGIN
    RETURN
      '<?xml version="1.0" encoding="UTF-8"?>' ||
      '<Kronos_WFC Version="8.1">' ||
        '<Request Action="DeleteScheduleItems">' ||
          '<ScheduleItems>' ||
            '<SchedulePayCodeEdit>' ||
              '<Employees>' ||
                '<PersonIdentity PersonNumber="' || DBMS_XMLGEN.CONVERT(p_employee_no) || '"/>' ||
              '</Employees>' ||
              '<PayCodeName>' || DBMS_XMLGEN.CONVERT(p_paycode) || '</PayCodeName>' ||
              '<DateSpan>' ||
                '<StartDate>' || TO_CHAR(p_date_from, 'MM/DD/YYYY') || '</StartDate>' ||
                '<EndDate>' || TO_CHAR(p_date_to, 'MM/DD/YYYY') || '</EndDate>' ||
              '</DateSpan>' ||
            '</SchedulePayCodeEdit>' ||
          '</ScheduleItems>' ||
        '</Request>' ||
      '</Kronos_WFC>';
  END pr_build_delete_xml;

  -- --------------------------------------------------------------------------
  -- XML 报文组装:班次 Shift(需求5 还原 / 需求7 切割共用)
  -- --------------------------------------------------------------------------
  FUNCTION pr_build_shift_xml(p_action      IN VARCHAR2,   -- AddScheduleItems 等
                              p_employee_no IN VARCHAR2,
                              p_shift_code  IN VARCHAR2,
                              p_leave_date  IN DATE) RETURN CLOB IS
  BEGIN
    RETURN
      '<?xml version="1.0" encoding="UTF-8"?>' ||
      '<Kronos_WFC Version="8.1">' ||
        '<Request Action="' || DBMS_XMLGEN.CONVERT(p_action) || '">' ||
          '<ScheduleItems>' ||
            '<Shift>' ||
              '<Employees>' ||
                '<PersonIdentity PersonNumber="' || DBMS_XMLGEN.CONVERT(p_employee_no) || '"/>' ||
              '</Employees>' ||
              '<ShiftCodeName>' || DBMS_XMLGEN.CONVERT(p_shift_code) || '</ShiftCodeName>' ||
              '<StartDate>' || TO_CHAR(p_leave_date, 'MM/DD/YYYY') || '</StartDate>' ||
            '</Shift>' ||
          '</ScheduleItems>' ||
        '</Request>' ||
      '</Kronos_WFC>';
  END pr_build_shift_xml;

  -- --------------------------------------------------------------------------
  -- pr_m5_verify_paycode:解析"写入付码 → 承载小时付码"(M5/M3/M7 核对用)
  -- 67号改造:取消级联付码,配置表拆成 WORKDAY_PAYCODE/WEEKDAY_PAYCODE 两个
  --   真实付码,M2 生成明细时已按工作日历选好真实付码写入 DETAIL.KRONOS_PAYCODE,
  --   真实付码自身即承载小时 → 本函数直接返回入参(恒等),不再查 VERIFY_PAYCODE。
  -- 保留函数签名是为了 M3/M5/M7 六处调用点零改动;未来若恢复级联可在此统一处理。
  -- --------------------------------------------------------------------------
  FUNCTION pr_m5_verify_paycode(p_paycode IN VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    RETURN p_paycode;
  END pr_m5_verify_paycode;

  -- --------------------------------------------------------------------------
  -- pr_m3_resolve:定位"本次取消要撤销的那一次付码发生"(需求4.1/4.2)
  -- 背景:原 M3 用 DeleteScheduleItems + DateSpan 按"人+日期"删除,会把当天
  --       同一付码的所有发生(含人工维护的)一并删掉。M5 实测证明 Kronos 每次
  --       写入都会重建当天的 WFCTOTALID,因此"删哪一条"只能按发生时刻定位。
  -- 输入:人 / 日期 / 写入付码 / 发生时刻(可为 NULL)
  -- 输出:p_wftid 该次发生的 WFCTOTALID;p_itemid 其 TIMESHEETITEMID;
  --       p_time  该次发生的时刻(HH24:MI);p_base_ids/p_base_sum 当日基线;
  --       p_state  OK = 定位到(精确或窗口内兜底);/NO_TIME = 缺发生时刻,无法精确定位;
  --                NOT_FOUND = 该付码当天没有任何发生;
  --                NO_TIME_MATCH = 有发生但都超出时刻窗口(转人工,不得错删);
  --                AMBIGUOUS = 缺时刻且当天多于 1 次发生,不猜。
  -- 时刻窗口(2026-11-11 明确):先按 ±60 秒精确匹配,未命中再放宽到 ±1 小时兜底,
  --       两层都取"离本次时段最近"的那一次;超过 1 小时一律 NO_TIME_MATCH。
  --       兜底层是必需的:BPM 时段与 Kronos DisplayTime 实测存在漂移(08:15 对 08:00)。
  -- 口径与 M5 核对一致:67号起按明细真实付码取数(不再走 VERIFY_PAYCODE 级联),
  --       一个 WFCTOTALID = 一次发生,组内多行取 MAX(TIMEINSECONDS)。
  -- 注意:ACT_START 在 M2 是"班次日内的相对时刻"(与 LEAVE_DATE 同日),
  --       跨零点班次的末日 ACT_START 可能早于 LEAVE_DATE,需按 24h 窗口
  --       [LEAVE_DATE, LEAVE_DATE+1) 找时刻。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_m3_resolve(p_employee_no IN  VARCHAR2,
                          p_leave_date  IN  DATE,
                          p_wpay        IN  VARCHAR2,
                          p_act_start   IN  DATE,
                          p_need_time   IN  BOOLEAN,
                          p_wftid       OUT VARCHAR2,
                          p_itemid      OUT VARCHAR2,
                          p_time        OUT VARCHAR2,
                          p_base_ids    OUT VARCHAR2,
                          p_base_sum    OUT NUMBER,
                          p_state       OUT VARCHAR2) IS
    v_vpay    VARCHAR2(100);
    v_sec_to  NUMBER := 0;
    v_cnt     NUMBER;
    v_need_time NUMBER := 0;   -- 1 = 需要精确时刻;静态 SQL 里只用数值,不用 BOOLEAN
    -- 时刻匹配窗口(2026-11-11 由字面量提为常量,便于按现场数据调整):
    --   ±60 秒   精确定位;BPM 时段与 Kronos DisplayTime 对齐时的正常路径
    --   ±1 小时  兜底。实测 11102067/2026-10-26 的明细 ACT_START=08:15,
    --            而 Kronos 实际发生是 08:00 —— 只按 ±60 秒会把这批真实数据
    --            全部判成 NO_TIME_MATCH 转人工,所以兜底层是**载重**的,不能删。
    C_TOL_EXACT_SEC    CONSTANT NUMBER := 60;
    C_TOL_FALLBACK_SEC CONSTANT NUMBER := 3600;
  BEGIN
    -- 注意:OUT 参数不能在这里赋初值——会把它当作"参数默认值表达式"解析,
    -- 而默认值表达式中不能调用尚未声明的私有函数(PLS-00313)。改为调用方保证。
    v_vpay := pr_m5_verify_paycode(p_wpay);

    -- 当日基线:承载付码全部 WFCTOTALID + 去重总量
    SELECT COUNT(*), NVL(SUM(g.GRP_SEC), 0)
      INTO v_cnt, p_base_sum
      FROM (SELECT t.WFCTOTALID, MAX(t.TIMEINSECONDS) AS GRP_SEC
              FROM vp_totals t
             WHERE t.PERSONNUM = p_employee_no
               AND t.WFCTOTALID IS NOT NULL
               AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
               AND t.PAYCODENAME = v_vpay
             GROUP BY t.WFCTOTALID) g;
    -- LISTAGG 不支持 DISTINCT(ORA-02000),去重放内联视图;空集合保持 NULL
    SELECT LISTAGG(i.WFCTOTALID, ',') WITHIN GROUP (ORDER BY i.WFCTOTALID)
      INTO p_base_ids
      FROM (SELECT DISTINCT t.WFCTOTALID
              FROM vp_totals t
             WHERE t.PERSONNUM = p_employee_no
               AND t.WFCTOTALID IS NOT NULL
               AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
               AND t.PAYCODENAME = v_vpay) i;

    IF v_cnt = 0 THEN
      p_state := 'NOT_FOUND';
      RETURN;
    END IF;

    IF p_need_time AND p_act_start IS NULL THEN
      p_state := 'NO_TIME';
      RETURN;
    END IF;

    IF p_need_time THEN
      v_need_time := 1;
      v_sec_to    := C_TOL_EXACT_SEC;
    ELSE
      v_need_time := 0;
      v_sec_to    := 8 * 3600;
    END IF;

    BEGIN
      SELECT WFCTOTALID, ITEM_ID, TM INTO p_wftid, p_itemid, p_time
        FROM (SELECT TO_CHAR(t.WFCTOTALID)                      AS WFCTOTALID,
                     MAX(t.TIMESHEETITEMID)                      AS ITEM_ID,
                     MAX(TO_CHAR(t.STARTDTM, 'HH24:MI'))         AS TM,
                     ABS(MIN(t.STARTDTM) - (TRUNC(p_leave_date) +
                          (p_act_start - TRUNC(p_act_start))))  AS DIFF
                FROM vp_totals t
               WHERE t.PERSONNUM = p_employee_no
                 AND t.WFCTOTALID IS NOT NULL
                 AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
                 AND t.PAYCODENAME = v_vpay
                 AND t.STARTDTM >= TRUNC(p_leave_date)
                 AND t.STARTDTM < TRUNC(p_leave_date) + 1
                 -- 注意(2026-11-04 修正):这里原来写成
                 --   AND v_need_time = 0 AND ABS(...) <= ...
                 -- 两个条件用 AND 串起来,等于要求"不需要精确时刻"且"时刻要匹配",
                 -- 自相矛盾,导致精确定位永远失败(NO_TIME_MATCH)。正确写法是
                 -- "不需要精确时刻 OR 时刻匹配",且必须整体加括号,不能把 OR 混进 AND 链。
                 -- 静态 SQL 里也不能写 NOT p_need_time(BOOLEAN 不是 SQL 谓词,ORA-00920),
                 -- 所以用数值变量 v_need_time(1=需要精确时刻)。
                 AND (v_need_time = 0
                      OR ABS(t.STARTDTM - (TRUNC(p_leave_date) +
                          (p_act_start - TRUNC(p_act_start)))) <= v_sec_to / 86400)
               GROUP BY t.WFCTOTALID
               ORDER BY DIFF, t.WFCTOTALID)
       WHERE ROWNUM = 1;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        -- 有该付码的发生,但都对不上 ±60 秒:放宽到 ±1 小时兜底再取一次。
        -- 2026-11-11 修正两处:
        --   ① 旧注释写「不做模糊匹配」与代码里的 ±1 小时自相矛盾,按实际行为改写;
        --   ② 旧实现 `ORDER BY t.WFCTOTALID` 在窗口内存在多次同付码发生时会挑
        --      **编号最小**的那次,而不是离本次请假时段最近的那次 —— 那等于随机
        --      删一条别人的付码。改为 `ORDER BY DIFF`(与精确定位同口径),
        --      只有距离相同才用 WFCTOTALID 兜稳定排序。
        -- 窗口外(> 1 小时)仍然落到 NO_TIME_MATCH 转人工,这是保护不会被放宽的部分。
        BEGIN
          SELECT WFCTOTALID, ITEM_ID, TM INTO p_wftid, p_itemid, p_time
            FROM (SELECT TO_CHAR(t.WFCTOTALID)              AS WFCTOTALID,
                         MAX(t.TIMESHEETITEMID)              AS ITEM_ID,
                         MAX(TO_CHAR(t.STARTDTM, 'HH24:MI')) AS TM,
                         ABS(MIN(t.STARTDTM) - (TRUNC(p_leave_date) +
                              (p_act_start - TRUNC(p_act_start)))) AS DIFF
                    FROM vp_totals t
                   WHERE t.PERSONNUM = p_employee_no
                     AND t.WFCTOTALID IS NOT NULL
                     AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
                     AND t.PAYCODENAME = v_vpay
                     AND t.STARTDTM >= TRUNC(p_leave_date)
                     AND t.STARTDTM < TRUNC(p_leave_date) + 1
                     -- 兜底窗口 ±1 小时,同样是"不需要精确时刻 OR 时刻匹配"
                     AND (v_need_time = 0
                          OR ABS(t.STARTDTM - (TRUNC(p_leave_date) +
                              (p_act_start - TRUNC(p_act_start)))) <= C_TOL_FALLBACK_SEC / 86400)
                   GROUP BY t.WFCTOTALID
                   ORDER BY DIFF, t.WFCTOTALID)
           WHERE ROWNUM = 1;
        EXCEPTION
          WHEN NO_DATA_FOUND THEN
            p_state := 'NO_TIME_MATCH';
            RETURN;
        END;
    END;

    IF p_need_time AND p_time IS NULL THEN
      p_state := 'NO_TIME_MATCH';
    ELSIF NOT p_need_time AND v_cnt > 1 THEN
      -- 旧数据缺发生时刻且当天多次发生:不猜,交人工
      p_wftid  := NULL;
      p_itemid := NULL;
      p_state  := 'AMBIGUOUS';
    ELSE
      p_state := 'OK';
    END IF;
  END pr_m3_resolve;

  -- --------------------------------------------------------------------------
  -- pr_kronos_baseline:记录 M5 领取前该人该日该付码在 vp_totals 的现状
  -- 用途:写后核对要求"出现基线之外的新付码发生",避免历史残留导致假成功
  -- 口径(2026-11-04 修正):
  --   * ITEM_IDS      承载付码在该人该日全部 WFCTOTALID(去重,逗号分隔)。
  --                   注意:存的是 WFCTOTALID 而非 TIMESHEETITEMID ——
  --                   核对判据是"是否出现新的付码发生(WFCTOTALID)",
  --                   两者不是同一套编号,混存会让新发生判定永远为真。
  --   * TOTAL_SECONDS 承载付码按 WFCTOTALID 分组取 MAX(TIMEINSECONDS) 后求和。
  --   为何按 WFCTOTALID 取 MAX 而非 SUM:
  --     一个 WFCTOTALID = 一次付码发生,组内多行是同一段小时的多个报表维度
  --     投影(实测 11102067/2026-10-26 的 815819105 下 7 行各 28800 秒)。
  --     SUM 会得 7×8h=56h,MAX 才是真实的 8h。
  --   67号改造:取消级联,明细.KRONOS_PAYCODE 已是 M2 按工作日历选好的真实
  --     承载付码(工作日 CN-LV-AL年假 / 休息日 CN-LV-AL休息日年假),自身即承载小时,
  --     不再需要写入壳付码→承载付码的转换(旧注释:级联年假写入壳自身 0 秒)。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_kronos_baseline(p_detail_id     IN NUMBER,
                               p_employee_no   IN VARCHAR2,
                               p_leave_date    IN DATE,
                               p_paycode       IN VARCHAR2) IS
    v_ids     VARCHAR2(4000);
    v_cnt     NUMBER := 0;
    v_seconds NUMBER := 0;
    v_vpay    VARCHAR2(100);
  BEGIN
    -- 解析承载付码(未配置则回落为写入付码自身)
    v_vpay := pr_m5_verify_paycode(p_paycode);

    -- 基线 = 该人该日该承载付码当前全部 WFCTOTALID(去重)
    -- 注:LISTAGG 不支持 DISTINCT(ORA-02000),去重放在内联视图里做。
    -- 集合为空(该付码此前从未写入)时保持 NULL,不能写成 'NULL' 字符串:
    -- 核对逻辑用 p_base_ids IS NULL 判定"无基线 → 降级核对",字符串会导致
    -- 被当成"有基线但集合为空",从而把首次写入误判为未写入。
    SELECT LISTAGG(i.WFCTOTALID, ',')
             WITHIN GROUP (ORDER BY i.WFCTOTALID)
      INTO v_ids
      FROM (SELECT DISTINCT t.WFCTOTALID
              FROM vp_totals t
             WHERE t.PERSONNUM = p_employee_no
               AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
               AND (v_vpay IS NULL OR t.PAYCODENAME = v_vpay)) i;

    -- 基线时长:按 WFCTOTALID 分组取 MAX 再求和(见上方口径说明)
    SELECT COUNT(*), NVL(SUM(g.GRP_SEC), 0)
      INTO v_cnt, v_seconds
      FROM (SELECT t.WFCTOTALID,
                   MAX(t.TIMEINSECONDS) AS GRP_SEC
              FROM vp_totals t
             WHERE t.PERSONNUM = p_employee_no
               AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
               AND (v_vpay IS NULL OR t.PAYCODENAME = v_vpay)
             GROUP BY t.WFCTOTALID) g;

    UPDATE LEAVE_DAILY_DETAIL
       SET M5_BASELINE_IDS  = v_ids,
           M5_BASELINE_CNT  = v_cnt,
           M5_BASELINE_TIME = v_seconds
     WHERE DETAIL_ID = p_detail_id;

    INSERT INTO LEAVE_M5_BASELINE
        (BASELINE_ID, DETAIL_ID, BATCH_ID, EMPLOYEE_NO, LEAVE_DATE,
         KRONOS_PAYCODE, ITEM_IDS, ROW_CNT, TOTAL_SECONDS)
    SELECT SEQ_LEAVE_M5_BASELINE.NEXTVAL, p_detail_id, BATCH_ID, EMPLOYEE_NO,
           LEAVE_DATE, KRONOS_PAYCODE, v_ids, v_cnt, v_seconds
      FROM LEAVE_DAILY_DETAIL
     WHERE DETAIL_ID = p_detail_id;

    pr_log(p_detail_id, C_STEP_M5, PKG_LEAVE_CONST.C_STATUS_PROCESSING,
           NULL, 0, NULL, NULL,
           '基线:行数=' || v_cnt || ',时长(秒)=' || v_seconds ||
           ',ITEM_IDS=' || NVL(SUBSTR(v_ids, 1, 200), 'NULL'));
  EXCEPTION
    -- 基线采不到不能阻塞领取:写后核对会退化为"时长与基线差值匹配"
    WHEN OTHERS THEN
      pr_log(p_detail_id, C_STEP_M5, PKG_LEAVE_CONST.C_STATUS_PROCESSING,
             NULL, 0, '基线采集失败:' || SQLERRM, NULL, NULL);
  END pr_kronos_baseline;

  -- --------------------------------------------------------------------------
  -- pr_verify_m3:核对 M3 删除是否真的撤掉了"本次那一次发生"(需求4.2/9)
  -- 判定三道闸,全部通过才 SUCCESS:
  --   闸1) 基线内的目标发生(WFCTOTALID)已从 vp_totals 消失。
  --        依据:M5 已证实 Kronos 会重建当天的 WFCTOTALID,所以"目标 ID 消失"
  --        不能被换成"ID 没变就算没删"——重建后出现的新 ID 由闸3 兜住。
  --   闸2) 承载付码当日去重总量 = 基线 - ACT_DURATION×3600(容差 60 秒)。
  --        这是与人看 Timecards 数量一致的判据,也是唯一不依赖 ID 稳定性的判据。
  --   闸3) 没有出现基线外的新发生。出现新发生说明这次操作"又写了一条"
  --        (或 Kronos 重建时把原数据复制了一份),不能判成功、更不能派生 M4。
  -- 无基线(未经 sp_delete_paycode 定位)→ 降级:只要求目标消失,标注
  --   NO_BASELINE(降级),交 M7 复核。
  -- 2026-11-19:新增 p_can_retry 出参。KNI 返回时 XML API 异步落库可能未完成,
  --   "目标 ID 仍在 vp_totals"最常见是视图未刷新而非删除失败 → 标 TRUE 交
  --   sp_after_kni_delete 整批等待后重核;闸2(新发生)/闸3(合计不符)等确定
  --   失败不重试,判定口径不变。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_verify_m3(p_detail_id   IN  NUMBER,
                         p_employee_no IN  VARCHAR2,
                         p_leave_date  IN  DATE,
                         p_wpay        IN  VARCHAR2,
                         p_hours       IN  NUMBER,
                         p_target_ids  IN  VARCHAR2,
                         p_base_ids    IN  VARCHAR2,
                         p_base_sum    IN  NUMBER,
                         p_ok          OUT BOOLEAN,
                         p_reason      OUT VARCHAR2,
                         p_verify      OUT VARCHAR2,
                         p_can_retry   OUT BOOLEAN) IS
    v_expect  NUMBER;
    v_vpay    VARCHAR2(100);
    v_target_in_base BOOLEAN;
    v_target_cnt NUMBER := 0;
    v_target_wft VARCHAR2(100);
    v_new_cnt  NUMBER := 0;
    v_now_sum  NUMBER := 0;
  BEGIN
    p_ok         := FALSE;
    p_can_retry  := FALSE;
    v_expect     := ROUND(NVL(p_hours, 0) * 3600);
    v_vpay       := pr_m5_verify_paycode(p_wpay);

    IF p_target_ids IS NULL THEN
      p_ok     := FALSE;
      p_reason := '未定位到本次待撤销的付码发生,无法核对删除结果,转人工';
      p_verify := 'M3V=NO_TARGET';
      UPDATE LEAVE_DAILY_DETAIL
         SET M3_VERIFY_RESULT = SUBSTR(p_verify || ';' || p_reason, 1, 500)
       WHERE DETAIL_ID = p_detail_id;
      RETURN;
    END IF;

    SELECT COUNT(*), NVL(SUM(g.GRP_SEC), 0)
      INTO v_new_cnt, v_now_sum
      FROM (SELECT t.WFCTOTALID, MAX(t.TIMEINSECONDS) AS GRP_SEC,
                   CASE WHEN INSTR(',' || NVL(p_base_ids, '') || ',',
                                   ',' || TO_CHAR(t.WFCTOTALID) || ',') > 0
                        THEN 'Y' ELSE 'N' END AS IN_BASE
              FROM vp_totals t
             WHERE t.PERSONNUM = p_employee_no
               AND t.WFCTOTALID IS NOT NULL
               AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
               AND t.PAYCODENAME = v_vpay
             GROUP BY t.WFCTOTALID) g
     WHERE g.IN_BASE = 'N';

    -- 目标 ID:M3_TARGET_IDS 存的是 'WFCTOTALID/TIMESHEETITEMID',基线里存的是
    -- 纯 WFCTOTALID 列表。2026-11-04 修正:原实现直接拿整串 '815819628/347829804'
    -- 去 INSTR 比对 ',815819628,',永远不命中 —— 闸1 实际从未生效,真实删除失败
    -- 时会被静默放行。现在先取出斜杠前的一段。
    v_target_wft := TRIM(SUBSTR(p_target_ids, 1,
                                INSTR(p_target_ids || '/', '/') - 1));

    -- 闸1:目标发生是否真的消失(仍需按当日承载付码的 WFCTOTALID 找一次)
    SELECT COUNT(DISTINCT t.WFCTOTALID)
      INTO v_target_cnt
      FROM vp_totals t
     WHERE TO_CHAR(t.WFCTOTALID) = v_target_wft
       AND t.PERSONNUM = p_employee_no
       AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
       AND t.PAYCODENAME = v_vpay;

    v_target_in_base := (p_base_ids IS NOT NULL AND
                         INSTR(',' || p_base_ids || ',',
                               ',' || v_target_wft || ',') > 0);

    IF p_base_ids IS NULL THEN
      p_verify := 'M3V=NO_BASELINE(降级);VPAY=' || NVL(v_vpay, 'NULL') ||
                  ';TARGET=' || v_target_wft || ';TARGET_LEFT=' || v_target_cnt ||
                  ';NOW_SUM_SEC=' || v_now_sum || ';EXPECT_SEC=' || v_expect;
      -- 无基线时无法区分"删掉了"和"本来就没有/ID 对不上":
      --   * 目标仍在        → 明显没删
      --   * 目标不在且总量没减少 → 很像没删
      --   * 目标不在且总量减少了 → 可能是删掉了,但 M3 是不可逆操作,
      --     库里又没有基线可对账 → 不判 SUCCESS,转人工复核。
      -- (原实现"目标消失即 SUCCESS",28.5 实测会把真实存在的数据判成已删)
      IF v_target_cnt > 0 THEN
        -- 2026-11-19:目标仍在视图,优先按 XML API 异步落库延迟处理(等后重核)。
        p_can_retry := TRUE;
        p_reason := '目标付码发生 ' || v_target_wft || ' 仍在 Kronos,判定未删除';
      ELSIF ABS(NVL(v_now_sum, 0) - NVL(p_base_sum, 0)) <= 60 THEN
        p_reason := '无基线且当日合计未变化(' || ROUND(NVL(v_now_sum, 0) / 3600, 2) ||
                    'h),判定未删除,转人工';
      ELSE
        p_reason := '无基线,目标发生 ' || v_target_wft || ' 未找到且合计已变化(' ||
                    ROUND(NVL(v_now_sum, 0) / 3600, 2) || 'h),无法确认删除结果,转人工复核';
      END IF;
    ELSE
      p_verify := 'M3V=STD;VPAY=' || NVL(v_vpay, 'NULL') ||
                  ';TARGET=' || v_target_wft ||
                  ';BASE_CNT=' || (LENGTH(p_base_ids) - LENGTH(REPLACE(p_base_ids, ',', '')) + 1) ||
                  ';BASE_SUM_SEC=' || p_base_sum ||
                  ';NOW_SUM_SEC=' || v_now_sum ||
                  ';NEW_CNT=' || v_new_cnt ||
                  ';EXPECT_SEC=' || v_expect ||
                  ';TARGET_IN_BASE=' || CASE WHEN v_target_in_base THEN 'Y' ELSE 'N' END;

      IF v_target_cnt > 0 THEN
        -- 2026-11-19:S08 秒级核对撞视图延迟(实测 14:15 删、事后目标才消失)
        -- 是本次误判 RETRY、不派生 M4 的根因 → 标可重试,等待后重核。
        p_can_retry := TRUE;
        p_reason := '目标付码发生 ' || p_target_ids || ' 仍在 Kronos,判定未删除';
      ELSIF v_new_cnt > 0 THEN
        p_reason := '删除后出现 ' || v_new_cnt || ' 次新付码发生(承载付码 ' ||
                    v_vpay || '),疑似重建或重复写入,不判成功,转 M7';
      ELSIF ABS(v_now_sum - (NVL(p_base_sum, 0) - v_expect)) > 60 THEN
        p_reason := '删除后当日该付码数量合计不符:当前 ' ||
                    ROUND(v_now_sum / 3600, 2) || 'h,期望 ' ||
                    ROUND((NVL(p_base_sum, 0) - v_expect) / 3600, 2) ||
                    'h(删除前 ' || ROUND(NVL(p_base_sum, 0) / 3600, 2) ||
                    'h,本次应减 ' || ROUND(v_expect / 3600, 2) || 'h)';
      ELSE
        p_ok     := TRUE;
        p_reason := '目标发生已撤销且当日合计相符(' || v_vpay || '):' ||
                    ROUND(p_base_sum / 3600, 2) || 'h → ' ||
                    ROUND(v_now_sum / 3600, 2) || 'h';
      END IF;
    END IF;

    UPDATE LEAVE_DAILY_DETAIL
       SET M3_VERIFY_RESULT = SUBSTR(p_verify || ';' || p_reason, 1, 500)
     WHERE DETAIL_ID = p_detail_id;
  EXCEPTION
    WHEN OTHERS THEN
      p_ok        := FALSE;
      p_can_retry := FALSE;   -- 核对异常属确定性故障,不进入等待重核
      p_reason := '核对过程异常:' || SQLERRM;
      p_verify := 'ERROR:' || SQLERRM;
  END pr_verify_m3;

  -- --------------------------------------------------------------------------
  -- pr_verify_m4:核对 M4 班次还原是否真的落位(需求5)
  -- 通过条件:目标日有效排班(shifttypeid=1, deletedsw=0)中出现 SHIFT_BEFORE
  --           班次。排班表查询异常(列名不符)时明确报错而不是当成"未出现"。
  -- --------------------------------------------------------------------------
  PROCEDURE pr_verify_m4(p_detail_id   IN  NUMBER,
                         p_employee_no IN  VARCHAR2,
                         p_leave_date  IN  DATE,
                         p_shift       IN  VARCHAR2,     -- SHIFT_BEFORE:SHIFTCODEID
                         p_ok          OUT BOOLEAN,
                         p_reason      OUT VARCHAR2,
                         p_verify      OUT VARCHAR2) IS
    v_ids   VARCHAR2(1000);
    v_names VARCHAR2(1000);
  BEGIN
    p_ok := FALSE;
    IF p_shift IS NULL THEN
      p_reason := '缺少原班次信息(SHIFT_BEFORE 为空),无法核对还原结果';
      p_verify := 'M4V=NO_SHIFT';
      RETURN;
    END IF;

    v_ids   := pr_shift_ids(p_employee_no, p_leave_date);
    v_names := pr_shift_names(p_employee_no, p_leave_date);   -- 仅展示
    p_verify := 'M4V=STD;WANT_ID=' || p_shift ||
                ';IDS=' || NVL(v_ids, 'NULL') ||
                ';NAMES=' || NVL(v_names, 'NULL');

    IF v_ids LIKE 'ERR:%' THEN
      p_reason := '排班表查询失败(' || SUBSTR(v_ids, 5) ||
                  '),无法核对班次还原结果,转人工检查 SHIFTASSIGNMNT';
    ELSIF v_ids IS NULL THEN
      p_reason := '当日无任何有效班次,原班次(SHIFTCODEID ' || p_shift || ')未还原';
    ELSIF INSTR(',' || v_ids || ',', ',' || p_shift || ',') > 0 THEN
      p_ok     := TRUE;
      p_reason := '当日有效排班已包含 SHIFTCODEID ' || p_shift || '(当前:' ||
                  NVL(v_names, v_ids) || ')';
    ELSE
      p_reason := '当日有效排班不包含 SHIFTCODEID ' || p_shift || '(当前:' ||
                  NVL(v_names, v_ids) || ')';
    END IF;

    UPDATE LEAVE_DAILY_DETAIL
       SET M3_VERIFY_RESULT = SUBSTR(p_verify || ';' || p_reason, 1, 500)
     WHERE DETAIL_ID = p_detail_id;
  EXCEPTION
    WHEN OTHERS THEN
      p_ok     := FALSE;
      p_reason := '班次核对异常:' || SQLERRM;
      p_verify := 'ERROR:' || SQLERRM;
  END pr_verify_m4;

  -- --------------------------------------------------------------------------
  -- sp_claim 实现:见包头注释
  -- 说明:M5 领取时对该人该日采集 vp_totals 基线(pr_kronos_baseline),
  --       供 sp_after_kni_write 做增量核对。
  --       p_step_code 同时接受长名(M5_WRITE)与短名(M5)。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_claim(p_step_code IN VARCHAR2,
                     p_batch_id  IN VARCHAR2,
                     p_limit     IN NUMBER DEFAULT 100) IS
    v_task_type    VARCHAR2(30);
    v_step         VARCHAR2(30);   -- 归一化后的步骤码(短名 M3/M4/M5/M6 → 长名)
    v_cnt          NUMBER := 0;
    v_last_id      NUMBER;   -- 批级异常时用于定位日志(FK 要求挂真实明细)
    v_open_cancel  NUMBER;   -- 2026-11-11:同单据未 SUCCESS 的取消任务数(含异常)
    -- 60号/P1-7:同单据未 SUCCESS 的原班还原任务数(含异常),判据与 sp_write_paycode②b 一致
    v_open_restore   NUMBER;
    v_excep_restore  NUMBER;
    -- 57 号:需求6.3 写前防重下沉到 sp_claim 所需变量(判据与 sp_write_paycode③ 一致)
    v_vpay         VARCHAR2(100);  -- 写入付码解析出的承载小时付码
    v_dup          NUMBER;         -- 当日承载付码去重后发生次数
    v_dup_sec      NUMBER;         -- 当日承载付码去重后合计秒数
    CURSOR c_claim IS
      SELECT DETAIL_ID, RETRY_COUNT, EMPLOYEE_NO, LEAVE_DATE, KRONOS_PAYCODE, DOC_NO,
             ACT_DURATION   -- 57 号:写前防重判据需要本次期望时长
        FROM LEAVE_DAILY_DETAIL
       WHERE BATCH_ID   = p_batch_id
         AND TASK_TYPE  = v_task_type
         AND STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING, PKG_LEAVE_CONST.C_STATUS_RETRY)
         AND EXCEPTION_FLAG = 'N'
       ORDER BY EMPLOYEE_NO, LEAVE_DATE, ACTION_ORDER, DETAIL_ID
       FOR UPDATE SKIP LOCKED;
    -- %ROWTYPE 必须声明在同一块内游标之后
    TYPE t_claim_tab IS TABLE OF c_claim%ROWTYPE;
    v_claim_rows t_claim_tab;
    r            c_claim%ROWTYPE;
  BEGIN
    -- 同时接受长名(M3_CANCEL_PAYCODE)与短名(M3):README 的跑批序列写的是短名,
    -- 若只认长名,EXEC 时会在编译头就报"未知步骤编码",看起来像包没装好。
    -- 2026-11-11:短名此前只用于"解析任务类型",后面 `IF p_step_code = C_STEP_M5`
    -- 仍比原值,导致 sp_claim('M5',…) 不采集写前基线、核对永远降级。改为统一
    -- 用 v_step 判定;日志仍记调用方传入的原码,不改变可追溯性。
    v_step := CASE UPPER(TRIM(p_step_code))
                WHEN 'M3' THEN C_STEP_M3
                WHEN 'M4' THEN C_STEP_M4
                WHEN 'M5' THEN C_STEP_M5
                WHEN 'M6' THEN C_STEP_M6
                ELSE UPPER(TRIM(p_step_code))
              END;
    v_task_type := NVL(pr_task_type(p_step_code), pr_task_type(v_step));
    IF v_task_type IS NULL THEN
      RAISE_APPLICATION_ERROR(-20101,
        '未知步骤编码:' || p_step_code || '(可用 M3/M4/M5/M6 或 M3_CANCEL_PAYCODE/M4_RESTORE_SHIFT/M5_WRITE/M6_CUT)');
    END IF;

    -- 先取完再关闭:循环体内的 pr_log / pr_kronos_baseline 都会提交,
    -- 带 FOR UPDATE 的游标提交后失效(ORA-01002)。取完再处理可彻底避免。
    OPEN c_claim;
    FETCH c_claim BULK COLLECT INTO v_claim_rows;
    CLOSE c_claim;

    IF v_claim_rows.COUNT = 0 THEN
      DBMS_OUTPUT.PUT_LINE('sp_claim ' || p_step_code || ' 批次 ' || p_batch_id || ' 领取 0 条');
    END IF;

    FOR i IN 1 .. NVL(v_claim_rows.COUNT, 0) LOOP
      EXIT WHEN v_cnt >= NVL(p_limit, 100);
      r := v_claim_rows(i);   -- r 仍可作为循环变量名使用(mouse 游标行)

      -- 2026-11-11:需求6.2 写前校验下沉到**正式 M5 领取路径**。此前只有保留
      -- 过程 sp_write_paycode 有这道闸,而正式跑批走 sp_claim → KNI →
      -- sp_after_kni_write,等于"修改单原申请是否已取消"没有校验。
      -- 统计口径与 sp_write_paycode 一致:含被标异常的取消任务(异常 ≠ 已取消)。
      -- 只按同单据收敛,不影响普通新增单(DOC_NO 下无 CANCEL_PAYCODE),也不改
      -- 同人同日串行守卫,避免异常明细长期 PENDING 卡住整天写入。
      IF v_step = C_STEP_M5 THEN
        SELECT COUNT(*)
          INTO v_open_cancel
          FROM LEAVE_DAILY_DETAIL c
         WHERE c.DOC_NO = r.DOC_NO
           AND c.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
           AND c.STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS;
        IF v_open_cancel > 0 THEN
          pr_log(r.DETAIL_ID, p_step_code, PKG_LEAVE_CONST.C_STATUS_PENDING,
                 p_batch_id, r.RETRY_COUNT,
                 '修改单:同单据取消任务未完成 ' || v_open_cancel ||
                 ' 条(含异常取消,需求6.2),本轮不领取', NULL, NULL);
          CONTINUE;   -- 保持 PENDING,不采基线、不计入领取数
        END IF;

        -- 60号/P1-7:修改单还须校验「原班已还原」——同单据 RESTORE_SHIFT 全部 SUCCESS。
        -- 需求模块三「写前校验:修改单校验原申请已取消+班次恢复」;此前 CANCEL 校验只管
        -- 付码取消,不管班次还原,若 M4 还原未完成就写新付码,会留下「新付码已写、原班
        -- 未恢复」中间态(原班仍 deletedsw=1 或需 S09B/C/D 先清空)。口径与 CANCEL 一致:
        --   按 DOC_NO 收敛(跨批次)、含异常一并阻断、无 RESTORE_SHIFT 的新增单不拦。
        SELECT COUNT(*),
               SUM(CASE WHEN NVL(EXCEPTION_FLAG, 'N') <> 'N' THEN 1 ELSE 0 END)
          INTO v_open_restore, v_excep_restore
          FROM LEAVE_DAILY_DETAIL
         WHERE DOC_NO = r.DOC_NO
           AND TASK_TYPE = PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
           AND STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS;
        IF v_open_restore > 0 THEN
          pr_log(r.DETAIL_ID, p_step_code, PKG_LEAVE_CONST.C_STATUS_PENDING,
                 p_batch_id, r.RETRY_COUNT,
                 '修改单:同单据原班还原未完成 ' || v_open_restore ||
                 ' 条(其中异常 ' || NVL(v_excep_restore, 0) ||
                 ' 条,P1-7班次恢复校验),本轮不领取', NULL, NULL);
          CONTINUE;   -- 保持 PENDING,等 RESTORE_SHIFT 全部 SUCCESS 后再写新付码
        END IF;

        -- 57 号:需求6.3 写前防重下沉到正式领取路径(生效闸)。
        -- 背景:原防重写在 sp_write_paycode(S13)③,但 S13 在 Process 中 Disabled,
        --   生效路径 S12(sp_claim)→M5 Link→S15(写后核对)从不走这段 → 防重从未生效。
        -- 判据与 sp_write_paycode③(:1470-1508)逐字一致:按承载付码当日去重合计
        --   已覆盖本次期望 → 已写过,直接 SUCCESS+IDEMPOTENT_SKIP,不置 PROCESSING,
        --   M5 Link(只取 PROCESSING)自然取不到,杜绝重复写卡。
        -- ⚠ 不走 sp_mark_result:它会派生 SHIFT_CUT 任务,若本单已写过则付码/班次
        --   早已处理,重复派生会造成重复扣班;这里只 UPDATE+pr_log,与 S13③ 同口径。
        v_vpay := pr_m5_verify_paycode(r.KRONOS_PAYCODE);
        SELECT COUNT(*), NVL(SUM(g.GRP_SEC), 0)
          INTO v_dup, v_dup_sec
          FROM (SELECT t.WFCTOTALID, MAX(t.TIMEINSECONDS) AS GRP_SEC
                  FROM vp_totals t
                 WHERE t.PERSONNUM = r.EMPLOYEE_NO
                   AND t.WFCTOTALID IS NOT NULL
                   AND t.APPLYDATE = TRUNC(r.LEAVE_DATE)
                   AND t.PAYCODENAME = v_vpay
                 GROUP BY t.WFCTOTALID) g;
        IF v_dup > 0 AND v_dup_sec + 60 >= ROUND(NVL(r.ACT_DURATION, 0) * 3600) THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 KRONOS_RECORD_ID = 'IDEMPOTENT_SKIP',
                 CALC_BASIS = NVL(CALC_BASIS || ';', '') ||
                              '写前防重:承载付码当日合计 ' || ROUND(v_dup_sec / 3600, 2) ||
                              'h 已覆盖本次 ' || ROUND(NVL(r.ACT_DURATION, 0), 2) || 'h(需求6.3)',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, p_step_code, PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 p_batch_id, r.RETRY_COUNT, NULL, 'IDEMPOTENT_SKIP',
                 '写前防重:承载付码当日已有 ' || v_dup || ' 次共 ' ||
                 ROUND(v_dup_sec / 3600, 2) || 'h,已覆盖本次,不写卡(需求6.3)');
          CONTINUE;   -- 不置 PROCESSING、不采基线、不计入领取数
        END IF;
      END IF;

      UPDATE LEAVE_DAILY_DETAIL
         SET STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING,
             UPDATED_TIME = SYSDATE
       WHERE DETAIL_ID = r.DETAIL_ID;

      -- M5 领取时记录写前基线(Kronos 侧当时已有的付码记录)
      IF v_step = C_STEP_M5 THEN
        pr_kronos_baseline(r.DETAIL_ID, r.EMPLOYEE_NO, r.LEAVE_DATE, r.KRONOS_PAYCODE);
      END IF;

      pr_log(r.DETAIL_ID, p_step_code, PKG_LEAVE_CONST.C_STATUS_PROCESSING,
             p_batch_id, r.RETRY_COUNT, NULL, NULL, '领取任务');
      v_last_id := r.DETAIL_ID;
      v_cnt := v_cnt + 1;
    END LOOP;
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_claim ' || p_step_code || ' 批次 ' || p_batch_id ||
                         ' 领取 ' || v_cnt || ' 条');
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      IF v_last_id IS NOT NULL THEN
        pr_log(v_last_id, p_step_code, PKG_LEAVE_CONST.C_STATUS_FAILED,
               p_batch_id, 0, SQLERRM);
      END IF;
      RAISE;
  END sp_claim;

  -- --------------------------------------------------------------------------
  -- sp_mark_result 实现:见包头注释
  -- --------------------------------------------------------------------------
  PROCEDURE sp_mark_result(p_detail_id        IN NUMBER,
                           p_step_code        IN VARCHAR2,
                           p_success          IN BOOLEAN,
                           p_err_msg          IN VARCHAR2 DEFAULT NULL,
                           p_kronos_record_id IN VARCHAR2 DEFAULT NULL,
                           p_api_response     IN VARCHAR2 DEFAULT NULL) IS
    v_d      LEAVE_DAILY_DETAIL%ROWTYPE;
    v_status VARCHAR2(20);
    v_retry  NUMBER;
    -- 班次快照须在 PL/SQL 中先求值:私有函数 pr_shift_snapshot 不能出现在静态 SQL 里(PLS-00231)
    v_shift_snapshot VARCHAR2(200);
    v_shift_src      VARCHAR2(100);   -- 快照来源,写日志便于排查(2026-11-11)
    v_cut_shift      VARCHAR2(200);   -- 同人同日 SHIFT_CUT 任务记录的切割前快照
  BEGIN
    SELECT * INTO v_d FROM LEAVE_DAILY_DETAIL WHERE DETAIL_ID = p_detail_id FOR UPDATE;

    -- 状态机守卫(2026-11-04 修正):SUCCESS 是终态,不允许被改写
    -- 背景:10/28 误判 SUCCESS 后,10/29 又被登记为 FAILED,状态在 SUCCESS/FAILED 之间跳动,
    --       导致同一明细的审计轨迹自相矛盾。SUCCESS 之后如需纠错,走 M7 补偿或人工。
    --       重复的成功登记也直接返回:否则会重复派生 SHIFT_CUT 任务,造成班次被重复删除。
    IF v_d.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
      pr_log(p_detail_id, p_step_code, PKG_LEAVE_CONST.C_STATUS_SUCCESS,
             v_d.BATCH_ID, v_d.RETRY_COUNT,
             CASE WHEN p_success
                  THEN '已SUCCESS,忽略重复成功登记(不重复派生后续任务)'
                  ELSE '已SUCCESS,拒绝登记失败(' || NVL(p_err_msg, '-') ||
                       ');如需纠错请走M7补偿或人工'
             END,
             v_d.KRONOS_RECORD_ID, p_api_response);
      COMMIT;
      RETURN;
    END IF;

    IF p_success THEN
      -- 需求9:成功 → SUCCESS,记录 Kronos 标识(需求6.4)
      UPDATE LEAVE_DAILY_DETAIL
         SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
             KRONOS_RECORD_ID = NVL(p_kronos_record_id, KRONOS_RECORD_ID),
             UPDATED_TIME = SYSDATE
       WHERE DETAIL_ID = p_detail_id;
      pr_log(p_detail_id, p_step_code, PKG_LEAVE_CONST.C_STATUS_SUCCESS,
             v_d.BATCH_ID, v_d.RETRY_COUNT, NULL,
             NVL(p_kronos_record_id, v_d.KRONOS_RECORD_ID), p_api_response);

      -- 需求6.5:写入付码成功 → 生成待处理班次任务(保存写入前班次快照,需求7.5)
      IF p_step_code = C_STEP_M5 AND v_d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE THEN
        -- SHIFT_BEFORE 现在统一存 SHIFTCODEID(数值文本),不再存中文班次名
        -- (AL32UTF8 库上 NVARCHAR2→VARCHAR2 转换会乱码,见 28.6 诊断)。
        v_shift_snapshot := pr_shift_snapshot(v_d.EMPLOYEE_NO, v_d.LEAVE_DATE);
        INSERT INTO LEAVE_DAILY_DETAIL
            (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
             TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE,
             ACT_START, ACT_END, ACT_DURATION,
             CALC_BASIS, SHIFT_BEFORE, STATUS)
        VALUES
            (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, v_d.BATCH_ID, v_d.DOC_NO, v_d.DOC_VERSION,
             v_d.EMPLOYEE_NO, v_d.LEAVE_DATE,
             PKG_LEAVE_CONST.C_TASK_SHIFT_CUT, v_d.ACTION_ORDER, v_d.KRONOS_PAYCODE,
             v_d.ACT_START, v_d.ACT_END, v_d.ACT_DURATION,
             '{"derive":"WRITE_PAYCODE成功派生班次切割任务(需求6.5)","src_detail":' || v_d.DETAIL_ID || '}',
             v_shift_snapshot,
             PKG_LEAVE_CONST.C_STATUS_PENDING);
      END IF;

      -- 需求5:取消付码成功 → 派生还原班次任务
      IF p_step_code = C_STEP_M3 AND v_d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE THEN
        -- 派生前回写(2026-11-04;2026-11-11 扩为四级取值链):
        -- SHIFT_BEFORE 必须是 SHIFTCODEID,M4 要插回的就是这一列。
        -- 原实现只取"此刻当前有效班次",前提是"付码刚删、班次尚未被删"。但取消请假时
        -- 班次通常早已被 M6 切割置 DELETEDSW=1,那一刻有效班次必然为空 → 派生的 M4
        -- 无原班次、全部转人工。现场实测(11123551/2026-10-26):当天两行排班
        -- deletedsw 均为 1(原班次 944119/type=1 与替换班次 1273257/type=4)。
        -- 因此按可靠性依次取值:
        --   ① 本明细 SHIFT_BEFORE(已是纯数字)
        --   ② 同人同日 SHIFT_CUT 任务的 SHIFT_BEFORE(切割前快照,最精确;2026-11-04
        --      之前的历史行存的是中文班次名,只接受纯数字)
        --   ③ 此刻当前有效班次 pr_shift_snapshot(deletedsw=0)
        --   ④ 当天已删的上班类型班次 pr_shift_deleted_snapshot(deletedsw=1 且 shifttypeid=1)
        -- 四级都取不到才是真的无法还原:写痕迹、转人工。
        IF v_d.SHIFT_BEFORE IS NOT NULL AND REGEXP_INSTR(v_d.SHIFT_BEFORE, '^[0-9]+$') > 0 THEN
          v_shift_snapshot := v_d.SHIFT_BEFORE;
          v_shift_src      := '本明细SHIFT_BEFORE';
        ELSE
          v_shift_snapshot := NULL;
          v_shift_src      := NULL;

          -- ② 切割前快照(同人同日班次切割任务记录的原班次)
          BEGIN
            SELECT MAX(SHIFT_BEFORE) INTO v_cut_shift
              FROM LEAVE_DAILY_DETAIL
             WHERE EMPLOYEE_NO = v_d.EMPLOYEE_NO
               AND TRUNC(LEAVE_DATE) = TRUNC(v_d.LEAVE_DATE)
               AND TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
               AND SHIFT_BEFORE IS NOT NULL
               AND REGEXP_INSTR(SHIFT_BEFORE, '^[0-9]+$') > 0;
            IF v_cut_shift IS NOT NULL AND REGEXP_INSTR(v_cut_shift, '^[0-9]+$') > 0 THEN
              v_shift_snapshot := v_cut_shift;
              v_shift_src      := 'SHIFT_CUT切割前快照';
            END IF;
          EXCEPTION
            WHEN OTHERS THEN
              v_shift_snapshot := NULL;   -- 取不到继续往下退,不阻断派生前回写
          END;

          -- ③ 此刻当前有效班次(班次尚未被切割的正常场景)
          IF v_shift_snapshot IS NULL THEN
            v_shift_snapshot := pr_shift_snapshot(v_d.EMPLOYEE_NO, v_d.LEAVE_DATE);
            IF v_shift_snapshot IS NOT NULL AND REGEXP_INSTR(v_shift_snapshot, '^[0-9]+$') > 0 THEN
              v_shift_src := '当前有效班次';
            ELSE
              v_shift_snapshot := NULL;
            END IF;
          END IF;

          -- ④ 当天已被删的上班类型班次(取消时班次已被切割的兜底)
          IF v_shift_snapshot IS NULL THEN
            v_shift_snapshot := pr_shift_deleted_snapshot(v_d.EMPLOYEE_NO, v_d.LEAVE_DATE, FALSE);
            IF v_shift_snapshot IS NOT NULL AND REGEXP_INSTR(v_shift_snapshot, '^[0-9]+$') > 0 THEN
              v_shift_src := '当天已删班次(deletedsw=1,shifttypeid=1)';
            ELSE
              v_shift_snapshot := NULL;
            END IF;
          END IF;

          IF v_shift_snapshot IS NOT NULL THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET SHIFT_BEFORE = v_shift_snapshot, UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = p_detail_id;
          END IF;
        END IF;

        IF v_shift_snapshot IS NULL THEN
          -- 四级都取不到:已删的班次再也认不出来。写一条可检索的痕迹,便于人工比对
          -- SHIFTASSIGNMNT。(sp_mark_result 没有 p_batch_id 参数,批次号取明细上的值)
          pr_log(p_detail_id, C_STEP_M3, PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 v_d.BATCH_ID, v_d.RETRY_COUNT, NULL, NULL,
                 '派生前回写失败:本明细/切割前快照/当前有效班次/已删班次四级均未取到,' ||
                 '派生 M4 将无原班次可还原,需人工核对 SHIFTASSIGNMNT');
        ELSE
          pr_log(p_detail_id, C_STEP_M3, PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 v_d.BATCH_ID, v_d.RETRY_COUNT, NULL, NULL,
                 '派生前回写 SHIFT_BEFORE=' || v_shift_snapshot || ' 来源=' || v_shift_src);
        END IF;
        -- REF_DETAIL_ID 指向本取消明细(2026-11-11 补):sp_restore_shift 用
        -- o.SHIFT_BEFORE 作 ORIG_SHIFT_BEFORE 的指认依据,而"取消前的班次"正是回写到
        -- 本行(取消明细)的这一列;不写 REF 则该指认恒为 NULL,"已在位但当天仍有已删
        -- 残留则改走插入"的补救分支永远不触发。
        INSERT INTO LEAVE_DAILY_DETAIL
            (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
             TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE, REF_DETAIL_ID,
             CALC_BASIS, SHIFT_BEFORE, STATUS)
        VALUES
            (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, v_d.BATCH_ID, v_d.DOC_NO, v_d.DOC_VERSION,
             v_d.EMPLOYEE_NO, v_d.LEAVE_DATE,
             PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT, v_d.ACTION_ORDER, v_d.KRONOS_PAYCODE,
             v_d.DETAIL_ID,
             '{"derive":"CANCEL_PAYCODE成功派生班次还原任务(需求5)","src_detail":' || v_d.DETAIL_ID || '}',
             v_shift_snapshot,
             PKG_LEAVE_CONST.C_STATUS_PENDING);
      END IF;
    ELSE
      -- 需求9:失败 → 重试次数 +1;未超限 RETRY,超限 FAILED
      v_retry := NVL(v_d.RETRY_COUNT, 0) + 1;
      IF v_retry >= PKG_LEAVE_CONST.C_RETRY_LIMIT THEN
        v_status := PKG_LEAVE_CONST.C_STATUS_FAILED;
      ELSE
        v_status := PKG_LEAVE_CONST.C_STATUS_RETRY;
      END IF;
      UPDATE LEAVE_DAILY_DETAIL
         SET STATUS = v_status,
             RETRY_COUNT = v_retry,
             UPDATED_TIME = SYSDATE,
             EXCEPTION_REASON = CASE
                                  WHEN v_status = PKG_LEAVE_CONST.C_STATUS_FAILED
                                    THEN NVL(EXCEPTION_REASON || ';', '') ||
                                         '重试超限(' || PKG_LEAVE_CONST.C_RETRY_LIMIT ||
                                         '次)转人工:' || p_err_msg
                                  ELSE EXCEPTION_REASON
                                END
       WHERE DETAIL_ID = p_detail_id;
      pr_log(p_detail_id, p_step_code, v_status,
             v_d.BATCH_ID, v_retry, p_err_msg, p_kronos_record_id, p_api_response);
    END IF;

    pkg_leave_parse.refresh_doc_status;   -- 需求7:随时按明细汇总刷新单据状态
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      pr_log(p_detail_id, p_step_code, PKG_LEAVE_CONST.C_STATUS_FAILED,
             NULL, 0, SQLERRM);
      RAISE;
  END sp_mark_result;

  -- --------------------------------------------------------------------------
  -- pr_verify_m5:核对单条 M5 明细是否真的写入 Kronos(需求6.6/需求9)
  -- 判定规则(2026-11-04 二次修订:加"次数必须=1"与"总量校验"):
  --   核心口径:
  --     * 承载付码 = pr_m5_verify_paycode(写入付码):级联年假的写入付码自身
  --       恒为 0 小时,小时只在派生付码上,必须按承载付码找。
  --     * 一个 WFCTOTALID = 一次付码发生;组内多行是同一段小时的多个报表
  --       维度投影,故取 MAX(TIMEINSECONDS) 而非 SUM(SUM 会把 8h 加成 56h)。
  --   判定三道闸,全部通过才判 SUCCESS:
  --   闸1) 新发生次数必须恰好 = 1。
  --        > 1 → 判 RETRY "重复写入 N 次"。
  --        依据:2026-11-04 实测 BTEST_M5V2/5144,基线后出现 2 个新发生
  --        (815819609 + 815819610),每人每天 8h 变成 16h,而旧逻辑只看
  --        MAX=28800 就判了 SUCCESS —— 这是真实发生过的误判。
  --   闸2) 该次新发生的 MAX 时长 = ACT_DURATION×3600(容差 60 秒)。
  --   闸3) 承载付码"去重后总量" = 期望值。
  --        (按 WFCTOTALID 分组取 MAX 后求和,与基线 TOTAL_SECONDS 同口径)
  --        作用:拦住"重建 + 未重复"时单次时长对但总量翻倍的场景;
  --        也拦住多个旧发生叠加导致实际已超额的情况。
  --   无基线(采集失败)→ 降级:承载付码存在且单次 MAX ≥ 期望,
  --       标注降级核对交 M7 复核(降级路径同样受"次数"启发,但不硬拦,
  --       因无基线时无法区分新旧发生)。
  -- 出参:p_ok 是否确认成功;p_reason 判定依据/失败原因;p_verify 核对指纹
  -- --------------------------------------------------------------------------
  PROCEDURE pr_verify_m5(p_detail_id   IN  NUMBER,
                         p_employee_no IN  VARCHAR2,
                         p_leave_date  IN  DATE,
                         p_paycode     IN  VARCHAR2,
                         p_hours       IN  NUMBER,
                         p_base_ids    IN  VARCHAR2,
                         p_base_sec    IN  NUMBER,
                         p_ok          OUT BOOLEAN,
                         p_reason      OUT VARCHAR2,
                         p_verify      OUT VARCHAR2,
                         p_can_retry   OUT BOOLEAN) IS
    v_expect  NUMBER;
    v_vpay    VARCHAR2(100);
    v_new_cnt NUMBER := 0;
    v_new_max NUMBER := 0;
    v_all_cnt NUMBER := 0;
    v_all_max NUMBER := 0;
    v_all_sum NUMBER := 0;   -- 承载付码去重后总量(各 WFCTOTALID 的 MAX 之和)
  BEGIN
    p_ok        := FALSE;
    p_can_retry := FALSE;
    v_expect    := ROUND(NVL(p_hours, 0) * 3600);
    v_vpay      := pr_m5_verify_paycode(p_paycode);

    -- 2026-11-04 修订:按 Kronos Timecards 的实际语义取数。
    --   UI 上一次合法写入会显示两行:
    --     CN-LV AL Cas 年假级联  数量 8   ← 写入付码(申请数量)
    --     CN-LV-AL年假           数量 8   ← 承载付码(实际计入工时)
    --   但在 vp_totals 里,写入付码 TIMEINSECONDS=0、承载付码=28800。
    --   因此:
    --     * 取数范围 = 写入付码 ∪ 承载付码(两者都要,单看任一侧都会漏);
    --     * 一个 WFCTOTALID = 一次付码发生,组内多行是同一数量的报表投影,
    --       取 MAX 而非 SUM;
    --     * 父与承载各自有独立的 WFCTOTALID,故一次写入会带来 2 个发生,
    --       但只有承载付码那个带小时数 → 用"承载侧发生数"判断写了几次,
    --       用"承载侧去重合计"判断总时长,均不把父付码计入。
    -- IN_BASE 标记该发生是否已在基线快照中(基线记的是 WFCTOTALID 集合)。
    -- 注意:p_base_ids 为 NULL 时 ',' || '' || ',' = ',,' 不含任何 ID,
    --       所有发生都会标为 'N';此分支下核对走降级路径,不使用 NEW_* 值。
    SELECT COUNT(*),
           NVL(SUM(CASE WHEN g.IN_BASE = 'N' THEN 1 ELSE 0 END), 0),
           NVL(MAX(g.GRP_MAX), 0),
           NVL(MAX(CASE WHEN g.IN_BASE = 'N' THEN g.GRP_MAX END), 0),
           NVL(SUM(g.GRP_MAX), 0)
      INTO v_all_cnt, v_new_cnt, v_all_max, v_new_max, v_all_sum
      FROM (SELECT t.WFCTOTALID,
                   MAX(t.TIMEINSECONDS) AS GRP_MAX,
                   CASE WHEN INSTR(',' || NVL(p_base_ids, '') || ',',
                                   ',' || TO_CHAR(t.WFCTOTALID) || ',') > 0
                        THEN 'Y' ELSE 'N' END AS IN_BASE
              FROM vp_totals t
             WHERE t.PERSONNUM = p_employee_no
               AND TRUNC(t.APPLYDATE) = TRUNC(p_leave_date)
               AND t.PAYCODENAME = v_vpay          -- 只看承载付码(带小时数的一侧)
             GROUP BY t.WFCTOTALID) g;

    IF p_base_ids IS NOT NULL THEN
      p_verify := 'VPAY=' || NVL(v_vpay, 'NULL') ||
                  ';BASE_CNT=' || (LENGTH(p_base_ids) - LENGTH(REPLACE(p_base_ids, ',', '')) + 1) ||
                  ';ALL_CNT=' || v_all_cnt ||
                  ';NEW_CNT=' || v_new_cnt || ';NEW_MAX_SEC=' || v_new_max ||
                  ';ALL_MAX_SEC=' || v_all_max ||
                  ';ALL_SUM_SEC=' || v_all_sum ||
                  ';EXPECT_SEC=' || v_expect;

      -- 闸1:承载付码的新发生必须恰好为 1(对应 UI 上"承载付码那一行只应出现一次")
      --      注意:此处统计的是承载付码侧,不含父付码。
      --      一次合法写入 = 父发生 1 个 + 承载发生 1 个,数量上另算;
      --      若父付码与承载付码数量不一致,说明写入本身异常,由闸3 兜住。
      IF v_new_cnt > 1 THEN
        p_reason := '重复写入:' || v_new_cnt || ' 次新承载发生(承载付码 ' ||
                    v_vpay || '),应仅 1 次;单次 ' ||
                    ROUND(v_new_max / 3600, 2) || 'h,当前合计 ' ||
                    ROUND(v_all_sum / 3600, 2) || 'h,期望 ' ||
                    ROUND(v_expect / 3600, 2) || 'h';
      ELSIF v_new_cnt = 0 THEN
        -- 2026-11-18:NEW_CNT=0 表示新发生可能尚未落进 vp_totals(异步延迟),
        -- 标可重试交 sp_after_kni_write 整批等待后重核;其余失败分支判定确定,不重试。
        p_can_retry := TRUE;
        IF v_all_cnt = 0 THEN
          p_reason := 'Kronos 中无承载付码 "' || v_vpay || '" 记录,判定未写入';
        ELSE
          p_reason := '承载付码 "' || v_vpay || '" 无新发生(WFCTOTALID 均在基线内),判定未写入';
        END IF;
      -- 闸2:单次时长必须匹配
      ELSIF ABS(v_new_max - v_expect) > 60 THEN
        p_reason := '出现新付码发生但时长不符:实测 ' ||
                    ROUND(v_new_max / 3600, 2) || 'h,期望 ' ||
                    ROUND(v_expect / 3600, 2) || 'h(可能余额不足或部分写入)';
      -- 闸3:承载付码去重后"当日合计"必须等于期望
      --      这正是 UI 上该付码当天数量之和。8:00 组 8h + 8:15 组 8h = 16h
      --      ≠ 期望 8h → 判失败,与人工看 Timecards 的结论一致。
      ELSIF ABS(v_all_sum - v_expect) > 60 THEN
        p_reason := '当日该付码数量合计不符:当前 ' || ROUND(v_all_sum / 3600, 2) ||
                    'h,期望 ' || ROUND(v_expect / 3600, 2) ||
                    'h(单次时长虽对,但当天该付码总量与申请不一致,疑似历史残留或重复申请)';
      ELSE
        p_ok     := TRUE;
        p_reason := '承载付码新增 1 次且当日合计相符(' || v_vpay || '):' ||
                    ROUND(v_all_sum / 3600, 2) || 'h';
      END IF;
    ELSE
      -- 无基线:降级核对,要求承载付码存在且某次发生时长不少于期望
      -- 注:无基线时无法区分新旧发生,故不强制"次数=1",交 M7 复核
      p_verify := 'NO_BASELINE(降级);VPAY=' || NVL(v_vpay, 'NULL') ||
                  ';ALL_CNT=' || v_all_cnt ||
                  ';ALL_MAX_SEC=' || v_all_max ||
                  ';ALL_SUM_SEC=' || v_all_sum || ';EXPECT_SEC=' || v_expect;
      IF v_all_cnt = 0 THEN
        -- 2026-11-18:无基线且查不到承载付码,最常见是首次写入后 XML API
        -- 异步落库未进 vp_totals(界面 Timecards 可见但视图滞后)。标可重试,
        -- 交 sp_after_kni_write 等待后重核;等待后仍为 0 才按原逻辑判 RETRY。
        -- 生产首次写入(无历史基线)走的就是本分支,漏标会让轮询完全失效。
        p_can_retry := TRUE;
        p_reason := '降级核对(无基线):Kronos 中无承载付码 "' || v_vpay || '" 记录';
      ELSIF v_all_sum - 60 > v_expect THEN
        -- 总量已超出期望:即使单次时长够,也不判成功(可能已有多余记录)
        p_reason := '降级核对总量超额:当前合计 ' || ROUND(v_all_sum / 3600, 2) ||
                    'h,期望 ' || ROUND(v_expect / 3600, 2) ||
                    'h,疑似重复或历史残留,转 M7 人工复核';
      ELSIF v_all_max + 60 >= v_expect THEN
        p_ok     := TRUE;
        p_reason := '降级核对通过(无基线):实测 ' || ROUND(v_all_max / 3600, 2) ||
                    'h,期望 ' || ROUND(v_expect / 3600, 2) || 'h';
      ELSE
        p_reason := '降级核对时长不足:实测 ' || ROUND(v_all_max / 3600, 2) ||
                    'h,期望 ' || ROUND(v_expect / 3600, 2) || 'h';
      END IF;
    END IF;

    UPDATE LEAVE_DAILY_DETAIL
       SET M5_VERIFY_RESULT = SUBSTR(p_verify || ';' || p_reason, 1, 500)
     WHERE DETAIL_ID = p_detail_id;
  EXCEPTION
    WHEN OTHERS THEN
      p_ok        := FALSE;
      p_can_retry := FALSE;
      p_reason := '核对过程异常:' || SQLERRM;
      p_verify := 'ERROR:' || SQLERRM;
  END pr_verify_m5;

  -- --------------------------------------------------------------------------
  -- sp_after_kni_write 实现:KNI 写卡后按 vp_totals 增量核对实际结果
  -- 修正(2026-11-04):原实现仅按"存在同人同日同付码"判定成功,
  --   10/28 实测在 Kronos 拒绝(WTK-08244 / 调休余额透支)时误判 SUCCESS。
  --   现要求出现基线外的新记录且时长匹配,详见 pr_verify_m5。
  -- 2026-11-18 轮询改造:KNI 返回时 XML API 异步落库可能未完成(1~2 分钟),
  --   立即核对会把"新发生尚未进 vp_totals"(NEW_CNT=0)误判为未写入转 RETRY。
  --   现仅对 p_can_retry=TRUE 的明细整批等待后重核,最多 C_VERIFY_ROUND 轮;
  --   等待是整批共享(不是每条各等一次),且只重查视图,【不重发 XML、不重复写库】。
  --   闸2/闸3/重复写入/无基线等确定失败不重试,判定口径完全不变。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_after_kni_write(p_batch_id IN VARCHAR2) IS
    -- 2026-11-18:TKCSOWNER 无 DBMS_LOCK.EXECUTE 权限,且不允许新授权。
    -- 改用项目现成的 PRC_VIVO_DELAY_1M(旧 KNI Link 的 :stop 一直在调,
    -- 同账号裸名可解析;它是别人 schema 下已编译的过程,定义者权限 →
    -- 内部即使用 DBMS_LOCK 也不需要本账号授权),延时约 60 秒。
    C_VERIFY_ROUND CONSTANT NUMBER := 3;    -- 最多核对轮数(含首轮)→ 最多等 2×60=120 秒
    v_ok          BOOLEAN;
    v_reason      VARCHAR2(1000);
    v_verify      VARCHAR2(1000);
    v_can_retry   BOOLEAN;
    v_round       NUMBER := 0;
    v_pending     NUMBER := 0;
    TYPE t_decided_tab IS TABLE OF BOOLEAN INDEX BY PLS_INTEGER;
    v_decided     t_decided_tab;
    CURSOR c_kni_write IS
      SELECT DETAIL_ID, EMPLOYEE_NO, KRONOS_PAYCODE, LEAVE_DATE,
             ACT_DURATION, M5_BASELINE_IDS, M5_BASELINE_TIME
        FROM LEAVE_DAILY_DETAIL
       WHERE BATCH_ID = p_batch_id
         AND TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
         AND STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND EXCEPTION_FLAG = 'N'
       ORDER BY EMPLOYEE_NO, LEAVE_DATE, ACTION_ORDER, DETAIL_ID
       FOR UPDATE SKIP LOCKED;
    TYPE t_kni_write_tab IS TABLE OF c_kni_write%ROWTYPE;
    v_rows t_kni_write_tab;
    v_ok_cnt   NUMBER := 0;
    v_fail_cnt NUMBER := 0;
  BEGIN
    -- 先完整取出再处理:sp_mark_result 会提交,不能在游标循环内边 FETCH 边提交
    OPEN c_kni_write;
    FETCH c_kni_write BULK COLLECT INTO v_rows;
    CLOSE c_kni_write;

    IF v_rows.COUNT > 0 THEN
      FOR i IN 1 .. v_rows.COUNT LOOP
        v_decided(i) := FALSE;
      END LOOP;

      WHILE v_round < C_VERIFY_ROUND LOOP
        v_round   := v_round + 1;
        v_pending := 0;

        FOR i IN 1 .. v_rows.COUNT LOOP
          CONTINUE WHEN v_decided(i);   -- 已判定(成功/确定失败)的不再参与后续轮

          BEGIN
            pr_verify_m5(v_rows(i).DETAIL_ID,
                         v_rows(i).EMPLOYEE_NO,
                         v_rows(i).LEAVE_DATE,
                         v_rows(i).KRONOS_PAYCODE,
                         v_rows(i).ACT_DURATION,
                         v_rows(i).M5_BASELINE_IDS,
                         v_rows(i).M5_BASELINE_TIME,
                         v_ok, v_reason, v_verify, v_can_retry);

            IF v_ok THEN
              v_decided(i) := TRUE;
              v_ok_cnt := v_ok_cnt + 1;
              sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M5, TRUE, NULL,
                             'KNI-' || v_rows(i).DETAIL_ID,
                             SUBSTR(v_verify || ';' || v_reason, 1, 500));
            ELSIF v_can_retry AND v_round < C_VERIFY_ROUND THEN
              -- 新发生可能还在落库:本轮不判成败、不写状态,留到下一轮重核
              v_pending := v_pending + 1;
            ELSE
              -- 确定失败(或已到最后一轮仍核不到):按原逻辑转 RETRY
              v_decided(i) := TRUE;
              v_fail_cnt := v_fail_cnt + 1;
              sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M5, FALSE,
                             v_reason,
                             NULL, SUBSTR(v_verify, 1, 500));
            END IF;
          EXCEPTION
            WHEN OTHERS THEN
              v_decided(i) := TRUE;
              pr_log(v_rows(i).DETAIL_ID, C_STEP_M5, PKG_LEAVE_CONST.C_STATUS_FAILED,
                     p_batch_id, 0, SQLERRM);
              RAISE;
          END;
        END LOOP;

        EXIT WHEN v_pending = 0;   -- 没有待落库明细,无需再等
        IF v_round < C_VERIFY_ROUND THEN
          PRC_VIVO_DELAY_1M;       -- 复用项目现成延时过程(约 60 秒),无需 DBMS_LOCK 权限
        END IF;
      END LOOP;
    END IF;

    pkg_leave_parse.refresh_doc_status;

    DBMS_OUTPUT.PUT_LINE('sp_after_kni_write 批次 ' || p_batch_id ||
                         ': 核对 ' || v_round || ' 轮, 确认成功 ' || v_ok_cnt ||
                         ' 条, 未确认 ' || v_fail_cnt || ' 条');
  EXCEPTION
    WHEN OTHERS THEN
      IF c_kni_write%ISOPEN THEN
        CLOSE c_kni_write;
      END IF;
      ROLLBACK;
      RAISE;
  END sp_after_kni_write;

  -- --------------------------------------------------------------------------
  -- sp_write_paycode 实现:见包头注释(需求6)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_write_paycode(p_batch_id IN VARCHAR2) IS
    CURSOR c_write IS
      SELECT d.*
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER;
    v_open_cancel  NUMBER;
    v_excep_cancel NUMBER;   -- 2026-11-11:同单据未完成的取消任务中,被标异常的条数
    v_open_restore  NUMBER;  -- 60号/P1-7:同单据未 SUCCESS 的原班还原任务数(含异常)
    v_excep_restore NUMBER;
    v_same_day_open NUMBER;
    v_dup         NUMBER;
    v_dup_sec     NUMBER;
    v_vpay        VARCHAR2(100);
    v_ok          BOOLEAN;
    v_resp        CLOB;
    v_rec         VARCHAR2(200);
    v_env         CLOB;
    v_display_time VARCHAR2(5);
    v_amount       VARCHAR2(20);
    TYPE t_write_tab IS TABLE OF c_write%ROWTYPE;
    v_write_rows t_write_tab;
  BEGIN
    -- 先取完再关闭:循环体内 sp_mark_result / pr_log 会提交,
    -- 带 FOR UPDATE 的游标提交后失效(ORA-01002)。
    OPEN c_write;
    FETCH c_write BULK COLLECT INTO v_write_rows;
    CLOSE c_write;

    FOR i IN 1 .. NVL(v_write_rows.COUNT, 0) LOOP
      DECLARE
        r c_write%ROWTYPE := v_write_rows(i);
      BEGIN
        -- ① 需求6.1:写前校验解析状态(异常明细不执行)
        IF r.EXCEPTION_FLAG <> 'N' THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M5, FALSE,
                         '解析阶段已标记异常:' || r.EXCEPTION_REASON, NULL, NULL);
          CONTINUE;
        END IF;

        -- ②a 需求7.3/设计4.3:同人同日串行——同一员工同一天只要还有未完成的
        --     写/删任务,本轮不写(退回待处理)。否则"先写入后取消"的场景里 M5 会
        --     抢在 M3 之前再写一次,当天变成 16h(2026-11-04 真实发生过)。
        SELECT COUNT(*) INTO v_same_day_open
          FROM LEAVE_DAILY_DETAIL
         WHERE EMPLOYEE_NO = r.EMPLOYEE_NO
           AND LEAVE_DATE  = r.LEAVE_DATE
           AND DETAIL_ID  <> r.DETAIL_ID
           -- 2026-11-19:与 sp_delete_paycode 的 v_busy 同口径,排除同单据。
           --   同一修改单的取消侧/新增侧是同一业务链有序对,不互为并发任务。
           AND NVL(DOC_NO, '~') <> NVL(r.DOC_NO, '~')
           AND EXCEPTION_FLAG = 'N'
           AND TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                             PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
           AND STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                          PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                          PKG_LEAVE_CONST.C_STATUS_RETRY);
        IF v_same_day_open > 0 THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_PENDING,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M5, PKG_LEAVE_CONST.C_STATUS_PENDING,
                 p_batch_id, r.RETRY_COUNT,
                 '同人同日还有 ' || v_same_day_open || ' 条未完成的写/删任务(需求7.3 串行),退回待处理',
                 NULL, NULL);
          CONTINUE;
        END IF;

        -- ② 需求6.2:修改单须校验原申请已完成取消(同单据取消任务全部 SUCCESS)
        -- 2026-11-11 修复(README 静态自查遗留第 8 条):原实现带
        --   EXCEPTION_FLAG='N',M2 标为异常的取消任务会被忽略 —— "原申请其实还没
        --   撤掉"却继续写入,留下先写后撤 / 双份付码的中间态。异常取消同样属于
        --   未完成的取消,必须一并阻断;异常条数单独写进日志,便于转人工定位。
        --   注意:只按同单据(DOC_NO)收敛,不改 ②a 的同人同日串行守卫口径,
        --   避免异常明细长期 PENDING 把该员工整天的写入全部卡死。
        SELECT COUNT(*),
               SUM(CASE WHEN NVL(EXCEPTION_FLAG, 'N') <> 'N' THEN 1 ELSE 0 END)
          INTO v_open_cancel, v_excep_cancel
          FROM LEAVE_DAILY_DETAIL
         WHERE DOC_NO = r.DOC_NO
           AND TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
           AND STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS;
        IF v_open_cancel > 0 THEN
          -- 退回待处理,等取消任务完成后再写,避免先写后撤的中间态
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_PENDING,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M5, PKG_LEAVE_CONST.C_STATUS_PENDING,
                 p_batch_id, r.RETRY_COUNT,
                 '修改单:同单据取消任务未完成 ' || v_open_cancel || ' 条(其中异常 ' ||
                 NVL(v_excep_cancel, 0) || ' 条,需求6.2),退回待处理', NULL, NULL);
          CONTINUE;
        END IF;

        -- ②b 60号/P1-7:修改单还须校验「原班已还原」——同单据 RESTORE_SHIFT 全部 SUCCESS。
        --   口径与 sp_claim 生效闸逐字一致:按 DOC_NO 收敛(跨批次)、含异常一并阻断、
        --   无 RESTORE_SHIFT 的新增单不拦。缺这道闸会留下「新付码已写、原班未恢复」中间态。
        SELECT COUNT(*),
               SUM(CASE WHEN NVL(EXCEPTION_FLAG, 'N') <> 'N' THEN 1 ELSE 0 END)
          INTO v_open_restore, v_excep_restore
          FROM LEAVE_DAILY_DETAIL
         WHERE DOC_NO = r.DOC_NO
           AND TASK_TYPE = PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
           AND STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS;
        IF v_open_restore > 0 THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_PENDING,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M5, PKG_LEAVE_CONST.C_STATUS_PENDING,
                 p_batch_id, r.RETRY_COUNT,
                 '修改单:同单据原班还原未完成 ' || v_open_restore || ' 条(其中异常 ' ||
                 NVL(v_excep_restore, 0) || ' 条,P1-7班次恢复校验),退回待处理', NULL, NULL);
          CONTINUE;
        END IF;

        -- ③ 需求6.3:防重——同人同日同付码"已经写满"才幂等跳过
        -- 2026-11-04 修正两处(原实现会把未写入的待办静默标成功):
        --   a) 按真实付码取数:67号起明细付码即 M2 选好的真实承载付码(无级联),
        --      直接按明细.KRONOS_PAYCODE 比对即可,无需 WRITE→VERIFY 转换。
        --   b) "存在"不等于"已写满":Kronos 里可能只有本单的一小部分(或历史
        --      残留),按存在即跳过会把剩下的量吞掉。改为按 WFCTOTALID 去重后的
        --      当日合计 ≥ 本次期望才跳过;不足 → 不跳过,交给写后核对判"合计不符"。
        --     私有函数不能出现在静态 SQL 里(PLS-00231),先算到变量再带入。
        v_vpay := pr_m5_verify_paycode(r.KRONOS_PAYCODE);
        SELECT COUNT(*), NVL(SUM(g.GRP_SEC), 0)
          INTO v_dup, v_dup_sec
          FROM (SELECT t.WFCTOTALID, MAX(t.TIMEINSECONDS) AS GRP_SEC
                  FROM vp_totals t
                 WHERE t.PERSONNUM = r.EMPLOYEE_NO
                   AND t.WFCTOTALID IS NOT NULL
                   AND t.APPLYDATE = TRUNC(r.LEAVE_DATE)
                   AND t.PAYCODENAME = v_vpay
                 GROUP BY t.WFCTOTALID) g;
        IF v_dup > 0 AND v_dup_sec + 60 >= ROUND(NVL(r.ACT_DURATION, 0) * 3600) THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 KRONOS_RECORD_ID = 'IDEMPOTENT_SKIP',
                 CALC_BASIS = NVL(CALC_BASIS || ';', '') ||
                              '幂等跳过:承载付码当日合计 ' || ROUND(v_dup_sec / 3600, 2) ||
                              'h 已覆盖本次 ' || ROUND(NVL(r.ACT_DURATION, 0), 2) || 'h(需求6.3)',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M5, PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 p_batch_id, r.RETRY_COUNT, NULL, 'IDEMPOTENT_SKIP',
                 '承载付码当日已有 ' || v_dup || ' 次发生共 ' || ROUND(v_dup_sec / 3600, 2) ||
                 'h,已覆盖本次,幂等跳过');
          CONTINUE;
        END IF;
        IF v_dup > 0 THEN
          pr_log(r.DETAIL_ID, C_STEP_M5, PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                 p_batch_id, r.RETRY_COUNT, NULL, NULL,
                 '当日已有承载发生 ' || v_dup || ' 次共 ' || ROUND(v_dup_sec / 3600, 2) ||
                 'h,未达本次期望,不跳过(写后核对将判合计是否相符)');
        END IF;

        -- ④ 需求6.3:组装 SchedulePayCodeEdit 报文
        v_display_time := TO_CHAR(r.ACT_START, 'HH24:MI');
        v_amount := TRIM(TO_CHAR(NVL(r.ACT_DURATION, 0), '9990.99'));
        v_env := pr_build_paycode_xml(r.EMPLOYEE_NO, r.KRONOS_PAYCODE,
                                      r.LEAVE_DATE, v_display_time, v_amount);
        -- ⑤ 调用集成点
        api_post_envelope(v_env, v_ok, v_resp, v_rec);
        -- ⑥ 需求6.6:按明细登记结果(部分失败仅失败明细进重试)
        IF v_ok THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M5, TRUE, NULL, v_rec,
                         DBMS_LOB.SUBSTR(v_resp, 1000));
        ELSE
          sp_mark_result(r.DETAIL_ID, C_STEP_M5, FALSE,
                         DBMS_LOB.SUBSTR(v_resp, 1000), NULL, NULL);
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M5, FALSE, SQLERRM, NULL, NULL);
      END;
    END LOOP;

    pkg_leave_parse.refresh_doc_status;
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_write_paycode;

  -- --------------------------------------------------------------------------
  -- sp_delete_paycode 实现:见包头注释(需求4)
  -- 2026-11-04 重写。原实现的两个问题:
  --   ① 报文用 DeleteScheduleItems + DateSpan,按"人+日期+付码"删除,会把当天
  --      同一付码的所有发生一并删掉(含人工维护),违反需求4.2;
  --      KNI 侧改为 Action=RemoveScheduleItems + QueryDateSpan(单日) +
  --      ScheduleItems.SchedulePayCodeEdit(DisplayTime 精确定位一次发生)。
  --      2026-11-11 更正:IsDeleted 在 WFC8.1 XSD 中是 Output_only 只读字段,
  --      不能用 AddScheduleItems + IsDeleted=true 发起删除(见取数 SQL 头注释)。
  --      (取数 SQL 见 M3DeletePayCode_取数SQL.sql)。
  --   ② 原实现直接调 api_post_envelope(恒失败)并自行判成败,与 M5 的
  --      "执行 → 事后按 vp_totals 核对"范式不一致;现在拆成两段:
  --        本过程:定位目标发生 + 记基线 + 置 PROCESSING(不含任何判定);
  --        sp_after_kni_delete:KNI 执行后按基线核对,才判 SUCCESS/派生 M4。
  --      这样 M3 和 M5 的成败判据只来自库内实测数据,不依赖 KNI 返回。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_delete_paycode(p_batch_id IN VARCHAR2) IS
    CURSOR c_target IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.KRONOS_PAYCODE,
             d.ACT_START, d.ACT_DURATION, d.RETRY_COUNT, d.DOC_NO,
             o.DETAIL_ID      AS ORIG_ID,
             o.KRONOS_PAYCODE AS ORIG_PAYCODE,
             o.ACT_START      AS ORIG_START,
             o.ACT_DURATION   AS ORIG_DURATION,
             o.KRONOS_RECORD_ID AS ORIG_RECORD_ID
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_DAILY_DETAIL o
               ON o.DETAIL_ID = d.REF_DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
         AND d.STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                          PKG_LEAVE_CONST.C_STATUS_RETRY)
         AND d.EXCEPTION_FLAG = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID
       FOR UPDATE OF d.STATUS SKIP LOCKED;
    -- 2026-11-04 修正(ORA-01002 fetch out of sequence):
    --   原实现用 FOR r IN c_target 边遍历边 UPDATE/DELETE 同一张表,并在循环体内
    --   调 sp_mark_result / pr_log,后者会 COMMIT。带 FOR UPDATE 的游标一旦提交
    --   就失效,BULK COLLECT 后立即 CLOSE 再循环可彻底避免(与 sp_after_kni_write 一致)。
    TYPE t_target_tab IS TABLE OF c_target%ROWTYPE;
    v_targets t_target_tab;
    v_wpay   VARCHAR2(100);
    v_start  DATE;
    v_wtid   NUMBER;    -- 相邻已成功明细条数,用于"疑似 KNI 已删"判定
    v_busy   NUMBER;    -- 同人同日未完成写/删任务条数(需求7.3 串行)
    v_state  VARCHAR2(30);
    v_wft    VARCHAR2(4000);
    v_item   VARCHAR2(4000);
    v_tm     VARCHAR2(5);
    v_base   VARCHAR2(4000);
    v_bsec   NUMBER;
    v_base_cnt NUMBER;
  BEGIN
    -- 先完整取出并关闭游标(见上方 ORA-01002 说明),再逐条处理
    OPEN c_target;
    FETCH c_target BULK COLLECT INTO v_targets;
    CLOSE c_target;

    IF v_targets.COUNT = 0 THEN
      -- 只能用 DBMS_OUTPUT:LEAVE_PROCESS_LOG 的 DETAIL_ID 有外键,不能挂 NULL
      DBMS_OUTPUT.PUT_LINE('sp_delete_paycode 批次 ' || p_batch_id ||
                           ': 无可领取的取消明细(PENDING/RETRY 为 0)');
    END IF;

    FOR i IN 1 .. NVL(v_targets.COUNT, 0) LOOP
      DECLARE
        r c_target%ROWTYPE := v_targets(i);
      BEGIN
        -- ① 定位"本次要撤销的那一次发生":优先用原明细的实际时段;
        --    原明细缺失时退回取消明细自身的时段(M2 会从原明细复制)
        v_wpay  := NVL(r.ORIG_PAYCODE, r.KRONOS_PAYCODE);
        v_start := NVL(r.ORIG_START, r.ACT_START);

        -- 需求7.3/设计4.3:同一员工同一天的任务串行——同一人同一天只要还有
        -- 未完成的其它写/删任务,本条就再放一轮,避免"写"与"删"交错把当天的
        -- 付码序号(WFCTOTALID)洗掉,导致后面按发生时刻也定位不到。
        SELECT COUNT(*) INTO v_busy
          FROM LEAVE_DAILY_DETAIL
         WHERE EMPLOYEE_NO = r.EMPLOYEE_NO
           AND LEAVE_DATE  = r.LEAVE_DATE
           AND DETAIL_ID  <> r.DETAIL_ID
           -- 2026-11-19 修复同日修改单死锁:同一修改单的取消侧(ORDER=1)与新增侧
           --   (ORDER=2)是同一条业务链上的有序对,先后由 Step 顺序 + 需求6.2 闸门
           --   保证,不能互为"未完成并发任务"互相卡住(否则 S06 看到新增侧 PENDING
           --   就跳过取消侧,sp_claim('M5') 又因取消侧未 SUCCESS 拒领新增侧,双向死锁)。
           --   跨单据(真正两个独立申请)的同人同日串行保护保持不变。
           AND NVL(DOC_NO, '~') <> NVL(r.DOC_NO, '~')
           AND EXCEPTION_FLAG = 'N'
           AND TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                             PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
           AND STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                          PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                          PKG_LEAVE_CONST.C_STATUS_RETRY);
        IF v_busy > 0 THEN
          pr_log(r.DETAIL_ID, C_STEP_M3, PKG_LEAVE_CONST.C_STATUS_PENDING,
                 p_batch_id, r.RETRY_COUNT,
                 '同人同日还有 ' || v_busy || ' 条未完成的写/删任务(需求7.3 串行),本轮不执行', NULL, NULL);
          CONTINUE;
        END IF;

        pr_m3_resolve(r.EMPLOYEE_NO, r.LEAVE_DATE, v_wpay, v_start,
                      TRUE, v_wft, v_item, v_tm, v_base, v_bsec, v_state);

        -- ② 该笔写入在本地从未经过 M5 核对(或已幂等跳过)→ vp_totals 本来就可能
        --    没有对应发生。此时按幂等成功处理,派生 M4 还原班次,班次交 M4 核对。
        IF v_state = 'NOT_FOUND'
           AND (r.ORIG_ID IS NULL
                OR NVL(r.ORIG_RECORD_ID, 'X') = 'IDEMPOTENT_SKIP') THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M3, TRUE, NULL,
                         'IDEMPOTENT_NOTHING_' || r.DETAIL_ID,
                         '原写入未经过M5核对(或已幂等跳过),Kronos 无对应发生,无付码需撤销');
          CONTINUE;
        END IF;

        -- ③ 目标当天没有该付码发生:只有"同员工相邻的上一条 WRITE_PAYCODE 已
        --    SUCCESS"才认为是"KNI 已删、核对未做"的续跑场景,其余转人工。
        IF v_state = 'NOT_FOUND' THEN
          SELECT COUNT(*) INTO v_wtid
            FROM LEAVE_DAILY_DETAIL s
           WHERE s.EMPLOYEE_NO = r.EMPLOYEE_NO
             AND s.LEAVE_DATE  = r.LEAVE_DATE
             AND s.STATUS      = PKG_LEAVE_CONST.C_STATUS_SUCCESS
             AND s.DETAIL_ID   < r.DETAIL_ID
             AND (s.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                  OR s.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
             -- 原明细自身 SUCCESS 不算证据:它恰好也 SUCCESS、又恰好编号更小,
             -- 否则"从未写过"会被误判成"已删"
             AND NVL(s.DETAIL_ID, 0) <> NVL(r.ORIG_ID, -1);
          IF v_wtid > 0 THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET M3_TARGET_IDS    = NULL,
                   M3_TARGET_TIME   = NULL,
                   M3_BASELINE_IDS  = NULL,
                   M3_BASELINE_SUM  = 0,
                   M3_VERIFY_RESULT = 'M3V=NO_TARGET;SUSPECT_ALREADY_DELETED',
                   STATUS           = PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                   UPDATED_TIME     = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log(r.DETAIL_ID, C_STEP_M3, PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                   p_batch_id, r.RETRY_COUNT,
                   '当日已无该付码发生,且同员工相邻明细已 SUCCESS:疑似 KNI 已删待核对', NULL, NULL);
            CONTINUE;
          END IF;
        END IF;

        IF v_state <> 'OK' THEN
          -- 失败原因要同时落到明细上(EXCEPTION_FLAG/EXCEPTION_REASON),否则运维
          -- 只看 LEAVE_DAILY_DETAIL 时只看到 RETRY、看不到为什么,无从处理。
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG   = 'Y',
                 EXCEPTION_REASON = SUBSTR(CASE v_state
                                     WHEN 'NO_TIME'       THEN '原明细缺少发生时刻,无法精确定位要撤销的那一次付码发生,转人工(需求4)'
                                     WHEN 'NO_TIME_MATCH' THEN 'Kronos 当日该付码无与发生时刻匹配的记录,无法精确定位,转人工(需求4)'
                                     WHEN 'AMBIGUOUS'     THEN '当日该付码存在多次发生且缺少发生时刻,无法确定撤销哪一次,转人工(需求4)'
                                     ELSE '定位目标发生失败:' || v_state
                                   END, 1, 4000),
                 M3_VERIFY_RESULT = SUBSTR('M3V=NO_RESOLVE;STATE=' || v_state, 1, 500),
                 UPDATED_TIME     = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          sp_mark_result(r.DETAIL_ID, C_STEP_M3, FALSE,
                         CASE v_state
                           WHEN 'NO_TIME'       THEN '原明细缺少发生时刻,无法精确定位要撤销的那一次付码发生,转人工'
                           WHEN 'NO_TIME_MATCH' THEN 'Kronos 当日该付码无与发生时刻匹配的记录,无法精确定位,转人工'
                           WHEN 'AMBIGUOUS'     THEN '当日该付码存在多次发生且缺少发生时刻,无法确定撤销哪一次,转人工'
                           ELSE '定位目标发生失败:' || v_state
                         END,
                         NULL, NULL);
          CONTINUE;
        END IF;

        -- ④ 记定位结果与基线,置 PROCESSING 交给 KNI
        v_base_cnt := CASE WHEN v_base IS NULL THEN 0
                           ELSE LENGTH(v_base) - LENGTH(REPLACE(v_base, ',', '')) + 1 END;
        UPDATE LEAVE_DAILY_DETAIL
           SET M3_TARGET_IDS    = SUBSTR(v_wft || '/' || v_item, 1, 1000),
               M3_TARGET_TIME   = v_tm,
               M3_BASELINE_IDS  = v_base,
               M3_BASELINE_SUM  = v_bsec,
               M3_VERIFY_RESULT = NULL,
               STATUS           = PKG_LEAVE_CONST.C_STATUS_PROCESSING,
               UPDATED_TIME     = SYSDATE
         WHERE DETAIL_ID = r.DETAIL_ID;

        pr_log(r.DETAIL_ID, C_STEP_M3, PKG_LEAVE_CONST.C_STATUS_PROCESSING,
               p_batch_id, r.RETRY_COUNT, NULL, NULL,
               '定位撤销目标 WFCTOTALID=' || v_wft || ' 时刻=' || v_tm ||
               ' 基线发生数=' || v_base_cnt ||
               ' 基线合计=' || ROUND(v_bsec / 3600, 2) || 'h');
      EXCEPTION
        WHEN OTHERS THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M3, FALSE, SQLERRM, NULL, NULL);
      END;
    END LOOP;

    pkg_leave_parse.refresh_doc_status;

    DBMS_OUTPUT.PUT_LINE('sp_delete_paycode 批次 ' || p_batch_id ||
                         ': 待处理 ' || NVL(v_targets.COUNT, 0) || ' 条');
  EXCEPTION
    WHEN OTHERS THEN
      IF c_target%ISOPEN THEN
        CLOSE c_target;
      END IF;
      ROLLBACK;
      RAISE;
  END sp_delete_paycode;

  -- --------------------------------------------------------------------------
  -- sp_after_kni_delete 实现:KNI 删除付码后按 vp_totals 核对(需求4.2/9)
  -- 判定顺序:
  --   ① 有"疑似已删"标记且当日已无该付码发生 → 判定前次 KNI 已删成功;
  --   ② 其余情况按 pr_verify_m3 三道闸核对。
  -- 2026-11-19 轮询改造:与 sp_after_kni_write 同构。KNI 返回时 XML API 异步
  --   落库可能未完成(实测 14:15 删、事后 vp_totals 目标才消失),秒级核对会把
  --   "目标 ID 仍在视图"误判为未删除 → RETRY → 不派生 RESTORE_SHIFT →
  --   班次不还原。现仅对 p_can_retry=TRUE 的明细整批等待后重核,最多
  --   C_VERIFY_ROUND 轮;等待整批共享(不是每条各等一次),且只重查视图,
  --   【不重发 XML、不重复删除】。闸2/闸3等确定失败不重试,口径不变。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_after_kni_delete(p_batch_id IN VARCHAR2) IS
    -- 2026-11-18:TKCSOWNER 无 DBMS_LOCK.EXECUTE 权限,且不允许新授权。
    -- 沿用 sp_after_kni_write 的 PRC_VIVO_DELAY_1M(定义者权限,约 60 秒)。
    C_VERIFY_ROUND CONSTANT NUMBER := 3;    -- 最多核对轮数(含首轮)→ 最多等 2×60=120 秒
    CURSOR c_kni_del IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.KRONOS_PAYCODE,
             d.ACT_START, d.ACT_DURATION, d.M3_TARGET_IDS, d.M3_BASELINE_IDS,
             d.M3_BASELINE_SUM, d.M3_VERIFY_RESULT,
             o.KRONOS_PAYCODE AS ORIG_PAYCODE, o.ACT_DURATION AS ORIG_DURATION,
             o.ACT_START      AS ORIG_START
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_DAILY_DETAIL o ON o.DETAIL_ID = d.REF_DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND d.EXCEPTION_FLAG = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID
       FOR UPDATE OF d.STATUS SKIP LOCKED;
    TYPE t_kni_del_tab IS TABLE OF c_kni_del%ROWTYPE;
    v_rows   t_kni_del_tab;
    v_ok     BOOLEAN;
    v_reason VARCHAR2(1000);
    v_verify VARCHAR2(1000);
    v_can_retry   BOOLEAN;
    v_round       NUMBER := 0;
    v_pending     NUMBER := 0;
    TYPE t_decided_tab IS TABLE OF BOOLEAN INDEX BY PLS_INTEGER;
    v_decided     t_decided_tab;
    v_wpay   VARCHAR2(100);
    v_hours  NUMBER;
    v_wft    VARCHAR2(4000);
    v_item   VARCHAR2(4000);
    v_tm     VARCHAR2(5);
    v_base   VARCHAR2(4000);
    v_bsec   NUMBER;
    v_state  VARCHAR2(30);
    v_ok_cnt   NUMBER := 0;
    v_fail_cnt NUMBER := 0;
  BEGIN
    -- 先完整取出再处理:sp_mark_result 会提交,不能在游标循环内边 FETCH 边提交
    OPEN c_kni_del;
    FETCH c_kni_del BULK COLLECT INTO v_rows;
    CLOSE c_kni_del;

    IF v_rows.COUNT > 0 THEN
      FOR i IN 1 .. v_rows.COUNT LOOP
        v_decided(i) := FALSE;
      END LOOP;

      WHILE v_round < C_VERIFY_ROUND LOOP
        v_round   := v_round + 1;
        v_pending := 0;

        FOR i IN 1 .. v_rows.COUNT LOOP
          CONTINUE WHEN v_decided(i);   -- 已判定(成功/确定失败)的不再参与后续轮

          BEGIN
            v_wpay  := NVL(v_rows(i).ORIG_PAYCODE, v_rows(i).KRONOS_PAYCODE);
            v_hours := NVL(v_rows(i).ORIG_DURATION, v_rows(i).ACT_DURATION);

            IF v_rows(i).M3_TARGET_IDS IS NULL THEN
              v_decided(i) := TRUE;     -- ① 分支一次判定,不参与后续等待轮
              IF v_rows(i).M3_VERIFY_RESULT LIKE '%SUSPECT_ALREADY_DELETED%' THEN
                pr_m3_resolve(v_rows(i).EMPLOYEE_NO, v_rows(i).LEAVE_DATE, v_wpay,
                              v_rows(i).ORIG_START, TRUE,
                              v_wft, v_item, v_tm, v_base, v_bsec, v_state);
                IF v_state = 'NOT_FOUND' THEN
                  UPDATE LEAVE_DAILY_DETAIL
                     SET M3_VERIFY_RESULT = 'M3V=RESUME;当日已无该付码发生,判定前次KNI已删除成功',
                         UPDATED_TIME = SYSDATE
                   WHERE DETAIL_ID = v_rows(i).DETAIL_ID;
                  sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M3, TRUE, NULL,
                                 'KNI-' || v_rows(i).DETAIL_ID,
                                 'M3V=RESUME;当日已无该付码发生,判定前次KNI已删除成功');
                  v_ok_cnt := v_ok_cnt + 1;
                ELSE
                  sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M3, FALSE,
                                 '目标付码发生仍在 Kronos(' || v_state || '),删除未生效',
                                 NULL, NULL);
                  v_fail_cnt := v_fail_cnt + 1;
                END IF;
              ELSE
                v_reason := '未定位到本次待撤销的付码发生(未经过 sp_delete_paycode),无法核对,转人工';
                v_verify := 'M3V=NO_TARGET';
                UPDATE LEAVE_DAILY_DETAIL
                   SET M3_VERIFY_RESULT = SUBSTR(v_verify || ';' || v_reason, 1, 500)
                 WHERE DETAIL_ID = v_rows(i).DETAIL_ID;
                sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M3, FALSE, v_reason, NULL, v_verify);
                v_fail_cnt := v_fail_cnt + 1;
              END IF;
            ELSE
              pr_verify_m3(v_rows(i).DETAIL_ID, v_rows(i).EMPLOYEE_NO, v_rows(i).LEAVE_DATE,
                           v_wpay, v_hours, v_rows(i).M3_TARGET_IDS, v_rows(i).M3_BASELINE_IDS,
                           v_rows(i).M3_BASELINE_SUM,
                           v_ok, v_reason, v_verify, v_can_retry);
              IF v_ok THEN
                v_decided(i) := TRUE;
                v_ok_cnt := v_ok_cnt + 1;
                sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M3, TRUE, NULL,
                               'KNI-' || v_rows(i).DETAIL_ID,
                               SUBSTR(v_verify || ';' || v_reason, 1, 500));
              ELSIF v_can_retry AND v_round < C_VERIFY_ROUND THEN
                -- 目标 ID 可能尚未从 vp_totals 消失:本轮不判成败、不写状态
                v_pending := v_pending + 1;
              ELSE
                -- 确定失败(或末轮仍核不到):按原逻辑转 RETRY
                v_decided(i) := TRUE;
                v_fail_cnt := v_fail_cnt + 1;
                sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M3, FALSE, v_reason,
                               NULL, SUBSTR(v_verify, 1, 500));
              END IF;
            END IF;
          EXCEPTION
            WHEN OTHERS THEN
              v_decided(i) := TRUE;
              pr_log(v_rows(i).DETAIL_ID, C_STEP_M3, PKG_LEAVE_CONST.C_STATUS_FAILED,
                     p_batch_id, 0, SQLERRM);
              RAISE;
          END;
        END LOOP;

        EXIT WHEN v_pending = 0;   -- 没有待落库明细,无需再等
        IF v_round < C_VERIFY_ROUND THEN
          PRC_VIVO_DELAY_1M;       -- 复用项目现成延时过程(约 60 秒),无需 DBMS_LOCK 权限
        END IF;
      END LOOP;
    END IF;

    pkg_leave_parse.refresh_doc_status;

    DBMS_OUTPUT.PUT_LINE('sp_after_kni_delete 批次 ' || p_batch_id ||
                         ': 核对 ' || v_round || ' 轮, 确认成功 ' || v_ok_cnt ||
                         ' 条, 未确认 ' || v_fail_cnt || ' 条');
  EXCEPTION
    WHEN OTHERS THEN
      IF c_kni_del%ISOPEN THEN
        CLOSE c_kni_del;
      END IF;
      ROLLBACK;
      RAISE;
  END sp_after_kni_delete;

  -- --------------------------------------------------------------------------
  -- sp_restore_shift 实现:见包头注释(需求5)
  -- 2026-11-04 重写。原实现的问题:
  --   ① 直接调 api_post_envelope(恒失败)并自行判成败,没有事后核对;
  --   ② 用 AddScheduleItems 重插不查重:M6 已删除班次后再跑一次,或上次 KNI
  --      已插入而本地未登记,都会产生两条班次。
  -- 现在:执行前查重(已在位且"就是原班次快照" → 幂等成功;已在位但同号班次是
  --       排班重新生成的、原班次仍有 DELETEDSW=1 残留 → 走插入,见 pr_shift_deleted)、
  --       记 M4_BASELINE、置 PROCESSING;
  --       执行后由 sp_after_kni_restore 按当前排班核对。
  -- 重试的语义仍是"重新插入":若上次插入已生效却因刷新延迟被判失败,
  -- 本轮在查重阶段直接判幂等成功,不会重复插入(与 M5 的 delta 核对同思路)。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_restore_shift(p_batch_id IN VARCHAR2) IS
    CURSOR c_restore IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.KRONOS_PAYCODE,
             d.RETRY_COUNT,
             NVL(d.SHIFT_BEFORE, o.SHIFT_BEFORE) AS WANT_SHIFT,
             o.SHIFT_BEFORE AS ORIG_SHIFT_BEFORE   -- M4 绑定的"被删掉的班次"指认
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_DAILY_DETAIL o ON o.DETAIL_ID = d.REF_DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
         AND d.STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                          PKG_LEAVE_CONST.C_STATUS_RETRY)
         AND d.EXCEPTION_FLAG = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID
       FOR UPDATE OF d.STATUS SKIP LOCKED;
    v_shift VARCHAR2(200);     -- SHIFT_BEFORE,现在存 SHIFTCODEID(数值文本)
    v_list  VARCHAR2(1000);    -- 当日有效 SHIFTCODEID 列表
    v_del   VARCHAR2(20);      -- pr_shift_deleted 结果 Y/N/ERR
    -- 2026-11-19 批内去重:键 = 员工|日期|班次号,值 = 本批第一条要插该班次的明细号。
    -- S09 逐条判断、判断时 KNI 还没插,前一条刚置 PROCESSING 的班次在后一条眼里
    -- 仍"不在位",两条都会下发 → Kronos 出现两条相同班次(11-11 实测)。
    TYPE t_plan_tab IS TABLE OF VARCHAR2(20) INDEX BY VARCHAR2(400);
    v_plan  t_plan_tab;
    v_key   VARCHAR2(400);
    -- 必须先取完并关闭游标:循环体内 sp_mark_result 会提交,
    -- 带 FOR UPDATE 的游标一提交就失效 → ORA-01002 fetch out of sequence。
    TYPE t_rest_tab IS TABLE OF c_restore%ROWTYPE;
    v_rows t_rest_tab;
  BEGIN
    OPEN c_restore;
    FETCH c_restore BULK COLLECT INTO v_rows;
    CLOSE c_restore;

    FOR i IN 1 .. NVL(v_rows.COUNT, 0) LOOP
      DECLARE
        r c_restore%ROWTYPE := v_rows(i);
      BEGIN
        v_shift := r.WANT_SHIFT;

        -- 需求3.7:M2 可能只记了占位文字(带中文,历史数据),或是空值;
        -- 查询失败必须区分于"无班次",否则会在班次已存在时再插一条。
        -- 2026-11-11:与 sp_after_kni_delete 派生前回写保持同一取值链。取消请假时
        --   原班次早已被 M6 切割(deletedsw=1),③「当前有效班次」必然为空,
        --   ②「切割前快照」与④「当天已删班次」才是实际能拿到原班次的来源。
        IF v_shift IS NULL
           OR REGEXP_INSTR(v_shift, '^[0-9]+$') = 0 THEN
          -- ③ 当前有效班次
          v_shift := pr_shift_snapshot(r.EMPLOYEE_NO, r.LEAVE_DATE, TRUE);
          IF v_shift LIKE 'ERR:%' THEN
            sp_mark_result(r.DETAIL_ID, C_STEP_M4, FALSE,
                           '排班表查询失败(' || SUBSTR(v_shift, 5) || '),无法确定原班次,转人工',
                           NULL, NULL);
            CONTINUE;
          END IF;

          -- ② 同人同日 SHIFT_CUT 记录的切割前快照(只接受纯数字,历史行存的是班次名)
          IF v_shift IS NULL THEN
            BEGIN
              SELECT MAX(SHIFT_BEFORE) INTO v_shift
                FROM LEAVE_DAILY_DETAIL
               WHERE EMPLOYEE_NO = r.EMPLOYEE_NO
                 AND TRUNC(LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
                 AND TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
                 AND SHIFT_BEFORE IS NOT NULL
                 AND REGEXP_INSTR(SHIFT_BEFORE, '^[0-9]+$') > 0;
            EXCEPTION
              WHEN OTHERS THEN
                v_shift := NULL;
            END;
            IF v_shift IS NOT NULL AND REGEXP_INSTR(v_shift, '^[0-9]+$') = 0 THEN
              v_shift := NULL;
            END IF;
          END IF;

          -- ④ 当天已被删的上班类型班次
          IF v_shift IS NULL THEN
            v_shift := pr_shift_deleted_snapshot(r.EMPLOYEE_NO, r.LEAVE_DATE, TRUE);
            IF v_shift LIKE 'ERR:%' THEN
              sp_mark_result(r.DETAIL_ID, C_STEP_M4, FALSE,
                             '已删班次查询失败(' || SUBSTR(v_shift, 5) || '),无法确定原班次,转人工',
                             NULL, NULL);
              CONTINUE;
            END IF;
          END IF;

          IF v_shift IS NOT NULL THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET SHIFT_BEFORE = v_shift, UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
          END IF;
        END IF;

        IF v_shift IS NULL THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M4, FALSE,
                         '无原班次信息可还原(本明细/切割前快照/当前有效班次/已删班次四级均未取到),转人工',
                         NULL, NULL);
          CONTINUE;
        END IF;

        v_list := pr_shift_ids(r.EMPLOYEE_NO, r.LEAVE_DATE);
        IF v_list LIKE 'ERR:%' THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M4, FALSE,
                         '排班表查询失败(' || SUBSTR(v_list, 5) || '),无法判定是否已还原,转人工',
                         NULL, NULL);
          CONTINUE;
        END IF;

        -- 2026-11-04:M4 的语义是"把被删掉的那个班次插回来",不是"保证当天有一个班次"。
        -- 幂等只在"WANT_SHIFT 本来就是被删的那个班次"时成立:某天被删的班次号 B,
        -- 次日由排班生成了同号班次 B,若只查"B 已在位"就会判 IDEMPOTENT,而删掉的那条
        -- 永远回不来。这里回查该班次当天是否仍处于 DELETEDSW=1:是 → 必须插入。
        -- 原写入明细上的 SHIFT_BEFORE = M3 派生前(班次被删前)的快照,用作指认依据。
        IF INSTR(',' || v_list || ',', ',' || v_shift || ',') > 0
           AND v_shift <> r.ORIG_SHIFT_BEFORE THEN
          v_del := pr_shift_deleted(r.EMPLOYEE_NO, r.LEAVE_DATE, v_shift);
          -- 只有明确查到残留才改走插入;查询失败(ERR:…)保持幂等判定——真插出两条班次
          -- 比"少还原一次"难收拾得多。失败只留痕,转人工看 SHIFTASSIGNMNT。
          IF v_del = 'Y' THEN
            pr_log(r.DETAIL_ID, C_STEP_M4, PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                   p_batch_id, r.RETRY_COUNT, NULL, NULL,
                   'SHIFTCODEID ' || v_shift || ' 已在位但当天仍有已删残留,且不是本次' ||
                   '取消前的班次快照:按原班次还原处理(不判幂等)');
            v_list := NULL;   -- 走下面的插入分支,不判幂等
          ELSIF v_del LIKE 'ERR:%' THEN
            pr_log(r.DETAIL_ID, C_STEP_M4, PKG_LEAVE_CONST.C_STATUS_PENDING,
                   p_batch_id, r.RETRY_COUNT, NULL, NULL,
                   '班次已删残留查询失败(' || v_del || '),按幂等处理以避免重复插入,' ||
                   '请人工确认 SHIFTASSIGNMNT');
          END IF;
        END IF;

        -- 幂等:班次已在位,不再插入
        IF INSTR(',' || v_list || ',', ',' || v_shift || ',') > 0 THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET M4_BASELINE = v_list, SHIFT_AFTER = 'ID:' || v_shift || '(已在位)',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          sp_mark_result(r.DETAIL_ID, C_STEP_M4, TRUE, NULL,
                         'IDEMPOTENT_' || r.DETAIL_ID,
                         'M4V=IDEMPOTENT;当日已有 SHIFTCODEID ' || v_shift || ',未重复插入');
          CONTINUE;
        END IF;

        -- 2026-11-19 批内去重:走到这里说明"此刻排班里没有这个班次",本批要插。
        -- 但同一批可能有多条还原任务指向同一人同一天同一班次(同单多版本、
        -- 或同人同日多张单同时取消)。KNI 还没执行,前一条刚置 PROCESSING 的班次
        -- 在后一条眼里仍然"不在位" → 两条都下发 → Kronos 出现两条相同排班
        -- (11-11 实测:944119 08:15-18:00 两条 deletedsw=0)。
        -- 用计划表把"本批已决定要插的班次"记下来,第 2 条起直接判幂等,不下发。
        v_key := r.EMPLOYEE_NO || '|' || TO_CHAR(r.LEAVE_DATE, 'YYYYMMDD') || '|' || v_shift;
        IF v_plan.EXISTS(v_key) THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET M4_BASELINE = v_list, SHIFT_AFTER = 'ID:' || v_shift || '(已在位)',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          sp_mark_result(r.DETAIL_ID, C_STEP_M4, TRUE, NULL,
                         'IDEMPOTENT_BATCH_' || r.DETAIL_ID,
                         'M4V=IDEMPOTENT_BATCH;本批明细 ' || v_plan(v_key) ||
                         ' 已下发还原 SHIFTCODEID ' || v_shift || ',本条件不重复插入');
          CONTINUE;
        END IF;
        v_plan(v_key) := TO_CHAR(r.DETAIL_ID);

        UPDATE LEAVE_DAILY_DETAIL
           SET M4_BASELINE = v_list,
               STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING,
               UPDATED_TIME = SYSDATE
         WHERE DETAIL_ID = r.DETAIL_ID;
        pr_log(r.DETAIL_ID, C_STEP_M4, PKG_LEAVE_CONST.C_STATUS_PROCESSING,
               p_batch_id, r.RETRY_COUNT, NULL, NULL,
               '待还原 SHIFTCODEID ' || v_shift || ';执行前排班ID=' || NVL(v_list, 'NULL'));
      EXCEPTION
        WHEN OTHERS THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M4, FALSE, SQLERRM, NULL, NULL);
      END;
    END LOOP;

    pkg_leave_parse.refresh_doc_status;
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_restore_shift;

  -- --------------------------------------------------------------------------
  -- sp_after_kni_restore 实现:KNI 添加班次后按当前排班核对(需求5/9)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_after_kni_restore(p_batch_id IN VARCHAR2) IS
    CURSOR c_kni_rest IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE,
             NVL(d.SHIFT_BEFORE, o.SHIFT_BEFORE) AS WANT_SHIFT
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_DAILY_DETAIL o ON o.DETAIL_ID = d.REF_DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND d.EXCEPTION_FLAG = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID
       FOR UPDATE OF d.STATUS SKIP LOCKED;
    TYPE t_kni_rest_tab IS TABLE OF c_kni_rest%ROWTYPE;
    v_rows   t_kni_rest_tab;
    v_ok     BOOLEAN;
    v_reason VARCHAR2(1000);
    v_verify VARCHAR2(1000);
    v_ok_cnt   NUMBER := 0;
    v_fail_cnt NUMBER := 0;
  BEGIN
    OPEN c_kni_rest;
    FETCH c_kni_rest BULK COLLECT INTO v_rows;
    CLOSE c_kni_rest;

    FOR i IN 1 .. v_rows.COUNT LOOP
      BEGIN
        pr_verify_m4(v_rows(i).DETAIL_ID, v_rows(i).EMPLOYEE_NO, v_rows(i).LEAVE_DATE,
                     v_rows(i).WANT_SHIFT, v_ok, v_reason, v_verify);
        IF v_ok THEN
          v_ok_cnt := v_ok_cnt + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'ID:' || v_rows(i).WANT_SHIFT || '(还原)', UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = v_rows(i).DETAIL_ID;
          sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M4, TRUE, NULL,
                         'KNI-' || v_rows(i).DETAIL_ID,
                         SUBSTR(v_verify || ';' || v_reason, 1, 500));
        ELSE
          v_fail_cnt := v_fail_cnt + 1;
          sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M4, FALSE, v_reason,
                         NULL, SUBSTR(v_verify, 1, 500));
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          pr_log(v_rows(i).DETAIL_ID, C_STEP_M4, PKG_LEAVE_CONST.C_STATUS_FAILED,
                 p_batch_id, 0, SQLERRM);
          RAISE;
      END;
    END LOOP;

    pkg_leave_parse.refresh_doc_status;

    DBMS_OUTPUT.PUT_LINE('sp_after_kni_restore 批次 ' || p_batch_id ||
                         ': 确认成功 ' || v_ok_cnt || ' 条, 未确认 ' || v_fail_cnt || ' 条');
  EXCEPTION
    WHEN OTHERS THEN
      IF c_kni_rest%ISOPEN THEN
        CLOSE c_kni_rest;
      END IF;
      ROLLBACK;
      RAISE;
  END sp_after_kni_restore;

  -- --------------------------------------------------------------------------
  -- sp_cut_shift 实现:见包头注释(需求7.3 / 7.4 / 7.5)
  -- --------------------------------------------------------------------------
  PROCEDURE sp_cut_shift(p_batch_id IN VARCHAR2) IS
    CURSOR c_cut IS
      SELECT d.*
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER
       FOR UPDATE OF d.STATUS SKIP LOCKED;
    TYPE t_seg IS RECORD (s DATE, e DATE);
    TYPE t_segtab IS TABLE OF t_seg;
    v_segs     t_segtab;
    v_current  NVARCHAR2(200);
    v_keep     VARCHAR2(200);
    v_cursor   DATE;
    v_shift_lo DATE;
    v_shift_hi DATE;
    v_ok       BOOLEAN;
    v_resp     CLOB;
    v_rec      VARCHAR2(200);
    v_env      CLOB;
    TYPE t_cut_tab IS TABLE OF c_cut%ROWTYPE;
    v_cut_rows t_cut_tab;
  BEGIN
    -- 先取完再关闭:循环体内 sp_mark_result / pr_log 会提交,
    -- 带 FOR UPDATE 的游标提交后失效(ORA-01002)。
    OPEN c_cut;
    FETCH c_cut BULK COLLECT INTO v_cut_rows;
    CLOSE c_cut;

    FOR i IN 1 .. NVL(v_cut_rows.COUNT, 0) LOOP
      DECLARE
        r c_cut%ROWTYPE := v_cut_rows(i);
      BEGIN
        -- 需求7.4:执行前核验当前班次,被人工或其他流程修改时不得用历史班次覆盖
        v_current := pr_shift_snapshot(r.EMPLOYEE_NO, r.LEAVE_DATE);
        IF v_current IS NOT NULL AND (r.SHIFT_BEFORE IS NULL OR v_current <> r.SHIFT_BEFORE) THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = NVL(EXCEPTION_REASON || ';', '') ||
                                    '当前班次与处理前快照不符(疑似人工/其他流程改班),不得用历史班次覆盖,转人工(需求7.4)',
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M6, PKG_LEAVE_CONST.C_STATUS_FAILED,
                 p_batch_id, r.RETRY_COUNT, '班次核验失败转人工',
                 NULL, 'current=' || v_current || ' before=' || r.SHIFT_BEFORE);
          CONTINUE;
        END IF;

        -- 需求7.3:同人同日多笔有效请假综合处理——取并集时段后切割剩余班次
        SELECT ACT_START s, ACT_END e
          BULK COLLECT INTO v_segs
          FROM LEAVE_DAILY_DETAIL
         WHERE EMPLOYEE_NO = r.EMPLOYEE_NO
           AND LEAVE_DATE  = r.LEAVE_DATE
           AND TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
           AND STATUS      = PKG_LEAVE_CONST.C_STATUS_SUCCESS
           AND EXCEPTION_FLAG = 'N'
           AND ACT_START IS NOT NULL
           AND ACT_END IS NOT NULL
         ORDER BY ACT_START;

        -- 班次跨度:以快照班次为准;取不到班次时刻时按默认 08:00-18:00 处理
        -- TODO(C1): 默认班次时段待业务确认后替换
        v_shift_lo := TRUNC(r.LEAVE_DATE) + 8 / 24;
        v_shift_hi := TRUNC(r.LEAVE_DATE) + 18 / 24;
        v_keep := '';
        v_cursor := v_shift_lo;
        FOR i IN 1 .. v_segs.COUNT LOOP
          IF v_segs(i).s > v_cursor THEN
            v_keep := v_keep || TO_CHAR(v_cursor, 'HH24:MI') || '-' ||
                      TO_CHAR(LEAST(v_segs(i).s, v_shift_hi), 'HH24:MI') || ';';
          END IF;
          v_cursor := GREATEST(v_cursor, v_segs(i).e);
        END LOOP;
        IF v_cursor < v_shift_hi THEN
          v_keep := v_keep || TO_CHAR(v_cursor, 'HH24:MI') || '-18:00;';
        END IF;
        IF v_keep IS NULL THEN
          v_keep := '全日请假,班次整段切除';
        END IF;

        -- 执行切割:按剩余时段重新排班(报文含保留时段描述)
        v_env := pr_build_shift_xml('AddScheduleItems', r.EMPLOYEE_NO,
                                    NVL(r.SHIFT_BEFORE, 'STD') || '|KEEP=' || v_keep,
                                    r.LEAVE_DATE);
        api_post_envelope(v_env, v_ok, v_resp, v_rec);
        IF v_ok THEN
          -- 需求7.5:保存处理前(SHIFT_BEFORE)与处理后(SHIFT_AFTER)班次及 API 结果
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = v_keep,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          sp_mark_result(r.DETAIL_ID, C_STEP_M6, TRUE, NULL, v_rec,
                         DBMS_LOB.SUBSTR(v_resp, 1000));
        ELSE
          sp_mark_result(r.DETAIL_ID, C_STEP_M6, FALSE,
                         DBMS_LOB.SUBSTR(v_resp, 1000), NULL, NULL);
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          sp_mark_result(r.DETAIL_ID, C_STEP_M6, FALSE, SQLERRM, NULL, NULL);
      END;
    END LOOP;

    pkg_leave_parse.refresh_doc_status;
    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_cut_shift;

  -- --------------------------------------------------------------------------
  -- sp_after_kni_cut 实现:KNI 删除班次后按当前排班核验结果
  -- --------------------------------------------------------------------------
  PROCEDURE sp_after_kni_cut(p_batch_id IN VARCHAR2) IS
    v_current VARCHAR2(200);
    CURSOR c_kni_cut IS
      SELECT DETAIL_ID, EMPLOYEE_NO, LEAVE_DATE, SHIFT_BEFORE
        FROM LEAVE_DAILY_DETAIL
       WHERE BATCH_ID = p_batch_id
         AND TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND EXCEPTION_FLAG = 'N'
       ORDER BY EMPLOYEE_NO, LEAVE_DATE, ACTION_ORDER, DETAIL_ID
       FOR UPDATE SKIP LOCKED;
    TYPE t_kni_cut_tab IS TABLE OF c_kni_cut%ROWTYPE;
    v_rows t_kni_cut_tab;
  BEGIN
    OPEN c_kni_cut;
    FETCH c_kni_cut BULK COLLECT INTO v_rows;
    CLOSE c_kni_cut;

    IF v_rows.COUNT > 0 THEN
      FOR i IN 1 .. v_rows.COUNT LOOP
        BEGIN
          v_current := pr_shift_snapshot(v_rows(i).EMPLOYEE_NO, v_rows(i).LEAVE_DATE);

          IF v_current IS NULL THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET SHIFT_AFTER = 'DELETED:' || NVL(v_rows(i).SHIFT_BEFORE, 'SHIFT'),
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = v_rows(i).DETAIL_ID;
            sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M6, TRUE, NULL,
                           'KNI-' || v_rows(i).DETAIL_ID,
                           'shift deleted confirmed');
          ELSE
            sp_mark_result(v_rows(i).DETAIL_ID, C_STEP_M6, FALSE,
                           'Shift still exists after KNI cut request',
                           NULL, 'current_shift=' || v_current);
          END IF;
        EXCEPTION
          WHEN OTHERS THEN
            pr_log(v_rows(i).DETAIL_ID, C_STEP_M6, PKG_LEAVE_CONST.C_STATUS_FAILED,
                   p_batch_id, 0, SQLERRM);
            RAISE;
        END;
      END LOOP;
    END IF;

    pkg_leave_parse.refresh_doc_status;
  EXCEPTION
    WHEN OTHERS THEN
      IF c_kni_cut%ISOPEN THEN
        CLOSE c_kni_cut;
      END IF;
      ROLLBACK;
      RAISE;
  END sp_after_kni_cut;

  -- --------------------------------------------------------------------------
  -- api_post_envelope:数据库侧保留占位。
  -- 当前架构下,Kronos API 调用由 KNI/KNX 的 [Default XML API Connection]
  -- 执行;本过程默认禁用,若被误调用必须失败,绝不从数据库直连写卡。
  -- --------------------------------------------------------------------------
  PROCEDURE api_post_envelope(p_envelope  IN  CLOB,
                              p_success   OUT BOOLEAN,
                              p_response  OUT CLOB,
                              p_record_id OUT VARCHAR2) IS
  BEGIN
    p_success   := FALSE;
    p_record_id := NULL;
    IF NOT G_API_ENABLED OR G_API_ENDPOINT IS NULL OR LENGTH(G_API_ENDPOINT) = 0 THEN
      p_response := 'API执行通道未启用:当前架构由KNI/KNX XML API Connection执行写卡';
    ELSE
      p_response := 'API执行通道未启用:禁止数据库UTL_HTTP直连写卡,请走KNI/KNX接口';
    END IF;
  END api_post_envelope;

END pkg_leave_task;
/

-- ============================================================================
-- [PART 4/8] PKG_LEAVE_CUT_CLEAR 包体 (S09D 查库异常 Fail-Closed)
-- ============================================================================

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
--   * 本地视图查不到员工 / 查询失败 → NOT_VERIFIABLE 按「已下发」放行（与 M7 同口径）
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
             d.KRONOS_PAYCODE, d.ACTION_ORDER, d.SHIFT_BEFORE, d.STATUS
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = 'RESTORE_SHIFT'
         AND d.STATUS IN ('PENDING', 'PROCESSING', 'RETRY', 'SUCCESS')
         AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
         -- 已切割证据：同人同日存在 HIDE 隐藏段明细（50号原特例）
         -- 65号扩展：单日单假全删路由在 RESTORE_SHIFT 明细的 CALC_BASIS 打了 full_delete_route 标记，
         --           同样要进入 S09B 派生清空任务+复位原班，与 HIDE 特例共用一条链路。
         AND ( EXISTS (
               SELECT 1 FROM LEAVE_DAILY_DETAIL c2
                WHERE c2.EMPLOYEE_NO = d.EMPLOYEE_NO
                  AND TRUNC(c2.LEAVE_DATE) = TRUNC(d.LEAVE_DATE)
                  AND c2.TASK_TYPE = 'SHIFT_CUT'
                  AND NVL(c2.EXCEPTION_FLAG, 'N') = 'N'
                  AND c2.SHIFT_AFTER LIKE 'HIDE:%')
               OR NVL(INSTR(NVL(d.CALC_BASIS,''), 'full_delete_route'), 0) > 0 )
         -- 同人同日只清空一次
         AND NOT EXISTS (
               SELECT 1 FROM LEAVE_DAILY_DETAIL x
                WHERE x.BATCH_ID = p_batch_id
                  AND x.TASK_TYPE = C_TASK
                  AND x.EMPLOYEE_NO = d.EMPLOYEE_NO
                  AND TRUNC(x.LEAVE_DATE) = TRUNC(d.LEAVE_DATE))
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.DETAIL_ID;
    v_gen NUMBER := 0;
    v_err NUMBER := 0;
  BEGIN
    FOR r IN c LOOP
      BEGIN
        INSERT INTO LEAVE_DAILY_DETAIL
          (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
           TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE, REF_DETAIL_ID, SHIFT_BEFORE,
           CALC_BASIS, STATUS)
        VALUES
          (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, r.DOC_NO, r.DOC_VERSION,
           r.EMPLOYEE_NO, r.LEAVE_DATE, C_TASK, r.ACTION_ORDER, r.KRONOS_PAYCODE,
           r.DETAIL_ID, r.SHIFT_BEFORE,
           SUBSTR('{"derive":"取消半天假-班次已切割,先清空当天排班再由M4还原",' ||
                  '"restore_detail":' || r.DETAIL_ID || ',"orig_shift":"' ||
                  NVL(r.SHIFT_BEFORE, '') || '"}', 1, 4000),
           'PROCESSING');

        -- 关键：S09 可能因「原班已在位」把 RESTORE_SHIFT 早判 SUCCESS，
        -- 这里复位成 PROCESSING，保证 S10 一定重新插回原班。
        UPDATE LEAVE_DAILY_DETAIL
           SET STATUS = 'PROCESSING',
               EXCEPTION_FLAG = 'N',
               SHIFT_AFTER = NULL,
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
    RETURN 'CUTCLR-CLAIM:gen=' || v_gen || ' err=' || v_err;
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
      BEGIN
        v_empid := f_emp_id(r.EMPLOYEE_NO);

        IF v_empid IS NULL THEN
          -- 本地无此人 → 与 M7 同口径：保守按「已下发」收口，不阻断还原
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = 'SUCCESS', UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, 'SUCCESS', p_batch_id,
                  'NOT_VERIFIABLE:本地无员工ID,按已下发收口', 'NOT_VERIFIABLE');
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
          BEGIN
            pr_log2(r.DETAIL_ID, 'FAILED', p_batch_id,
                    '收口异常:' || SUBSTR(SQLERRM, 1, 300), 'AFTER-ERR');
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

-- ============================================================================
-- [PART 5/8] PKG_SHIFT_CUT_V2 包体 (启用 G_HIDE_ENABLED + 增量刷新单据状态)
-- ============================================================================

CREATE OR REPLACE PACKAGE BODY pkg_shift_cut_v2 IS

  -- 碎片阈值：与班次有交集但不足 30 分钟的请假段丢弃
  C_MIN_SEG_MIN CONSTANT NUMBER := 30;

  -- ★开关1：隐藏段（部分切割）是否已可下发
  --   FALSE = 阶段A：全日请假仍走"删整班"，部分请假只算参数写 HOLD 挂起（不改状态）
  --           —— KNI 的 AmountInTime 映射没配好时必须用这个，否则部分切割明细全卡 RETRY。
  --   TRUE  = 阶段B：KNI 配好并验收后改 TRUE 重编译，才真下发隐藏段。
  -- 2026-12-17 修复: 生产 IF5 仅配了 S18_M6_HideShift(筛选 SHIFT_AFTER LIKE 'HIDE:%'),
  -- 必须置 TRUE 才下发隐藏段, 否则全日/半天切割均被 S18 跳过。
  G_HIDE_ENABLED CONSTANT BOOLEAN := TRUE;

  -- ★开关2：HideHours 口径
  --   FALSE = 实际请假时长（ACT_END-ACT_START），不含午休（推荐）
  --   TRUE  = 旧接口口径，上半天算到用餐结束、下半天从用餐开始（需用餐段表可见）
  G_USE_MEAL     CONSTANT BOOLEAN := FALSE;

  -- 私有：员工是否存在于人员主数据视图
  -- 测试环境命中率极低（已定案跨环境差异），不能因此把整批 SHIFT_CUT 判 FAILED。
  FUNCTION f_emp_exists(p_emp IN VARCHAR2) RETURN BOOLEAN IS
    v_id VARCHAR2(100);
  BEGIN
    SELECT TO_CHAR(MAX(personid)) INTO v_id
      FROM vp_employeev42 WHERE personnum = p_emp;
    RETURN v_id IS NOT NULL;
  EXCEPTION
    WHEN OTHERS THEN RETURN TRUE;
  END f_emp_exists;

  -- 私有：当前有效班次号（SHIFTCODEID 数值文本）；查不到返回 NULL
  FUNCTION f_cur_shift(p_emp IN VARCHAR2, p_date IN DATE) RETURN VARCHAR2 IS
    v_ret VARCHAR2(200);
  BEGIN
    EXECUTE IMMEDIATE
      'SELECT TO_CHAR(MAX(sa.shiftcodeid)) FROM shiftassignmnt sa ' ||
      ' WHERE sa.employeeid = (SELECT personid FROM vp_employeev42 WHERE personnum = :1) ' ||
      '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
      '   AND sa.deletedsw = 0 AND sa.shifttypeid = 1'
      INTO v_ret USING p_emp, p_date;
    RETURN v_ret;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN RETURN NULL;
    WHEN OTHERS THEN RETURN 'ERR:' || SQLCODE;
  END f_cur_shift;

  -- 私有：班次真实起止（跨零点：end <= start 视为次日）
  PROCEDURE pr_shift_span(p_emp   IN  VARCHAR2,
                          p_date  IN  DATE,
                          p_shift IN  VARCHAR2,
                          p_lo    OUT DATE,
                          p_hi    OUT DATE,
                          p_err   OUT VARCHAR2) IS
  BEGIN
    p_err := NULL;
    EXECUTE IMMEDIATE
      'SELECT MIN(sa.shiftstartdate), MAX(sa.shiftenddate) FROM shiftassignmnt sa ' ||
      ' WHERE sa.employeeid = (SELECT personid FROM vp_employeev42 WHERE personnum = :1) ' ||
      '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
      '   AND TO_CHAR(sa.shiftcodeid) = :3 ' ||
      '   AND sa.deletedsw = 0 AND sa.shifttypeid = 1'
      INTO p_lo, p_hi USING p_emp, p_date, p_shift;
    IF p_hi IS NOT NULL AND p_lo IS NOT NULL AND p_hi <= p_lo THEN
      p_hi := p_hi + 1;
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      p_lo := NULL; p_hi := NULL;
      p_err := SQLCODE || ':' || SUBSTR(SQLERRM, 1, 150);
  END pr_shift_span;

  -- 私有：固定用餐段（仅 G_USE_MEAL=TRUE 用；表不可见时返回 NULL 由调用方兜底）
  PROCEDURE pr_meal_span(p_emp   IN  VARCHAR2,
                         p_date  IN  DATE,
                         p_shift IN  VARCHAR2,
                         p_m1    OUT DATE,
                         p_m2    OUT DATE) IS
    v_fix NUMBER;
    v_amt NUMBER;
  BEGIN
    p_m1 := NULL; p_m2 := NULL;
    EXECUTE IMMEDIATE
      'SELECT MIN(t6.fix_meal_start), MIN(t6.amount) FROM shiftassignmnt t1 ' ||
      '  JOIN shiftsegment t2     ON t1.shiftcodeid = t2.shiftcodeid ' ||
      '  JOIN workrule t3         ON t2.workruleid = t3.workruleid ' ||
      '  JOIN workruledeductmm t5 ON t3.effworkruleid = t5.effworkruleid ' ||
      '  JOIN deductrule t6       ON t5.deductruleid = t6.deductruleid AND t6.type = ''F'' ' ||
      ' WHERE t1.employeeid = (SELECT personid FROM vp_employeev42 WHERE personnum = :1) ' ||
      '   AND TRUNC(t1.shiftstartdate) = TRUNC(:2) ' ||
      '   AND TO_CHAR(t1.shiftcodeid) = :3 ' ||
      '   AND t1.deletedsw = 0 AND t1.shifttypeid = 1'
      INTO v_fix, v_amt USING p_emp, p_date, p_shift;
    IF v_fix IS NOT NULL THEN
      p_m1 := TRUNC(p_date) + v_fix / 86400;
      p_m2 := p_m1 + NVL(v_amt, 0) / 86400;
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      p_m1 := NULL; p_m2 := NULL;
  END pr_meal_span;

  -- 私有：处理记录日志（同外层事务，由外层统一提交）
  PROCEDURE pr_log2(p_detail IN NUMBER, p_status IN VARCHAR2, p_batch IN VARCHAR2,
                    p_retry  IN NUMBER, p_err IN VARCHAR2, p_resp IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    INSERT INTO LEAVE_PROCESS_LOG
      (LOG_ID, DETAIL_ID, STEP_CODE, STATUS, BATCH_ID, EXEC_TIME,
       RETRY_COUNT, ERROR_MESSAGE, API_RESPONSE)
    VALUES
      (SEQ_LEAVE_PROCESS_LOG.NEXTVAL, p_detail, 'M6_CUT', p_status, p_batch, SYSDATE,
       NVL(p_retry, 0), SUBSTR(p_err, 1, 4000), SUBSTR(p_resp, 1, 4000));
  END pr_log2;

  -- --------------------------------------------------------------------------
  -- S17
  -- --------------------------------------------------------------------------
  FUNCTION sp_prepare_cut(p_batch_id IN VARCHAR2) RETURN VARCHAR2 IS
    -- KNI DB Step 以 SELECT ... FROM DUAL 调用（与 pkg_leave_batch.f_run 同构），
    -- 查询内做 DML 必须声明自治事务，否则 ORA-14551。
    PRAGMA AUTONOMOUS_TRANSACTION;
    CURSOR c_cut IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.SHIFT_BEFORE,
             d.RETRY_COUNT, d.ACTION_ORDER
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID;
    TYPE t_cut IS TABLE OF c_cut%ROWTYPE;
    v_rows t_cut;

    TYPE t_seg IS TABLE OF DATE;
    v_fr  t_seg := t_seg();     -- 请假原始区间：起
    v_to  t_seg := t_seg();     -- 请假原始区间：止
    v_ms  t_seg := t_seg();     -- 合并后：起
    v_me  t_seg := t_seg();     -- 合并后：止
    v_as  t_seg := t_seg();     -- 裁到班次内：起
    v_ae  t_seg := t_seg();     -- 裁到班次内：止

    v_cur   VARCHAR2(200);
    v_lo    DATE;
    v_hi    DATE;
    v_err   VARCHAR2(400);
    v_cs    DATE;
    v_ce    DATE;
    v_have  BOOLEAN;
    v_start VARCHAR2(5);
    v_hours NUMBER;
    v_after VARCHAR2(200);
    v_basis VARCHAR2(4000);
    v_full  BOOLEAN;
    v_m1    DATE;
    v_m2    DATE;
    v_ok_auto NUMBER := 0;
    v_ok_full NUMBER := 0;
    v_manual  NUMBER := 0;
    v_skip    NUMBER := 0;
    v_hold    NUMBER := 0;
    v_wait    NUMBER := 0;   -- 74号：进等待重算队列条数
  BEGIN
    OPEN c_cut;
    FETCH c_cut BULK COLLECT INTO v_rows;
    CLOSE c_cut;

    IF NVL(v_rows.COUNT, 0) = 0 THEN
      RETURN 'M6V2-PREP:no-row';
    END IF;

    FOR i IN 1 .. v_rows.COUNT LOOP
      DECLARE
        r c_cut%ROWTYPE := v_rows(i);
        -- PL/SQL 集合方法（v_as.COUNT）和 SQLERRM 都不能直接出现在静态 SQL 里，
        -- 否则 ORA-00904（V_AS.COUNT / SQLERRM: invalid identifier）。先落到变量再用。
        v_nseg NUMBER;
        v_emsg VARCHAR2(400);
      BEGIN
        v_fr.DELETE; v_to.DELETE; v_ms.DELETE; v_me.DELETE;
        v_as.DELETE; v_ae.DELETE;
        v_have := FALSE;
        v_nseg := 0;
        v_emsg := NULL;

        -- ---------- 需求4-①：人员主数据缺失 -> 保守跳过，不改状态 ----------
        IF NOT f_emp_exists(r.EMPLOYEE_NO) THEN
          v_skip := v_skip + 1;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PROCESSING, p_batch_id, r.RETRY_COUNT,
                  'NOT_VERIFIABLE:员工不在vp_employeev42,保守跳过(跨环境人员差异)',
                  'emp=' || r.EMPLOYEE_NO);
          CONTINUE;
        END IF;

        -- ---------- 需求4-②：核验当前有效班次 ----------
        v_cur := f_cur_shift(r.EMPLOYEE_NO, r.LEAVE_DATE);

        IF v_cur IS NULL THEN
          -- 74号：90天前历史明细不直接转人工，进「等待重算」队列，
          --   由 sp_recalc_wait 在后续批次检测到排班补上后自动重挂重算。
          -- 🔒 安全边界：
          --   ① 仅 LEAVE_DATE < SYSDATE-90（近期数据仍按需求4转人工）
          --   ② SHIFT_BEFORE 为空（无历史班次快照；有快照的=人工改过班，仍转人工）
          --   ③ 人员主数据存在（f_emp_exists 已在上方通过）
          IF TRUNC(r.LEAVE_DATE) < TRUNC(SYSDATE) - 90
             AND r.SHIFT_BEFORE IS NULL THEN
            v_wait := v_wait + 1;
            UPDATE LEAVE_DAILY_DETAIL
               SET SHIFT_AFTER = 'WAIT_RECALC:无排班待补',
                   EXCEPTION_FLAG = 'N',
                   EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                     '90天前历史数据当天无班次且无原班快照,进入等待重算,排班补上后自动重下发(74号)', 1, 4000),
                   STATUS = 'WAIT_RECALC',
                   M3_TARGET_TIME = NULL,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log2(r.DETAIL_ID, 'WAIT_RECALC', p_batch_id, r.RETRY_COUNT,
                    '90天前无排班无快照,进等待重算队列', 'emp=' || r.EMPLOYEE_NO || ' dt=' || TO_CHAR(r.LEAVE_DATE, 'YYYY-MM-DD'));
            CONTINUE;
          END IF;

          -- 90天内 或 有原班快照但当前查不到：维持需求4转人工，不用历史快照覆盖。
          v_manual := v_manual + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'MANUAL:当天无有效班次',
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '员工存在但当天查不到有效班次,原班次疑被人工/其他流程改动,不得用历史班次覆盖,转人工(需求4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '当天无有效班次,转人工', 'emp=' || r.EMPLOYEE_NO || ' before=' || r.SHIFT_BEFORE);
          CONTINUE;
        END IF;

        IF v_cur LIKE 'ERR:%' THEN
          v_manual := v_manual + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'MANUAL:排班查询失败',
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   'M6执行前排班查询失败(' || SUBSTR(v_cur, 5) || '),转人工(需求4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '执行前排班查询失败,转人工', v_cur);
          CONTINUE;
        END IF;

        IF r.SHIFT_BEFORE IS NULL OR TRIM(r.SHIFT_BEFORE) = '' THEN
          v_manual := v_manual + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'MANUAL:缺SHIFT_BEFORE',
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '缺少处理前班次快照(SHIFT_BEFORE),无法执行前核验,转人工(需求4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '缺SHIFT_BEFORE,转人工', 'current=' || v_cur);
          CONTINUE;
        END IF;

        IF TRIM(v_cur) <> TRIM(r.SHIFT_BEFORE) THEN
          v_manual := v_manual + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'MANUAL:班次已变',
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '当前班次(' || TRIM(v_cur) || ')与处理前快照(' || TRIM(r.SHIFT_BEFORE) ||
                   ')不符,疑似人工/其他流程改班,不得用历史班次覆盖,转人工(需求4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '班次核验不符,转人工',
                  'current=' || v_cur || ' before=' || r.SHIFT_BEFORE);
          CONTINUE;
        END IF;

        -- ---------- 需求1：读班次真实起止 ----------
        pr_shift_span(r.EMPLOYEE_NO, r.LEAVE_DATE, TRIM(r.SHIFT_BEFORE), v_lo, v_hi, v_err);
        IF v_err IS NOT NULL OR v_lo IS NULL OR v_hi IS NULL THEN
          v_manual := v_manual + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'MANUAL:班次时刻不可得',
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '无法读取原班次真实起止时刻,不按默认时段切割,转人工(需求1/4)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '班次时段不可得,转人工', NVL(v_err, 'span is null'));
          CONTINUE;
        END IF;

        -- ---------- 需求3：同人同日全部有效请假并集 ----------
        -- 需求2 修正：本批【已被取消】的原写入明细不是"有效请假"，必须排除。
        --   取消单只生成 CANCEL_PAYCODE + RESTORE_SHIFT，原 WRITE_PAYCODE 明细的
        --   STATUS 仍是 SUCCESS（M3 删的是 Kronos 付码，不改本地状态），
        --   不排除就会把已取消的请假再次算进并集 -> 重切出来还是错的。
        SELECT t.s, t.e BULK COLLECT INTO v_fr, v_to
          FROM (SELECT d.ACT_START s, d.ACT_END e
                  FROM LEAVE_DAILY_DETAIL d
                 WHERE d.EMPLOYEE_NO = r.EMPLOYEE_NO
                   AND TRUNC(d.LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
                   AND d.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                   AND d.STATUS IN (PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                                    PKG_LEAVE_CONST.C_STATUS_PROCESSING)
                   AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
                   AND d.ACT_START IS NOT NULL
                   AND d.ACT_END   IS NOT NULL
                   AND d.ACT_END   > d.ACT_START
                   AND NOT EXISTS (
                         SELECT 1 FROM LEAVE_DAILY_DETAIL c
                          WHERE c.BATCH_ID = p_batch_id
                            AND c.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                            AND c.REF_DETAIL_ID = d.DETAIL_ID)
                 ORDER BY d.ACT_START, d.ACT_END) t;

        IF NVL(v_fr.COUNT, 0) = 0 THEN
          v_manual := v_manual + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'MANUAL:无有效请假时段',
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '同人同日查不到有效请假时段(ACT_START/ACT_END),无法计算切割区间,转人工(需求1)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '无有效请假时段,转人工', 'emp=' || r.EMPLOYEE_NO);
          CONTINUE;
        END IF;

        -- ---------- 合并重叠区间 ----------
        FOR j IN 1 .. v_fr.COUNT LOOP
          IF NOT v_have THEN
            v_cs := v_fr(j); v_ce := v_to(j); v_have := TRUE;
          ELSIF v_fr(j) <= v_ce THEN
            IF v_to(j) > v_ce THEN v_ce := v_to(j); END IF;
          ELSE
            v_ms.EXTEND; v_ms(v_ms.COUNT) := v_cs;
            v_me.EXTEND; v_me(v_me.COUNT) := v_ce;
            v_cs := v_fr(j); v_ce := v_to(j);
          END IF;
        END LOOP;
        IF v_have THEN
          v_ms.EXTEND; v_ms(v_ms.COUNT) := v_cs;
          v_me.EXTEND; v_me(v_me.COUNT) := v_ce;
        END IF;

        -- ---------- 裁到班次区间，丢弃无交集/过短 ----------
        FOR j IN 1 .. NVL(v_ms.COUNT, 0) LOOP
          v_cs := GREATEST(v_ms(j), v_lo);
          v_ce := LEAST(v_me(j), v_hi);
          IF v_ce > v_cs AND (v_ce - v_cs) * 1440 >= C_MIN_SEG_MIN THEN
            v_as.EXTEND; v_as(v_as.COUNT) := v_cs;
            v_ae.EXTEND; v_ae(v_ae.COUNT) := v_ce;
          END IF;
        END LOOP;

        IF NVL(v_as.COUNT, 0) = 0 THEN
          v_manual := v_manual + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'MANUAL:请假与班次无交集',
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '请假时段与当天班次无交集,数据不一致,转人工核对(需求1)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '请假与班次无交集,转人工',
                  'shift=' || TO_CHAR(v_lo, 'HH24:MI') || '-' || TO_CHAR(v_hi, 'HH24:MI'));
          CONTINUE;
        END IF;

        IF v_as.COUNT > 1 THEN
          -- 同日多笔不连续请假：KNI 一行只能表达一个隐藏段 -> 转人工
          v_manual := v_manual + 1;
          v_nseg := v_as.COUNT;          -- 集合方法先落变量，静态 SQL 里不能写 v_as.COUNT
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = 'MANUAL:多段请假(' || v_nseg || ')',
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                   '同日' || v_nseg || '笔不连续请假,KNI单行只能表达一个隐藏段,转人工(需求1/3)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id, r.RETRY_COUNT,
                  '多段请假,转人工', 'segs=' || v_as.COUNT);
          CONTINUE;
        END IF;

        -- ---------- 单段：算 StartTime + HideHours ----------
        v_start := TO_CHAR(v_as(1), 'HH24:MI');
        v_hours := ROUND((v_ae(1) - v_as(1)) * 24, 2);
        v_full  := (v_as(1) <= v_lo AND v_ae(1) >= v_hi);

        -- 可选：按旧接口口径扩到用餐边界（G_USE_MEAL=TRUE 才生效）
        IF G_USE_MEAL THEN
          pr_meal_span(r.EMPLOYEE_NO, r.LEAVE_DATE, TRIM(r.SHIFT_BEFORE), v_m1, v_m2);
          IF v_m1 IS NULL THEN
            v_m1 := TRUNC(r.LEAVE_DATE) + 12 / 24;   -- 兜底 12:00-14:00
            v_m2 := v_m1 + 2 / 24;
          END IF;
          IF v_as(1) <= v_lo AND v_ae(1) < v_hi AND v_ae(1) <= v_m2 THEN
            v_start := TO_CHAR(v_lo, 'HH24:MI');           -- 上半天：隐藏到用餐结束
            v_hours := ROUND((v_m2 - v_lo) * 24, 2);
          ELSIF v_as(1) > v_lo AND v_ae(1) >= v_hi AND v_as(1) >= v_m1 THEN
            v_start := TO_CHAR(v_m1, 'HH24:MI');           -- 下半天：用餐开始到班次结束
            v_hours := ROUND((v_hi - v_m1) * 24, 2);
          END IF;
        END IF;

        v_after := 'HIDE:' || v_start || ':' || TRIM(TO_CHAR(v_hours, '990.99'));
        v_basis := 'M6V2;班次=' || TRIM(r.SHIFT_BEFORE) ||
                   ' 区间=' || TO_CHAR(v_lo, 'HH24:MI') || '-' || TO_CHAR(v_hi, 'HH24:MI') ||
                   ' 请假=' || TO_CHAR(v_as(1), 'HH24:MI') || '-' || TO_CHAR(v_ae(1), 'HH24:MI');

        IF G_HIDE_ENABLED THEN
          -- 阶段B：真下发隐藏段
          v_ok_auto := v_ok_auto + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET SHIFT_AFTER = v_after,
                 CALC_BASIS  = SUBSTR(v_basis || ' 结论=隐藏段=' || v_after, 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PROCESSING, p_batch_id, r.RETRY_COUNT,
                  '隐藏段参数已算出,待KNI下发', v_after);
        ELSE
          IF v_full THEN
            -- 阶段A：全日请假走现有删整班链路（行为与第一版一致）
            v_ok_full := v_ok_full + 1;
            UPDATE LEAVE_DAILY_DETAIL
               SET SHIFT_AFTER = 'FULL_CUT',
                   CALC_BASIS  = SUBSTR(v_basis || ' 结论=全日切除(阶段A)', 1, 4000),
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
          ELSE
            -- 阶段A：部分请假只算参数，写 HOLD 挂起（不改状态、不判失败）
            v_hold := v_hold + 1;
            UPDATE LEAVE_DAILY_DETAIL
               SET SHIFT_AFTER = 'HOLD:' || v_after,
                   CALC_BASIS  = SUBSTR(v_basis || ' 结论=部分切割待启用 ' || v_after, 1, 4000),
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PROCESSING, p_batch_id, r.RETRY_COUNT,
                    '部分切割待启用(G_HIDE_ENABLED=FALSE),参数已算出未下发', v_after);
          END IF;
        END IF;

      EXCEPTION
        WHEN OTHERS THEN
          v_manual := v_manual + 1;
          v_emsg := SUBSTR(SQLERRM, 1, 200);   -- SQLERRM 不能出现在静态 SQL 里
          BEGIN
            UPDATE LEAVE_DAILY_DETAIL
               SET SHIFT_AFTER = 'MANUAL:异常',
                   EXCEPTION_FLAG = 'Y',
                   EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                     'M6准备阶段异常:' || v_emsg || ',转人工', 1, 4000),
                   STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id,
                  0, 'M6准备阶段异常', v_emsg);
      END;
    END LOOP;

    COMMIT;
    RETURN 'M6V2-PREP:auto=' || v_ok_auto || ' full=' || v_ok_full ||
           ' hold=' || v_hold || ' manual=' || v_manual || ' skip=' || v_skip ||
           ' wait=' || v_wait;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RETURN 'M6V2-PREP:ERR:' || SUBSTR(SQLERRM, 1, 300);
  END sp_prepare_cut;

  -- --------------------------------------------------------------------------
  -- S19：写后核验
  -- --------------------------------------------------------------------------
  FUNCTION sp_after_kni_cut_v2(p_batch_id IN VARCHAR2) RETURN VARCHAR2 IS
    PRAGMA AUTONOMOUS_TRANSACTION;
    CURSOR c_ck IS
      SELECT DETAIL_ID, EMPLOYEE_NO, LEAVE_DATE, SHIFT_BEFORE, SHIFT_AFTER, RETRY_COUNT
        FROM LEAVE_DAILY_DETAIL
       WHERE BATCH_ID = p_batch_id
         AND TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND NVL(EXCEPTION_FLAG, 'N') = 'N'
       ORDER BY EMPLOYEE_NO, LEAVE_DATE, ACTION_ORDER, DETAIL_ID;
    TYPE t_ck IS TABLE OF c_ck%ROWTYPE;
    v_rows t_ck;

    v_cur     VARCHAR2(200);
    v_ok      NUMBER := 0;
    v_ng      NUMBER := 0;
    v_null_af NUMBER := 0;
    v_hold    NUMBER := 0;
    v_hide    NUMBER := 0;
  BEGIN
    OPEN c_ck;
    FETCH c_ck BULK COLLECT INTO v_rows;
    CLOSE c_ck;

    IF NVL(v_rows.COUNT, 0) = 0 THEN
      RETURN 'M6V2-AFTER:no-row';
    END IF;

    FOR i IN 1 .. v_rows.COUNT LOOP
      DECLARE
        r c_ck%ROWTYPE := v_rows(i);
      BEGIN
        v_cur := f_cur_shift(r.EMPLOYEE_NO, r.LEAVE_DATE);

        IF r.SHIFT_AFTER IS NULL OR TRIM(r.SHIFT_AFTER) = '' THEN
          v_null_af := v_null_af + 1;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PROCESSING, p_batch_id, r.RETRY_COUNT,
                  'SHIFT_AFTER为空,S17未执行,保持PROCESSING待处理', 'current=' || v_cur);
          CONTINUE;
        END IF;

        IF TRIM(r.SHIFT_AFTER) LIKE 'HOLD%' THEN
          v_hold := v_hold + 1;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PROCESSING, p_batch_id, r.RETRY_COUNT,
                  '部分切割待启用,保持PROCESSING等G_HIDE_ENABLED=TRUE', r.SHIFT_AFTER);
          CONTINUE;
        END IF;

        IF TRIM(r.SHIFT_AFTER) LIKE 'HIDE:%' THEN
          -- 隐藏段模式：班次本身不变（不删不缩），Kronos 侧只多了 pay code edit。
          -- 本地没有可靠的装好判据（要查 pay code 表，字段口径未定），
          -- 这里按"KNI 已走到本步且明细仍 PROCESSING"视为已下发，实质核对交 M7 补偿。
          v_hide := v_hide + 1;
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, r.RETRY_COUNT,
                  '隐藏段已下发(KNI步骤已执行),实质核对交M7', r.SHIFT_AFTER);
          CONTINUE;
        END IF;

        IF TRIM(r.SHIFT_AFTER) = 'FULL_CUT' OR TRIM(r.SHIFT_AFTER) LIKE 'MANUAL%' THEN
          IF v_cur IS NULL OR TRIM(v_cur) <> TRIM(NVL(r.SHIFT_BEFORE, '~')) THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, r.RETRY_COUNT,
                    '整段切除已核验(原班次已不在有效排班)',
                    'before=' || r.SHIFT_BEFORE || ' current=' || NVL(v_cur, 'NULL'));
            v_ok := v_ok + 1;
          ELSE
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                   RETRY_COUNT = NVL(RETRY_COUNT, 0) + 1,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_RETRY, p_batch_id, r.RETRY_COUNT,
                    '整段切除未生效:原班次仍存在', 'current=' || v_cur);
            v_ng := v_ng + 1;
          END IF;
        ELSE
          v_null_af := v_null_af + 1;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PROCESSING, p_batch_id, r.RETRY_COUNT,
                  'SHIFT_AFTER格式未识别,保持PROCESSING', r.SHIFT_AFTER);
        END IF;

      EXCEPTION
        WHEN OTHERS THEN
          v_ng := v_ng + 1;
          pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_FAILED, p_batch_id,
                  0, '写后核验异常', SQLERRM);
      END;
    END LOOP;

    BEGIN
      pkg_leave_parse.refresh_doc_status(p_batch_id);
    EXCEPTION
      WHEN OTHERS THEN NULL;
    END;

    COMMIT;
    RETURN 'M6V2-AFTER:ok=' || v_ok || ' hide=' || v_hide || ' ng=' || v_ng ||
           ' hold=' || v_hold || ' noshift=' || v_null_af;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RETURN 'M6V2-AFTER:ERR:' || SUBSTR(SQLERRM, 1, 300);
  END sp_after_kni_cut_v2;

  -- --------------------------------------------------------------------------
  -- sp_recalc_after_restore：需求2 —— M4 整班还原后的"重新计算"
  -- --------------------------------------------------------------------------
  -- 场景：某员工某天有两笔请假 A(08:00-12:00) 与 B(14:00-18:00)，都已 SUCCESS 并切割。
  --   现在取消 A。M4 把原班次整个加回来 -> B 的切割效果被一并抹掉（14:00-18:00 又变上班）。
  -- 本过程在 M4 还原完成后运行：
  --   ① 查当天【剩余有效请假】（排除本批已被取消的原明细）
  --   ② 有剩余 -> 生成一条 SHIFT_CUT 明细（PENDING），S16 认领后由 S17 用同一套
  --      并集/差集逻辑重算，S18/S18b 重新下发
  --   ③ 无剩余 -> 整班还原就是正确答案，不动
  -- 只写明细表；不调 API、不改 Kronos。
  -- --------------------------------------------------------------------------
  FUNCTION sp_recalc_after_restore(p_batch_id IN VARCHAR2) RETURN VARCHAR2 IS
    -- KNI 的 DB Step 用 SELECT ... FROM DUAL 调函数，函数内做 DML/COMMIT
    -- 必须自治事务，否则 ORA-14551；也与 S11 外层事务解耦（S11 由 sp_after_kni_restore 收口）
    PRAGMA AUTONOMOUS_TRANSACTION;
    CURSOR c_rest IS
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.DOC_NO, d.DOC_VERSION,
             d.KRONOS_PAYCODE, d.SHIFT_BEFORE
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.DETAIL_ID;
    TYPE t_rest IS TABLE OF c_rest%ROWTYPE;
    v_rows t_rest;
    v_gen  NUMBER := 0;   -- 生成的 SHIFT_CUT 明细数
    v_none NUMBER := 0;   -- 无剩余请假，整班还原即正确
    v_has  NUMBER := 0;   -- 本批已有同人同日的切割明细，跳过
    v_bad  NUMBER := 0;   -- 异常
  BEGIN
    OPEN c_rest;
    FETCH c_rest BULK COLLECT INTO v_rows;
    CLOSE c_rest;

    FOR i IN 1 .. NVL(v_rows.COUNT, 0) LOOP
      DECLARE
        r    c_rest%ROWTYPE := v_rows(i);
        v_n  NUMBER;
        v_s  DATE;
        v_e  DATE;
        v_ex NUMBER;
      BEGIN
        -- 当天剩余有效请假：SUCCESS 的写入明细，且不在本批"已取消"之列
        SELECT COUNT(*), MIN(d.ACT_START), MAX(d.ACT_END)
          INTO v_n, v_s, v_e
          FROM LEAVE_DAILY_DETAIL d
         WHERE d.EMPLOYEE_NO = r.EMPLOYEE_NO
           AND TRUNC(d.LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
           AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
           AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
           AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
           AND d.ACT_START IS NOT NULL
           AND d.ACT_END   IS NOT NULL
           AND d.ACT_END   > d.ACT_START
           AND NOT EXISTS (
                 SELECT 1 FROM LEAVE_DAILY_DETAIL c
                  WHERE c.BATCH_ID = p_batch_id
                    AND c.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                    AND c.REF_DETAIL_ID = d.DETAIL_ID);

        IF NVL(v_n, 0) = 0 THEN
          v_none := v_none + 1;
          CONTINUE;
        END IF;

        -- 防重复生成（两种来源都要挡）：
        --   ① 本批该人该日有【新增写入】明细 -> S15(sp_mark_result) 会逐条派生 SHIFT_CUT，
        --      S17 处理时按"当天全部有效请假"重算，覆盖范围已经完整，这里不再插
        --   ② 本批该人该日已有 SHIFT_CUT 明细（含 S15 已派生 / 前面循环已生成）
        SELECT COUNT(*) INTO v_ex
          FROM LEAVE_DAILY_DETAIL w
         WHERE w.BATCH_ID = p_batch_id
           AND w.EMPLOYEE_NO = r.EMPLOYEE_NO
           AND TRUNC(w.LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
           AND NVL(w.EXCEPTION_FLAG, 'N') = 'N'
           AND ( w.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
              OR w.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT );
        IF v_ex > 0 THEN
          v_has := v_has + 1;
          CONTINUE;
        END IF;

        INSERT INTO LEAVE_DAILY_DETAIL
            (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
             TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE, REF_DETAIL_ID,
             ACT_START, ACT_END, CALC_BASIS, SHIFT_BEFORE, STATUS)
        VALUES
            (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, p_batch_id, r.DOC_NO, r.DOC_VERSION,
             r.EMPLOYEE_NO, r.LEAVE_DATE,
             PKG_LEAVE_CONST.C_TASK_SHIFT_CUT, 9, r.KRONOS_PAYCODE, r.DETAIL_ID,
             v_s, v_e,
             SUBSTR('{"derive":"M4还原后按剩余有效请假重算切割(需求2)",' ||
                    '"restore_detail":' || r.DETAIL_ID ||
                    ',"remain_cnt":' || v_n || '}', 1, 4000),
             r.SHIFT_BEFORE, PKG_LEAVE_CONST.C_STATUS_PENDING);

        v_gen := v_gen + 1;
        pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, 0,
                '还原后仍有' || v_n || '笔有效请假,已生成重算切割明细交S16',
                'shift=' || NVL(r.SHIFT_BEFORE, 'NULL') ||
                ' remain=' || NVL(v_n, 0));
      EXCEPTION
        WHEN OTHERS THEN
          v_bad := v_bad + 1;
          BEGIN
            pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_SUCCESS, p_batch_id, 0,
                    '重算切割明细生成失败(不影响已完成的整班还原)', SUBSTR(SQLERRM, 1, 300));
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
      END;
    END LOOP;

    COMMIT;
    RETURN 'M6V2-RECALC:gen=' || v_gen || ' fullrestore=' || v_none ||
           ' exists=' || v_has || ' err=' || v_bad;
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RETURN 'M6V2-RECALC:ERR:' || SUBSTR(SQLERRM, 1, 300);
  END sp_recalc_after_restore;

  -- --------------------------------------------------------------------------
  -- 74号新增：sp_recalc_wait —— 无排班历史明细的跨批补偿重挂
  -- 由 S02 建批后调用（见 74.3）。扫全库 WAIT_RECALC 明细，当前已能查到
  -- 有效班次的重挂到新批 + 状态回 PENDING，交本轮 S16/S17 按当前班次重算。
  -- 🔒 全程只写明细表和日志，不碰 Kronos；幂等（重挂后状态变 PENDING 不再命中）。
  -- --------------------------------------------------------------------------
  PROCEDURE sp_recalc_wait(p_batch_id IN VARCHAR2) IS
    PRAGMA AUTONOMOUS_TRANSACTION;   -- KNI DB Step 内做 DML 必须自治，否则 ORA-14551
    v_cnt       NUMBER := 0;
    v_skip      NUMBER := 0;
    v_cur       VARCHAR2(200);
    v_isrunning NUMBER := 0;
  BEGIN
    -- 防御：目标批必须是当前 RUNNING 批，避免挂到不存在/DONE 批造成二次悬空
    SELECT COUNT(*) INTO v_isrunning
      FROM LEAVE_BATCH
     WHERE BATCH_ID = p_batch_id AND BATCH_STATUS = 'RUNNING';
    IF v_isrunning = 0 THEN
      RETURN;
    END IF;

    FOR r IN (
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, d.BATCH_ID AS OLD_BATCH,
             d.RETRY_COUNT, d.EXCEPTION_REASON
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.STATUS = 'WAIT_RECALC'
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND NVL(d.EXCEPTION_FLAG, 'N') = 'N'
         AND TRUNC(d.LEAVE_DATE) < TRUNC(SYSDATE) - 90
       ORDER BY d.LEAVE_DATE, d.DETAIL_ID
    ) LOOP
      BEGIN
        -- 人员主数据缺失 → 环境差异，继续等（不转人工、不重挂）
        IF NOT f_emp_exists(r.EMPLOYEE_NO) THEN
          v_skip := v_skip + 1;
          CONTINUE;
        END IF;

        -- 重新校验当前排班：仍无班次 / 查询报错 → 继续等
        v_cur := f_cur_shift(r.EMPLOYEE_NO, r.LEAVE_DATE);
        IF v_cur IS NULL OR v_cur LIKE 'ERR:%' THEN
          v_skip := v_skip + 1;
          CONTINUE;
        END IF;

        -- 排班已补：重挂到当前批 + 回 PENDING + 清等待标记
        -- SHIFT_AFTER 留空，由 S17 按当前班次重新算出 HIDE/FULL_CUT
        UPDATE LEAVE_DAILY_DETAIL
           SET BATCH_ID = p_batch_id,
               STATUS = PKG_LEAVE_CONST.C_STATUS_PENDING,
               SHIFT_AFTER = NULL,
               EXCEPTION_REASON = SUBSTR(NVL(r.EXCEPTION_REASON || ';', '') ||
                 '排班已补(' || v_cur || '),重挂批次' || p_batch_id || '待重算(74号)', 1, 4000),
               UPDATED_TIME = SYSDATE
         WHERE DETAIL_ID = r.DETAIL_ID;
        pr_log2(r.DETAIL_ID, PKG_LEAVE_CONST.C_STATUS_PENDING, p_batch_id, r.RETRY_COUNT,
                'WAIT_RECALC:排班已补,重挂待重算',
                'shift=' || v_cur || ' from=' || r.OLD_BATCH);
        v_cnt := v_cnt + 1;
      EXCEPTION
        WHEN OTHERS THEN
          pr_log2(r.DETAIL_ID, 'WAIT_RECALC', p_batch_id, r.RETRY_COUNT,
                  '等待重算重挂异常:' || SUBSTR(SQLERRM, 1, 200));
      END;
    END LOOP;

    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_recalc_wait 批次' || p_batch_id ||
                         ' 重挂=' || v_cnt || ' 继续等待=' || v_skip);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_recalc_wait;

END pkg_shift_cut_v2;
/

-- ============================================================================
-- [PART 6/8] PKG_LEAVE_COMPENSATE 包体 (HIDE口径对齐 + DELETE_CUT_SHIFT重挂 + 防超长)
-- ============================================================================

-- ============================================================================
-- 56.2 pkg_leave_compensate 包体 —— 72号 71列重构修复版
-- 生成：2026-11-26（在 56.2 基础上仅修承载付码取数，其余逐字未动）
-- 修复点：原 api_query_kronos 第80/83行查
--   BPM_LEAVE_TYPE_MAP.VERIFY_PAYCODE / .KRONOS_PAYCODE（71号已删两列）
--   → ORA-00904 "M"."KRONOS_PAYCODE" → 包体 INVALID → IF6/S20 不可用。
--   按 67/71 号定案：明细.KRONOS_PAYCODE 已是 M2 按工作日历派生的真实付码，
--   自身即承载小时，核对直接取自身（与 05 包 pr_m5_verify_paycode 恒等函数同口径）。
-- 编译：整段选中 CREATE OR REPLACE PACKAGE BODY ... END; / 一次 F8。
-- ============================================================================
CREATE OR REPLACE PACKAGE BODY pkg_leave_compensate IS

  -- 本地视图核对总开关：TRUE=走本地视图核对；FALSE=退回未配置(全部保守处理)
  -- 本轮上线置 TRUE。若需临时停用，改此值重编译本包体即可，无需改其他对象。
  G_LOCAL_VERIFY BOOLEAN := TRUE;

  -- --------------------------------------------------------------------------
  -- 自治事务日志(需求9) —— 与 06 号原包一致，未改动
  -- --------------------------------------------------------------------------
  PROCEDURE pr_log(p_detail_id IN NUMBER,
                   p_step_code IN VARCHAR2,
                   p_status    IN VARCHAR2,
                   p_batch_id  IN VARCHAR2,
                   p_retry     IN NUMBER DEFAULT 0,
                   p_err       IN VARCHAR2 DEFAULT NULL,
                   p_rec_id    IN VARCHAR2 DEFAULT NULL,
                   p_resp      IN VARCHAR2 DEFAULT NULL) IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    INSERT INTO LEAVE_PROCESS_LOG
        (LOG_ID, DETAIL_ID, STEP_CODE, STATUS, BATCH_ID, RETRY_COUNT,
         ERROR_MESSAGE, KRONOS_RECORD_ID, API_RESPONSE)
    VALUES
        (SEQ_LEAVE_PROCESS_LOG.NEXTVAL, p_detail_id, p_step_code, p_status,
         p_batch_id, p_retry, p_err, p_rec_id, p_resp);
    COMMIT;
  END pr_log;

  -- --------------------------------------------------------------------------
  -- api_query_kronos：Kronos 实际数据核对（本地视图通道）
  -- 判据与 M3~M6 写后核对同源，按 TASK_TYPE 分派；出参语义见 44 号说明。
  -- --------------------------------------------------------------------------
  PROCEDURE api_query_kronos(p_detail_id    IN  NUMBER,
                             p_actual_done  OUT BOOLEAN,
                             p_actual_state OUT VARCHAR2) IS
    v_d          LEAVE_DAILY_DETAIL%ROWTYPE;
    v_personid   VARCHAR2(50);
    v_vpay       VARCHAR2(100);
    v_expect     NUMBER;
    v_cnt        NUMBER := 0;
    v_sum_sec    NUMBER := 0;
    v_target_wft VARCHAR2(100);
    v_shift_ids  VARCHAR2(2000);
    v_want_shift VARCHAR2(100);
  BEGIN
    p_actual_done  := FALSE;
    p_actual_state := 'NOT_VERIFIABLE';

    IF NOT G_LOCAL_VERIFY THEN
      p_actual_state := 'API_QUERY_NOT_CONFIGURED';
      RETURN;
    END IF;

    BEGIN
      SELECT * INTO v_d FROM LEAVE_DAILY_DETAIL WHERE DETAIL_ID = p_detail_id;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        p_actual_state := 'NO_DETAIL';
        RETURN;
    END;

    -- 跨环境不同源保护：人员主数据必须能在 Kronos 视图查到 PERSONID
    BEGIN
      EXECUTE IMMEDIATE
        'SELECT MAX(personid) FROM vp_employeev42 WHERE personnum = :1'
        INTO v_personid USING v_d.EMPLOYEE_NO;
    EXCEPTION
      WHEN OTHERS THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
    END;
    IF v_personid IS NULL OR LENGTH(v_personid) = 0 THEN
      p_actual_state := 'NOT_VERIFIABLE';
      RETURN;
    END IF;

    -- M5 写入：承载付码当日去重合计 vs 期望时长
    -- 72号修复：71号删了 BPM_LEAVE_TYPE_MAP.VERIFY_PAYCODE/.KRONOS_PAYCODE，
    --   且 67号起核对统一按明细真实付码（05 包 pr_m5_verify_paycode 恒等），
    --   直接取明细付码，不再查映射表。
    IF v_d.TASK_TYPE = 'WRITE_PAYCODE' THEN
      v_vpay := v_d.KRONOS_PAYCODE;
      IF v_vpay IS NULL THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
      END IF;

      v_expect := ROUND(NVL(v_d.ACT_DURATION, 0) * 3600);
      BEGIN
        EXECUTE IMMEDIATE
          'SELECT COUNT(*), NVL(SUM(g.sec), 0) FROM ( ' ||
          '  SELECT t.WFCTOTALID, MAX(t.TIMEINSECONDS) AS sec ' ||
          '    FROM vp_totals t ' ||
          '   WHERE t.PERSONNUM = :1 ' ||
          '     AND TRUNC(t.APPLYDATE) = TRUNC(:2) ' ||
          '     AND t.PAYCODENAME = :3 ' ||
          '   GROUP BY t.WFCTOTALID ) g'
          INTO v_cnt, v_sum_sec
          USING v_d.EMPLOYEE_NO, v_d.LEAVE_DATE, v_vpay;
      EXCEPTION
        WHEN OTHERS THEN
          p_actual_state := 'NOT_VERIFIABLE';
          RETURN;
      END;

      p_actual_state := 'NORMAL';
      IF v_cnt = 0 THEN
        p_actual_done := FALSE;
      ELSIF v_sum_sec + 60 >= v_expect AND v_sum_sec - 60 <= v_expect THEN
        p_actual_done := TRUE;
      ELSIF v_sum_sec + 60 < v_expect THEN
        p_actual_done := FALSE;
      ELSE
        p_actual_state := 'CONFLICT';
      END IF;

    -- M3 取消：目标发生是否已消失
    ELSIF v_d.TASK_TYPE = 'CANCEL_PAYCODE' THEN
      IF v_d.M3_TARGET_IDS IS NULL THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
      END IF;
      v_target_wft := TRIM(SUBSTR(v_d.M3_TARGET_IDS, 1,
                                  INSTR(v_d.M3_TARGET_IDS || '/', '/') - 1));
      IF v_target_wft IS NULL OR LENGTH(v_target_wft) = 0 THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
      END IF;
      BEGIN
        EXECUTE IMMEDIATE
          'SELECT COUNT(*) FROM vp_totals t ' ||
          ' WHERE TO_CHAR(t.WFCTOTALID) = :1 ' ||
          '   AND t.PERSONNUM = :2 ' ||
          '   AND TRUNC(t.APPLYDATE) = TRUNC(:3)'
          INTO v_cnt
          USING v_target_wft, v_d.EMPLOYEE_NO, v_d.LEAVE_DATE;
      EXCEPTION
        WHEN OTHERS THEN
          p_actual_state := 'NOT_VERIFIABLE';
          RETURN;
      END;
      p_actual_state := 'NORMAL';
      p_actual_done  := (v_cnt = 0);

    -- M4 还原 / M6 切割：当日有效排班与 SHIFT_BEFORE 的关系
    ELSIF v_d.TASK_TYPE IN ('RESTORE_SHIFT', 'SHIFT_CUT') THEN
      -- 2026-12-17 修复: 隐藏段模式(HIDE:%)不删除 shiftassignmnt 原班次,
      -- 不能用"原班次消失"判据核对, 保守返回 NOT_VERIFIABLE 避免误把 SUCCESS 改 FAILED
      IF v_d.TASK_TYPE = 'SHIFT_CUT' AND TRIM(NVL(v_d.SHIFT_AFTER, '')) LIKE 'HIDE:%' THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
      END IF;
      IF v_d.SHIFT_BEFORE IS NULL THEN
        p_actual_state := 'NOT_VERIFIABLE';
        RETURN;
      END IF;
      v_want_shift := TRIM(v_d.SHIFT_BEFORE);
      BEGIN
        EXECUTE IMMEDIATE
          'SELECT LISTAGG(sa.shiftcodeid, '','') WITHIN GROUP (ORDER BY sa.shiftcodeid) ' ||
          '  FROM shiftassignmnt sa ' ||
          ' WHERE sa.employeeid = :1 ' ||
          '   AND TRUNC(sa.shiftstartdate) = TRUNC(:2) ' ||
          '   AND sa.deletedsw = 0 AND sa.shifttypeid = 1'
          INTO v_shift_ids
          USING v_personid, v_d.LEAVE_DATE;
      EXCEPTION
        WHEN OTHERS THEN
          p_actual_state := 'NOT_VERIFIABLE';
          RETURN;
      END;
      p_actual_state := 'NORMAL';
      IF v_d.TASK_TYPE = 'RESTORE_SHIFT' THEN
        p_actual_done := (v_shift_ids IS NOT NULL AND
                          INSTR(',' || v_shift_ids || ',',
                                ',' || v_want_shift || ',') > 0);
      ELSE
        p_actual_done := (v_shift_ids IS NULL OR
                          INSTR(',' || v_shift_ids || ',',
                                ',' || v_want_shift || ',') = 0);
      END IF;

    ELSE
      p_actual_state := 'NOT_VERIFIABLE';
    END IF;

  EXCEPTION
    WHEN OTHERS THEN
      p_actual_done  := FALSE;
      p_actual_state := 'NOT_VERIFIABLE';
  END api_query_kronos;

  -- --------------------------------------------------------------------------
  -- sp_compensate ：与 44.1 逐字一致，未改动
  -- --------------------------------------------------------------------------
  PROCEDURE sp_compensate(p_batch_id IN VARCHAR2) IS
    v_done    BOOLEAN;
    v_state   VARCHAR2(200);
    v_fixed   NUMBER := 0;
    v_retry   NUMBER := 0;
    v_conf    NUMBER := 0;
    v_skipped NUMBER := 0;
  BEGIN
    FOR r IN (
      SELECT d.*
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.BATCH_ID = p_batch_id
         AND ( d.STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED
            OR (d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
                AND d.UPDATED_TIME < SYSDATE - 10 / 1440)
            OR (d.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                AND EXISTS (SELECT 1
                              FROM LEAVE_DOC_STATUS s
                             WHERE s.DOC_NO      = d.DOC_NO
                               AND s.DOC_VERSION = d.DOC_VERSION
                               AND s.DOC_STATUS  <> 'COMPLETED')) )
       ORDER BY EMPLOYEE_NO, LEAVE_DATE, DETAIL_ID)
    LOOP
      BEGIN
        api_query_kronos(r.DETAIL_ID, v_done, v_state);

        IF v_state = 'NOT_VERIFIABLE' THEN
          pr_log(r.DETAIL_ID, C_STEP_M7, 'SKIP', p_batch_id, r.RETRY_COUNT,
                 '补偿:Kronos本地视图不可核对(跨环境/主数据缺失/异常),保守跳过不改状态',
                 r.KRONOS_RECORD_ID, v_state);
          v_skipped := v_skipped + 1;
          CONTINUE;
        END IF;

        IF v_state IN ('API_QUERY_NOT_CONFIGURED', 'NOT_IMPLEMENTED', 'NO_DETAIL') THEN
          IF r.STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_RETRY,
                   p_batch_id, r.RETRY_COUNT,
                   '补偿:查询通道不可用,置待重试(需求8)', NULL, v_state);
            v_retry := v_retry + 1;
          ELSE
            v_skipped := v_skipped + 1;
          END IF;
          CONTINUE;
        END IF;

        IF v_state = 'CONFLICT' THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                                    '补偿核对:Kronos 实际数据与本地状态冲突,转人工(需求8)', 1, 4000),
                 STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_FAILED,
                 p_batch_id, r.RETRY_COUNT, '补偿核对:实际与本地冲突,转人工',
                 r.KRONOS_RECORD_ID, v_state);
          v_conf := v_conf + 1;
        ELSIF v_done AND r.STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                                    '补偿修正:Kronos 实际已符合预期,本地状态修正为成功,避免重复写入(需求8)', 1, 4000),
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_SUCCESS,
                 p_batch_id, r.RETRY_COUNT,
                 '补偿修正:实际已符合预期,本地修正为成功', r.KRONOS_RECORD_ID, v_state);
          v_fixed := v_fixed + 1;
        ELSIF v_done AND r.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
          NULL;
        ELSE
          IF r.STATUS <> PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_RETRY,
                   p_batch_id, r.RETRY_COUNT,
                   '补偿:Kronos 实际未符合预期,置待重试(需求8)', NULL, v_state);
            v_retry := v_retry + 1;
          ELSE
            UPDATE LEAVE_DAILY_DETAIL
               SET EXCEPTION_FLAG = 'Y',
                   EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
                                      '补偿核对:本地成功但 Kronos 实际无记录,转人工(需求8)', 1, 4000),
                   STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = r.DETAIL_ID;
            pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_FAILED,
                   p_batch_id, r.RETRY_COUNT, '补偿核对:本地成功但 Kronos 无记录,转人工',
                   r.KRONOS_RECORD_ID, v_state);
            v_conf := v_conf + 1;
          END IF;
        END IF;
      EXCEPTION
        WHEN OTHERS THEN
          pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_FAILED,
                 p_batch_id, r.RETRY_COUNT, SQLERRM);
      END;
    END LOOP;

    pkg_leave_parse.refresh_doc_status(p_batch_id);
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_compensate 批次 ' || p_batch_id ||
                         ' 修正成功 ' || v_fixed || ' / 置待重试 ' || v_retry ||
                         ' / 冲突转人工 ' || v_conf || ' / 保守跳过 ' || v_skipped);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_compensate;

  -- --------------------------------------------------------------------------
  -- sp_close_batch ：与 44.1 逐字一致，未改动
  -- --------------------------------------------------------------------------
  PROCEDURE sp_close_batch(p_batch_id IN VARCHAR2) IS
    v_doc   NUMBER;
    v_total NUMBER;
    v_ok    NUMBER;
    v_fail  NUMBER;
    v_retry NUMBER;
    v_exc   NUMBER;
  BEGIN
    pkg_leave_parse.refresh_doc_status(p_batch_id);

    SELECT COUNT(DISTINCT DOC_NO || '#' || TO_CHAR(DOC_VERSION))
      INTO v_doc
      FROM LEAVE_DAILY_DETAIL
     WHERE BATCH_ID = p_batch_id;

    SELECT COUNT(*),
           NVL(SUM(CASE WHEN STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS THEN 1 ELSE 0 END), 0),
           NVL(SUM(CASE WHEN STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED  THEN 1 ELSE 0 END), 0),
           NVL(SUM(CASE WHEN STATUS IN (PKG_LEAVE_CONST.C_STATUS_RETRY,
                                        PKG_LEAVE_CONST.C_STATUS_PENDING) THEN 1 ELSE 0 END), 0),
           NVL(SUM(CASE WHEN EXCEPTION_FLAG = 'Y' THEN 1 ELSE 0 END), 0)
      INTO v_total, v_ok, v_fail, v_retry, v_exc
      FROM LEAVE_DAILY_DETAIL
     WHERE BATCH_ID = p_batch_id;

    DBMS_OUTPUT.PUT_LINE('======== 批次 ' || p_batch_id || ' 收尾汇总 ========');
    DBMS_OUTPUT.PUT_LINE('涉及单据数 : ' || v_doc);
    DBMS_OUTPUT.PUT_LINE('明细总数   : ' || v_total);
    DBMS_OUTPUT.PUT_LINE('处理成功   : ' || v_ok);
    DBMS_OUTPUT.PUT_LINE('处理失败   : ' || v_fail);
    DBMS_OUTPUT.PUT_LINE('待处理/待重试: ' || v_retry);
    DBMS_OUTPUT.PUT_LINE('异常转人工 : ' || v_exc);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_close_batch;

  -- ==========================================================================
  -- 56 号新增：sp_requeue_retry —— RETRY 闭环核心
  -- ==========================================================================
  PROCEDURE sp_requeue_retry(p_new_batch_id IN VARCHAR2) IS
    v_cnt       NUMBER := 0;
    v_manual    NUMBER := 0;
    v_new_retry NUMBER;
    v_is_running NUMBER := 0;
  BEGIN
    -- 空批号保护（f_new_batch 撞串行门返回 NULL 时，S02 分支会在调用前就 RETURN，
    -- 这里再做一层防御，避免误把历史 RETRY 挂到 NULL 批）
    IF p_new_batch_id IS NULL OR LENGTH(p_new_batch_id) = 0 THEN
      DBMS_OUTPUT.PUT_LINE('sp_requeue_retry 跳过：新批号为空');
      RETURN;
    END IF;

    -- 🔴 目标批必须是当前 RUNNING 批（防御）：
    --   ① 游标条件是 BATCH_ID <> p_new_batch_id，若传入的是假批号/DONE批，
    --      会把历史 RETRY 全量重挂过去 → 误挂到不存在的批，链路取不到、二次悬空；
    --   ② 有了这道闸，才能用一个不存在的批号做"零写库通道自检"（见 56.3 V2）。
    SELECT COUNT(*) INTO v_is_running
      FROM LEAVE_BATCH
     WHERE BATCH_ID = p_new_batch_id
       AND BATCH_STATUS = 'RUNNING';
    IF v_is_running = 0 THEN
      DBMS_OUTPUT.PUT_LINE('sp_requeue_retry 跳过：批 ' || p_new_batch_id ||
                           ' 不是当前 RUNNING 批，不重挂');
      RETURN;
    END IF;

    -- ------------------------------------------------------------------------
    -- ① 达上限的 RETRY → FAILED + 转人工，不再重挂（避免无限循环）
    --    口径与 sp_mark_result 一致：v_retry = NVL(RETRY_COUNT,0)+1; >= LIMIT 则 FAILED
    -- ------------------------------------------------------------------------
    FOR r IN (
      SELECT d.DETAIL_ID, d.RETRY_COUNT, d.BATCH_ID
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY
         AND d.EXCEPTION_FLAG = 'N'
         AND NVL(d.RETRY_COUNT, 0) + 1 >= PKG_LEAVE_CONST.C_RETRY_LIMIT
         AND (d.BATCH_ID IS NULL OR d.BATCH_ID <> p_new_batch_id)
         AND d.TASK_TYPE IN ('WRITE_PAYCODE', 'CANCEL_PAYCODE',
                             'RESTORE_SHIFT', 'SHIFT_CUT', 'DELETE_CUT_SHIFT')
    ) LOOP
      UPDATE LEAVE_DAILY_DETAIL
         SET STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
             EXCEPTION_FLAG = 'Y',
             EXCEPTION_REASON = SUBSTR(NVL(EXCEPTION_REASON || ';', '') ||
               'RETRY跨批重挂累计' || (NVL(r.RETRY_COUNT, 0) + 1) ||
               '次达上限,转人工(56号RETRY闭环)', 1, 4000),
             UPDATED_TIME = SYSDATE
       WHERE DETAIL_ID = r.DETAIL_ID;
      pr_log(r.DETAIL_ID, C_STEP_M7, PKG_LEAVE_CONST.C_STATUS_FAILED,
             p_new_batch_id, NVL(r.RETRY_COUNT, 0) + 1,
             'RETRY闭环:重试达上限转人工,原批次=' || NVL(r.BATCH_ID, '(空)'),
             NULL, NVL(r.BATCH_ID, '(空)'));
      v_manual := v_manual + 1;
    END LOOP;

    -- ------------------------------------------------------------------------
    -- ② 未达上限的 RETRY → 重挂到新批、次数 +1、状态保持 RETRY
    --    ⚠ 不改成 PENDING：sp_claim 本就认 PENDING/RETRY，保持 RETRY 可使
    --      本轮未跑到该步时下轮仍能再次重挂；改 PENDING 反而使重挂条件失效。
    --    每次重挂前写 REQUEUE 日志，API_RESPONSE 存原批次 → 追溯链不断。
    -- ------------------------------------------------------------------------
    FOR r IN (
      SELECT d.DETAIL_ID, d.RETRY_COUNT, d.BATCH_ID
        FROM LEAVE_DAILY_DETAIL d
       WHERE d.STATUS = PKG_LEAVE_CONST.C_STATUS_RETRY
         AND d.EXCEPTION_FLAG = 'N'
         AND NVL(d.RETRY_COUNT, 0) + 1 < PKG_LEAVE_CONST.C_RETRY_LIMIT
         AND (d.BATCH_ID IS NULL OR d.BATCH_ID <> p_new_batch_id)
         AND d.TASK_TYPE IN ('WRITE_PAYCODE', 'CANCEL_PAYCODE',
                             'RESTORE_SHIFT', 'SHIFT_CUT', 'DELETE_CUT_SHIFT')
       ORDER BY d.DETAIL_ID
    ) LOOP
      v_new_retry := NVL(r.RETRY_COUNT, 0) + 1;
      pr_log(r.DETAIL_ID, C_STEP_M7, 'REQUEUE', p_new_batch_id, v_new_retry,
             'RETRY跨批重挂:原批次=' || NVL(r.BATCH_ID, '(空)') ||
             ' → 新批次=' || p_new_batch_id || ',交本轮各Step重新领取',
             NULL, NVL(r.BATCH_ID, '(空)'));
      UPDATE LEAVE_DAILY_DETAIL
         SET BATCH_ID = p_new_batch_id,
             RETRY_COUNT = v_new_retry,
             UPDATED_TIME = SYSDATE
       WHERE DETAIL_ID = r.DETAIL_ID;
      v_cnt := v_cnt + 1;
    END LOOP;

    COMMIT;
    DBMS_OUTPUT.PUT_LINE('sp_requeue_retry 批次 ' || p_new_batch_id ||
                         ' REQUEUE=' || v_cnt || ' MANUAL=' || v_manual);
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END sp_requeue_retry;

END pkg_leave_compensate;
/

-- ============================================================================
-- [PART 7/8] PKG_LEAVE_BATCH 包体 (串行门防竞态 + S02阻断防串批)
-- ============================================================================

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
             REMARK       = SUBSTR('[' || p_step || '] ' || p_err, 1, 500)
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
  --   但硬加闸门会:①残留明细卡RUNNING→f_new_batch串行门返回NULL→整链停摆;
  --   ②废掉56号RETRY跨批重挂闭环(旧批DONE是新批建批前提)。故本补丁只做可观测性:
  --   批次照常DONE,把本批未成功明细固化到 LEAVE_BATCH.REMARK + f_run 返回值(KNI日志),
  --   让"静默成功"变成"一眼可见"。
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
           ' (批次照常DONE,不影响下轮)';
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
    -- ① 串行门:已有 RUNNING 批次 → 本轮跳过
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
           REMARK       = SUBSTR(p_remark, 1, 500)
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
        pkg_leave_task.sp_claim('M5', v_batch);         -- 🔴 必须:采写前基线 + 需求6.2 校验 + 置 PROCESSING
      WHEN 'S13' THEN
        pkg_leave_task.sp_write_paycode(v_batch);
      WHEN 'S15' THEN
        pkg_leave_task.sp_after_kni_write(v_batch);     -- 增量核对 + 派生 M6

      -- ---------------- M6(班次切割) ----------------
      WHEN 'S16' THEN
        pkg_leave_task.sp_claim('M6', v_batch);         -- 🔴 必须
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
        pkg_leave_compensate.sp_close_batch(v_batch);
        -- 61号/P1-8 可观测性补丁:批次照常DONE(状态机/56号闭环零改动),
        --   仅把本批未完成明细汇总固化到 REMARK + f_run 返回值,消除静默成功。
        v_ret := f_close_summary(v_batch);
        sp_finish_batch(v_batch, 'DONE', SUBSTR(v_ret, 1, 500));
        COMMIT;
        RETURN 'OK:S21:DONE:' || v_ret;

      ELSE
        COMMIT;
        RETURN 'SKIP:unknown-step:' || v_step;
    END CASE;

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

-- ============================================================================
-- [PART 8/8] 补丁后一键校验 (应全部 VALID、错误行数 = 0、3 个新索引齐全)
-- ============================================================================
SELECT object_name, object_type, status
  FROM user_objects
 WHERE object_name IN (
         'PKG_LEAVE_CONST', 'PKG_LEAVE_PARSE', 'PKG_LEAVE_TASK',
         'PKG_LEAVE_CFG_SYNC', 'PKG_LEAVE_FULL_DAY', 'PKG_LEAVE_CUT_CLEAR',
         'PKG_SHIFT_CUT_V2', 'PKG_LEAVE_COMPENSATE', 'PKG_LEAVE_BATCH'
       )
 ORDER BY object_name, object_type;

SELECT name, type, line, position, text
  FROM user_errors
 WHERE name LIKE 'PKG_%LEAVE%' OR name = 'PKG_SHIFT_CUT_V2'
 ORDER BY name, type, sequence;

SELECT index_name, table_name, uniqueness, status
  FROM user_indexes
 WHERE index_name IN (
         'UX_LEAVE_BATCH_ONE_RUN',
         'IDX_DETAIL_BATCH_TASK_STAT',
         'IDX_DETAIL_REF_ID'
       )
 ORDER BY index_name;
