defmodule Homelab.Docker.LogStreamTest do
  use ExUnit.Case, async: true

  alias Homelab.Docker.LogLine
  alias Homelab.Docker.LogStream

  defp frame(type, payload), do: <<type, 0, 0, 0, byte_size(payload)::32, payload::binary>>
  defp out(payload), do: frame(1, payload)
  defp err(payload), do: frame(2, payload)

  defp stdout(text), do: %LogLine{stream: :stdout, text: text}
  defp stderr(text), do: %LogLine{stream: :stderr, text: text}

  describe "parse/2 multiplexed (no TTY)" do
    test "keeps every character of each line in a frame holding several" do
      body = out("first line here\nsecond line here\nthird line here\n")

      assert LogStream.parse(body, false) ==
               {:ok,
                [
                  stdout("first line here"),
                  stdout("second line here"),
                  stdout("third line here")
                ]}
    end

    test "parses short and empty lines without leaking header bytes" do
      body = out("a\n") <> out("\n") <> out("ok\n\nno\n")

      assert LogStream.parse(body, false) ==
               {:ok, [stdout("a"), stdout(""), stdout("ok"), stdout(""), stdout("no")]}
    end

    test "tags each line with its stream" do
      body = out("starting\n") <> err("warning: one\nwarning: two\n") <> out("done\n")

      assert LogStream.parse(body, false) ==
               {:ok,
                [
                  stdout("starting"),
                  stderr("warning: one"),
                  stderr("warning: two"),
                  stdout("done")
                ]}
    end

    test "reads a length whose bytes include a newline" do
      payload = String.duplicate("x", 9) <> "\n"
      assert byte_size(payload) == ?\n

      assert LogStream.parse(out(payload), false) == {:ok, [stdout("xxxxxxxxx")]}
    end

    test "reads a length longer than one byte" do
      long = String.duplicate("y", 70_000)

      assert LogStream.parse(out(long <> "\n"), false) == {:ok, [stdout(long)]}
    end

    test "joins a line split across frames, with the other stream in between" do
      body = out("hello ") <> err("interrupting\n") <> out("world\n")

      assert LogStream.parse(body, false) ==
               {:ok, [stderr("interrupting"), stdout("hello world")]}
    end

    test "emits unterminated lines at the end, oldest first" do
      body = err("partial err") <> out("done\npartial out")

      assert LogStream.parse(body, false) ==
               {:ok, [stdout("done"), stderr("partial err"), stdout("partial out")]}
    end

    test "reassembles a UTF-8 character split across frames" do
      <<head::binary-size(1), tail::binary>> = "é"
      body = out("caf" <> head) <> out(tail <> "\n")

      assert LogStream.parse(body, false) == {:ok, [stdout("café")]}
    end

    test "replaces bytes that are not UTF-8" do
      assert LogStream.parse(out(<<"bad ", 0xFF, "\n">>), false) == {:ok, [stdout("bad �")]}
    end

    test "returns no lines for an empty body" do
      assert LogStream.parse("", false) == {:ok, []}
    end

    test "fails on a body that is not framed" do
      assert {:error, {:malformed_log_stream, %{frame: 0, remaining_bytes: 11}}} =
               LogStream.parse("plain text\n", false)
    end

    test "fails on a truncated frame" do
      body = out("whole\n") <> <<1, 0, 0, 0, 50::32, "cut off">>

      assert {:error, {:malformed_log_stream, %{frame: 1}}} = LogStream.parse(body, false)
    end

    test "reports the daemon's own error frame" do
      body = out("whole\n") <> frame(3, "log driver failed")

      assert LogStream.parse(body, false) ==
               {:error, {:daemon_log_error, "log driver failed"}}
    end

    test "fails on a body that is not binary" do
      assert LogStream.parse(%{"k" => "v"}, false) ==
               {:error, {:unexpected_log_body, %{"k" => "v"}}}
    end
  end

  describe "parse/2 raw (TTY)" do
    test "splits raw output into lines without treating any bytes as a header" do
      body = "root@box:/# ls\r\nbin  etc  usr\r\nok\r\n"

      assert LogStream.parse(body, true) ==
               {:ok,
                Enum.map(
                  ["root@box:/# ls", "bin  etc  usr", "ok"],
                  &%LogLine{stream: :tty, text: &1}
                )}
    end

    test "keeps an unterminated last line" do
      assert {:ok, [%{text: "a"}, %{text: "prompt> "}]} = LogStream.parse("a\nprompt> ", true)
    end
  end
end
