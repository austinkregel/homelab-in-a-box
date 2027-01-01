defmodule Homelab.SignInProviders.Http do
  @moduledoc """
  Requests to a sign-in provider's API, and what went wrong with one as a sentence.

  Nothing is retried: a request that makes something may have been carried out although its
  answer never came.
  """

  @typedoc """
    * `{:unreachable, why}` - no answer
    * `{:refused, status, explanation}` - an answer that is not a success, with what the
      provider said about it
    * `{:unexpected, why}` - a success that is not what the API answers
  """
  @type problem ::
          {:unreachable, String.t()}
          | {:refused, pos_integer(), String.t()}
          | {:unexpected, String.t()}

  @timeout_ms 15_000

  @doc """
  Sends one request. `opts` are `Req`'s. The body of the answer is a map or a list, or nil
  when there is none.
  """
  @spec request(atom(), String.t(), keyword()) ::
          {:ok, map() | list() | nil} | {:error, problem()}
  def request(method, url, opts \\ []) do
    timeout = Application.get_env(:homelab, :sign_in_provider_timeout_ms, @timeout_ms)

    [
      method: method,
      url: url,
      retry: false,
      redirect: false,
      receive_timeout: timeout,
      connect_options: [timeout: timeout],
      headers: [{"accept", "application/json"}]
    ]
    |> Req.new()
    |> Req.merge(opts)
    |> Req.merge(Application.get_env(:homelab, :sign_in_provider_req_options, []))
    |> Req.request()
    |> answer()
  end

  defp answer({:ok, %Req.Response{status: status, body: body}}) when status in 200..299 do
    cond do
      body in ["", nil] -> {:ok, nil}
      is_map(body) or is_list(body) -> {:ok, body}
      true -> {:error, {:unexpected, "the answer is not JSON"}}
    end
  end

  defp answer({:ok, %Req.Response{status: status} = response}) when status in 300..399 do
    to = response |> Req.Response.get_header("location") |> List.first("another address")
    {:error, {:refused, status, "it sends HIAB on to #{to}"}}
  end

  defp answer({:ok, %Req.Response{status: status, body: body}}),
    do: {:error, {:refused, status, explanation(body)}}

  defp answer({:error, %{reason: :timeout}}),
    do: {:error, {:unreachable, "it did not answer in time"}}

  defp answer({:error, exception}), do: {:error, {:unreachable, Exception.message(exception)}}

  # OAuth's `error_description`, Django's `detail`, or Django's list of messages by field.
  defp explanation(%{"error_description" => text}) when is_binary(text), do: text
  defp explanation(%{"detail" => text}) when is_binary(text), do: text
  defp explanation(%{"error" => text}) when is_binary(text), do: text

  defp explanation(%{} = fields) do
    Enum.map_join(fields, "; ", fn {field, messages} ->
      "#{field}: #{messages |> List.wrap() |> Enum.map_join(" ", &text/1)}"
    end)
  end

  defp explanation(_body), do: ""

  defp text(message) when is_binary(message), do: message
  defp text(message), do: inspect(message)

  @doc "Whether the request may have been carried out all the same."
  @spec answer_lost?(term()) :: boolean()
  def answer_lost?({:unreachable, _why}), do: true
  def answer_lost?({:refused, status, _explanation}), do: status in 500..599
  def answer_lost?({:unexpected, _why}), do: true
  def answer_lost?(_problem), do: false

  @doc "The problem as a sentence, with the provider called `name`."
  @spec describe(term(), String.t()) :: String.t()
  def describe({:unreachable, why}, name), do: "#{name} can't be reached: #{sentence(why)}"

  def describe({:refused, status, ""}, name), do: "#{name} answered HTTP #{status}."

  def describe({:refused, status, explanation}, name),
    do: "#{name} answered HTTP #{status}: #{sentence(explanation)}"

  def describe({:unexpected, why}, name),
    do: "#{name} did not answer as expected: #{sentence(why)}"

  def describe({:left_over, names, problem}, name) do
    "#{describe(problem, name)} HIAB could not delete what it had made there by then: " <>
      "#{Enum.join(names, ", ")}."
  end

  def describe({:may_be_left_over, client, problem}, name) do
    "#{describe(problem, name)} #{name} may have a client nobody uses: look for " <>
      "\"#{client}\" there and delete it."
  end

  defp sentence(text), do: if(String.ends_with?(text, "."), do: text, else: text <> ".")
end
