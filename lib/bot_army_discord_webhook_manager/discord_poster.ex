defmodule BotArmyDiscordWebhookManager.DiscordPoster do
  @moduledoc """
  Behaviour for posting to Discord webhooks.
  Production: BotArmyDiscordWebhookManager.DiscordPoster.Req
  Tests: DiscordPosterMock (via Mox)
  """

  @callback post(url :: String.t(), payload :: map()) :: {:ok, any()} | {:error, any()}
end

defmodule BotArmyDiscordWebhookManager.DiscordPoster.Req do
  @moduledoc "Real Discord webhook poster via Req HTTP."

  @behaviour BotArmyDiscordWebhookManager.DiscordPoster

  @impl true
  def post(url, payload, request \\ &Req.post/2) do
    case request.(url, json: payload) do
      {:error, %{reason: :closed}} -> classify(request.(url, json: payload))
      other -> classify(other)
    end
  end

  # A closed connection is retried once: it is a pooled connection Discord closed while idle,
  # which fails before the request is sent, so a retry cannot post twice. A timeout is not
  # retried, because the post may already have landed.
  defp classify({:ok, %{status: status}}) when status in 200..299, do: {:ok, status}
  defp classify({:ok, %{status: status, body: body}}), do: {:error, {status, body}}
  defp classify({:error, reason}), do: {:error, reason}
end
