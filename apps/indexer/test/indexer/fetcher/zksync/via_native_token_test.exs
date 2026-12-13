# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.ZkSync.ViaNativeTokenTest do
  use Explorer.DataCase

  import Mox
  alias Explorer.{Chain, Chain.Address.CurrentTokenBalance, Chain.TokenTransfer, Chain.ZkSync.ViaStateChanges}
  alias Indexer.{Block.Fetcher, Fetcher.ZkSync.BatchesStatusTracker, Fetcher.ZkSync.ViaNativeBalances}
  alias Indexer.Transform.{AddressTokenBalances, TokenTransfers}

  @btc "0x000000000000000000000000000000000000800a"
  @mint "0x0F6798A560793a54c3bcfe86a93cde1e73087d944c0ea20544137d4121396885"
  @withdrawal "0xdc826303f7dae7bbeb3114366260e897a82d2679aa3f493a22a6706e3e22c4b4"
  @rpc [transport: EthereumJSONRPC.Mox, transport_options: [], variant: EthereumJSONRPC.Geth]

  setup do
    config = Application.fetch_env!(:indexer, BatchesStatusTracker)
    explorer = for key <- [:chain_type, :coin], do: {key, Application.fetch_env!(:explorer, key)}
    on_exit(fn -> Application.put_all_env(explorer: explorer, indexer: [{BatchesStatusTracker, config}]) end)
    Application.put_all_env(explorer: [chain_type: :zksync, coin: "BTC"])
    Application.put_env(:indexer, BatchesStatusTracker, Keyword.merge(config, settle_from_l2_only: true))
    verify_on_exit!()
  end

  test "receipt transfers keep their history but only ERC-20 balances become token jobs" do
    btc = build(:token_transfer_log, address_hash: @btc, block_number: 1)
    other = build(:token_transfer_log, address_hash: to_string(address_hash()), block_number: 1)
    mint = %{other | block_number: 2, address_hash: @btc, first_topic: @mint, third_topic: nil}
    withdrawal = %{mint | first_topic: @withdrawal, second_topic: other.third_topic}
    logs = [btc, other, mint, withdrawal, withdrawal]

    assert {:ok, coins} = ViaNativeBalances.fetch(%EthereumJSONRPC.Blocks{}, logs, @rpc)
    assert Enum.frequencies_by(coins, & &1.block_number) == %{1 => 2, 2 => 2}
    %{token_transfers: transfers, tokens: tokens} = TokenTransfers.parse(logs, true)
    assert length(transfers) == 2
    merged = Fetcher.token_transfers_merge_token(transfers, tokens)
    jobs = fn -> AddressTokenBalances.params_set(%{token_transfers_params: merged}) end
    assert Enum.map(jobs.(), & &1.token_contract_address_hash) == [other.address_hash, other.address_hash]
    Application.put_env(:explorer, :coin, "ETH")
    assert MapSet.size(jobs.()) == 4
  end

  test "failed execution pays the bootloader net of refunds and excludes later payments" do
    tx = insert(:transaction) |> with_block(status: :error)
    later = insert(:transaction) |> with_block(tx.block)
    boot = insert(:address)
    payer = <<0::96, tx.from_address_hash.bytes::binary>>
    recipient = <<0::96, boot.hash.bytes::binary>>
    attrs = [block: tx.block, block_number: tx.block_number, address_hash: @btc, first_topic: TokenTransfer.constant()]

    for {t, from, to, n} <- [{tx, payer, recipient, 10}, {tx, recipient, payer, 3}, {later, payer, recipient, 2}] do
      data = %Chain.Data{bytes: <<n::256>>}
      insert(:log, attrs ++ [transaction: t, second_topic: from, third_topic: to, data: data, compressed_data: data])
    end

    insert(:address_coin_balance, address: boot, block_number: tx.block_number, value: 20)
    amounts = fn e -> Enum.map([e.balance_before, e.balance_diff, e.balance_after], &Chain.Wei.to(&1, :wei)) end
    changes = Map.new(ViaStateChanges.entries(tx, []), &{&1.address.hash, amounts.(&1)})
    assert changes[tx.from_address_hash] == [nil, Decimal.new(-7), nil]
    assert changes[boot.hash] == Enum.map([11, 7, 18], &Decimal.new/1)
  end

  test "a missing empty-block log reply stops the block import" do
    Explorer.TestHelper.eth_get_block_by_number_expectation(3)
    expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{params: [%{address: @btc, blockHash: _}]}], _ -> {:ok, []} end)
    state = %Fetcher{callback_module: __MODULE__, json_rpc_named_arguments: @rpc, task_supervisor: nil}
    assert {:error, {:via_balances, _}} = Fetcher.fetch_and_import_range(state, 3..3)
  end

  test "holders, counters and token metadata use native balances despite a missing balanceOf marker" do
    {:ok, btc} = Chain.string_to_address_hash(@btc)
    insert(:token, contract_address: build(:address, hash: btc), holder_count: 0, transfer_count: 42)
    insert(:missing_balance_of_token, token_contract_address_hash: btc, block_number: 1108)
    insert(:address, hash: Chain.SmartContract.burn_address_hash_string(), fetched_coin_balance: 100)
    insert(:address, fetched_coin_balance: 0)
    [low, high] = insert_list(2, :address, fetched_coin_balance: 17) |> Enum.map(& &1.hash) |> Enum.sort()

    [first] = Chain.fetch_token_holders_from_token_hash(btc, paging_options: %Explorer.PagingOptions{page_size: 1})
    assert %CurrentTokenBalance{address: %Chain.Address{hash: ^high}, value: value, token_id: nil} = first
    assert value == Decimal.new(17)
    page = %Explorer.PagingOptions{key: {value, high}, page_size: 1}
    assert [%{address_hash: ^low}] = Chain.fetch_token_holders_from_token_hash_for_csv(btc, paging_options: page)
    assert CurrentTokenBalance.count_token_holders_from_token_hash(btc) == 2
    assert {:ok, %{holder_count: 2} = token} = Chain.token_from_address_hash(btc)
    assert Chain.Token.fetch_token_counters(token) == {42, 2}
    assert [%{holder_count: 2}] = Chain.Token.list_top(@btc)
    assert Explorer.Etherscan.get_token_balance(btc, low).value == value
    assert Chain.fetch_last_token_balances(low) == []
  end
end
