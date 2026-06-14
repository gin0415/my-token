// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MyToken} from "./MyToken.sol";
import {MyLPShareToken} from "./MyLPShareToken.sol";

contract MyOneWayVaultHook is IHooks, ReentrancyGuard, Pausable {
    using CurrencyLibrary for Currency;

    IPoolManager public immutable poolManager;
    MyToken public immutable myToken;
    uint256 public immutable maxSupplyMY;

    MyLPShareToken public lpShareToken;
    uint256 public vaultETH;

    address public admin;
    address public trustedSwapRouter;

    mapping(address => bool) public whitelistedLP;

    error EthToMyDisabled();
    error OnlyExactInput();
    error OnlyPoolManager();
    error OnlyAdmin();
    error NotWhitelistedLP();
    error ZeroAddress();
    error ZeroAmount();
    error InsufficientVaultETH();
    error ZeroEthOut();
    error SlippageExceeded();
    error UntrustedRouter();
    error InvalidPool();
    error EthTransferFailed();
    error LPShareTokenAlreadySet();

    event LPWhitelisted(address indexed lp, bool allowed);
    event LiquidityAdded(address indexed lp, uint256 ethAmount, uint256 sharesMinted);
    event LiquidityRemoved(address indexed lp, uint256 ethAmount, uint256 sharesBurned);
    event OneWaySwap(address indexed user, uint256 myAmountIn, uint256 ethAmountOut, address indexed recipient);
    event TrustedSwapRouterSet(address indexed router);
    event AdminTransferred(address indexed oldAdmin, address indexed newAdmin);

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        _;
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert OnlyAdmin();
        _;
    }

    constructor(IPoolManager _poolManager, MyToken _myToken, uint256 _maxSupplyMY, address _admin) {
        poolManager = _poolManager;
        myToken = _myToken;
        maxSupplyMY = _maxSupplyMY;
        admin = _admin;

        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    function setLPShareToken(MyLPShareToken _lpShareToken) external onlyAdmin {
        if (address(lpShareToken) != address(0)) revert LPShareTokenAlreadySet();
        lpShareToken = _lpShareToken;
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,      // Hook called before pool initialization
            afterInitialize: false,       // Hook called after pool initialization
            beforeAddLiquidity: true,     // Hook called before liquidity is added
            afterAddLiquidity: false,     // Hook called after liquidity is added
            beforeRemoveLiquidity: true,  // Hook called before liquidity is removed
            afterRemoveLiquidity: false,  // Hook called after liquidity is removed
            beforeSwap: true,             // Hook called before a swap occurs
            afterSwap: false,             // Hook called after a swap occurs
            beforeDonate: false,          // Hook called before a donation occurs
            afterDonate: false,           // Hook called after a donation occurs
            beforeSwapReturnDelta: true,  // Return BalanceDelta from beforeSwap (for vault accounting)
            afterSwapReturnDelta: false,  // Return BalanceDelta from afterSwap
            afterAddLiquidityReturnDelta: false,    // Return BalanceDelta from afterAddLiquidity
            afterRemoveLiquidityReturnDelta: false  // Return BalanceDelta from afterRemoveLiquidity
        });
    }

    // --- Admin Functions ---

    function setWhitelistedLP(address lp, bool allowed) external onlyAdmin {
        if (lp == address(0)) revert ZeroAddress();
        whitelistedLP[lp] = allowed;
        emit LPWhitelisted(lp, allowed);
    }

    function setTrustedSwapRouter(address router) external onlyAdmin {
        if (router == address(0)) revert ZeroAddress();
        trustedSwapRouter = router;
        emit TrustedSwapRouterSet(router);
    }

    function transferAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0)) revert ZeroAddress();
        emit AdminTransferred(admin, newAdmin);
        admin = newAdmin;
    }

    function pause() external onlyAdmin {
        _pause();
    }

    function unpause() external onlyAdmin {
        _unpause();
    }

    // --- LP Functions ---

    // `external` means this function can be called from other contracts or externally, not just internally.
    // `payable` means this function can receive and process Ether (ETH) sent with the call.
    function addLiquidityETH() external payable nonReentrant whenNotPaused {
        if (!whitelistedLP[msg.sender]) revert NotWhitelistedLP();
        if (msg.value == 0) revert ZeroAmount();

        uint256 shares;
        uint256 totalShares = lpShareToken.totalSupply();

        if (totalShares == 0) {
            shares = msg.value;
        } else {
            shares = Math.mulDiv(msg.value, totalShares, vaultETH);
        }

        vaultETH += msg.value;
        lpShareToken.mint(msg.sender, shares);

        emit LiquidityAdded(msg.sender, msg.value, shares);
    }

    function removeLiquidityETH(uint256 shares) external nonReentrant whenNotPaused {
        if (!whitelistedLP[msg.sender]) revert NotWhitelistedLP();
        if (shares == 0) revert ZeroAmount();

        uint256 totalShares = lpShareToken.totalSupply();
        uint256 ethAmount = Math.mulDiv(shares, vaultETH, totalShares);

        if (ethAmount > vaultETH) revert InsufficientVaultETH();

        vaultETH -= ethAmount;
        lpShareToken.burn(msg.sender, shares);

        (bool ok,) = msg.sender.call{value: ethAmount}("");
        if (!ok) revert EthTransferFailed();

        emit LiquidityRemoved(msg.sender, ethAmount, shares);
    }

    // --- Pricing ---

    function getPrice() public view returns (uint256 pricePerMY) {
        if (maxSupplyMY == 0) return 0;
        pricePerMY = Math.mulDiv(vaultETH, 1e18, maxSupplyMY);
    }

    function quoteETHOut(uint256 myAmountIn) public view returns (uint256 ethOut) {
        if (myAmountIn == 0) return 0;
        ethOut = Math.mulDiv(myAmountIn, vaultETH, maxSupplyMY);
    }

    // --- V4 Hook Callbacks ---

    // The 'external' keyword means this function can be called from other contracts or transactions.
    // The 'view' keyword means this function promises not to modify contract state, only read from it.
    function beforeInitialize(address, PoolKey calldata, uint160) external view onlyPoolManager returns (bytes4) {
        return IHooks.beforeInitialize.selector;
    }

    function afterInitialize(address, PoolKey calldata, uint160, int24) external view onlyPoolManager returns (bytes4) {
        return IHooks.afterInitialize.selector;
    }

    function beforeAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata
    ) external view onlyPoolManager returns (bytes4) {
        revert("NORMAL_V4_LIQUIDITY_DISABLED");
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external view onlyPoolManager returns (bytes4, BalanceDelta) {
        return (IHooks.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    function beforeRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata
    ) external view onlyPoolManager returns (bytes4) {
        revert("NORMAL_V4_LIQUIDITY_DISABLED");
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external view onlyPoolManager returns (bytes4, BalanceDelta) {
        return (IHooks.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    function beforeSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        bytes calldata hookData
    ) external onlyPoolManager whenNotPaused returns (bytes4, BeforeSwapDelta, uint24) {
        if (sender != trustedSwapRouter) revert UntrustedRouter();
        if (params.zeroForOne) revert EthToMyDisabled();
        if (params.amountSpecified >= 0) revert OnlyExactInput();

        (address payer, address recipient, uint256 minEthOut) = abi.decode(hookData, (address, address, uint256));
        if (recipient == address(0)) revert ZeroAddress();

        uint256 myAmountIn = uint256(-params.amountSpecified);
        uint256 ethOut = quoteETHOut(myAmountIn);

        if (ethOut == 0) revert ZeroEthOut();
        if (ethOut < minEthOut) revert SlippageExceeded();
        if (ethOut > vaultETH) revert InsufficientVaultETH();

        vaultETH -= ethOut;

        // Take MY tokens from PoolManager (router already settled them before swap)
        Currency myCurrency = key.currency1;
        poolManager.take(myCurrency, address(this), myAmountIn);

        // Burn the MY tokens
        myToken.burn(myAmountIn);

        // Settle ETH to PoolManager from vault, then take ETH to recipient
        poolManager.settle{value: ethOut}();
        Currency ethCurrency = key.currency0;
        poolManager.take(ethCurrency, recipient, ethOut);

        emit OneWaySwap(payer, myAmountIn, ethOut, recipient);

        // specifiedDelta = +myAmountIn: hook consumed the full MY input
        // After hookDelta processing: hook gets +myAmountIn MY delta (cancels the -myAmountIn from take)
        // Router gets -myAmountIn swapDelta for MY (cancels its +myAmountIn from pre-settle)
        // ETH deltas: +ethOut (settle) - ethOut (take) = 0 for hook
        int128 specifiedDelta = int128(int256(myAmountIn));

        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(specifiedDelta, 0), 0);
    }

    function afterSwap(
        address,
        PoolKey calldata,
        IPoolManager.SwapParams calldata,
        BalanceDelta,
        bytes calldata
    ) external view onlyPoolManager returns (bytes4, int128) {
        return (IHooks.afterSwap.selector, 0);
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        return IHooks.beforeDonate.selector;
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        return IHooks.afterDonate.selector;
    }

    receive() external payable {}
}
