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
import {SortTokens} from "@uniswap/v4-core/test/utils/SortTokens.sol";
import {HookMiner} from "v4-periphery/src/utils/HookMiner.sol";

import {CSMM} from "../src/csmm.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

contract CSMMTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    CSMM public hook;
    MockERC20 public token0;
    MockERC20 public token1;
    PoolKey poolKey;
    uint160 initSqrtPriceX96;

    // Users
    address payable alice = payable(makeAddr("alice"));
    address payable bob = payable(makeAddr("bob"));

    event HookSwap(
        bytes32 indexed id,
        address indexed sender,
        int128 amount0,
        int128 amount1,
        uint128 hookLPfeeAmount0,
        uint128 hookLPfeeAmount1
    );

    event HookModifyLiquidity(
        bytes32 indexed id,
        address indexed sender,
        int128 amount0,
        int128 amount1
    );

    function setUp() public {
        deployFreshManagerAndRouters();
        
        // Deploy tokens
        token0 = new MockERC20("Token0", "T0", 18);
        token1 = new MockERC20("Token1", "T1", 18);

        // Mine a valid hook address for CSMM
        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG |
            Hooks.BEFORE_SWAP_FLAG |
            Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
        );
        (address hookAddress, bytes32 salt) = HookMiner.find(
            address(this),
            flags,
            type(CSMM).creationCode,
            abi.encode(manager)
        );
        
        // Deploy CSMM hook using CREATE2 with the mined salt
        hook = new CSMM{salt: salt}(manager);

        // Create pool key
        (Currency currency0, Currency currency1) = SortTokens.sort(token0, token1);
        poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 0, // Must be 0 for CSMM
            tickSpacing: 60,
            hooks: IHooks(hookAddress)
        });

        // Initialize pool at 1:1 price
        initSqrtPriceX96 = uint160(TickMath.getSqrtPriceAtTick(0));
        manager.initialize(poolKey, initSqrtPriceX96);

        // Give users some tokens
        token0.mint(alice, 100 ether);
        token1.mint(alice, 100 ether);
        token0.mint(bob, 100 ether);
        token1.mint(bob, 100 ether);
        
        // Approve tokens to swap router
        vm.startPrank(alice);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
        
        vm.startPrank(bob);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function test_hookPermissions() public view {
        Hooks.Permissions memory permissions = hook.getHookPermissions();
        assertEq(permissions.beforeInitialize, false);
        assertEq(permissions.afterInitialize, false);
        assertEq(permissions.beforeAddLiquidity, true);
        assertEq(permissions.afterAddLiquidity, false);
        assertEq(permissions.beforeRemoveLiquidity, false);
        assertEq(permissions.afterRemoveLiquidity, false);
        assertEq(permissions.beforeSwap, true);
        assertEq(permissions.afterSwap, false);
        assertEq(permissions.beforeDonate, false);
        assertEq(permissions.afterDonate, false);
        assertEq(permissions.beforeSwapReturnDelta, true);
        assertEq(permissions.afterSwapReturnDelta, false);
        assertEq(permissions.afterAddLiquidityReturnDelta, false);
        assertEq(permissions.afterRemoveLiquidityReturnDelta, false);
    }

    function test_addLiquidity() public {
        uint256 amountEach = 10 ether;
        
        uint256 aliceToken0Before = token0.balanceOf(alice);
        uint256 aliceToken1Before = token1.balanceOf(alice);
        
        vm.startPrank(alice);
        vm.expectEmit(true, true, true, true);
        emit HookModifyLiquidity(
            PoolId.unwrap(poolKey.toId()),
            address(this),
            int128(uint128(amountEach)),
            int128(uint128(amountEach))
        );
        
        hook.addLiquidity(poolKey, amountEach);
        vm.stopPrank();
        
        uint256 aliceToken0After = token0.balanceOf(alice);
        uint256 aliceToken1After = token1.balanceOf(alice);
        
        assertEq(aliceToken0Before - aliceToken0After, amountEach);
        assertEq(aliceToken1Before - aliceToken1After, amountEach);
    }

    function test_swap_exactInput_token0ForToken1() public {
        // Add liquidity first
        vm.startPrank(alice);
        hook.addLiquidity(poolKey, 50 ether);
        vm.stopPrank();
        
        uint256 swapAmount = 10 ether;
        uint256 aliceToken0Before = token0.balanceOf(alice);
        uint256 aliceToken1Before = token1.balanceOf(alice);
        
        vm.startPrank(bob);
        vm.expectEmit(true, true, true, true);
        emit HookSwap(
            PoolId.unwrap(poolKey.toId()),
            bob,
            -int128(uint128(swapAmount)),
            int128(uint128(swapAmount)),
            0,
            0
        );
        
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true, // token0 for token1
                amountSpecified: -int256(swapAmount), // exact input
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        uint256 aliceToken0After = token0.balanceOf(alice);
        uint256 aliceToken1After = token1.balanceOf(alice);
        uint256 bobToken0After = token0.balanceOf(bob);
        uint256 bobToken1After = token1.balanceOf(bob);
        
        // Bob should have given up swapAmount of token0 and received swapAmount of token1 (1:1)
        assertEq(bobToken0After, 100 ether - swapAmount);
        assertEq(bobToken1After, 100 ether + swapAmount);
    }

    function test_swap_exactInput_token1ForToken0() public {
        // Add liquidity first
        vm.startPrank(alice);
        hook.addLiquidity(poolKey, 50 ether);
        vm.stopPrank();
        
        uint256 swapAmount = 10 ether;
        uint256 aliceToken0Before = token0.balanceOf(alice);
        uint256 aliceToken1Before = token1.balanceOf(alice);
        
        vm.startPrank(bob);
        vm.expectEmit(true, true, true, true);
        emit HookSwap(
            PoolId.unwrap(poolKey.toId()),
            bob,
            int128(uint128(swapAmount)),
            -int128(uint128(swapAmount)),
            0,
            0
        );
        
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false, // token1 for token0
                amountSpecified: -int256(swapAmount), // exact input
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        uint256 aliceToken0After = token0.balanceOf(alice);
        uint256 aliceToken1After = token1.balanceOf(alice);
        uint256 bobToken0After = token0.balanceOf(bob);
        uint256 bobToken1After = token1.balanceOf(bob);
        
        // Bob should have given up swapAmount of token1 and received swapAmount of token0 (1:1)
        assertEq(bobToken0After, 100 ether + swapAmount);
        assertEq(bobToken1After, 100 ether - swapAmount);
    }

    function test_swap_exactOutput_token0ForToken1() public {
        // Add liquidity first
        vm.startPrank(alice);
        hook.addLiquidity(poolKey, 50 ether);
        vm.stopPrank();
        
        uint256 desiredOutput = 10 ether;
        uint256 aliceToken0Before = token0.balanceOf(alice);
        uint256 aliceToken1Before = token1.balanceOf(alice);
        
        vm.startPrank(bob);
        vm.expectEmit(true, true, true, true);
        emit HookSwap(
            PoolId.unwrap(poolKey.toId()),
            bob,
            -int128(uint128(desiredOutput)),
            int128(uint128(desiredOutput)),
            0,
            0
        );
        
        PoolSwapTest.TestSettings memory testSettings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true, // token0 for token1
                amountSpecified: int256(desiredOutput), // exact output
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            testSettings,
            ""
        );
        vm.stopPrank();
        
        uint256 aliceToken0After = token0.balanceOf(alice);
        uint256 aliceToken1After = token1.balanceOf(alice);
        uint256 bobToken0After = token0.balanceOf(bob);
        uint256 bobToken1After = token1.balanceOf(bob);
        
        // Bob should have given up desiredOutput of token0 and received desiredOutput of token1 (1:1)
        assertEq(bobToken0After, 100 ether - desiredOutput);
        assertEq(bobToken1After, 100 ether + desiredOutput);
    }

    function test_revertAddLiquidityThroughPoolManager() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeAddLiquidity.selector,
                abi.encodeWithSelector(CSMM.AddLiquidityThroughHook.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );

        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: 1000e18, salt: bytes32(0)}),
            ""
        );
    }
}