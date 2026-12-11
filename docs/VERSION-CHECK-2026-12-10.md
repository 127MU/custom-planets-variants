# 版本核对：8.0.0「湮灭之翼」静态目录（2026-12-10）

> 目标仓库：`custom-planets-variants`，基线 commit `cf5a828`（`main`）。
> 本文区分**数据版本**（游戏 build）与**资料更新日期**，不把旧快照写成新版本。

## 1. 结论摘要

| 项目 | 结论 |
|---|---|
| 官方版本 | `Wings of Annihilation` **8.0.0**，2026-12-08 发布 |
| 后续补丁 | 截至 2026-12-10 18:00（香港）**未发现** 8.0.0 之后的官方补丁/热修公告 |
| 可核对的静态 build | **26926980**（公开数据仓库 2026-12-10 验证） |
| 行星 | 无新增行：`planet_data` 438 → 438；现有 273 个战图行星全部包含 8.0.0 提到的战场 |
| 天气 | 无新增行：`weather_settings` 190 → 190；官方 8.0.0 未公布新天气 |
| 效果（GWE） | 现有 315 条保持 2026-11-02 快照；**没有 8.0.0 同版本 GWE 快照**，未逐条确认新增/变更 |
| 装备/配件 | 无新增已上线条目；Dune 联动内容为预埋未发售（2026-12-15） |
| 战备 | 已上线 145 条；8.0.0 **没有新增已上线战备**；新增的是任务/内部行与 2 条未发售联动战备 |

## 2. 官方来源与版本

- 8.0.0 公告（Steam 新闻 gid `1851095567590636`）：
  <https://store.steampowered.com/news/app/553850/view/708915602349098093>
  - 发布时间：2026-12-08 10:00 UTC（18:00 香港）
  - 明确内容：新自动机敌人、巨型城市重做、Combat Belt、7 个终端小游戏、气体不再减速、平衡修正。
  - 未列出任何新增玩家武器或新增玩家战备。
- Dune 联动军债（Steam 新闻 gid `1851095567591192`）：
  <https://store.steampowered.com/news/app/553850/view/708916237065783406>
  - 发布：2026-12-08；军债上线：**2026-12-15**
  - 点名：`CE-96 Lasgun`、`BOM-30 Stone Burner`、`DI-2 Shield Piercer`、`CQC-63 Crysknife`，以及 `Personal Shield` 被动。
- Helldrivers Essential Warbond（2026-12-01 已上线）：
  <https://store.steampowered.com/news/app/553850/view/1850460853003629>
- 新闻列表核对（官方 API，2026-12-10 抓取）：8.0.0 之后最新社区公告仍是 2026-12-08 的 8.0.0 与联动公告，没有 8.0.1/热修条目。

## 3. 公开静态数据来源

- 仓库：<https://github.com/deepseekv41flash/hd2-datamined>
- 固定 commit：`bac063c8fc907eaaa83b28a1cc207d9a473809d7`（2026-12-10）
- 使用文档：
  - `BUILDS.md`：当前验证 build `26926980`（8.0.0）
  - `docs/builds/BUILD-26926980-DIFF.md`：26568081 → 26926980 逐表差异
  - `docs/tables/NEW-ITEMS-26926980.md`：CE-96 / DI-2 / BE-3 / BOM-30 / Personal Shield 的静态定位
  - `refs/stratagem-display-names.json`：153 行 / 145 个已知显示名（build 26088801）
  - `refs/table-geometry.json`：25988413 的逐表行数基线
  - `docs/tables/TABLE-GEOMETRY-26926980.md`：26926980 的逐表行数

> 该仓库是公开的离线静态研究数据，不是官方 ID 发布；其中 `26926980` 的行数/位置可核对，但**没有完整 26926980 战备行内容 dump**。因此显示名与中文核对使用 `26088801` 快照，存在性用 8.0.0 公告与 26926980 行数交叉判断。

## 4. 表级差异（25988413 → 26926980）

| 表 | 旧行数 | 新行数 | 结论 |
|---|---:|---:|---|
| `planet_data` | 438 | 438 | 无新增行星行；字段/值有变化 |
| `weather_settings` | 190 | 190 | 无新增天气行 |
| `environment_settings` | 17 | 17 | 无新增环境行 |
| `planet_types_settings` | 88 | 88 | 无新增类型 |
| `stratagem_settings` | 153 | 167 | +14 行，主要是任务/内部/预埋行 |
| `weapon_customization_settings` | 252 | 254 | +2 行，预埋内容，未作为已上线武器发布 |

`BUILD-26926980-DIFF.md` 另记录：`beam_settings` 30 → 32、`projectile_settings` 355 → 373、`damage_settings` id 重排；这些是数值/结构变化，不属于本项目展示目录的 ID/名称增删，未写入目录。

## 5. 目录变化明细

### 5.1 行星（0 新增）

- 本地 `assets/war_catalog.json`：273 个行星，未改动。
- 8.0.0 战场与目标均在现有目录：
  - `VERNEN WELLS` → 本地 id 112（佛农井）
  - `BEKVAM III` → 本地 id 110（贝克温III）
  - `MARFARK` → 本地 id 198（玛尔法克）
  - `EMERIA` → 本地 id 42（埃梅里亚）
  - `New Aspiration` 是 Emeria 的巨型城市，不是独立行星。
- `planet_data` 438 行在 8.0.0 未增行；没有可靠证据支持新增行星，故不添加、不删除。

### 5.2 天气（0 新增）

- `weather_settings` 190 行在两个 build 相同；官方 8.0.0 公告没有新的天气类型。
- 未改现有天气预设；没有同版本新名称可补。

### 5.3 效果 / GWE（未覆盖）

- 本地 315 条效果来自 `hd2-network-proxy GWE-EFFECTS-FULL-26088801`，抓取日期 2026-11-02，属于 8.0.0 前快照。
- `hd2-network-proxy` 仓库最后提交 2026-12-02，没有 8.0.0 之后的 GWE 快照。
- 因此本轮**没有**把 8.0.0 的在线效果 ID 增量写入目录；也没有删除任何旧条目。
- 未覆盖项：8.0.0 新增/改名的 GWE 效果 ID 与官方中文名，需要等公开 live 快照或官方公告给出可核对 ID。

### 5.4 装备 / 配件（0 条新增已上线）

- 本地军械库：160 件武器、322 个配件，构建号 `weaponBuild=26088801`、`attachmentBuild=26251122`。
- 8.0.0 未发布新武器；`BUILD-26926980-DIFF.md` 明确“官方没有任何新增武器条款”，表内 4 把新武器是预埋、未放出。
- 2026-12-15 Dune 军债的已公布名称与公开静态 ID 不入库，避免被解锁链路当作可用条目。

已公布但未上线的装备（2026-12-15；均不写入 `weapons`/`attachments`）：

| 名称 | 类型 | 公开静态 ID | 状态 |
|---|---|---|---|
| `CE-96 Lasgun` | 主武器 | `2750498425` | `datamined`（build 26926980，非官方发布） |
| `BE-3 Hive` | 投掷物 | `1892237916` | `datamined`（build 26926980） |
| `CQC-63 Crysknife` | 近战/副武器 | 未找到 | `unmapped` |
| `Personal Shield` | 护甲被动（perk 43） | 无物品 ID | `passive-only` |

### 5.5 战备（145 条已上线）

新增只读参考数据 `ui/assets/armory_catalog.json` → `stratagemReference`：

| 统计 | 数量 |
|---|---:|
| 已上线（live） | 145 |
| 中文名经本地字符串表核对一致 | 133 |
| 中文名未核对（有中文但缺 locid 对照） | 11 |
| 中文名缺失 | 1（K-9） |
| 型号代码未确认 | 35 |
| 重名歧义匹配 | 16 行（8 组） |

- 已上线 145 条与旧 `stratagems` 目录逐条同 ID、同英文名、同中文名；新增字段仅用于展示：`category`、`code`、`zhStatus`、`equipChannel`、`internalName`、`nameLocId`。
- 分类来自 `stratagem-display-names.json` 的内部名前缀（`BACKPACK.`、`EAGLE.`、`ORBITAL.`、`TEAM WEAPONS.`、`MISSIONS.` 等），重名条目已在 `candidates` 中保留歧义。
- 中文核对方法：用内部名的 `name_id`（locid）查本地 `war_catalog.json` 的 `strings` 快照（2026-11-02）。133 条逐字一致；11 条 locid 不在快照中，标 `zhStatus=unverified`；K-9 无中文，标 `missing`。**没有**把社区译名冒充官方译名。
- 官方装备渠道：107 条标 `equipChannel=ship`（游戏内 Ship Management → Stratagems）；任务目标类标 `mission`；活动奖励类标 `event`。

## 6. 军械库解锁

- 库存条目按“已拥有”行写入（`isDiscovered=true`）。已有但未发现的条目会就地改写，而不是只追加新 ID，否则游戏返回的整份库存会让写入变成空操作。
- 代理在库存响应上应用四类开关：`unlockAllWeapons`、`unlockAllStratagems`、`previewCategories`、`unlockEverything`；`unlockEverything` 覆盖物品目录的全部类别、全部武器和全部配件。
- 战备解锁使用 `stratagemLicenses` 加 `stratagemReference.live` 的已上线 ID，物品目录里没有对应许可行的条目同样写入。
- 未上线条目仍不写入 `stratagemLicenses`、`progressionItemIds`、`weapons`、`attachments`。
- 代理状态里记录物品目录的类别数与战备许可数，用于确认捕获与写入是否发生。

## 6.1 星球效果目录

- `assets/effect_overrides.json` 为冻结快照之外的词条提供名称覆盖（例如 1435 `机器人网络中队`、1117–1122 六个敌人变种词条）。
- 效果列表页的“更新效果目录”按钮会重新读取代理捕获的 `war-proxy/catalog.json`，按 ID、`effectType`、`nameHash` 与本地快照合并，并提示新增条数。

## 7. 复核命令

```powershell
# 数据一致性（离线）
python -m unittest discover -s tests -p "test_stratagem_catalog.py" -v
python -m unittest discover -s tests -p "test_catalog.py"
python -m unittest discover -s tests -p "test_translations.py"

# Rust 单元测试（在 backend 可构建的环境）
cargo test --lib

# Dart 语法解析
dart format --output=none ui/lib/main.dart
```

界面测试 `ui/test/widget_test.dart` 覆盖军械库选择与主题切换；本机沙箱对工作区设置了禁止删除/重命名的 ACL，`flutter test` 需要可写临时目录，故在打包环境中单独执行。Dart 源文件已通过 `dart format --output=none` 语法解析。

## 8. 本轮实际检查输出

- Rust 隔离构建（复制源码到可写临时目录，去掉仅打包用的可选依赖）：
  - `cargo test --lib` → `8 passed; 0 failed`
  - `cargo check --bin cpv-core` → `Finished dev profile`（仅一个既有 dead-code warning）
- Python 离线检查：
  - `test_stratagem_catalog.py` → `Ran 5 tests ... OK`
  - `test_catalog.py` → `Ran 1 test ... OK`
  - `test_translations.py` → `Ran 1 test ... OK`
- Dart 纯模型持久化检查（不依赖 Flutter 运行时）：
  - Dart 语法解析：
  - `dart format --output=none ui/lib/main.dart` → exit 0
  - 未执行：`flutter test`（原因见上）；未启动游戏、未启动代理、未访问账户、未抓取/改写线上请求。

