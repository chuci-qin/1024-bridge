// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {MockUSDCWithAuth} from "./Bridge1024.t.sol";
import {Bridge1024} from "../src/Bridge1024.sol";
import {Pocket1024} from "../src/Pocket1024.sol";
import {Pocket1024Factory} from "../src/Pocket1024Factory.sol";

contract ForgedPocket1024 {
    address public factory;
    address public owner;

    constructor(address factory_, address owner_) {
        factory = factory_;
        owner = owner_;
    }

    function attack(Bridge1024 bridge, MockUSDCWithAuth token, bytes32 receiver) external {
        token.approve(address(bridge), 100e6);
        bridge.stake(1, 100e6, receiver, owner);
    }
}

contract ReentrantNativeOperator {
    Pocket1024 public immutable pocket;
    bool public callbackSucceeded;
    bytes4 public callbackError;

    constructor(Pocket1024 pocket_) {
        pocket = pocket_;
    }

    receive() external payable {
        (bool ok, bytes memory reason) = address(pocket).call(abi.encodeCall(pocket.recoverNative, ()));
        callbackSucceeded = ok;
        if (reason.length >= 4) callbackError = bytes4(reason);
    }
}

contract CallbackPocketToken is MockUSDCWithAuth {
    address public callbackTarget;
    bytes public callbackData;
    bytes4 public callbackError;
    bool public callbackSucceeded;
    bool private armed;
    bool private onApprove;
    address public taxedReceiver;

    function arm(address target, bytes memory data) external {
        _arm(target, data, false);
    }

    function armOnApprove(address target, bytes memory data) external {
        _arm(target, data, true);
    }

    function _arm(address target, bytes memory data, bool onApprove_) private {
        callbackTarget = target;
        callbackData = data;
        armed = true;
        onApprove = onApprove_;
    }

    function tax(address receiver) external {
        taxedReceiver = receiver;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (to == taxedReceiver && from != address(0) && value > 1) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, value);
        }
        if (armed && !onApprove) _callback();
    }

    function approve(address spender, uint256 value) public override returns (bool) {
        bool ok = super.approve(spender, value);
        if (armed && onApprove) _callback();
        return ok;
    }

    function _callback() private {
        armed = false;
        (bool ok, bytes memory result) = callbackTarget.call(callbackData);
        callbackSucceeded = ok;
        if (result.length >= 4) callbackError = bytes4(result);
    }
}

abstract contract Pocket1024Fixture is Test {
    Bridge1024 internal bridge;
    MockUSDCWithAuth internal token;
    Pocket1024Factory internal factory;
    Pocket1024 internal pocket;
    address internal guardian = makeAddr("deposit-guardian");
    address internal operator = makeAddr("deposit-operator");
    address internal recovery = makeAddr("deposit-recovery");
    address internal sweeper = makeAddr("deposit-sweeper");
    address internal attacker = makeAddr("deposit-attacker");
    address internal user;
    uint256 internal userKey;
    bytes32 internal constant HUB = keccak256("1024-hub");
    bytes32 internal constant RECEIVER = keccak256("1024-vault-depositor");

    event Staked(
        bytes32 indexed sourceContract,
        bytes32 indexed targetContract,
        uint64 sourceChainId,
        uint64 targetChainId,
        uint64 blockHeight,
        uint64 rawAmount,
        uint64 amount,
        bytes32 sender,
        bytes32 receiver,
        uint64 nonce
    );

    function setUp() public virtual {
        vm.chainId(8453);
        vm.warp(100_000);
        (user, userKey) = makeAddrAndKey("deposit-user");
        _setup(new MockUSDCWithAuth());
    }

    function _setup(MockUSDCWithAuth asset) internal {
        token = asset;
        bridge = new Bridge1024(guardian, operator, recovery);
        bridge.configure(address(token), HUB, 8453, 91024, 500_000);
        factory = new Pocket1024Factory(address(bridge), RECEIVER, 20e6);
        pocket = Pocket1024(payable(factory.getOrCreatePocket(user)));
    }

    function _sweep(uint64 nonce) internal {
        vm.prank(sweeper);
        pocket.sweep(nonce);
    }

    function _assertUnusedNonce(uint64 nonce) internal view {
        (address owner, uint64 amount, bool refunded) = bridge.stakes(nonce);
        assertEq(owner, address(0));
        assertEq(amount, 0);
        assertFalse(refunded);
    }

    function _auth(uint64 nonce, uint256 amount) internal view returns (Bridge1024.StakeAuthorization memory a) {
        a.from = user;
        a.validAfter = 0;
        a.validBefore = block.timestamp + 1 days;
        a.authNonce = keccak256(
            abi.encode("Bridge1024.stakeWithAuth.v1", uint64(8453), address(bridge), nonce, amount, RECEIVER, user)
        );
        bytes32 hash = keccak256(
            abi.encode(
                token.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                user,
                address(bridge),
                amount,
                a.validAfter,
                a.validBefore,
                a.authNonce
            )
        );
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", token.DOMAIN_SEPARATOR(), hash));
        (a.v, a.r, a.s) = vm.sign(userKey, digest);
    }
}

contract Pocket1024Test is Pocket1024Fixture {
    event Swept(uint64 indexed nonce, uint256 amount);
    event NativeRecovered(address indexed operator, uint256 amount);

    function test_PredictedPocketIsAnInitialized45ByteClone() public view {
        assertEq(address(pocket), factory.predictPocket(user));
        assertEq(address(pocket).code.length, 45);
        assertEq(pocket.owner(), user);
        assertEq(pocket.factory(), address(factory));
        assertEq(factory.ownerOf(address(pocket)), user);
        assertTrue(factory.isPocket(address(pocket)));
    }

    function test_FrontRunningCreationCannotReplaceBeneficiary() public {
        address bob = makeAddr("deposit-bob");
        address predicted = factory.predictPocket(bob);
        // Counterfactual funding still belongs to bob after an attacker creates the pocket.
        token.mint(predicted, 100e6);
        vm.prank(attacker);
        address created = factory.getOrCreatePocket(bob);
        assertEq(created, predicted);
        assertEq(Pocket1024(payable(created)).owner(), bob);
        assertEq(factory.getOrCreatePocket(bob), created);
        vm.prank(attacker);
        vm.expectRevert(Pocket1024.Unauthorized.selector);
        Pocket1024(payable(created)).recoverToken(address(token), 100e6, bob);
        vm.prank(operator);
        Pocket1024(payable(created)).recoverToken(address(token), 100e6, bob);
        assertEq(token.balanceOf(bob), 100e6);
    }

    function test_InitializationCannotBeTakenOverOrRepeated() public {
        Pocket1024 implementation = Pocket1024(payable(factory.implementation()));
        vm.prank(attacker);
        vm.expectRevert(Pocket1024.Unauthorized.selector);
        pocket.initialize(attacker);
        vm.prank(address(factory));
        vm.expectRevert(Pocket1024.AlreadyInitialized.selector);
        pocket.initialize(attacker);
        vm.prank(address(factory));
        vm.expectRevert(Pocket1024.AlreadyInitialized.selector);
        implementation.initialize(attacker);
        assertEq(pocket.owner(), user);
    }

    function test_RejectInvalidFactoryConfigurationAndZeroOwner() public {
        vm.expectRevert(Pocket1024Factory.InvalidOwner.selector);
        factory.getOrCreatePocket(address(0));
        vm.expectRevert(Pocket1024Factory.InvalidConfiguration.selector);
        new Pocket1024Factory(attacker, RECEIVER, 20e6);
        vm.expectRevert(Pocket1024Factory.InvalidConfiguration.selector);
        new Pocket1024Factory(address(bridge), bytes32(0), 20e6);
        vm.expectRevert(Pocket1024Factory.InvalidConfiguration.selector);
        new Pocket1024Factory(address(bridge), RECEIVER, 0);
    }

    function test_NewFactoryCanCreateAndSweepWithoutBridgeAdmission() public {
        vm.prank(attacker);
        Pocket1024Factory other = new Pocket1024Factory(address(bridge), RECEIVER, 20e6);
        vm.prank(attacker);
        Pocket1024 otherPocket = Pocket1024(payable(other.getOrCreatePocket(user)));
        token.mint(address(otherPocket), 100e6);
        vm.prank(sweeper);
        otherPocket.sweep(1);
        assertEq(otherPocket.owner(), user);
        assertEq(other.ownerOf(address(otherPocket)), user);
        assertEq(token.balanceOf(address(otherPocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        (address payer, uint64 amount,) = bridge.stakes(1);
        assertEq(payer, address(otherPocket));
        assertEq(amount, 100e6);
    }

    function test_FactoryDeploymentAcceptsConfiguredBridgeChainId() public {
        // The protocol's configured source ID may differ from the EVM runtime chain ID (8453).
        bridge.configure(address(token), HUB, 12345, 91024, 500_000);
        Pocket1024Factory other = new Pocket1024Factory(address(bridge), RECEIVER, 20e6);
        Pocket1024 otherPocket = Pocket1024(payable(other.getOrCreatePocket(user)));
        token.mint(address(otherPocket), 100e6);
        vm.expectEmit(true, true, false, true, address(bridge));
        emit Staked(
            bytes32(uint256(uint160(address(bridge)))),
            HUB,
            12345,
            91024,
            uint64(block.number),
            100e6,
            99_500_000,
            bytes32(uint256(uint160(user))),
            RECEIVER,
            7
        );
        vm.prank(sweeper);
        otherPocket.sweep(7);
        assertEq(otherPocket.owner(), user);
        assertEq(token.balanceOf(address(otherPocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        (address payer, uint64 amount,) = bridge.stakes(7);
        assertEq(payer, address(otherPocket));
        assertEq(amount, 100e6);
    }

    function testFuzz_ChainIdChangesPreserveExistingAndPrefundedPocketAddresses(
        uint64 configuredChainId,
        uint64 runtimeChainId
    ) public {
        vm.assume(configuredChainId != 0 && configuredChainId != 91024);
        vm.assume(runtimeChainId != 0);
        address bob = makeAddr("chain-id-independent-pocket-owner");
        address predicted = factory.predictPocket(bob);
        token.mint(predicted, 100e6);

        bridge.configure(address(token), HUB, configuredChainId, 91024, 500_000);
        assertEq(factory.predictPocket(user), address(pocket));
        assertEq(factory.predictPocket(bob), predicted);
        vm.chainId(runtimeChainId);
        assertEq(factory.predictPocket(user), address(pocket));
        assertEq(factory.getOrCreatePocket(user), address(pocket));
        assertEq(pocket.owner(), user);
        assertEq(factory.predictPocket(bob), predicted);

        vm.prank(attacker);
        Pocket1024 future = Pocket1024(payable(factory.getOrCreatePocket(bob)));
        assertEq(address(future), predicted);
        assertEq(future.owner(), bob);
        assertEq(factory.ownerOf(predicted), bob);
        vm.prank(sweeper);
        future.sweep(7);
        assertEq(token.balanceOf(predicted), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        (address payer, uint64 amount,) = bridge.stakes(7);
        assertEq(payer, predicted);
        assertEq(amount, 100e6);
    }

    function test_SweepLocksProxyFundsAndEmitsUserIdentity() public {
        token.mint(address(pocket), 100e6);
        bridge.configureGaslessFee(9e6); // The automatic route must NOT add this fee.
        vm.expectEmit(true, true, false, true, address(bridge));
        emit Staked(
            bytes32(uint256(uint160(address(bridge)))),
            HUB,
            8453,
            91024,
            uint64(block.number),
            100e6,
            99_500_000,
            bytes32(uint256(uint160(user))),
            RECEIVER,
            7
        );
        _sweep(7);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.balanceOf(sweeper), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        (address payer, uint64 amount, bool refunded) = bridge.stakes(7);
        assertEq(payer, address(pocket));
        assertEq(amount, 100e6);
        assertFalse(refunded);
    }

    function test_RefundReturnsToPayingPocketAndOperatorCanReturnToOwner() public {
        token.mint(address(pocket), 100e6);
        _sweep(7);
        vm.prank(operator);
        bridge.initiateRefund(7);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(user);
        vm.expectRevert(Bridge1024.Unauthorized.selector);
        bridge.executeRefund(7);
        vm.prank(operator);
        bridge.executeRefund(7);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.balanceOf(sweeper), 0);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        (,, bool refunded) = bridge.stakes(7);
        assertTrue(refunded);
        vm.prank(operator);
        pocket.recoverToken(address(token), 100e6, user);
        assertEq(token.balanceOf(user), 100e6);
        assertEq(token.balanceOf(address(pocket)), 0);
    }

    function test_PublicSweepCannotSpendUserWalletEvenWithApproval() public {
        token.mint(user, 100e6);
        vm.prank(user);
        token.approve(address(bridge), type(uint256).max);
        vm.prank(attacker);
        vm.expectRevert(Pocket1024.InvalidAmount.selector); // Only the proxy balance is considered.
        pocket.sweep(1);
        assertEq(token.balanceOf(user), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
    }

    function testFuzz_AnyCallerCanSweepForTheFixedOwner(address caller) public {
        vm.assume(caller != address(0));
        token.mint(address(pocket), 100e6);
        vm.expectEmit(true, true, false, true, address(bridge));
        emit Staked(
            bytes32(uint256(uint160(address(bridge)))),
            HUB,
            8453,
            91024,
            uint64(block.number),
            100e6,
            99_500_000,
            bytes32(uint256(uint160(user))),
            RECEIVER,
            7
        );
        vm.prank(caller);
        pocket.sweep(7);
        (address refundRecipient, uint64 locked, bool refunded) = bridge.stakes(7);
        assertEq(refundRecipient, address(pocket));
        assertEq(locked, 100e6);
        assertFalse(refunded);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
    }

    function test_PublicCallersCannotSweepTheSameBalanceTwice() public {
        token.mint(address(pocket), 100e6);
        vm.prank(attacker);
        pocket.sweep(7);
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.sweep(8);
        _assertUnusedNonce(8);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.balanceOf(attacker), 0);
        assertEq(token.balanceOf(sweeper), 0);
        (address refundRecipient, uint64 locked,) = bridge.stakes(7);
        assertEq(refundRecipient, address(pocket));
        assertEq(locked, 100e6);
    }

    function test_FakePocketCannotSpendUserOrPocketFundsThroughGenericStake() public {
        ForgedPocket1024 fake = new ForgedPocket1024(address(factory), user);
        assertFalse(factory.isPocket(address(fake)));
        token.mint(user, 100e6);
        token.mint(address(pocket), 100e6);
        vm.prank(user);
        token.approve(address(bridge), 100e6);
        vm.prank(address(pocket));
        token.approve(address(bridge), 100e6);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ERC20InsufficientBalance(address,uint256,uint256)", address(fake), uint256(0), uint256(100e6)
            )
        );
        fake.attack(bridge, token, RECEIVER);
        assertEq(token.balanceOf(user), 100e6);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.allowance(user, address(bridge)), 100e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 100e6);
        _assertUnusedNonce(1);
    }

    function test_MinimumAmountAndCurrentBridgeFeeWithoutPocketCaps() public {
        token.mint(address(pocket), 19e6);
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.sweep(1);
        _assertUnusedNonce(1);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        token.mint(address(pocket), 1e6);
        bytes memory callData = abi.encodeCall(pocket.sweep, (uint64(1)));
        // A later fee change applies at execution, including fees above the former 2 USDC / 5% caps.
        bridge.configureBridgeFee(3e6);
        vm.expectEmit(true, true, false, true, address(bridge));
        emit Staked(
            bytes32(uint256(uint160(address(bridge)))),
            HUB,
            8453,
            91024,
            uint64(block.number),
            20e6,
            17e6,
            bytes32(uint256(uint160(user))),
            RECEIVER,
            1
        );
        vm.expectEmit(true, false, false, true, address(pocket));
        emit Swept(1, 20e6);
        vm.prank(sweeper);
        (bool ok,) = address(pocket).call(callData);
        assertTrue(ok);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 20e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        (address refundRecipient, uint64 locked,) = bridge.stakes(1);
        assertEq(refundRecipient, address(pocket));
        assertEq(locked, 20e6);
    }

    function test_ZeroBridgeFeeSweepsTheFullAmount() public {
        token.mint(address(pocket), 20e6);
        bridge.configureBridgeFee(0);
        vm.expectEmit(true, true, false, true, address(bridge));
        emit Staked(
            bytes32(uint256(uint160(address(bridge)))),
            HUB,
            8453,
            91024,
            uint64(block.number),
            20e6,
            20e6,
            bytes32(uint256(uint160(user))),
            RECEIVER,
            1
        );
        vm.expectEmit(true, false, false, true, address(pocket));
        emit Swept(1, 20e6);
        _sweep(1);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 20e6);
    }

    function test_BridgeStillRejectsFeeConsumingTheEntireDeposit() public {
        token.mint(address(pocket), 20e6);
        for (uint64 fee = 20e6; fee <= 21e6; fee += 1e6) {
            bridge.configureBridgeFee(fee);
            vm.prank(sweeper);
            vm.expectRevert(Bridge1024.FeeExceedsAmount.selector);
            pocket.sweep(1);
        }
        assertEq(token.balanceOf(address(pocket)), 20e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(1);
    }

    function test_SweepCapsAtBridgeLimitAndRemainderUsesNewNonces() public {
        token.mint(address(pocket), 120e6);
        bridge.configureRateLimits(0, 0, 0, 50e6, 0);
        vm.expectEmit(true, false, false, true, address(pocket));
        emit Swept(1, 50e6);
        _sweep(1);
        assertEq(token.balanceOf(address(pocket)), 70e6);
        assertEq(token.balanceOf(address(bridge)), 50e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        (address payer, uint64 amount,) = bridge.stakes(1);
        assertEq(payer, address(pocket));
        assertEq(amount, 50e6);
        vm.prank(sweeper);
        vm.expectRevert(Bridge1024.NonceAlreadyUsed.selector);
        pocket.sweep(1);
        assertEq(token.balanceOf(address(pocket)), 70e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _sweep(2);
        assertEq(token.balanceOf(address(pocket)), 20e6);
        _sweep(3);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 120e6);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
    }

    function test_DustTopUpAboveLimitCannotBlockSweep() public {
        bridge.configureRateLimits(0, 0, 0, 100e6, 0);
        token.mint(address(pocket), 100e6);
        token.mint(attacker, 1);
        vm.prank(attacker);
        token.transfer(address(pocket), 1);
        _sweep(1);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.balanceOf(address(pocket)), 1);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.sweep(2);
        _assertUnusedNonce(2);
    }

    function test_CappedAmountBelowMinimumLeavesFundsAndNonceUntouched() public {
        token.mint(address(pocket), 100e6);
        bridge.configureRateLimits(0, 0, 0, 19e6, 0);
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.sweep(1);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(1);
    }

    function test_FeeConsumingCappedAmountRollsBackSweep() public {
        token.mint(address(pocket), 100e6);
        bridge.configureRateLimits(0, 0, 0, 20e6, 0);
        bridge.configureBridgeFee(20e6);
        vm.prank(sweeper);
        vm.expectRevert(Bridge1024.FeeExceedsAmount.selector);
        pocket.sweep(1);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(1);
    }

    function test_SweepFollowsUpdatedAndDisabledBridgeLimit() public {
        token.mint(address(pocket), 170e6);
        bridge.configureRateLimits(0, 0, 0, 50e6, 0);
        _sweep(1);
        assertEq(token.balanceOf(address(pocket)), 120e6);
        bridge.configureRateLimits(0, 0, 0, 30e6, 0);
        _sweep(2);
        assertEq(token.balanceOf(address(pocket)), 90e6);
        bridge.configureRateLimits(0, 0, 0, 0, 0);
        _sweep(3);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 170e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        (, uint64 lastAmount,) = bridge.stakes(3);
        assertEq(lastAmount, 90e6);
    }

    function test_BalanceAboveUint64CanSweepWithExplicitBridgeLimit() public {
        uint256 balance = uint256(type(uint64).max) + 1;
        token.mint(address(pocket), balance);
        bridge.configureRateLimits(0, 0, 0, 100e6, 0);
        _sweep(1);
        assertEq(token.balanceOf(address(pocket)), balance - 100e6);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
    }

    function testFuzz_CappedSweepConservesFunds(uint64 balance, uint64 limit) public {
        balance = uint64(bound(balance, 20e6, type(uint64).max));
        limit = uint64(bound(limit, 20e6, type(uint64).max));
        token.mint(address(pocket), balance);
        bridge.configureRateLimits(0, 0, 0, limit, 0);
        _sweep(1);
        (address payer, uint64 locked,) = bridge.stakes(1);
        assertEq(payer, address(pocket));
        assertLe(locked, limit);
        assertLe(locked, balance);
        assertTrue(locked == limit || locked == balance);
        assertEq(token.balanceOf(address(pocket)) + token.balanceOf(address(bridge)), balance);
        assertEq(token.balanceOf(address(bridge)), locked);
        assertEq(token.balanceOf(user), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
    }

    function test_DestinationFollowsBridgeAndPocketAddressesStayStable() public {
        address bob = makeAddr("deposit-bob");
        address predicted = factory.predictPocket(bob);
        token.mint(address(pocket), 100e6);
        bytes32 newHub = bytes32(uint256(99));
        bridge.configure(address(token), newHub, 8453, 92024, 500_000);
        assertEq(factory.predictPocket(user), address(pocket));
        assertEq(factory.getOrCreatePocket(user), address(pocket));
        assertEq(factory.predictPocket(bob), predicted);
        assertEq(factory.getOrCreatePocket(bob), predicted);
        vm.expectEmit(true, true, false, true, address(bridge));
        emit Staked(
            bytes32(uint256(uint160(address(bridge)))),
            newHub,
            8453,
            92024,
            uint64(block.number),
            100e6,
            99_500_000,
            bytes32(uint256(uint160(user))),
            RECEIVER,
            1
        );
        _sweep(1);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
    }

    function test_TokenFollowsBridgeAndOperatorCanRecoverPreviousToken() public {
        token.mint(address(pocket), 100e6);
        MockUSDCWithAuth replacement = new MockUSDCWithAuth();
        replacement.mint(address(pocket), 40e6);
        bridge.configure(address(replacement), HUB, 8453, 91024, 500_000);
        _sweep(1);
        assertEq(replacement.balanceOf(address(pocket)), 0);
        assertEq(replacement.balanceOf(address(bridge)), 40e6);
        assertEq(replacement.allowance(address(pocket), address(bridge)), 0);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        assertEq(factory.predictPocket(user), address(pocket));
        vm.prank(operator);
        pocket.recoverToken(address(token), 100e6, user);
        assertEq(token.balanceOf(user), 100e6);
    }

    function test_BridgeFreezeDoesNotBlockOperatorRecovery() public {
        token.mint(address(pocket), 100e6);
        vm.prank(guardian);
        bridge.emergencyFreeze();
        vm.prank(sweeper);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pocket.sweep(1);
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.Unauthorized.selector);
        pocket.recoverToken(address(token), 100e6, user);
        vm.prank(operator);
        pocket.recoverToken(address(token), 100e6, user);
        assertEq(token.balanceOf(user), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        _assertUnusedNonce(1);
    }

    function test_NativeRecoveryAlwaysPaysCurrentOperator() public {
        vm.deal(address(pocket), 1 ether);
        uint256 beforeBalance = operator.balance;
        uint256 ownerBalance = user.balance;
        uint256 callerBalance = sweeper.balance;
        vm.expectEmit(true, false, false, true, address(pocket));
        emit NativeRecovered(operator, 1 ether);
        vm.prank(sweeper);
        pocket.recoverNative();
        assertEq(operator.balance - beforeBalance, 1 ether);
        assertEq(user.balance, ownerBalance);
        assertEq(sweeper.balance, callerBalance);
        assertEq(address(pocket).balance, 0);
    }

    function test_BridgeFreezeRejectsSweepWithoutConsumingFundsOrNonce() public {
        token.mint(address(pocket), 100e6);
        vm.prank(guardian);
        bridge.emergencyFreeze();
        vm.prank(sweeper);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pocket.sweep(7);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(7);
    }

    function test_RecoveryBeforeSweepUsesTheRemainingBalance() public {
        token.mint(address(pocket), 100e6);
        vm.prank(operator);
        pocket.recoverToken(address(token), 80e6, user);
        _sweep(7);
        assertEq(token.balanceOf(user), 80e6);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        (address refundRecipient, uint64 locked,) = bridge.stakes(7);
        assertEq(refundRecipient, address(pocket));
        assertEq(locked, 20e6);
        assertEq(token.balanceOf(address(bridge)), 20e6);
    }

    function test_FullRecoveryBeforeSweepLeavesNonceUnused() public {
        token.mint(address(pocket), 100e6);
        vm.prank(operator);
        pocket.recoverToken(address(token), 100e6, user);
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.sweep(7);
        _assertUnusedNonce(7);
        assertEq(token.balanceOf(user), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
    }

    function test_SweepUsesExecutionBalanceAndLeavesOtherAssetsUntouched() public {
        token.mint(address(pocket), 40e6);
        bytes memory callData = abi.encodeCall(pocket.sweep, (uint64(11)));
        // A later receipt is included even though the sweep calldata was already prepared.
        token.mint(address(pocket), 60e6);
        MockUSDCWithAuth otherToken = new MockUSDCWithAuth();
        otherToken.mint(address(pocket), 25e6);
        vm.deal(address(pocket), 1 ether);
        vm.expectEmit(true, false, false, true, address(pocket));
        emit Swept(11, 100e6);
        vm.prank(sweeper);
        (bool ok,) = address(pocket).call(callData);
        assertTrue(ok);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(otherToken.balanceOf(address(pocket)), 25e6);
        assertEq(address(pocket).balance, 1 ether);
        (address refundRecipient, uint64 locked,) = bridge.stakes(11);
        assertEq(refundRecipient, address(pocket));
        assertEq(locked, 100e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
    }

    function test_FullBalanceAboveUint64RevertsWithoutConsumingFunds() public {
        uint256 amount = uint256(type(uint64).max) + 1;
        token.mint(address(pocket), amount);
        vm.prank(sweeper);
        vm.expectRevert(abi.encodeWithSelector(SafeCast.SafeCastOverflowedUintDowncast.selector, uint8(64), amount));
        pocket.sweep(7);
        assertEq(token.balanceOf(address(pocket)), amount);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(7);
    }

    function test_SameNonceCannotConsumeLaterDepositOrAnotherPocket() public {
        token.mint(address(pocket), 100e6);
        _sweep(7);
        token.mint(address(pocket), 100e6);
        vm.prank(sweeper);
        vm.expectRevert(Bridge1024.NonceAlreadyUsed.selector);
        pocket.sweep(7);
        Pocket1024 other = Pocket1024(payable(factory.getOrCreatePocket(attacker)));
        token.mint(address(other), 100e6);
        vm.prank(sweeper);
        vm.expectRevert(Bridge1024.NonceAlreadyUsed.selector);
        other.sweep(7);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.balanceOf(address(other)), 100e6);
        _sweep(8);
    }

    function test_RuntimeAndInitcodeSizesAreDeployable() public {
        // Coverage uses --ir-minimum, not the optimizer settings used for deployment.
        // Always enforce this check in the normal production-settings test run.
        vm.skip(vm.isContext(VmSafe.ForgeContext.Coverage));
        assertLe(address(bridge).code.length, 24_576);
        assertLe(address(factory).code.length, 24_576);
        assertLe(factory.implementation().code.length, 24_576);
        assertLe(type(Bridge1024).creationCode.length + 512, 49_152);
        assertLe(type(Pocket1024Factory).creationCode.length + 512, 49_152);
    }

    function testFuzz_OneOwnerOnePocket(address beneficiary) public {
        vm.assume(beneficiary != address(0));
        address predicted = factory.predictPocket(beneficiary);
        vm.prank(attacker);
        address first = factory.getOrCreatePocket(beneficiary);
        assertEq(first, predicted);
        assertEq(factory.getOrCreatePocket(beneficiary), first);
        assertEq(Pocket1024(payable(first)).owner(), beneficiary);
    }

    function testFuzz_FundConservationAndUserAttribution(uint64 nonce, uint64 amount) public {
        amount = uint64(bound(amount, 20e6, 1_000_000e6));
        token.mint(address(pocket), amount);
        _sweep(nonce);
        (address refundRecipient, uint64 locked,) = bridge.stakes(nonce);
        assertEq(refundRecipient, address(pocket));
        assertEq(locked, amount);
        assertEq(token.balanceOf(address(bridge)), amount);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
    }
}

contract Pocket1024ConfigurationTest is Pocket1024Fixture {
    event ConfigurationUpdated(bytes32 indexed receiver, uint64 minSweepAmount);
    event BridgeUpdated(address indexed previousBridge, address indexed newBridge);

    function testFuzz_OnlyCurrentBridgeAdminCanConfigure(address caller) public {
        vm.assume(caller != address(this));
        vm.prank(caller);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.configure(keccak256("changed-receiver"), 50e6);
        vm.prank(caller);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.setBridge(address(bridge));
        _assertOriginalConfiguration();
    }

    function test_FactoryDeployerDoesNotGainConfigurationAuthority() public {
        vm.prank(attacker);
        Pocket1024Factory other = new Pocket1024Factory(address(bridge), RECEIVER, 20e6);
        vm.prank(attacker);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        other.configure(RECEIVER, 50e6);
        vm.prank(attacker);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        other.setBridge(address(bridge));
        other.configure(RECEIVER, 50e6);
        assertEq(other.minSweepAmount(), 50e6);
    }

    function test_AllParametersChangeWithoutChangingPocketAddresses() public {
        address bob = makeAddr("future-pocket-owner");
        address predicted = factory.predictPocket(bob);
        address implementation = factory.implementation();
        MockUSDCWithAuth nextToken = new MockUSDCWithAuth();
        Bridge1024 nextBridge = new Bridge1024(guardian, operator, recovery);
        nextBridge.configure(address(nextToken), HUB, 12345, 91024, 1e6);
        bytes32 nextReceiver = keccak256("next-receiver");
        token.mint(address(pocket), 25e6);
        nextToken.mint(address(pocket), 100e6);
        nextToken.mint(predicted, 50e6);

        vm.expectEmit(true, false, false, true, address(factory));
        emit ConfigurationUpdated(nextReceiver, 50e6);
        factory.configure(nextReceiver, 50e6);
        assertEq(factory.bridge(), address(bridge));
        vm.expectEmit(true, true, false, true, address(factory));
        emit BridgeUpdated(address(bridge), address(nextBridge));
        factory.setBridge(address(nextBridge));

        assertEq(factory.bridge(), address(nextBridge));
        assertEq(factory.receiver(), nextReceiver);
        assertEq(factory.minSweepAmount(), 50e6);
        assertEq(factory.implementation(), implementation);
        assertEq(factory.predictPocket(user), address(pocket));
        assertEq(factory.getOrCreatePocket(user), address(pocket));
        assertEq(factory.ownerOf(address(pocket)), user);
        assertEq(pocket.owner(), user);
        assertEq(factory.predictPocket(bob), predicted);
        vm.expectEmit(true, true, false, true, address(nextBridge));
        emit Staked(
            bytes32(uint256(uint160(address(nextBridge)))),
            HUB,
            12345,
            91024,
            uint64(block.number),
            100e6,
            99e6,
            bytes32(uint256(uint160(user))),
            nextReceiver,
            7
        );
        _sweep(7);
        (address payer, uint64 amount,) = nextBridge.stakes(7);
        assertEq(payer, address(pocket));
        assertEq(amount, 100e6);
        assertEq(token.balanceOf(address(pocket)), 25e6);
        assertEq(nextToken.balanceOf(address(pocket)), 0);
        assertEq(nextToken.allowance(address(pocket), address(nextBridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(7);

        vm.prank(attacker);
        Pocket1024 future = Pocket1024(payable(factory.getOrCreatePocket(bob)));
        assertEq(address(future), predicted);
        assertEq(future.owner(), bob);
        vm.prank(sweeper);
        future.sweep(8);
        assertEq(nextToken.balanceOf(address(nextBridge)), 150e6);
        assertEq(nextToken.balanceOf(predicted), 0);
        assertEq(token.balanceOf(address(bridge)), 0);
    }

    function test_ReceiverAndMinimumUpdatesApplyWithoutChangingBridge() public {
        bytes32 nextReceiver = keccak256("next-receiver");
        token.mint(address(pocket), 100e6);
        factory.configure(nextReceiver, 200e6);
        assertEq(factory.bridge(), address(bridge));
        assertEq(bridge.admin(), address(this));
        assertEq(bridge.operator(), operator);
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.sweep(7);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(7);

        factory.configure(nextReceiver, 100e6);
        vm.expectEmit(true, true, false, true, address(bridge));
        emit Staked(
            bytes32(uint256(uint160(address(bridge)))),
            HUB,
            8453,
            91024,
            uint64(block.number),
            100e6,
            99_500_000,
            bytes32(uint256(uint160(user))),
            nextReceiver,
            7
        );
        _sweep(7);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
    }

    function test_InvalidConfigurationLeavesAllParametersUnchanged() public {
        _expectInvalidConfiguration(bytes32(0), 50e6);
        _expectInvalidConfiguration(keccak256("changed-receiver"), 0);
    }

    function test_InvalidBridgeLeavesAllParametersUnchanged() public {
        _expectInvalidBridge(address(0));
        _expectInvalidBridge(attacker);
    }

    function test_TokenConfigurationCanFollowFactoryDeploymentAndBridgeSelection() public {
        Bridge1024 nextBridge = new Bridge1024(guardian, operator, recovery);
        // A bridge does not need its token configured before deploying a factory.
        Pocket1024Factory earlyFactory = new Pocket1024Factory(address(nextBridge), RECEIVER, 20e6);
        Pocket1024 earlyPocket = Pocket1024(payable(earlyFactory.getOrCreatePocket(user)));
        token.mint(address(earlyPocket), 100e6);

        // Selecting a bridge also does not validate its token; sweep still needs a working ERC-20.
        nextBridge.configure(attacker, HUB, 8453, 91024, 500_000);
        factory.setBridge(address(nextBridge));
        token.mint(address(pocket), 50e6);
        vm.prank(sweeper);
        vm.expectRevert();
        pocket.sweep(7);
        assertEq(token.balanceOf(address(pocket)), 50e6);
        (address payer,,) = nextBridge.stakes(7);
        assertEq(payer, address(0));

        nextBridge.configure(address(token), HUB, 8453, 91024, 500_000);
        earlyPocket.sweep(7);
        _sweep(8);
        assertEq(token.balanceOf(address(earlyPocket)), 0);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(nextBridge)), 150e6);
    }

    function test_AdminTransferImmediatelyChangesConfigurationAuthority() public {
        address nextAdmin = makeAddr("next-admin");
        bridge.proposeAdmin(nextAdmin);
        vm.prank(nextAdmin);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.configure(RECEIVER, 50e6);
        vm.prank(nextAdmin);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.setBridge(address(bridge));
        vm.prank(nextAdmin);
        bridge.acceptAdmin();
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.configure(RECEIVER, 50e6);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.setBridge(address(bridge));
        vm.prank(nextAdmin);
        factory.configure(RECEIVER, 50e6);
        vm.prank(nextAdmin);
        factory.setBridge(address(bridge));
        assertEq(factory.minSweepAmount(), 50e6);
    }

    function test_BridgeChangeRequiresOldAdminThenUsesNewAdmin() public {
        address nextAdmin = makeAddr("next-bridge-admin");
        vm.startPrank(nextAdmin);
        Bridge1024 nextBridge = new Bridge1024(guardian, operator, recovery);
        nextBridge.configure(address(token), HUB, 8453, 91024, 500_000);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.setBridge(address(nextBridge));
        vm.stopPrank();
        _assertOriginalConfiguration();

        factory.setBridge(address(nextBridge));
        assertEq(factory.receiver(), RECEIVER);
        assertEq(factory.minSweepAmount(), 20e6);
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.setBridge(address(bridge));
        vm.expectRevert(Pocket1024Factory.Unauthorized.selector);
        factory.configure(RECEIVER, 100e6);
        vm.prank(nextAdmin);
        factory.configure(RECEIVER, 100e6);
        vm.prank(nextAdmin);
        factory.setBridge(address(nextBridge));
        assertEq(factory.bridge(), address(nextBridge));
        assertEq(factory.minSweepAmount(), 100e6);
    }

    function test_BridgeChangeUpdatesRecoveryOperatorAndDestinations() public {
        address nextOperator = makeAddr("next-bridge-operator");
        Bridge1024 nextBridge = new Bridge1024(guardian, nextOperator, recovery);
        nextBridge.configure(address(token), HUB, 8453, 91024, 500_000);
        token.mint(address(pocket), 100e6);
        vm.deal(address(pocket), 1 ether);
        factory.setBridge(address(nextBridge));
        vm.prank(operator);
        vm.expectRevert(Pocket1024.Unauthorized.selector);
        pocket.recoverToken(address(token), 100e6, user);
        vm.prank(nextOperator);
        vm.expectRevert(Pocket1024.InvalidRecipient.selector);
        pocket.recoverToken(address(token), 100e6, address(bridge));

        vm.startPrank(nextOperator);
        pocket.recoverToken(address(token), 40e6, user);
        pocket.recoverToken(address(token), 60e6, address(nextBridge));
        vm.stopPrank();
        vm.prank(operator);
        pocket.recoverNative();
        assertEq(token.balanceOf(user), 40e6);
        assertEq(token.balanceOf(address(nextBridge)), 60e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(nextOperator.balance, 1 ether);
        assertEq(operator.balance, 0);
        assertEq(address(pocket).balance, 0);
    }

    function test_ConfigurationDoesNotInheritBridgePauseOrTimelock() public {
        bridge.activateTimelock();
        vm.prank(guardian);
        bridge.emergencyFreeze();
        factory.configure(RECEIVER, 50e6);
        assertEq(factory.minSweepAmount(), 50e6);
        token.mint(address(pocket), 100e6);
        vm.prank(sweeper);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pocket.sweep(7);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        _assertUnusedNonce(7);
    }

    function _expectInvalidConfiguration(bytes32 receiver_, uint64 minSweepAmount_) private {
        vm.expectRevert(Pocket1024Factory.InvalidConfiguration.selector);
        factory.configure(receiver_, minSweepAmount_);
        _assertOriginalConfiguration();
    }

    function _expectInvalidBridge(address bridge_) private {
        vm.expectRevert(Pocket1024Factory.InvalidConfiguration.selector);
        factory.setBridge(bridge_);
        _assertOriginalConfiguration();
    }

    function _assertOriginalConfiguration() private view {
        assertEq(factory.bridge(), address(bridge));
        assertEq(factory.receiver(), RECEIVER);
        assertEq(factory.minSweepAmount(), 20e6);
    }
}

contract Pocket1024RecoveryTest is Pocket1024Fixture {
    event TokenRecovered(address indexed token, address indexed to, uint256 amount);

    function test_PocketRejectsOrdinaryNativeTransfers() public {
        vm.deal(address(this), 1 ether);
        (bool ok, bytes memory reason) = address(pocket).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(reason.length, 0);
        assertEq(address(pocket).balance, 0);
        assertEq(address(this).balance, 1 ether);

        // Unknown calldata also cannot be used to send native funds through a fallback.
        (ok, reason) = address(pocket).call{value: 1 ether}(hex"12345678");
        assertFalse(ok);
        assertEq(reason.length, 0);
        assertEq(address(pocket).balance, 0);
        assertEq(address(this).balance, 1 ether);
    }

    function test_OwnerCanTriggerPredeploymentNativeRecoveryOnlyToOperator() public {
        address bob = makeAddr("prefunded-otherPocket-owner");
        address predicted = factory.predictPocket(bob);
        assertEq(predicted.code.length, 0);
        vm.deal(address(this), 1 ether);
        (bool ok,) = predicted.call{value: 1 ether}("");
        assertTrue(ok);
        Pocket1024 otherPocket = Pocket1024(payable(factory.getOrCreatePocket(bob)));
        assertEq(address(otherPocket), predicted);
        assertEq(address(otherPocket).balance, 1 ether);
        uint256 beforeBalance = operator.balance;
        uint256 ownerBalance = bob.balance;
        vm.prank(bob);
        otherPocket.recoverNative();
        assertEq(operator.balance - beforeBalance, 1 ether);
        assertEq(bob.balance, ownerBalance);
        assertEq(address(otherPocket).balance, 0);
    }

    function test_TokenRecoveryRejectsAllNonOperatorsIncludingOwnerAndAdmin() public {
        token.mint(address(pocket), 100e6);
        address[6] memory callers = [user, address(this), guardian, recovery, sweeper, attacker];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(Pocket1024.Unauthorized.selector);
            pocket.recoverToken(address(token), 100e6, user);
        }
        assertEq(token.balanceOf(address(pocket)), 100e6);
    }

    function testFuzz_AnyCallerCanRecoverNativeOnlyToCurrentOperator(address caller, uint96 rawAmount) public {
        vm.assume(caller != address(0));
        uint256 amount = bound(rawAmount, 1, 100 ether);
        vm.deal(address(pocket), amount);
        uint256 beforeBalance = operator.balance;
        vm.prank(caller);
        pocket.recoverNative();
        assertEq(operator.balance - beforeBalance, amount);
        assertEq(address(pocket).balance, 0);
    }

    function test_OperatorCanRecoverTokensOnlyToOwnerAndBridge() public {
        token.mint(address(pocket), 100e6);
        vm.expectEmit(true, true, false, true, address(pocket));
        emit TokenRecovered(address(token), user, 40e6);
        vm.prank(operator);
        pocket.recoverToken(address(token), 40e6, user);
        assertEq(token.balanceOf(user), 40e6);
        assertEq(token.balanceOf(address(pocket)), 60e6);

        vm.expectEmit(true, true, false, true, address(pocket));
        emit TokenRecovered(address(token), address(bridge), 60e6);
        vm.recordLogs();
        vm.prank(operator);
        pocket.recoverToken(address(token), 60e6, address(bridge));
        // Only ERC-20 Transfer and Pocket TokenRecovered are emitted; no bridge Staked event.
        assertEq(vm.getRecordedLogs().length, 2);
        assertEq(token.balanceOf(address(bridge)), 60e6);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(operator), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(1);
    }

    function test_OperatorCannotRecoverToZeroOrUnrelatedAddresses() public {
        token.mint(address(pocket), 100e6);
        address[6] memory recipients =
            [address(0), operator, attacker, address(this), address(factory), address(pocket)];
        for (uint256 i; i < recipients.length; ++i) {
            vm.prank(operator);
            vm.expectRevert(Pocket1024.InvalidRecipient.selector);
            pocket.recoverToken(address(token), 100e6, recipients[i]);
        }
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
    }

    function testFuzz_OperatorCannotChooseOtherRecoveryRecipients(address to) public {
        vm.assume(to != user && to != address(bridge));
        token.mint(address(pocket), 100e6);
        vm.prank(operator);
        vm.expectRevert(Pocket1024.InvalidRecipient.selector);
        pocket.recoverToken(address(token), 100e6, to);
        assertEq(token.balanceOf(address(pocket)), 100e6);
    }

    function test_OperatorRotationImmediatelyUpdatesRecoveryAuthority() public {
        token.mint(address(pocket), 100e6);
        vm.deal(address(pocket), 1 ether);
        address replacement = makeAddr("replacement-operator");
        bridge.setOperator(replacement);
        vm.prank(operator);
        vm.expectRevert(Pocket1024.Unauthorized.selector);
        pocket.recoverToken(address(token), 100e6, user);
        vm.prank(replacement);
        pocket.recoverToken(address(token), 100e6, user);
        uint256 beforeBalance = replacement.balance;
        uint256 oldOperatorBalance = operator.balance;
        uint256 ownerBalance = user.balance;
        // Even the previous operator may trigger recovery, but only the new one receives funds.
        vm.prank(operator);
        pocket.recoverNative();
        assertEq(token.balanceOf(user), 100e6);
        assertEq(replacement.balance - beforeBalance, 1 ether);
        assertEq(operator.balance, oldOperatorBalance);
        assertEq(user.balance, ownerBalance);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(address(pocket).balance, 0);
    }

    function test_ImplementationRecoveryPreservesPermissionsAndDestinations() public {
        Pocket1024 implementation = Pocket1024(payable(factory.implementation()));
        token.mint(address(implementation), 100e6);
        vm.deal(address(implementation), 1 ether);
        assertEq(implementation.owner(), address(0));

        vm.prank(attacker);
        vm.expectRevert(Pocket1024.Unauthorized.selector);
        implementation.recoverToken(address(token), 100e6, address(bridge));
        vm.prank(operator);
        vm.expectRevert(Pocket1024.InvalidRecipient.selector);
        implementation.recoverToken(address(token), 100e6, address(0));
        vm.prank(operator);
        vm.expectRevert(Pocket1024.InvalidRecipient.selector);
        implementation.recoverToken(address(token), 100e6, user);
        assertEq(token.balanceOf(address(implementation)), 100e6);

        vm.prank(operator);
        implementation.recoverToken(address(token), 100e6, address(bridge));
        assertEq(token.balanceOf(address(implementation)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.balanceOf(operator), 0);
        assertEq(token.balanceOf(user), 0);

        uint256 operatorBalance = operator.balance;
        uint256 callerBalance = attacker.balance;
        vm.prank(attacker);
        implementation.recoverNative();
        assertEq(address(implementation).balance, 0);
        assertEq(operator.balance - operatorBalance, 1 ether);
        assertEq(attacker.balance, callerBalance);
        assertEq(implementation.owner(), address(0));
        assertEq(pocket.owner(), user);
    }

    function test_ZeroRecoveryAmountIsRejected() public {
        token.mint(address(pocket), 100e6);
        vm.prank(operator);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.recoverToken(address(token), 0, user);
        vm.prank(operator);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.recoverNative();
        assertEq(token.balanceOf(address(pocket)), 100e6);
    }

    function test_RejectingNativeOperatorLeavesFundsInPocket() public {
        // Use the bridge's rejecting receive function to model an operator that cannot accept ETH.
        bridge.setOperator(address(bridge));
        vm.deal(address(pocket), 1 ether);
        vm.prank(attacker);
        vm.expectRevert(Pocket1024.NativeTransferFailed.selector);
        pocket.recoverNative();
        assertEq(address(pocket).balance, 1 ether);
        assertEq(address(bridge).balance, 0);
    }

    function test_NativeOperatorCannotReenterRecoveryWhileReceivingFunds() public {
        ReentrantNativeOperator receiver = new ReentrantNativeOperator(pocket);
        bridge.setOperator(address(receiver));
        vm.deal(address(pocket), 1 ether);
        vm.prank(attacker);
        pocket.recoverNative();
        assertFalse(receiver.callbackSucceeded());
        assertEq(receiver.callbackError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(address(receiver).balance, 1 ether);
        assertEq(address(pocket).balance, 0);
    }
}

contract Pocket1024GovernanceTest is Pocket1024Fixture {
    function test_ActiveBridgeTimelockDoesNotRequireFactoryAdmission() public {
        bridge.activateTimelock();
        vm.startPrank(attacker);
        Pocket1024Factory other = new Pocket1024Factory(address(bridge), RECEIVER, 20e6);
        Pocket1024 otherPocket = Pocket1024(payable(other.getOrCreatePocket(user)));
        vm.stopPrank();
        token.mint(address(otherPocket), 20e6);
        vm.prank(sweeper);
        otherPocket.sweep(1);
        assertEq(token.balanceOf(address(bridge)), 20e6);
        assertEq(token.balanceOf(address(otherPocket)), 0);
        (address payer, uint64 amount,) = bridge.stakes(1);
        assertEq(payer, address(otherPocket));
        assertEq(amount, 20e6);
    }
}

contract Pocket1024BridgeTest is Pocket1024Fixture {
    function testFuzz_NonceSharedAcrossAllThreeDepositEntries(uint64 nonce, uint8 firstEntry) public {
        firstEntry = uint8(bound(firstEntry, 0, 2));
        token.mint(user, 100e6);
        token.mint(address(pocket), 100e6);
        vm.prank(user);
        token.approve(address(bridge), 100e6);
        bridge.configureGaslessFee(50_000);
        Bridge1024.StakeAuthorization memory auth = _auth(nonce, 100e6);
        if (firstEntry == 0) {
            vm.prank(user);
            bridge.stake(nonce, 100e6, RECEIVER);
        } else if (firstEntry == 1) {
            bridge.stakeWithAuthorization(nonce, 100e6, RECEIVER, auth);
        } else {
            _sweep(nonce);
        }

        // Add a new receipt so every replay attempt has an eligible full balance to sweep.
        token.mint(address(pocket), 20e6);
        // Reusing an accepted nonce must fail through every entry, with no extra debit.
        vm.prank(sweeper);
        vm.expectRevert(Bridge1024.NonceAlreadyUsed.selector);
        pocket.sweep(nonce);
        vm.prank(user);
        vm.expectRevert(Bridge1024.NonceAlreadyUsed.selector);
        bridge.stake(nonce, 100e6, RECEIVER);
        vm.expectRevert(Bridge1024.NonceAlreadyUsed.selector);
        bridge.stakeWithAuthorization(nonce, 100e6, RECEIVER, auth);
        (address payer, uint64 amount, bool refunded) = bridge.stakes(nonce);
        assertEq(payer, firstEntry == 2 ? address(pocket) : user);
        assertEq(amount, 100e6);
        assertFalse(refunded);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.balanceOf(user), firstEntry == 2 ? 100e6 : 0);
        assertEq(token.balanceOf(address(pocket)), firstEntry == 2 ? 20e6 : 120e6);
    }

    function test_RefundedNonceStaysConsumed() public {
        token.mint(address(pocket), 100e6);
        _sweep(7);
        vm.prank(operator);
        bridge.initiateRefund(7);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(operator);
        bridge.executeRefund(7);
        vm.prank(sweeper);
        vm.expectRevert(Bridge1024.NonceAlreadyUsed.selector);
        pocket.sweep(7);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.balanceOf(user), 0);
    }

    function test_RefundedBalanceCanBeSweptAgainWithANewNonce() public {
        token.mint(address(pocket), 100e6);
        _sweep(7);
        vm.prank(operator);
        bridge.initiateRefund(7);
        vm.warp(block.timestamp + bridge.REFUND_DELAY());
        vm.prank(operator);
        bridge.executeRefund(7);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        _sweep(8);
        assertEq(token.balanceOf(address(pocket)), 0);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        (,, bool refunded) = bridge.stakes(7);
        assertTrue(refunded);
        (address payer, uint64 amount, bool newRefunded) = bridge.stakes(8);
        assertEq(payer, address(pocket));
        assertEq(amount, 100e6);
        assertFalse(newRefunded);
    }

    function test_SeparateBridgeInstancesHaveIndependentStakeNonces() public {
        Bridge1024 other = new Bridge1024(guardian, operator, recovery);
        other.configure(address(token), HUB, 8453, 91024, 500_000);
        token.mint(user, 100e6);
        vm.startPrank(user);
        token.approve(address(other), 100e6);
        other.stake(7, 100e6, RECEIVER);
        vm.stopPrank();
        token.mint(address(pocket), 100e6);
        // Source-side protection is local to each bridge; this does not prove Hub settlement.
        _sweep(7);
        assertEq(token.balanceOf(address(other)), 100e6);
        assertEq(token.balanceOf(address(bridge)), 100e6);
    }

    function test_SignedAuthorizationCannotBeReplayedOnAnotherBridge() public {
        Bridge1024 other = new Bridge1024(guardian, operator, recovery);
        other.configure(address(token), HUB, 8453, 91024, 500_000);
        other.configureGaslessFee(50_000);
        Bridge1024.StakeAuthorization memory auth = _auth(7, 100e6);
        token.mint(user, 100e6);
        vm.expectRevert(Bridge1024.AuthBindingMismatch.selector);
        other.stakeWithAuthorization(7, 100e6, RECEIVER, auth);
        assertEq(token.balanceOf(user), 100e6);
        assertEq(token.balanceOf(address(other)), 0);
    }

    function test_PocketSweepPreservesOrdinaryUnlocks() public {
        token.mint(address(pocket), 100e6);
        _sweep(7);
        // The ordinary bridge withdrawal path remains available after a Pocket sweep.
        bridge.addRelayer(sweeper);
        token.mint(address(bridge), 10e6);
        Bridge1024.BridgeEventData memory ev = Bridge1024.BridgeEventData({
            sourceContract: HUB,
            targetContract: bytes32(uint256(uint160(address(bridge)))),
            sourceChainId: 91024,
            targetChainId: 8453,
            blockHeight: 1,
            rawAmount: 10e6,
            amount: 10e6,
            sender: RECEIVER,
            receiver: bytes32(uint256(uint160(user))),
            nonce: 90
        });
        vm.prank(sweeper);
        bridge.confirmEvent(ev);
        assertEq(token.balanceOf(user), 10e6);
    }

    function test_OrdinaryAndSignedDepositsWorkAfterConfiguration() public {
        // Ordinary entries use normal bridge configuration, independently of Pocket factories.
        token.mint(user, 200e6);
        vm.startPrank(user);
        token.approve(address(bridge), 100e6);
        bridge.stake(1, 100e6, RECEIVER);
        vm.stopPrank();
        bridge.configureGaslessFee(50_000);
        Bridge1024.StakeAuthorization memory auth = _auth(2, 100e6);
        bridge.stakeWithAuthorization(2, 100e6, RECEIVER, auth);
        (address first, uint64 firstAmount,) = bridge.stakes(1);
        (address second, uint64 secondAmount,) = bridge.stakes(2);
        assertEq(first, user);
        assertEq(second, user);
        assertEq(firstAmount + secondAmount, 200e6);
        assertEq(token.balanceOf(address(bridge)), 200e6);
    }
}

contract Pocket1024AdversarialTest is Pocket1024Fixture {
    CallbackPocketToken internal hostile;

    function setUp() public override {
        vm.chainId(8453);
        vm.warp(100_000);
        (user, userKey) = makeAddrAndKey("deposit-user");
        hostile = new CallbackPocketToken();
        _setup(hostile);
    }

    function test_TokenCallbackCannotReenterBridge() public {
        token.mint(address(pocket), 100e6);
        hostile.arm(
            address(bridge),
            abi.encodeWithSignature("stake(uint64,uint256,bytes32)", uint64(2), uint256(20e6), RECEIVER)
        );
        _sweep(1);
        assertFalse(hostile.callbackSucceeded());
        assertEq(hostile.callbackError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        _assertUnusedNonce(2);
    }

    function test_AdminCallbackCannotChangeReceiverOfCurrentSweep() public {
        bytes32 nextReceiver = keccak256("callback-receiver");
        bridge.proposeAdmin(address(hostile));
        vm.prank(address(hostile));
        bridge.acceptAdmin();
        token.mint(address(pocket), 100e6);
        hostile.armOnApprove(address(factory), abi.encodeCall(factory.configure, (nextReceiver, uint64(200e6))));
        vm.expectEmit(true, true, false, true, address(bridge));
        emit Staked(
            bytes32(uint256(uint160(address(bridge)))),
            HUB,
            8453,
            91024,
            uint64(block.number),
            100e6,
            99_500_000,
            bytes32(uint256(uint160(user))),
            RECEIVER,
            7
        );
        _sweep(7);
        assertTrue(hostile.callbackSucceeded());
        assertEq(factory.bridge(), address(bridge));
        assertEq(factory.receiver(), nextReceiver);
        assertEq(factory.minSweepAmount(), 200e6);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        token.mint(address(pocket), 100e6);
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.InvalidAmount.selector);
        pocket.sweep(8);
    }

    function test_AdminCallbackCannotChangeBridgeOfCurrentSweep() public {
        Bridge1024 nextBridge = new Bridge1024(guardian, operator, recovery);
        nextBridge.configure(address(token), HUB, 8453, 91024, 500_000);
        bridge.proposeAdmin(address(hostile));
        vm.prank(address(hostile));
        bridge.acceptAdmin();
        token.mint(address(pocket), 100e6);
        hostile.armOnApprove(address(factory), abi.encodeCall(factory.setBridge, (address(nextBridge))));
        _sweep(7);
        assertTrue(hostile.callbackSucceeded());
        assertEq(factory.bridge(), address(nextBridge));
        assertEq(factory.receiver(), RECEIVER);
        assertEq(factory.minSweepAmount(), 20e6);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.balanceOf(address(nextBridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        assertEq(token.allowance(address(pocket), address(nextBridge)), 0);

        token.mint(address(pocket), 100e6);
        _sweep(8);
        assertEq(token.balanceOf(address(bridge)), 100e6);
        assertEq(token.balanceOf(address(nextBridge)), 100e6);
        assertEq(token.allowance(address(pocket), address(nextBridge)), 0);
        (address payer, uint64 amount,) = nextBridge.stakes(8);
        assertEq(payer, address(pocket));
        assertEq(amount, 100e6);
        _assertUnusedNonce(8);
    }

    function test_TokenCallbackCannotRecoverFromPocketDuringSweep() public {
        // Give the callback contract genuine operator authority, so the guard is what must stop it.
        bridge.setOperator(address(hostile));
        token.mint(address(pocket), 100e6);
        hostile.arm(address(pocket), abi.encodeCall(pocket.recoverToken, (address(token), uint256(20e6), user)));
        _sweep(1);
        assertFalse(hostile.callbackSucceeded());
        assertEq(hostile.callbackError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(token.balanceOf(address(bridge)), 100e6);
    }

    function test_NonExactTokenReceiptRollsBackEntireSweep() public {
        token.mint(address(pocket), 100e6);
        hostile.tax(address(bridge));
        vm.prank(sweeper);
        vm.expectRevert(Pocket1024.UnexpectedReceivedAmount.selector);
        pocket.sweep(1);
        assertEq(token.balanceOf(address(pocket)), 100e6);
        assertEq(token.balanceOf(address(bridge)), 0);
        assertEq(token.allowance(address(pocket), address(bridge)), 0);
        _assertUnusedNonce(1);
    }
}
