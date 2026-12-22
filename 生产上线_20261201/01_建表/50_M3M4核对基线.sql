-- ============================================================================
-- 27_DDL_M3M4核对基线.sql
-- 用途:为 M3(删除付码) / M4(还原班次) 增加"执行前基线 + 执行后核对结果"能力
-- 背景:
--   * M5 已在 2026-11-04 改成"基线 + 四闸"核对(pr_verify_m5):不能凭
--     "Kronos 里查得到/查不到"判成败,必须拿执行前后的真实数据说话。
--   * M3 原实现用 DeleteScheduleItems + DateSpan 按"人+日期"删,会把当天
--     同一付码的多次发生(包括人工维护的)一起删掉,违反需求4"仅处理本次
--     单据涉及的记录"。
--   * M4 原实现用 AddScheduleItems 重插班次,不查重,重跑会产生两条班次。
-- 修正思路:
--   1) 执行前:把"本次要撤销的那一次发生"定位到具体 WFCTOTALID/TIMESHEETITEMID
--      与发生时刻(pr_m3_resolve),并记下该人该日承载付码的全部发生(基线);
--   2) KNI 按"该次发生的时刻"做精确删除(DisplayTime 精确定位);
--   3) 执行后:对照基线核对——目标发生消失、当日合计减少恰好 ACT_DURATION、
--      没有新发生出现(没有误删/误增);班次则核对目标日重新出现了该班次。
-- 环境:测试库 Oracle 11.2.0.4(与 12 号脚本同策略:幂等、不清数据)
-- 日期:2026-11-04
-- 执行顺序:本脚本 → 重编译 05 包头 → 重编译 05 包体 → 29 验收 → 28 回归
-- 注意:包体对表列的引用在编译期解析,新列必须先存在,否则编译报错
--       (ORA-00904 之类),05 包体会停留在旧版本而 USER_OBJECTS 仍显示 VALID。
-- ############################################################################


-- ############################################################################
-- 27.1 新增列(静态 DDL 形式,失败时错误看得见;整段只执行第一次)
-- ############################################################################
-- 若已执行过本脚本,下面 6 条 ALTER 会报 ORA-01430(列已存在),可忽略,
-- 直接执行下面 6 条 COMMENT(COMMENT 可重复执行)保证注释是最新的。

ALTER TABLE LEAVE_DAILY_DETAIL ADD (M3_TARGET_IDS    VARCHAR2(1000));
ALTER TABLE LEAVE_DAILY_DETAIL ADD (M3_TARGET_TIME   VARCHAR2(20));
ALTER TABLE LEAVE_DAILY_DETAIL ADD (M3_BASELINE_IDS  VARCHAR2(4000));
ALTER TABLE LEAVE_DAILY_DETAIL ADD (M3_BASELINE_SUM  NUMBER(12));
ALTER TABLE LEAVE_DAILY_DETAIL ADD (M3_VERIFY_RESULT  VARCHAR2(500));
ALTER TABLE LEAVE_DAILY_DETAIL ADD (M4_BASELINE      VARCHAR2(1000));

COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M3_TARGET_IDS   IS
  'M3执行前定位到的"本次待撤销发生"WFCTOTALID/TIMESHEETITEMID 及发生时刻;KNI 取数用';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M3_TARGET_TIME  IS
  'M3本次待撤销发生的发生时刻(HH24:MI);KNI 用 RemoveScheduleItems+DisplayTime 精确删除';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M3_BASELINE_IDS IS
  'M3执行前该人该日承载付码全部 WFCTOTALID(逗号分隔);执行后核对"目标消失+无新发生"用';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M3_BASELINE_SUM IS
  'M3执行前承载付码去重总量(各 WFCTOTALID 的 MAX(TIMEINSECONDS) 之和,秒)';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M3_VERIFY_RESULT IS
  '核对结果:作废=M3V=…;还原=M4V=…(M4 行复用本列存 M4V 指纹)';
COMMENT ON COLUMN LEAVE_DAILY_DETAIL.M4_BASELINE     IS
  'M4执行前该人该日有效排班快照(班次简称列表,逗号分隔);幂等判重与核对用';


-- ############################################################################
-- 27.2 兼容:旧环境可能没有 12 号脚本的 M5 列(pr_verify_m3 会引用它们)
-- ############################################################################
-- 正常情况 12 已执行,这里应全部 "已存在"。若报 ORA-01430,说明已存在,忽略。
-- 注:优先用上面的静态 ALTER(失败错误看得见);本块只是兜底,
--     表/列不存在时只打印、不抛错。
DECLARE
    v_tab NUMBER;
    PROCEDURE add_col(p_col VARCHAR2, p_type VARCHAR2) IS
        v_cnt NUMBER;
    BEGIN
        SELECT COUNT(*) INTO v_tab
          FROM USER_TABLES WHERE TABLE_NAME = 'LEAVE_DAILY_DETAIL';
        IF v_tab = 0 THEN
            DBMS_OUTPUT.PUT_LINE('LEAVE_DAILY_DETAIL 不存在,跳过;先执行 02_DDL_业务表.sql');
            RETURN;
        END IF;
        SELECT COUNT(*) INTO v_cnt
          FROM USER_TAB_COLUMNS
         WHERE TABLE_NAME  = 'LEAVE_DAILY_DETAIL'
           AND COLUMN_NAME = p_col;
        IF v_cnt = 0 THEN
            EXECUTE IMMEDIATE 'ALTER TABLE LEAVE_DAILY_DETAIL ADD (' ||
                              p_col || ' ' || p_type || ')';
            DBMS_OUTPUT.PUT_LINE('补建 LEAVE_DAILY_DETAIL.' || p_col);
        ELSE
            DBMS_OUTPUT.PUT_LINE('已存在 LEAVE_DAILY_DETAIL.' || p_col);
        END IF;
    END;
BEGIN
    add_col('M5_BASELINE_IDS', 'VARCHAR2(4000)');
    add_col('M5_BASELINE_CNT', 'NUMBER(6)');
    add_col('M5_BASELINE_TIME', 'NUMBER(12)');
    add_col('M5_VERIFY_RESULT', 'VARCHAR2(500)');
END;
/


-- ############################################################################
-- 27.3 验收:两套列都应存在(期望 6 行 M3/M4 + 4 行 M5)
-- ############################################################################
SELECT COLUMN_NAME, DATA_TYPE, DATA_LENGTH
  FROM USER_TAB_COLUMNS
 WHERE TABLE_NAME  = 'LEAVE_DAILY_DETAIL'
   AND COLUMN_NAME IN ('M3_TARGET_IDS', 'M3_TARGET_TIME', 'M3_BASELINE_IDS',
                       'M3_BASELINE_SUM', 'M3_VERIFY_RESULT', 'M4_BASELINE',
                       'M5_BASELINE_IDS', 'M5_BASELINE_CNT', 'M5_BASELINE_TIME',
                       'M5_VERIFY_RESULT')
 ORDER BY COLUMN_NAME;
-- [OK] 期望:10 行


-- ############################################################################
-- 27.4 班次表现状核查(M4 依赖这些列名;05 包内是动态 SQL,列名不对不会报
--      编译错,只会在运行时静默返回 NULL —— 所以必须人工核对一次)
-- ############################################################################
SELECT TABLE_NAME, COLUMN_NAME, DATA_TYPE
  FROM USER_TAB_COLUMNS
 WHERE TABLE_NAME IN ('SHIFTASSIGNMNT', 'SHIFTCODE', 'VP_EMPLOYEEV42')
   AND COLUMN_NAME IN ('EMPLOYEEID', 'SHIFTCODEID', 'SHIFTSTARTDATE',
                       'SHIFTENDDATE', 'DELETEDSW', 'SHIFTTYPEID',
                       'SHORTNM', 'PERSONID', 'PERSONNUM')
 ORDER BY TABLE_NAME, COLUMN_NAME;
-- [OK] 期望包含:
--   SHIFTASSIGNMNT: EMPLOYEEID / SHIFTCODEID / SHIFTSTARTDATE / SHIFTENDDATE
--                   / DELETEDSW / SHIFTTYPEID
--   SHIFTCODE:      SHIFTCODEID / SHORTNM
--   VP_EMPLOYEEV42: PERSONID / PERSONNUM
-- [FAIL] 若缺 SHIFTSTARTDATE 或 SHIFTENDDATE → 先不要去跑 M4 联调,
--    把实际列名回传,再改 05 包里 pr_shift_snapshot / pr_restore_shift 的动态 SQL。
-- ############################################################################
