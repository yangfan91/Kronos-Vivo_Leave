# 03-01 生产服务器文件夹 + WFC 映射文件夹

> 这一项**不在数据库脚本里，也不在 ID Link 里**，属 WFC 服务端配置，最容易在上线当天漏掉。
> 单独立此卡，与 01_建表 / 02_建过程 并列，上线核对清单必须打勾。

---

## 1. 要建什么

| 项 | 值 | 说明 |
|---|---|---|
| 服务器目录 | `D:\Data\personimport\BPM_Leave_Input` | 按生产 WFC 服务器实际盘符/共享名调整 |
| 共享名 | `personimport`（沿用现网） | 该共享已存在，不要新建共享 |
| WFC 映射文件夹名 | `BPM_Leave_Input` | **名称固定，不要改** |
| WFC 路径值（UNC） | `\\<生产WFC服务器>\personimport\BPM_Leave_Input` | 例：`\\172.16.x.x\personimport\BPM_Leave_Input` |
| WFC 账号权限 | 读 + 写 + 修改 | 只读会“配置能存、运行时路径不可达” |

> ⚠ `BPM_Leave_Input` 必须与同级已有目录 `Leave_Input` / `ManHour_Input` / `OT_Input` /
> `person_input` / `Schedule_Input` / `wfcINPUT` / `wfcOUTPUT` **平级**，不要建成它们的子目录。

---

## 2. 服务器端操作（先做，5 分钟）

1. 用管理员账号登录生产 WFC 应用服务器。
2. 打开 `D:\Data\personimport\`，新建文件夹 `BPM_Leave_Input`。
3. 右键 → 属性 → 安全：确认 WFC 运行账号（或 `Everyone`/`Users` 按现场既有策略）有
   **读取和执行 / 写入 / 修改** 权限；不要只给“读取”。
4. 从另一台机器访问 `\\<服务器>\personimport\BPM_Leave_Input`，能进入且能新建/删除一个临时文件，即为通。
5. 删除该临时文件。

---

## 3. WFC 配置端操作（后做，3 分钟）

1. 登录 WFC → **Setup（设置）** → **数据集成** → **映射文件夹**（"导入"分组下）。
2. 点 **新建**。
3. `映射的文件夹名称`：`BPM_Leave_Input`
4. `路径`：`\\<生产WFC服务器>\personimport\BPM_Leave_Input`
5. 保存。若该版本有 **测试** 按钮，点一次验证路径可达。
6. 不要修改列表里已有的其他映射文件夹。

---

## 4. 验收判据（三条全过）

- [ ] 映射文件夹列表出现 `BPM_Leave_Input` 一行，路径与第 1 节表格一致。
- [ ] 服务器 `D:\Data\personimport\BPM_Leave_Input` 存在，且 WFC 账号能写入。
- [ ] 打开该行编辑器，名称与路径两项与列表一致；保存无报错。

---

## 5. 用途与边界（如实说明，不要臆测）

- 该目录按命名与同级目录推断，属 **BPM 请假数据交换的落地目录**（BPM 侧推送/交换文件的落点）。
- 截至本文整理时，**未做代码级核对**确认它被哪个 KNI / XML API Step 直接引用；
  上线前请 BPM 接口负责人确认一次“生产环境 BPM 推送到哪个目录”。
- 如果 BPM 侧确认生产仍走 **数据库直连**（S01 `LoadBPMToSTG` 从 BPM 库取数），
  该文件夹仍是现场既有约定的落地目录，**照建不影响链路**；不建则与测试环境不一致，后续切换推送方式会缺目录。
- 配置表 `.TBL` **不需要**放这个目录：它是在 WFC 界面里建的“表格”（见 `03-02`）。
- **手工批量导入**（`63_请假单批量导入模板.xlsx`）当前通道是：
  模板填写 → 导入 `LEAVE_IMPORT_STG`（短信/脚本/工具均可）→ `pkg_leave_parse.sp_import_raw_batch` → `LEAVE_RAW_RECORD`。
  这条通道**不经过映射文件夹**。若客户后续要求“把填好的模板文件丢到某个共享目录、由 Kronos 自动读取”，
  才需要再建一个映射文件夹（建议命名 `BPM_Leave_Manual`），并单独配一个 Connect Link；首轮不做。

---

## 6. 回滚

删除 WFC 映射文件夹配置行即可；服务器目录可保留（无副作用）。
不要删除同级其他映射文件夹。
