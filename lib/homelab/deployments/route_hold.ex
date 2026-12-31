defmodule Homelab.Deployments.RouteHold do
  @moduledoc """
  What to tell the operator about an app whose settings name something it cannot reach from
  a network of its own, or whose container is on a network a move would drop
  (`Homelab.Deployments.CrossSpaceNames`), and what they can do.

  HIAB has no way to put an app in another space, so what is left is the public address of
  the other app. One without any gets it from a domain when it speaks HTTP, or from a TCP
  route, which takes connections with TLS and a server name.
  """

  alias Homelab.Deployments
  alias Homelab.Deployments.{CrossSpaceNames, Deployment, Netns}

  @doc "Why an app with these links is not moved by itself, and what would let it be."
  @spec held(CrossSpaceNames.links()) :: String.t()
  def held(links) do
    text([
      for(link <- named(links), do: [names(link, links.of), now(link), replace(link)]),
      if(names?(links),
        do:
          "HIAB does not move it by itself, because it may not start again without that. " <>
            "Once the settings are changed, deploy it: that moves it."
      ),
      for(link <- links.named_by, do: [named_by(link), now(link)]),
      if(links.named_by != [],
        do: [
          public_address(links.of),
          "HIAB does not move it by itself until #{those_naming(links)} without that name."
        ]
      ),
      if(links.networks != [],
        do:
          "#{other_networks(links)} HIAB does not move it by itself while it is there. Take " <>
            "it off, or deploy it if it can do without: that moves it."
      )
    ])
  end

  @doc "What to do before an app with these links is started, which moves it."
  @spec start(CrossSpaceNames.links()) :: String.t()
  def start(links) do
    text([
      for(link <- named(links), do: [names(link, links.of), replace(link)]),
      if(names?(links),
        do:
          "Change that first, then press Start on its page: Start moves it to a network of " <>
            "its own, where that name does not work."
      ),
      for(link <- links.named_by, do: named_by(link)),
      if(links.named_by != [],
        do: [
          public_address(links.of),
          "Change that first, then press Start on its page: Start moves it, and that name " <>
            "stops working for #{join(namers(links))}."
        ]
      ),
      if(links.networks != [],
        do:
          "#{other_networks(links)} Start moves it. If it can do without, press Start on its page."
      )
    ])
  end

  defp other_networks(%{networks: networks}) do
    {noun, those} = if match?([_], networks), do: {"network", "that"}, else: {"networks", "those"}

    "Its container is on the #{noun} #{join(networks)} too. HIAB did not put it there as its " <>
      "settings are now, and a move drops #{those}."
  end

  @doc """
  Why an app with these links may have failed to come up when it was deployed, and what to
  change. `nil` when its settings name nothing.
  """
  @spec failed(CrossSpaceNames.links() | nil) :: String.t() | nil
  def failed(nil), do: nil

  def failed(links) do
    if names?(links) do
      text([
        for(link <- named(links), do: [names(link, links.of), replace(link)]),
        "That name does not work from the network HIAB deploys an app on, where it reaches " <>
          "the apps of its own space only. If the app needs it to start, change that first, " <>
          "then press Start."
      ])
    end
  end

  @doc "Whether the app itself names something, rather than only being named."
  @spec names?(CrossSpaceNames.links()) :: boolean()
  def names?(links), do: named(links) != []

  defp named(links), do: links.names ++ links.others

  @doc "How the settings of another app can name `app` instead."
  @spec public_address(Deployment.t()) :: String.t()
  def public_address(app) do
    case addresses(app) do
      [] ->
        "#{name(app)} has no public address yet: give it a domain if it speaks HTTP, or a " <>
          "TCP route if what connects to it can use TLS, and use that in place of the name. " <>
          "Or install one of the two again in the other's space."

      addresses ->
        "Use the public address of #{name(app)} (#{Enum.join(addresses, ", ")}) in place of " <>
          "that name."
    end
  end

  # The routes of the apps behind a VPN container lead to that container.
  defp addresses(app) do
    for member <- [app | Netns.children(app)],
        host <-
          if(Deployments.ingress_published?(member), do: [member.domain], else: []) ++
            Enum.map(member.tcp_routes || [], & &1["host"]),
        host not in [nil, ""],
        uniq: true,
        do: host
  end

  defp replace(%{app: app}), do: public_address(app)
  defp replace(%{what: :hiab}), do: "Use the public address of HIAB in place of that name."
  defp replace(_other), do: "Take that name out of them."

  defp names(%{by: by} = link, of), do: "#{whose(by, of)} name #{what(link)}."

  defp whose(%{id: id}, %{id: id}), do: "Its settings"
  defp whose(by, _of), do: "The settings of #{name(by)}, which runs behind it,"

  defp what(%{app: app, name: name}), do: "#{in_space(app)} (#{name})"
  defp what(%{what: :hiab, name: name}), do: "HIAB itself (#{name})"

  defp what(%{what: :no_app, name: name}),
    do: "#{name}, a container on HIAB's network that no app of HIAB's made"

  defp what(%{what: {:deleted_from, space}, name: name}),
    do: "#{name}, an app in #{space} that is not there any more"

  defp named_by(%{app: app, name: name}),
    do: "The settings of #{in_space(app)} name it (#{name})."

  defp now(%{what: {:deleted_from, _space}}), do: nil
  defp now(%{works?: false}), do: "That name does not work at the moment."
  defp now(%{what: _hiab}), do: "That name stops working once the app has moved."
  defp now(_link), do: "That name stops working once either app has moved."

  defp those_naming(links) do
    case namers(links) do
      [one] -> "#{one} runs"
      several -> "#{join(several)} run"
    end
  end

  defp namers(links), do: links.named_by |> Enum.map(&name(&1.app)) |> Enum.uniq()

  @doc "An app and the space it is in, as a text names it."
  @spec in_space(Deployment.t()) :: String.t()
  def in_space(%{tenant: %{name: space}} = app), do: "#{name(app)} in #{space}"

  defp name(%{app_template: %{name: name}}), do: name

  @doc "The items as a sentence lists them."
  @spec join([String.t()]) :: String.t()
  def join([one]), do: one

  def join(items) do
    {last, others} = List.pop_at(items, -1)
    "#{Enum.join(others, ", ")} and #{last}"
  end

  defp text(parts) do
    parts
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end
end
