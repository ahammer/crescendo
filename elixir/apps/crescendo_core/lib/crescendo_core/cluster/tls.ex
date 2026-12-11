defmodule CrescendoCore.Cluster.TLS do
  @moduledoc """
  Self-signed mTLS PKI management for Home LAN Master<->Worker security.

  - Provisions a Cluster CA (`ca.pem`, `ca.key`), Linux Master server cert (`master.pem`, `master.key`)
    with SANs (IP + DNS), and per-node client certs (`<node_id>.pem`, `<node_id>.key`) whose CN
    cryptographically binds the worker's `node_id`.
  - Provides Erlang `:ssl` server/client transport options and CN extraction from verified peer certs.
  """

  alias CrescendoCore.Runtime.ProcessControl

  @doc "Initializes a new self-signed Cluster CA inside `pki_dir`."
  @spec init_ca(Path.t(), keyword()) :: {:ok, %{ca_cert: Path.t(), ca_key: Path.t()}} | {:error, term()}
  def init_ca(pki_dir, opts \\ []) when is_binary(pki_dir) do
    dir = Path.expand(pki_dir)
    days = Keyword.get(opts, :days, 3650)
    ca_key = Path.join(dir, "ca.key")
    ca_cert = Path.join(dir, "ca.pem")

    with :ok <- File.mkdir_p(dir),
         {:ok, _} <-
           openssl([
             "req",
             "-x509",
             "-newkey",
             "ec",
             "-pkeyopt",
             "ec_paramgen_curve:prime256v1",
             "-nodes",
             "-keyout",
             ca_key,
             "-out",
             ca_cert,
             "-days",
             Integer.to_string(days),
             "-subj",
             "/CN=Crescendo-Cluster-CA/O=Crescendo"
           ]) do
      _ = File.chmod(ca_key, 0o600)
      {:ok, %{ca_cert: ca_cert, ca_key: ca_key}}
    end
  end

  @doc "Issues a server certificate signed by the Cluster CA with DNS/IP Subject Alternative Names."
  @spec issue_server_cert(Path.t(), String.t(), keyword()) :: {:ok, %{cert: Path.t(), key: Path.t()}} | {:error, term()}
  def issue_server_cert(pki_dir, common_name \\ "crescendo-master", opts \\ []) do
    dir = Path.expand(pki_dir)
    sans = Keyword.get(opts, :sans, ["DNS:localhost", "IP:127.0.0.1"])
    days = Keyword.get(opts, :days, 825)
    key = Path.join(dir, "master.key")
    csr = Path.join(dir, "master.csr")
    cert = Path.join(dir, "master.pem")
    ext = Path.join(dir, "master.ext")

    ext_body = """
    basicConstraints=CA:FALSE
    keyUsage=digitalSignature,keyEncipherment
    extendedKeyUsage=serverAuth
    subjectAltName=#{Enum.join(sans, ",")}
    """

    with :ok <- File.write(ext, ext_body),
         {:ok, _} <-
           openssl([
             "req",
             "-new",
             "-newkey",
             "ec",
             "-pkeyopt",
             "ec_paramgen_curve:prime256v1",
             "-nodes",
             "-keyout",
             key,
             "-out",
             csr,
             "-subj",
             "/CN=#{common_name}/O=Crescendo"
           ]),
         {:ok, _} <-
           openssl([
             "x509",
             "-req",
             "-in",
             csr,
             "-CA",
             Path.join(dir, "ca.pem"),
             "-CAkey",
             Path.join(dir, "ca.key"),
             "-CAcreateserial",
             "-out",
             cert,
             "-days",
             Integer.to_string(days),
             "-extfile",
             ext
           ]) do
      _ = File.rm(csr)
      _ = File.rm(ext)
      _ = File.chmod(key, 0o600)
      {:ok, %{cert: cert, key: key}}
    end
  end

  @doc "Issues a client certificate for `node_id` (sets CN=`node_id`) signed by the Cluster CA."
  @spec issue_client_cert(Path.t(), String.t(), keyword()) ::
          {:ok, %{cert: Path.t(), key: Path.t(), node_id: String.t()}} | {:error, term()}
  def issue_client_cert(pki_dir, node_id, opts \\ []) when is_binary(pki_dir) and is_binary(node_id) do
    dir = Path.expand(pki_dir)
    nodes_dir = Path.join(dir, "nodes")
    days = Keyword.get(opts, :days, 825)
    key = Path.join(nodes_dir, "#{node_id}.key")
    csr = Path.join(nodes_dir, "#{node_id}.csr")
    cert = Path.join(nodes_dir, "#{node_id}.pem")
    ext = Path.join(nodes_dir, "#{node_id}.ext")

    ext_body = """
    basicConstraints=CA:FALSE
    keyUsage=digitalSignature
    extendedKeyUsage=clientAuth
    """

    with :ok <- validate_node_id(node_id),
         :ok <- File.mkdir_p(nodes_dir),
         :ok <- File.write(ext, ext_body),
         {:ok, _} <-
           openssl([
             "req",
             "-new",
             "-newkey",
             "ec",
             "-pkeyopt",
             "ec_paramgen_curve:prime256v1",
             "-nodes",
             "-keyout",
             key,
             "-out",
             csr,
             "-subj",
             "/CN=#{node_id}/O=Crescendo"
           ]),
         {:ok, _} <-
           openssl([
             "x509",
             "-req",
             "-in",
             csr,
             "-CA",
             Path.join(dir, "ca.pem"),
             "-CAkey",
             Path.join(dir, "ca.key"),
             "-CAcreateserial",
             "-out",
             cert,
             "-days",
             Integer.to_string(days),
             "-extfile",
             ext
           ]) do
      _ = File.rm(csr)
      _ = File.rm(ext)
      _ = File.chmod(key, 0o600)
      {:ok, %{cert: cert, key: key, node_id: node_id}}
    end
  end

  @doc "Creates a ready-to-copy directory bundle (`ca.pem`, `node.pem`, `node.key`, `worker.yml`) for a remote worker node."
  @spec create_worker_bundle(Path.t(), String.t(), String.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def create_worker_bundle(pki_dir, node_id, master_url, opts \\ []) do
    out_dir = Keyword.get(opts, :output_dir, Path.join([Path.expand(pki_dir), "bundles", node_id]))
    os = Keyword.get(opts, :os, "macos")
    slots = Keyword.get(opts, :slots, 2)
    priority = Keyword.get(opts, :priority, 50)
    capabilities = Keyword.get(opts, :capabilities, [os])

    with {:ok, %{cert: cert, key: key}} <- issue_client_cert(pki_dir, node_id, opts),
         :ok <- File.mkdir_p(out_dir),
         :ok <- File.cp(Path.join(Path.expand(pki_dir), "ca.pem"), Path.join(out_dir, "ca.pem")),
         :ok <- File.cp(cert, Path.join(out_dir, "node.pem")),
         :ok <- File.cp(key, Path.join(out_dir, "node.key")) do
      _ = File.chmod(Path.join(out_dir, "node.key"), 0o600)

      workspace_root = if os == "windows", do: "C:/crescendo/workspaces", else: "~/crescendo-workspaces"

      yaml = """
      node_id: #{node_id}
      master_url: #{master_url}
      tls:
        cacertfile: ca.pem
        certfile: node.pem
        keyfile: node.key
      workspace_root: #{workspace_root}
      slots: #{slots}
      priority: #{priority}
      capabilities: [#{Enum.join(capabilities, ", ")}]
      providers:
        agy: {enabled: true, command: agy}
        claude: {enabled: true, command: claude}
        codex: {enabled: true, command: codex}
      """

      with :ok <- File.write(Path.join(out_dir, "worker.yml"), yaml) do
        {:ok, out_dir}
      end
    end
  end

  @doc "Returns Erlang/Bandit TLS server options enforcing mTLS client certificate verification."
  @spec server_ssl_opts(%{cacertfile: Path.t(), certfile: Path.t(), keyfile: Path.t()}) :: keyword()
  def server_ssl_opts(%{cacertfile: ca, certfile: cert, keyfile: key}) do
    [
      cacertfile: to_charlist(Path.expand(ca)),
      certfile: to_charlist(Path.expand(cert)),
      keyfile: to_charlist(Path.expand(key)),
      verify: :verify_peer,
      fail_if_no_peer_cert: true,
      versions: [:"tlsv1.3", :"tlsv1.2"]
    ]
  end

  @doc "Returns Erlang/Mint TLS client options for mTLS connection to Linux Master."
  @spec client_ssl_opts(%{cacertfile: Path.t(), certfile: Path.t(), keyfile: Path.t()}, keyword()) :: keyword()
  def client_ssl_opts(%{cacertfile: ca, certfile: cert, keyfile: key}, opts \\ []) do
    verify_hostname = Keyword.get(opts, :verify_hostname, true)

    base = [
      cacertfile: to_charlist(Path.expand(ca)),
      certfile: to_charlist(Path.expand(cert)),
      keyfile: to_charlist(Path.expand(key)),
      verify: :verify_peer,
      versions: [:"tlsv1.3", :"tlsv1.2"]
    ]

    if verify_hostname do
      base
    else
      Keyword.put(base, :customize_hostname_check, match_fun: fn _, _ -> true end)
    end
  end

  @doc "Extracts the Common Name (`CN`) from a DER-encoded X.509 certificate."
  @spec extract_cn_from_der(binary()) :: {:ok, String.t()} | {:error, term()}
  def extract_cn_from_der(der) when is_binary(der) do
    cert = :public_key.pkix_decode_cert(der, :otp)
    {:OTPCertificate, tbs, _sig_alg, _sig} = cert
    {:OTPTBSCertificate, _v, _sn, _sig, _issuer, _val, {:rdnSequence, rdns}, _spki, _iu, _su, _ext} = tbs

    cn =
      rdns
      |> List.flatten()
      |> Enum.find_value(fn
        {:AttributeTypeAndValue, {2, 5, 4, 3}, {:utf8String, val}} -> to_string(val)
        {:AttributeTypeAndValue, {2, 5, 4, 3}, {:printableString, val}} -> to_string(val)
        {:AttributeTypeAndValue, {2, 5, 4, 3}, val} when is_binary(val) or is_list(val) -> to_string(val)
        _ -> nil
      end)

    case cn do
      str when is_binary(str) and str != "" -> {:ok, str}
      _ -> {:error, :cn_not_found}
    end
  rescue
    e -> {:error, {:cert_decode_failed, Exception.message(e)}}
  end

  @doc "Validates a node identifier (`a-z0-9-_`)."
  @spec validate_node_id(String.t()) :: :ok | {:error, term()}
  def validate_node_id(node_id) when is_binary(node_id) do
    if Regex.match?(~r/^[a-z0-9][a-z0-9._-]{0,62}$/, node_id), do: :ok, else: {:error, {:invalid_node_id, node_id}}
  end

  defp openssl(args) do
    case ProcessControl.run("openssl", args, timeout_ms: 30_000) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {out, code}} -> {:error, {:openssl_failed, code, String.slice(out, 0, 500)}}
      {:error, reason} -> {:error, reason}
    end
  end
end
