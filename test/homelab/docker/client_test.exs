defmodule Homelab.Docker.ClientTest do
  use ExUnit.Case, async: true

  alias Homelab.Docker.Client

  describe "socket_path/0" do
    test "is nil in the test environment, which configures no Docker socket" do
      assert Client.socket_path() == nil
    end
  end
end
