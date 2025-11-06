// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {WETH} from "solmate/src/tokens/WETH.sol";
import {HookMiner} from "v4-periphery/src/utils/HookMiner.sol";

import {InternalSwapPool} from "../src/InternalSwapPool.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

contract InternalSwapPoolTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    InternalSwapPool public hook;
    MockERC20 public token;
    WETH public weth;
    PoolKey poolKey;
    uint160 initSqrtPriceX96;

    // Users
    address payable alice = payable(makeAddr("alice"));
    address payable bob = payable(makeAddr("bob"));
    address payable lp = payable(makeAddr("lp"));

    function setUp() public {
        deployFreshManagerAndRouters();
        
        // Deploy tokens
        token = new MockERC20("Token", "TOK", 18);
        weth = new WETH();

        // Mine a valid hook address for InternalSwapPool
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG |
            Hooks.AFTER_SWAP_FLAG |
            Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG |
            Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        (address hookAddress, bytes32 salt) = HookMiner.find(
            address(this),
            flags,
            type(InternalSwapPool).creationCode,
            abi.encode(address(manager), address(weth))
        );
        
        // Deploy InternalSwapPool hook using CREATE2 with the mined salt
        hook = new InternalSwapPool{salt: salt}(address(manager), address(weth));

        // Create pool key (ETH/TOKEN)
        poolKey = PoolKey({
            currency0: Currency.wrap(address(weth)),
            currency1: Currency.wrap(address(token)),
            fee: 3000, // 0.3%
            tickSpacing: 60,
            hooks: IHooks(hookAddress)
        });

        // Initialize pool at 1:1 price
        initSqrtPriceX96 = uint160(TickMath.getSqrtPriceAtTick(0));
        manager.initialize(poolKey, initSqrtPriceX96);

        // Give users some tokens and ETH
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        vm.deal(lp, 100 ether);
        
        token.mint(alice, 100 ether);
        token.mint(bob, 100 ether);
        token.mint(lp, 100 ether);
        
        // Approve tokens to swap router
        vm.startPrank(alice);
        token.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
        
        vm.startPrank(bob);
        token.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
        
        vm.startPrank(lp);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);
        vm.stopPrank();
        
        // Add initial liquidity
        _addLiquidity();
    }

    function test_hookPermissions() public view {
        Hooks.Permissions memory permissions = hook.getHookPermissions();
        assertEq(permissions.beforeInitialize, false);
        assertEq(permissions.afterInitialize, false);
        assertEq(permissions.beforeAddLiquidity, false);
        assertEq(permissions.afterAddLiquidity, false);
        assertEq(permissions.beforeRemoveLiquidity, false);
        assertEq(permissions.afterRemoveLiquidity, false);
        assertEq(permissions.beforeSwap, true);
        assertEq(permissions.afterSwap, true);
        assertEq(permissions.beforeDonate, false);
        assertEq(permissions.afterDonate, false);
        assertEq(permissions.beforeSwapReturnDelta, true);
        assertEq(permissions.afterSwapReturnDelta, true);
        assertEq(permissions.afterAddLiquidityReturnDelta, false);
        assertEq(permissions.afterRemoveLiquidityReturnDelta, false);
    }

    function test_nativeToken() public view {
        assertEq(hook.nativeToken(), address(weth));
    }

    function test_depositFees() public {
        uint256 amount0 = 1 ether;
        uint256 amount1 = 2 ether;
        
        InternalSwapPool.ClaimableFees memory feesBefore = hook.poolFees(poolKey);
        assertEq(feesBefore.amount0, 0);
        assertEq(feesBefore.amount1, 0);
        
        hook.depositFees(poolKey, amount0, amount1);
        
        InternalSwapPool.ClaimableFees memory feesAfter = hook.poolFees(poolKey);
        assertEq(feesAfter.amount0, amount0);
        assertEq(feesAfter.amount1, amount1);
    }

    function test_swap_ETHForToken_exactInput() public {
        uint256 swapAmount = 1 ether;
        
        uint256 aliceEthBefore = alice.balance;
        uint256 aliceTokenBefore = token.balanceOf(alice);
        
        vm.startPrank(alice);
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap{value: swapAmount}(
            poolKey,
            SwapParams({
                zeroForOne: true, // ETH for token
                amountSpecified: -int256(swapAmount), // exact input
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        uint256 aliceEthAfter = alice.balance;
        uint256 aliceTokenAfter = token.balanceOf(alice);
        
        // Alice should have spent swapAmount ETH and received approximately swapAmount tokens (minus fees)
        assertEq(aliceEthBefore - aliceEthAfter, swapAmount);
        assertGt(aliceTokenAfter - aliceTokenBefore, 0);
        assertLt(aliceTokenAfter - aliceTokenBefore, swapAmount); // Less due to fees
    }

    function test_swap_TokenForETH_exactInput() public {
        uint256 swapAmount = 1 ether;
        
        uint256 aliceEthBefore = alice.balance;
        uint256 aliceTokenBefore = token.balanceOf(alice);
        
        vm.startPrank(alice);
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false, // token for ETH
                amountSpecified: -int256(swapAmount), // exact input
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        uint256 aliceEthAfter = alice.balance;
        uint256 aliceTokenAfter = token.balanceOf(alice);
        
        // Alice should have spent swapAmount tokens and received approximately swapAmount ETH (minus fees)
        assertEq(aliceTokenBefore - aliceTokenAfter, swapAmount);
        assertGt(aliceEthAfter - aliceEthBefore, 0);
        assertLt(aliceEthAfter - aliceEthBefore, swapAmount); // Less due to fees
    }

    function test_swap_ETHForToken_exactOutput() public {
        uint256 desiredOutput = 1 ether;
        
        uint256 aliceEthBefore = alice.balance;
        uint256 aliceTokenBefore = token.balanceOf(alice);
        
        vm.startPrank(alice);
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap{value: 2 ether}(
            poolKey,
            SwapParams({
                zeroForOne: true, // ETH for token
                amountSpecified: int256(desiredOutput), // exact output
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        uint256 aliceEthAfter = alice.balance;
        uint256 aliceTokenAfter = token.balanceOf(alice);
        
        // Alice should have received desiredOutput tokens and spent approximately desiredOutput ETH (plus fees)
        assertEq(aliceTokenAfter - aliceTokenBefore, desiredOutput);
        assertGt(aliceEthBefore - aliceEthAfter, desiredOutput); // More due to fees
    }

    function test_swap_TokenForETH_exactOutput() public {
        uint256 desiredOutput = 1 ether;
        
        uint256 aliceEthBefore = alice.balance;
        uint256 aliceTokenBefore = token.balanceOf(alice);
        
        vm.startPrank(alice);
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false, // token for ETH
                amountSpecified: int256(desiredOutput), // exact output
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        uint256 aliceEthAfter = alice.balance;
        uint256 aliceTokenAfter = token.balanceOf(alice);
        
        // Alice should have received desiredOutput ETH and spent approximately desiredOutput tokens (plus fees)
        assertEq(aliceEthAfter - aliceEthBefore, desiredOutput);
        assertGt(aliceTokenBefore - aliceTokenAfter, desiredOutput); // More due to fees
    }

    function test_feeAccumulation() public {
        // Perform multiple swaps to accumulate fees
        vm.startPrank(alice);
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        
        // Swap ETH for tokens
        swapRouter.swap{value: 1 ether}(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(1 ether),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            testSettings,
            ""
        );
        
        // Swap tokens for ETH
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -int256(1 ether),
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        // Check that fees have been accumulated
        InternalSwapPool.ClaimableFees memory fees = hook.poolFees(poolKey);
        assertGt(fees.amount0, 0); // ETH fees
        assertGt(fees.amount1, 0); // Token fees
    }

    function test_distributeFees() public {
        // First accumulate some fees
        vm.startPrank(alice);
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        
        swapRouter.swap{value: 1 ether}(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(1 ether),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        // Manually deposit enough fees to exceed the donation threshold
        hook.depositFees(poolKey, 1 ether, 0);
        
        // Perform another swap to trigger fee distribution
        vm.startPrank(bob);
        swapRouter.swap{value: 1 ether}(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(1 ether),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        // Check that some fees have been distributed (reduced)
        InternalSwapPool.ClaimableFees memory feesAfter = hook.poolFees(poolKey);
        assertLt(feesAfter.amount0, 1 ether); // Some ETH fees should have been distributed
    }

    function _addLiquidity() internal {
        vm.startPrank(lp);
        modifyLiquidityRouter.modifyLiquidity{value: 50 ether}(
            poolKey,
            ModifyLiquidityParams({
                tickLower: -60,
                tickUpper: 60,
                liquidityDelta: 1000e18,
                salt: bytes32(0)
            }),
            ""
        );
        vm.stopPrank();
    }
}