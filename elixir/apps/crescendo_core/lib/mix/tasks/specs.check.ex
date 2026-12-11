defmodule Mix.Tasks.Specs.Check do
  @shortdoc "Ensures every public function across umbrella apps has an @spec"
  use Mix.Task

  alias CrescendoCore.SpecsCheck

  @impl Mix.Task
  def run(args) do
    paths =
      case args do
        [] -> Path.wildcard("apps/*/lib")
        explicit -> explicit
      end

    case SpecsCheck.missing_public_specs(paths) do
      [] ->
        Mix.shell().info("specs.check: ok (#{length(paths)} lib roots checked)")

      findings ->
        Enum.each(findings, fn finding ->
          Mix.shell().error("#{finding.file}:#{finding.line}: missing @spec for #{SpecsCheck.finding_identifier(finding)}")
        end)

        Mix.raise("specs.check failed with #{length(findings)} missing @spec(s)")
    end
  end
end
