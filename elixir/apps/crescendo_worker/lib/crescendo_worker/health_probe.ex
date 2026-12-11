defmodule CrescendoWorker.HealthProbe do
  @moduledoc """
  Detects local machine OS, CPU architecture, and installed model CLIs (`agy`, `claude`, `codex`)
  so workers accurately advertise their live capabilities to the Linux Master.
  """

  alias CrescendoCore.Runtime.{ProcessControl, Provider}

  @doc "Probes local OS, arch, hostname, and configured provider CLI availability."
  @spec probe(map()) :: map()
  def probe(providers_cfg \\ %{}) when is_map(providers_cfg) do
    {:ok, hostname} = :inet.gethostname()

    providers =
      for id <- Provider.all_ids(), into: %{} do
        key = Atom.to_string(id)
        cfg = Map.get(providers_cfg, key, %{})
        enabled? = Map.get(cfg, "enabled", true) != false
        cmd = Map.get(cfg, "command", key)
        {:ok, mod} = Provider.module_for(id)

        status =
          if enabled? do
            case mod.health_check(command: cmd) do
              {:ok, info} -> %{"available" => true, "path" => info.path}
              {:error, reason} -> %{"available" => false, "error" => inspect(reason)}
            end
          else
            %{"available" => false, "error" => "disabled"}
          end

        {key, status}
      end

    %{
      "os" => Atom.to_string(ProcessControl.platform()),
      "arch" => ProcessControl.arch(),
      "hostname" => to_string(hostname),
      "providers" => providers,
      "git_available" => ProcessControl.resolve_executable("git") != nil,
      "gh_available" => ProcessControl.resolve_executable("gh") != nil
    }
  end
end
