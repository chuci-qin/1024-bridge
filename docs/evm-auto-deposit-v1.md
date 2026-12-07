# EVM 自动入金 v1：合约接口与后台接入

设计日期：2026-12-05；合约更新：2026-12-07。状态：**Pocket1024 / Factory 已接入基础桥的通用指定 owner 入金入口，仍按合约逐个审阅。第 3–8 步尚未完成，未部署、未切换线上路由。**

当前基础桥接口见 4.3：`Bridge1024.stake(nonce, amount, receiver, owner)`。
基础桥只从调用者扣款，指定 owner 用于事件归属；退款退回实际付款的 payer，不依赖钱包或工厂。
Pocket1024 直接调用该通用入口；旧业务扩展合约、专用入金入口和桥上的工厂准入已移除。
Pocket1024 固定 owner，工厂的 bridge / receiver / minSweepAmount 可由当前桥的 admin 重新配置；基础桥无需识别 Pocket 或工厂。
Pocket 与工厂直接引用具体合约类型调用，不再维护单独的 Pocket 接口文件。

按当前范围，旧桥迁移工作已移除；正确的部署配置由部署者负责。本实现只提供自动入金能力，
不包含旧桥列表、历史 nonce 查询、迁移路由快照或专门的新入金切换开关。
执行采用公开调用模式：任何地址都可触发按桥单笔上限截取金额的 sweep 并自行支付 gas，nonce 由调用者提供；
不设置 Executor 白名单或授权等待。后台自动执行服务仍负责及时触发和跟踪结果。
工厂只保存桥地址、目标 receiver 和最低入金金额；代币、链 ID、目标桥和手续费以桥当前配置为准。
不保留路由配置副本、钱包 version 或自动入金的额外手续费上限。

本文是「用户专属收款代理 → 后台自动走桥」的实现依据。前端仓库
`docs/crosschain-deposit/00–08` 描述旧的用户钱包中转路径，`09-server-credit-rearchitecture.md`
描述曾经采用的运营资金入账路径；二者都不应当作为本次自动执行器的资金模型。

## 1. 范围与完成条件

- 用户身份：当前账户绑定的 **EVM 登录地址**。不自动选择该用户的任意其他账户地址。
- 代理部署链：Base；接收资产：已配置的原生 USDC。测试使用对应测试环境的代币地址。
- 第一条验收路径：直接向专属代理转 Base USDC → 后台自动提交桥交易 → 1024 Vault → 账户余额。
- 第二条验收路径：已支持的其他链资产 → Relay → 专属代理收到 Base USDC → 同一条自动桥路径。
- 用户只执行最初的转账。网页关闭、后台重启、RPC 超时都不能导致入金永久依赖前端。
- 执行策略：到账达到所需链上确认、最低金额且满足桥本身的金额规则后，立即生成任务并广播 sweep；
  正常入金不等待人工操作、固定调度周期或为了合批而设置的等待窗口。
- 保留现有普通 `stake` / `stakeWithAuthorization`、桥事件格式及正常 Vault 信用路径。
- Solana 登录、法币供应商接入、通用智能钱包功能不属于本版。
- 本阶段没有发送链上交易、修改数据库或使用私钥。

金额全程使用整数 USDC e6；API 用十进制字符串承载金额和 uint64 nonce。
`stablenet` 是 staging / testnet-stable / stagingnet，不能和独立 testnet 混用。

## 2. 已核实的现状

### 2.1 主网只读快照

核查时间：2026-12-05 08:47 UTC（北京时间 16:47）。Base 区块：`66350298`。
地址同时来自本地部署索引与主网 `/gateway/v2/bridge/chains`；后者从 Hub 读取对端配置。

| 项目 | 核查结果 |
| --- | --- |
| Base chain ID | `8453` |
| Base 桥 | `0xEb183287e870B4dCDE9Da93005b320B5088702c1` |
| Base USDC | `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` |
| 1024 Hub | `AeuwyMm5WDdi8gBVYSCA5npfuLM8enXKnb6ERroXjdy3` |
| 1024 chain ID | `91024` |
| Vault program | `C3pDwbciRtrxDr2Qfuqw67EUb9DHBJsAnmhty1jfk9fF` |
| Vault 入账执行器 / 桥目标 receiver | `Ey5dD4Qzb5E8PM1aEh33CHgbVnvh8PuMVT9vaZwcCk5D` |
| Base 桥运行时代码 | 18,552 字节 |
| 运行时代码 SHA-256 | `3883d38b9dad24cd0a71fde602eb8482a7e19c74ae9cb4ad88c3d8c0acc7cd61` |
| ERC-1967 implementation / beacon 槽 | 均为零 |
| 去除 Solidity 元数据、跳过 PUSH 数据后的指令 | 无 DELEGATECALL / CALLCODE / SELFDESTRUCT |
| `getBridgeInfo` | peer 与上述 Hub 一致，未暂停，3 个桥 relayer，timelock 未激活 |

结合 `Bridge1024` 的构造函数和 `deploy/evm/deploy.sh` 的直接部署方式，当前桥不能原地址升级，
本次需要**新部署 Base 桥**。快照只证明上述区块的状态，不代表发布时的状态或当前角色仍未变更。
运行时代码未与本地编译产物做完全一致性验证。

主网 Gateway 的 Base `bridgeFeeE6=500000` 是 **Hub 对该 peer 的出金费**，
不能当成 Base 侧入金费。补查 Base 费用 / 限额时 RPC 返回 HTTP 403，尚未完成这部分实时核验；
部署参数必须重新读取，不能用这个值替代或猜测。
私有 RPC、凭据和原始取证文件仅放在工作区 Git 忽略的 `local/evm-deposit-v1/`。

### 2.2 代码事实与约束

| 事实 | 位置 / 影响 |
| --- | --- |
| 普通 stake 从 `msg.sender` 扣款，同时用其作为事件 sender 和退款 owner | `contracts/evm/src/Bridge1024.sol`：保留原语义，四参数通用重载解耦事件归属与付款人 |
| Hub 每个 chain ID 只有一个 `PeerConfig` | `contracts/svm/programs/bridge1024_hub/src/state.rs`：同为 8453 的新旧桥不能直接并行接受 |
| Hub 验证 `event.source_contract == peer_config.peer_contract` | 同程序 `lib.rs::confirm_event`：实际桥地址必须与部署配置相符 |
| Vault handler 只为 `receiver == 入账执行器地址` 的 Unlocked 执行入账 | core `crates/relayer1/src/watcher/handlers/vault_deposit.rs`：receiver 不得随意设为用户或代理 |
| Vault handler 已能从右对齐的 EVM sender 派生用户 1024 身份 | 同文件 `resolve_user_from_sender`：保持现有编码，不另加下游代理映射 |
| Hub 与 DB 的处理身份包含 `(source_chain_id, nonce)` | Hub CrossChainRequest / core migration 218：换桥地址不能重置 nonce 空间 |
| Relay 当前实际投递到用户自己的钱包 | ai-agent `src/crosschain/crosschain-service.ts::mintDeposit` |
| 现有 crosschain watcher 只跟踪，不发送资金交易 | ai-agent `src/crosschain/crosschain-watcher.ts`：不能简单开启旧 server-credit 逻辑 |
| Agent 的 delivery 推导当前假设 recipient 等于 credit target | `crosschain-service.ts::rowDelivery`：新代理模式需要显式区分这两个字段 |

基线提交：bridge `47626362c9d0cd15f09b8ec62110fbba45d5a64b`；core
`cdd69a0234523ca193f26d05ffa178db7a033b4f`；ai-agent
`f1fc10443bc6a2cf7de865043341ddf433c23571`；frontend
`1696f12c007a05735428fca1754d33f703209557`。
bridge 工作区已有 SVM 程序、Anchor 和部署配置的本地改动，本次核查保留这些改动。

## 3. 地址与权限约束

| 概念 | 取值 / 来源 | 谁能改变 |
| --- | --- | --- |
| 账户受益人 owner | 已认证账户的 EVM 登录地址 | 代理初始化后不可改变 |
| Base 收款地址 | 工厂 CREATE2 部署的 ERC-1167 代理 | 同一链、同一工厂、同一 owner 固定 |
| Relay 源链充值地址 | Relay 返回的对应链充值地址 | 每次请求按 Relay 模型记录，不宣称它永久不变 |
| 代理使用的 Base 桥 | 工厂 bridge | 当前桥的 admin 可单独调用工厂 setBridge 更新 |
| USDC / Hub / 链 ID / 手续费 | 桥当前配置 | 沿用桥治理；不在工厂保存副本 |
| 桥目标 receiver | 与 Vault handler 一致的 1024 入账执行器 | 当前桥的 admin 可调用工厂 configure 更新 |
| 最低 sweep 金额 | 工厂 minSweepAmount，整数 USDC e6 | 当前桥的 admin 可调用工厂 configure 更新，必须大于零 |
| 工厂配置调用者 | 当前 bridge.admin() | 跟随桥的 admin 轮换；换桥后跟随新桥的 admin |
| 发 Base 交易、支付 gas 的调用者 | 任意 EVM 地址，包括后台发送账户 | 无调用者或工厂白名单；桥的暂停和金额限制仍适用 |
| 桥事件 sender | 代理固定的 owner | 不能由 sweep 调用者的参数指定 |
| 桥退款记录 StakeRecord.owner | 实际付款的代理地址 payer | 由桥按实际扣款来源记录，不是支付 gas 的 sweep 调用者 |
| ERC-20 取回调用者 | 桥当前的 operator | 沿用桥的 operator 更换机制，Pocket 不保存角色副本 |
| 原生币清理调用者 | 任意地址 | 只能触发转账，不能选择收款地址 |
| ERC-20 取回地址 | owner 或工厂当前桥地址 | operator 只能二选一，拒绝零地址和其他地址 |
| 原生币异常余额取回地址 | 桥当前的 operator | 执行时从桥读取，与调用者无关，不能指定其他地址 |

公开调用者只能按既定金额规则触发入金，不能指定金额或改变 owner、receiver、token、bridge，不能任意调用或任意转账。
普通 sweep 和原生币清理的后台发送账户无需链上特权或用户私钥；ERC-20 取回需使用桥的 operator。
第一版不增加任意 `execute(target,data)`、业务 delegatecall、自毁或升级入口。

## 4. 合约接口与不变量

以下接口已在第 2 步实现。ABI 从实际编译产物读取，禁止手写与产物不一致的前端 ABI。

### 4.1 Pocket1024Factory

```solidity
constructor(address bridge, bytes32 receiver, uint64 minSweepAmount);
function configure(bytes32 receiver, uint64 minSweepAmount) external;
function setBridge(address bridge) external;
function predictPocket(address owner) external view returns (address);
function getOrCreatePocket(address owner) external returns (address pocket);
function isPocket(address pocket) external view returns (bool);
function ownerOf(address pocket) external view returns (address);
function bridge() external view returns (address);
function receiver() external view returns (bytes32);
function minSweepAmount() external view returns (uint64);
event PocketCreated(address indexed owner, address indexed pocket);
event ConfigurationUpdated(bytes32 indexed receiver, uint64 minSweepAmount);
event BridgeUpdated(address indexed previousBridge, address indexed newBridge);
```

- `owner != address(0)`；salt 为 `keccak256(abi.encode(owner))`，不使用链 ID 或 version。
  CREATE2 地址还包含工厂地址与 clone 初始化代码；运行环境链 ID、桥配置的 localChainId 或其他桥配置变更，
  都不会改变同一工厂下既有或尚未部署的钱包预测地址。不同链的账户状态及余额仍各自独立。
- 工厂保存可配置的 bridge、receiver 和 minSweepAmount。部署和 setBridge 只校验桥地址必须有代码；
  不读取或校验桥的代币地址、代码长度或精度。部署和 configure 校验 receiver 和 minSweepAmount 必须非零。
  工厂可在桥配置代币前部署，正确的 USDC 地址及精度由部署配置负责；实际 sweep 仍需桥配置有效的 ERC-20。
  工厂不读取 block.chainid，也不强制桥配置的 localChainId 与 EVM 运行环境链 ID 相同；桥协议链 ID 由桥自身配置负责。
  运行时跟随桥当前的代币、目标链和目标桥配置，不保存或比对旧配置快照。
- configure 由当前 `bridge.admin()` 授权，只一起更新 receiver 和 minSweepAmount，并发出 ConfigurationUpdated；
  不改变 bridge 或管理权限。只调整这两项中的一项时，另一项传当前值。任一校验失败则两项均保留原值。
- setBridge 是单独的换桥入口，由更新前的 `bridge.admin()` 授权；只修改 bridge，保留 receiver 和 minSweepAmount，
  发出记录旧、新桥地址的 BridgeUpdated 事件。新桥校验失败时全部参数和权限保持原样。
  部署工厂本身不授予配置权限。
  不另存一套管理员：桥完成 admin 转移后，新 admin 立即拥有配置权限；更换 bridge 后由新桥的 admin 继续管理。
  configure 和 setBridge 都是即时入口，不调用桥的治理入口，不自动受桥的暂停或 timelock 控制；
  拆分入口不增加换桥等待期或新 admin 接受步骤。
- implementation 仍为 immutable。更新配置不改变既有或待部署 Pocket 的地址、owner 和工厂登记；
  已有 Pocket 下次执行即读取新配置，无需逐个更新。换桥也会立即更换 ERC-20 取回 operator 和原生币接收 operator。
- 对同一 owner 的抢先创建只能得到同一个绑定正确的代理，不得改成调用者本人。
- 使用固定版本的 OpenZeppelin Clones；工厂检查实现代码存在，创建和初始化在同一交易原子完成。
- 工厂只登记它实际创建并成功初始化的代理；登记关系不可被管理员任意写成外部地址。
- 再次调用 get-or-create 返回既有代理，并校验其配置；不能默默重新生成不同收款地址。
- 工厂不维护执行账户白名单或授权队列。后台发送账户可以直接发起 sweep，运维仍应使用独立账户支付 gas。
- 工厂自行部署固定实现，不接收外部 implementation 地址，创建与 sweep 均不要求桥准入；
  后台必须确认代理已部署、owner 和工厂登记正确后，才向用户展示收款地址，不能只预测地址就收款。

### 4.2 Pocket1024

```solidity
function initialize(address owner) external;
function sweep(uint64 bridgeNonce) external;
function recoverToken(address token, uint256 amount, address to) external;
function recoverNative() external;
event Swept(uint64 indexed nonce, uint256 amount);
```

- initialize 仅固定工厂可调用且只能成功一次；实现合约自身不可被初始化接管。
- owner 是每个 clone 的独立状态。不能误用实现合约 constructor 把所有用户写成同一个 owner。
- sweep 允许任意调用者执行；无论由后台、用户或第三方提交，都遵守相同的金额和路由约束。
- sweep 在执行时读取桥当前配置的 USDC，金额取代理余额与桥 `maxStakeAmount` 的较小值；上限为 0 时使用全部余额。
  调用者不能指定金额，每次调用只入桥一笔，余款留在 Pocket；本次实际扫入金额必须达到工厂最低金额。
  其他代币及原生币不参与。桥改用新代币后，旧代币不再参与 sweep，operator 可通过 recoverToken 转回 owner 或桥。
- 仅授权当前工厂指定桥的 USDC 给该桥，额度限本次实际扫入金额；完成后清理剩余额度。失败时整笔交易回滚。
- 每次 sweep 在任何授权或转账前读取 bridge、receiver 和最低金额；本次调用使用同一组参数，
  不会因代币回调内的管理员重配置而混用旧桥和新 receiver；之后的调用读取更新后的配置。
- Pocket 调用 `stake(bridgeNonce, amount, receiver, owner)`，并校验桥余额增加量等于本次扫入金额；
  有转账税等导致非足额到账时，由 Pocket 回滚整笔 sweep，桥的通用到账差额处理保持原样。
- 不持久保存或检查路由快照；自动入金跟随工厂和桥的当前配置，owner 始终固定。
- 保留最低金额；不设置额外的绝对手续费、费率或单次调用上限，手续费完全由桥的 stake 执行。
  Pocket 不读取 bridgeFee；Swept 只记录 nonce 和本次扫入桥的扣费前 amount，实际桥费以 Staked.rawAmount - Staked.amount 为准。
  桥原有 MAX_FEE 和手续费必须小于本次入金金额的规则保持不变；每笔 sweep 单独收取桥费。
- 余额超过桥单笔上限时本次只扫入上限金额；后续批次使用新 nonce，失败交易的重试仍沿用原任务 nonce。
  余款低于最低金额时保留，待后续到账或 operator 取回；最低金额高于桥单笔上限时需先修正配置。
  当桥不设单笔上限且余额超出 uint64 范围时仍会回滚；operator 可取回资金，或由治理设置合理单笔上限。
- recoverToken 仅允许桥当前的 operator 调用；owner、admin、guardian 和普通 sweep 调用者不因身份获得 ERC-20 取回权限。
  recoverNative 允许任何地址调用，但收款人只能是桥当前的 operator。
  Pocket 每次读取桥的 operator，角色更换后 ERC-20 取回权限和原生币收款地址立即更新，无需逐个更新 Pocket。
- recoverToken 的 to 只能是 owner 或工厂当前的桥地址；转到桥也只是普通 ERC-20 转账，
  不调用 stake、不记录新的桥 nonce、不产生 Staked 或用户入账凭证。正常入金仍使用 sweep。
- Pocket 的 receive 和 fallback 均用空 revert 拒绝调用；已部署 Pocket 不接受普通 ETH 转账。
  部署前的预测地址仍可能收到原生币，部署后也可能被强制转入，因此保留 recoverNative 清理异常余额。
  该函数无接收地址参数，将全部原生币转给执行时读取的当前 operator，并在 NativeRecovered 中记录该地址。
  旧 operator、owner 或其他地址均可触发，但不会因此收到原生币。
  原生币不参与用户入金；基础桥也拒收原生币，本轮保持基础桥不变。
  收款失败则整笔回滚，原生币保留在 Pocket，不提供向桥强制发送 ETH 的路径。
- 资产清理不要求已初始化 owner，因此实现合约自身也可以清理误转资产：其 owner 为零，ERC-20 只能由
  operator 转给桥，零地址和其他地址均被拒绝；原生币可由任何人触发并固定转给当前 operator。
  这不开放实现合约的 initialize 或 sweep，也不改变用户 clone 的状态和资产。
- 取回操作需要读取桥的 operator，但不受桥暂停状态或桥上提币时间锁控制；桥暂停时仍可进行上述受限转账。
- 取回与正在广播的 sweep 通过链上真实执行顺序解决：按执行时余额及单笔上限计算金额，满足最低金额才入桥。
  广播后新到账可能进入本次 sweep，上限之外的余额留待后续处理。后端必须按回执和事件中的实际金额核对到账、取回及任务，
  不能把取回、转入代理或单纯 Base 交易成功当成 1024 入账。
- 使用 clone 兼容的初始化与重入保护；不要假设实现合约 constructor 已初始化 clone 的 storage。

### 4.3 Bridge1024 的通用入金入口

```solidity
// 原入口：付款人同时作为 owner。
function stake(uint64 nonce, uint256 amount, bytes32 receiver) external;
// 新入口：付款人指定 owner。
function stake(uint64 nonce, uint256 amount, bytes32 receiver, address owner) external;
```

两个 external 入口共用 `_stake(nonce, amount, receiver, owner)`，内部也不传 payer，
直接使用 `msg.sender` 扣款并记录退款地址。新入口的语义是：

1. `payer = msg.sender`，只从付款人扣 USDC，不接受独立的 payer 参数。
2. owner 必须非零；付款人可以指定任意 owner，不要求 owner 签名、授权或登记。
3. receiver 由付款人提供，基础桥不识别 Vault、充值钱包或工厂。
4. 沿用暂停、重入、防重放、转账余额差、金额限额和普通桥费检查，不叠加 `gaslessFee`。
5. `StakeRecord.owner = payer`，金额记录扣费前实际锁定额；退款只能转给实际付款人。
   沿用原地址字段和 getter ABI，不增加独立的退款地址存储。该字段表示退款权利人，不是事件的归属 owner。
6. `Staked.sender = bytes32(uint256(uint160(owner)))`，事件格式不变；它表示归属，不证明 owner 本人发起或签名。

退款仍由 operator 发起，等待 REFUND_DELAY 后由 operator 或 payer 执行；仅作为事件 owner 不具有执行退款权限。
签名入金的实际付款人是 `auth.from`，退款继续返回该地址，不退给代付 gas 的交易提交者。

固定 owner、按工厂当前 receiver 入金的业务约束由 Pocket1024 和工厂负责，桥只扣除实际调用者的资金。
原普通入金与 EIP-3009 入口继续可用。新重载的完整签名是 `stake(uint64,uint256,bytes32,address)`；
按函数名生成 calldata 的工具需正确区分它与原来的三参数入口。

**nonce 不变量：** 自动任务保留稳定 nonce，同一任务重试不能生成新 nonce。
以上重试规则约束平台后台；合约允许第三方提供任意 uint64 nonce，并触发已经满足条件的余额入桥。
普通、指定 owner、签名三个入口共享**当前桥实例**的 `stakes`，Pocket 使用指定 owner 的入口；已使用或已退款的 nonce 都不可重用。
EIP-3009 入金授权继续绑定具体桥地址，不能把一座桥的授权直接重放到另一座桥。

按当前范围，不检查其他桥实例的历史 nonce，也不实现旧桥历史导入或扫描。
不同桥可以在源链接受同一编号；如果 Hub / DB 已占用该 `(source_chain_id, nonce)`，
可能出现源链已锁款、目标端拒绝处理的情况。本桥的防重放不保证跨桥历史编号可用，
也不能保证这种情况会自动退款；后续状态处理必须区分当前交易与历史记录。
公开调用意味着第三方也可能主动选择这样的历史编号。按当前范围保留这一边界，不恢复旧桥历史检查；
退款必须核对实际跨链事件，不能仅凭某个 nonce 已处理或本次目标端拒绝，就自动给出成功或退款状态。

基础 `Bridge1024` 构造函数只接收 `guardian / operator / recovery` 三个角色地址。
指定 owner 的通用入口配置好基础桥后即可使用，不要求工厂准入。
部署后使用既有 `configure` 设置桥路由，再独立部署 Pocket1024Factory；工厂构造时创建 Pocket1024 实现。
工厂无需在桥上登记或批准，也没有单独的“开启新入金”步骤。桥的 timelock 仍用于原有治理配置。
所有入金继续受桥的暂停和金额限制约束；Pocket 自身没有单独的工厂撤销或暂停入口。

## 5. 账务与后台执行边界

数据所有权：代理、实际到账、执行任务和资金交易由 core 的资金模块负责；
ai-agent 继续负责 Relay 报价和跟踪，通过受认证的内部接口获取代理与实际入账状态。
Base 发送交易复用 core 现有统一 nonce 管理 / 交易提交设施，禁止多个服务用同一发送账户各自分配交易 nonce。

最少需要表达以下独立实体（具体表名和建表脚本在第 3 步实现）：

| 实体 | 记录内容 / 唯一身份 |
| --- | --- |
| 用户代理 | 环境、chain ID、工厂、owner、代理地址、部署回执与验证状态 |
| 实际收款 | chain、USDC、tx hash、log index、block hash、确认状态、amount e6 |
| 自动入金批次 | 代理、稳定任务 ID、桥地址及 nonce、准备时 receiver 和执行时实际 receiver、预估金额和实际锁定金额、实际桥费、租约及状态 |
| 批次分配 | 哪些到账组成哪个批次；每笔到账的已分配、已锁定、已取回部分 |
| 发送尝试 | EVM 交易 nonce、签名交易的受限持久化、hash、替换关系、回执和失败分类 |
| 既有桥 / Vault 记录 | 原有 bridge_transactions、deposit_transactions 和账户余额 |

同一代理会重复收款，可能同时接收 Relay 和直接转账。不能假设「一个 Relay request = 一个地址余额 = 一个桥 nonce」。
用到账与批次关联记录多笔到账的合并或按上限拆分，费用按每笔已确认实际值分配；不把 Relay success 或 API 报价当链上付款证明。
这里的“批次”表示一次可追踪的桥执行任务，不表示等待定时批处理。监听发现满足条件的到账就立即触发任务；
合约按执行时余额及桥单笔上限决定金额，不为等待未来到账而延迟正常入金；余款仍满足条件时继续创建下一笔任务。
任务准备时的金额只是预估，最终金额以对应 `Staked.rawAmount` 和 `Swept.amount` 为准。
若包含后到款项，先补齐其规范链日志及关联，再确认最终分配；不要按旧预估金额入账或把后到款项再次分配。
扫描时的确认要求用于触发任务，按余额计算金额不能在合约中排除执行前刚到、尚未达到相同确认深度的 USDC；
需按 sweep 的规范链回执、确认要求和重组恢复流程处理最终记录。
中转钱包到用户账户的展示关系和金额计算必须更新，不能继续套用 `base_recipient == credit_target_address`。

处理顺序：确认链上到账 → 立即持久化批次及稳定 nonce → 构造并持久化交易 → 随即广播 →
核查回执和 Staked → 关联既有桥记录 → 确认 Vault 与 DB 入账。

USDC 普通转账不会主动调用接收合约的 sweep，因此由监听服务自动唤起后台发送账户提交这笔交易。
“立即执行”指条件满足后立即广播；上链、跨链确认和 Vault 入账仍需实际处理时间，前端分别展示状态。

由于允许第三方触发，监听必须识别所有已登记代理的 `Swept` 及对应桥 `Staked`，不能只跟踪后台发出的交易。
Swept 的事件签名为 `Swept(uint64,uint256)`，已移除 bridgeFee 字段，接入时须使用新 ABI。
第三方先扫走余额后，平台任务可能因余额为空或 nonce 已用而失败；先关联真实入桥事件并核对分配，
不能把平台交易失败直接当作用户入金失败，也不能用新 nonce 再次给已处理到账创建任务。
第三方也可能在平台确认深度之前触发 sweep；确认策略控制平台广播与最终记录，不能限制外部调用时间。

异常规则：

- 查询超时、发送超时、进程崩溃均属于“状态待确定”，先查相同交易 / nonce，不能直接重发新业务。
- 重复日志、多实例抢任务和重复回执不得产生第二个入金批次或重复记账。
- 监听有持久化游标、确认深度、block hash 校验和重扫范围，能处理重组和漏扫。
- 余额低于最低金额、手续费不小于总额或触及桥本身限额时，保留余额并立即向用户展示原因，由 operator 按上述接收地址限制处理取回；
  后续到账使条件满足后立即执行，不对满足条件的正常入金增加等待。
- 代理地址与到账数据来自链上及已认证账户；任意客户端不能提交第三方收款地址覆盖。
- 旧用户钱包收款记录继续沿旧路径完成。新记录需显式携带自动入金模式和工厂地址，不能批量改旧记录的 recipient。

## 6. 失败与退款

| 发生位置 | 资金所在位置 | 处理原则 |
| --- | --- | --- |
| Relay 未投递成功 | Relay / 源链 | 沿用 Relay 的失败和退款模型；源链退款地址不能一律当作登录地址 |
| Base 已到账、尚未 stake | 用户代理 | 保留余额待重试，或 operator 退回绑定的 EVM 登录地址 |
| Base 已 stake、1024 尚未解锁 | Base 桥锁定资金 | 先核实目标链状态；需要退款时先目标链 skip nonce，再源链两步退款 |
| 1024 已解锁、Vault 或 DB 未完成 | 1024 入账执行器 / Vault | 沿既有 reconciler 恢复，不另发一笔 Base 入金或源链退款 |
| 全部完成 | 用户 1024 余额 | 重复处理只返回已有凭证 |

桥退款接收人是原始 USDC 付款地址 payer，退款资产是 Base USDC；
不能因源链最初转入 BNB / USDT 就承诺桥退款会自动换回原币。
自动入金由 Pocket1024 付款，所以桥退款先回到 Pocket1024。当前可由 operator 执行桥退款，
然后 operator 调用 Pocket 的 recoverToken 转给 owner；桥事件 owner 不能直接代替钱包执行 executeRefund。
退款回到代理不等于用户自己的钱包已收到退款。当前公开 sweep 也能使用新 nonce 再次扫入退回款项，
平台停止自己的任务不能禁止第三方触发；当前没有单独撤销工厂的机制。
钱包退款后的处理流程仍留待后续逐个合约调整，不能把这一步视为已完成自动退款到用户。

## 7. 部署配置边界

部署者负责提供正确的桥、Hub、USDC、目标 receiver、角色、费用和限额配置。
旧桥停用、资金转移、历史记录核查和 peer 切换不属于本次实现范围；不提供对应的自动化流程。
当前桥的 admin 通过 configure 一起调整 receiver 和最低金额，通过单独的 setBridge 更换桥；
日常配置和换桥互不修改对方的参数，无需重新部署或修改用户收款地址。
这是新版工厂的能力，不能给已部署且无配置入口的旧版 immutable 工厂追加功能。
本版 salt 只包含 owner，与旧代码的盐值规则不同；旧规则计算的离线预测地址不能直接复用，应按本版工厂重新计算。
配置更新不搬动已锁在旧桥的资金，也不更改旧桥的退款记录；已提交但未执行的 sweep 使用执行时读取的参数。
后台应跟踪 ConfigurationUpdated 和 BridgeUpdated，并按实际 Staked 事件核对桥、receiver 和金额，不能把准备任务时的配置当作已执行结果。
USDC、链 ID、Hub 和手续费直接跟随桥配置，由部署者与桥治理负责提供正确参数，不在工厂保存第二份配置。
owner 保留入账归属和接收退款的含义，不具有 ERC-20 取回权限；ERC-20 取回由桥当前的 operator 执行，原生币清理由任何人触发并固定转给当前 operator。

## 8. 实施与验收清单

| 步骤 | 产物 | 状态 |
| --- | --- | --- |
| 1 | 本文、主网只读路由核查、接口约束 | 已完成；实际部署配置由部署者提供 |
| 2 | 基础桥通用 owner 入口、Pocket 与工厂 | 已接入通用桥入口；本地验证，继续逐个审阅，未部署 |
| 3 | core 代理管理、批次和到账记录、内部/用户 API | 待实现 |
| 4 | Base 监听、后台自动 sweep、稳定 nonce、第三方触发识别、崩溃与重组恢复 | 待实现 |
| 5 | 关联既有桥 / Vault、失败分流与退款观察、完整状态 | 待实现 |
| 6 | Relay recipient、前端自动进度、Agent/API 和管理端语义 | 待实现 |
| 7 | 集成、安全、普通入金回归 | 待验证 |
| 8 | 按提供配置部署、主网小额验收和灰度 | 未执行 |

第 2 步必须覆盖：同 owner 幂等创建、抢跑初始化、再次初始化、零代码实现、伪造 factory/clone、
任意 caller 无法选择 receiver 或更改 owner、无需工厂准入即可部署和 sweep、读取当前桥费及桥的金额检查、重入、本桥三个入口的 nonce 防重放、普通入金回归、
退款退回 payer、payer / operator 执行权限、operator 受限取回 ERC-20、角色更换、越权和非法接收地址拒绝、拒收原生币、任意调用者清理原生币但固定支付当前 operator、部署前原生币回收、桥停用、代码体积限制。
工厂两个配置入口仅当前桥 admin 可调用，日常配置不改桥、换桥不改 receiver 和最低金额，非法配置原子回滚，管理员轮换及换桥后权限随之更新；
最低金额更新立即作用于已有 Pocket，桥目标或代币配置变更后继续使用当前配置，既有和待部署预测地址保持稳定，
桥协议链 ID 可与运行环境链 ID 不同，修改两者均不能改变已有及预充值待部署 Pocket 的地址和归属，
旧代币仍可由当前桥 operator 转回 owner 或桥，单次 sweep 不因授权回调内重配置而混用 bridge / receiver。

第 4–7 步必须覆盖：到账不依赖 Relay request、同代理多次收款、合并及按上限拆分、广播后新增到账或 operator 取回、低额残留、
并发任务、第三方抢先 sweep、签名后未广播崩溃、广播超时、交易替换、链重组、DB 提交失败、Vault 已入链但 DB 未完成、
未解锁 processed nonce、旧 Relay 地址迟到付款、费用和实际到账对账。

第 8 步按部署者提供的具体地址和参数执行；本文不代表已部署或完成线上配置。

## 9. 第 2 步本地交接

| 文件 | 职责 |
| --- | --- |
| [Bridge1024.sol](../contracts/evm/src/Bridge1024.sol) | 通用跨链桥，付款人可通过 stake 重载指定 owner |
| [Bridge1024.t.sol](../contracts/evm/test/Bridge1024.t.sol) | 178 项基础桥测试，包含指定 owner 入金的 10 项测试及原有普通、授权入金测试 |
| [Pocket1024Factory.sol](../contracts/evm/src/Pocket1024Factory.sol) | CREATE2 地址、原子部署初始化、代理归属登记、当前桥 admin 配置 bridge / receiver / 最低金额 |
| [Pocket1024.sol](../contracts/evm/src/Pocket1024.sol) | 固定 owner、公开按桥单笔上限 sweep、operator 受限取回 ERC-20、公开清理原生币至 operator |
| [Pocket1024.t.sol](../contracts/evm/test/Pocket1024.t.sol) | 72 项 Pocket 合约测试，包含 9 项 fuzz 测试 |

依赖复用本机旧工作区 `1024/1024-bridge/contracts/evm/lib/` 的现有副本，未联网重新安装。
包内版本为 OpenZeppelin Contracts **5.6.1**、forge-std **1.15.0**；
本地 Foundry **1.5.1**、solc **0.8.20**。CI 已固定到相应版本。
构建目标 Paris、优化 200 次；依赖目录和编译产物保持 Git 忽略。

在 `contracts/evm` 运行本机离线验证：

```bash
forge test --offline --use /home/xbx/.local/share/svm/0.8.20/solc-0.8.20
forge coverage --offline --use /home/xbx/.local/share/svm/0.8.20/solc-0.8.20 --ir-minimum
```

按桥单笔上限截取金额后，正常构建下原有 168 项、通用 owner 入金 10 项、Pocket 72 项共 250 项测试全部通过；每项 fuzz 默认 256 轮。
体积检查在正常优化设置下执行；覆盖率使用 `--ir-minimum` 的不同编译设置，跳过该单项体积断言。
金额截取及测试文件合并后的覆盖率检查为 249 项通过、1 项按编译模式跳过、0 失败。
固定 Paris 目标后的普通构建中基础 `Bridge1024` runtime 为 **19,062 字节**，
工厂 2,232 字节、实现 3,740 字节，均低于 24,576 字节上限；每个 clone 45 字节。后续功能扩展必须继续检查体积。
本轮没有修改基础桥源码或 ABI，桥事件字段和参数顺序未变。Pocket 的 recoverToken 新增 to 参数，TokenRecovered 的第二个地址字段改为实际接收地址 to；NativeRecovered 的地址字段记录实际领取原生币的 operator。

集成时先按默认配置 `forge build --offline --use <本机 solc 0.8.20 路径>`，
基础桥的通用入口 ABI 读取 `out/Bridge1024.sol/Bridge1024.json`。
Pocket 工厂和实现分别读取 `out/Pocket1024Factory.sol/Pocket1024Factory.json`、
`out/Pocket1024.sol/Pocket1024.json` 的 `abi` 字段。
现有 `deploy/evm/deploy.sh` 以 `Bridge1024` 为部署目标；本轮没有执行部署或修改线上配置。
完整部署脚本与自动入金链路仍需在后续步骤验证。
新部署参数、生产费用由部署者提供；测试里的费用和限额只是测试数据。

本步尚未证明真实 Base USDC 的 fork 行为、Hub / Vault / DB 全链路；
上述验证按第 7–8 步执行，本地测试通过不等于完整入金流程已上线。

## 10. 参考

- [ERC-1167 标准](https://eips.ethereum.org/EIPS/eip-1167)
- [CREATE2 标准](https://eips.ethereum.org/EIPS/eip-1014)
- [OpenZeppelin Clones](https://docs.openzeppelin.com/contracts/5.x/api/proxy#Clones)
- [OpenZeppelin 工厂与初始化示例](https://docs.openzeppelin.com/contracts/5.x/accounts)
- [现有 EVM 桥源码](../contracts/evm/src/Bridge1024.sol)
- [现有 Hub 源码](../contracts/svm/programs/bridge1024_hub/src/lib.rs)
