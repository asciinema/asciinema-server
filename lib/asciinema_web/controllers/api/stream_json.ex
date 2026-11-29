defmodule AsciinemaWeb.Api.StreamJSON do
  use AsciinemaWeb, :json
  alias AsciinemaWeb.UrlHelpers
  alias Ecto.Changeset

  def index(%{streams: streams}) do
    for stream <- streams do
      show(%{stream: stream})
    end
  end

  def show(%{stream: stream}) do
    url = url(~p"/s/#{stream}")
    ws_producer_url = UrlHelpers.ws_producer_url(stream)

    %{
      id: stream.id,
      url: url,
      ws_producer_url: ws_producer_url,
      run_token: stream.run_token,
      audio_url: stream.audio_url,
      live: stream.live,
      title: stream.title,
      description: stream.description,
      visibility: stream.visibility
    }
  end

  def error(%{reason: reason} = assigns) do
    case reason do
      :unauthenticated ->
        %{type: "unauthenticated", message: "Unauthenticated"}

      :not_found ->
        %{type: "not_found", message: "Stream not found"}

      :access_denied ->
        %{type: "access_denied", message: "You don't have access to this stream"}

      :run_superseded ->
        %{type: "run_superseded", message: "A newer session has taken over this stream"}

      :resume_requires_update ->
        %{type: "validation_failed", message: "Use PATCH to resume a stream run"}

      %Changeset{} = changeset ->
        details = translate_errors(changeset)
        %{type: "validation_failed", message: "Validation failed", details: details}

      {:live_stream_limit_reached, limit} ->
        %{type: "live_stream_limit_reached", message: "Maximum #{limit} live streams reached"}

      :account_required ->
        %{type: "account_required", message: "This action requires an account"}
    end
    |> Map.merge(Map.take(assigns, [:message]))
  end

  def translate_errors(changeset) do
    for {field, errors} <- changeset.errors do
      %{field: field, message: translate_error(errors)}
    end
  end
end
