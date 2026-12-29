defmodule Singularity.Knowledge.BookISBN do
  @moduledoc "Canonical ISBN-10 and ISBN-13, with checksum verification."

  @label ~r/\bISBN(?:-1[03])?\s*:?\s*((?:97[89][\s-]?)?(?:\d[\s-]?){9}[0-9X])(?!\d)/iu

  def normalize(value) when is_binary(value) do
    digits =
      value
      |> String.trim()
      |> String.replace(~r/\A(?:urn:)?isbn(?:-1[03])?\s*:?\s*/i, "")
      |> String.replace(~r/[\s-]/u, "")
      |> String.upcase()

    cond do
      Regex.match?(~r/\A97[89]\d{10}\z/, digits) and valid?(digits, [1, 3], 10) -> digits
      Regex.match?(~r/\A\d{9}[0-9X]\z/, digits) and valid?(digits, 10..1//-1, 11) -> digits
      true -> nil
    end
  end

  def normalize(_), do: nil

  def find(text) when is_binary(text) do
    @label
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.find_value(fn [value] -> normalize(value) end)
  end

  defp valid?(digits, weights, modulus) do
    digits
    |> String.to_charlist()
    |> Enum.zip(Stream.cycle(weights))
    |> Enum.reduce(0, fn {digit, weight}, acc ->
      acc + if(digit == ?X, do: 10, else: digit - ?0) * weight
    end)
    |> rem(modulus) == 0
  end
end
