// Lightshot-style screenshot: freeze the screen, drag a region, draw on it,
// Ctrl+C or Enter copies to the clipboard and closes. Ctrl+S also saves to
// ~/Pictures/Screenshots. Esc or right click cancels.

import QtQuick
import Quickshell
import Quickshell.Wayland

ShellRoot {
    id: shell

    readonly property string iconFont: "Material Symbols Rounded"
    readonly property var swatches: ["#ff3b30", "#ff9500", "#ffcc00", "#34c759", "#0a84ff", "#bf5af2", "#ffffff", "#000000"]
    readonly property var tools: [
        { id: "pen", icon: "edit", tip: "Pen", key: Qt.Key_P },
        { id: "line", icon: "horizontal_rule", tip: "Line", key: Qt.Key_L },
        { id: "arrow", icon: "north_east", tip: "Arrow", key: Qt.Key_A },
        { id: "rect", icon: "crop_square", tip: "Rectangle", key: Qt.Key_R },
        { id: "ellipse", icon: "circle", tip: "Ellipse", key: Qt.Key_E },
        { id: "marker", icon: "ink_highlighter", tip: "Marker", key: Qt.Key_M },
        { id: "text", icon: "title", tip: "Text", key: Qt.Key_T }
    ]

    // Drawing settings are shared so they carry over between screens.
    property string tool: ""
    property color color: swatches[0]
    property int size: 3

    Variants {
        model: Quickshell.screens

        PanelWindow {
            id: win

            required property var modelData
            screen: modelData

            WlrLayershell.layer: WlrLayer.Overlay
            WlrLayershell.namespace: "screenshot"
            WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
            exclusionMode: ExclusionMode.Ignore
            anchors { top: true; bottom: true; left: true; right: true }
            color: "transparent"

            // Selection in window coordinates; hasSel is false until a drag.
            property bool hasSel: false
            property real selX: 0
            property real selY: 0
            property real selW: 0
            property real selH: 0

            // Finished shapes and the one being drawn.
            property var shapes: []
            property var current: null

            // What the current drag does: "select", "move", "resize", "draw".
            property string mode: ""
            property bool dragging: mode !== ""

            function inSel(x, y) {
                return hasSel && x >= selX && x <= selX + selW && y >= selY && y <= selY + selH;
            }

            // Which selection edges are within grab distance of a point.
            function edgesAt(x, y) {
                if (!hasSel) return null;
                const g = 8;
                if (x < selX - g || x > selX + selW + g || y < selY - g || y > selY + selH + g) return null;
                const e = {
                    l: Math.abs(x - selX) <= g,
                    r: Math.abs(x - (selX + selW)) <= g,
                    t: Math.abs(y - selY) <= g,
                    b: Math.abs(y - (selY + selH)) <= g
                };
                return (e.l || e.r || e.t || e.b) ? e : null;
            }

            function setSel(x1, y1, x2, y2) {
                selX = Math.max(0, Math.min(x1, x2));
                selY = Math.max(0, Math.min(y1, y2));
                selW = Math.min(width, Math.max(x1, x2)) - selX;
                selH = Math.min(height, Math.max(y1, y2)) - selY;
            }

            function textPx(size) {
                return size * 4 + 12;
            }

            // Text being typed lives in textEdit until it is committed as a shape.
            function startText(x, y) {
                commitText();
                textEdit.text = "";
                textEdit.x = x;
                textEdit.y = y - textEdit.height / 2;
                textEdit.visible = true;
                textEdit.forceActiveFocus();
            }

            function commitText() {
                if (!textEdit.visible) return;
                if (textEdit.text.trim() !== "")
                    shapes = shapes.concat([{ type: "text", color: String(shell.color), size: shell.size,
                                              x: textEdit.x, y: textEdit.y, text: textEdit.text }]);
                textEdit.visible = false;
                keys.forceActiveFocus();
                canvas.requestPaint();
            }

            function cancelText() {
                textEdit.visible = false;
                keys.forceActiveFocus();
            }

            function undo() {
                if (shapes.length === 0) return;
                shapes = shapes.slice(0, -1);
                canvas.requestPaint();
            }

            // Render the selection (or the whole screen) with its drawings to a
            // PNG, hand it to wl-copy, optionally keep a copy, then quit.
            function finish(save) {
                commitText();
                if (!hasSel) { selX = 0; selY = 0; selW = width; selH = height; hasSel = true; }
                const dpr = win.modelData.devicePixelRatio || 1;
                crop.grabToImage(result => {
                    const dir = Quickshell.env("HOME") + "/Pictures/Screenshots";
                    const path = save
                        ? dir + "/" + Qt.formatDateTime(new Date(), "yyyy-MM-dd_HH-mm-ss") + ".png"
                        : (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/screenshot-" + Date.now() + ".png";
                    if (save) Quickshell.execDetached(["mkdir", "-p", dir]);
                    if (!result.saveToFile(path)) {
                        console.warn("could not write", path);
                        Qt.quit();
                        return;
                    }
                    // Critical, so it shows through Do Not Disturb. The
                    // notification shows the image itself, so a temporary
                    // file stays around a little while for it to load.
                    Quickshell.execDetached(["sh", "-c",
                        save ? 'wl-copy --type image/png < "$1"; notify-send -a Screenshot -u critical -t 3000 -i "$1" "Screenshot saved" "$(basename "$1") · copied to clipboard"'
                             : 'wl-copy --type image/png < "$1"; notify-send -a Screenshot -u critical -t 3000 -i "$1" "Screenshot copied"; sleep 30; rm -f "$1"',
                        "sh", path]);
                    Qt.quit();
                }, Qt.size(Math.round(selW * dpr), Math.round(selH * dpr)));
            }

            // The frozen screen plus drawings. UI (dimming, toolbars) sits on
            // top of this and never ends up in the copied image.
            Item {
                id: scene
                anchors.fill: parent
                visible: frozen.hasContent

                ScreencopyView {
                    id: frozen
                    anchors.fill: parent
                    captureSource: win.modelData
                    live: false
                }

                Canvas {
                    id: canvas
                    anchors.fill: parent

                    function strokeShape(ctx, s) {
                        ctx.save();
                        ctx.strokeStyle = s.color;
                        ctx.fillStyle = s.color;
                        ctx.lineWidth = s.size;
                        ctx.lineCap = "round";
                        ctx.lineJoin = "round";
                        ctx.beginPath();
                        if (s.type === "pen" || s.type === "marker") {
                            if (s.type === "marker") {
                                ctx.globalAlpha = 0.4;
                                ctx.lineWidth = s.size * 5 + 6;
                                ctx.lineCap = "square";
                            }
                            ctx.moveTo(s.points[0].x, s.points[0].y);
                            for (let i = 1; i < s.points.length; i++) ctx.lineTo(s.points[i].x, s.points[i].y);
                            if (s.points.length === 1) ctx.lineTo(s.points[0].x + 0.1, s.points[0].y);
                            ctx.stroke();
                        } else if (s.type === "line") {
                            ctx.moveTo(s.x1, s.y1);
                            ctx.lineTo(s.x2, s.y2);
                            ctx.stroke();
                        } else if (s.type === "arrow") {
                            const a = Math.atan2(s.y2 - s.y1, s.x2 - s.x1);
                            const len = Math.hypot(s.x2 - s.x1, s.y2 - s.y1);
                            const head = Math.min(len, s.size * 4 + 10);
                            const bx = s.x2 - head * 0.8 * Math.cos(a), by = s.y2 - head * 0.8 * Math.sin(a);
                            ctx.moveTo(s.x1, s.y1);
                            ctx.lineTo(bx, by);
                            ctx.stroke();
                            ctx.beginPath();
                            ctx.moveTo(s.x2, s.y2);
                            ctx.lineTo(s.x2 - head * Math.cos(a - 0.45), s.y2 - head * Math.sin(a - 0.45));
                            ctx.lineTo(s.x2 - head * Math.cos(a + 0.45), s.y2 - head * Math.sin(a + 0.45));
                            ctx.closePath();
                            ctx.fill();
                        } else if (s.type === "rect") {
                            ctx.strokeRect(Math.min(s.x1, s.x2), Math.min(s.y1, s.y2), Math.abs(s.x2 - s.x1), Math.abs(s.y2 - s.y1));
                        } else if (s.type === "text") {
                            ctx.font = "bold " + win.textPx(s.size) + "px sans-serif";
                            ctx.textBaseline = "top";
                            ctx.fillText(s.text, s.x, s.y);
                        } else if (s.type === "ellipse") {
                            ctx.ellipse(Math.min(s.x1, s.x2), Math.min(s.y1, s.y2), Math.abs(s.x2 - s.x1), Math.abs(s.y2 - s.y1));
                            ctx.stroke();
                        }
                        ctx.restore();
                    }

                    onPaint: {
                        const ctx = getContext("2d");
                        ctx.reset();
                        for (const s of win.shapes) strokeShape(ctx, s);
                        if (win.current) strokeShape(ctx, win.current);
                    }
                }
            }

            // The selected part of the scene; this is what gets copied. It sits
            // under the scene, so it is never seen, only grabbed.
            ShaderEffectSource {
                id: crop
                z: -1
                x: win.selX
                y: win.selY
                width: Math.max(1, win.selW)
                height: Math.max(1, win.selH)
                sourceItem: scene
                sourceRect: Qt.rect(win.selX, win.selY, width, height)
            }

            // Dim everything outside the selection.
            Item {
                anchors.fill: parent
                visible: frozen.hasContent

                readonly property color shade: Qt.rgba(0, 0, 0, 0.45)

                Rectangle { color: parent.shade; x: 0; y: 0; width: parent.width; height: win.hasSel ? win.selY : parent.height }
                Rectangle { visible: win.hasSel; color: parent.shade; x: 0; y: win.selY + win.selH; width: parent.width; height: parent.height - y }
                Rectangle { visible: win.hasSel; color: parent.shade; x: 0; y: win.selY; width: win.selX; height: win.selH }
                Rectangle { visible: win.hasSel; color: parent.shade; x: win.selX + win.selW; y: win.selY; width: parent.width - x; height: win.selH }

                Rectangle {
                    visible: win.hasSel
                    x: win.selX - 1
                    y: win.selY - 1
                    width: win.selW + 2
                    height: win.selH + 2
                    color: "transparent"
                    border.color: "#ffffff"
                    border.width: 1
                }

                // Size readout above the selection, like Lightshot.
                Rectangle {
                    visible: win.hasSel
                    x: win.selX
                    y: win.selY >= height + 4 ? win.selY - height - 4 : win.selY + 4
                    width: sizeText.implicitWidth + 12
                    height: sizeText.implicitHeight + 6
                    radius: 4
                    color: Qt.rgba(0, 0, 0, 0.7)

                    Text {
                        id: sizeText
                        anchors.centerIn: parent
                        color: "#ffffff"
                        font.pixelSize: 12
                        text: Math.round(win.selW) + " × " + Math.round(win.selH)
                    }
                }
            }

            MouseArea {
                id: mouse
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: Qt.LeftButton | Qt.RightButton
                cursorShape: Qt.CrossCursor

                property real startX: 0
                property real startY: 0
                property var startSel: null
                property var edges: null

                function updateCursor(x, y) {
                    const e = win.edgesAt(x, y);
                    if (e && shell.tool === "") {
                        if ((e.l && e.t) || (e.r && e.b)) cursorShape = Qt.SizeFDiagCursor;
                        else if ((e.r && e.t) || (e.l && e.b)) cursorShape = Qt.SizeBDiagCursor;
                        else if (e.l || e.r) cursorShape = Qt.SizeHorCursor;
                        else cursorShape = Qt.SizeVerCursor;
                    } else if (win.inSel(x, y) && shell.tool === "") {
                        cursorShape = Qt.SizeAllCursor;
                    } else {
                        cursorShape = Qt.CrossCursor;
                    }
                }

                onPressed: ev => {
                    if (ev.button === Qt.RightButton) { Qt.quit(); return; }
                    startX = ev.x;
                    startY = ev.y;
                    startSel = { x1: win.selX, y1: win.selY, x2: win.selX + win.selW, y2: win.selY + win.selH };
                    edges = shell.tool === "" ? win.edgesAt(ev.x, ev.y) : null;

                    if (shell.tool === "text" && win.inSel(ev.x, ev.y)) {
                        win.startText(ev.x, ev.y);
                        return;
                    }
                    // Anything else first closes an open text box, so it stops
                    // holding the keyboard (Enter / Ctrl+C would go to it).
                    win.commitText();
                    if (shell.tool !== "" && win.inSel(ev.x, ev.y)) {
                        win.mode = "draw";
                        win.current = (shell.tool === "pen" || shell.tool === "marker")
                            ? { type: shell.tool, color: String(shell.color), size: shell.size, points: [{ x: ev.x, y: ev.y }] }
                            : { type: shell.tool, color: String(shell.color), size: shell.size, x1: ev.x, y1: ev.y, x2: ev.x, y2: ev.y };
                        canvas.requestPaint();
                    } else if (edges) {
                        win.mode = "resize";
                    } else if (win.inSel(ev.x, ev.y)) {
                        win.mode = "move";
                    } else {
                        // A new selection drops the old drawings with it.
                        win.mode = "select";
                        win.hasSel = true;
                        win.shapes = [];
                        win.setSel(ev.x, ev.y, ev.x, ev.y);
                        canvas.requestPaint();
                    }
                }

                onPositionChanged: ev => {
                    if (win.mode === "") { updateCursor(ev.x, ev.y); return; }
                    const s = startSel;
                    if (win.mode === "select") {
                        win.setSel(startX, startY, ev.x, ev.y);
                    } else if (win.mode === "move") {
                        const dx = Math.max(-s.x1, Math.min(win.width - s.x2, ev.x - startX));
                        const dy = Math.max(-s.y1, Math.min(win.height - s.y2, ev.y - startY));
                        win.setSel(s.x1 + dx, s.y1 + dy, s.x2 + dx, s.y2 + dy);
                    } else if (win.mode === "resize") {
                        win.setSel(edges.l ? ev.x : s.x1, edges.t ? ev.y : s.y1, edges.r ? ev.x : s.x2, edges.b ? ev.y : s.y2);
                    } else if (win.mode === "draw") {
                        const c = win.current;
                        if (c.points) c.points.push({ x: ev.x, y: ev.y });
                        else { c.x2 = ev.x; c.y2 = ev.y; }
                        canvas.requestPaint();
                    }
                }

                onReleased: ev => {
                    if (win.mode === "draw") {
                        win.shapes = win.shapes.concat([win.current]);
                        win.current = null;
                        canvas.requestPaint();
                    } else if (win.mode === "select" && (win.selW < 3 || win.selH < 3)) {
                        win.hasSel = false;
                    }
                    win.mode = "";
                    updateCursor(ev.x, ev.y);
                }

                onWheel: ev => {
                    shell.size = Math.max(1, Math.min(30, shell.size + (ev.angleDelta.y > 0 ? 1 : -1)));
                }
            }

            // Enter or clicking elsewhere keeps the text, Esc drops it.
            TextInput {
                id: textEdit
                visible: false
                color: shell.color
                font.family: "sans-serif"
                font.bold: true
                font.pixelSize: win.textPx(shell.size)
                cursorVisible: visible
                width: Math.max(implicitWidth, 60)

                // Outline so it is clear where the text goes; not copied.
                Rectangle {
                    z: -1
                    anchors.fill: parent
                    anchors.margins: -4
                    radius: 3
                    color: "transparent"
                    border.color: Qt.rgba(1, 1, 1, 0.7)
                    border.width: 1
                }
                Keys.onReturnPressed: win.commitText()
                Keys.onEnterPressed: win.commitText()
                Keys.onEscapePressed: win.cancelText()
                // Copy / save still work while typing; finish() keeps the text.
                Keys.onPressed: ev => {
                    if (!(ev.modifiers & Qt.ControlModifier)) return;
                    if (ev.key === Qt.Key_C) win.finish(false);
                    else if (ev.key === Qt.Key_S) win.finish(true);
                    else return;
                    ev.accepted = true;
                }
            }

            component Button: Rectangle {
                id: btn
                property string icon: ""
                property string tip: ""
                property bool active: false
                // Tooltip to the side (vertical bar) or above (horizontal bar).
                property bool tipBeside: false
                signal clicked

                width: 32
                height: 32
                radius: 6
                color: active ? "#0a84ff" : hover.containsMouse ? "#3a3a3c" : "transparent"

                Text {
                    anchors.centerIn: parent
                    text: btn.icon
                    font.family: shell.iconFont
                    font.pixelSize: 20
                    color: "#ffffff"
                }

                MouseArea {
                    id: hover
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: btn.clicked()
                    onContainsMouseChanged: {
                        if (containsMouse) tooltip.show(btn);
                        else if (tooltip.owner === btn) tooltip.owner = null;
                    }
                }
            }

            function setTool(id) {
                commitText();
                shell.tool = shell.tool === id ? "" : id;
            }

            // Tools: to the right of the selection, or inside it when there is
            // no room on the right.
            Rectangle {
                id: toolBar
                visible: win.hasSel && !win.dragging
                radius: 8
                color: "#1c1c1e"
                width: toolCol.implicitWidth + 8
                height: toolCol.implicitHeight + 8
                x: win.selX + win.selW + 8 + width <= win.width ? win.selX + win.selW + 8
                    : win.selX - 8 - width >= 0 ? win.selX - 8 - width
                    : win.selX + win.selW - width - 8
                y: Math.max(0, Math.min(win.height - height, win.selY))

                Column {
                    id: toolCol
                    anchors.centerIn: parent
                    spacing: 2

                    Repeater {
                        model: shell.tools
                        Button {
                            required property var modelData
                            icon: modelData.icon
                            tip: modelData.tip + "  " + String.fromCharCode(modelData.key)
                            tipBeside: true
                            active: shell.tool === modelData.id
                            onClicked: win.setTool(modelData.id)
                        }
                    }

                    Rectangle { width: 32; height: 1; color: "#3a3a3c" }

                    Button { icon: "undo"; tip: "Undo  Ctrl+Z"; tipBeside: true; onClicked: win.undo() }
                }
            }

            // Colors and actions: below the selection, or above/inside it.
            Rectangle {
                visible: win.hasSel && !win.dragging
                radius: 8
                color: "#1c1c1e"
                width: actionRow.implicitWidth + 8
                height: actionRow.implicitHeight + 8
                x: Math.max(0, Math.min(win.width - width, win.selX + win.selW - width))
                y: win.selY + win.selH + 8 + height <= win.height ? win.selY + win.selH + 8
                    : win.selY - 8 - height >= 0 ? win.selY - 8 - height
                    : win.selY + win.selH - height - 8

                Row {
                    id: actionRow
                    anchors.centerIn: parent
                    spacing: 2

                    Repeater {
                        model: shell.swatches
                        Item {
                            required property var modelData
                            width: 24
                            height: 32

                            Rectangle {
                                anchors.centerIn: parent
                                width: 16
                                height: 16
                                radius: 8
                                color: parent.modelData
                                border.color: Qt.colorEqual(shell.color, parent.modelData) ? "#ffffff" : "#5a5a5e"
                                border.width: Qt.colorEqual(shell.color, parent.modelData) ? 2 : 1
                            }

                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: shell.color = parent.modelData
                            }
                        }
                    }

                    Rectangle { width: 1; height: 32; color: "#3a3a3c" }

                    Button { icon: "content_copy"; tip: "Copy  Ctrl+C / Enter"; onClicked: win.finish(false) }
                    Button { icon: "save"; tip: "Save and copy  Ctrl+S"; onClicked: win.finish(true) }
                    Button { icon: "close"; tip: "Close  Esc"; onClicked: Qt.quit() }
                }
            }

            Rectangle {
                id: tooltip
                property Item owner: null
                visible: owner !== null && !win.dragging
                width: tipText.implicitWidth + 14
                height: tipText.implicitHeight + 8
                radius: 5
                color: "#000000"
                border.color: "#3a3a3c"

                function show(item) {
                    tipText.text = item.tip;
                    const p = item.mapToItem(null, 0, 0);
                    if (item.tipBeside) {
                        x = p.x + item.width + 8 + width <= win.width ? p.x + item.width + 8 : p.x - 8 - width;
                        y = p.y + (item.height - height) / 2;
                    } else {
                        x = Math.max(0, Math.min(win.width - width, p.x + (item.width - width) / 2));
                        y = p.y - 8 - height >= 0 ? p.y - 8 - height : p.y + item.height + 8;
                    }
                    owner = item;
                }

                Text {
                    id: tipText
                    anchors.centerIn: parent
                    color: "#ffffff"
                    font.pixelSize: 12
                }
            }

            Item {
                id: keys
                anchors.fill: parent
                focus: true
                Keys.onPressed: ev => {
                    const ctrl = ev.modifiers & Qt.ControlModifier;
                    if (ev.key === Qt.Key_Escape) Qt.quit();
                    else if (ev.key === Qt.Key_Return || ev.key === Qt.Key_Enter || (ctrl && ev.key === Qt.Key_C)) win.finish(false);
                    else if (ctrl && ev.key === Qt.Key_S) win.finish(true);
                    else if (ctrl && ev.key === Qt.Key_Z) win.undo();
                    else if (!ev.modifiers && shell.tools.some(t => t.key === ev.key))
                        win.setTool(shell.tools.find(t => t.key === ev.key).id);
                    else return;
                    ev.accepted = true;
                }
            }
        }
    }
}
