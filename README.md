# FastLane Contracts

Smart contracts powering FastLane Labs' staking and infrastructure on the Monad blockchain.

**NOTE: All of these smart contracts have been specifically calibrated to handle Monad's unique asynchronous execution and transaction fee mechanism. These contracts should not be deployed on other blockchains or L2s without significant modifications.**

## About FastLane Labs

FastLane Labs is building critical staking, automation, and MEV infrastructure for the Monad ecosystem, focusing on improving the developer and user experience through optimized smart contracts and latency-minimized services.

## Projects

### ShMonad

Stake MON, get shMON—the liquid staking token that keeps earning + MEV rewards while you commit it to programmable policies. One token secures the network and backs your favourite dApps, all without sacrificing liquidity.

[Source Code](./src/shmonad) | [Documentation](https://docs.shmonad.xyz/products/shmonad/overview/)

#### shMonad v1.2 on Monad mainnet

The [shMON proxy](https://monadscan.com/address/0x1b68626dca36c7fe922fd2d55e4f631d962de19c) upgraded to [v1.2](https://monadscan.com/address/0x8Ee4FF5FF50198dcbB7B882A0781F42724Dd095f) at block 108665496. The [implementation deployment](https://monadscan.com/tx/0xffeb727457e067cfc5b5d02a7af709dedebead868f2a44690bcd58d4fcc72267) used 0x06aB4F89B4abAeE213a8Cf64188DEa47e4AB11EB as its constructor argument.

From a recursive clone, run `forge test --match-contract MainnetBytecodeTest` to check the deployment input and runtime bytecode, including Solidity metadata. The test uses the pinned compiler settings and dependencies and runs locally.

#### Running the shMonad tests

Run the Solidity suite and the Python tests for the upgrade scripts from the repository root.

```sh
forge test
python3 -B -m unittest discover -s test/shmonad -p '*_test.py'
```

For the [mainnet fork tests](./test/fork), set `MONAD_MAINNET_RPC_URL` to an archive RPC endpoint. The staking tests use the Python snapshot helper through Foundry FFI. Block 107,500,000 predates the ProxyAdmin ownership transfer, so the timelock rehearsal can simulate that transfer and the upgrade on a local fork.

```sh
FOUNDRY_PROFILE=fork FORK_MAINNET_SEED_STAKING_PRECOMPILE=1 FORK_MAINNET_VALIDATOR_IDS=3,6 \
  FORK_MAINNET_PIN_BLOCK=107500000 MONAD_MAINNET_FORK_BLOCK=107500000 \
  forge test --ffi --match-path 'test/fork/*.t.sol'
```

## Experimental Protocols (Testnet Only)

The following protocols are experimental and currently deployed only on testnet. They are yet to be launched on mainnet. For reference implementations, see the [`testnet-shmonad-v0`](https://github.com/FastLane-Labs/fastlane-contracts/tree/testnet-shmonad-v0) branch.

### Atlas

Atlas is FastLane's application-specific sequencing layer, letting each dApp set its own rules for transaction ordering and MEV handling. It captures the surrounding MEV and leaves distribution up to the application—whether that means rebating users, rewarding LPs, or powering protocol revenue.

[Source Code (testnet-shmonad-v0 branch)](https://github.com/FastLane-Labs/fastlane-contracts/tree/testnet-shmonad-v0/src/atlas) | [Documentation](https://docs.shmonad.xyz/products/monad-atlas/overview/)

### Task Manager

An on-chain "cron" that lets anyone schedule execution for a future block and guarantees it executes, paid for with committed shMON or MON. No off-chain bots, no forgotten claims—just a single call to set it and forget it.

[Source Code (testnet-shmonad-v0 branch)](https://github.com/FastLane-Labs/fastlane-contracts/tree/testnet-shmonad-v0/src/task-manager) | [Documentation](https://docs.shmonad.xyz/products/task-manager/overview/)

### Paymaster

A ready-made ERC-4337 bundler that batches UserOps and fronts gas via a shMON-funded Paymaster. The bundler handles Monad's async quirks and gets your transactions on-chain.

[Source Code (testnet-shmonad-v0 branch)](https://github.com/FastLane-Labs/fastlane-contracts/tree/testnet-shmonad-v0/src/paymaster) | [Documentation](https://docs.shmonad.xyz/products/shbundler-4337/paymaster/)

### Gas Relay

A module that enables seamless, gas-less UX for dApps, powered by ShMonad. Users sign with their regular wallet to "log in" to the dApp and then interact through an expendable session key while the dApp silently handles gas payments. Helper functions for the Task Manager have also been included.

Key features:
- No user gas pop-ups - improves onboarding and reduces drop-off
- Policy-driven security via ShMonad commitments
- dApps can receive MON from Users, convert it into shMON, commit the shMON to themselves, and then give the committed shMON back to the User - all without requiring an extra transaction
- dApps can reference the `_abstractedMsgSender()` to get the session key's underlying owner - Users no longer need to transfer their inventory to a dApp-specific embedded wallet
- Composable with Atlas MEV framework and EVM-compatible contracts

[Source Code (testnet-shmonad-v0 branch)](https://github.com/FastLane-Labs/fastlane-contracts/tree/testnet-shmonad-v0/src/common/relay) | [Module Documentation (testnet-shmonad-v0 branch)](https://github.com/FastLane-Labs/fastlane-contracts/tree/testnet-shmonad-v0/src/common/relay/README.md)

## Development

### Prerequisites

- [Foundry](https://book.getfoundry.sh/getting-started/installation)
- Make

### Quick Start

```shell
# Install dependencies
$ make install

# Build the project
$ make build

# Run tests
$ make test
```

### Available Commands

```shell
# Clean, install dependencies, build and test
$ make all

# Run tests with gas reporting
$ make test-gas

# Format code
$ make format

# Generate gas snapshots
$ make snapshot

# Start local node
$ make anvil

# Fork a specific network for testing
$ make fork-anvil NETWORK=monad-testnet

# Check contract sizes
$ make size
```

### Deployment

To deploy contracts:

1. Set environment variables:
```shell
MONAD_TESTNET_RPC_URL=<your_rpc_url>
```

## Documentation

For full documentation, visit [docs.shmonad.xyz](https://docs.shmonad.xyz/).
