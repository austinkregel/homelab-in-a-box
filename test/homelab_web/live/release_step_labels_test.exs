defmodule HomelabWeb.ReleaseStepLabelsTest do
  @moduledoc """
  Every release step type has its own label on the Releases tab, rather than its type
  spelled with spaces.
  """
  use ExUnit.Case, async: true

  alias Homelab.Deployments.ReleaseStep
  alias HomelabWeb.DeploymentLive.Components

  test "the image and stack steps say what happened" do
    assert Components.humanize_step(:pull_image) == "Image pulled"
    assert Components.humanize_step(:set_aside_stack) == "Previous stack set aside"
    assert Components.humanize_step(:remove_previous_stack) == "Previous stack removed"
  end

  test "no step type falls back to its identifier" do
    for type <- ReleaseStep.types() do
      refute Components.humanize_step(type) == type |> to_string() |> String.replace("_", " "),
             "#{type} has no label"
    end
  end
end
