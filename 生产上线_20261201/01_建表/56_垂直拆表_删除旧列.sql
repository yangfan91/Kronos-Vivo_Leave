-- ============================================================================
-- 56_垂直拆表_删除旧列.sql
-- 用途:物理垂直拆表（方案二·第二阶段：从 LEAVE_DAILY_DETAIL 移除已迁出的 12 个旧列）
-- ⚠️ 执行前提（全部满足后再执行）:
--   1) 55_垂直拆表_扩展表与迁移.sql 已执行且存量数据回填完成
--   2) 7 个业务包已全部重编译 VALID，且不再引用主表这 12 个旧列
--   3) 3 个 KNX（S07 / S10 / S18）已改为读取扩展表或 V_LEAVE_DAILY_DETAIL_FULL
--   4) 全链路回归测试通过，且生产稳定运行确认无漏网查询
-- ============================================================================

DECLARE
    v_ext_cnt NUMBER := 0;
    PROCEDURE drop_col(p_col VARCHAR2) IS
        v_cnt NUMBER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt
          FROM USER_TAB_COLUMNS
         WHERE TABLE_NAME  = 'LEAVE_DAILY_DETAIL'
           AND COLUMN_NAME = p_col;
        IF v_cnt > 0 THEN
            EXECUTE IMMEDIATE 'ALTER TABLE LEAVE_DAILY_DETAIL DROP COLUMN ' || p_col;
            DBMS_OUTPUT.PUT_LINE('已删除列 LEAVE_DAILY_DETAIL.' || p_col);
        ELSE
            DBMS_OUTPUT.PUT_LINE('列已不存在,跳过 LEAVE_DAILY_DETAIL.' || p_col);
        END IF;
    END;
BEGIN
    SELECT COUNT(*) INTO v_ext_cnt
      FROM USER_TABLES
     WHERE TABLE_NAME IN ('LEAVE_TASK_VERIFY_EXT', 'LEAVE_TASK_SHIFT_EXT');
    IF v_ext_cnt < 2 THEN
        RAISE_APPLICATION_ERROR(-20056, '扩展表 LEAVE_TASK_VERIFY_EXT / LEAVE_TASK_SHIFT_EXT 不完整,禁止删除旧列!');
    END IF;

    -- 迁入 LEAVE_TASK_SHIFT_EXT 的 2 列
    drop_col('SHIFT_BEFORE');
    drop_col('SHIFT_AFTER');

    -- 迁入 LEAVE_TASK_VERIFY_EXT 的 10 列
    drop_col('M3_TARGET_IDS');
    drop_col('M3_TARGET_TIME');
    drop_col('M3_BASELINE_IDS');
    drop_col('M3_BASELINE_SUM');
    drop_col('M3_VERIFY_RESULT');
    drop_col('M4_BASELINE');
    drop_col('M5_BASELINE_IDS');
    drop_col('M5_BASELINE_CNT');
    drop_col('M5_BASELINE_TIME');
    drop_col('M5_VERIFY_RESULT');
END;
/

-- 删除旧列后验收：LEAVE_DAILY_DETAIL 应剩余 24 列，且所有包和视图保持 VALID
SELECT COUNT(*) AS REMAINING_COLS
  FROM USER_TAB_COLUMNS
 WHERE TABLE_NAME = 'LEAVE_DAILY_DETAIL';

SELECT OBJECT_NAME, OBJECT_TYPE, STATUS
  FROM USER_OBJECTS
 WHERE OBJECT_NAME LIKE 'PKG_LEAVE%'
    OR OBJECT_NAME LIKE 'PKG_SHIFT%'
    OR OBJECT_NAME LIKE 'V_LEAVE_%'
 ORDER BY OBJECT_TYPE, OBJECT_NAME;
