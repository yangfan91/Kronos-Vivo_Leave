# 03-02 WFC 配置表 .TBL + C01/C02 装载 Link

> 目的：客户在 WFC 界面维护“假种映射”和“付码配置”，**不碰数据库**。
> 链路：`WFC 表格 .TBL` →（C01/C02 Link）→ `*_STG` 中转表 →（`pkg_leave_cfg_sync`）→ 两张正式表。
> 口径依据：**76 号（表A 2 列 / 表B 14 列，实配口径）**——`PAYRULE`/`ENABLED`/`EFFECTIVE_DATE` 已从表A 回迁到表B：`PAYRULE` 在 **field# 2**（紧跟 `KRONOS_LEAVE_CODE`），`WORKDAY/RESTDAY/HOLIDAY_PAYCODE` 为 field# 3/4/5，`ENABLED`/`EFFECTIVE_DATE` 在 field# 12/13，**覆盖 71 号的 5 列/11 列**。

---

## 1. 两张表的结构（列序 = Link 的 field#，不可调）

### 1.1 `BPM_LEAVE_TYPE_MAP.TBL`（表A，2 列）

| field# | 列名 | 说明 |
|---|---|---|
| 1 | `BPM_LEAVE_NAME` | BPM 假种名，业务键 |
| 2 | `KRONOS_LEAVE_CODE` | 逻辑映射名（不是真实付码），关联表B |

### 1.2 `BPM_PAYCODE_CFG.TBL`（表B，14 列）

| field# | 列名 | 说明 |
|---|---|---|
| 1 | `KRONOS_LEAVE_CODE` | 逻辑映射名，业务键 |
| 2 | `PAYRULE` | 工资规则，可空（空=回退员工视图 PAYRULENAME） |
| 3 | `WORKDAY_PAYCODE` | 工作日真实付码（非空） |
| 4 | `RESTDAY_PAYCODE` | 休息日付码，空=同工作日 |
| 5 | `HOLIDAY_PAYCODE` | 节假日付码，空=回落休息日→工作日 |
| 6 | `MIN_HOURS` | 最小时数 |
| 7 | `UNIT` | **时数粒度**（0.5/4/8），不是 HOUR/DAY 单位 |
| 8 | `MAX_HOURS` | 日封顶时数 |
| 9 | `SKIP_HOLIDAY` | 跳过节假日 Y/N |
| 10 | `CHECK_SCHEDULE` | 按班次计算 Y/N（特殊假期配 N） |
| 11 | `DEFAULT_START` | 无班次默认起点 `HH24:MI` |
| 12 | `ENABLED` | Y/N，可空（空按 Y）；按 `KRONOS_LEAVE_CODE` 整条启停 |
| 13 | `EFFECTIVE_DATE` | 生效日期 `YYYY-MM-DD`，可空（仅留痕，不参与过滤） |
| 14 | `REMARK` | 备注 |

> 本目录 `Interface/` 下已放两份可直接粘贴的 `.TBL`：`Interface/BPM_LEAVE_TYPE_MAP.TBL`（2 列 × 20 数据行）、`Interface/BPM_PAYCODE_CFG.TBL`（14 列 × 20 数据行）。
> 与 `01_建表/70_配置种子数据.sql` 内容等价，**二选一**：要么跑 SQL 灌正式表，要么走 .TBL 导入。

---

## 2. 在 WFC 建两张 .TBL

1. WFC → **Administration（管理）** → Quick Links → **查找表格**。
2. **新增**，命名 `BPM_LEAVE_TYPE_MAP.TBL`。
3. 进入表格编辑器，按 §1.1 从上到下建 **2** 列（全 Text / Variable，长度 Variable）。
4. 第 1 行填表头（就是列名），第 2 行起填数据。可直接把本目录 `Interface/BPM_LEAVE_TYPE_MAP.TBL` 的内容整体粘贴。
5. 保存。
6. 同样建 `BPM_PAYCODE_CFG.TBL`，**14** 列，粘贴 `Interface/BPM_PAYCODE_CFG.TBL` 内容，保存。
7. 检查：两张表的单元格里**不要出现 `&` 开头的值**（WFC 可能当变量）；中文付码中的空格原样保留。

---

## 3. 建 C01 / C02 两个装载 Link（Interface Designer）

### 3.1 C01 `VIVO_Leave_C01_LeaveTypeMap`

| 页签 | 配置 |
|---|---|
| Source | Source Type = `Lookup Table`；Source Table Name = `BPM_LEAVE_TYPE_MAP.TBL`；Number of records to skip = `1` |
| Records/Tables | 输出表 `BPM_LEAVE_TYPE_MAP_STG`；Interval = `Record`；Size = `8000`；Fields = `2`；Qualifiers = `0` |
| Field Definitions | 2 行，Action 统一 `Transfer field N:0 from source file`，Column Name 按 §1.1 顺序 |
| Functions & Variables | `:cleanup` = Preopen(First) → `SQL Query: TRUNCATE TABLE BPM_LEAVE_TYPE_MAP_STG; {Default Database Connection}`；`:load` = Postprocess → **建议 Disabled**（见 §4） |

### 3.2 C02 `VIVO_Leave_C02_PaycodeCfg`

| 页签 | 配置 |
|---|---|
| Source | Source Type = `Lookup Table`；Source Table Name = `BPM_PAYCODE_CFG.TBL`；Number of records to skip = `1` |
| Records/Tables | 输出表 `BPM_PAYCODE_CFG_STG`；Interval = `Record`；Size = `8000`；Fields = `14`；Qualifiers = `0` |
| Field Definitions | 14 行，Column Name 按 §1.2 顺序 |
| Functions & Variables | `:cleanup` = Preopen(First) → `TRUNCATE TABLE BPM_PAYCODE_CFG_STG; {Default Database Connection}`；**不配 `:load`**（已按 §4 方案① 移至 IF1 的 `VIVO_Leave_C03_CfgSync` DB 步统一触发） |

**Field Definitions 逐行（照填，别按列名猜）：**

C01：
| # | Column Name | Action |
|---|---|---|
| 1 | BPM_LEAVE_NAME | Transfer field 1:0 from source file |
| 2 | KRONOS_LEAVE_CODE | Transfer field 2:0 |

C02：
| # | Column Name | Action |
|---|---|---|
| 1 | KRONOS_LEAVE_CODE | Transfer field 1:0 |
| 2 | PAYRULE | Transfer field 2:0 |
| 3 | WORKDAY_PAYCODE | Transfer field 3:0 |
| 4 | RESTDAY_PAYCODE | Transfer field 4:0 |
| 5 | HOLIDAY_PAYCODE | Transfer field 5:0 |
| 6 | MIN_HOURS | Transfer field 6:0 |
| 7 | UNIT | Transfer field 7:0 |
| 8 | MAX_HOURS | Transfer field 8:0 |
| 9 | SKIP_HOLIDAY | Transfer field 9:0 |
| 10 | CHECK_SCHEDULE | Transfer field 10:0 |
| 11 | DEFAULT_START | Transfer field 11:0 |
| 12 | ENABLED | Transfer field 12:0 |
| 13 | EFFECTIVE_DATE | Transfer field 13:0 |
| 14 | REMARK | Transfer field 14:0 |

---

## 4. 🔴 同步动作放哪（关键，别配成 -20001）

`sp_sync_from_tbl` 有**空表保护**：两张 STG 任一为 0 行 → 直接报
`-20001 配置同步拒绝：STG 为空`。而 C01 先跑、C02 后跑，C01 的 `:load` 触发时表B STG 还是空的。
所以三选一，**推荐第 1 种**：

| 方案 | 做法 | 评价 |
|---|---|---|
| **① 推荐** | C01、C02 的 `:load` 都 **Disabled**，只做 TBL→STG；在 IF1 里 C02 之后加一个 DB Step：`SELECT pkg_leave_cfg_sync.f_sync_from_tbl('N') AS R FROM DUAL`（命名为 `VIVO_Leave_C03_CfgSync`，避免 WIM 剥离 `BEGIN...END;` 末尾分号报 ORA-06550） | 同步点唯一、可观测、失败能拦停 |
| ② 折中 | C01 `:load` Disabled，C02 `:load` Enabled（Postprocess） | 行数够就行；但同步失败只体现在 C02 报错 |
| ③ 不推荐 | 两个 `:load` 都 Enabled | C01 必报 -20001，看起来像配置错了 |

> **已定案采用 ①**：IF1 实际是 `C01 → C02 → C03(DB步 SELECT pkg_leave_cfg_sync.f_sync_from_tbl('N') AS R FROM DUAL) → S01 → S02 → S03`，C01/C02 的 `:load` 均 Disabled。

---

## 5. 三条禁令

1. ⛔ **Preview Output 0 行不代表配置正确**——0 行不写库、不转类型。必须静态核对 §3.2 两张 Field 表，
   再用有数据的 .TBL 跑一次，看 STG 实际落数。
2. ⛔ 不要保留 `:stop` / `stop1`（`BEGIN PRC_VIVO_DELAY_1M; END;`）——那是从 TravelDelete 系复制来的延时步，
   新流程不需要。
3. ⛔ `:load` 必须在 **Postprocess**，不能放 Preopen/Preprocess，否则会同步半张表。
4. ⛔ **STG 行数偏少时不要直接同步**：`sp_sync_from_tbl('N')` 不校验“STG 行数 = TBL 行数”，少灌的行会静默不更新。
   测试库曾出现首跑 C02 只落 13/20 行、重跑即恢复 20/20 → 所以每次跑完 C01/C02 先查 §6 ①，行数少于 TBL 数据行数就**重跑 C02**（必要时再跑 C01）再同步。
5. ⛔ 小数时数（`MIN_HOURS`/`UNIT`/`MAX_HOURS`）必须带前导 0：写 `0.5`，不能写 `.5`（同步包数值校验 `^[0-9]+([.][0-9]+)?$` 会报 `ORA-20008`）。

---

## 6. 验收

```sql
-- ① 两 STG 行数 = 两 .TBL 数据行数（样例各 21）
SELECT (SELECT COUNT(*) FROM BPM_LEAVE_TYPE_MAP_STG) AS STG_A,
       (SELECT COUNT(*) FROM BPM_PAYCODE_CFG_STG)    AS STG_B
  FROM DUAL;

-- ② 同步日志最新一行
SELECT SYNC_TIME, SRC_ROWS_A, SRC_ROWS_B, INS_CNT_A, UPD_CNT_A, INS_CNT_B, UPD_CNT_B, RESULT, ERR_MSG
  FROM (SELECT * FROM BPM_LEAVE_CFG_SYNC_LOG ORDER BY SYNC_TIME DESC)
 WHERE ROWNUM = 1;
-- 判据：RESULT='OK'，SRC_ROWS_A/B 与 .TBL 行数一致

-- ③ 正式表行数
SELECT (SELECT COUNT(*) FROM BPM_LEAVE_TYPE_MAP) AS A_CNT,
       (SELECT COUNT(*) FROM BPM_PAYCODE_CFG)    AS B_CNT
  FROM DUAL;

-- ④ 列错位自查：抽 3 行看关键列是否落在正确字段（TBL 中 PAYRULE 在第 2 列、WORKDAY 在第 3 列；ENABLED/EFFECTIVE_DATE 在第 12/13 列）
SELECT BPM_LEAVE_NAME, KRONOS_LEAVE_CODE FROM BPM_LEAVE_TYPE_MAP WHERE ROWNUM <= 3;
SELECT KRONOS_LEAVE_CODE, WORKDAY_PAYCODE, RESTDAY_PAYCODE, HOLIDAY_PAYCODE,
       PAYRULE, ENABLED, TO_CHAR(EFFECTIVE_DATE,'YYYY-MM-DD') AS EFFECTIVE_DATE,
       UNIT, MAX_HOURS, REMARK
  FROM BPM_PAYCODE_CFG WHERE ROWNUM <= 3;
```

判定：
- [ ] STG_A = STG_B = .TBL 数据行数（样例 21/21）
- [ ] `BPM_LEAVE_CFG_SYNC_LOG` 最新 `RESULT='OK'`
- [ ] `WORKDAY_PAYCODE` 是中文付码而不是数字/日期（列错位的典型症状）
- [ ] `UNIT` 是 0.5/4/8，不是 `HOUR`/`DAY`
- [ ] 表B 定位：第 2 列 `PAYRULE` 落入 `PAYRULE` 列、第 3 列 `WORKDAY_PAYCODE` 为中文付码、第 12 列 `ENABLED`=Y、第 13 列 `EFFECTIVE_DATE` 合法或空

---

## 7. 客户日常维护

改 WFC 表格单元格 → 保存 → 跑一次 IF1（或单独跑 C01/C02 + 同步 Step）→ 查 §6 的 SQL 确认生效。
新增假种：表A 加一行（2 列），表B 若已有同逻辑名则不用动；新逻辑名则表B 同时加一行（14 列）。
停用某假种：表B 对应 `KRONOS_LEAVE_CODE` 那一行的 `ENABLED` 改 `N`（按逻辑映射名整条停；共用同映射名的 BPM 假种一起停）。
