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
  PROCEDURE refresh_doc_status;

END pkg_leave_parse;
