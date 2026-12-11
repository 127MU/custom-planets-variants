# 术语与英文对照

界面英文沿用游戏内官方英文；物品名以公开静态目录 `ui/assets/armory_catalog.json` 为准，
并与《绝地潜兵2资源ID.xlsx》参考表逐条核对。

## 核心术语

| 中文 | 英文 | 说明 |
|---|---|---|
| 军械库 | Armory | 侧栏页面 |
| 战备 | Stratagem | 参考表“战略配备信标球 → Stratagem Ball”确认 |
| 战备许可 | Stratagem permit | 物品目录 category 11 |
| 解锁 | Unlock | 写入已拥有行 |
| 主武器 / 副武器 / 投掷物 | Primary / Secondary weapon / Throwable | 装备类型 |
| 支援武器 | Support weapon | 通过战备使用 |
| 配件 | Attachment | 武器配件 |
| 强化增益 | Booster | — |
| 军债 | Warbond | 与文档用词一致 |
| 奖章 | Medal | — |
| 护甲 / 头盔 / 披风 | Armor / Helmet / Cape | — |
| 载具涂装 | Vehicle pattern | — |
| 动作 / 胜利姿势 | Emote / Victory pose | — |
| 横幅 / 称号 | Banner / Title | 实验性 |
| 舰船管理 → 战备 | Ship Management → Stratagems | 游戏内装备入口 |
| 物品目录 / 库存 | Item catalog / Inventory | 对应 `/api/Progression/items`、`/api/Progression/inventory` |

## 核对结果

- 用参考表的中英对照（哈希表-整合 1317 组、交互式ID表 8.0.0）与目录中 627 条装备名比对：
  622 条完全一致。
- 5 条差异均为参考表缩写或笔误，目录保留游戏内正式写法：
  - `SG-88 Break-Action Shotgun`（参考表少了型号前缀）
  - `Eagle Gas Airstrike` / `Eagle Strafing Run`（参考表写作 `Eagle Gas Strike` / `Eagle Strafe Run`）
  - `Orbital Precision Strike`（参考表为 `Orbital Presicion Strike`）
  - `Orbital Railcannon Strike`（参考表为 `Orbital Railcannon`）
- 参考表中的新条目英文名逐条采用：`CE-96 Lasgun`、`CQC-63 Crysknife` 等。
