# Via Network on Blockscout (backend)

Via is a ZKsync Era rollup that settles to Bitcoin instead of Ethereum. This
note explains how this backend indexes a Via chain, and why doing so needs
almost no Via-specific code.

## To the indexer, Via is a ZKsync chain

Via is a fork of ZKsync Era, so a Via batch has the same structure as a ZKsync
batch: a batch number, the L2 blocks and transactions it contains, and a
lifecycle of commit, prove, and execute settlement transactions. The Via server
also answers the same `zks_*` JSON-RPC methods that the ZKsync indexer already
calls.

Because the data has the same shape, this backend indexes Via as the **`zksync`
chain type**, with no separate controllers or fetchers. Via reuses the execution
marker `0x` followed by 64 hexadecimal ones across batches; it is not a Bitcoin
transaction. The nullable `via_executed_at` batch column stores each accepted
execution time, and the API uses it instead of the shared marker's lifecycle time.

## How settlement is discovered

A rollup batch is not final the moment it is produced. It moves through three
settlement steps on the parent chain: it is committed, then proven, then
executed. For each batch, the explorer records the parent-chain transaction that
performed each step.

Via and ZKsync discover the batches covered by settlement differently.

On ZKsync, settlement happens on Ethereum, and a single Ethereum transaction can
settle many batches at once. To find out which batches a transaction covered, the
indexer fetches that Ethereum transaction and reads its event logs (for commit
and execute) or decodes its calldata (for prove), then expands the result into
the full list of batch numbers.

On Via, the Via server reports each batch's settlement transactions directly over
the L2 RPC, one batch at a time. The indexer is already asking the server about a
specific batch, so it can take the settlement transaction the server returns and
use it directly. Nothing on the parent chain needs to be fetched, and no logs or
calldata need to be decoded.

This has a useful side effect: a Via instance needs no L1 (parent chain) RPC
endpoint at all, because settlement is never read from a parent chain.

## Where this lives in the code

`INDEXER_ZKSYNC_SETTLE_FROM_L2_ONLY` makes the committed, proven, and executed
trackers use the batch being checked instead of expanding parent-chain logs or
calldata. Unflagged deployments keep upstream parent-chain discovery.

The shared batch RPC conversion additionally requires `viaIsFinalized=true` and
an execution time after the Unix epoch for the Via marker only. Genuine execution
hashes keep upstream parsing, storage, and timestamp projection unchanged.

## Running a Via instance

- `CHAIN_TYPE=zksync`
- `INDEXER_ZKSYNC_BATCHES_ENABLED=true`
- `INDEXER_ZKSYNC_SETTLE_FROM_L2_ONLY=true`
- L2 RPC pointed at a Via server, which speaks the ZKsync RPC API
- network name, currency, and logos set through the standard instance
  configuration

No L1 RPC endpoint is required.

The configured Via node must expose `viaIsFinalized` and authoritative per-batch
`executedAt` values (via-core #387, `core-v28.1.1-rc.1` or later).
Missing verdicts or invalid marker timestamps, including non-string values,
leave execution unassociated rather than borrowing another batch's time.

Apply the ZkSync migration and allow read replicas to catch up before starting
new binaries. Drain old indexer writers before recovering node settlement data.
Existing marker associations retain their hash and status with an unknown
timestamp; the migration does not backfill them, and normal polling does not
revisit them. A separately authorized full re-import requires authoritative
historical data from the configured node.

For a binary rollback, retain the additive column. Rolling the migration down
destroys batch-local execution times; reapplying it cannot recover them.

## Database connections

The Via publisher sets `POOL_SIZE=30` for the main pool and
`POOL_SIZE_API=35` for API reads. The combined backend opens both pools
even when they share one database. This reduces the default connection
count from 100 to 65. The larger API pool accommodates concurrent reads
for a page of address balances.

For a local build from the upstream Dockerfile, set both variables at
runtime to match the Via image. Check API latency, indexing lag and
connection checkout errors during catch-up. To restore the original
capacity, set both variables to `50` and recreate the backend container.
