defmodule Pretzel.Logs.SanitizerTest do
  use ExUnit.Case, async: true

  alias Pretzel.Logs.Sanitizer
  alias Pretzel.Logs.Sanitizer.Result

  @corpus Path.expand("../../fixtures/logs/sanitizer_corpus.txt", __DIR__)
  @unsafe_unicode ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u
  @unicode_format ~r/[\p{Cf}\p{Zl}\p{Zp}]/u

  @tag :corpus
  test "normalizes the fixed hostile byte corpus without forwarding terminal controls" do
    cases = corpus_cases()

    assert Enum.map(cases, & &1.name) == [
             "plain_utf8",
             "csi_sgr",
             "csi_erase_and_cursor",
             "csi_can",
             "csi_sub",
             "osc_bel",
             "osc_st",
             "osc_can",
             "osc_embedded_escape",
             "dcs_st",
             "dcs_sub",
             "sos_pm_apc",
             "partial_sos",
             "partial_pm",
             "c0_controls",
             "unicode_bidi_override",
             "unicode_bidi_isolate",
             "unicode_zero_width",
             "unicode_line_separators",
             "invalid_utf8",
             "invalid_overlong",
             "invalid_isolated_continuation",
             "invalid_surrogate",
             "invalid_out_of_range",
             "invalid_incomplete_three_byte",
             "invalid_incomplete_four_byte",
             "partial_escape",
             "escape_embedded_nul",
             "escape_embedded_del",
             "escape_intermediate_embedded_nul",
             "partial_csi",
             "partial_osc",
             "partial_dcs",
             "partial_apc",
             "unknown_escape",
             "encoded_c1_csi",
             "encoded_c1_osc",
             "encoded_c1_dcs",
             "encoded_c1_sos",
             "encoded_c1_pm",
             "encoded_c1_apc",
             "encoded_c1_single_control",
             "raw_c1_csi",
             "raw_c1_osc",
             "raw_c1_dcs",
             "raw_c1_sos",
             "raw_c1_pm",
             "raw_c1_apc",
             "oversized_ascii",
             "invalid_after_limit",
             "printable_after_zero_width_prefix",
             "printable_after_partial_csi_prefix",
             "replacement_fits",
             "replacement_exceeds_budget",
             "cut_multibyte_codepoint"
           ]

    for corpus <- cases do
      assert %Result{} = result = Sanitizer.sanitize(corpus.input, corpus.max_bytes)

      assert result.message == corpus.expected,
             "#{corpus.name}: expected #{inspect(corpus.expected)}, got #{inspect(result.message)}"

      assert result.truncated == corpus.truncated, corpus.name
      assert result.invalid_utf8 == corpus.invalid_utf8, corpus.name
      assert String.valid?(result.message), corpus.name
      assert byte_size(result.message) <= corpus.max_bytes, corpus.name
      assert safe_text?(result.message), corpus.name
    end
  end

  test "uses the configured 16 KiB default and marks oversized logical lines" do
    input = :binary.copy("a", 16_385)

    assert %Result{
             message: message,
             truncated: true,
             invalid_utf8: false
           } = Sanitizer.sanitize(input)

    assert byte_size(message) == 16_384
  end

  test "rejects non-integer byte limits consistently" do
    assert_raise FunctionClauseError, fn -> apply(Sanitizer, :sanitize, ["abc", 1.0]) end

    assert_raise FunctionClauseError, fn ->
      apply(Sanitizer, :sanitize, ["abc", 65_535.5])
    end
  end

  @tag :corpus
  test "strips every Unicode format and line-separator codepoint known to the runtime" do
    leaked =
      unsafe_format_codepoints()
      |> Enum.reject(fn encoded -> Sanitizer.sanitize(encoded, 4).message == "" end)
      |> Enum.map(fn <<codepoint::utf8>> -> "U+#{Integer.to_string(codepoint, 16)}" end)

    assert leaked == []
  end

  @tag :corpus
  test "bounds work and output for a large fuzz-style byte pattern" do
    all_bytes = :binary.list_to_bin(Enum.to_list(0..255))
    hostile_input = :binary.copy(all_bytes, 4_096)

    {elapsed_us, result} =
      :timer.tc(fn -> Sanitizer.sanitize(hostile_input, 65_536) end)

    assert elapsed_us < 1_000_000
    assert result.truncated
    assert result.invalid_utf8
    assert byte_size(result.message) <= 65_536
    assert String.valid?(result.message)
    assert safe_text?(result.message)
  end

  defp corpus_cases do
    @corpus
    |> File.stream!(:line, [])
    |> Stream.map(&String.trim/1)
    |> Stream.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> Enum.map(&parse_corpus_case/1)
  end

  defp parse_corpus_case(line) do
    [name, max_bytes, input, expected, truncated, invalid_utf8] = String.split(line, "|")

    %{
      name: name,
      max_bytes: String.to_integer(max_bytes),
      input: decode_hex!(input),
      expected: decode_hex!(expected),
      truncated: truncated == "true",
      invalid_utf8: invalid_utf8 == "true"
    }
  end

  defp decode_hex!(""), do: <<>>
  defp decode_hex!(hex), do: Base.decode16!(hex, case: :lower)

  defp unsafe_format_codepoints do
    all_unicode =
      for codepoint <- 0..0x10FFFF,
          codepoint not in 0xD800..0xDFFF,
          into: <<>>,
          do: <<codepoint::utf8>>

    @unicode_format
    |> Regex.scan(all_unicode, capture: :first)
    |> List.flatten()
  end

  defp safe_text?(text), do: not Regex.match?(@unsafe_unicode, text)
end
