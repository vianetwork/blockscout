# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.ZkSync.ViaStateChanges do
  @moduledoc "Via receipts record native value movements and the fees and refunds that survive failed execution."

  import Ecto.Query
  alias Explorer.{Chain, Chain.SmartContract.Proxy.Models.Implementation}
  alias Explorer.Chain.{Address, Address.CoinBalance, Hash, Log, Transaction.StateChange, Wei, ZkSync.ViaNativeToken}

  def entries(tx, options) do
    {current, later} =
      Log.join_transaction_query()
      |> Log.join_address_mapping_query()
      |> where([l, _, a], coalesce(a.address_hash, l.address_hash) == type(^ViaNativeToken.address(), Hash.Address))
      |> where([l, t], l.block_number == ^tx.block_number and t.block_hash == ^tx.block_hash and t.index >= ^tx.index)
      |> where([l, t], is_nil(l.block_hash) or l.block_hash == t.block_hash)
      |> where([l, t], is_nil(l.transaction_hash) or l.transaction_hash == t.hash)
      |> select_merge([l, t, a], %{transaction_index: t.index, address_hash: coalesce(a.address_hash, l.address_hash)})
      |> Chain.select_repo(options).all()
      |> Log.prepare_optimized_fields(options)
      |> Enum.split_with(&(&1.transaction_index == tx.index))

    changes = Map.reject(net(current), fn {_, diff} -> diff == 0 end)
    remaining = net(later)

    addresses =
      where(Address, [a], a.hash in ^Map.keys(changes))
      |> join(:left, [a], b in CoinBalance, on: a.hash == b.address_hash and b.block_number == ^tx.block_number)
      |> preload(^[:scam_badge, :names, :smart_contract, Implementation.proxy_implementations_association()])
      |> select([a, b], {a.hash, {a, b.value}})
      |> Chain.select_repo(options).all()
      |> Map.new()

    for {hash, diff} <- Enum.sort_by(changes, fn {hash, _} -> hash.bytes end) do
      {address, final} = Map.get(addresses, hash, {%Address{hash: hash}, nil})
      entry = %StateChange{address: address, coin_or_token_transfers: :coin, miner?: false, balance_diff: wei(diff)}

      if final do
        # Undo later movements because coin balances are snapshots at the end of the block.
        result = Decimal.to_integer(final.value) - Map.get(remaining, hash, 0)
        %{entry | balance_before: wei(result - diff), balance_after: wei(result)}
      else
        entry
      end
    end
  end

  defp net(logs) do
    for log <- logs, {hash, amount} <- movements(log), reduce: %{} do
      acc -> Map.update(acc, hash, amount, &(&1 + amount))
    end
  end

  defp movements(log) do
    case {ViaNativeToken.event(log.first_topic), log.data} do
      {:transfer, %{bytes: <<n::256>>}} -> [{account(log.second_topic), -n}, {account(log.third_topic), n}]
      {:mint, %{bytes: <<n::256>>}} -> [{account(log.second_topic), n}]
      # Withdrawal burns the contract's credit after Transfer debits the sender.
      {:withdrawal, %{bytes: <<_::256, n::256, _::binary>>}} -> [{log.address_hash, -n}]
      _ -> []
    end
  end

  defp account(topic), do: Chain.string_to_address_hash_or_nil(Explorer.Helper.truncate_address_hash(topic))
  defp wei(n), do: %Wei{value: Decimal.new(n)}
end
