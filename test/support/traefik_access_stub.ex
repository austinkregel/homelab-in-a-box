defmodule Homelab.Infrastructure.TraefikAccessStub do
  @moduledoc """
  Stands in for `Homelab.Infrastructure.TraefikAccess` in tests, which have no Traefik to
  ask.

  By default there is none running, so nothing moves an app onto its route network behind a
  test's back. A test that wants one stages the answers in the application env, as a map
  from a function's name to a function of its arguments, and must be `async: false`.
  """

  def ready, do: answer(:ready, [])
  def backends(protocol, name), do: answer(:backends, [protocol, name])
  def reach(host), do: answer(:reach, [host])
  def hold_open(host), do: answer(:hold_open, [host])
  def closed_rules, do: answer(:closed_rules, [])

  # A Traefik that is up to date and has every router, unless the test says otherwise.
  def up_to_date, do: answer(:up_to_date, [], :ok)
  def router?(name), do: answer(:router?, [name], {:ok, true})

  @doc "Stages `answers`, a map such as `%{ready: fn -> :ok end}`, for the rest of the test."
  def stage(answers) do
    Application.put_env(:homelab, :traefik_access_answers, answers)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:homelab, :traefik_access_answers)
    end)
  end

  defp answer(name, args, default \\ {:error, :traefik_not_running}) do
    case Application.get_env(:homelab, :traefik_access_answers, %{}) do
      %{^name => answer} -> apply(answer, args)
      _ -> default
    end
  end
end
