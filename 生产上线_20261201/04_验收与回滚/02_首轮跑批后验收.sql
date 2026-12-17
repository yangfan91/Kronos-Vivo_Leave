-- ============================================================================
-- 02_首轮跑批后验收.sql   （全只读）
-- 用途：IF1~IF6 手工跑完后，判定这一轮是否“真的成功”
-- 执行：把下方 'B20261201R1' 换成实际批号（字面量，⛔ 不要用 & 变量），逐段 F5
-- ============================================================================

-- ############################################################################
-- A 批次收口：状态必须 DONE，REMARK 里应有 P1-8 收口汇总
-- ############################################################################
SELECT BATCH_ID, BATCH_STATUS, STAGE_CODE, DETAIL_CNT,
       TO_CHAR(CREATED_TIME,'YYYY-MM-DD HH24:MI:SS') AS 建批时间,
       TO_CHAR(FINISH_TIME ,'YYYY-MM-DD HH24:MI:SS') AS 收口时间,
       ROUND((FINISH_TIME - CREATED_TIME) * 1440)    AS 总耗时分,
       REMARK
  FROM LEAVE_BATCH
 WHERE BATCH_ID = 'B20261201R1';
-- 判据：BATCH_STATUS=DONE；REMARK 含“P1-8收口”；总耗时分钟记下来用于校准告警阈值

-- ############################################################################
-- B 明细终态：无 PROCESSING；PENDING/RETRY 与收口汇总对得上
-- ############################################################################
SELECT STATUS, TASK_TYPE, COUNT(*) AS 条数
  FROM LEAVE_DAILY_DETAIL
 WHERE BATCH_ID = 'B20261201R1'
 GROUP BY STATUS, TASK_TYPE
 ORDER BY STATUS, TASK_TYPE;

SELECT COUNT(*) AS 处理中残留
  FROM LEAVE_DAILY_DETAIL
 WHERE BATCH_ID = 'B20261201R1' AND STATUS = 'PROCESSING';
-- 判据：0。有残留说明某个 XML 步失败或某步只 claim 没回写

-- ############################################################################
-- C 异常明细归因（解析阶段就判异常的，不会进 Kronos）
-- ############################################################################
SELECT NVL(SUBSTR(EXCEPTION_REASON,1,60),'(无)') AS 异常摘要, COUNT(*) AS 条数
  FROM LEAVE_DAILY_DETAIL
 WHERE BATCH_ID = 'B20261201R1' AND EXCEPTION_FLAG = 'Y'
 GROUP BY NVL(SUBSTR(EXCEPTION_REASON,1,60),'(无)')
 ORDER BY 条数 DESC;
-- 判据：每类原因都能解释（员工不存在/无班次/槽位不明等）；
--       出现“映射未命中/付码为空”= 配置表问题，回 03-02 修 .TBL 再同步

-- ############################################################################
-- D 付码口径抽查：明细里的 KRONOS_PAYCODE 应是真实中文付码
-- ############################################################################
SELECT KRONOS_PAYCODE, COUNT(*) AS 条数
  FROM LEAVE_DAILY_DETAIL
 WHERE BATCH_ID = 'B20261201R1' AND EXCEPTION_FLAG = 'N'
 GROUP BY KRONOS_PAYCODE
 ORDER BY 条数 DESC;
-- 判据：全是 TBL 表B 里存在的付码；出现 NULL 或英文映射名（如 sick）说明仍走了旧口径

-- ############################################################################
-- E 单据完成度：全部明细成功的单据才 COMPLETED
-- ############################################################################
SELECT DOC_STATUS, COUNT(*) AS 单据数
  FROM LEAVE_DOC_STATUS
 WHERE (DOC_NO, DOC_VERSION) IN (
       SELECT DOC_NO, DOC_VERSION FROM LEAVE_DAILY_DETAIL WHERE BATCH_ID = 'B20261201R1')
 GROUP BY DOC_STATUS;
-- 判据：PROCESSING 应为 0 或只剩确实有异常明细的单据（PARTIAL/MANUAL）

-- ############################################################################
-- F 日志：每明细最后一步是什么，有没有反复 RETRY
-- ############################################################################
SELECT STEP_CODE, STATUS, COUNT(*) AS 条数
  FROM LEAVE_PROCESS_LOG
 WHERE BATCH_ID = 'B20261201R1'
 GROUP BY STEP_CODE, STATUS
 ORDER BY STEP_CODE, STATUS;

SELECT * FROM (
  SELECT LOG_ID, DETAIL_ID, STEP_CODE, STATUS,
         TO_CHAR(EXEC_TIME,'MM-DD HH24:MI:SS') AS 时间,
         RETRY_COUNT, SUBSTR(ERROR_MESSAGE,1,100) AS 错误摘要
    FROM LEAVE_PROCESS_LOG
   WHERE BATCH_ID = 'B20261201R1'
   ORDER BY LOG_ID DESC
) WHERE ROWNUM <= 20;

-- ############################################################################
-- G 无残留：RUNNING 批 0、陈旧 RUNNING 0
-- ############################################################################
SELECT COUNT(*) AS RUNNING残留 FROM LEAVE_BATCH WHERE BATCH_STATUS = 'RUNNING';
-- 判据：0

SELECT BATCH_ID, STAGE_CODE, ROUND((SYSDATE-CREATED_TIME)*1440) AS 已运行分
  FROM LEAVE_BATCH
 WHERE BATCH_STATUS = 'RUNNING' AND CREATED_TIME < SYSDATE - 360/1440;
-- 判据：0 行

-- ############################################################################
-- H 一条总判
-- ############################################################################
SELECT (SELECT BATCH_STATUS FROM LEAVE_BATCH WHERE BATCH_ID = 'B20261201R1')      AS 批次状态,
       (SELECT STAGE_CODE   FROM LEAVE_BATCH WHERE BATCH_ID = 'B20261201R1')      AS 最后阶段,
       (SELECT COUNT(*) FROM LEAVE_DAILY_DETAIL
         WHERE BATCH_ID = 'B20261201R1' AND STATUS = 'PROCESSING')                AS 处理中,
       (SELECT COUNT(*) FROM LEAVE_DAILY_DETAIL
         WHERE BATCH_ID = 'B20261201R1' AND STATUS IN ('PENDING','RETRY'))        AS 未完成,
       (SELECT COUNT(*) FROM LEAVE_DAILY_DETAIL
         WHERE BATCH_ID = 'B20261201R1' AND EXCEPTION_FLAG = 'Y')                 AS 异常,
       (SELECT COUNT(*) FROM LEAVE_BATCH WHERE BATCH_STATUS = 'RUNNING')          AS RUNNING,
       CASE WHEN (SELECT BATCH_STATUS FROM LEAVE_BATCH WHERE BATCH_ID = 'B20261201R1') = 'DONE'
             AND (SELECT COUNT(*) FROM LEAVE_DAILY_DETAIL
                   WHERE BATCH_ID = 'B20261201R1' AND STATUS = 'PROCESSING') = 0
            THEN 'PASS:本轮收口' ELSE 'FAIL:看 A~G' END                            AS 总判定
  FROM DUAL;
