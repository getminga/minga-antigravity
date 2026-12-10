defmodule MingaAntigravity.Models do
  @moduledoc """
  Antigravity's model list, as Minga shows it.

  `agy` names each thinking level of a model as its own model: `gemini-4-carbon-high` is "Gemini 4 Carbon (High)". Its ACP session keeps the two apart, as a `model` option (`gemini-4-carbon`) and a `thought_level` option (`high`). This module collapses the listed ids into one entry per model, with the levels it offers, so Minga lists the model once and shows its level in the thinking control. A model whose name carries no level, such as "Orchestrator (Neon)", is listed as it is, with no levels.

  The collapsed id is the value the ACP `model` option takes, and the level is the value `thought_level` takes, so a choice made from this list selects that model.
  """

  @typedoc "One model as `agy models` or ACP `availableModels` lists it."
  @type listed :: %{id: String.t(), name: String.t()}

  @typedoc "One model as Minga lists it: `report_models/2`'s entry shape."
  @type entry :: %{id: String.t(), name: String.t(), thinking_levels: [String.t()]}

  # Lowest first; the names `agy` gives them in parentheses, and the level ids Minga uses.
  @levels [{"Low", "low"}, {"Medium", "medium"}, {"High", "high"}, {"XHigh", "xhigh"}]
  @level_ids Enum.map(@levels, &elem(&1, 1))

  @doc """
  Parses `agy models` output: one model per line as id, tab, name. Lines without a tab, such as the "Fetching available models..." banner, are skipped.
  """
  @spec parse_listing(String.t()) :: [listed()]
  def parse_listing(output) when is_binary(output) do
    output
    |> String.split(["\r\n", "\n"], trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line, "\t", parts: 2) do
        [id, name] ->
          id = String.trim(id)
          name = String.trim(name)
          if id != "" and name != "", do: [%{id: id, name: name}], else: []

        _other ->
          []
      end
    end)
  end

  @doc "Reads ACP `availableModels` entries (`modelId` and `name`) as listed models."
  @spec from_acp([map()]) :: [listed()]
  def from_acp(available_models) when is_list(available_models) do
    Enum.flat_map(available_models, fn
      %{"modelId" => id} = model when is_binary(id) and id != "" ->
        [%{id: id, name: string_or(Map.get(model, "name"), id)}]

      %{id: id} = model when is_binary(id) and id != "" ->
        [%{id: id, name: string_or(Map.get(model, :name), id)}]

      _other ->
        []
    end)
  end

  @doc """
  Collapses listed models into one entry per model, in the order each model first appears, with its levels lowest first.
  """
  @spec collapse([listed()]) :: [entry()]
  def collapse(listed) when is_list(listed) do
    {order, by_id} =
      Enum.reduce(listed, {[], %{}}, fn %{id: id, name: name}, {order, by_id} ->
        {base_id, base_name, level} = split(id, name)

        case Map.fetch(by_id, base_id) do
          {:ok, entry} ->
            {order, Map.put(by_id, base_id, add_level(entry, level))}

          :error ->
            entry = add_level(%{id: base_id, name: base_name, thinking_levels: []}, level)
            {[base_id | order], Map.put(by_id, base_id, entry)}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(fn id ->
      entry = Map.fetch!(by_id, id)
      %{entry | thinking_levels: Enum.filter(@level_ids, &(&1 in entry.thinking_levels))}
    end)
  end

  @doc """
  Splits a full model id into the model and its level, such as `gemini-4-carbon-high` into `{"gemini-4-carbon", "high"}`. An id without a level suffix comes back as `{id, nil}`.

  Used for an id saved or configured before models were listed once each.
  """
  @spec split_id(String.t()) :: {String.t(), String.t() | nil}
  def split_id(id) when is_binary(id) do
    Enum.find_value(@level_ids, {id, nil}, fn level ->
      suffix = "-" <> level

      if String.ends_with?(id, suffix) and byte_size(id) > byte_size(suffix),
        do: {binary_part(id, 0, byte_size(id) - byte_size(suffix)), level}
    end)
  end

  @doc "The levels a collapsed model offers, or `[]` when it offers none or is not listed."
  @spec levels([entry()], String.t() | nil) :: [String.t()]
  def levels(entries, id) do
    case Enum.find(entries, &(&1.id == id)) do
      %{thinking_levels: levels} -> levels
      nil -> []
    end
  end

  @doc "The name of a collapsed model, or nil when it is not listed."
  @spec name([entry()], String.t() | nil) :: String.t() | nil
  def name(entries, id) do
    case Enum.find(entries, &(&1.id == id)) do
      %{name: name} -> name
      nil -> nil
    end
  end

  # A listed model is one level of a model when its name ends in that level in parentheses and its
  # id ends in the matching suffix; both must agree, so "Orchestrator (Neon)" stays a model.
  @spec split(String.t(), String.t()) :: {String.t(), String.t(), String.t() | nil}
  defp split(id, name) do
    Enum.find_value(@levels, {id, name, nil}, fn {label, level} ->
      name_suffix = " (" <> label <> ")"
      id_suffix = "-" <> level

      if String.ends_with?(name, name_suffix) and String.ends_with?(id, id_suffix) and
           byte_size(id) > byte_size(id_suffix) do
        {binary_part(id, 0, byte_size(id) - byte_size(id_suffix)),
         binary_part(name, 0, byte_size(name) - byte_size(name_suffix)), level}
      end
    end)
  end

  @spec add_level(entry(), String.t() | nil) :: entry()
  defp add_level(entry, nil), do: entry

  defp add_level(%{thinking_levels: levels} = entry, level),
    do: %{entry | thinking_levels: Enum.uniq([level | levels])}

  @spec string_or(term(), String.t()) :: String.t()
  defp string_or(value, _fallback) when is_binary(value) and value != "", do: value
  defp string_or(_value, fallback), do: fallback
end
