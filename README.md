# Nexon Protocol — Smart Contracts

Mined ERC-8004 token on Base with Uniswap V4 self-hook AMM.

One bytecode, three roles: ERC-20 token, Uniswap V4 swap hook, on-chain PoW miner.

## Contracts

| File | Description |
|------|-------------|
| `Nexon.sol` | Main contract — token + hook + miner |
| `OperatorSigil.sol` | Soulbound ERC-721 mining gate NFT |
| `HookMiner.sol` | CREATE2 salt miner for V4 hook permission bits |

## Parameters

- **Chain:** Base (8453)
- **Total Supply:** 21,000,000 NEXON
- **Genesis:** 1,050,000 NEXON (5%) at 0.01 ETH per 2,000 NEXON
- **Mining Reserve:** 18,900,000 NEXON (90%)
- **Swap Fee:** 1% on ETH side
- **LP:** Permanently locked via hook reverts

## Build

```bash
forge build
forge test
```

## License

MIT
