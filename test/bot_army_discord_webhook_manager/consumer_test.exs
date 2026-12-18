defmodule BotArmyDiscordWebhookManager.ConsumerTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyDiscordWebhookManager.NATS.Consumer

  @app :bot_army_library_runtime
  @url "https://discord.com/api/webhooks/tavern-test"

  defmodule RecordingPoster do
    def post(url, payload) do
      send(
        Application.fetch_env!(:bot_army_discord_webhook_manager, :test_pid),
        {:posted, url, payload}
      )

      Application.get_env(:bot_army_discord_webhook_manager, :poster_result, {:ok, 204})
    end
  end

  setup do
    previous = Application.get_env(@app, :config_data)
    Application.put_env(@app, :config_data, %{"DISCORD_WEBHOOK_TAVERN" => @url})
    Application.put_env(:bot_army_discord_webhook_manager, :test_pid, self())

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(@app, :config_data),
        else: Application.put_env(@app, :config_data, previous)

      Application.delete_env(:bot_army_discord_webhook_manager, :test_pid)
      Application.delete_env(:bot_army_discord_webhook_manager, :poster_result)
    end)
  end

  defp send_message(payload) do
    body = Jason.encode!(%{"payload" => Map.merge(%{"channel" => "tavern"}, payload)})
    Consumer.handle_send(%{body: body}, RecordingPoster)
  end

  describe "image_url" do
    test "becomes one embed image on the webhook payload" do
      send_message(%{"content" => "hi", "image_url" => "https://img.example/a.png"})

      assert_received {:posted, @url, payload}
      assert payload["embeds"] == [%{image: %{url: "https://img.example/a.png"}}]
      assert payload["content"] == "hi"
    end

    test "is absent from the payload when not given" do
      send_message(%{"content" => "hi"})
      assert_received {:posted, @url, payload}
      refute Map.has_key?(payload, "embeds")
    end

    test "an empty or non-string image_url is ignored, not posted as a broken embed" do
      for bad <- ["", nil, 42, %{"url" => "x"}] do
        send_message(%{"content" => "hi", "image_url" => bad})
        assert_received {:posted, @url, payload}
        refute Map.has_key?(payload, "embeds"), inspect(bad)
      end
    end

    test "the payload survives JSON encoding, which is what Req does with it" do
      send_message(%{"content" => "hi", "image_url" => "https://img.example/a.png"})
      assert_received {:posted, _url, payload}

      assert %{"embeds" => [%{"image" => %{"url" => "https://img.example/a.png"}}]} =
               payload |> Jason.encode!() |> Jason.decode!()
    end
  end

  test "a message with no content is dropped without posting" do
    send_message(%{"content" => ""})
    refute_received {:posted, _, _}
  end
end
