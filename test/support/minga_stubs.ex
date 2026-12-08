defmodule Minga.Extension do
  @moduledoc false

  defmacro __using__(_opts) do
    quote do
      import Minga.Extension, only: [option: 3]
      @behaviour Minga.Extension
    end
  end

  @callback name() :: atom()
  @callback description() :: String.t()
  @callback version() :: String.t()
  @callback init(keyword()) :: {:ok, term()} | {:error, term()}

  defmacro option(_name, _type, _opts), do: :ok
end

defmodule Minga.Extension.Providers do
  @moduledoc false

  @spec register(keyword()) :: {:ok, term()} | {:error, term()}
  def register(attrs) do
    case Process.get(:minga_test_register_fn) do
      nil -> {:ok, %{provider_id: Keyword.get(attrs, :id)}}
      fun -> fun.(attrs)
    end
  end

  @spec report_status(term(), term()) :: :ok
  def report_status(reporter, status) do
    case Process.get(:minga_test_report_fn) do
      nil -> :ok
      fun -> fun.(reporter, status)
    end
  end
end

defmodule Minga.Config.Options do
  @moduledoc false

  @spec get_extension_option(atom(), atom()) :: term()
  def get_extension_option(_ext, _key), do: nil
end

defmodule MingaAgent.ModelSelection do
  @moduledoc false
  @type t :: map()
end

defmodule MingaAgent.Session.Request do
  @moduledoc false
  @type t :: %{request_id: String.t(), messages: [term()]}
end

defmodule MingaAgent.TurnUsage do
  @moduledoc false
  @type t :: %__MODULE__{
          input: non_neg_integer(),
          output: non_neg_integer(),
          cache_read: non_neg_integer(),
          cache_write: non_neg_integer(),
          cost: float()
        }

  defstruct input: 0, output: 0, cache_read: 0, cache_write: 0, cost: 0.0

  @spec new(non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer(), float()) ::
          t()
  def new(input, output, cache_read, cache_write, cost) do
    %__MODULE__{
      input: input,
      output: output,
      cache_read: cache_read,
      cache_write: cache_write,
      cost: cost
    }
  end
end

defmodule MingaAgent.Event do
  @moduledoc false
  @type t :: struct()

  defmodule AgentStart do
    @moduledoc false
    defstruct []
  end

  defmodule AgentEnd do
    @moduledoc false
    defstruct [:usage, :outcome]
  end

  defmodule TextDelta do
    @moduledoc false
    defstruct [:delta]
  end

  defmodule ThinkingDelta do
    @moduledoc false
    defstruct [:delta]
  end

  defmodule ToolStart do
    @moduledoc false
    defstruct [:tool_call_id, :name, :invocation_key, :entry_id, args: %{}]
  end

  defmodule ToolUpdate do
    @moduledoc false
    defstruct [:tool_call_id, :name, partial_result: ""]
  end

  defmodule ToolEnd do
    @moduledoc false
    defstruct [
      :tool_call_id,
      :name,
      :outcome,
      :reason,
      :output,
      :invocation_key,
      result: "",
      is_error: false
    ]
  end

  defmodule ToolApproval do
    @moduledoc false
    defstruct [:tool_call_id, :name, :reply_to, :working_directory, args: %{}]
  end

  defmodule ContextUsage do
    @moduledoc false
    defstruct [
      :estimated_tokens,
      :context_limit,
      :reported_tokens,
      estimation_method: :estimated
    ]
  end

  defmodule Error do
    @moduledoc false
    @type kind :: :provider_error | :auth_failed | :unknown
    defstruct [:message, kind: :unknown, provider: nil, recovery: nil, usage_limit: nil]
  end
end

defmodule MingaAgent.Provider do
  @moduledoc false
  @type opts :: keyword()
  @type provider :: GenServer.server()
  @type session_state :: map()
  @type working_folder :: {:project, String.t()} | {:folder, String.t()} | {:unavailable, term()}
  @callback start_link(opts()) :: GenServer.on_start()
  @callback send_prompt(provider(), MingaAgent.Session.Request.t()) :: :ok | {:error, term()}
  @callback abort(provider(), String.t()) :: :ok
  @callback new_session(provider()) :: :ok | {:error, term()}
  @callback get_state(provider()) :: {:ok, session_state()} | {:error, term()}
  @callback get_commands(provider()) :: {:ok, [map()]} | {:error, term()}
  @callback set_thinking_level(provider(), String.t()) :: :ok | {:error, term()}
  @callback cycle_thinking_level(provider()) :: {:ok, term()} | {:error, term()}
  @callback set_model(provider(), MingaAgent.ModelSelection.t() | String.t()) ::
              :ok | {:error, term()}
  @callback working_folder(provider()) :: working_folder()
end
