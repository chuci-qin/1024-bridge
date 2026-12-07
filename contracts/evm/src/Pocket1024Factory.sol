// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Pocket1024} from "./Pocket1024.sol";
import {Bridge1024} from "./Bridge1024.sol";

/// @title Pocket1024 确定地址工厂
/// @notice 为每个 owner 创建并登记固定地址的 Pocket，由当前桥的 admin 管理工厂配置。
/// @dev 部署工厂本身不授予管理权限；每次配置操作都读取当前 bridge.admin()。
contract Pocket1024Factory {
    /// @notice 工厂自行部署并固定的 Pocket 实现；所有 clone 复用其代码。
    address public immutable implementation;
    /// @notice 当前桥地址，同时决定配置操作的 admin 和资产取回的 operator。
    address public bridge;
    /// @notice 单次 sweep 的最低金额，按配置代币的原始单位填写（USDC 为 6 位小数）。
    uint64 public minSweepAmount;
    /// @notice 目标链业务接收地址；与每个 Pocket 的入金归属 owner 是两个不同字段。
    bytes32 public receiver;

    /// @notice 本工厂已创建 Pocket 的 owner；未登记地址返回零地址。
    mapping(address => address) public ownerOf;

    error Unauthorized();
    error InvalidConfiguration();
    error InvalidOwner();
    error InvalidPocket();

    /// @notice 新 Pocket 已在同一交易中完成创建、初始化和归属登记。
    event PocketCreated(address indexed owner, address indexed pocket);
    /// @notice receiver 和最低金额已更新；构造函数设置初始值时也会发出。
    event ConfigurationUpdated(bytes32 indexed receiver, uint64 minSweepAmount);
    /// @notice 桥地址已切换；构造函数设置初始桥时 previousBridge 为零地址。
    event BridgeUpdated(
        address indexed previousBridge,
        address indexed newBridge
    );

    modifier onlyAdmin() {
        if (msg.sender != Bridge1024(payable(bridge)).admin())
            revert Unauthorized();
        _;
    }

    /// @notice 设置初始配置并部署固定的 Pocket 实现，尚不创建用户 Pocket。
    /// @param bridge_ 桥合约地址，仅检查代码存在；部署者须保证接口及配置正确。
    /// @param receiver_ 非零的目标链接收地址。
    /// @param minSweepAmount_ 非零最低余额，使用代币原始单位。
    constructor(address bridge_, bytes32 receiver_, uint64 minSweepAmount_) {
        _setBridge(bridge_);
        _configure(receiver_, minSweepAmount_);
        implementation = address(new Pocket1024(address(this)));
        if (implementation.code.length == 0) revert InvalidConfiguration();
    }

    /// @notice 当前桥的 admin 一起更新 receiver 和最低金额，不改变桥地址及角色来源。
    /// @dev 更新立即作用于后续调用，不经过桥的暂停或时间锁检查；只改一项时另一项传当前值。
    /// @param receiver_ 新的非零目标链接收地址。
    /// @param minSweepAmount_ 新的非零最低余额，使用代币原始单位。
    function configure(
        bytes32 receiver_,
        uint64 minSweepAmount_
    ) external onlyAdmin {
        _configure(receiver_, minSweepAmount_);
    }

    /// @notice 单独更换桥，保留 receiver、最低金额、Pocket 地址和 owner。
    /// @dev 由旧桥当前 admin 授权；成功后管理权限及资产取回权限立即跟随新桥的 admin/operator。
    /// 不经过桥的暂停或时间锁检查，也不要求新 admin 接受；不搬动旧桥资金或退款记录。
    /// @param bridge_ 新桥地址；仅检查代码存在，不验证桥接口、代币或链 ID。
    function setBridge(address bridge_) external onlyAdmin {
        _setBridge(bridge_);
    }

    function _configure(bytes32 receiver_, uint64 minSweepAmount_) private {
        if (receiver_ == bytes32(0) || minSweepAmount_ == 0)
            revert InvalidConfiguration();
        receiver = receiver_;
        minSweepAmount = minSweepAmount_;
        emit ConfigurationUpdated(receiver_, minSweepAmount_);
    }

    function _setBridge(address bridge_) private {
        if (bridge_.code.length == 0) revert InvalidConfiguration();
        address previousBridge = bridge;
        bridge = bridge_;
        emit BridgeUpdated(previousBridge, bridge_);
    }

    /// @notice 计算 owner 在本工厂下的 Pocket 地址，不部署，也不检查该地址是否被占用。
    /// @param owner 非零的入金归属地址。
    /// @return 由固定实现、工厂地址和 owner 派生的确定地址。
    function predictPocket(address owner) public view returns (address) {
        if (owner == address(0)) revert InvalidOwner();
        return
            Clones.predictDeterministicAddress(
                implementation,
                _salt(owner),
                address(this)
            );
    }

    /// @notice 任何地址均可为 owner 创建 Pocket；已创建时校验归属并返回原地址。
    /// @dev 创建、初始化、登记在同一交易完成。抢先调用只会为指定 owner 创建同一个 Pocket。
    /// 地址冲突或初始化失败时整笔回滚，不自动更换 salt；应确认部署成功后再展示收款地址。
    /// @param owner 非零的入金归属地址，不要求等于调用者。
    /// @return pocket 已初始化并登记到 owner 的 Pocket 地址。
    function getOrCreatePocket(
        address owner
    ) external returns (address pocket) {
        pocket = predictPocket(owner);
        if (ownerOf[pocket] != address(0)) {
            if (
                ownerOf[pocket] != owner ||
                Pocket1024(payable(pocket)).owner() != owner
            ) revert InvalidPocket();
            return pocket;
        }
        pocket = Clones.cloneDeterministic(implementation, _salt(owner));
        Pocket1024(payable(pocket)).initialize(owner);
        ownerOf[pocket] = owner;
        emit PocketCreated(owner, pocket);
    }

    /// @notice 查询地址是否由本工厂创建并登记；不检查当前余额或能否成功 sweep。
    function isPocket(address pocket) external view returns (bool) {
        return ownerOf[pocket] != address(0);
    }

    /// @dev 只使用 owner，使运行环境链 ID 和桥配置变化不影响本工厂下的 Pocket 地址。
    function _salt(address owner) private pure returns (bytes32) {
        return keccak256(abi.encode(owner));
    }
}
