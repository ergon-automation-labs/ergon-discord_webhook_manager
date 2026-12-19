defmodule BotArmyDiscordWebhookManager.DiscordPosterTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyDiscordWebhookManager.DiscordPoster.Req, as: Poster

  @closed %Req.TransportError{reason: :closed}

  defp script(replies) do
    {:ok, agent} = Agent.start_link(fn -> {replies, 0} end)

    request = fn _url, _opts ->
      Agent.get_and_update(agent, fn {[reply | rest], calls} -> {reply, {rest, calls + 1}} end)
    end

    {request, fn -> Agent.get(agent, &elem(&1, 1)) end}
  end

  test "a post that succeeds is sent once" do
    {request, calls} = script([{:ok, %{status: 204}}])
    assert Poster.post("u", %{}, request) == {:ok, 204}
    assert calls.() == 1
  end

  test "a closed connection is retried once, and the retry's answer is the result" do
    {request, calls} = script([{:error, @closed}, {:ok, %{status: 204}}])
    assert Poster.post("u", %{}, request) == {:ok, 204}
    assert calls.() == 2
  end

  test "a connection closed twice is an error after exactly two attempts" do
    {request, calls} = script([{:error, @closed}, {:error, @closed}, {:ok, %{status: 204}}])
    assert Poster.post("u", %{}, request) == {:error, @closed}
    assert calls.() == 2
  end

  test "a refusal from Discord is not retried" do
    {request, calls} = script([{:ok, %{status: 429, body: "slow"}}, {:ok, %{status: 204}}])
    assert Poster.post("u", %{}, request) == {:error, {429, "slow"}}
    assert calls.() == 1
  end

  test "a timeout is not retried, because the post may have landed" do
    timeout = %Req.TransportError{reason: :timeout}
    {request, calls} = script([{:error, timeout}, {:ok, %{status: 204}}])
    assert Poster.post("u", %{}, request) == {:error, timeout}
    assert calls.() == 1
  end
end
