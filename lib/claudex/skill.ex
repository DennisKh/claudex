defmodule Claudex.Skill do
  @moduledoc """
  One Agent Skill, Anthropic's or one of your own, as `Claudex.Skills`
  returns it. A request takes it as it is, and runs its newest version:

      container: %{skills: [skill]}

  A map in its place pins a version. Its `type` is the skill's `source`,
  `"custom"` or `"anthropic"`, and `Claudex.Skill.Version` says what names a
  version of each:

      container: %{skills: [%{type: "custom", skill_id: skill.id, version: version.id}]}

  `latest_version_id` is the id of its newest version, and `display_name` is
  the skill's `name`, from its `SKILL.md` frontmatter or the folder holding
  it, unless the skill was created with a `:display_name`.
  """

  alias Claudex.Timestamp

  defstruct [
    :id,
    :type,
    :display_name,
    :latest_version_id,
    :source,
    :created_at,
    :updated_at
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          type: String.t(),
          display_name: String.t(),
          latest_version_id: String.t(),
          source: String.t() | nil,
          created_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @doc """
  Builds the map the API expects in `container.skills`.

  A plain map passes through unchanged. A skill's map names no version, so the
  request runs its newest.
  """
  @spec to_param(t() | map()) :: map()
  def to_param(%__MODULE__{} = skill), do: %{type: skill.source, skill_id: skill.id}
  def to_param(%{} = skill), do: skill

  @doc false
  @spec decode(map()) :: t()
  def decode(json) do
    %__MODULE__{
      id: json["id"],
      type: json["type"],
      display_name: json["display_name"],
      latest_version_id: json["latest_version_id"],
      source: source(json["source"]),
      created_at: Timestamp.decode(json["created_at"]),
      updated_at: Timestamp.decode(json["updated_at"])
    }
  end

  defp source(%{"type" => type}), do: type
  defp source(_source), do: nil
end
