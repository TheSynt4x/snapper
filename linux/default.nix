# The two commands as Nix packages, e.g. in home-manager:
#   home.packages = import ./path/to/snapper/linux { inherit pkgs; };
{ pkgs }:
[
  (pkgs.writeShellApplication {
    name = "screenshot";
    runtimeInputs = with pkgs; [ quickshell wl-clipboard libnotify ];
    # --no-duplicate: a second Print while it is open does nothing.
    text = ''exec qs --no-duplicate -p ${./shell.qml} "$@"'';
  })

  # A second Ctrl+Print while it runs stops it.
  (pkgs.writeShellApplication {
    name = "screenrecord";
    runtimeInputs = with pkgs; [ quickshell wf-recorder wl-clipboard libnotify ffmpeg-headless xdg-utils ];
    text = ''
      qs ipc -p ${./record.qml} call recorder stop 2>/dev/null && exit 0
      exec qs --no-duplicate -p ${./record.qml}
    '';
  })
]
