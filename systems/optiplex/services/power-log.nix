# Baseline for the idle-power experiments (ASPM, GPU runtime suspend, HDD
# spindown): one journal line every 5 minutes with the average draw over that
# window. Read it with `journalctl -u power-log -o short-iso`.
#
# Covers only what the box can measure itself: the Arc's own energy counter
# and the CPU's RAPL package and DRAM domains. There is no whole-machine
# sensor (no RAPL psys), so the HDD, chipset, fans and PSU losses need a
# metering plug.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  gpu = "/sys/bus/pci/devices/0000:04:00.0";
  rapl = "/sys/class/powercap/intel-rapl:0";
  hdd = "/dev/disk/by-id/ata-Hitachi_HUS724040ALE641_PAH6593S";

  powerLog = pkgs.writeShellApplication {
    name = "power-log";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.hdparm
      config.systemd.package
    ];
    text = ''
      interval=''${1:-300}
      hwmon=$(echo ${gpu}/hwmon/hwmon*)
      max=$(<${rapl}/max_energy_range_uj)
      disk=$(basename "$(readlink -f ${hdd})")

      sample() {
        local c2 c3 deep reads writes
        # Package C-state residency in microseconds; everything past C3 is
        # summed, since this board has never reached any of it.
        read -r c2 c3 deep < <(awk '
          $2 == "C2" { a = $4; next }
          $2 == "C3" { b = $4; next }
          { c += $4 }
          END { print a, b, c }' /sys/kernel/debug/pmc_core/package_cstate_show)
        # The media disk is nofail, so it may be absent.
        read -r reads _ _ _ writes _ <"/sys/block/$disk/stat" || reads=0 writes=0
        # shortcut: reading the Arc's hwmon wakes it for its 10 s autosuspend
        # delay, so with runtime suspend on this logger keeps the card awake
        # ~3% of the time; lengthen the interval if that starts to matter.
        # runtime_suspended_time is read first for the same reason.
        cur=(
          "''${EPOCHREALTIME/[.,]/}"
          "$(<${rapl}/energy_uj)"
          "$(<${rapl}:2/energy_uj)"
          "$(<${gpu}/power/runtime_suspended_time)"
          "$(<"$hwmon/energy1_input")"
          "$c2" "$c3" "$deep" "$((reads + writes))"
        )
      }

      # RAPL counters wrap at max_energy_range_uj (about 3 days at 1 W).
      rapl_mw() {
        local d=$((cur[$1] - prev[$1]))
        echo $(((d < 0 ? d + max : d) * 1000 / dt))
      }

      pct() {
        echo $(((cur[$1] - prev[$1]) * 100 / dt))
      }

      sample
      while sleep "$interval"; do
        prev=("''${cur[@]}")
        sample
        dt=$((cur[0] - prev[0]))
        echo "gpu_mW=$(((cur[4] - prev[4]) * 1000 / dt))" \
          "gpu_C=$(($(<"$hwmon/temp1_input") / 1000))" \
          "gpu_asleep=$(((cur[3] - prev[3]) * 100000 / dt))%" \
          "pkg_mW=$(rapl_mw 1) dram_mW=$(rapl_mw 2)" \
          "pc2=$(pct 5)% pc3=$(pct 6)% pc_deep=$(pct 7)%" \
          "hdd=$(hdparm -C ${hdd} | awk '/drive state/ { print $NF }' || true)" \
          "hdd_io=$((cur[8] - prev[8]))" \
          "tv=$(systemctl is-active greetd.service || true)" \
          "load=$(cut -d' ' -f1 /proc/loadavg)"
      done
    '';
  };
in
{
  systemd.services.power-log = {
    description = "Log average GPU and CPU power draw";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = lib.getExe powerLog;
      Restart = "on-failure";
    };
  };
}
