defmodule Jido.Connect.Google.Drive.Handlers.Actions.UpdateFile do
  @moduledoc false

  alias Jido.Connect.Error
  alias Jido.Connect.Error.ProviderError
  alias Jido.Connect.Google.Drive.Handlers.Actions.{FileMutation, GetFile}

  @ancestor_fields "id,name,mimeType,parents"
  @replacement_fields "id,name,mimeType,parents,size,modifiedTime,webViewLink,permissions"
  @max_ancestors 32

  def run(%{destination_id: _} = input, %{credentials: credentials} = context) do
    with :ok <- validate_replacement(input),
         :ok <- validate_ancestry(input, context) do
      input
      |> replacement_params()
      |> FileMutation.run(credentials, :update_file)
      |> confirm_replacement(input)
    end
  end

  def run(input, %{credentials: credentials}),
    do: FileMutation.run(input, credentials, :update_file)

  defp validate_replacement(
         %{
           file_id: file_id,
           destination_id: destination_id,
           source_name: source_name,
           source_kind: source_kind,
           source_parents: source_parents
         } = input
       )
       when is_binary(file_id) and file_id != "" and
              is_binary(destination_id) and destination_id != "" and
              is_binary(source_name) and source_kind in ["file", "folder"] and
              is_list(source_parents) do
    cond do
      Enum.any?([:add_parents, :remove_parents, :description, :starred], &Map.has_key?(input, &1)) ->
        invalid_replacement(
          "Parent replacement only supports an optional rename",
          :unsupported_move_changes
        )

      file_id == destination_id ->
        invalid_replacement("A Google Drive item cannot move into itself", :cannot_move_into_self)

      destination_id in source_parents ->
        invalid_replacement("The item is already in the destination", :already_in_destination)

      true ->
        :ok
    end
  end

  defp validate_replacement(_input) do
    invalid_replacement(
      "Parent replacement requires current source metadata",
      :invalid_move_record
    )
  end

  defp validate_ancestry(
         %{source_kind: "folder", file_id: source_id, destination_parents: parents},
         context
       )
       when is_list(parents) do
    check_ancestors(parents, source_id, context, MapSet.new())
  end

  defp validate_ancestry(%{source_kind: "folder"}, _context) do
    invalid_replacement("Moving a folder requires destination parent IDs", :invalid_move_record)
  end

  defp validate_ancestry(_input, _context), do: :ok

  defp check_ancestors([], _source_id, _context, _visited), do: :ok

  defp check_ancestors([id | remaining], source_id, context, visited) do
    cond do
      id == source_id ->
        invalid_replacement("A folder cannot move into its descendant", :cannot_move_into_self)

      MapSet.member?(visited, id) ->
        check_ancestors(remaining, source_id, context, visited)

      MapSet.size(visited) >= @max_ancestors ->
        invalid_replacement(
          "Destination ancestry exceeds the lookup limit",
          :destination_ancestry_limit
        )

      true ->
        params = %{file_id: id, fields: @ancestor_fields, supports_all_drives: true}

        case GetFile.run(params, context) do
          {:ok, %{file: %{file_id: ^id, parents: parents}}} when is_list(parents) ->
            check_ancestors(
              parents ++ remaining,
              source_id,
              context,
              MapSet.put(visited, id)
            )

          {:ok, _other} ->
            invalid_replacement("Google Drive returned a different ancestor", :stale_destination)

          {:error, %ProviderError{} = error} ->
            {:error, %{error | reason: :ancestry_lookup_failed}}

          {:error, _} = error ->
            error
        end
    end
  end

  defp replacement_params(input) do
    params =
      input
      |> Map.take([:file_id, :name])
      |> Map.merge(%{
        add_parents: input.destination_id,
        supports_all_drives: true,
        fields: @replacement_fields
      })

    case input.source_parents do
      [] -> params
      parents -> Map.put(params, :remove_parents, Enum.join(parents, ","))
    end
  end

  defp confirm_replacement({:ok, %{file: file}} = result, input) do
    expected_name = Map.get(input, :name, input.source_name)
    %{file_id: file_id, destination_id: destination_id} = input

    case file do
      %{file_id: ^file_id, name: ^expected_name, parents: [^destination_id]} ->
        result

      _other ->
        {:error,
         Error.provider("Google Drive did not confirm the parent replacement",
           provider: :google,
           reason: :move_not_confirmed
         )}
    end
  end

  defp confirm_replacement({:error, %ProviderError{reason: :invalid_response} = error}, _input),
    do: {:error, %{error | reason: :move_not_confirmed}}

  defp confirm_replacement({:error, _} = error, _input), do: error

  defp invalid_replacement(message, reason) do
    {:error, Error.validation(message, reason: reason)}
  end
end
