defmodule BotArmyDiscordWebhookManager.NATS.Consumer do
  @moduledoc """
  Subscribes to bridge.discord.message.send and routes to Discord webhooks.

  Payload format:
    {
      "payload": {
        "bot_name": "dispatcher",
        "channel": "alerts",      -- optional; falls back to routing table
        "content": "...",         -- required
        "username": "Dispatcher",  -- optional; shown as sender in Discord
        "image_url": "..."        -- optional; posts as a Discord embed image
      }
    }

  Fire-and-forget — no reply expected. Never crashes on bad payloads.
  """

  use GenServer
  require Logger

  alias BotArmyDiscordWebhookManager.{WebhookConfig, DiscordPoster}

  @reconnect_delay_ms 5000
  @registry_heartbeat_ms 20_000
  @version Mix.Project.config()[:version]

  @subjects [
    %{
      subject: "bridge.discord.message.send",
      type: :subscribe,
      description: "Post message to Discord channel via webhook"
    }
  ]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Logger.info("[Consumer] Starting Discord Webhook Manager consumer")
    poster = Keyword.get(opts, :discord_poster, DiscordPoster.Req)
    state = %{subscriptions: [], conn: nil, poster: poster}
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5000) do
      {:ok, conn} ->
        BotArmyLibraryRuntime.NATS.Connection.subscribe_to_status()
        Logger.info("[Consumer] Connected to NATS, subscribing")
        subscriptions = subscribe_to_subjects(conn)

        deployment_status =
          Application.get_env(:bot_army_discord_webhook_manager, :deployment_status, "deployed")

        BotArmyLibraryRuntime.Registry.register(
          "discord_webhook_manager",
          @subjects,
          @version,
          deployment_status
        )

        Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
        {:noreply, %{state | subscriptions: subscriptions, conn: conn}}

      {:error, _reason} ->
        Logger.warning("[Consumer] NATS not ready, will retry")
        Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    BotArmyLibraryRuntime.Tracing.with_consumer_span(msg.topic, Map.get(msg, :headers), fn ->
      case msg.topic do
        "bridge.discord.message.send" -> handle_send(msg, state.poster)
        _ -> :ok
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("[Consumer] Disconnected from NATS, will reconnect")
    Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
    {:noreply, %{state | subscriptions: [], conn: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:reconnect, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:registry_heartbeat, state) do
    if state.subscriptions != [] do
      BotArmyLibraryRuntime.Registry.register("discord_webhook_manager", @subjects, @version)
      Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
    end

    {:noreply, state}
  end

  defp subscribe_to_subjects(conn) do
    ["bridge.discord.message.send"]
    |> Enum.map(&subscribe_to_subject(conn, &1))
    |> Enum.filter(&(not is_nil(&1)))
  end

  defp subscribe_to_subject(conn, subject) do
    case Gnat.sub(conn, self(), subject) do
      {:ok, sub} ->
        Logger.info("[Consumer] Subscribed to #{subject}")
        sub

      {:error, reason} ->
        Logger.error("[Consumer] Failed to subscribe to #{subject}: #{inspect(reason)}")
        nil
    end
  end

  @doc false
  def handle_send(msg, poster) do
    with {:ok, envelope} <- Jason.decode(msg.body),
         {:ok, fields} <- extract_send_fields(envelope),
         {:ok, url} <- resolve_webhook_url(fields.channel) do
      post_to_discord(poster, url, fields)
    else
      {:error, %Jason.DecodeError{} = err} ->
        Logger.warning("[Consumer] Failed to decode message: #{inspect(err)}")

      {:error, :missing_content} ->
        Logger.warning("[Consumer] Missing or empty content field, dropping")

      {:error, {:no_url, ch}} ->
        Logger.error("[Consumer] No webhook URL for channel #{ch}, dropping")
    end
  end

  # Progress for `make stuck-check`. This bot has no queue and no schedule, so quiet is normal:
  # a successful post is progress and clears the depth, and every post Discord refuses adds one
  # to the depth. A webhook that starts failing after a success reads STUCK; one that has failed
  # since boot has never made progress, so it reads LIVE, not STUCK. A bot with nothing to post
  # reads idle. A malformed message and a channel with no webhook URL are not waiting work: the
  # first is the sender's fault, the second a configuration gap that no retry can close, and
  # counting it would read STUCK until the next success. Both are logged and dropped. The counter
  # lives in the consumer process because `handle_send/2` runs inline in it.
  defp record_post_ok do
    Process.put(:post_failures, 0)
    BotArmyLibraryRuntime.Progress.touch(:poster, queue_depth: 0)
  end

  defp record_post_failed do
    failures = Process.get(:post_failures, 0) + 1
    Process.put(:post_failures, failures)
    BotArmyLibraryRuntime.Progress.depth(:poster, failures)
  end

  defp extract_send_fields(envelope) do
    payload = Map.get(envelope, "payload", %{})
    content = Map.get(payload, "content")

    if is_binary(content) and content != "" do
      bot_name = Map.get(payload, "bot_name", "")
      channel = Map.get(payload, "channel") || WebhookConfig.channel_for_bot(bot_name)
      username = Map.get(payload, "username", bot_name)
      image_url = Map.get(payload, "image_url")

      {:ok,
       %{
         content: content,
         bot_name: bot_name,
         channel: channel,
         username: username,
         image_url: image_url
       }}
    else
      {:error, :missing_content}
    end
  end

  defp resolve_webhook_url(channel) do
    case WebhookConfig.url_for_channel(channel) do
      nil -> {:error, {:no_url, channel}}
      url -> {:ok, url}
    end
  end

  defp post_to_discord(poster, url, %{
         content: content,
         username: username,
         channel: ch,
         bot_name: bot,
         image_url: image_url
       }) do
    discord_payload = %{"content" => content, "username" => username}

    discord_payload =
      if is_binary(image_url) and image_url != "" do
        Map.put(
          discord_payload,
          "embeds",
          [%{image: %{url: image_url}}]
        )
      else
        discord_payload
      end

    case poster.post(url, discord_payload) do
      {:ok, _} ->
        record_post_ok()
        Logger.info("[Consumer] Posted to Discord ##{ch} for #{bot}")

      {:error, reason} ->
        record_post_failed()
        Logger.error("[Consumer] Failed to post to Discord ##{ch}: #{inspect(reason)}")
    end
  end
end
