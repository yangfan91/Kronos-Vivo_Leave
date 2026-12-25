-- ============================================================================
-- 01_上线前总检.sql   （全只读，任何一条都可反复执行）
-- 用途：数据库侧建表 + 编译全部完成后，一次性确认“可以开始配 KNI 了”
-- 执行：SQL 窗口逐段 F5，按每段注释的“判据”看结果
-- 约定：结论标记 [OK] / [FAIL] / [WARN]，ASCII 输出，GBK 客户端不会乱码
-- ============================================================================

-- ############################################################################
-- §1 对象清单：表 17 张、序列 11 个、触发器 2 个
-- ############################################################################
SELECT table_name
  FROM user_tables
 WHERE table_name IN (
       'BPM_LEAVE_TYPE_MAP','BPM_PAYCODE_CFG',
       'BPM_LEAVE_TYPE_MAP_STG','BPM_PAYCODE_CFG_STG',
       'BPM_LEAVE_TYPE_MAP_BAK','BPM_PAYCODE_CFG_BAK','BPM_LEAVE_CFG_SYNC_LOG',
       'LEAVE_RAW_RECORD','LEAVE_EXTRACT_TMP','LEAVE_DAILY_DETAIL',
       'LEAVE_PROCESS_LOG','LEAVE_DOC_STATUS','LEAVE_M5_BASELINE',
       'LEAVE_BATCH','BPM_LEAVE_STG','LEAVE_IMPORT_STG','LEAVE_STAGE_ERROR_LOG')
 ORDER BY table_name;
-- 判据：17 行。少哪张回 01_建表 对应脚本补建。

SELECT sequence_name
  FROM user_sequences
 WHERE sequence_name IN (
       'SEQ_BPM_LEAVE_TYPE_MAP','SEQ_BPM_PAYCODE_CFG','SEQ_BPM_LEAVE_CFG_SYNC_LOG',
       'SEQ_LEAVE_RAW_RECORD','SEQ_LEAVE_EXTRACT_TMP','SEQ_LEAVE_DAILY_DETAIL',
       'SEQ_LEAVE_PROCESS_LOG','SEQ_BPM_LEAVE_STG','SEQ_LEAVE_IMPORT_STG',
       'SEQ_LEAVE_M5_BASELINE','SEQ_LEAVE_STAGE_ERROR_LOG')
 ORDER BY sequence_name;
-- 判据：11 行

SELECT trigger_name, table_name, status
  FROM user_triggers
 WHERE trigger_name IN ('TRG_BPM_LEAVE_STG_BI','TRG_LEAVE_IMPORT_STG');
-- 判据：2 行，STATUS=ENABLED

SELECT index_name, table_name, uniqueness, status
  FROM user_indexes
 WHERE index_name IN ('UX_LEAVE_BATCH_ONE_RUN','IDX_DETAIL_BATCH_TASK_STAT','IDX_DETAIL_REF_ID')
 ORDER BY index_name;
-- 判据：3 行，STATUS 全 VALID（UX_LEAVE_BATCH_ONE_RUN 为 UNIQUE，用于防并发双 RUNNING 批）

-- ############################################################################
-- §2 包对象：17 行全部 VALID
--    PKG_LEAVE_CONST 只有 PACKAGE（无包体，设计如此），其余 8 个包各 2 行
-- ############################################################################
SELECT object_name, object_type, status,
       TO_CHAR(last_ddl_time,'MM-DD HH24:MI') AS 编译时间
  FROM user_objects
 WHERE object_name IN ('PKG_LEAVE_CONST','PKG_LEAVE_PARSE','PKG_LEAVE_TASK',
                       'PKG_LEAVE_CFG_SYNC','PKG_LEAVE_FULL_DAY','PKG_LEAVE_CUT_CLEAR',
                       'PKG_SHIFT_CUT_V2','PKG_LEAVE_COMPENSATE','PKG_LEAVE_BATCH')
 ORDER BY object_name, object_type;
-- 判据：17 行，status 全 VALID

SELECT COUNT(*) AS 错误行数
  FROM user_errors
 WHERE name IN ('PKG_LEAVE_CONST','PKG_LEAVE_PARSE','PKG_LEAVE_TASK',
                'PKG_LEAVE_CFG_SYNC','PKG_LEAVE_FULL_DAY','PKG_LEAVE_CUT_CLEAR',
                'PKG_SHIFT_CUT_V2','PKG_LEAVE_COMPENSATE','PKG_LEAVE_BATCH');
-- 判据：0

-- ############################################################################
-- §3 关键扩展表与兼容视图：垂直拆表后核对列与班次列位于独立扩展表（缺一即 ORA-00942）
-- ############################################################################
SELECT table_name, COUNT(*) AS 列数
  FROM user_tab_columns
 WHERE table_name IN ('LEAVE_TASK_VERIFY_EXT', 'LEAVE_TASK_SHIFT_EXT')
 GROUP BY table_name
 ORDER BY table_name;
-- 判据：LEAVE_TASK_SHIFT_EXT 5 列 / LEAVE_TASK_VERIFY_EXT 10 列

SELECT object_name, object_type, status
  FROM user_objects
 WHERE object_name IN ('V_LEAVE_DAILY_DETAIL_FULL', 'V_LEAVE_DAILY_OVERVIEW',
                       'V_LEAVE_TASK_PAYCODE', 'V_LEAVE_TASK_SHIFT')
 ORDER BY object_name;
-- 判据：4 行，status 全 VALID

SELECT table_name, COUNT(*) AS 列数
  FROM user_tab_columns
 WHERE table_name IN ('BPM_LEAVE_TYPE_MAP_STG','BPM_PAYCODE_CFG_STG',
                      'BPM_LEAVE_TYPE_MAP','BPM_PAYCODE_CFG')
 GROUP BY table_name
 ORDER BY table_name;
-- 判据：表A STG 2 / 表B STG 14 / 表A 5（含技术列）/ 表B 17（含技术列）

SELECT table_name, COUNT(*) AS 列数
  FROM user_tab_columns
 WHERE table_name IN ('BPM_LEAVE_TYPE_MAP_BAK','BPM_PAYCODE_CFG_BAK')
 GROUP BY table_name
 ORDER BY table_name;
-- 判据：_BAK 表A 5 / 表B 17，与正式表同构（同步包 INSERT ... SELECT * 写 _BAK，列序/类型不一致会报 ORA-00932；若不对：DROP 后 CREATE TABLE x_BAK AS SELECT * FROM x WHERE 1=0）

-- ############################################################################
-- §4 批次表：必须 0 个 RUNNING（上线前不允许有在跑的批）
-- ############################################################################
SELECT batch_id, batch_status, stage_code
  FROM leave_batch
 WHERE batch_status = 'RUNNING';
-- 判据：0 行

SELECT COUNT(*) AS 批次总数 FROM leave_batch;
-- 生产空库应为 0；若客户已有历史批次，先确认没有 RUNNING 残留

-- ############################################################################
-- §5 配置数据：两表行数一致，且无孤儿映射
-- ############################################################################
SELECT (SELECT COUNT(*) FROM BPM_LEAVE_TYPE_MAP) AS A_CNT,
       (SELECT COUNT(*) FROM BPM_PAYCODE_CFG)    AS B_CNT
  FROM DUAL;

SELECT a.BPM_LEAVE_NAME, a.KRONOS_LEAVE_CODE
  FROM BPM_LEAVE_TYPE_MAP a
 WHERE NOT EXISTS (SELECT 1 FROM BPM_PAYCODE_CFG b
                    WHERE TRIM(b.KRONOS_LEAVE_CODE) = TRIM(a.KRONOS_LEAVE_CODE));
-- 判据：0 行。[WARN] 有行 → 表B 少配置，M2 解析该假种会整单转异常

-- ############################################################################
-- §6 Kronos 依赖对象可见性（包体运行时要查这些视图/表）
--    这些不是本次新建的，属 Kronos 自带；不可见说明连接账号或同义词有问题
-- ############################################################################
SELECT object_name, object_type, status
  FROM all_objects
 WHERE object_name IN ('VP_EMPLOYEEV42','VP_TOTALS','SHIFTASSIGNMNT','VIVO_CALENDARDTM')
   AND owner = 'TKCSOWNER'
 ORDER BY object_name;
-- 判据：4 行（VIEW/TABLE 均可），status=VALID。
-- 若 0 行：先确认这些对象的属主不是 TKCSOWNER（改用 all_objects 只按 object_name 查一次）。

SELECT COUNT(*) AS 视图可见 FROM vp_employeev42 WHERE ROWNUM <= 1;
SELECT COUNT(*) AS 日历可见 FROM vivo_calendardtm WHERE ROWNUM <= 1;
-- 判据：两条都不报 ORA-00942 / ORA-00904，能返回 0 或 1 即“可见”。
-- 本查询只验可见性，不代表数据完整性（测试库曾大量删员工，生产以实际为准）。

-- ############################################################################
-- §7 一条总判（贴一行就能看全部关键指标）
-- ############################################################################
SELECT (SELECT COUNT(*) FROM user_tables
         WHERE table_name IN ('BPM_LEAVE_TYPE_MAP','BPM_PAYCODE_CFG',
               'BPM_LEAVE_TYPE_MAP_STG','BPM_PAYCODE_CFG_STG','BPM_LEAVE_TYPE_MAP_BAK',
               'BPM_PAYCODE_CFG_BAK','BPM_LEAVE_CFG_SYNC_LOG','LEAVE_RAW_RECORD',
               'LEAVE_EXTRACT_TMP','LEAVE_DAILY_DETAIL','LEAVE_PROCESS_LOG',
               'LEAVE_DOC_STATUS','LEAVE_M5_BASELINE','LEAVE_BATCH',
               'BPM_LEAVE_STG','LEAVE_IMPORT_STG'))                     AS 表数,
       (SELECT COUNT(*) FROM user_objects
         WHERE object_name IN ('PKG_LEAVE_CONST','PKG_LEAVE_PARSE','PKG_LEAVE_TASK',
               'PKG_LEAVE_CFG_SYNC','PKG_LEAVE_FULL_DAY','PKG_LEAVE_CUT_CLEAR',
               'PKG_SHIFT_CUT_V2','PKG_LEAVE_COMPENSATE','PKG_LEAVE_BATCH')
           AND status = 'VALID')                                        AS VALID对象,
       (SELECT COUNT(*) FROM user_errors
         WHERE name IN ('PKG_LEAVE_CONST','PKG_LEAVE_PARSE','PKG_LEAVE_TASK',
               'PKG_LEAVE_CFG_SYNC','PKG_LEAVE_FULL_DAY','PKG_LEAVE_CUT_CLEAR',
               'PKG_SHIFT_CUT_V2','PKG_LEAVE_COMPENSATE','PKG_LEAVE_BATCH')) AS 编译错误,
       (SELECT COUNT(*) FROM user_indexes
         WHERE index_name IN ('UX_LEAVE_BATCH_ONE_RUN','IDX_DETAIL_BATCH_TASK_STAT','IDX_DETAIL_REF_ID')
           AND status = 'VALID')                                        AS 关键索引,
       (SELECT COUNT(*) FROM leave_batch WHERE batch_status='RUNNING')  AS RUNNING批,
       (SELECT COUNT(*) FROM BPM_LEAVE_TYPE_MAP)                        AS 配置A行,
       (SELECT COUNT(*) FROM BPM_PAYCODE_CFG)                           AS 配置B行,
       CASE WHEN (SELECT COUNT(*) FROM user_tables
                   WHERE table_name IN ('BPM_LEAVE_TYPE_MAP','BPM_PAYCODE_CFG',
                         'BPM_LEAVE_TYPE_MAP_STG','BPM_PAYCODE_CFG_STG','BPM_LEAVE_TYPE_MAP_BAK',
                         'BPM_PAYCODE_CFG_BAK','BPM_LEAVE_CFG_SYNC_LOG','LEAVE_RAW_RECORD',
                         'LEAVE_EXTRACT_TMP','LEAVE_DAILY_DETAIL','LEAVE_PROCESS_LOG',
                         'LEAVE_DOC_STATUS','LEAVE_M5_BASELINE','LEAVE_BATCH',
                         'BPM_LEAVE_STG','LEAVE_IMPORT_STG')) = 16
             AND (SELECT COUNT(*) FROM user_objects
                   WHERE object_name IN ('PKG_LEAVE_CONST','PKG_LEAVE_PARSE','PKG_LEAVE_TASK',
                         'PKG_LEAVE_CFG_SYNC','PKG_LEAVE_FULL_DAY','PKG_LEAVE_CUT_CLEAR',
                         'PKG_SHIFT_CUT_V2','PKG_LEAVE_COMPENSATE','PKG_LEAVE_BATCH')
                     AND status = 'VALID') = 17
             AND (SELECT COUNT(*) FROM user_errors
                   WHERE name IN ('PKG_LEAVE_CONST','PKG_LEAVE_PARSE','PKG_LEAVE_TASK',
                         'PKG_LEAVE_CFG_SYNC','PKG_LEAVE_FULL_DAY','PKG_LEAVE_CUT_CLEAR',
                         'PKG_SHIFT_CUT_V2','PKG_LEAVE_COMPENSATE','PKG_LEAVE_BATCH')) = 0
             AND (SELECT COUNT(*) FROM user_indexes
                   WHERE index_name IN ('UX_LEAVE_BATCH_ONE_RUN','IDX_DETAIL_BATCH_TASK_STAT','IDX_DETAIL_REF_ID')
                     AND status = 'VALID') = 3
             AND (SELECT COUNT(*) FROM leave_batch WHERE batch_status='RUNNING') = 0
            THEN 'PASS:DB侧就绪,可配KNI' ELSE 'FAIL:按上列逐项排查' END AS 总判定
  FROM DUAL;
-- 判据：表数=16 / VALID对象=17 / 编译错误=0 / 关键索引=3 / RUNNING批=0 / 总判定=PASS
