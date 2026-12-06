defmodule AsciinemaWeb.Api.StreamController do
  use AsciinemaWeb, :controller
  alias Asciinema.{Accounts, Streaming}
  alias Asciinema.Streaming.Query, as: StreamQuery
  alias AsciinemaWeb.Api.AuthError

  plug :authenticate
  plug :check_streaming_enabled
  plug :load_stream when action in [:update, :delete]
  plug :authorize, :stream when action in [:update, :delete]

  @default_index_limit 10

  def index(conn, %{"cursor" => cursor} = params) when is_binary(cursor) do
    {stream_id, prefix} = decode_cursor(cursor)
    paginate(conn, stream_id, prefix, params["limit"])
  end

  def index(conn, params) do
    paginate(conn, nil, params["prefix"], params["limit"])
  end

  defp paginate(conn, stream_id, prefix, limit) do
    limit = if limit, do: String.to_integer(limit), else: @default_index_limit

    result =
      %StreamQuery{
        scope: :system,
        filters: [{:user, conn.assigns.current_user}, {:prefix, prefix}],
        sort: :id
      }
      |> Streaming.cursor_paginate(stream_id, limit)

    conn
    |> put_pagination_header(result, prefix, limit)
    |> render(:index, streams: result.entries)
  end

  def create(conn, %{"run_token" => _token}) do
    render_error(conn, :unprocessable_entity, :resume_requires_update)
  end

  def create(conn, params) do
    render_result(conn, Streaming.create_stream(conn.assigns.current_user, params))
  end

  def update(conn, params) do
    render_result(conn, Streaming.update_stream(conn.assigns.stream, params))
  end

  def delete(conn, _params) do
    {:ok, _} = Streaming.delete_stream(conn.assigns.stream)

    send_resp(conn, :no_content, "")
  end

  defp render_result(conn, {:ok, stream}), do: render(conn, :show, stream: stream)
  defp render_result(conn, {:error, :not_found}), do: render_error(conn, :not_found, :not_found)

  defp render_result(conn, {:error, :run_superseded}),
    do: render_error(conn, :conflict, :run_superseded)

  defp render_result(conn, {:error, reason}),
    do: render_error(conn, :unprocessable_entity, reason)

  defp render_error(conn, status, reason) do
    conn
    |> put_status(status)
    |> render(:error, reason: reason)
  end

  defp authenticate(conn, _opts) do
    with {_username, token} <- get_basic_auth(conn),
         {:ok, cli} <- Accounts.fetch_cli(token),
         true <- Accounts.cli_registered?(cli) do
      assign(conn, :current_user, cli.user)
    else
      result ->
        AuthError.render_error(conn, auth_kind(result))
    end
  end

  defp auth_kind(nil), do: :missing
  defp auth_kind({:error, :token_invalid}), do: :invalid
  defp auth_kind({:error, :token_not_found}), do: :no_account
  defp auth_kind({:error, :cli_revoked}), do: :revoked
  defp auth_kind(false), do: :no_account

  defp check_streaming_enabled(conn, _opts) do
    if conn.assigns.current_user.streaming_enabled do
      conn
    else
      conn
      |> put_status(:forbidden)
      |> render(:error, reason: :access_denied, message: "Streaming is disabled for this account")
      |> halt()
    end
  end

  defp load_stream(conn, _opts) do
    case Streaming.lookup_stream(conn.params["id"], true) do
      nil ->
        conn
        |> put_status(:not_found)
        |> render(:error, reason: :not_found)
        |> halt()

      stream ->
        assign(conn, :stream, stream)
    end
  end

  defp put_pagination_header(conn, %{has_more: true, last_id: stream_id}, prefix, limit) do
    cursor = encode_cursor(stream_id, prefix)
    next_url = url(~p"/api/v1/user/streams?cursor=#{cursor}&limit=#{limit}")
    put_resp_header(conn, "link", ~s(<#{next_url}>; rel="next"))
  end

  defp put_pagination_header(conn, _result, _prefix, _params), do: conn

  defp encode_cursor(stream_id, prefix) do
    %{id: stream_id, prefix: prefix}
    |> Jason.encode!()
    |> Base.encode64()
  end

  defp decode_cursor(cursor) do
    %{"id" => stream_id, "prefix" => prefix} =
      cursor
      |> Base.decode64!()
      |> Jason.decode!()

    {stream_id, prefix}
  end
end
