# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.ZkSync.ViaNativeBalances do
  @moduledoc "Batch-end operator payments have no receipt. Their logs only schedule native balance reads."

  alias EthereumJSONRPC.Logs
  alias Explorer.Chain.{SmartContract, ZkSync.ViaNativeToken}

  def fetch(blocks, receipt_logs, rpc) do
    if ViaNativeToken.enabled?() do
      occupied = MapSet.new(blocks.transactions_params, & &1.block_number)
      empty = for b <- blocks.blocks_params, b.number > 0, b.number not in occupied, into: %{}, do: {b.number, b.hash}

      with {:ok, logs} <- block_logs(empty, rpc), do: {:ok, balances(logs ++ receipt_logs)}
    else
      {:ok, MapSet.new()}
    end
  end

  defp block_logs(empty, _) when map_size(empty) == 0, do: {:ok, []}

  defp block_logs(empty, rpc) do
    requests = for {id, hash} <- empty, do: Logs.request(id, %{block_hash: hash, address: ViaNativeToken.address()})

    with {:ok, replies} <- EthereumJSONRPC.json_rpc(requests, rpc) do
      if is_list(replies) and Enum.sort(Enum.map(replies, & &1[:id])) == Enum.sort(Map.keys(empty)) and
           Enum.all?(replies, &canonical?(&1, empty)),
         do: Logs.from_responses(replies),
         else: {:error, :inconsistent_block_logs}
    end
  end

  defp canonical?(%{id: id, result: logs}, blocks) when is_list(logs) do
    Enum.all?(logs, fn log ->
      log["blockHash"] == blocks[id] and EthereumJSONRPC.quantity_to_integer(log["blockNumber"]) == id and
        log["removed"] != true
    end)
  end

  defp canonical?(reply, _), do: Map.has_key?(reply, :error)

  defp balances(logs) do
    for %{first_topic: topic} = log <- logs,
        ViaNativeToken.system_address?(log.address_hash),
        event = ViaNativeToken.event(topic),
        topic <- if(event == :transfer, do: [log.second_topic, log.third_topic], else: [log.second_topic]),
        account = Explorer.Helper.truncate_address_hash(topic),
        account != SmartContract.burn_address_hash_string(),
        into: MapSet.new(),
        do: %{address_hash: account, block_number: log.block_number}
  end
end
