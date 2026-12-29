# 03-03 ID 侧：26 步 / 6 个 KNI Process

> 依据：70 号（KNI 拆 6 接口，2026-11-25 定案）。**拆 Process 不改任何 PL/SQL、不改任何 Link 的 Source。**
> 结构：3 个 Connect 步 + 18 个 DB 步 + 5 个 XML 步 = **26 步**，分进 6 个 Process。
> 已定案采用 03-02 §4 **方案①**：IF1 在 C02 后固定加 1 个配置同步 DB 步 `VIVO_Leave_C03_CfgSync`（C01/C02 的 `:load` 均 Disabled），IF1 为 **6 步**、总计 **27 步**。

---

## 1. 六个 Process（顺序锁死，不可乱）

| 接口 | Process 名 | 步数 | 职责 | 完成锚点 |
|---|---|---|---|---|
| IF1 | `VIVO_Leave_IF1_Sync` | 6（含 C03 同步） | 配置装载 + BPM 拉数 + 建批 + 标准化落地 | `STAGE_CODE='S03'` |
| IF2 | `VIVO_Leave_IF2_Parse` | 2 | 增量抽取 + 按天拆分算时段/付码 | `S05` |
| IF3 | `VIVO_Leave_IF3_CancelWrite` | 10 | 全删路由 + M3 删付码 + 清空 + M4 插回原班 | `S11` |
| IF4 | `VIVO_Leave_IF4_Write` | 4 步（3 启用，S13 禁用） | M5 领取采基线 + 写付码 + 核对派生 | `S15` |
| IF5 | `VIVO_Leave_IF5_Shift` | 4 | 领 M6 + 算参数 + 删/隐藏班次 + 核对 | `S19` |
| IF6 | `VIVO_Leave_IF6_Compensate` | 2 | M7 补偿核对 + 批次收口 | `BATCH_STATUS='DONE'` |

**接力靠数据库里唯一一个 RUNNING 批**：IF1 的 S02 建批，IF6 的 S21 收口，中间接口不动批次状态。
6 个 Process 之间没有参数传递。

---

## 2. 26 步清单 + Step 实际配置

### IF1 `VIVO_Leave_IF1_Sync`

| 序 | Step 名 | 类型 | 配置要点 |
|---|---|---|---|
| 1 | `VIVO_Leave_C01_LeaveTypeMap` | Connect | 见 03-02 §3.1 |
| 2 | `VIVO_Leave_C02_PaycodeCfg` | Connect | 见 03-02 §3.2 |
| 3 | `VIVO_Leave_C03_CfgSync` | DB | `SELECT pkg_leave_cfg_sync.f_sync_from_tbl('Y') AS R FROM DUAL`（按当前 TBL 对齐，停用 TBL 缺失的旧键；C01/C02 `:load` 均 Disabled） |
| 4 | `VIVO_Leave_S01_LoadBPMToSTG` | Connect | 从 BPM 库拉数（**前置要求：WFC 必须预建同名 SQL 数据源 `BPM DB PRO`**）；会先 truncate `BPM_LEAVE_STG`。手工导入场景可 Disabled |
| 5 | `VIVO_Leave_S02_CreateBatch` | DB | `SELECT pkg_leave_batch.f_run('S02') AS R FROM DUAL` |
| 6 | `VIVO_Leave_S03_StageToRaw` | DB | `SELECT pkg_leave_batch.f_run('S03') AS R FROM DUAL` |

### IF2 `VIVO_Leave_IF2_Parse`

| 序 | Step 名 | 类型 | Source |
|---|---|---|---|
| 1 | `VIVO_Leave_S04_Extract` | DB | `SELECT pkg_leave_batch.f_run('S04') AS R FROM DUAL` |
| 2 | `VIVO_Leave_S05_ParseDetail` | DB | `SELECT pkg_leave_batch.f_run('S05') AS R FROM DUAL` |

### IF3 `VIVO_Leave_IF3_CancelWrite`（10 步，含 3 个 XML）

| 序 | Step 名 | 类型 | Source / 备注 |
|---|---|---|---|
| 1 | `VIVO_Leave_S06X_FullDeleteRoute` | DB | `f_run('S06X')`（单日单假全删路由，65 号） |
| 2 | `VIVO_Leave_S06_ClaimCancel` | DB | `f_run('S06')` |
| 3 | `VIVO_Leave_S07_M3_DeletePayCode` | XML | Source 见 `重构脚本/51_八Link_Source最新SQL汇总.sql` [2/8]（7 列） |
| 4 | `VIVO_Leave_S08_AfterDelete` | DB | `f_run('S08')` |
| 5 | `VIVO_Leave_S09_ClaimRestore` | DB | `f_run('S09')` 🔴 不能漏，漏了普通取消单的原班插不回去 |
| 6 | `VIVO_Leave_S09B_ClearCutClaim` | DB | `f_run('S09B')`（50 号） |
| 7 | `VIVO_Leave_S09C_M4_ClearCutDay` | XML | Source 见 `51` [3/8]（4 列，Action=Delete）🔴 破坏性最大 |
| 8 | `VIVO_Leave_S09D_ClearCutVerify` | DB | `f_run('S09D')` |
| 9 | `VIVO_Leave_S10_M4_RestoreShift` | XML | Source 见 `51` [4/8]（5 列） |
| 10 | `VIVO_Leave_S11_AfterRestore` | DB | `f_run('S11')` |

### IF4 `VIVO_Leave_IF4_Write`

| 序 | Step 名 | 类型 | Source / 备注 |
|---|---|---|---|
| 1 | `VIVO_Leave_S12_ClaimM5` | DB | `f_run('S12')` 🔴 必跑（采基线 + 写前校验） |
| — | `VIVO_Leave_S13_Disabled_DirectWrite` | DB | ⛔ **不建 / 恒 Disabled**；启用会把 PROCESSING 打 RETRY → M5 空发 |
| 2 | `VIVO_Leave_S14_M5_WritePayCode` | XML | Source 见 `51` [5/8]（7 列，`:LeaveHours` 第 6 列，`:CommentText` 第 7 列） |
| 3 | `VIVO_Leave_S15_AfterWrite` | DB | `f_run('S15')` |

### IF5 `VIVO_Leave_IF5_Shift`

| 序 | Step 名 | 类型 | Source / 备注 |
|---|---|---|---|
| 1 | `VIVO_Leave_S16_ClaimM6` | DB | `f_run('S16')` 🔴 必跑 |
| 2 | `VIVO_Leave_S17_PrepCut` | DB | `f_run('S17')`（只算不发，必须 Enabled） |
| 3 | `VIVO_Leave_S18_M6_HideShift` | XML | Source 见 `51` [7/8]（7 列，阶段B 隐藏段） |
| 4 | `VIVO_Leave_S19_AfterCut` | DB | `f_run('S19')` |

S18 在 Interface Designer 的 `1st Day Add Hide Pay Code` 下核对以下两项。以 `Schedule.ScheduleItems.SchedulePayCodeEdit` 为起点。

| 字段 | 取值 |
|---|---|
| `Comments.Comment.CommentText` | 目标环境已启用且适用的预定义注释，如 `排班注释` |
| `Comments.Comment.Notes.Note.Text` | `:CommentText`，取 Source 第 6 列 `COMMENT_TEXT`，值为 `BATCH_ID/DETAIL_ID` |

S17 将同批、同一员工同一天合并后起点和时长相同的隐藏段交给一条主明细。主明细保留 `HIDE:`，其余明细写入 `LINK:主明细号:HIDE:起点:时长`，等待 S19 同步主明细结果。S18 只取 `HIDE:%`，不要扩展到 `LINK:%`。

S17、S19、S20 共用 `pkg_shift_cut_v2.f_check_hide`。跨批重试只接受同一主明细在 M7 的 REQUEUE 日志记录的原批次标记。同段付码缺少归属、存在多条或只有汇总数据时转人工。S20 跳过人工明细。

部署前检查 Preview Output 和实际 XML。S19 通过 `SHIFTASSIGNID` 找到 `SHFTASGNCOMNTMM`，再按 `COMNTNOTEID` 核对 `COMNTNOTEDTL` 中未删除的备注。仅当员工、付码、起始分钟、时长（容差 60 秒）和标记匹配唯一一条有效排班付码时通过。若写入已成功但核验失败，先核对原批次备注，避免重发 S18。

> `VIVO_Leave_S23_M6UnhideShift`（露出段恢复）**不建、不放进 Process**（48 号 P2 未上线，DB 无派生，恒 0 行）。

### IF6 `VIVO_Leave_IF6_Compensate`

| 序 | Step 名 | 类型 | Source |
|---|---|---|---|
| 1 | `VIVO_Leave_S20_Compensate` | DB | `f_run('S20')` |
| 2 | `VIVO_Leave_S21_CloseBatch` | DB | `f_run('S21')` |

---

## 3. DB Step 的建法与注意

1. ID → **Links** → 新建 DB Link，Source 一行：`SELECT pkg_leave_batch.f_run('Sxx') AS R FROM DUAL`。
2. `LinkRunOptions` 的 SourcePath / OutputPath 都选 `[Default Database Connection]`。
3. 🔴 **不要从 `UpdateLeaveShift` / `TravelDeleteShift` 复制建 Link**——会继承 `:stop`
   （`BEGIN PRC_VIVO_DELAY_1M; END;`，延时 1 分钟），新流程不需要节流。
4. 🔴 试“DB Step 通道是否支持 SELECT”只能用
   `SELECT pkg_leave_batch.f_run('S99') AS R FROM DUAL`（返回 `SKIP:unknown-step`，零写库）；
   **绝不能用 S02 试**，会真建一个 RUNNING 批，导致首轮 `SKIP:running-exists`。

---

## 4. XML Step 的四个关键变量（Preview 0 行验不出来）

| 变量 | 正确值 | 配错的后果 |
|---|---|---|
| `:ShiftDate` | Format = `yyyy-MM-dd` | M3 删除定位/写卡日期错 |
| `:LeaveHours` | S14 = 第 6 列；S07 = 第 7 列；均启用 `AmountInTime` 节点 | 服务端 `WFP-00987 AMOUNTINTIME required` 拒收 |
| `:StatusUpdate` / `:LogInsert` | **Disabled** | 多余回写，干扰状态 |
| `:stop` / `stop1` | 删除或 Disabled | 每步白等 1 分钟 |

> `Preview Output` 0 行时**不生成 XML 节点、不格式化日期**，所以 0 行“不报错”不代表配对了。
> 必须人工静态看 `Functions & Variables` 和 `Records/Tables → Field Definitions`。

---

## 5. 现网老 Process 的处置（🔴 关键）

1. 现有 `VIVO_BPMLeaveSync`（24 步）→ 改名 `VIVO_Leave_OLD_FullChain`，设 **Disabled / 不挂调度**，**不要删**。
2. 理由：新老 Process 引用同一批 RUNNING 批。并存会出现两处 S02 抢建批、两处 S21 抢收口 → 串批。
3. **⚠ 若现网老接口为请假+出差合跑的 `VIVO_BPMLeaveTravelImport`（50 步）**：切流前先确认出差同步是否仍在该 Process 中——若是，**仅禁用请假相关 Step**，不要把整条 Process 直接 Disabled 以免误断出差同步。
4. **S01 五天窗口核验（🔴 已实证）**：BPM 源库实查确认 `syncbpmflag` **无 `=1` 数据**，旧接口成功处理后不会回写该标记。本次保持 S01 现有 SQL，即 `syncbpmflag = 0` 且 `SyncCreateDate > trunc(sysdate - 5)`。五天内的候选行可能重复读取，由 `sp_stage_to_raw` 按 `DOC_NO/DOC_VERSION` 幂等拦截重复落地；五天前的候选行不会自动读取，需按总纲阶段 6.5 核查并在必要时补数。不要按 `syncbpmflag` 判断处理完成状态。
5. 回滚时反向操作即可（新 6 个 Disabled，老的恢复 Enabled）。

---

## 6. Process 三项硬要求（漏一条就静默故障）

| # | 要求 | 说明 |
|---|---|---|
| 1 | **不允许并发实例** | 6 个 Process 全部勾选；同一时刻只能有一个在跑（都操作同一个 RUNNING 批） |
| 2 | **首轮不挂 Schedule** | 全手工按 IF1→IF6 逐个 Run，全程盯守 |
| 3 | **到点跳过，不排队** | 跑通后挂日频时，若上一轮未结束，本轮跳过而不是排队 |

---

## 7. 验收

### 7.1 结构核对（界面）

- [ ] 6 个 Process 的 Step 数：IF1=6 / IF2=2 / IF3=10 / IF4=4（3 启用、S13 禁用）/ IF5=4 / IF6=2。
- [ ] IF3 顺序为 `S06X → S06 → S07 → S08 → S09 → S09B → S09C → S09D → S10 → S11`，10 步全 Enabled。
- [ ] 全局只有一个 S02（IF1）、一个 S21（IF6）。
- [ ] S13 不在任何 Process 里，或恒 Disabled。
- [ ] 老 Process 已改名 `VIVO_Leave_OLD_FullChain` 且 Disabled。

### 7.2 链路自查（只读 SQL，跑批前后都能刷）

```sql
-- 当前接力点
SELECT b.BATCH_ID, b.BATCH_STATUS, b.STAGE_CODE, b.DETAIL_CNT,
       ROUND((SYSDATE - b.CREATED_TIME) * 1440) AS 运行分钟,
       (SELECT COUNT(*) FROM LEAVE_DAILY_DETAIL d
         WHERE d.BATCH_ID = b.BATCH_ID AND d.EXCEPTION_FLAG = 'N' AND d.STATUS = 'PENDING') AS 待领,
       (SELECT COUNT(*) FROM LEAVE_DAILY_DETAIL d
         WHERE d.BATCH_ID = b.BATCH_ID AND d.STATUS = 'PROCESSING') AS 处理中
  FROM LEAVE_BATCH b
 WHERE b.BATCH_STATUS = 'RUNNING'
 ORDER BY b.CREATED_TIME DESC;
```

判据：无行 = 还没建批或已收口；有行 = 看 `STAGE_CODE` 落在哪个接口范围。

### 7.3 三个“看起来成功其实是空转”的坑

| 现象 | 真相 |
|---|---|
| KNI 每步都是 Success，但没有数据 | 批次不存在 → 所有 `f_run` 返回 `SKIP:no-batch`，KNI 显示成功 |
| IF1 的 S02 返回 `SKIP:running-exists` | 有残留 RUNNING 批，本轮全跳过；KNI 不会自动跳过后续 Step |
| XML 步失败但批次还是 RUNNING | `f_run` 管不到 XML 步；后续 Process 会继续在残缺状态上跑 → 必须人工停 |
