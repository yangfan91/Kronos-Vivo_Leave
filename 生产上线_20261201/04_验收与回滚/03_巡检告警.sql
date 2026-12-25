-- ============================================================================
-- 39.3_巡检_LEAVE_BATCH告警SQL.sql
--
-- 用途:把 38.1 末段 / 39 号 V5 的"人工记得查"升级成可挂监控的单行巡检。
--       依据:38 号设计 §8「卡住的 RUNNING 必须有告警」、39.1 §3 上线前闸门。
--
-- 特点:
--   ★ 全部只读,任何一段都可以单独跑;不改变任何数据。
--   ★ A1 恒返回 1 行(即使没有 RUNNING 批),判定列只有 OK / ALERT 两值,
--     可直接接监控平台的"按列取值告警",不需要判空结果集。
--   ★ 不依赖 39.2 守卫包 —— 守卫尚未批准启用时,本巡检就是唯一的自动防线。
--
-- 前置:38.1 LEAVE_BATCH 已建(2026-11-12 已确认),39 号 V1 全 VALID。
-- ✅ 阈值:360 分钟(6 小时),2026-11-12 18:06 按实测定案、**已全部替换完毕**:
--   旧接口 2026-11-12 04:29→07:04,持续 2.57722h ≈ 155 分钟;
--   每天 3000+ 行、调用 API 会排队;业务接受「审批→次日生效」→ 保留日频。
--   取 360 ≈ 2.3× 正常耗时,正常长跑不再误报;日频下最晚 6h 发现卡死,
--   仍有约 18h 人工处置窗口。与 39.2 的 C_STALE_MINUTES 同值。
--   ✅ 本文件可执行 SQL 共 5 处(:40/:44/:49/:96/:109)已全改为 360/1440;
--      全库 9 处同步清单见 38_M0 §10.1 第 5 条。自检:全目录 grep
--      `360/1440` 应命中 9 处 SQL 行;grep `30/1440` 的剩余命中必须
--      全是注释/说明行(⛔ 别用「0 处」当判据,本说明自身会命中)。
--   ✅ **A1 现在可以按原样挂了**(§8 要求、守卫未启用时唯一的自动防线)。
-- 建议频率:每 5 分钟一次;6h 阈值下 ALERT 本身已是超时信号,不再叠 10 分钟去抖。
-- ⚠ 首轮跑完拿到真实耗时后,按 38_M0 §10.1 第 4 条校准本阈值。
-- 日期:2026-11-12
-- ============================================================================


-- ############################################################################
-- A1 ★主巡检:单行、恒有输出,挂监控就用这一条
--    判定 = ALERT 的两个条件(任一成立):
--      ① 存在 RUNNING 且建批超过 360 分钟(6h) → 该轮大概率卡死;
--         (18:06 定案,正常单轮 155 分钟,详见文件头)
--      ② RUNNING 批次数 > 1                  → 串行门被绕过 / 有并发实例
--         (此条与单轮耗时无关,**任何阈值下都有效,是并发的主告警**)。
--    判定 = OK 的条件:0 个 RUNNING(两轮之间),或 1 个且未超阈值(正在跑)。
-- ############################################################################
SELECT 'LEAVE_BATCH_STALE_RUNNING'                                  AS 检查项,
       TO_CHAR(SYSDATE, 'YYYY-MM-DD HH24:MI:SS')                   AS 检查时间,
       COUNT(*)                                                    AS RUNNING批次数,
       NVL(SUM(CASE WHEN CREATED_TIME < SYSDATE - 360/1440
                    THEN 1 ELSE 0 END), 0)                         AS 陈旧批次数,
       NVL(MAX(ROUND((SYSDATE - CREATED_TIME) * 24 * 60)), 0)      AS 最久运行分钟,
       CASE WHEN COUNT(*) > 1
                 OR NVL(SUM(CASE WHEN CREATED_TIME < SYSDATE - 360/1440
                                 THEN 1 ELSE 0 END), 0) > 0
            THEN 'ALERT' ELSE 'OK' END                             AS 判定,
       CASE WHEN COUNT(*) > 1
            THEN '多个 RUNNING:查并发实例/是否绕过串行门'
            WHEN NVL(SUM(CASE WHEN CREATED_TIME < SYSDATE - 360/1440
                              THEN 1 ELSE 0 END), 0) > 0
            THEN '批次卡死:按 39.3 B1 明细核对后走 C1 处置'
            ELSE '正常' END                                         AS 处置提示
  FROM LEAVE_BATCH
 WHERE BATCH_STATUS = 'RUNNING';


-- ############################################################################
-- A2 辅助巡检:最近 24 小时的批次收尾情况(发现"FAILED 突增"或"批次从不收尾")
--    不参与 A1 判定,给值班看趋势用。
-- ############################################################################
SELECT BATCH_STATUS,
       COUNT(*) AS 批次数,
       MIN(TO_CHAR(CREATED_TIME, 'MM-DD HH24:MI')) AS 最早,
       MAX(TO_CHAR(CREATED_TIME, 'MM-DD HH24:MI')) AS 最晚
  FROM LEAVE_BATCH
 WHERE CREATED_TIME > SYSDATE - 1
 GROUP BY BATCH_STATUS
 ORDER BY BATCH_STATUS;


-- ############################################################################
-- B1 告警明细:ALERT 后第一件事,把卡住的批次和它的最后阶段拉出来
--    STAGE_CODE 能直接定位"卡在哪个 Step":例如停在 S07 说明 XML API Link 那一步挂了,
--    而 f_run 的 EXCEPTION 处理不到 XML 步 —— 这正是批次会一直留在 RUNNING 的主因。
-- ############################################################################
SELECT BATCH_ID, BATCH_TYPE, STAGE_CODE, DETAIL_CNT, TRIGGER_SRC,
       TO_CHAR(CREATED_TIME, 'YYYY-MM-DD HH24:MI:SS')  AS 建批时间,
       ROUND((SYSDATE - CREATED_TIME) * 24 * 60)       AS 已运行分钟,
       SUBSTR(REMARK, 1, 200)                          AS 备注
  FROM LEAVE_BATCH
 WHERE BATCH_STATUS = 'RUNNING'
 ORDER BY CREATED_TIME;


-- ############################################################################
-- B2 ★处置前只读检查:这批留下了什么状态的数据?
--    ⚠ 只要存在 PROCESSING 明细,就不能简单置 FAILED —— 它们会永久悬空,
--      下一轮 sp_claim 也领不走(只认 PENDING)。必须先按 38_M0 §8 的补偿口径处理。
-- ############################################################################
SELECT d.TASK_TYPE, d.STATUS, d.EXCEPTION_FLAG,
       COUNT(*) AS 明细数,
       COUNT(DISTINCT d.EMPLOYEE_NO) AS 涉及人数
  FROM LEAVE_DAILY_DETAIL d
 WHERE d.BATCH_ID IN (SELECT BATCH_ID FROM LEAVE_BATCH
                       WHERE BATCH_STATUS = 'RUNNING'
                         AND CREATED_TIME < SYSDATE - 360/1440)
 GROUP BY d.TASK_TYPE, d.STATUS, d.EXCEPTION_FLAG
 ORDER BY d.TASK_TYPE, d.STATUS;

-- B3 该批的处理日志(确认真跑到哪一步)
--    列名以 02_DDL_业务表.sql:120-134 为准:时间列是 EXEC_TIME,不是 LOG_TIME;
--    BATCH_ID 在 :125,STEP_CODE 在 :123,两者都存在。
SELECT STEP_CODE, STATUS, COUNT(*) AS 日志数,
       MIN(TO_CHAR(EXEC_TIME, 'MM-DD HH24:MI:SS')) AS 最早,
       MAX(TO_CHAR(EXEC_TIME, 'MM-DD HH24:MI:SS')) AS 最晚
  FROM LEAVE_PROCESS_LOG
 WHERE BATCH_ID IN (SELECT BATCH_ID FROM LEAVE_BATCH
                     WHERE BATCH_STATUS = 'RUNNING'
                       AND CREATED_TIME < SYSDATE - 360/1440)
 GROUP BY STEP_CODE, STATUS
 ORDER BY STEP_CODE, STATUS;


-- ############################################################################
-- C1 人工处置模板(⚠ 写库,注释状态,确认后手工摘出来执行,绝不要整段跑)
--    前提:B1 确认该轮确实已死(KNI 实例已停/被强杀),B2 的 PROCESSING 已按口径处置完。
-- ############################################################################
/*
UPDATE LEAVE_BATCH
   SET BATCH_STATUS = 'FAILED',
       FINISH_TIME  = SYSDATE,
       REMARK       = SUBSTRB('人工置失败(39.3 卡死巡检):' || NVL(REMARK, ''), 1, 500)
 WHERE BATCH_ID = '&待处理的批次号'
   AND BATCH_STATUS = 'RUNNING';
COMMIT;

-- 处置后立即复核:A1 判定应变回 OK,RUNNING 批次数 = 0
-- SELECT COUNT(*) FROM LEAVE_BATCH WHERE BATCH_STATUS = 'RUNNING';
--
-- 下一轮 S02 才会重新建批。若启用了 39.2 守卫,在置 FAILED 之前
-- 每个 Step 都会返回 SKIP:stale-batch:<批次号>,属预期行为,不是新的故障。
*/


-- ############################################################################
-- C2 与 39.2 守卫的关系
-- ############################################################################
--   · 未启用 39.2:A1 是**唯一**自动防线。ALERT 出现时,后续轮次可能已经在旧批上
--     错跑过 S03/S05/S13,处置时须一并核对这批明细有没有被重复处理。
--   · 已启用 39.2:守卫会在超阈值后让所有 Step 停在 SKIP:stale-batch,
--     不会再动数据;但批次也不会自己置 FAILED —— 仍然要靠 A1 告警 + C1 处置收口。
--   · 因此两者是配套关系:**先有告警,再谈守卫**;只上守卫不上告警 = 静默停摆。
