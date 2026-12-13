# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.ZkSync.ViaNativeToken do
  @moduledoc "Via's base token exposes ERC-20 transfers with native BTC balances."

  import Ecto.Query
  alias Explorer.Chain.{Address, Address.CurrentTokenBalance, Hash, SmartContract, Token, TokenTransfer}

  {:ok, hash} = Hash.Address.cast(0x800A)
  @btc hash.bytes
  @address to_string(hash)
  @system_addresses [hash, @address, "0x" <> Base.encode16(hash.bytes)]
  @events %{
    TokenTransfer.constant() => :transfer,
    ("0x" <> Base.encode16(ExKeccak.hash_256("Mint(address,uint256)"), case: :lower)) => :mint,
    ("0x" <> Base.encode16(ExKeccak.hash_256("Withdrawal(address,bytes,uint256)"), case: :lower)) => :withdrawal
  }

  def address, do: @address
  def event(topic), do: @events[String.downcase(to_string(topic), :ascii)]
  def system_address?(hash), do: hash in @system_addresses

  def enabled? do
    Application.get_env(:explorer, :chain_type) == :zksync and Explorer.coin() == "BTC" and
      Application.get_env(:indexer, Indexer.Fetcher.ZkSync.BatchesStatusTracker, [])[:settle_from_l2_only] == true
  end

  def without_native(transfers),
    do: if(enabled?(), do: Enum.reject(transfers, &system_address?(&1.token_contract_address_hash)), else: transfers)

  def balances(hash) do
    if system_address?(hash) and enabled?() do
      from(a in Address,
        where: not is_nil(a.fetched_coin_balance),
        select: %CurrentTokenBalance{
          address_hash: a.hash,
          block_number: a.fetched_coin_balance_block_number,
          token_contract_address_hash: type(^@btc, Hash.Address),
          token_type: type(^"ERC-20", :string),
          value: type(a.fetched_coin_balance, :decimal)
        }
      )
      |> subquery()
    else
      CurrentTokenBalance
    end
  end

  def token_preload([token: [reputation: _] = nested] = spec),
    do: if(enabled?(), do: [token: {from(t in tokens()), nested}], else: spec)

  def token_preload(spec), do: spec

  def join_token(q) do
    case tokens() do
      Token -> join(q, :inner, [tt], t in assoc(tt, :token), as: :token)
      src -> join(q, :inner, [tt], t in ^src, as: :token, on: t.contract_address_hash == tt.token_contract_address_hash)
    end
  end

  # Sorting and pagination must see the same holder count as the token response.
  def tokens do
    if enabled?() do
      count = where(Address.count_with_fetched_coin_balance(), [a], a.hash != ^SmartContract.burn_address_hash_string())

      Token
      |> select_merge([t], %{
        holder_count:
          fragment("CASE ? WHEN ? THEN ? ELSE ? END", t.contract_address_hash, ^@btc, subquery(count), t.holder_count)
      })
      |> subquery()
    else
      Token
    end
  end
end
