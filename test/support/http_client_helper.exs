defmodule MingaAntigravity.Test.HTTPClient do
  def rpc(endpoint, id, method, params \\ %{}, timeout \\ 2_000) do
    request =
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})

    case post(endpoint.port, "/mcp", request, endpoint.token, timeout) do
      {200, _headers, body} -> JSON.decode!(body)
      other -> other
    end
  end

  def tool(endpoint, id, name, args, timeout \\ 2_000) do
    rpc(endpoint, id, "tools/call", %{"name" => name, "arguments" => args}, timeout)
  end

  def post(port, path, body, token, timeout \\ 2_000) do
    with {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false]) do
      try do
        auth_header = if is_binary(token), do: "Authorization: Bearer #{token}\r\n", else: ""

        request =
          "POST #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nContent-Type: application/json\r\n#{auth_header}Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"

        with :ok <- :gen_tcp.send(socket, request),
             {:ok, raw} <- recv_all(socket, <<>>, timeout) do
          [head, resp_body] = String.split(raw, "\r\n\r\n", parts: 2)
          [status_line | header_lines] = String.split(head, "\r\n")
          [_, code_str | _] = String.split(status_line, " ")
          {String.to_integer(code_str), header_lines, resp_body}
        end
      after
        :gen_tcp.close(socket)
      end
    end
  end

  defp recv_all(socket, acc, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, chunk} -> recv_all(socket, acc <> chunk, timeout)
      {:error, :closed} when acc != <<>> -> {:ok, acc}
      {:error, _reason} = error -> error
    end
  end
end
