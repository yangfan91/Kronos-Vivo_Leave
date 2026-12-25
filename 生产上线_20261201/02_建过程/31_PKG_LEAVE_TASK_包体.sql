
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
  -- 扩展表写入辅助:核对扩展表(LEAVE_TASK_VERIFY_EXT) 与 班次扩展表(LEAVE_TASK_SHIFT_EXT)
  -- --------------------------------------------------------------------------
  PROCEDURE pr_set_verify_result(p_detail_id IN NUMBER,
                                 p_step_code IN VARCHAR2,
                                 p_result    IN VARCHAR2) IS
  BEGIN
    MERGE INTO LEAVE_TASK_VERIFY_EXT t
    USING (SELECT p_detail_id AS DETAIL_ID,
                  p_step_code AS STEP_CODE,
                  SUBSTR(p_result, 1, 500) AS VERIFY_RESULT
             FROM DUAL) s
       ON (t.DETAIL_ID = s.DETAIL_ID)
    WHEN MATCHED THEN
      UPDATE SET t.STEP_CODE     = s.STEP_CODE,
                 t.VERIFY_RESULT = s.VERIFY_RESULT,
                 t.UPDATED_TIME  = SYSDATE
    WHEN NOT MATCHED THEN
      INSERT (DETAIL_ID, STEP_CODE, VERIFY_RESULT, CREATED_TIME, UPDATED_TIME)
      VALUES (s.DETAIL_ID, s.STEP_CODE, s.VERIFY_RESULT, SYSDATE, SYSDATE);
  END pr_set_verify_result;

  PROCEDURE pr_save_verify_ext(p_detail_id   IN NUMBER,
                               p_step_code   IN VARCHAR2,
                               p_target_ids  IN VARCHAR2 DEFAULT NULL,
                               p_target_time IN VARCHAR2 DEFAULT NULL,
                               p_base_ids    IN VARCHAR2 DEFAULT NULL,
                               p_base_cnt    IN NUMBER   DEFAULT NULL,
                               p_base_time   IN NUMBER   DEFAULT NULL,
                               p_result      IN VARCHAR2 DEFAULT NULL) IS
  BEGIN
    MERGE INTO LEAVE_TASK_VERIFY_EXT t
    USING (SELECT p_detail_id AS DETAIL_ID,
                  p_step_code AS STEP_CODE,
                  SUBSTR(p_target_ids, 1, 1000) AS TARGET_IDS,
                  p_target_time                 AS TARGET_TIME,
                  p_base_ids                    AS BASELINE_IDS,
                  p_base_cnt                    AS BASELINE_CNT,
                  p_base_time                   AS BASELINE_TIME,
                  SUBSTR(p_result, 1, 500)      AS VERIFY_RESULT
             FROM DUAL) s
       ON (t.DETAIL_ID = s.DETAIL_ID)
    WHEN MATCHED THEN
      UPDATE SET t.STEP_CODE     = s.STEP_CODE,
                 t.TARGET_IDS    = s.TARGET_IDS,
                 t.TARGET_TIME   = s.TARGET_TIME,
                 t.BASELINE_IDS  = s.BASELINE_IDS,
                 t.BASELINE_CNT  = s.BASELINE_CNT,
                 t.BASELINE_TIME = s.BASELINE_TIME,
                 t.VERIFY_RESULT = s.VERIFY_RESULT,
                 t.UPDATED_TIME  = SYSDATE
    WHEN NOT MATCHED THEN
      INSERT (DETAIL_ID, STEP_CODE, TARGET_IDS, TARGET_TIME,
              BASELINE_IDS, BASELINE_CNT, BASELINE_TIME, VERIFY_RESULT,
              CREATED_TIME, UPDATED_TIME)
      VALUES (s.DETAIL_ID, s.STEP_CODE, s.TARGET_IDS, s.TARGET_TIME,
              s.BASELINE_IDS, s.BASELINE_CNT, s.BASELINE_TIME, s.VERIFY_RESULT,
              SYSDATE, SYSDATE);
  END pr_save_verify_ext;

  PROCEDURE pr_set_shift_ext(p_detail_id    IN NUMBER,
                             p_shift_before IN VARCHAR2,
                             p_shift_after  IN VARCHAR2,
                             p_upd_before   IN BOOLEAN DEFAULT FALSE,
                             p_upd_after    IN BOOLEAN DEFAULT FALSE) IS
    v_ub VARCHAR2(1) := CASE WHEN p_upd_before THEN 'Y' ELSE 'N' END;
    v_ua VARCHAR2(1) := CASE WHEN p_upd_after  THEN 'Y' ELSE 'N' END;
  BEGIN
    MERGE INTO LEAVE_TASK_SHIFT_EXT t
    USING (SELECT p_detail_id AS DETAIL_ID FROM DUAL) s
       ON (t.DETAIL_ID = s.DETAIL_ID)
    WHEN MATCHED THEN
      UPDATE SET t.SHIFT_BEFORE = CASE WHEN v_ub = 'Y' THEN p_shift_before ELSE t.SHIFT_BEFORE END,
                 t.SHIFT_AFTER  = CASE WHEN v_ua = 'Y' THEN p_shift_after  ELSE t.SHIFT_AFTER  END,
                 t.UPDATED_TIME = SYSDATE
    WHEN NOT MATCHED THEN
      INSERT (DETAIL_ID, SHIFT_BEFORE, SHIFT_AFTER, CREATED_TIME, UPDATED_TIME)
      VALUES (s.DETAIL_ID,
              CASE WHEN v_ub = 'Y' THEN p_shift_before ELSE NULL END,
              CASE WHEN v_ua = 'Y' THEN p_shift_after  ELSE NULL END,
              SYSDATE, SYSDATE);
  END pr_set_shift_ext;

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
    v_sql := 'SELECT CASE ' ||
             '       WHEN COUNT(DISTINCT sa.shiftcodeid) > 1 THEN ''ERR:MULTIPLE_SHIFTS'' ' ||
             '       WHEN COUNT(DISTINCT sa.shiftcodeid) = 1 THEN TO_CHAR(MIN(sa.shiftcodeid)) ' ||
             '       ELSE NULL END ' ||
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
    -- 2026-12-21: 远期未来日期(跨考勤周期)付码落入 VP_PAYCODEEDITSCHD 尚未汇总进 VP_TOTALS
    v_schd_cnt NUMBER := 0;
    v_schd_sec NUMBER := 0;
    v_schd_dt  DATE;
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
      -- 2026-12-21 修复: 跨考勤周期/远期未来日期的 SchedulePayCodeEdit 仅在
      -- VP_PAYCODEEDITSCHD 中存在、尚未汇总进 VP_TOTALS; 兜底定位排班付码,避免误判 NOT_FOUND。
      BEGIN
        SELECT COUNT(*),
               NVL(SUM(s.PCETIMEINSECONDS), 0),
               MIN(s.SHIFTSTARTDATE)
          INTO v_schd_cnt, v_schd_sec, v_schd_dt
          FROM vp_paycodeeditschd s
         WHERE s.PERSONNUM = p_employee_no
           AND s.SHIFTSTARTDATE >= TRUNC(p_leave_date)
           AND s.SHIFTSTARTDATE <  TRUNC(p_leave_date) + 1
           AND s.PAYCODENAME IN (p_wpay, v_vpay);
      EXCEPTION
        WHEN OTHERS THEN
          v_schd_cnt := 0;
      END;

      IF v_schd_cnt > 0 THEN
        p_wftid    := 'SCHD';
        p_itemid   := TO_CHAR(v_schd_cnt);
        p_time     := CASE
                        WHEN v_schd_dt IS NOT NULL AND TO_CHAR(v_schd_dt, 'HH24:MI') <> '00:00'
                          THEN TO_CHAR(v_schd_dt, 'HH24:MI')
                        WHEN p_act_start IS NOT NULL
                          THEN TO_CHAR(p_act_start, 'HH24:MI')
                        ELSE '00:00'
                      END;
        p_base_ids := 'SCHD:' || TO_CHAR(v_schd_cnt);
        p_base_sum := v_schd_sec;
        p_state    := 'OK';
        RETURN;
      END IF;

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

    pr_save_verify_ext(p_detail_id => p_detail_id,
                       p_step_code => 'M5',
                       p_base_ids  => v_ids,
                       p_base_cnt  => v_cnt,
                       p_base_time => v_seconds,
                       p_result    => NULL);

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
    v_new_cnt       NUMBER := 0;
    v_now_sum       NUMBER := 0;
    v_schd_base_cnt NUMBER := 0;
    v_schd_now_cnt  NUMBER := 0;
    v_schd_now_sec  NUMBER := 0;
  BEGIN
    p_ok         := FALSE;
    p_can_retry  := FALSE;
    v_expect     := ROUND(NVL(p_hours, 0) * 3600);
    v_vpay       := pr_m5_verify_paycode(p_wpay);

    IF p_target_ids IS NULL THEN
      p_ok     := FALSE;
      p_reason := '未定位到本次待撤销的付码发生,无法核对删除结果,转人工';
      p_verify := 'M3V=NO_TARGET';
      pr_set_verify_result(p_detail_id, 'M3', p_verify || ';' || p_reason);
      RETURN;
    END IF;

    -- 2026-12-21 修复: 远期未来日期(跨考勤周期)删除走 VP_PAYCODEEDITSCHD 兜底核对
    IF p_target_ids LIKE 'SCHD%' THEN
      v_schd_base_cnt := TO_NUMBER(NVL(NULLIF(REGEXP_SUBSTR(p_target_ids, '[^/]+', 1, 2), ''), '1'));
      BEGIN
        SELECT COUNT(*), NVL(SUM(s.PCETIMEINSECONDS), 0)
          INTO v_schd_now_cnt, v_schd_now_sec
          FROM vp_paycodeeditschd s
         WHERE s.PERSONNUM = p_employee_no
           AND s.SHIFTSTARTDATE >= TRUNC(p_leave_date)
           AND s.SHIFTSTARTDATE <  TRUNC(p_leave_date) + 1
           AND s.PAYCODENAME IN (p_wpay, v_vpay);
      EXCEPTION
        WHEN OTHERS THEN
          v_schd_now_cnt := -1;
          v_schd_now_sec := 0;
      END;

      p_verify := 'M3V=SCHED_FALLBACK(VP_PAYCODEEDITSCHD);VPAY=' || NVL(v_vpay, 'NULL') ||
                  ';BASE_CNT=' || v_schd_base_cnt ||
                  ';BASE_SUM_SEC=' || NVL(p_base_sum, 0) ||
                  ';NOW_CNT=' || v_schd_now_cnt ||
                  ';NOW_SUM_SEC=' || v_schd_now_sec ||
                  ';EXPECT_SEC=' || v_expect;

      IF v_schd_now_cnt = 0
         OR (v_schd_now_cnt > 0
             AND v_schd_now_cnt < v_schd_base_cnt
             AND ABS(v_schd_now_sec - GREATEST(NVL(p_base_sum, 0) - v_expect, 0)) <= 60) THEN
        p_ok     := TRUE;
        p_reason := '远期排班付码已撤销(VP_PAYCODEEDITSCHD):' ||
                    ROUND(NVL(p_base_sum, 0) / 3600, 2) || 'h → ' ||
                    ROUND(v_schd_now_sec / 3600, 2) || 'h';
      ELSIF v_schd_now_cnt >= v_schd_base_cnt THEN
        p_can_retry := TRUE;
        p_reason := '远期排班付码仍在 VP_PAYCODEEDITSCHD(当前 ' || v_schd_now_cnt ||
                    ' 条/' || ROUND(v_schd_now_sec / 3600, 2) || 'h),判定未删除';
      ELSE
        p_reason := '远期排班付码删除后合计不符:当前 ' ||
                    ROUND(v_schd_now_sec / 3600, 2) || 'h,期望 ' ||
                    ROUND(GREATEST(NVL(p_base_sum, 0) - v_expect, 0) / 3600, 2) || 'h';
      END IF;

      pr_set_verify_result(p_detail_id, 'M3', p_verify || ';' || p_reason);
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

    pr_set_verify_result(p_detail_id, 'M3', p_verify || ';' || p_reason);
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

    pr_set_verify_result(p_detail_id, 'M4', p_verify || ';' || p_reason);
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
    v_prior_sec    NUMBER;         -- 2026-12-22: 同人同日同付码其他已成功未取消单据合计秒数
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
                   AND t.APPLYDATE >= TRUNC(r.LEAVE_DATE)
                   AND t.APPLYDATE < TRUNC(r.LEAVE_DATE) + 1
                   AND t.PAYCODENAME = v_vpay
                 GROUP BY t.WFCTOTALID) g;
        -- 2026-12-22 修复: 同人同日同假别多段(如上午4h+下午4h)第二段领取时，
        -- 需扣除其他已 SUCCESS 且未取消单据的期望秒数，避免把第二段误判为 IDEMPOTENT_SKIP 吞掉。
        SELECT NVL(SUM(ROUND(NVL(w.ACT_DURATION, 0) * 3600)), 0)
          INTO v_prior_sec
          FROM LEAVE_DAILY_DETAIL w
         WHERE w.EMPLOYEE_NO = r.EMPLOYEE_NO
           AND TRUNC(w.LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
           AND w.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
           AND w.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
           AND NVL(w.EXCEPTION_FLAG, 'N') = 'N'
           AND w.DOC_NO <> r.DOC_NO
           AND w.KRONOS_PAYCODE IN (r.KRONOS_PAYCODE, v_vpay)
           AND NOT EXISTS (
                 SELECT 1 FROM LEAVE_DAILY_DETAIL c
                  WHERE c.REF_DETAIL_ID = w.DETAIL_ID
                    AND c.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                    AND c.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
               );
        IF v_dup > 0 AND v_dup_sec + 60 >= v_prior_sec + ROUND(NVL(r.ACT_DURATION, 0) * 3600) THEN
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
    v_d_shift_before VARCHAR2(200);   -- 本明细扩展表上的 SHIFT_BEFORE
    v_new_detail_id  NUMBER(12);
  BEGIN
    SELECT * INTO v_d FROM LEAVE_DAILY_DETAIL WHERE DETAIL_ID = p_detail_id FOR UPDATE;
    SELECT MAX(SHIFT_BEFORE) INTO v_d_shift_before
      FROM LEAVE_TASK_SHIFT_EXT
     WHERE DETAIL_ID = p_detail_id;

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
             CALC_BASIS, STATUS)
        VALUES
            (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, v_d.BATCH_ID, v_d.DOC_NO, v_d.DOC_VERSION,
             v_d.EMPLOYEE_NO, v_d.LEAVE_DATE,
             PKG_LEAVE_CONST.C_TASK_SHIFT_CUT, v_d.ACTION_ORDER, v_d.KRONOS_PAYCODE,
             v_d.ACT_START, v_d.ACT_END, v_d.ACT_DURATION,
             '{"derive":"WRITE_PAYCODE成功派生班次切割任务(需求6.5)","src_detail":' || v_d.DETAIL_ID || '}',
             PKG_LEAVE_CONST.C_STATUS_PENDING)
        RETURNING DETAIL_ID INTO v_new_detail_id;

        IF v_shift_snapshot LIKE 'ERR:%' THEN
          UPDATE LEAVE_DAILY_DETAIL
             SET STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                 EXCEPTION_FLAG = 'Y',
                 EXCEPTION_REASON = '写入付码成功但原班次快照不唯一，禁止自动切割',
                 UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = v_new_detail_id;
          pr_log(v_new_detail_id, C_STEP_M6, PKG_LEAVE_CONST.C_STATUS_FAILED,
                 v_d.BATCH_ID, 0, '原班次快照不唯一', NULL, v_shift_snapshot);
        ELSIF v_shift_snapshot IS NOT NULL THEN
          pr_set_shift_ext(v_new_detail_id, v_shift_snapshot, NULL, TRUE, FALSE);
        END IF;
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
        IF v_d_shift_before IS NOT NULL AND REGEXP_INSTR(v_d_shift_before, '^[0-9]+$') > 0 THEN
          v_shift_snapshot := v_d_shift_before;
          v_shift_src      := '本明细SHIFT_BEFORE';
        ELSE
          v_shift_snapshot := NULL;
          v_shift_src      := NULL;

          -- ② 切割前快照(同人同日班次切割任务记录的原班次)
          BEGIN
            SELECT MAX(s.SHIFT_BEFORE) INTO v_cut_shift
              FROM LEAVE_DAILY_DETAIL d
              JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
             WHERE d.EMPLOYEE_NO = v_d.EMPLOYEE_NO
               AND TRUNC(d.LEAVE_DATE) = TRUNC(v_d.LEAVE_DATE)
               AND d.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
               AND s.SHIFT_BEFORE IS NOT NULL
               AND REGEXP_INSTR(s.SHIFT_BEFORE, '^[0-9]+$') > 0;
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
            ELSIF v_shift_snapshot LIKE 'ERR:%' THEN
              v_shift_src := '当前有效班次查询不唯一';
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
            pr_set_shift_ext(p_detail_id, v_shift_snapshot, NULL, TRUE, FALSE);
            UPDATE LEAVE_DAILY_DETAIL
               SET UPDATED_TIME = SYSDATE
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
        -- 2026-12-22 修复: 休息日/节假日无原班次快照(v_shift_snapshot IS NULL)时,
        -- 无需 M4 还原班次,直接落 STATUS='SUCCESS' + SHIFT_AFTER='SKIP:休息日无排班',
        -- 避免进 RETRY 循环或阻断修改单的新增写入。
        DECLARE
          v_rest_skip BOOLEAN := FALSE;
          v_cal_dtype VARCHAR2(50);
        BEGIN
          IF v_shift_snapshot IS NULL THEN
            BEGIN
              SELECT MAX(DTYPE) INTO v_cal_dtype
                FROM vivo_calendardtm
               WHERE TRUNC(CALENDARDTM) = TRUNC(v_d.LEAVE_DATE);
            EXCEPTION
              WHEN OTHERS THEN v_cal_dtype := NULL;
            END;
            IF UPPER(NVL(v_cal_dtype, 'Work')) IN ('REST', 'HOLIDAY')
               OR INSTR(NVL(v_d.KRONOS_PAYCODE, ''), '休息日') > 0
               OR INSTR(NVL(v_d.KRONOS_PAYCODE, ''), '节假日') > 0 THEN
              v_rest_skip := TRUE;
            END IF;
          END IF;

          IF v_rest_skip THEN
            INSERT INTO LEAVE_DAILY_DETAIL
                (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
                 TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE, REF_DETAIL_ID,
                 CALC_BASIS, STATUS)
            VALUES
                (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, v_d.BATCH_ID, v_d.DOC_NO, v_d.DOC_VERSION,
                 v_d.EMPLOYEE_NO, v_d.LEAVE_DATE,
                 PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT, v_d.ACTION_ORDER, v_d.KRONOS_PAYCODE,
                 v_d.DETAIL_ID,
                 '{"derive":"CANCEL_PAYCODE休息日无排班跳过还原","src_detail":' || v_d.DETAIL_ID || '}',
                 PKG_LEAVE_CONST.C_STATUS_SUCCESS)
            RETURNING DETAIL_ID INTO v_new_detail_id;
            pr_set_shift_ext(v_new_detail_id, NULL, 'SKIP:休息日无排班', TRUE, TRUE);
          ELSE
            INSERT INTO LEAVE_DAILY_DETAIL
                (DETAIL_ID, BATCH_ID, DOC_NO, DOC_VERSION, EMPLOYEE_NO, LEAVE_DATE,
                 TASK_TYPE, ACTION_ORDER, KRONOS_PAYCODE, REF_DETAIL_ID,
                 CALC_BASIS, STATUS)
            VALUES
                (SEQ_LEAVE_DAILY_DETAIL.NEXTVAL, v_d.BATCH_ID, v_d.DOC_NO, v_d.DOC_VERSION,
                 v_d.EMPLOYEE_NO, v_d.LEAVE_DATE,
                 PKG_LEAVE_CONST.C_TASK_RESTORE_SHIFT, v_d.ACTION_ORDER, v_d.KRONOS_PAYCODE,
                 v_d.DETAIL_ID,
                 '{"derive":"CANCEL_PAYCODE成功派生班次还原任务(需求5)","src_detail":' || v_d.DETAIL_ID || '}',
                 PKG_LEAVE_CONST.C_STATUS_PENDING)
            RETURNING DETAIL_ID INTO v_new_detail_id;
            IF v_shift_snapshot LIKE 'ERR:%' THEN
              UPDATE LEAVE_DAILY_DETAIL
                 SET STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                     EXCEPTION_FLAG = 'Y',
                     EXCEPTION_REASON = '取消付码成功但原班次快照不唯一，禁止自动还原',
                     UPDATED_TIME = SYSDATE
               WHERE DETAIL_ID = v_new_detail_id;
              pr_log(v_new_detail_id, C_STEP_M4, PKG_LEAVE_CONST.C_STATUS_FAILED,
                     v_d.BATCH_ID, 0, '原班次快照不唯一', NULL, v_shift_snapshot);
            ELSIF v_shift_snapshot IS NOT NULL THEN
              pr_set_shift_ext(v_new_detail_id, v_shift_snapshot, NULL, TRUE, FALSE);
            END IF;
          END IF;
        END;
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

    -- 2026-12-18 性能优化: 仅按当前明细所属单据 (DOC_NO, DOC_VERSION) 精准刷新 LEAVE_DOC_STATUS，
    -- 走 IDX_DETAIL_DOC 索引(毫秒级)，避免循环内每行触发整批万行聚合 MERGE。
    MERGE INTO LEAVE_DOC_STATUS s
    USING (SELECT d1.DOC_NO, d1.DOC_VERSION,
                  MAX(d1.EMPLOYEE_NO) AS EMPLOYEE_NO,
                  COUNT(*) AS TOTAL_CNT,
                  SUM(CASE WHEN d1.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                           THEN 1 ELSE 0 END) AS SUCCESS_CNT
             FROM LEAVE_DAILY_DETAIL d1
            WHERE d1.DOC_NO      = v_d.DOC_NO
              AND d1.DOC_VERSION = v_d.DOC_VERSION
            GROUP BY d1.DOC_NO, d1.DOC_VERSION) d
    ON (s.DOC_NO = d.DOC_NO AND s.DOC_VERSION = d.DOC_VERSION)
    WHEN MATCHED THEN
      UPDATE SET
        s.EMPLOYEE_NO  = d.EMPLOYEE_NO,
        s.TOTAL_CNT    = d.TOTAL_CNT,
        s.SUCCESS_CNT  = d.SUCCESS_CNT,
        s.DOC_STATUS   = CASE
                           WHEN d.TOTAL_CNT = d.SUCCESS_CNT THEN 'COMPLETED'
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
    v_all_max  NUMBER := 0;
    v_all_sum  NUMBER := 0;   -- 承载付码去重后总量(各 WFCTOTALID 的 MAX 之和)
    v_schd_cnt NUMBER := 0;   -- 2026-12-18: 远期日期 VP_PAYCODEEDITSCHD 排班付码兜底计数
    v_schd_max NUMBER := 0;
    v_schd_sum NUMBER := 0;
    v_day_expect     NUMBER := 0;   -- 2026-12-22: 同人同日同付码所有有效/在途写入合计期望秒数
    v_batch_same_cnt NUMBER := 1;   -- 2026-12-22: 同批同人同日同付码写入条数(多段同日同时下发)
    v_my_batch       VARCHAR2(64);
  BEGIN
    p_ok        := FALSE;
    p_can_retry := FALSE;
    v_expect    := ROUND(NVL(p_hours, 0) * 3600);
    v_vpay      := pr_m5_verify_paycode(p_paycode);

    -- 2026-12-22 修复同人同日同假别多段(如上午4h+下午4h同批下发):
    --   合计期望 = 当日该付码全部有效(在途 PROCESSING + 已成功未取消 SUCCESS + 本条)之和;
    --   同批条数 = 本批同时下发的条数。单段场景下 v_day_expect = v_expect, v_batch_same_cnt = 1, 零回归。
    BEGIN
      SELECT BATCH_ID INTO v_my_batch FROM LEAVE_DAILY_DETAIL WHERE DETAIL_ID = p_detail_id;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN v_my_batch := NULL;
    END;
    SELECT NVL(SUM(ROUND(NVL(w.ACT_DURATION, 0) * 3600)), 0),
           NVL(SUM(CASE WHEN w.DETAIL_ID = p_detail_id
                             OR w.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
                             OR (w.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS AND w.BATCH_ID = v_my_batch)
                        THEN 1 ELSE 0 END), 0)
      INTO v_day_expect, v_batch_same_cnt
      FROM LEAVE_DAILY_DETAIL w
     WHERE w.EMPLOYEE_NO = p_employee_no
       AND TRUNC(w.LEAVE_DATE) = TRUNC(p_leave_date)
       AND w.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
       AND NVL(w.EXCEPTION_FLAG, 'N') = 'N'
       AND w.KRONOS_PAYCODE IN (p_paycode, v_vpay)
       AND (
            w.DETAIL_ID = p_detail_id
            OR w.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
            OR (w.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                AND NOT EXISTS (
                      SELECT 1 FROM LEAVE_DAILY_DETAIL c
                       WHERE c.REF_DETAIL_ID = w.DETAIL_ID
                         AND c.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                         AND c.STATUS = PKG_LEAVE_CONST.C_STATUS_SUCCESS
                    ))
           );
    v_day_expect     := GREATEST(NVL(v_day_expect, 0), v_expect);
    v_batch_same_cnt := GREATEST(NVL(v_batch_same_cnt, 1), 1);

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
      IF v_new_cnt > v_batch_same_cnt THEN
        p_reason := '重复写入:' || v_new_cnt || ' 次新承载发生(承载付码 ' ||
                    v_vpay || '),应仅 ' || v_batch_same_cnt || ' 次;单次 ' ||
                    ROUND(v_new_max / 3600, 2) || 'h,当前合计 ' ||
                    ROUND(v_all_sum / 3600, 2) || 'h,当日总期望 ' ||
                    ROUND(v_day_expect / 3600, 2) || 'h';
      ELSIF v_new_cnt = 0 THEN
        -- 2026-11-18:NEW_CNT=0 表示新发生可能尚未落进 vp_totals(异步延迟),
        -- 标可重试交 sp_after_kni_write 整批等待后重核;其余失败分支判定确定,不重试。
        p_can_retry := TRUE;
        IF v_all_cnt = 0 THEN
          p_reason := 'Kronos 中无承载付码 "' || v_vpay || '" 记录,判定未写入';
        ELSE
          p_reason := '承载付码 "' || v_vpay || '" 无新发生(WFCTOTALID 均在基线内),判定未写入';
        END IF;
      -- 闸2:单段时单次时长必须匹配;同批多段时允许单次最大>=本段期望,由闸3总合计兜底
      ELSIF v_batch_same_cnt = 1 AND ABS(v_new_max - v_expect) > 60 THEN
        p_reason := '出现新付码发生但时长不符:实测 ' ||
                    ROUND(v_new_max / 3600, 2) || 'h,期望 ' ||
                    ROUND(v_expect / 3600, 2) || 'h(可能余额不足或部分写入)';
      -- 闸3:承载付码去重后"当日合计"必须等于当日总期望 v_day_expect
      ELSIF ABS(v_all_sum - v_day_expect) > 60 THEN
        p_reason := '当日该付码数量合计不符:当前 ' || ROUND(v_all_sum / 3600, 2) ||
                    'h,期望 ' || ROUND(v_day_expect / 3600, 2) ||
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
        -- 2026-12-18 修复: 跨考勤周期/远期未来日期的 SchedulePayCodeEdit 会落入排班表
        -- (VP_PAYCODEEDITSCHD) 但暂未汇总进 VP_TOTALS。先兜底查排班付码视图，避免误判
        -- RETRY 导致下轮重复写入。
        BEGIN
          SELECT COUNT(*),
                 NVL(MAX(s.PCETIMEINSECONDS), 0),
                 NVL(SUM(s.PCETIMEINSECONDS), 0)
            INTO v_schd_cnt, v_schd_max, v_schd_sum
            FROM vp_paycodeeditschd s
           WHERE s.PERSONNUM = p_employee_no
             AND s.SHIFTSTARTDATE >= TRUNC(p_leave_date)
             AND s.SHIFTSTARTDATE <  TRUNC(p_leave_date) + 1
             AND s.PAYCODENAME IN (p_paycode, v_vpay);
        EXCEPTION
          WHEN OTHERS THEN
            v_schd_cnt := 0;
        END;

        IF v_schd_cnt > 0 THEN
          p_verify := 'SCHED_FALLBACK(VP_PAYCODEEDITSCHD);PAY=' || NVL(p_paycode, 'NULL') ||
                      ';SCHD_CNT=' || v_schd_cnt ||
                      ';SCHD_MAX_SEC=' || v_schd_max ||
                      ';SCHD_SUM_SEC=' || v_schd_sum ||
                      ';EXPECT_SEC=' || v_expect;
          IF v_schd_sum - 60 > v_day_expect THEN
            p_reason := '排班付码兜底核对总量超额:当前合计 ' || ROUND(v_schd_sum / 3600, 2) ||
                        'h,当日总期望 ' || ROUND(v_day_expect / 3600, 2) || 'h,疑似重复或历史残留';
          ELSIF v_schd_sum + 60 >= v_day_expect AND v_schd_max + 60 >= v_expect THEN
            p_ok     := TRUE;
            p_reason := '排班付码兜底核对通过(VP_PAYCODEEDITSCHD):合计 ' ||
                        ROUND(v_schd_sum / 3600, 2) || 'h,当日总期望 ' ||
                        ROUND(v_day_expect / 3600, 2) || 'h';
          ELSE
            p_reason := '排班付码兜底核对时长不足:实测 ' || ROUND(v_schd_max / 3600, 2) ||
                        'h,期望 ' || ROUND(v_expect / 3600, 2) || 'h';
          END IF;
        ELSE
          -- 2026-11-18:无基线且 VP_TOTALS 与排班付码视图均查不到,标可重试等待后重核
          p_can_retry := TRUE;
          p_reason := '降级核对(无基线):Kronos 中无承载付码 "' || v_vpay || '" 记录';
        END IF;
      ELSIF v_all_sum - 60 > v_day_expect THEN
        -- 总量已超出当日总期望:即使单次时长够,也不判成功(可能已有多余记录)
        p_reason := '降级核对总量超额:当前合计 ' || ROUND(v_all_sum / 3600, 2) ||
                    'h,当日总期望 ' || ROUND(v_day_expect / 3600, 2) ||
                    'h,疑似重复或历史残留,转 M7 人工复核';
      ELSIF v_all_sum + 60 >= v_day_expect AND v_all_max + 60 >= v_expect THEN
        p_ok     := TRUE;
        p_reason := '降级核对通过(无基线):实测 ' || ROUND(v_all_max / 3600, 2) ||
                    'h,期望 ' || ROUND(v_expect / 3600, 2) || 'h';
      ELSE
        p_reason := '降级核对时长不足:实测 ' || ROUND(v_all_max / 3600, 2) ||
                    'h,期望 ' || ROUND(v_expect / 3600, 2) || 'h';
      END IF;
    END IF;

    pr_set_verify_result(p_detail_id, 'M5', p_verify || ';' || p_reason);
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
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.KRONOS_PAYCODE, d.LEAVE_DATE,
             d.ACT_DURATION,
             v.BASELINE_IDS  AS M5_BASELINE_IDS,
             v.BASELINE_TIME AS M5_BASELINE_TIME
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_VERIFY_EXT v
          ON v.DETAIL_ID = d.DETAIL_ID AND v.STEP_CODE = 'M5'
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND d.EXCEPTION_FLAG = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID
       FOR UPDATE OF d.STATUS SKIP LOCKED;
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

    pkg_leave_parse.refresh_doc_status(p_batch_id);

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
           -- 2026-12-21 修复双向死锁:同人同日存在多笔不同 DOC_NO 任务(如同单双假别
           --   拆成的 #AL 与 #TeamBuilding)时,按全序串行破除互卡:
           --   1) 任意未完成的 CANCEL_PAYCODE 优先于 WRITE_PAYCODE;
           --   2) 同为 WRITE_PAYCODE 时仅更早的明细(DETAIL_ID < r.DETAIL_ID)阻断后者。
           AND NVL(DOC_NO, '~') <> NVL(r.DOC_NO, '~')
           AND EXCEPTION_FLAG = 'N'
           AND (
                (TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                 AND STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                                PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                                PKG_LEAVE_CONST.C_STATUS_RETRY))
                OR
                (TASK_TYPE = PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE
                 AND STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                                PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                                PKG_LEAVE_CONST.C_STATUS_RETRY)
                 AND DETAIL_ID < r.DETAIL_ID)
               );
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
                    AND t.APPLYDATE >= TRUNC(r.LEAVE_DATE)
                    AND t.APPLYDATE < TRUNC(r.LEAVE_DATE) + 1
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
        v_amount := TO_CHAR(NVL(r.ACT_DURATION, 0), 'FM9999999990D00',
                            'NLS_NUMERIC_CHARACTERS=''.,''');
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

    pkg_leave_parse.refresh_doc_status(p_batch_id);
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
           -- 2026-11-19 修复同日修改单死锁:排除同单据。
           -- 2026-12-21 修复同人同日双假别/跨单据取消双向死锁:
           --   原条件把其他单据的 PENDING 也计入 v_busy,导致两条 PENDING 取消互卡永不执行。
           --   改为有向全序串行:
           --   1) 已有在途 PROCESSING 的写/删任务必须等其完成;
           --   2) 待执行的取消仅被更早的待执行取消(DETAIL_ID < r.DETAIL_ID)阻断;
           --   3) 待执行的 WRITE_PAYCODE 不阻断 CANCEL_PAYCODE(先删后写)。
           AND NVL(DOC_NO, '~') <> NVL(r.DOC_NO, '~')
           AND EXCEPTION_FLAG = 'N'
           AND (
                (TASK_TYPE IN (PKG_LEAVE_CONST.C_TASK_WRITE_PAYCODE,
                               PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE)
                 AND STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING)
                OR
                (TASK_TYPE = PKG_LEAVE_CONST.C_TASK_CANCEL_PAYCODE
                 AND STATUS IN (PKG_LEAVE_CONST.C_STATUS_PENDING,
                                PKG_LEAVE_CONST.C_STATUS_RETRY)
                 AND DETAIL_ID < r.DETAIL_ID)
               );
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
            pr_save_verify_ext(p_detail_id   => r.DETAIL_ID,
                               p_step_code   => 'M3',
                               p_target_ids  => NULL,
                               p_target_time => NULL,
                               p_base_ids    => NULL,
                               p_base_cnt    => NULL,
                               p_base_time   => 0,
                               p_result      => 'M3V=NO_TARGET;SUSPECT_ALREADY_DELETED');
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS       = PKG_LEAVE_CONST.C_STATUS_PROCESSING,
                   UPDATED_TIME = SYSDATE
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
                 UPDATED_TIME     = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          pr_set_verify_result(r.DETAIL_ID, 'M3', 'M3V=NO_RESOLVE;STATE=' || v_state);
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
        pr_save_verify_ext(p_detail_id   => r.DETAIL_ID,
                           p_step_code   => 'M3',
                           p_target_ids  => v_wft || '/' || v_item,
                           p_target_time => v_tm,
                           p_base_ids    => v_base,
                           p_base_cnt    => v_base_cnt,
                           p_base_time   => v_bsec,
                           p_result      => NULL);
        UPDATE LEAVE_DAILY_DETAIL
           SET STATUS       = PKG_LEAVE_CONST.C_STATUS_PROCESSING,
               UPDATED_TIME = SYSDATE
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

    pkg_leave_parse.refresh_doc_status(p_batch_id);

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
             d.ACT_START, d.ACT_DURATION,
             v.TARGET_IDS    AS M3_TARGET_IDS,
             v.BASELINE_IDS  AS M3_BASELINE_IDS,
             v.BASELINE_TIME AS M3_BASELINE_SUM,
             v.VERIFY_RESULT AS M3_VERIFY_RESULT,
             o.KRONOS_PAYCODE AS ORIG_PAYCODE, o.ACT_DURATION AS ORIG_DURATION,
             o.ACT_START      AS ORIG_START
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_DAILY_DETAIL o ON o.DETAIL_ID = d.REF_DETAIL_ID
        LEFT JOIN LEAVE_TASK_VERIFY_EXT v
          ON v.DETAIL_ID = d.DETAIL_ID AND v.STEP_CODE = 'M3'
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
                  pr_set_verify_result(v_rows(i).DETAIL_ID, 'M3',
                                       'M3V=RESUME;当日已无该付码发生,判定前次KNI已删除成功');
                  UPDATE LEAVE_DAILY_DETAIL
                     SET UPDATED_TIME = SYSDATE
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
                pr_set_verify_result(v_rows(i).DETAIL_ID, 'M3', v_verify || ';' || v_reason);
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

    pkg_leave_parse.refresh_doc_status(p_batch_id);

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
             NVL(ds.SHIFT_BEFORE, os.SHIFT_BEFORE) AS WANT_SHIFT,
             os.SHIFT_BEFORE AS ORIG_SHIFT_BEFORE   -- M4 绑定的"被删掉的班次"指认
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT ds ON ds.DETAIL_ID = d.DETAIL_ID
        LEFT JOIN LEAVE_TASK_SHIFT_EXT os ON os.DETAIL_ID = d.REF_DETAIL_ID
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
              SELECT MAX(s.SHIFT_BEFORE) INTO v_shift
                FROM LEAVE_DAILY_DETAIL d
                JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
               WHERE d.EMPLOYEE_NO = r.EMPLOYEE_NO
                 AND TRUNC(d.LEAVE_DATE) = TRUNC(r.LEAVE_DATE)
                 AND d.TASK_TYPE   = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
                 AND s.SHIFT_BEFORE IS NOT NULL
                 AND REGEXP_INSTR(s.SHIFT_BEFORE, '^[0-9]+$') > 0;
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
            pr_set_shift_ext(r.DETAIL_ID, v_shift, NULL, TRUE, FALSE);
            UPDATE LEAVE_DAILY_DETAIL
               SET UPDATED_TIME = SYSDATE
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
          pr_save_verify_ext(p_detail_id => r.DETAIL_ID, p_step_code => 'M4', p_base_ids => v_list);
          pr_set_shift_ext(r.DETAIL_ID, NULL, 'ID:' || v_shift || '(已在位)', FALSE, TRUE);
          UPDATE LEAVE_DAILY_DETAIL
             SET UPDATED_TIME = SYSDATE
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
          pr_save_verify_ext(p_detail_id => r.DETAIL_ID, p_step_code => 'M4', p_base_ids => v_list);
          pr_set_shift_ext(r.DETAIL_ID, NULL, 'ID:' || v_shift || '(已在位)', FALSE, TRUE);
          UPDATE LEAVE_DAILY_DETAIL
             SET UPDATED_TIME = SYSDATE
           WHERE DETAIL_ID = r.DETAIL_ID;
          sp_mark_result(r.DETAIL_ID, C_STEP_M4, TRUE, NULL,
                         'IDEMPOTENT_BATCH_' || r.DETAIL_ID,
                         'M4V=IDEMPOTENT_BATCH;本批明细 ' || v_plan(v_key) ||
                         ' 已下发还原 SHIFTCODEID ' || v_shift || ',本条件不重复插入');
          CONTINUE;
        END IF;
        v_plan(v_key) := TO_CHAR(r.DETAIL_ID);

        pr_save_verify_ext(p_detail_id => r.DETAIL_ID, p_step_code => 'M4', p_base_ids => v_list);
        UPDATE LEAVE_DAILY_DETAIL
           SET STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING,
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

    pkg_leave_parse.refresh_doc_status(p_batch_id);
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
             NVL(ds.SHIFT_BEFORE, os.SHIFT_BEFORE) AS WANT_SHIFT
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT ds ON ds.DETAIL_ID = d.DETAIL_ID
        LEFT JOIN LEAVE_TASK_SHIFT_EXT os ON os.DETAIL_ID = d.REF_DETAIL_ID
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
          pr_set_shift_ext(v_rows(i).DETAIL_ID, NULL, 'ID:' || v_rows(i).WANT_SHIFT || '(还原)', FALSE, TRUE);
          UPDATE LEAVE_DAILY_DETAIL
             SET UPDATED_TIME = SYSDATE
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

    pkg_leave_parse.refresh_doc_status(p_batch_id);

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
      SELECT d.*, s.SHIFT_BEFORE
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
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
          pr_set_shift_ext(r.DETAIL_ID, NULL, v_keep, FALSE, TRUE);
          UPDATE LEAVE_DAILY_DETAIL
             SET UPDATED_TIME = SYSDATE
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

    pkg_leave_parse.refresh_doc_status(p_batch_id);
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
      SELECT d.DETAIL_ID, d.EMPLOYEE_NO, d.LEAVE_DATE, s.SHIFT_BEFORE
        FROM LEAVE_DAILY_DETAIL d
        LEFT JOIN LEAVE_TASK_SHIFT_EXT s ON s.DETAIL_ID = d.DETAIL_ID
       WHERE d.BATCH_ID = p_batch_id
         AND d.TASK_TYPE = PKG_LEAVE_CONST.C_TASK_SHIFT_CUT
         AND d.STATUS = PKG_LEAVE_CONST.C_STATUS_PROCESSING
         AND d.EXCEPTION_FLAG = 'N'
       ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE, d.ACTION_ORDER, d.DETAIL_ID
       FOR UPDATE OF d.STATUS SKIP LOCKED;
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

          IF v_current LIKE 'ERR:%' THEN
            UPDATE LEAVE_DAILY_DETAIL
               SET STATUS = PKG_LEAVE_CONST.C_STATUS_FAILED,
                   EXCEPTION_FLAG = 'Y',
                   EXCEPTION_REASON = 'M6写后排班结果不唯一，转人工核验',
                   UPDATED_TIME = SYSDATE
             WHERE DETAIL_ID = v_rows(i).DETAIL_ID;
            pr_log(v_rows(i).DETAIL_ID, C_STEP_M6, PKG_LEAVE_CONST.C_STATUS_FAILED,
                   p_batch_id, 0, 'M6写后排班结果不唯一', NULL, v_current);
          ELSIF v_current IS NULL THEN
            pr_set_shift_ext(v_rows(i).DETAIL_ID, NULL, 'DELETED:' || NVL(v_rows(i).SHIFT_BEFORE, 'SHIFT'), FALSE, TRUE);
            UPDATE LEAVE_DAILY_DETAIL
               SET UPDATED_TIME = SYSDATE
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

    pkg_leave_parse.refresh_doc_status(p_batch_id);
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
