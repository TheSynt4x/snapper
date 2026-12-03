// Region screen recorder: drag a region (or Ctrl+A for the whole screen), a
// 3-2-1 countdown runs, then recording starts. While recording a region, the
// rest of the screen stays dimmed and a pill next to it shows the time and
// stop/delete buttons, all outside the recorded area. Whole-screen recordings
// show nothing, so the video stays clean; Ctrl+Print stops either kind.
// Stopping saves to ~/Videos/Recordings, puts the file on the clipboard and
// shows a notification with a thumbnail and Open / Show in folder.

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland

ShellRoot {
    id: shell

    readonly property string iconFont: "Material Symbols Rounded"

    // Set once recording starts; the window on recScreen shows the controls,
    // the others hide.
    property bool recording: false
    property var recScreen: null
    property bool full: false
    property real rx: 0
    property real ry: 0
    property real rw: 0
    property real rh: 0
    property int seconds: 0
    // Runs before anything is recorded; confirms the start and how to stop.
    property int countdown: 0
    readonly property bool active: recording || countdown > 0
    property bool discard: false
    property string file: ""

    function start(screen, x, y, w, h, wholeScreen) {
        // Even sizes keep the 4:2:0 video happy.
        w = Math.floor(w / 2) * 2;
        h = Math.floor(h / 2) * 2;
        if (w < 2 || h < 2) return;
        recScreen = screen;
        full = wholeScreen;
        rx = Math.round(x); ry = Math.round(y); rw = w; rh = h;

        const dir = Quickshell.env("HOME") + "/Videos/Recordings";
        file = dir + "/" + Qt.formatDateTime(new Date(), "yyyy-MM-dd_HH-mm-ss") + ".webm";
        const where = wholeScreen
            ? ["-o", screen.name]
            : ["-g", (screen.x + rx) + "," + (screen.y + ry) + " " + rw + "x" + rh];
        // Software VP9 at realtime speed: much sharper text than the GPU
        // encoder and still several times faster than needed at 1080p.
        rec.command = ["sh", "-c", 'mkdir -p "$1" && shift && exec wf-recorder "$@"', "sh", dir, "-y"]
            .concat(where)
            .concat(["-c", "libvpx-vp9", "-x", "yuv420p",
                     "-p", "deadline=realtime", "-p", "cpu-used=8", "-p", "crf=24", "-p", "b=0", "-p", "row-mt=1",
                     "-f", file]);
        countdown = 3;
    }

    function begin() {
        rec.running = true;
        recording = true;
    }

    function stop(throwAway) {
        if (!recording) { Qt.quit(); return; }
        discard = throwAway;
        rec.signal(2); // SIGINT lets wf-recorder finish the file.
    }

    Process {
        id: rec
        onExited: {
            if (shell.discard) {
                Quickshell.execDetached(["sh", "-c", 'rm -f "$1"; notify-send -a Recording -u critical -t 3000 "Recording deleted"', "sh", shell.file]);
            } else {
                // DMS keeps Do Not Disturb on for a few seconds after a
                // recording ends; critical notifications get through it.
                // notify-send -A waits for a button; this runs detached, so
                // the overlay can quit right away.
                Quickshell.execDetached(["sh", "-c", `
                    if [ ! -s "$1" ]; then
                        notify-send -a Recording -u critical "Recording failed" "Nothing was written to $1"
                        exit
                    fi
                    wl-copy --type text/uri-list "file://$1"
                    thumb="\${XDG_RUNTIME_DIR:-/tmp}/screenrecord-thumb.png"
                    ffmpeg -v error -y -i "$1" -frames:v 1 -vf scale=320:-2 "$thumb"
                    # Stays up 3s; the buttons keep working from the history
                    # for 10 minutes, after which nothing waits on it any more.
                    action=$(timeout 600 notify-send -a Recording -u critical -t 3000 -i "$thumb" -A open=Open -A folder="Show in folder" \
                        "Recording saved ($2)" "$(basename "$1") · copied, paste to attach")
                    case "$action" in
                        open) xdg-open "$1" ;;
                        folder) nautilus --select "$1" ;;
                    esac`,
                    "sh", shell.file, Math.floor(shell.seconds / 60) + ":" + String(shell.seconds % 60).padStart(2, "0")]);
            }
            Qt.quit();
        }
    }

    Timer {
        running: shell.countdown > 0
        interval: 1000
        repeat: true
        onTriggered: if (--shell.countdown === 0) shell.begin()
    }

    Timer {
        running: shell.recording
        interval: 1000
        repeat: true
        onTriggered: shell.seconds++
    }

    // A second Ctrl+Print runs `qs ipc call recorder stop`.
    IpcHandler {
        target: "recorder"
        function stop(): void { shell.stop(false); }
    }

    Variants {
        model: Quickshell.screens

        PanelWindow {
            id: win

            required property var modelData
            screen: modelData

            readonly property bool mine: shell.recScreen === modelData
            visible: !shell.recording || mine

            WlrLayershell.layer: WlrLayer.Overlay
            WlrLayershell.namespace: "screenrecord"
            WlrLayershell.keyboardFocus: shell.recording ? WlrKeyboardFocus.None : WlrKeyboardFocus.Exclusive
            exclusionMode: ExclusionMode.Ignore
            anchors { top: true; bottom: true; left: true; right: true }
            color: "transparent"

            // While recording only the pill takes clicks; everything else goes
            // through to the windows being recorded.
            mask: shell.recording ? pillRegion : null
            Region { id: pillRegion; item: pill }

            // Selecting.
            property bool selecting: false
            property real sx: 0
            property real sy: 0
            property real ex: 0
            property real ey: 0
            readonly property real selX: Math.min(sx, ex)
            readonly property real selY: Math.min(sy, ey)
            readonly property real selW: Math.abs(ex - sx)
            readonly property real selH: Math.abs(ey - sy)

            // Dim the screen outside the selection while picking, and outside
            // the recorded region while recording (lighter, it stays usable).
            Item {
                anchors.fill: parent
                visible: !shell.recording || !shell.full

                readonly property color shade: Qt.rgba(0, 0, 0, shell.recording ? 0.35 : 0.45)
                readonly property bool has: win.selecting || shell.active
                readonly property real hx: shell.active ? shell.rx : win.selX
                readonly property real hy: shell.active ? shell.ry : win.selY
                readonly property real hw: shell.active ? shell.rw : win.selW
                readonly property real hh: shell.active ? shell.rh : win.selH

                Rectangle { color: parent.shade; x: 0; y: 0; width: parent.width; height: parent.has ? parent.hy : parent.height }
                Rectangle { visible: parent.has; color: parent.shade; x: 0; y: parent.hy + parent.hh; width: parent.width; height: parent.height - y }
                Rectangle { visible: parent.has; color: parent.shade; x: 0; y: parent.hy; width: parent.hx; height: parent.hh }
                Rectangle { visible: parent.has; color: parent.shade; x: parent.hx + parent.hw; y: parent.hy; width: parent.width - x; height: parent.hh }

                Rectangle {
                    // Just outside the region, so it is not recorded.
                    visible: parent.has && !shell.full
                    x: win.selX - 1; y: win.selY - 1
                    width: win.selW + 2; height: win.selH + 2
                    color: "transparent"
                    border.color: "#ffffff"
                    border.width: 1
                }

                Rectangle {
                    anchors.horizontalCenter: parent.horizontalCenter
                    anchors.top: parent.top
                    anchors.topMargin: 48
                    visible: !parent.has && !shell.recording && shell.countdown === 0
                    width: hint.implicitWidth + 24
                    height: hint.implicitHeight + 14
                    radius: 8
                    color: Qt.rgba(0, 0, 0, 0.75)

                    Text {
                        id: hint
                        anchors.centerIn: parent
                        color: "#ffffff"
                        font.pixelSize: 13
                        text: "Drag a region to record  ·  Ctrl+A whole screen  ·  Esc cancel"
                    }
                }
            }

            MouseArea {
                anchors.fill: parent
                enabled: !shell.recording && shell.countdown === 0
                acceptedButtons: Qt.LeftButton | Qt.RightButton
                cursorShape: Qt.CrossCursor

                onPressed: ev => {
                    if (ev.button === Qt.RightButton) { Qt.quit(); return; }
                    win.sx = win.ex = ev.x;
                    win.sy = win.ey = ev.y;
                    win.selecting = true;
                }
                onPositionChanged: ev => { win.ex = ev.x; win.ey = ev.y; }
                onReleased: {
                    win.selecting = false;
                    if (win.selW >= 8 && win.selH >= 8)
                        shell.start(win.modelData, win.selX, win.selY, win.selW, win.selH, false);
                }
            }

            Item {
                anchors.fill: parent
                focus: !shell.recording
                Keys.onPressed: ev => {
                    if (ev.key === Qt.Key_Escape) Qt.quit();
                    else if (ev.key === Qt.Key_A && (ev.modifiers & Qt.ControlModifier))
                        shell.start(win.modelData, 0, 0, win.width, win.height, true);
                    else return;
                    ev.accepted = true;
                }
            }

            // Over the middle of the region; gone before recording starts.
            Rectangle {
                visible: shell.countdown > 0
                x: Math.max(8, Math.min(win.width - width - 8, shell.rx + (shell.rw - width) / 2))
                y: Math.max(8, Math.min(win.height - height - 8, shell.ry + (shell.rh - height) / 2))
                width: countCol.implicitWidth + 48
                height: countCol.implicitHeight + 32
                radius: 16
                color: Qt.rgba(0, 0, 0, 0.75)

                Column {
                    id: countCol
                    anchors.centerIn: parent
                    spacing: 4

                    Text {
                        anchors.horizontalCenter: parent.horizontalCenter
                        color: "#ffffff"
                        font.pixelSize: 80
                        font.bold: true
                        text: shell.countdown
                    }

                    Text {
                        anchors.horizontalCenter: parent.horizontalCenter
                        color: "#ffffff"
                        font.pixelSize: 14
                        text: (shell.full ? "Recording the whole screen" : "Recording this region") + "  ·  Ctrl+Print stops it"
                    }
                }
            }

            component PillButton: Rectangle {
                id: pb
                property string icon: ""
                signal clicked
                width: 28
                height: 28
                radius: 14
                color: pbArea.containsMouse ? "#3a3a3c" : "transparent"

                Text {
                    anchors.centerIn: parent
                    text: pb.icon
                    font.family: shell.iconFont
                    font.pixelSize: 20
                    color: "#ffffff"
                }

                MouseArea {
                    id: pbArea
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: pb.clicked()
                }
            }

            // Time and controls: below the region, else above, else inside.
            Rectangle {
                id: pill
                visible: shell.recording && !shell.full
                radius: height / 2
                color: "#1c1c1e"
                border.color: "#3a3a3c"
                width: pillRow.implicitWidth + 20
                height: 40
                x: Math.max(8, Math.min(win.width - width - 8, shell.rx + shell.rw - width))
                y: shell.ry + shell.rh + 10 + height <= win.height ? shell.ry + shell.rh + 10
                    : shell.ry - 10 - height >= 0 ? shell.ry - 10 - height
                    : shell.ry + shell.rh - height - 12

                Row {
                    id: pillRow
                    anchors.centerIn: parent
                    spacing: 8

                    Rectangle {
                        anchors.verticalCenter: parent.verticalCenter
                        width: 10
                        height: 10
                        radius: 5
                        color: "#ff3b30"
                        SequentialAnimation on opacity {
                            running: shell.recording
                            loops: Animation.Infinite
                            NumberAnimation { to: 0.3; duration: 700 }
                            NumberAnimation { to: 1; duration: 700 }
                        }
                    }

                    Text {
                        anchors.verticalCenter: parent.verticalCenter
                        color: "#ffffff"
                        font.pixelSize: 14
                        font.family: "monospace"
                        text: Math.floor(shell.seconds / 60) + ":" + String(shell.seconds % 60).padStart(2, "0")
                    }

                    PillButton { anchors.verticalCenter: parent.verticalCenter; icon: "stop"; onClicked: shell.stop(false) }
                    PillButton { anchors.verticalCenter: parent.verticalCenter; icon: "delete"; onClicked: shell.stop(true) }
                }
            }
        }
    }
}
