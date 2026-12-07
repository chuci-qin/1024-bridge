// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Bridge1024} from "./Bridge1024.sol";
import {Pocket1024Factory} from "./Pocket1024Factory.sol";

/// @title Pocket1024 用户收款代理
/// @notice 通过 ERC-1167 clone 为固定 owner 收款，任何地址均可按桥单笔上限触发入桥。
/// @dev 每个 clone 独立保存 owner；桥地址、目标 receiver 和最低金额读取工厂当前配置。
/// 代币和手续费由当前桥配置决定；本合约不提供任意执行、owner 修改或实现升级入口。
contract Pocket1024 is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice 固定工厂地址，写入实现代码，指向同一实现的所有 clone 读取相同值。
    address public immutable factory;
    /// @notice 入金事件的归属地址，初始化后固定；此身份本身不授予资产取回权限。
    address public owner;
    bool private _initialized;

    error Unauthorized();
    error AlreadyInitialized();
    error NotInitialized();
    error InvalidAmount();
    error InvalidOwner();
    error InvalidRecipient();
    error NativeTransferFailed();
    error UnexpectedReceivedAmount();

    /// @notice 已将 amount 全额锁入源链桥；不代表目标链已解锁或用户余额已入账。
    /// @dev amount 是扣除桥费前的金额；桥费和净额以对应的 Staked 事件为准。
    event Swept(uint64 indexed nonce, uint256 amount);
    /// @notice ERC-20 已转至指定的 owner 或当前桥地址；该转账不产生桥入金记录。
    event TokenRecovered(
        address indexed token,
        address indexed to,
        uint256 amount
    );
    /// @notice 异常原生币余额已全部转给执行时的 operator，而非触发清理的调用者。
    event NativeRecovered(address indexed operator, uint256 amount);

    /// @notice 部署固定绑定工厂的实现合约。
    /// @dev 此构造函数及基类构造函数仅在部署实现时执行，创建 clone 时不会执行。
    /// @param factory_ 负责创建和初始化 clone 的非零工厂地址。
    constructor(address factory_) {
        if (factory_ == address(0)) revert InvalidOwner();
        factory = factory_;
        // 禁止初始化实现合约自身；新 clone 的 _initialized 仍从 false 开始。
        _initialized = true;
    }

    /// @notice 仅工厂可为新 clone 设置一次 owner，工厂在创建交易中立即调用。
    /// @param owner_ 非零入金归属地址。
    function initialize(address owner_) external {
        if (msg.sender != factory) revert Unauthorized();
        if (_initialized) revert AlreadyInitialized();
        if (owner_ == address(0)) revert InvalidOwner();
        _initialized = true;
        owner = owner_;
        // 提前设置 clone 自己的重入锁状态；不会重新执行基类构造函数。
        _initializeGuard();
    }

    /// @dev 空函数借助修饰器把锁状态从 0 经 2 设为 1。
    /// 当前 OZ 实现仅拒绝状态 2，初始状态 0 也可安全进入；此处只是提前初始化存储槽。
    function _initializeGuard() private nonReentrant {}

    /// @notice 任何地址均可为固定 owner 扫入当前桥配置的代币，调用者支付 gas。
    /// @dev 金额取余额与桥 maxStakeAmount 的较小值；上限为 0 时扫入全部余额，剩余资金留在 Pocket。
    /// 本次扫入金额须达到工厂最低金额，并通过桥的暂停、金额和手续费检查；每次调用只入桥一笔。
    /// Pocket 是桥的实际付款人，桥退款也回到 Pocket；退回款项仍可用新 nonce 再次 sweep。
    /// @param bridgeNonce 当前桥实例内未使用的入金编号；不检查其他桥实例的历史 nonce。
    function sweep(uint64 bridgeNonce) external nonReentrant {
        if (!_initialized || owner == address(0)) revert NotInitialized();
        Pocket1024Factory f = Pocket1024Factory(factory);
        // 在代币授权或转账前读取本次使用的桥和 receiver，避免回调内改配置时混用参数。
        Bridge1024 b = Bridge1024(payable(f.bridge()));
        bytes32 receiver = f.receiver();
        IERC20 token = IERC20(b.usdcContract());
        uint256 amount = token.balanceOf(address(this));
        uint64 maxStakeAmount = b.maxStakeAmount();
        if (maxStakeAmount != 0 && amount > maxStakeAmount)
            amount = maxStakeAmount;
        if (amount < f.minSweepAmount()) revert InvalidAmount();

        token.forceApprove(address(b), amount);
        uint256 balanceBefore = token.balanceOf(address(b));
        b.stake(bridgeNonce, amount, receiver, owner);
        // 桥实际到账必须等于扫入金额；非足额到账时整笔回滚，包括授权和桥的入金记录。
        if (token.balanceOf(address(b)) != balanceBefore + amount)
            revert UnexpectedReceivedAmount();
        token.forceApprove(address(b), 0);
        emit Swept(bridgeNonce, amount);
    }

    /// @notice 仅当前桥的 operator 可将 ERC-20 转给 owner 或当前桥。
    /// @dev 不受桥的暂停或时间锁限制。转给桥只是普通转账，不调用 stake，也不产生用户入账凭证。
    /// 不要求已初始化 owner，因此也可清理实现合约；实现的 owner 为零，只能转给当前桥。
    /// @param token 要取回的 ERC-20 地址，不限于当前桥的代币。
    /// @param amount 要取回的非零金额，使用该代币的原始单位。
    /// @param to 非零的 owner 或当前桥地址。
    function recoverToken(
        address token,
        uint256 amount,
        address to
    ) external nonReentrant {
        address bridge = Pocket1024Factory(factory).bridge();
        address operator = Bridge1024(payable(bridge)).operator();
        if (msg.sender != operator) revert Unauthorized();
        if (to == address(0)) revert InvalidRecipient();
        if (to != owner && to != bridge) revert InvalidRecipient();
        if (amount == 0) revert InvalidAmount();
        IERC20(token).safeTransfer(to, amount);
        emit TokenRecovered(token, to, amount);
    }

    /// @notice 任何地址均可触发清理，将全部原生币余额转给当前桥的 operator。
    /// @dev 用于部署前收款或强制转入的原生币；无需已初始化 owner，也不受桥暂停或时间锁限制。
    /// 调用者不能指定收款地址；operator 拒收时整笔回滚，余额仍留在本合约。
    function recoverNative() external nonReentrant {
        address bridge = Pocket1024Factory(factory).bridge();
        address operator = Bridge1024(payable(bridge)).operator();
        uint256 amount = address(this).balance;
        if (amount == 0) revert InvalidAmount();
        (bool ok, ) = operator.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
        emit NativeRecovered(operator, amount);
    }

    /// @notice 拒绝普通原生币转账；无法阻止部署前收款或强制转入。
    receive() external payable {
        revert();
    }

    /// @notice 拒绝未知 calldata，包括携带原生币的调用。
    fallback() external payable {
        revert();
    }
}
