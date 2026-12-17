-- ============================================================================
-- 05_配置表专项验收（76号：三列回迁表B 版，全部只读）
-- 配套：76_配置列回迁表B_方案与执行单.md §8 闸门；生产上线 04 验收
-- 用法：逐段 F5，按每段"判定"看结果。不通过先别开 RUNNING 批。
-- ============================================================================


-- ###########################################################################
-- V1 闸门1：0 RUNNING 批（必须 0 行）
-- ###########################################################################
SELECT batch_id, batch_status, stage_code, created_time
  FROM leave_batch
 WHERE batch_status = 'RUNNING';
-- 判定：0 行；有行先按 40 号收口残留批。


-- ###########################################################################
-- V2 闸门2：两正式表列结构（表A 2列业务列 / 表B 14列业务列）
-- ###########################################################################
SELECT 'A' AS TBL, column_id, column_name
  FROM user_tab_columns
 WHERE table_name = 'BPM_LEAVE_TYPE_MAP'
   AND column_name NOT IN ('MAP_ID','CREATED_TIME','UPDATED_TIME')
UNION ALL
SELECT 'B', column_id, column_name
  FROM user_tab_columns
 WHERE table_name = 'BPM_PAYCODE_CFG'
   AND column_name NOT IN ('CFG_ID','CREATED_TIME','UPDATED_TIME')
 ORDER BY 1, 2;
-- 判定：
--   A 2列: BPM_LEAVE_NAME / KRONOS_LEAVE_CODE（不再有 PAYRULE/ENABLED/EFFECTIVE_DATE）
--   B 14列: KRONOS_LEAVE_CODE / WORKDAY_PAYCODE / RESTDAY_PAYCODE / HOLIDAY_PAYCODE /
--           PAYRULE / MIN_HOURS / UNIT / MAX_HOURS / SKIP_HOLIDAY / CHECK_SCHEDULE / DEFAULT_START /
--           ENABLED / EFFECTIVE_DATE / REMARK


-- ###########################################################################
-- V3 闸门3：两 STG 列齐全且与 C01/C02 映射一致
-- ###########################################################################
SELECT table_name, column_id, column_name
  FROM user_tab_columns
 WHERE table_name IN ('BPM_LEAVE_TYPE_MAP_STG','BPM_PAYCODE_CFG_STG')
 ORDER BY table_name, column_id;
-- 判定：表A STG 2列、表B STG 14列齐全。
--       说明：WFC Connect 按 Column Name 写入 STG；实际 TBL 与 C02 Field Definitions 列序为：
--       A: 1=BPM_LEAVE_NAME, 2=KRONOS_LEAVE_CODE
--       B: 1=KRONOS_LEAVE_CODE, 2=PAYRULE, 3=WORKDAY_PAYCODE, 4=RESTDAY_PAYCODE, 5=HOLIDAY_PAYCODE,
--          6=MIN_HOURS, 7=UNIT, 8=MAX_HOURS, 9=SKIP_HOLIDAY, 10=CHECK_SCHEDULE, 11=DEFAULT_START,
--          12=ENABLED, 13=EFFECTIVE_DATE, 14=REMARK。
-- 🔴 只要 C02 的 Field Definitions(field# 1..14) 与 .TBL 列序一致即可正确落列，无需强求 STG 物理列序一致。

-- V3-补：两 _BAK 必须与正式表同构（同步包按 SELECT * 写 _BAK，列序/类型不一致会报 ORA-00932）
SELECT b.table_name, b.column_id,
       b.column_name AS BAK_COL, b.data_type AS BAK_TYPE,
       t.column_name AS TBL_COL, t.data_type AS TBL_TYPE
  FROM user_tab_columns b
  JOIN user_tab_columns t
    ON t.table_name = REPLACE(b.table_name, '_BAK', '')
   AND t.column_id  = b.column_id
 WHERE b.table_name IN ('BPM_LEAVE_TYPE_MAP_BAK','BPM_PAYCODE_CFG_BAK')
   AND (b.column_name <> t.column_name OR b.data_type <> t.data_type)
 ORDER BY b.table_name, b.column_id;
-- 判定：0 行；有行说明 _BAK 结构旧了（重建：DROP TABLE x_BAK; CREATE TABLE x_BAK AS SELECT * FROM x WHERE 1=0;）


-- ###########################################################################
-- V4 闸门3.5：STG 有数据（同步前）
-- ###########################################################################
SELECT (SELECT COUNT(*) FROM BPM_LEAVE_TYPE_MAP_STG) AS A_STG,
       (SELECT COUNT(*) FROM BPM_PAYCODE_CFG_STG)    AS B_STG
  FROM DUAL;
-- 判定：两值都 > 0 且相等，并等于 .TBL 数据行数（种子 21/21）。
--       少行（如 C02 只落部分行）→ 重跑 C02 再查；sp_sync_from_tbl('N') 不拦少行，缺的行会静默不更新。


-- ###########################################################################
-- V5 闸门4：节假日 DTYPE 字面值（决定 04 包常量 C_DTYPE_HOLIDAY）
-- ###########################################################################
-- 🔴 用全表查，不要加 SYSDATE-90 窗口——近90天恰好没节假日，会误判"无 Holiday"！
SELECT DTYPE, COUNT(*) AS CNT,
       TO_CHAR(MIN(TRUNC(CALENDARDTM)),'YYYY-MM-DD') AS MIN_DAY,
       TO_CHAR(MAX(TRUNC(CALENDARDTM)),'YYYY-MM-DD') AS MAX_DAY
  FROM vivo_calendardtm
 GROUP BY DTYPE
 ORDER BY DTYPE;
-- ✅ 客户机全表实查(2026-11-25)：Holiday 42 / Weekend 729 / Work 1785。
-- 判定：'Holiday' 被 C_DTYPE_HOLIDAY='HOLI%' 命中 → 常量不改。
--       三分支全部生效：Work→WORKDAY、Holiday→HOLIDAY、Weekend→RESTDAY。
--       ✅ 业务定案②：节假日按休息日付码 → HOLIDAY_PAYCODE 留空，
--          回落链 NVL(HOLIDAY,NVL(RESTDAY,WORKDAY)) 使 Holiday 走 RESTDAY_PAYCODE，符合定案。


-- ###########################################################################
-- V6 闸门5：对象 VALID（04 包体 + 同步包 + 两配置相关对象）
-- ###########################################################################
SELECT object_name, object_type, status, TO_CHAR(last_ddl_time,'YYYY-MM-DD HH24:MI') AS LAST_DDL
  FROM user_objects
 WHERE object_name IN ('PKG_LEAVE_PARSE','PKG_LEAVE_CFG_SYNC',
                       'BPM_LEAVE_TYPE_MAP','BPM_PAYCODE_CFG',
                       'BPM_LEAVE_TYPE_MAP_STG','BPM_PAYCODE_CFG_STG')
 ORDER BY object_name;
-- 判定：全部 VALID；两个包的 LAST_DDL 应为本次改造的时间。


-- ###########################################################################
-- V7 闸门6：同步日志最新 OK
-- ###########################################################################
SELECT SYNC_ID, TO_CHAR(SYNC_TIME,'YYYY-MM-DD HH24:MI:SS') AS SYNC_TIME,
       SRC_ROWS_A, SRC_ROWS_B, INS_CNT_A, UPD_CNT_A, INS_CNT_B, UPD_CNT_B,
       DIS_CNT, SYNC_MODE, RESULT, ERR_MSG
  FROM BPM_LEAVE_CFG_SYNC_LOG
 WHERE SYNC_ID = (SELECT MAX(SYNC_ID) FROM BPM_LEAVE_CFG_SYNC_LOG);
-- 判定：RESULT='OK'；SRC_ROWS_A/B > 0；ERR_MSG 空。


-- ###########################################################################
-- V8 数据落位抽查：PAYRULE/ENABLED/EFFECTIVE_DATE 已在表B（76号回迁）
-- ###########################################################################
SELECT a.BPM_LEAVE_NAME, a.KRONOS_LEAVE_CODE,
       b.WORKDAY_PAYCODE, b.RESTDAY_PAYCODE, b.HOLIDAY_PAYCODE,
       b.MIN_HOURS, b.UNIT, b.MAX_HOURS, b.CHECK_SCHEDULE, b.DEFAULT_START,
       b.PAYRULE, b.ENABLED, TO_CHAR(b.EFFECTIVE_DATE,'YYYY-MM-DD') AS EFFECTIVE_DATE
  FROM BPM_LEAVE_TYPE_MAP a
  JOIN BPM_PAYCODE_CFG b ON b.KRONOS_LEAVE_CODE = a.KRONOS_LEAVE_CODE
 ORDER BY a.BPM_LEAVE_NAME;
-- 判定：抽查 sick/年假/AL 三行，付码与 TBL 一致，ENABLED=Y；孤儿行由 V9 查。


-- ###########################################################################
-- V9 孤儿检查：表A 每个 KRONOS_LEAVE_CODE 都能在表B 找到（应 0 行）
-- ###########################################################################
SELECT a.BPM_LEAVE_NAME, a.KRONOS_LEAVE_CODE
  FROM BPM_LEAVE_TYPE_MAP a
 WHERE NOT EXISTS (SELECT 1 FROM BPM_PAYCODE_CFG b
                    WHERE TRIM(b.KRONOS_LEAVE_CODE) = TRIM(a.KRONOS_LEAVE_CODE));
-- 判定：0 行；有行 → 补表B 配置后再跑同步。


-- ###########################################################################
-- V10 闸门7：包体旧列引用残留（应 0 行，注释说明性提及除外）
--   76号：表A 已无三列，包体不能再出现 a.PAYRULE / a.ENABLED / 表A.EFFECTIVE_DATE
-- ###########################################################################
SELECT NAME, TYPE, LINE, TRIM(TEXT) AS TEXT
  FROM USER_SOURCE
 WHERE NAME IN ('PKG_LEAVE_PARSE','PKG_LEAVE_CFG_SYNC') AND TYPE = 'PACKAGE BODY'
   AND (INSTR(UPPER(TEXT), 'MAPPING_PAYCODE') > 0
     OR INSTR(UPPER(TEXT), 'WEEKDAY_PAYCODE') > 0
     OR INSTR(UPPER(TEXT), 'HOURS_INCREMENT') > 0
     OR INSTR(UPPER(TEXT), 'MAX_HOURS_PER_DAY') > 0
     OR INSTR(UPPER(TEXT), 'A.PAYRULE') > 0
     OR INSTR(UPPER(TEXT), 'A.ENABLED') > 0
     OR INSTR(UPPER(TEXT), 'BPM_LEAVE_TYPE_MAP.PAYRULE') > 0
     OR INSTR(UPPER(TEXT), 'BPM_LEAVE_TYPE_MAP.ENABLED') > 0
     OR INSTR(UPPER(TEXT), 'BPM_LEAVE_TYPE_MAP.EFFECTIVE_DATE') > 0);
-- 判定：0 行（若只剩注释行如 "-- 旧:..." 可忽略，但代码行必须全清）。


-- ###########################################################################
-- V11 闸门8：三分支付码 —— 首轮真实单据验证（读明细 CALC_BASIS）
-- ###########################################################################
-- 首轮开批跑完 M2 后，查本批明细里不同 date_type 对应付码：
SELECT d.EMPLOYEE_NO,
       TO_CHAR(d.LEAVE_DATE,'YYYY-MM-DD') AS LEAVE_DATE,
       d.KRONOS_PAYCODE,
       SUBSTR(d.CALC_BASIS, 1, 400) AS CALC_BASIS
  FROM LEAVE_DAILY_DETAIL d
 WHERE d.BATCH_ID = '在此填本批批次号'
   AND d.TASK_TYPE = 'WRITE_PAYCODE'
 ORDER BY d.EMPLOYEE_NO, d.LEAVE_DATE;
-- 判定：
--   CALC_BASIS 里 "date_type":"Work"   → KRONOS_PAYCODE = WORKDAY_PAYCODE
--   "date_type":"Holiday"              → KRONOS_PAYCODE = HOLIDAY_PAYCODE（空则 RESTDAY/WORKDAY）
--   其他非工作日                        → KRONOS_PAYCODE = RESTDAY_PAYCODE（空则 WORKDAY）
-- ✅ 业务定案②：节假日按休息日付码。HOLIDAY_PAYCODE 全空时 Holiday 回落 RESTDAY_PAYCODE
--   （有 RESTDAY 的假种如 sick/AL/NP 走休息日付码；无 RESTDAY 的假种回落 WORKDAY），
--   这是符合定案的预期行为，不是 bug。要独立节假日付码才需填 TBL 第4列并重新同步。

-- ===== 05 配置表专项验收（76号版）结束 =====
