defmodule Homelab.Docker.ClientTest do
  use ExUnit.Case, async: true

  alias Homelab.Docker.Client

  describe "socket_path/0" do
    test "returns default socket path" do
      assert Client.socket_path() == "/var/run/docker.sock"
    end
  end
end
