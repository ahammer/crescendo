defmodule CrescendoCore.DiskStatsTest do
  use ExUnit.Case, async: true

  alias CrescendoCore.DiskStats

  @png_bytes <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0::512>>
  @jpeg_bytes <<0xFF, 0xD8, 0xFF, 0xE0, 0::512>>
  @webp_bytes <<"RIFF", 100::32, "WEBP", 0::512>>
  @gif_bytes <<"GIF89a", 0::512>>

  setup do
    tmp = Path.join(System.tmp_dir!(), "crescendo_disk_stats_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  test "stat_path/1 returns live disk stats for an existing directory", %{tmp: tmp} do
    assert {:ok, info} = DiskStats.stat_path(tmp)
    assert info.total_bytes > 0
    assert info.free_bytes >= 0
    assert info.used_percent >= 0.0 and info.used_percent <= 100.0
    assert is_binary(info.mount)
  end

  test "parse_df_output/1 parses POSIX df -Pk output accurately" do
    sample = """
    Filesystem     1024-blocks      Used Available Capacity Mounted on
    /dev/nvme0n1p2   900000000 180000000 720000000      20% /
    """

    assert {:ok, info} = DiskStats.parse_df_output(sample)
    assert info.mount == "/"
    assert info.total_bytes == 900_000_000 * 1024
    assert info.used_bytes == 180_000_000 * 1024
    assert info.free_bytes == 720_000_000 * 1024
    assert info.used_percent == 20.0
  end

  test "parse_windows_disk_json/1 parses Windows DriveInfo JSON" do
    json = Jason.encode!(%{"Name" => "C:\\", "TotalSize" => 1_000_000_000, "AvailableFreeSpace" => 250_000_000})
    assert {:ok, info} = DiskStats.parse_windows_disk_json(json)
    assert info.mount == "C:\\"
    assert info.used_bytes == 750_000_000
    assert info.used_percent == 75.0
  end

  test "dir_size_bytes/2 sums regular files without following symlinks", %{tmp: tmp} do
    sub = Path.join(tmp, "sub")
    File.mkdir_p!(sub)
    File.write!(Path.join(tmp, "a.bin"), :binary.copy(<<1>>, 1_000))
    File.write!(Path.join(sub, "b.bin"), :binary.copy(<<2>>, 2_500))

    outside = Path.join(System.tmp_dir!(), "crescendo_symlink_target_#{System.unique_integer([:positive])}")
    File.write!(outside, :binary.copy(<<3>>, 50_000))
    on_exit(fn -> File.rm_rf!(outside) end)
    File.ln_s!(outside, Path.join(tmp, "link.bin"))

    assert DiskStats.dir_size_bytes(tmp) == 3_500
  end

  test "compiled_binary?/2 detects ELF/Mach-O/PE executables above size threshold and ignores images/text", %{tmp: tmp} do
    elf = Path.join(tmp, "head-sandbox")
    File.write!(elf, <<0x7F, "ELF">> <> :binary.copy(<<0>>, 2_000))

    png = Path.join(tmp, "render.png")
    File.write!(png, @png_bytes <> :binary.copy(<<0>>, 2_000))

    log = Path.join(tmp, "probe.log")
    File.write!(log, String.duplicate("ok\n", 1_000))

    assert DiskStats.compiled_binary?(elf, min_bytes: 1_024)
    refute DiskStats.compiled_binary?(elf, min_bytes: 100_000)
    refute DiskStats.compiled_binary?(png, min_bytes: 1_024)
    refute DiskStats.compiled_binary?(log, min_bytes: 1_024)
  end

  test "image_content_type/2 validates extension and magic bytes" do
    assert {:ok, "image/png"} = DiskStats.image_content_type("frame.png", @png_bytes)
    assert {:ok, "image/jpeg"} = DiskStats.image_content_type("shot.jpg", @jpeg_bytes)
    assert {:ok, "image/webp"} = DiskStats.image_content_type("out.webp", @webp_bytes)
    assert {:ok, "image/gif"} = DiskStats.image_content_type("anim.gif", @gif_bytes)
    assert :error = DiskStats.image_content_type("fake.png", "not actually a png")
    assert :error = DiskStats.image_content_type("notes.txt", @png_bytes)
  end
end
