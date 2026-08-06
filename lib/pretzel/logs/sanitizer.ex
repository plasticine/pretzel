defmodule Pretzel.Logs.Sanitizer do
  @moduledoc """
  Converts an untrusted logical line into bounded, terminal-safe UTF-8 text.

  The sanitizer reads at most `max_line_bytes` from the input. It strips ANSI
  control sequences and strings, removes C0/C1 controls, replaces invalid UTF-8,
  and applies the same byte limit to the normalized output. The result keeps
  truncation and invalid-encoding evidence for the durable log record.
  """

  defmodule Result do
    @moduledoc """
    Contains terminal-safe text and the observable normalization flags.
    """

    @enforce_keys [:message, :truncated, :invalid_utf8]
    defstruct [:message, :truncated, :invalid_utf8]

    @type t :: %__MODULE__{
            message: String.t(),
            truncated: boolean(),
            invalid_utf8: boolean()
          }
  end

  @default_max_line_bytes 16_384
  @maximum_line_bytes 65_536
  @escape 0x1B
  @replacement "\uFFFD"

  @doc """
  Normalizes one logical line with the configured storage limit.

  Input can contain arbitrary bytes. The returned message is valid UTF-8, has no
  C0/C1 or escape controls, and is never larger than `max_line_bytes`.
  """
  @spec sanitize(binary(), 1..65_536) :: Result.t()
  def sanitize(input, max_line_bytes \\ @default_max_line_bytes)

  def sanitize(input, max_line_bytes)
      when is_binary(input) and is_integer(max_line_bytes) and max_line_bytes >= 1 and
             max_line_bytes <= @maximum_line_bytes do
    input_size = byte_size(input)
    bounded_size = min(input_size, max_line_bytes)
    bounded = binary_part(input, 0, bounded_size)

    state = %{
      output: [],
      output_bytes: 0,
      output_full: false,
      limit: max_line_bytes,
      truncated: input_size > max_line_bytes
    }

    normalized = scan(bounded, state, :text)

    %Result{
      message: normalized.output |> Enum.reverse() |> IO.iodata_to_binary(),
      truncated: normalized.truncated,
      invalid_utf8: not String.valid?(bounded)
    }
  end

  defp scan(<<>>, state, _mode), do: state

  defp scan(<<@escape, rest::binary>>, state, :text) do
    scan(rest, state, :escape)
  end

  defp scan(<<byte, rest::binary>>, state, :text) when byte < 0x20 do
    state = if byte == 0x09, do: append(state, " "), else: state
    scan(rest, state, :text)
  end

  defp scan(<<0x7F, rest::binary>>, state, :text) do
    scan(rest, state, :text)
  end

  defp scan(<<byte, rest::binary>>, state, :text) when byte in 0x80..0x9F do
    scan_c1(byte, rest, state)
  end

  defp scan(input, state, :text) do
    case input do
      <<codepoint::utf8, rest::binary>> when codepoint in 0x80..0x9F ->
        scan_c1(codepoint, rest, state)

      <<codepoint::utf8, rest::binary>> ->
        state =
          if unsafe_unicode_control?(codepoint),
            do: state,
            else: append(state, <<codepoint::utf8>>)

        scan(rest, state, :text)

      <<_invalid_byte, rest::binary>> ->
        scan(rest, append(state, @replacement), :text)
    end
  end

  defp scan(<<>>, state, :escape), do: state
  defp scan(<<"[", rest::binary>>, state, :escape), do: scan(rest, state, :csi)

  defp scan(<<"]", rest::binary>>, state, :escape),
    do: scan(rest, state, {:control_string, :osc})

  defp scan(<<kind, rest::binary>>, state, :escape) when kind in [?P, ?X, ?^, ?_] do
    scan(rest, state, {:control_string, :st})
  end

  defp scan(<<"\\", rest::binary>>, state, :escape), do: scan(rest, state, :text)

  defp scan(<<cancel, rest::binary>>, state, :escape) when cancel in [0x18, 0x1A] do
    scan(rest, state, :text)
  end

  defp scan(<<control, rest::binary>>, state, :escape)
       when control < 0x20 or control == 0x7F do
    scan(rest, state, :escape)
  end

  defp scan(<<byte, rest::binary>>, state, :escape) when byte in 0x20..0x2F do
    scan(rest, state, :escape_intermediate)
  end

  defp scan(<<byte, rest::binary>>, state, :escape) when byte in 0x30..0x7E do
    scan(rest, state, :text)
  end

  defp scan(input, state, :escape) do
    scan(input, state, :text)
  end

  defp scan(<<>>, state, :escape_intermediate), do: state

  defp scan(<<cancel, rest::binary>>, state, :escape_intermediate)
       when cancel in [0x18, 0x1A] do
    scan(rest, state, :text)
  end

  defp scan(<<control, rest::binary>>, state, :escape_intermediate)
       when control < 0x20 or control == 0x7F do
    scan(rest, state, :escape_intermediate)
  end

  defp scan(<<byte, rest::binary>>, state, :escape_intermediate)
       when byte in 0x20..0x2F do
    scan(rest, state, :escape_intermediate)
  end

  defp scan(<<byte, rest::binary>>, state, :escape_intermediate)
       when byte in 0x30..0x7E do
    scan(rest, state, :text)
  end

  defp scan(input, state, :escape_intermediate) do
    scan(input, state, :text)
  end

  defp scan(<<>>, state, :csi), do: state
  defp scan(<<@escape, rest::binary>>, state, :csi), do: scan(rest, state, :escape)

  defp scan(<<cancel, rest::binary>>, state, :csi) when cancel in [0x18, 0x1A] do
    scan(rest, state, :text)
  end

  defp scan(<<byte, rest::binary>>, state, :csi) when byte in 0x40..0x7E do
    scan(rest, state, :text)
  end

  defp scan(<<_byte, rest::binary>>, state, :csi) do
    scan(rest, state, :csi)
  end

  defp scan(<<>>, state, {:control_string, _terminator}), do: state

  defp scan(<<0x07, rest::binary>>, state, {:control_string, :osc}) do
    scan(rest, state, :text)
  end

  defp scan(<<cancel, rest::binary>>, state, {:control_string, _terminator})
       when cancel in [0x18, 0x1A] do
    scan(rest, state, :text)
  end

  defp scan(<<0x9C, rest::binary>>, state, {:control_string, _terminator}) do
    scan(rest, state, :text)
  end

  defp scan(<<0xC2, 0x9C, rest::binary>>, state, {:control_string, _terminator}) do
    scan(rest, state, :text)
  end

  defp scan(<<@escape, rest::binary>>, state, {:control_string, terminator}) do
    scan(rest, state, {:control_string_escape, terminator})
  end

  defp scan(<<_byte, rest::binary>>, state, {:control_string, terminator}) do
    scan(rest, state, {:control_string, terminator})
  end

  defp scan(<<>>, state, {:control_string_escape, _terminator}), do: state

  defp scan(<<"\\", rest::binary>>, state, {:control_string_escape, _terminator}) do
    scan(rest, state, :text)
  end

  defp scan(<<cancel, rest::binary>>, state, {:control_string_escape, _terminator})
       when cancel in [0x18, 0x1A] do
    scan(rest, state, :text)
  end

  defp scan(<<@escape, rest::binary>>, state, {:control_string_escape, terminator}) do
    scan(rest, state, {:control_string_escape, terminator})
  end

  defp scan(<<_byte, rest::binary>>, state, {:control_string_escape, terminator}) do
    scan(rest, state, {:control_string, terminator})
  end

  defp scan_c1(0x90, rest, state), do: scan(rest, state, {:control_string, :st})
  defp scan_c1(0x98, rest, state), do: scan(rest, state, {:control_string, :st})
  defp scan_c1(0x9B, rest, state), do: scan(rest, state, :csi)
  defp scan_c1(0x9D, rest, state), do: scan(rest, state, {:control_string, :osc})
  defp scan_c1(0x9E, rest, state), do: scan(rest, state, {:control_string, :st})
  defp scan_c1(0x9F, rest, state), do: scan(rest, state, {:control_string, :st})
  defp scan_c1(_control, rest, state), do: scan(rest, state, :text)

  defp unsafe_unicode_control?(codepoint) do
    codepoint == 0x00AD or
      codepoint in 0x0600..0x0605 or
      codepoint == 0x061C or
      codepoint == 0x06DD or
      codepoint == 0x070F or
      codepoint in 0x0890..0x0891 or
      codepoint == 0x08E2 or
      codepoint == 0x180E or
      codepoint in 0x200B..0x200F or
      codepoint in 0x2028..0x202E or
      codepoint in 0x2060..0x2064 or
      codepoint in 0x2066..0x206F or
      codepoint == 0xFEFF or
      codepoint in 0xFFF9..0xFFFB or
      codepoint == 0x110BD or
      codepoint == 0x110CD or
      codepoint in 0x13430..0x13455 or
      codepoint in 0x1BCA0..0x1BCA3 or
      codepoint in 0x1D173..0x1D17A or
      codepoint == 0xE0001 or
      codepoint in 0xE0020..0xE007F
  end

  defp append(%{output_full: true} = state, _chunk), do: state

  defp append(state, chunk) do
    chunk_size = byte_size(chunk)

    if state.output_bytes + chunk_size <= state.limit do
      %{state | output: [chunk | state.output], output_bytes: state.output_bytes + chunk_size}
    else
      %{state | output_full: true, truncated: true}
    end
  end
end
