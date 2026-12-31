defmodule Homelab.Stalwart.WebAdmin do
  @moduledoc """
  The archive of Stalwart's web admin. Stalwart would download the newest one each time it
  starts, so HIAB downloads the pinned one once, and Stalwart is given the file.
  """

  @url "https://github.com/stalwartlabs/webui/releases/download/v2.3.1/webui.zip"
  @sha256 "8b0151ec68e382c97be9f51d5ea7d6839f0ff3dea15d5763236cc8d9fbcba1dd"

  @doc "The archive, or why it was not had."
  @spec fetch() :: {:ok, binary()} | {:error, term()}
  def fetch do
    {expected, options} =
      :homelab
      |> Application.get_env(__MODULE__, [])
      |> Keyword.pop(:sha256, @sha256)

    [url: @url, decode_body: false, raw: true, receive_timeout: 60_000]
    |> Keyword.merge(options)
    |> Req.get()
    |> case do
      {:ok, %{status: 200, body: archive}} -> verify(archive, expected)
      {:ok, %{status: status}} -> {:error, {:web_admin_not_downloaded, @url, status}}
      {:error, reason} -> {:error, {:web_admin_not_downloaded, @url, Exception.message(reason)}}
    end
  end

  defp verify(archive, expected) do
    case Base.encode16(:crypto.hash(:sha256, archive), case: :lower) do
      ^expected -> {:ok, archive}
      other -> {:error, {:web_admin_changed, @url, other}}
    end
  end
end
