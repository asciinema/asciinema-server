defmodule AsciinemaWeb.Api.StreamControllerTest do
  use AsciinemaWeb.ConnCase, async: true
  import Asciinema.Factory
  alias Asciinema.{Accounts, Repo, Streaming}

  @next_link_regex ~r/<([^>]+)>; rel="next"/

  setup(context) do
    [token: Map.get(context, :token, "9da34ff4-9bf7-45d4-aa88-98c933b15a3f")]
  end

  describe "index without authentication" do
    test "fails", %{conn: conn} do
      conn = get(conn, ~p"/api/v1/user/streams")

      assert %{"type" => "unauthenticated", "message" => "Missing installation ID"} =
               json_response(conn, 401)
    end
  end

  describe "index with malformed install ID" do
    setup [:authenticate]

    @tag token: "not-a-uuid"
    test "fails", %{conn: conn} do
      conn = get(conn, ~p"/api/v1/user/streams")

      assert %{"type" => "unauthenticated", "message" => "Invalid installation ID"} =
               json_response(conn, 401)
    end
  end

  describe "index with unknown install ID" do
    setup [:authenticate]

    test "fails", %{conn: conn} do
      conn = get(conn, ~p"/api/v1/user/streams")

      assert %{"type" => "account_required", "message" => "This action requires an account"} =
               json_response(conn, 401)
    end
  end

  describe "index with unregistered CLI" do
    setup [:register_cli, :authenticate]

    @tag user: [email: nil]
    test "fails", %{conn: conn} do
      conn = get(conn, ~p"/api/v1/user/streams")

      assert %{"type" => "account_required", "message" => "This action requires an account"} =
               json_response(conn, 401)
    end
  end

  describe "index with revoked CLI" do
    setup [:register_cli, :revoke_cli, :authenticate]

    test "fails", %{conn: conn} do
      conn = get(conn, ~p"/api/v1/user/streams")

      assert %{"type" => "unauthenticated", "message" => "This installation ID has been revoked"} =
               json_response(conn, 401)
    end
  end

  describe "index with registered CLI" do
    setup [:register_cli, :authenticate]

    test "responds with empty array when no streams exist for authenticated user", %{conn: conn} do
      insert(:stream)

      conn = get(conn, ~p"/api/v1/user/streams")

      assert [] = json_response(conn, 200)
    end

    test "responds with user's streams sorted by ID (asc)", %{conn: conn, cli: cli} do
      %{id: id1} =
        insert(:stream,
          user: cli.user,
          public_token: "foobar1234567890",
          producer_token: "bazqux1",
          title: "Stream 1"
        )

      %{id: id2} =
        insert(:stream,
          user: cli.user,
          public_token: "abcdef0987654321",
          producer_token: "bazqux2",
          title: "Stream 2"
        )

      insert(:stream, title: "Stream 3")

      conn = get(conn, ~p"/api/v1/user/streams")

      assert [
               %{
                 "id" => ^id1,
                 "url" => "http://localhost:4001/s/" <> _,
                 "ws_producer_url" => "ws://localhost:4001/ws/S/" <> _,
                 "audio_url" => _,
                 "title" => "Stream 1",
                 "description" => _,
                 "visibility" => _
               },
               %{
                 "id" => ^id2,
                 "url" => "http://localhost:4001/s/" <> _,
                 "ws_producer_url" => "ws://localhost:4001/ws/S/" <> _,
                 "audio_url" => _,
                 "title" => "Stream 2",
                 "description" => _,
                 "visibility" => _
               }
             ] = json_response(conn, 200)
    end

    test "filters streams by public token prefix", %{conn: conn, cli: cli} do
      insert(:stream, user: cli.user, public_token: "foobar1234567890", title: "Stream 1")
      insert(:stream, public_token: "fooxxx1234567890")
      insert(:stream, user: cli.user, public_token: "abcdef0987654321")

      conn = get(conn, ~p"/api/v1/user/streams?prefix=foo")

      assert [
               %{
                 "id" => _,
                 "url" => "http://localhost:4001/s/" <> _,
                 "ws_producer_url" => "ws://localhost:4001/ws/S/" <> _,
                 "audio_url" => _,
                 "title" => "Stream 1",
                 "description" => _,
                 "visibility" => _
               }
             ] = json_response(conn, 200)
    end

    test "limits results to 10 streams by default", %{conn: conn, cli: cli} do
      insert_list(12, :stream, user: cli.user)

      conn = get(conn, ~p"/api/v1/user/streams")

      streams = json_response(conn, 200)
      assert length(streams) == 10
    end

    test "respects hard limit of 100 for limit parameter", %{conn: conn, cli: cli} do
      insert_list(101, :stream, user: cli.user)

      conn = get(conn, ~p"/api/v1/user/streams?limit=150")

      streams = json_response(conn, 200)
      assert length(streams) == 100
    end

    test "provides pagination chain through Link headers", %{conn: conn, cli: cli} do
      streams = insert_list(10, :stream, user: cli.user)

      # Start with first page, no cursor/limit specified (should use defaults)
      conn = get(conn, ~p"/api/v1/user/streams?limit=3")
      response = json_response(conn, 200)
      assert length(response) == 3

      # Verify we got the first 3 streams
      expected_ids = streams |> Enum.take(3) |> Enum.map(& &1.id)
      actual_ids = response |> Enum.map(& &1["id"])
      assert actual_ids == expected_ids

      # Check Link header format and extract next URL
      [link_header] = get_resp_header(conn, "link")
      assert link_header =~ @next_link_regex
      next_url = Regex.run(@next_link_regex, link_header) |> List.last()

      # Assert on the shape of the next link
      assert next_url =~ ~r/\/api\/v1\/user\/streams\?cursor=[A-Za-z0-9+\/=%]+&limit=3/

      # Follow the next link
      conn = get(conn, next_url)
      response = json_response(conn, 200)
      assert length(response) == 3

      # Verify we got the next 3 streams
      expected_ids = streams |> Enum.drop(3) |> Enum.take(3) |> Enum.map(& &1.id)
      actual_ids = response |> Enum.map(& &1["id"])
      assert actual_ids == expected_ids

      # Check Link header and extract next URL
      [link_header] = get_resp_header(conn, "link")
      assert link_header =~ @next_link_regex
      next_url = Regex.run(@next_link_regex, link_header) |> List.last()

      # Follow the next link
      conn = get(conn, next_url)
      response = json_response(conn, 200)
      assert length(response) == 3

      # Verify we got the next 3 streams
      expected_ids = streams |> Enum.drop(6) |> Enum.take(3) |> Enum.map(& &1.id)
      actual_ids = response |> Enum.map(& &1["id"])
      assert actual_ids == expected_ids

      # Check Link header and extract next URL
      [link_header] = get_resp_header(conn, "link")
      assert link_header =~ @next_link_regex
      next_url = Regex.run(@next_link_regex, link_header) |> List.last()

      # Follow the next link - should be the last page
      conn = get(conn, next_url)
      response = json_response(conn, 200)
      assert length(response) == 1

      # Verify we got the last stream
      expected_ids = streams |> Enum.drop(9) |> Enum.take(1) |> Enum.map(& &1.id)
      actual_ids = response |> Enum.map(& &1["id"])
      assert actual_ids == expected_ids

      # No more pages - should have no Link header
      assert [] = get_resp_header(conn, "link")
    end

    test "preserves prefix in cursor", %{conn: conn, cli: cli} do
      %{id: id1} = insert(:stream, user: cli.user, public_token: "foo1234567890123")
      %{id: id2} = insert(:stream, user: cli.user, public_token: "foo1234567890124")
      %{id: id3} = insert(:stream, user: cli.user, public_token: "foo1234567890125")
      insert(:stream, user: cli.user, public_token: "bar1234567890123")

      # Start with first page with prefix filter "foo"
      conn = get(conn, ~p"/api/v1/user/streams?prefix=foo&limit=2")
      assert [%{"id" => ^id1}, %{"id" => ^id2}] = json_response(conn, 200)

      [link_header] = get_resp_header(conn, "link")
      next_url = Regex.run(@next_link_regex, link_header) |> List.last()

      # Follow the next link with prefix filter override (should be ignored)
      conn = get(conn, next_url <> "&prefix=bar")
      assert [%{"id" => ^id3}] = json_response(conn, 200)
    end

    @tag user: [streaming_enabled: false]
    test "responds with 403 when user has streaming disabled", %{conn: conn, cli: cli} do
      insert(:stream, user: cli.user)

      conn = get(conn, ~p"/api/v1/user/streams")

      assert %{"type" => "access_denied", "message" => "Streaming is disabled for this account"} =
               json_response(conn, 403)
    end
  end

  describe "create stream without authentication" do
    test "fails", %{conn: conn} do
      conn = post(conn, ~p"/api/v1/streams")

      assert %{"type" => "unauthenticated", "message" => "Missing installation ID"} =
               json_response(conn, 401)
    end
  end

  describe "create stream with unknown install ID" do
    setup [:authenticate]

    test "fails", %{conn: conn} do
      conn = post(conn, ~p"/api/v1/streams")

      assert %{"type" => "account_required", "message" => "This action requires an account"} =
               json_response(conn, 401)
    end
  end

  describe "create stream with unregistered CLI" do
    setup [:register_cli, :authenticate]

    @tag user: [email: nil]
    test "fails", %{conn: conn} do
      conn = post(conn, ~p"/api/v1/streams")

      assert %{"type" => "account_required", "message" => "This action requires an account"} =
               json_response(conn, 401)
    end
  end

  describe "create stream with revoked CLI" do
    setup [:register_cli, :revoke_cli, :authenticate]

    test "fails", %{conn: conn} do
      conn = post(conn, ~p"/api/v1/streams")

      assert %{"type" => "unauthenticated", "message" => "This installation ID has been revoked"} =
               json_response(conn, 401)
    end
  end

  describe "create stream with registered CLI" do
    setup [:register_cli, :authenticate]

    @tag user: [streaming_enabled: true]
    test "succeeds when user has streaming enabled", %{conn: conn} do
      conn = post(conn, ~p"/api/v1/streams")

      assert %{
               "id" => _,
               "url" => "http://localhost:4001/s/" <> _,
               "ws_producer_url" => "ws://localhost:4001/ws/S/" <> _,
               "audio_url" => nil,
               "live" => false,
               "title" => nil,
               "description" => nil,
               "visibility" => "unlisted"
             } = json_response(conn, 200)
    end

    @tag user: [streaming_enabled: false]
    test "fails when user has streaming disabled", %{conn: conn} do
      conn = post(conn, ~p"/api/v1/streams")

      assert %{"type" => "access_denied", "message" => "Streaming is disabled for this account"} =
               json_response(conn, 403)
    end

    @tag user: [live_stream_limit: 2]
    test "succeeds for non-live stream when live stream limit reached", %{conn: conn, cli: cli} do
      insert(:stream, user: cli.user, live: false)
      insert_list(2, :stream, user: cli.user, live: true)

      # { live: false } is implicit here
      conn = post(conn, ~p"/api/v1/streams")

      assert json_response(conn, 200)
    end

    @tag user: [live_stream_limit: 2]
    test "succeeds for live stream when below live stream limit", %{conn: conn, cli: cli} do
      insert(:stream, user: cli.user, live: false)
      insert(:stream, user: cli.user, live: true)

      conn = post(conn, ~p"/api/v1/streams", %{"live" => true})

      assert %{"live" => true, "run_token" => token, "ws_producer_url" => ws_url} =
               json_response(conn, 200)

      assert is_binary(token)
      assert %{"run_token" => ^token} = URI.decode_query(URI.parse(ws_url).query)
    end

    @tag user: [live_stream_limit: 0]
    test "fails for live stream when live stream limit is 0", %{conn: conn, cli: cli} do
      insert(:stream, user: cli.user, live: false)

      conn = post(conn, ~p"/api/v1/streams", %{"live" => true})

      assert %{
               "type" => "live_stream_limit_reached",
               "message" => "Maximum 0 live streams reached"
             } = json_response(conn, 422)
    end

    @tag user: [live_stream_limit: 2]
    test "fails for live stream when live stream limit reached", %{conn: conn, cli: cli} do
      insert(:stream, user: cli.user, live: false)
      insert_list(2, :stream, user: cli.user, live: true)

      conn = post(conn, ~p"/api/v1/streams", %{"live" => true})

      assert %{
               "type" => "live_stream_limit_reached",
               "message" => "Maximum 2 live streams reached"
             } = json_response(conn, 422)
    end
  end

  describe "update without authentication" do
    test "fails", %{conn: conn} do
      stream = insert(:stream)

      conn = put(conn, ~p"/api/v1/streams/#{stream.id}", %{"title" => "New title"})

      assert %{"type" => "unauthenticated", "message" => "Missing installation ID"} =
               json_response(conn, 401)
    end
  end

  describe "update with unknown install ID" do
    setup [:authenticate]

    test "fails", %{conn: conn} do
      stream = insert(:stream)

      conn = put(conn, ~p"/api/v1/streams/#{stream.id}", %{"title" => "New title"})

      assert %{"type" => "account_required", "message" => "This action requires an account"} =
               json_response(conn, 401)
    end
  end

  describe "update with unregistered CLI" do
    setup [:register_cli, :authenticate]

    @tag user: [email: nil]
    test "fails", %{conn: conn} do
      stream = insert(:stream)

      conn = put(conn, ~p"/api/v1/streams/#{stream.id}", %{"title" => "New title"})

      assert %{"type" => "account_required", "message" => "This action requires an account"} =
               json_response(conn, 401)
    end
  end

  describe "update with revoked CLI" do
    setup [:register_cli, :revoke_cli, :authenticate]

    test "fails", %{conn: conn} do
      stream = insert(:stream)

      conn = put(conn, ~p"/api/v1/streams/#{stream.id}", %{"title" => "New title"})

      assert %{"type" => "unauthenticated", "message" => "This installation ID has been revoked"} =
               json_response(conn, 401)
    end
  end

  describe "update with registered CLI" do
    setup [:register_cli, :authenticate]

    test "succeeds when attrs are valid", %{conn: conn, cli: cli} do
      stream =
        insert(:stream,
          user: cli.user,
          public_token: "foobar1234567890",
          producer_token: "bazqux",
          title: "Original title",
          description: "Original description"
        )

      conn =
        put(conn, ~p"/api/v1/streams/#{stream.id}", %{
          "title" => "New title",
          "description" => "New description",
          "audio_url" => "http://icecast.example.com/stream"
        })

      assert %{
               "id" => _,
               "url" => "http://localhost:4001/s/foobar1234567890",
               "ws_producer_url" => "ws://localhost:4001/ws/S/bazqux",
               "audio_url" => "http://icecast.example.com/stream",
               "title" => "New title",
               "live" => false,
               "description" => "New description",
               "visibility" => "unlisted"
             } = json_response(conn, 200)
    end

    test "succeeds when using public token", %{conn: conn, cli: cli} do
      _stream =
        insert(:stream,
          user: cli.user,
          public_token: "foobar1234567890",
          producer_token: "bazqux",
          title: "Original title"
        )

      conn =
        put(conn, ~p"/api/v1/streams/foobar1234567890", %{
          "title" => "New title via token"
        })

      assert %{
               "id" => _,
               "url" => "http://localhost:4001/s/foobar1234567890",
               "ws_producer_url" => "ws://localhost:4001/ws/S/bazqux",
               "title" => "New title via token",
               "visibility" => "unlisted"
             } = json_response(conn, 200)
    end

    test "fails when attrs are not valid", %{conn: conn, cli: cli} do
      stream = insert(:stream, user: cli.user)

      conn = put(conn, ~p"/api/v1/streams/#{stream.id}", %{"audio_url" => "lol"})

      assert %{
               "type" => "validation_failed",
               "message" => "Validation failed",
               "details" => [%{"field" => "audio_url", "message" => "has invalid format"}]
             } = json_response(conn, 422)
    end

    @tag user: [streaming_enabled: false]
    test "fails when streaming is disabled", %{conn: conn, cli: cli} do
      stream = insert(:stream, user: cli.user)

      conn = put(conn, ~p"/api/v1/streams/#{stream.id}", %{"title" => "New title"})

      assert %{"type" => "access_denied", "message" => "Streaming is disabled for this account"} =
               json_response(conn, 403)
    end

    @tag user: [live_stream_limit: 2]
    test "succeeds when setting live while below live stream limit", %{conn: conn, cli: cli} do
      insert(:stream, user: cli.user, live: true)
      stream = insert(:stream, user: cli.user, live: false)

      conn =
        put(conn, ~p"/api/v1/streams/#{stream.id}", %{"live" => true, "title" => "Going live"})

      assert %{"live" => true, "title" => "Going live", "run_token" => token} =
               json_response(conn, 200)

      assert is_binary(token)
    end

    @tag user: [live_stream_limit: 1]
    test "expiry frees capacity without superseding the run", %{conn: conn, cli: cli} do
      stream = insert(:stream, user: cli.user)
      path = ~p"/api/v1/streams/#{stream.id}"

      assert %{"run_token" => token, "ws_producer_url" => url} =
               conn |> patch(path, %{"live" => true}) |> json_response(200)

      stream
      |> Ecto.Changeset.change(last_activity_at: ~U[2020-01-01 00:00:00Z])
      |> Repo.update!()

      assert Streaming.mark_inactive_streams_offline() == 1
      occupied = insert(:stream, user: cli.user, live: true)
      resume = %{"live" => true, "run_token" => token}

      assert %{"type" => "live_stream_limit_reached"} =
               conn |> patch(path, resume) |> json_response(422)

      Repo.delete!(occupied)

      for _ <- 1..2 do
        assert %{"live" => true, "run_token" => ^token, "ws_producer_url" => ^url} =
                 conn |> patch(path, resume) |> json_response(200)
      end
    end

    test "another start supersedes the run but a metadata update does not", %{
      conn: conn,
      cli: cli
    } do
      stream = insert(:stream, user: cli.user)
      path = ~p"/api/v1/streams/#{stream.id}"

      assert %{"run_token" => old_token} =
               conn |> patch(path, %{"live" => true}) |> json_response(200)

      assert %{"run_token" => ^old_token, "title" => "New title"} =
               conn |> patch(path, %{"title" => "New title"}) |> json_response(200)

      assert %{"run_token" => new_token} =
               conn |> patch(path, %{"live" => true}) |> json_response(200)

      assert new_token != old_token

      assert %{"type" => "run_superseded"} =
               conn
               |> patch(path, %{"live" => true, "run_token" => old_token})
               |> json_response(409)

      assert %{"run_token" => ^new_token} =
               conn
               |> patch(path, %{"live" => true, "run_token" => new_token})
               |> json_response(200)
    end

    @tag user: [live_stream_limit: 2]
    test "fails when setting live while live stream limit hit", %{conn: conn, cli: cli} do
      insert_list(2, :stream, user: cli.user, live: true)
      stream = insert(:stream, user: cli.user, live: false)

      conn = put(conn, ~p"/api/v1/streams/#{stream.id}", %{"live" => true})

      assert %{
               "type" => "live_stream_limit_reached",
               "message" => "Maximum 2 live streams reached"
             } = json_response(conn, 422)
    end

    test "fails when stream is not found", %{conn: conn} do
      conn = put(conn, ~p"/api/v1/streams/99999", %{"title" => "New title"})

      assert %{"type" => "not_found", "message" => "Stream not found"} = json_response(conn, 404)
    end
  end

  describe "delete without authentication" do
    test "fails", %{conn: conn} do
      stream = insert(:stream)

      conn = delete(conn, ~p"/api/v1/streams/#{stream.id}")

      assert %{"type" => "unauthenticated", "message" => "Missing installation ID"} =
               json_response(conn, 401)
    end
  end

  describe "delete with unknown install ID" do
    setup [:authenticate]

    test "fails", %{conn: conn} do
      stream = insert(:stream)

      conn = delete(conn, ~p"/api/v1/streams/#{stream.id}")

      assert %{"type" => "account_required", "message" => "This action requires an account"} =
               json_response(conn, 401)
    end
  end

  describe "delete with unregistered CLI" do
    setup [:register_cli, :authenticate]

    @tag user: [email: nil]
    test "fails", %{conn: conn} do
      stream = insert(:stream)

      conn = delete(conn, ~p"/api/v1/streams/#{stream.id}")

      assert %{"type" => "account_required", "message" => "This action requires an account"} =
               json_response(conn, 401)
    end
  end

  describe "delete with revoked CLI" do
    setup [:register_cli, :revoke_cli, :authenticate]

    test "fails", %{conn: conn} do
      stream = insert(:stream)

      conn = delete(conn, ~p"/api/v1/streams/#{stream.id}")

      assert %{"type" => "unauthenticated", "message" => "This installation ID has been revoked"} =
               json_response(conn, 401)
    end
  end

  describe "delete with registered CLI" do
    setup [:register_cli, :authenticate]

    test "succeeds when deleting own stream", %{conn: conn, cli: cli} do
      stream = insert(:stream, user: cli.user)

      conn = delete(conn, ~p"/api/v1/streams/#{stream.id}")

      assert response(conn, 204) == ""
    end

    test "succeeds when deleting own stream using public token", %{conn: conn, cli: cli} do
      _stream = insert(:stream, user: cli.user, public_token: "foobar1234567890")

      conn = delete(conn, ~p"/api/v1/streams/foobar1234567890")

      assert response(conn, 204) == ""
    end

    test "fails when stream belongs to another user", %{conn: conn} do
      stream = insert(:stream)

      conn = delete(conn, ~p"/api/v1/streams/#{stream.id}")

      assert %{"type" => "access_denied", "message" => "You don't have access to this " <> _} =
               json_response(conn, 403)
    end

    @tag user: [streaming_enabled: false]
    test "fails when streaming is disabled", %{conn: conn, cli: cli} do
      stream = insert(:stream, user: cli.user)

      conn = delete(conn, ~p"/api/v1/streams/#{stream.id}")

      assert %{"type" => "access_denied", "message" => "Streaming is disabled for this account"} =
               json_response(conn, 403)
    end

    test "fails when stream is not found", %{conn: conn} do
      conn = delete(conn, ~p"/api/v1/streams/99999")

      assert %{"type" => "not_found", "message" => "Stream not found"} = json_response(conn, 404)
    end
  end

  defp register_cli(%{token: token} = context) do
    user = insert(:user, Map.get(context, :user, []))
    cli = insert(:cli, user: user, token: token)

    [cli: cli]
  end

  defp revoke_cli(%{cli: cli}) do
    [cli: Accounts.revoke_cli!(cli)]
  end

  defp authenticate(%{conn: conn, token: token}) do
    conn =
      if token do
        put_req_header(conn, "authorization", "Basic " <> Base.encode64(":" <> token))
      else
        conn
      end

    [conn: conn]
  end
end
