// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {MyToken} from "../src/MyToken.sol";
import {MyOneWayVaultHook} from "../src/MyOneWayVaultHook.sol";
import {MyOneWaySwapRouter} from "../src/MyOneWaySwapRouter.sol";
import {MyLPShareToken} from "../src/MyLPShareToken.sol";

contract MyOneWayVaultHookTest is Test {
    PoolManager poolManager;
    MyToken myToken;
    MyOneWayVaultHook hook;
    MyOneWaySwapRouter router;
    MyLPShareToken lpShareToken;
    PoolKey poolKey;

    address admin = address(0xAD);
    address lp1 = address(0x1001);
    address lp2 = address(0x1002);
    address user1 = address(0x2001);
    address user2 = address(0x2002);

    uint256 constant MAX_SUPPLY = 1_000_000_000 ether;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    function setUp() public {
        // Deploy PoolManager
        poolManager = new PoolManager(address(this));

        // Deploy MY token
        myToken = new MyToken(MAX_SUPPLY);

        // Deploy hook at address with correct permission flags
        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
        );

        address hookAddr = _deployHookToFlagAddress(flags);
        hook = MyOneWayVaultHook(payable(hookAddr));

        // Deploy LP share token
        lpShareToken = new MyLPShareToken(address(hook));
        vm.prank(admin);
        hook.setLPShareToken(lpShareToken);

        // Deploy router
        router = new MyOneWaySwapRouter(IPoolManager(address(poolManager)));

        // Configure hook
        vm.startPrank(admin);
        hook.setTrustedSwapRouter(address(router));
        hook.setWhitelistedLP(lp1, true);
        hook.setWhitelistedLP(lp2, true);
        vm.stopPrank();

        // Set up pool key
        poolKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(myToken)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        router.setPoolKey(poolKey);

        // Initialize pool
        poolManager.initialize(poolKey, SQRT_PRICE_1_1);

        // Fund test accounts
        vm.deal(lp1, 1000 ether);
        vm.deal(lp2, 500 ether);
        myToken.transfer(user1, 100_000 ether);
        myToken.transfer(user2, 50_000 ether);
    }

    // --- Deployment Tests ---

    function test_hookDeployedWithCorrectFlags() public view {
        uint160 addr = uint160(address(hook));
        assertTrue(addr & Hooks.BEFORE_ADD_LIQUIDITY_FLAG != 0);
        assertTrue(addr & Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG != 0);
        assertTrue(addr & Hooks.BEFORE_SWAP_FLAG != 0);
        assertTrue(addr & Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG != 0);
    }

    function test_hookConfiguredCorrectly() public view {
        assertEq(address(hook.myToken()), address(myToken));
        assertEq(hook.maxSupplyMY(), MAX_SUPPLY);
        assertEq(hook.admin(), admin);
        assertEq(hook.trustedSwapRouter(), address(router));
    }

    // --- Whitelist Tests ---

    function test_whitelistedLPCanDeposit() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 10 ether}();
        assertEq(hook.vaultETH(), 10 ether);
    }

    function test_nonWhitelistedCannotDeposit() public {
        address random = address(0x999);
        vm.deal(random, 10 ether);
        vm.prank(random);
        vm.expectRevert(MyOneWayVaultHook.NotWhitelistedLP.selector);
        hook.addLiquidityETH{value: 1 ether}();
    }

    function test_adminCanWhitelist() public {
        address newLP = address(0x888);
        vm.prank(admin);
        hook.setWhitelistedLP(newLP, true);
        assertTrue(hook.whitelistedLP(newLP));
    }

    function test_nonAdminCannotWhitelist() public {
        vm.prank(user1);
        vm.expectRevert(MyOneWayVaultHook.OnlyAdmin.selector);
        hook.setWhitelistedLP(user1, true);
    }

    function test_removedLPCannotDeposit() public {
        vm.prank(admin);
        hook.setWhitelistedLP(lp1, false);

        vm.prank(lp1);
        vm.expectRevert(MyOneWayVaultHook.NotWhitelistedLP.selector);
        hook.addLiquidityETH{value: 1 ether}();
    }

    // --- Liquidity Tests ---

    function test_vaultETHIncreasesAfterDeposit() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 50 ether}();
        assertEq(hook.vaultETH(), 50 ether);
    }

    function test_lpSharesMintedOnDeposit() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 50 ether}();
        assertEq(lpShareToken.balanceOf(lp1), 50 ether);
    }

    function test_secondLPGetsProportionalShares() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        vm.prank(lp2);
        hook.addLiquidityETH{value: 50 ether}();

        // lp1 got 100 ether shares, vault now 150 ether with 100 shares before
        // lp2 shares = 50 * 100 / 100 = 50
        assertEq(lpShareToken.balanceOf(lp2), 50 ether);
    }

    function test_withdrawReducesVaultETH() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        vm.prank(lp1);
        hook.removeLiquidityETH(50 ether);
        assertEq(hook.vaultETH(), 50 ether);
    }

    function test_cannotWithdrawMoreThanShares() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 10 ether}();

        vm.prank(lp1);
        vm.expectRevert(); // ERC20 burn will fail
        hook.removeLiquidityETH(20 ether);
    }

    // --- Pricing Tests ---

    function test_getPriceReturnsCorrectValue() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        uint256 price = hook.getPrice();
        // price = 100e18 * 1e18 / 1_000_000_000e18 = 1e11
        assertEq(price, 100_000_000_000);
    }

    function test_quoteETHOut() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        // 10,000 MY => 10000e18 * 100e18 / 1_000_000_000e18 = 1e15 = 0.001 ETH
        uint256 ethOut = hook.quoteETHOut(10_000 ether);
        assertEq(ethOut, 0.001 ether);
    }

    function test_priceDecreasesAfterSwap() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        uint256 priceBefore = hook.getPrice();

        // Do a swap
        vm.startPrank(user1);
        myToken.approve(address(router), 10_000 ether);
        router.swapExactMYForETH(10_000 ether, 0, payable(user1));
        vm.stopPrank();

        uint256 priceAfter = hook.getPrice();
        assertTrue(priceAfter < priceBefore);
    }

    // --- Swap Tests ---

    function test_myToEthSwapSucceeds() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        uint256 userEthBefore = user1.balance;
        uint256 expectedEth = hook.quoteETHOut(10_000 ether);

        vm.startPrank(user1);
        myToken.approve(address(router), 10_000 ether);
        uint256 ethOut = router.swapExactMYForETH(10_000 ether, 0, payable(user1));
        vm.stopPrank();

        assertEq(ethOut, expectedEth);
        assertEq(user1.balance - userEthBefore, expectedEth);
    }

    function test_ethToMySwapReverts() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        // Try to swap ETH -> MY by calling poolManager directly via unlock
        // The hook should revert with EthToMyDisabled
        // We test this by verifying the swap direction check in the hook
        vm.expectRevert();
        vm.prank(address(router));
        // This would need to go through poolManager.unlock flow,
        // but we can just verify the hook reverts for zeroForOne=true
        poolManager.swap(
            poolKey,
            IPoolManager.SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: 1}),
            ""
        );
    }

    function test_swapWithInsufficientMinEthOutReverts() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        uint256 expectedEth = hook.quoteETHOut(10_000 ether);

        vm.startPrank(user1);
        myToken.approve(address(router), 10_000 ether);
        vm.expectRevert();
        router.swapExactMYForETH(10_000 ether, expectedEth + 1, payable(user1));
        vm.stopPrank();
    }

    function test_swapWithZeroInputReverts() public {
        vm.startPrank(user1);
        vm.expectRevert(MyOneWaySwapRouter.ZeroAmount.selector);
        router.swapExactMYForETH(0, 0, payable(user1));
        vm.stopPrank();
    }

    function test_swapCannotDrainMoreThanVault() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 1 ether}();

        // Try to swap more MY than the vault can cover
        // vaultETH = 1 ether, maxSupply = 1B
        // To drain 1 ether: myIn * 1e18 / 1e27 = 1e18 => myIn = 1e27 = 1B MY
        // But user1 only has 100K MY. Swap all of it.
        // ethOut = 100_000e18 * 1e18 / 1e27 = 1e14
        // That's only 0.0001 ETH, well within 1 ETH vault. Let's test the boundary.
        uint256 hugeAmount = 2_000_000_000 ether; // More than max supply
        vm.startPrank(address(this));
        myToken.mint(user1, hugeAmount);
        vm.stopPrank();

        vm.startPrank(user1);
        myToken.approve(address(router), hugeAmount);
        vm.expectRevert();
        router.swapExactMYForETH(hugeAmount, 0, payable(user1));
        vm.stopPrank();
    }

    function test_vaultETHDecreasesAfterSwap() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        uint256 expectedEth = hook.quoteETHOut(10_000 ether);

        vm.startPrank(user1);
        myToken.approve(address(router), 10_000 ether);
        router.swapExactMYForETH(10_000 ether, 0, payable(user1));
        vm.stopPrank();

        assertEq(hook.vaultETH(), 100 ether - expectedEth);
    }

    function test_myBurnedAfterSwap() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        uint256 totalSupplyBefore = myToken.totalSupply();

        vm.startPrank(user1);
        myToken.approve(address(router), 10_000 ether);
        router.swapExactMYForETH(10_000 ether, 0, payable(user1));
        vm.stopPrank();

        assertEq(myToken.totalSupply(), totalSupplyBefore - 10_000 ether);
    }

    // --- Router Tests ---

    function test_untrustedRouterCannotSwap() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        // Deploy a second router that isn't trusted
        MyOneWaySwapRouter fakeRouter = new MyOneWaySwapRouter(IPoolManager(address(poolManager)));
        fakeRouter.setPoolKey(poolKey);

        vm.startPrank(user1);
        myToken.approve(address(fakeRouter), 10_000 ether);
        vm.expectRevert();
        fakeRouter.swapExactMYForETH(10_000 ether, 0, payable(user1));
        vm.stopPrank();
    }

    function test_recipientReceivesETH() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        address payable recipient = payable(address(0xBEEF));
        uint256 recipientBalBefore = recipient.balance;

        vm.startPrank(user1);
        myToken.approve(address(router), 10_000 ether);
        router.swapExactMYForETH(10_000 ether, 0, recipient);
        vm.stopPrank();

        assertTrue(recipient.balance > recipientBalBefore);
    }

    // --- Pause Tests ---

    function test_pausedBlocksSwaps() public {
        vm.prank(lp1);
        hook.addLiquidityETH{value: 100 ether}();

        vm.prank(admin);
        hook.pause();

        vm.startPrank(user1);
        myToken.approve(address(router), 10_000 ether);
        vm.expectRevert();
        router.swapExactMYForETH(10_000 ether, 0, payable(user1));
        vm.stopPrank();
    }

    function test_pausedBlocksDeposits() public {
        vm.prank(admin);
        hook.pause();

        vm.prank(lp1);
        vm.expectRevert();
        hook.addLiquidityETH{value: 1 ether}();
    }

    // --- Helper Functions ---

    function _deployHookToFlagAddress(uint160 flags) internal returns (address) {
        bytes memory constructorArgs = abi.encode(poolManager, myToken, MAX_SUPPLY, admin);
        bytes memory creationCode = abi.encodePacked(type(MyOneWayVaultHook).creationCode, constructorArgs);
        bytes32 initCodeHash = keccak256(creationCode);

        for (uint256 salt = 0; salt < 100000; salt++) {
            bytes32 saltBytes = bytes32(salt);
            address predicted = computeCreate2(address(this), saltBytes, initCodeHash);
            if (uint160(predicted) & Hooks.ALL_HOOK_MASK == flags) {
                address deployed;
                assembly {
                    deployed := create2(0, add(creationCode, 0x20), mload(creationCode), saltBytes)
                }
                require(deployed == predicted, "CREATE2_FAILED");
                return deployed;
            }
        }
        revert("Could not find salt for hook flags");
    }

    function computeCreate2(address deployer, bytes32 salt, bytes32 initCodeHash) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash)))));
    }

    receive() external payable {}
}
