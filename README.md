# Bridge1024

多签跨链桥系统，支持 EVM 链（Ethereum / Arbitrum / Base 等）与 SVM 链（1024chain / Solana）之间的 USDC 双向跨链转移。

## 架构概览

```
┌────────────────┐    Staked event    ┌──────────────────────┐  confirm_event tx  ┌────────────────┐
│ EVM Contract   │ ─────────────────► │                      │ ─────────────────► │ SVM Program    │
│ Bridge1024.sol │                    │    Relayer (Rust)    │                    │ bridge1024     │
│                │ ◄───────────────── │                      │ ◄───────────────── │ (Anchor)       │
└────────────────┘  confirm_event tx  │  per-chain poller    │    Staked event    └────────────────┘
                                      │  per-chain submitter │
                                      └──────────────────────┘
```

**核心机制**：质押-解锁（Stake-Unlock），非铸币-销毁。用户在源链 Stake USDC → Relayer 多签确认 → 目标链自动 Unlock 等额 USDC。

**多签验证**：2/3 以上白名单 Relayer 签名通过后自动解锁（最多 18 个 Relayer）。

**密码学**：各链使用原生算法 — SVM 端 Ed25519 + Borsh，EVM 端 ECDSA (secp256k1) + EIP-191。Relayer 负责两种格式间的转换。

## 支持的网络

| 环境 | 1024chain | EVM 链 | Solana |
|------|-----------|--------|--------|
| mainnet | 91024 | Ethereum | - |
| stablenet | 91026 | ETH Sepolia, Base Sepolia | Solana (devnet) |
| testnet | 91025 | ETH Sepolia | Solana (devnet) |

部署地址见 `deploy/config/<env>/addresses.json`，Relayer 公钥见 `deploy/config/<env>/relayers.json`。

## 项目结构

```
1024-bridge/
├── contracts/
│   ├── evm/                        # EVM 智能合约 (Solidity, Foundry)
│   │   ├── src/Bridge1024.sol      #   核心合约：stake / unlock / 角色 / 速率限制
│   │   └── test/Bridge1024.t.sol   #   Foundry 测试
│   └── svm/                        # SVM 智能合约 (Anchor, Rust)
│       └── programs/bridge1024/    #   核心程序：多 Peer、PDA 金库、时间锁
├── relayer/                        # 统一 Relayer 服务 (Rust)
│   ├── src/
│   │   ├── main.rs                 #   入口：从链上发现配置，spawn per-chain tasks
│   │   ├── evm/{poller,submitter}  #   EVM 链：轮询事件 + 提交确认
│   │   ├── svm/{poller,submitter,sig_queue}  # SVM 链：签名枚举 + 事件提取 + 提交
│   │   ├── pending_events.rs       #   文件系统事件队列（原子写入 + 状态机）
│   │   ├── checkpoint.rs           #   进度持久化
│   │   ├── discovery.rs            #   从 1024 链上自动发现所有 Peer 配置
│   │   └── chain_registry.rs       #   链参数注册表（confirmations、stale_tx 等）
│   ├── Dockerfile                  #   Docker 镜像
│   └── docs/                       #   Relayer 架构文档、审计日志格式
├── deploy/
│   ├── evm/                        # EVM 部署 / 配置 / 运维脚本 (bash + cast)
│   ├── svm/                        # SVM 部署 / 配置 / 运维脚本 (TypeScript)
│   ├── config/{mainnet,stablenet,testnet}/  # 各环境合约地址 + Relayer 列表
│   ├── bridge.sh                   # 一键 deploy + init 入口
│   └── common.sh                   # 公共工具函数
├── docs/                           # 设计文档、API 文档、测试计划
└── .github/workflows/ci.yml       # CI：EVM (Foundry) + SVM (Anchor) + Relayer (Cargo)
```

## 智能合约

### EVM — `Bridge1024.sol`

Solidity 0.8.20，基于 OpenZeppelin（Pausable、ReentrancyGuard、SafeERC20）。

**核心功能**：
- `stake(amount, receiverAddress)` — 用户锁定 USDC，扣除手续费，发出 `Staked` 事件
- `confirmEvent(eventData, signatures)` — Relayer 提交确认，达到 2/3 阈值自动 `unlock`

**安全机制**：
- 四角色体系：admin（多签）/ guardian（紧急冻结）/ operator（运维）/ recovery（冷钱包恢复）
- 滑动窗口速率限制（单笔上限 + 时间窗口总额）
- 金库最低储备金检查
- Nonce 递增防重放
- 合约即金库（无需外部 vault 或 approve）

### SVM — `bridge1024` / `bridge1024_hub` (Anchor)

工作区拆为两个独立 Anchor 程序，一一对应不同部署形态：

| Program | 部署目标 | 模型 | 主要差异 |
|---|---|---|---|
| `bridge1024_hub` | 1024 链 | 多 Peer hub | 每条对端链独立的 `PeerConfig` PDA；fee / max_stake / 速率限制按 peer 配置；`stake(...)` 需带 `target_chain_id` + `peer_config` |
| `bridge1024` | Solana / Solana devnet（"叶子" SVM 链） | 单 Peer，EVM 对称 | 唯一 peer + bridge_fee 直接存在 `BridgeState` 上；多了 `stake_gasless` + `configure_gasless_fee` 与 EVM `stakeWithAuthorization` 对齐 |

**共同功能**：
- `stake` / `confirm_event` / `skip_nonce` / `initiate_refund` / `execute_refund`
- `add_relayer` / `remove_relayer` / `rotate_relayer`
- `propose_admin` / `accept_admin` / `set_guardian` / `set_operator` / `set_recovery`
- `activate_timelock` / `schedule_operation` / `cancel_operation` / `withdraw_token`

**`bridge1024_hub` 独有**：`register_peer` / `unregister_peer` / `configure_peer` / `configure_peer_fee` / `configure_peer_rate_limits`

**`bridge1024` 独有**：`stake_gasless` / `configure_bridge_fee` / `configure_gasless_fee`（EVM-symmetric 路径）

**安全机制**：
- 四角色分离（admin / guardian / operator / recovery）
- 时间锁（24h 延迟 + 48h 执行窗口）
- 滑动窗口速率限制（hub：per-chain + 全局双层；leaf：单层，与 EVM 对齐）
- PDA 金库（program-owned token account）
- Token-2022 兼容（`token_interface`）

**部署侧映射**：`deploy/svm/build.sh` 和 `deploy/svm/deploy.sh` 根据 target 自动选择对应程序：1024_* 走 hub；solana / solana_devnet 走 leaf。所有 TS 指令通过 `--program-kind hub|leaf` 选择 IDL 与指令形态。

## Relayer

统一 Rust Relayer（v0.3.0），单一二进制，自动发现并服务所有已注册的桥。

**架构特点**：

- 启动时从 1024 链上读取 `BridgeState` 和所有 `PeerConfig`，构造 `ChainEndpoint` 列表
- 每条链独立 spawn 异步 task：
  - **EVM 链**：poller（轮询事件） + submitter（提交确认），共 2 task
  - **SVM 链**：sig enumerator + event extractor + submitter，共 3 task
- Task 之间**零共享内存**，通过文件系统解耦（`events_dir/`、`sigs/`、`sigs_dead/`）
- Pipelined 处理：广播后立刻处理下一笔，确认走异步轮询
- 重启自动恢复：所有状态持久化在事件文件和 checkpoint 中

**链支持**（内置注册表）：

| 链 | Chain ID | Confirmations | Stale TX Timeout |
|----|----------|--------------|-----------------|
| Ethereum | 1 | 12 | 600s |
| Arbitrum | 42161 | 20 | 60s |
| Base | 8453 | 10 | 120s |
| Solana | 101 | - | - |
| 1024 mainnet | 91024 | - | - |
| 1024 stablenet | 91026 | - | - |

（各链的 Sepolia/testnet/devnet 变体同样支持）

## 快速开始

### 前置条件

**Rust**（>= 1.85）：

```bash
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
```

**EVM 工具链**（Foundry）：

```bash
curl -L https://foundry.paradigm.xyz | bash && foundryup
```

**SVM 工具链**（Anchor + Solana CLI）：

```bash
cargo install --git https://github.com/coral-xyz/anchor avm --locked --force
sh -c "$(curl -sSfL https://release.solana.com/stable/install)"
```

### 编译合约

```bash
# EVM
cd contracts/evm && forge build

# SVM
cd contracts/svm && anchor build
```

### 运行测试

```bash
# EVM 单元测试
cd contracts/evm && forge test

# SVM 测试
cd contracts/svm && anchor test

# Relayer 编译检查
cd relayer && cargo build
```

### 部署

使用 `deploy/` 目录下的脚本，需先配置 `.env` 文件（参考 `deploy/config/<env>/.env.example`）。

```bash
# 交互式选择环境、链和部署 / 配置 / 运维操作
./deploy/bridge.sh
```

`deploy/evm/` 和 `deploy/svm/` 下的 Bash 文件由入口加载，不直接执行。

Base 上部署 Pocket1024Factory：选择 `mainnet → EVM → Base → Deploy Pocket1024Factory`。
桥地址默认读取 `deploy/config/mainnet/addresses.json` 的 `.evm.base.bridge`。
`receiver` 默认读取当前环境地址文件的 `."1024".deposit_receiver`。主网已填入 `Ey5dD4Qzb5E8PM1aEh33CHgbVnvh8PuMVT9vaZwcCk5D` 对应的 bytes32，回车即可使用；该地址于 2026-12-07 经[主网桥健康接口](https://gateway-mainnet.1024ex.com/gateway/v2/bridge/health)的 `relayerAddress` 核实。未配置此字段的环境仍需手动填写。
部署时输入非零 `receiver`（`0x` 加 64 位十六进制的 bytes32）及 `minSweepAmount`（USDC 原始单位，`1000000 = 1 USDC`，范围 `1..18446744073709551615`）。
`receiver` 是目标链业务接收地址，不是桥程序地址或用户 owner；SVM 地址须先将 base58 公钥解码成原始 32 字节再填入。
工厂会自动部署 Pocket 实现，成功后工厂地址写入 `.evm.base.factory`，其它 EVM 链对应 `.evm.<chain>.factory`。

| 菜单操作 | 脚本 | 用途 |
| --- | --- | --- |
| Deploy Pocket1024Factory | `deploy/evm/deploy-factory.sh` | 部署工厂及其 Pocket 实现 |
| Configure Factory receiver / minSweepAmount | `deploy/evm/configure-factory.sh` | 一起更新接收地址和最低金额，默认值从链上读取 |
| Set Factory bridge | `deploy/evm/set-factory-bridge.sh` | 单独切换桥，展示新旧桥及权限来源 |

两个配置操作由工厂**当前桥的 admin**授权，复用现有签名方式和 Safe 交易 JSON 导出流程；导出 JSON 不代表配置已经生效。
切换桥后，admin/operator 立即跟随新桥。工厂配置不受桥的暂停或时间锁限制，切换桥也不会覆盖地址文件中的 `.evm.<chain>.bridge`。

### 运行 Relayer

```bash
cd relayer && cargo run --release
```

或使用 Docker：

```bash
docker build -t bridge1024-relayer ./relayer
docker run -d \
  --env-file relayer/.env \
  bridge1024-relayer
```

Relayer 启动后自动从链上发现配置，无需手动指定桥接对。

## 运维脚本

| 脚本 | 用途 |
|------|------|
| `deploy/evm/info.sh` | 查看 EVM 合约状态 |
| `deploy/svm/info.sh` | 查看 SVM 程序状态 |
| `deploy/evm/stake.sh` | 手动发起 EVM → SVM 跨链 |
| `deploy/svm/stake.sh` | 手动发起 SVM → EVM 跨链 |
| `deploy/evm/withdraw.sh` | EVM 侧提现 |
| `deploy/svm/withdraw.sh` | SVM 侧提现 |
| `deploy/evm/manage-roles.sh` | 管理 EVM 合约角色 |
| `deploy/svm/manage-roles.sh` | 管理 SVM 程序角色 |
| `deploy/evm/configure-rate-limits.sh` | 配置 EVM 速率限制 |
| `deploy/svm/configure-rate-limits.sh` | 配置 SVM 速率限制 |
| `deploy/evm/activate-timelock.sh` | 激活 EVM 时间锁 |
| `deploy/svm/activate-timelock.sh` | 激活 SVM 时间锁 |
| `deploy/evm/fund-relayers.sh` | 给 Relayer 充 gas |
| `deploy/svm/fund-relayers.sh` | 给 Relayer 充 SOL |

## 文档

- [docs/design.md](docs/design.md) — 系统设计文档
- [docs/api.md](docs/api.md) — API 接口与模块调用规约
- [docs/testplan.md](docs/testplan.md) — 测试计划
- [docs/evm-changelog.md](docs/evm-changelog.md) — EVM 合约变更日志
- [relayer/docs/architecture.md](relayer/docs/architecture.md) — Relayer 架构详解
- [relayer/docs/audit-log.md](relayer/docs/audit-log.md) — Relayer 审计日志格式
- [contracts/evm/docs/](contracts/evm/docs/) — EVM 合约运维指南、速率限制指南、安全审计
- [contracts/svm/docs/](contracts/svm/docs/) — SVM 合约安全审计

## CI

GitHub Actions 工作流 `.github/workflows/ci.yml` 在 push 到 `main` 或 PR 目标分支为 `main` 时自动运行：

1. **Detect Changes** — 按目录变更跳过无关 job；工作流自身变更或无法确认比较基线时运行全部检查
2. **EVM Tests** — Foundry `forge test` 和 `forge coverage --ir-minimum`，从 `contracts/evm/foundry.toml` 读取编译配置
3. **SVM Tests** — Anchor `anchor test`
4. **Relayer Build** — 构建 Docker 镜像（镜像内执行 Cargo release build），仅 push 事件登录 Docker Hub 并推送镜像

## 版本历史

| Tag | 说明 |
|-----|------|
| `v0.2.1` | 合并前的旧 main 快照（含独立 deploy workflows 和 s2e listener 拆分） |
