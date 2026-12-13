# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.ZkSyncViaTokenTest do
  use BlockScoutWeb.ConnCase

  alias Explorer.Chain
  alias Indexer.Fetcher.ZkSync.BatchesStatusTracker
  alias Plug.Conn.Query

  @btc "0x000000000000000000000000000000000000800a"

  test "GraphQL transfer tokens and search pagination agree on the native BTC holder count", %{conn: conn} do
    config = Application.fetch_env!(:indexer, BatchesStatusTracker)
    explorer = for key <- [:chain_type, :coin], do: {key, Application.fetch_env!(:explorer, key)}
    on_exit(fn -> Application.put_all_env(explorer: explorer, indexer: [{BatchesStatusTracker, config}]) end)
    Application.put_all_env(explorer: [chain_type: :zksync, coin: "BTC"])
    Application.put_env(:indexer, BatchesStatusTracker, Keyword.merge(config, settle_from_l2_only: true))

    insert_list(2, :address, fetched_coin_balance: 1)
    address = insert(:address, hash: Chain.string_to_address_hash_or_nil(@btc))
    insert(:token, contract_address: address, name: "Bitcoin", symbol: "BTC", fiat_value: nil, holder_count: 0)
    insert(:token_transfer, token_contract_address: address, transaction: insert(:transaction))

    query = """
    { token_transfers(token_contract_address_hash: "#{@btc}", first: 1) { edges { node { token { holder_count } } } } }
    """

    result = post(conn, "/api/v1/graphql", query: query) |> json_response(200)
    assert get_in(result, ["data", "token_transfers", "edges", Access.at(0), "node", "token", "holder_count"]) == 2

    {items, _} = Chain.Search.joint_search(%Explorer.PagingOptions{page_size: 51}, @btc, api?: true)
    assert [%{holder_count: 2}] = Enum.filter(items, &(&1.type == "token"))

    insert_list(49, :token, symbol: "BTC", fiat_value: nil, holder_count: 3)
    insert(:token, symbol: "BTC", name: "Alternative", fiat_value: nil, holder_count: 1)
    page = get(conn, "/api/v2/search", q: "BTC") |> json_response(200)
    assert List.last(page["items"])["name"] == "Bitcoin"
    params = page["next_page_params"] |> Query.encode() |> Query.decode()
    assert params["token"]["holder_count"] == "2"
    assert %{"items" => [%{"name" => "Alternative"}]} = get(conn, "/api/v2/search", params) |> json_response(200)
  end
end
