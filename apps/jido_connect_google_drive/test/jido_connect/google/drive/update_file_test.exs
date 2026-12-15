defmodule Jido.Connect.Google.Drive.UpdateFileTest do
  use ExUnit.Case, async: false

  alias Jido.Connect
  alias Jido.Connect.Error.{ProviderError, ValidationError}
  alias Jido.Connect.Google.Drive

  @scope "https://www.googleapis.com/auth/drive.file"
  @folder_mime_type "application/vnd.google-apps.folder"

  setup {Req.Test, :verify_on_exit!}

  setup do
    previous_options = Application.fetch_env(:jido_connect_google, :google_req_options)

    Application.put_env(:jido_connect_google, :google_req_options,
      plug: {Req.Test, __MODULE__},
      retry: false
    )

    on_exit(fn ->
      case previous_options do
        {:ok, options} -> Application.put_env(:jido_connect_google, :google_req_options, options)
        :error -> Application.delete_env(:jido_connect_google, :google_req_options)
      end
    end)
  end

  test "keeps explicit add and remove parent updates available" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "PATCH"
      assert conn.query_params["addParents"] == "one,two"
      assert conn.query_params["removeParents"] == "previous"
      assert conn.query_params["supportsAllDrives"] == "false"
      Req.Test.json(conn, file_payload("source", "Budget", ["one", "two"]))
    end)

    assert {:ok, %{file: %{parents: ["one", "two"]}}} =
             update_file(%{file_id: "source", add_parents: "one,two", remove_parents: "previous"})
  end

  test "replaces all previous parents with one PATCH and leaves the name alone" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "PATCH"
      assert conn.request_path == "/drive/v3/files/source"
      assert conn.query_params["addParents"] == "destination"
      assert conn.query_params["removeParents"] == "original,legacy"
      assert conn.query_params["supportsAllDrives"] == "true"

      assert conn.query_params["fields"] ==
               "id,name,mimeType,parents,size,modifiedTime,webViewLink,permissions"

      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(body) == %{}
      Req.Test.json(conn, file_payload("source", "Budget", ["destination"]))
    end)

    assert {:ok, %{file: %{file_id: "source", name: "Budget", parents: ["destination"]}}} =
             update_file(%{
               "file_id" => "source",
               "source_name" => "Budget",
               "source_kind" => "file",
               "source_parents" => ["original", "legacy"],
               "destination_id" => "destination"
             })
  end

  test "checks folder ancestors before renaming and moving a parentless folder" do
    expect_ancestor("parent", "parent", ["root"])
    expect_ancestor("root", "root", [])

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "PATCH"
      assert conn.query_params["addParents"] == "destination"
      refute Map.has_key?(conn.query_params, "removeParents")
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(body) == %{"name" => "Archive"}
      Req.Test.json(conn, file_payload("source", "Archive", ["destination"]))
    end)

    assert {:ok, %{file: %{file_id: "source", name: "Archive", parents: ["destination"]}}} =
             update_file(
               move_params(%{
                 source_kind: "folder",
                 source_parents: [],
                 destination_parents: ["parent", "root"],
                 name: "Archive"
               })
             )
  end

  test "rejects moving into self, the existing destination, or conflicting parent edits" do
    assert {:error, %ValidationError{reason: :cannot_move_into_self}} =
             update_file(move_params(%{destination_id: "source"}))

    assert {:error, %ValidationError{reason: :already_in_destination}} =
             update_file(move_params(%{destination_id: "original"}))

    assert {:error, %ValidationError{reason: :unsupported_move_changes}} =
             update_file(move_params(%{remove_parents: "other"}))
  end

  test "rejects a folder move when ancestry leads back to the source" do
    expect_ancestor("parent", "parent", ["source"])

    assert {:error, %ValidationError{reason: :cannot_move_into_self}} =
             update_file(move_params(%{source_kind: "folder", destination_parents: ["parent"]}))
  end

  test "rejects missing or mismatched folder ancestry" do
    assert {:error, %ValidationError{reason: :invalid_move_record}} =
             update_file(move_params(%{source_kind: "folder"}))

    expect_ancestor("parent", "different", [])

    assert {:error, %ValidationError{reason: :stale_destination}} =
             update_file(move_params(%{source_kind: "folder", destination_parents: ["parent"]}))
  end

  test "stops validating after 32 distinct ancestors" do
    for index <- 1..32 do
      expect_ancestor("ancestor-#{index}", "ancestor-#{index}", ["ancestor-#{index + 1}"])
    end

    assert {:error, %ValidationError{reason: :destination_ancestry_limit}} =
             update_file(
               move_params(%{source_kind: "folder", destination_parents: ["ancestor-1"]})
             )
  end

  test "identifies ancestry failures as reads and leaves PATCH errors intact" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "GET"

      conn
      |> Plug.Conn.put_status(504)
      |> Req.Test.json(%{"error" => %{"message" => "upstream timeout"}})
    end)

    assert {:error,
            %ProviderError{
              reason: :ancestry_lookup_failed,
              status: 504,
              details: %{message: "upstream timeout"}
            }} =
             update_file(move_params(%{source_kind: "folder", destination_parents: ["parent"]}))

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "PATCH"

      conn
      |> Plug.Conn.put_status(504)
      |> Req.Test.json(%{"error" => %{"message" => "upstream timeout"}})
    end)

    assert {:error, %ProviderError{reason: :http_error, status: 504}} =
             update_file(move_params())
  end

  test "requires the response to confirm identity, name, and only the destination parent" do
    for payload <- [
          file_payload("different", "Budget", ["destination"]),
          file_payload("source", "Different", ["destination"]),
          file_payload("source", "Budget", ["original"]),
          file_payload("source", "Budget", ["destination", "original"]),
          %{"id" => "source", "parents" => ["destination"]}
        ] do
      Req.Test.expect(__MODULE__, fn conn ->
        assert conn.method == "PATCH"
        Req.Test.json(conn, payload)
      end)

      assert {:error, %ProviderError{reason: :move_not_confirmed}} =
               update_file(move_params())
    end
  end

  defp expect_ancestor(requested_id, returned_id, parents) do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/drive/v3/files/#{requested_id}"
      assert conn.query_params["fields"] == "id,name,mimeType,parents"
      assert conn.query_params["supportsAllDrives"] == "true"

      Req.Test.json(conn, %{
        "id" => returned_id,
        "name" => "Folder #{returned_id}",
        "parents" => parents,
        "mimeType" => @folder_mime_type
      })
    end)
  end

  defp file_payload(file_id, name, parents) do
    %{"id" => file_id, "name" => name, "parents" => parents}
  end

  defp move_params(overrides \\ %{}) do
    Map.merge(
      %{
        file_id: "source",
        source_kind: "file",
        source_name: "Budget",
        source_parents: ["original"],
        destination_id: "destination"
      },
      overrides
    )
  end

  defp update_file(input) do
    Connect.invoke(Drive.integration(), "google.drive.file.update", input,
      context: %{
        tenant_id: "tenant",
        actor: %{id: "user", type: :user},
        connection: %{
          id: "connection",
          provider: :google,
          profile: :user,
          tenant_id: "tenant",
          owner_type: :app_user,
          owner_id: "user",
          status: :connected,
          scopes: [@scope]
        }
      },
      credential_lease: %{
        connection_id: "connection",
        provider: :google,
        profile: :user,
        expires_at: DateTime.add(DateTime.utc_now(), 300, :second),
        fields: %{access_token: "token"},
        scopes: [@scope]
      }
    )
  end
end
