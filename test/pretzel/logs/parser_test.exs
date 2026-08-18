defmodule Pretzel.Logs.ParserTest do
  use ExUnit.Case, async: true

  alias Pretzel.Logs.Parser
  alias Pretzel.Logs.Parser.Result

  @corpus Path.expand("../../fixtures/logs/structured_records.txt", __DIR__)
  @external_resource @corpus

  describe "the structured record corpus" do
    for line <- @corpus |> File.read!() |> String.split("\n", trim: true),
        not String.starts_with?(line, "#") do
      [name, format, input, level, parsed_message, logger, fields, parser_failure] =
        String.split(line, "|")

      @name name
      @format String.to_atom(format)
      @input input
      @level if(level == "-", do: nil, else: level)
      @parsed_message if(parsed_message == "-", do: nil, else: parsed_message)
      @logger if(logger == "-", do: nil, else: logger)
      @fields if(fields == "-", do: nil, else: fields)
      @parser_failure parser_failure == "true"

      test "#{name}" do
        assert %Result{} = result = Parser.parse(@input, @format)

        assert result.level == @level, "#{@name}: level"
        assert result.parsed_message == @parsed_message, "#{@name}: parsed_message"
        assert result.logger == @logger, "#{@name}: logger"
        assert result.structured_fields_json == @fields, "#{@name}: structured_fields_json"
        assert result.parser_failure == @parser_failure, "#{@name}: parser_failure"
      end
    end
  end

  describe "levels/0" do
    test "orders severities from least to most severe" do
      assert Parser.levels() == ["trace", "debug", "info", "warn", "error", "fatal"]
    end

    test "every canonical level is reachable from a parsed record" do
      for level <- Parser.levels() do
        assert %Result{level: ^level} = Parser.parse(~s({"level":"#{level}"}), :json)
      end
    end
  end

  describe "text mode" do
    test "never reports a parse failure" do
      assert %Result{parser_failure: false, structured_fields_json: nil} =
               Parser.parse("anything at all", :text)
    end
  end

  describe "logfmt quoting and escaping" do
    test "decodes the recognized escape sequences" do
      assert %Result{parsed_message: message} =
               Parser.parse(~S(msg="quote=\" backslash=\\ newline=\n tab=\t"), :logfmt)

      assert message == "quote=\" backslash=\\ newline=\n tab=\t"
    end

    test "keeps an unrecognized escape verbatim" do
      assert %Result{parsed_message: ~S(a\db)} = Parser.parse(~S(msg="a\db"), :logfmt)
    end

    test "accepts an empty value" do
      assert %Result{parsed_message: "", level: "info"} =
               Parser.parse("msg= level=info", :logfmt)
    end

    test "accepts an empty quoted value" do
      assert %Result{parsed_message: ""} = Parser.parse(~S(msg=""), :logfmt)
    end

    test "treats an unterminated quote as malformed" do
      assert %Result{parser_failure: true} = Parser.parse(~S(msg="unterminated), :logfmt)
    end

    test "treats a trailing backslash inside a quote as malformed" do
      assert %Result{parser_failure: true} = Parser.parse(~s(msg="trailing) <> "\\", :logfmt)
    end

    test "treats a quote inside a key as malformed" do
      assert %Result{parser_failure: true} = Parser.parse(~S(ke"y=value), :logfmt)
    end

    test "treats blank input as malformed" do
      for input <- ["", "   ", "\t"] do
        assert %Result{parser_failure: true} = Parser.parse(input, :logfmt)
      end
    end

    test "ignores leading and trailing whitespace around pairs" do
      assert %Result{parsed_message: "ok", structured_fields_json: nil} =
               Parser.parse("  msg=ok  ", :logfmt)
    end
  end

  describe "structured field encoding" do
    test "encodes one record to one document regardless of key order" do
      keys = Enum.map(1..40, &"key#{&1}")

      forward = keys |> Enum.map_join(",", &~s("#{&1}":1)) |> then(&"{#{&1}}")
      reverse = keys |> Enum.reverse() |> Enum.map_join(",", &~s("#{&1}":1)) |> then(&"{#{&1}}")

      assert %Result{structured_fields_json: encoded} = Parser.parse(forward, :json)
      assert %Result{structured_fields_json: ^encoded} = Parser.parse(reverse, :json)
      assert {:ok, decoded} = JSON.decode(encoded)
      assert map_size(decoded) == 40
    end

    test "omits the column when no field remains" do
      assert %Result{structured_fields_json: nil} =
               Parser.parse(~s({"level":"info","message":"m","logger":"l"}), :json)
    end
  end

  describe "parse failure" do
    test "reports no structured field for any failing input" do
      failing = [
        {~s([1,2]), :json},
        {"not json", :json},
        {"not logfmt", :logfmt}
      ]

      for {input, format} <- failing do
        assert %Result{
                 level: nil,
                 parsed_message: nil,
                 logger: nil,
                 structured_fields_json: nil,
                 parser_failure: true
               } = Parser.parse(input, format)
      end
    end
  end
end
