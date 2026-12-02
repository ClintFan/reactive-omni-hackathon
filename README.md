# Cross-chain arbitrage on Reactive Omni

**Track 1 · Every Second Counts** · Base Sepolia (84532) · Lasna (5318007) · Unichain Sepolia (1301)

A trader holding inventory on two chains has a short window to act when a swap moves one pool's price. This demo buys one ASSET on the cheaper chain and sells one ASSET on the more expensive chain. A Lasna contract makes the decision from two on-chain `Swap` events. Each destination enforces its own price limit at execution time.

[Watch the 88-second English demo](https://cdn.jsdelivr.net/gh/ClintFan/reactive-omni-hackathon@main/demo/track-one-arbitrage.mp4) · [MP4 in this repository](demo/track-one-arbitrage.mp4) · [Track 1 project brief](notes/project-direction.md)

## What you can verify

| Evidence | Result |
| --- | --- |
| Immediate delivery, local integration test | Buy 1 ASSET for 100.602812 QUOTE on Base. Sell 1 ASSET for 122.987214 QUOTE on Unichain. The spread is 22.384402 QUOTE after pool fees, or 21.384402 after the configured 1 QUOTE execution-cost estimate. |
| Five-second delay with a competing swap, same initial state | The Base buy settles. A competing sale of 100 ASSET on Unichain lowers the bid before the sell callback arrives. The price limit rejects the sell, leaving the combined inventory long 1 ASSET. |
| Public testnet run | Both pools are deployed. The Lasna strategy, both receivers and the source, decision and settlement receipts are pending. The current video demonstrates the local integration test. |

Both pools use six-decimal internal test balances. Pool pricing includes a 30 basis point fee on each swap and the price impact of the full order. The fixed network-cost allowance is expressed in QUOTE. The verifier reports native ETH and lREACT gas separately. The experiment models a price move at five seconds. By itself, elapsed time does not change a pool's price.

### Public pool deployments

| Chain | Pool address | Deployment receipt |
| --- | --- | --- |
| Base Sepolia | [`0x632fd45bbef8dcc04792b46760dce664f6c2cb6a`](https://base-sepolia.blockscout.com/address/0x632fd45bbef8dcc04792b46760dce664f6c2cb6a) | [Block 66,279,652](https://base-sepolia.blockscout.com/tx/0x0a7ae7d470e2ff4075d5a439e6d579e924334f94ca140ae567020c4f90e83b01) |
| Unichain Sepolia | [`0xf89396046f084b82d571274dd424aeaa41dc825d`](https://unichain-sepolia.blockscout.com/address/0xf89396046f084b82d571274dd424aeaa41dc825d) | [Block 69,325,382](https://unichain-sepolia.blockscout.com/tx/0x2b27668e124212153ad02563e85a909a08b8832cd9d49f19be7b76c0c7b909d9) |

## Architecture

```mermaid
flowchart LR
    B[Base Sepolia pool] -->|Swap| L[Lasna · TrackOneArbitrage]
    U[Unichain Sepolia pool] -->|Swap| L
    L -->|requestCallbackV_1_0| BP[Base callback proxy]
    L -->|requestCallbackV_1_0| UP[Unichain callback proxy]
    BP --> BR[Base leg receiver]
    UP --> UR[Unichain leg receiver]
    BR -->|buy or sell| B
    UR -->|opposite leg| U
```

The two pools start with the same reserves. An initial Base trade supplies a reference quote. A larger Unichain trade opens a spread. Lasna's `react()`, guarded by `onlySystem`, compares both trading directions, rejects stale or out-of-order quotes and requires estimated profit to exceed the threshold. It requests two independent callbacks and removes both subscriptions after the first opportunity. Each receiver authenticates its chain's proxy and the requesting strategy, checks the deadline, and settles each opportunity ID at most once. A failed leg leaves the other chain's balance change in place. [Strategy and receivers](src/TrackOneArbitrage.sol) · [Pool and quote math](src/DemoArbitragePool.sol) · [Omni event delivery](https://dev.reactive.network/reactive-contracts) · [Callback authentication](https://dev.reactive.network/callback-contracts)

## Install and run locally

Use Git, Python 3.9+ and Foundry. This project was tested with Forge and Cast **1.4.4**, Solidity **0.8.29**, and the vendored Omni interfaces. On macOS or Linux, the Foundry installer sets up `foundryup`. Reopen your shell after the installer exits.

```sh
curl -L https://foundry.paradigm.xyz | bash
# In a new shell
foundryup -i v1.4.4
git clone https://github.com/ClintFan/reactive-omni-hackathon.git
cd reactive-omni-hackathon
forge test
forge test --match-test testSourceSwapRequestsAndSettlesBothLegs -vvvv
forge test --match-test testMarketMoveLeavesOnlyOneLegSettled -vvvv
```

The first run downloads the pinned compiler if needed. For an offline build, use `forge test --offline --use /absolute/path/to/solc-0.8.29`. The two named tests use the same starting balances and controlled price change. The test harness models Omni's system delivery and callback proxy locally. Look for two `LegSettled` events in the first trace, then one settlement and a `Slippage` revert in the second. [Integration tests](test/TrackOneArbitrage.t.sol) · [Pool tests](test/DemoArbitragePool.t.sol)

## Deploy and trigger a fresh testnet run

Use a dedicated encrypted Foundry keystore with test ETH on **both** destination chains and lREACT on **Lasna**. Supply its password via a local file with owner-only permissions. The same address deploys all five contracts. If you need a new keystore, `cast wallet new /absolute/private/keystores track-one` prompts for a password. The runner uses the keystore locally to sign testnet transactions.

The runner sends **0.13 lREACT** to the strategy for event delivery and **0.0001 test ETH** to each receiver for its callback. The deployer also pays the native transaction fees on all three chains. Set `LASNA_PREFUND_WEI` and `RECEIVER_PREFUND_WEI` to change the prefunding amounts for a new run.

On December 2, a read-only Lasna simulation of this build estimated 1,392,417 gas for strategy deployment and 87,151 gas for activation. At the sampled gas price of 112 gwei, those two transactions would cost about 0.166 lREACT in addition to the 0.13 lREACT transferred to the strategy. The two simulated `react()` calls used an estimated 154,536 and 229,097 gas. With the system's 100,000-gas surcharge per delivery, their combined fee would be about 0.065 lREACT, payable from the strategy balance. Fee quotes can change between runs. [Omni fee model](https://dev.reactive.network/economy)

```sh
python3 scripts/run_arbitrage.py --broadcast \
  --keystore /absolute/private/keystores/track-one \
  --password-file /absolute/private/track-one-password
```

1. Deploy one pool per destination with reserves of 1,000 ASSET and 100,000 QUOTE. Deploy the Lasna strategy with trade size 1 ASSET, estimated round-trip network cost 1 QUOTE, minimum net profit 2 QUOTE and a 300-second quote lifetime.
2. Deploy a receiver on each destination with its own pool, that chain's callback proxy, and the Lasna strategy address. Each receiver starts with 10 ASSET and 1,000 QUOTE of pool inventory. The strategy also needs lREACT for event delivery and each receiver needs native test ETH for callback delivery. [Omni funding and fees](https://dev.reactive.network/economy)
3. Activate the two subscriptions. Buy 1 ASSET on Base, wait for the strategy to record that quote, then buy 100 ASSET on Unichain. The price move triggers the Base buy and Unichain sell. The runner writes addresses, transaction hashes and starting block heights to `broadcast/track-one/run.json`. Resume an interrupted run with the same command and journal.

| Infrastructure | Chain | Address |
| --- | --- | --- |
| Omni system contract | Lasna | `0x8888888888888888888888888888888888888888` |
| Callback proxy | Base Sepolia | [`0x476F44b11F5C942c58f4c8E3d0300E5710743585`](https://base-sepolia.blockscout.com/address/0x476F44b11F5C942c58f4c8E3d0300E5710743585) |
| Callback proxy | Unichain Sepolia | [`0x775c9b990ade401060b78d0e98684eef8d2466c1`](https://unichain-sepolia.blockscout.com/address/0x775c9b990ade401060b78d0e98684eef8d2466c1) |

## Verify the transactions and measure latency

```sh
python3 scripts/collect_arbitrage.py broadcast/track-one/run.json \
  > broadcast/track-one/manifest.json
python3 scripts/verify_arbitrage.py broadcast/track-one/manifest.json \
  > broadcast/track-one/report.json
cat broadcast/track-one/report.json
```

The collector looks for four transactions for one opportunity. The triggering `Swap` identifies the source transaction and log index. Lasna's `ArbitrageRequested` identifies the decision, and both receivers must emit `LegSettled`. The verifier checks chain IDs, successful receipts, canonical block membership, both callback requests, and actual pool and receiver amounts. A missing leg leaves the run incomplete. The report includes an explorer link, UTC timestamp and block hash for each stage.

Measure **source → Lasna**, **Lasna → Base buy**, **Lasna → Unichain sell**, and **source → later settlement**. The last value is the time the trader waited for both inventory changes. Subtract block timestamps in seconds and retain signed differences because independent chains can have clock offsets. One run measures one opportunity. It cannot establish typical latency or subsecond speed. Set `BASE_RPC_URL`, `UNI_RPC_URL` or `LASNA_RPC_URL` to use another RPC for the same testnet. [Collector](scripts/collect_arbitrage.py) · [Receipt verifier](scripts/verify_arbitrage.py)

## AI assistance

Codex generated the Track 1 Solidity implementation, Foundry tests, deployment and verification tooling, README, and video script and captions. The demo uses synthesized English narration. Validation included rebuilding with Solidity 0.8.29, inspecting the actual Foundry traces and inventory changes, testing expiry and one-leg failure, and decoding the finished MP4. Both trading decisions and price limits are deterministic Solidity logic. [Test cases](test/TrackOneArbitrage.t.sol) · [Omni version constraints](AGENTS.md)

The earlier bootcamp exercises and their receipts are preserved in [the learning log](BOOTCAMP.md). The Track 1 implementation is MIT licensed. [License](LICENSE)
