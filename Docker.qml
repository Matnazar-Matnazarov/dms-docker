import QtQuick
import Quickshell
import Quickshell.Io
import qs.Common
import qs.Services
import qs.Widgets
import qs.Modules.Plugins
import qs.DCommon.Widgets

// Docker widget. State comes from the `dms-docker watch` helper, which prints a JSON
// snapshot on start and after every container event (no polling). CPU/memory are
// sampled only while the panel is open.
PluginComponent {
    id: root

    readonly property string helper: pluginData.helperPath || (Quickshell.env("HOME") + "/.local/bin/dms-docker")
    readonly property string terminal: pluginData.terminal || "ghostty"
    readonly property bool groupByProject: pluginData.groupByProject ?? true
    readonly property bool showStopped: pluginData.showStopped ?? true
    readonly property bool hideWhenIdle: pluginData.hideWhenIdle ?? false

    property bool ok: false
    property string error: ""
    property var containers: []
    property var stats: ({})
    property var busyIds: ({})
    property var expanded: ({})
    property string lastError: ""

    readonly property int runningCount: containers.filter(c => c.state === "running").length
    readonly property int unhealthyCount: containers.filter(c => c.health === "unhealthy").length
    readonly property var visibleContainers: showStopped ? containers : containers.filter(c => c.state === "running" || c.state === "paused")

    // The panel shows one view at a time: compose projects, or standalone containers.
    property string view: ""
    readonly property int projectCount: Object.keys(containers.reduce((m, c) => { if (c.project) m[c.project] = 1; return m; }, {})).length
    readonly property int looseCount: containers.filter(c => !c.project).length
    readonly property string effectiveView: view || (projectCount > 0 ? "projects" : "containers")
    readonly property var shownGroups: groups.filter(g => groupByProject ? (effectiveView === "projects") === (g.project !== "") : true)

    // Groups: compose projects first (by name), then standalone containers.
    readonly property var groups: {
        const byProject = {};
        const loose = [];
        for (const c of visibleContainers) {
            if (groupByProject && c.project) (byProject[c.project] = byProject[c.project] || []).push(c);
            else loose.push(c);
        }
        const order = (a, b) => (b.state === "running") - (a.state === "running") || a.name.localeCompare(b.name);
        const out = Object.keys(byProject).sort().map(p => ({ project: p, items: byProject[p].sort(order) }));
        if (loose.length) out.push({ project: "", items: loose.sort(order) });
        return out;
    }

    function stateColor(c) {
        if (c.health === "unhealthy") return Theme.error;
        if (c.state === "running") return c.health === "starting" ? Theme.warning : Theme.success;
        if (c.state === "paused" || c.state === "restarting") return Theme.warning;
        if (c.state === "dead") return Theme.error;
        return Theme.surfaceVariantText;
    }
    function fmtBytes(b) {
        if (b >= 1073741824) return (b / 1073741824).toFixed(1) + " GB";
        return Math.round(b / 1048576) + " MB";
    }
    function setBusy(id, on) {
        const b = Object.assign({}, busyIds);
        if (on) b[id] = true; else delete b[id];
        busyIds = b;
    }

    function act(verb, ids) {
        ids.forEach(id => setBusy(id, true));
        lastError = "";
        const p = actionComponent.createObject(root, { command: [helper, verb].concat(ids) });
        p.done.connect((code, err) => {
            ids.forEach(id => setBusy(id, false));
            if (code !== 0) lastError = err.trim().split("\n")[0];
            p.destroy();
        });
        p.running = true;
    }
    function inTerminal(args) {
        Quickshell.execDetached([terminal, "-e"].concat(args));
        root.closePopout();
    }
    // Logs: a stopped container's log ends at once, so it opens in `less` (search, scroll);
    // a running one is followed live. Either way the terminal waits instead of vanishing.
    readonly property string logsScript: 'n="$1"; s="$2"; '
        + 'if [ "$s" = running ]; then docker logs -f -t --tail 500 "$n" 2>&1; '
        + 'else docker logs -t --tail 5000 "$n" 2>&1 | less -R +G; fi; '
        + 'rc=$?; printf "\n[%s] exit %s. Press Enter to close." "$n" "$rc"; read _'
    readonly property string shellScript: 'docker exec -it "$1" sh -c "command -v bash >/dev/null && exec bash || exec sh" '
        + '|| { printf "\nCould not open a shell in %s. Press Enter to close." "$1"; read _; }'
    function logs(c) { inTerminal(["sh", "-c", logsScript, "dms-docker-logs", c.name, c.state]); }
    function shell(c) { inTerminal(["sh", "-c", shellScript, "dms-docker-shell", c.name]); }
    function compose(group, verb) {
        const c = group.items[0];
        if (!c?.workdir) return;
        const files = (c.configFiles || "").split(",").filter(f => f).flatMap(f => ["-f", f]);
        const args = ["docker", "compose", "-p", group.project, "--project-directory", c.workdir].concat(files);
        const extra = verb === "up" ? ["up", "-d"] : [verb];
        group.items.forEach(i => setBusy(i.id, true));
        const p = actionComponent.createObject(root, { command: args.concat(extra) });
        p.done.connect((code, err) => {
            group.items.forEach(i => setBusy(i.id, false));
            if (code !== 0) lastError = err.trim().split("\n").pop();
            p.destroy();
        });
        p.running = true;
    }

    property Component actionComponent: Component {
        Process {
            id: proc
            signal done(int code, string err)
            property string err: ""
            property int code: -1
            property int pending: 2
            function step() { if (--pending === 0) done(code, err); }
            stderr: StdioCollector { onStreamFinished: { proc.err = text; proc.step(); } }
            onExited: c => { proc.code = c; proc.step(); }
            property bool launched: false
            onStarted: launched = true
            onRunningChanged: if (!running && !launched) done(127, proc.command[0] + " not found")
        }
    }

    // ── Live snapshot stream ──
    function apply(line) {
        try {
            const d = JSON.parse(line);
            root.ok = d.ok;
            root.error = d.error || "";
            if (d.ok) root.containers = d.containers;
        } catch (e) {}
    }
    // Texts such as "Up 2 minutes" age without any event: read them again when the panel opens.
    Process {
        id: snapshotProc
        command: [root.helper, "snapshot"]
        stdout: StdioCollector { onStreamFinished: root.apply(text.trim()) }
    }

    Process {
        id: watcher
        command: [root.helper, "watch"]
        running: true
        stdout: SplitParser {
            onRead: line => root.apply(line)
        }
        onExited: code => {
            root.ok = false;
            root.error = "Docker helper stopped";
            restartWatcher.restart();
        }
        // A missing program reports no exit, only that it is not running.
        property bool launched: false
        onStarted: launched = true
        onRunningChanged: {
            if (running) return;
            if (!launched) {
                root.ok = false;
                root.error = "dms-docker helper not installed: run install.sh";
                restartWatcher.restart();
            }
            launched = false;
        }
    }
    Timer {
        id: restartWatcher
        interval: 5000
        onTriggered: watcher.running = true
    }

    // ── Stats while the panel is open ──
    property bool popoutOpen: false
    onPopoutOpenChanged: if (popoutOpen) snapshotProc.running = true
    Process {
        id: statsProc
        command: [root.helper, "stats"]
        stdout: StdioCollector {
            onStreamFinished: { try { root.stats = JSON.parse(text); } catch (e) {} }
        }
    }
    Timer {
        interval: 3000
        repeat: true
        triggeredOnStart: true
        running: root.popoutOpen && root.runningCount > 0
        onTriggered: if (!statsProc.running) statsProc.running = true
    }

    popoutWidth: 460
    conditionVisible: !(hideWhenIdle && runningCount === 0)

    component Pill: Row {
        spacing: Theme.spacingXS
        DIcon {
            name: "deployed_code"
            size: Theme.barIconSize(root.barThickness, -4)
            color: !root.ok ? Theme.surfaceVariantText : root.unhealthyCount ? Theme.error : root.runningCount ? Theme.primary : Theme.surfaceVariantText
            anchors.verticalCenter: parent.verticalCenter
        }
        StyledText {
            visible: root.runningCount > 0
            text: root.runningCount
            font.pixelSize: Theme.barTextSize(root.barThickness, root.barConfig?.fontScale)
            font.features: { "tnum": 1 }
            color: Theme.surfaceText
            anchors.verticalCenter: parent.verticalCenter
        }
    }
    horizontalBarPill: Component { Pill {} }
    verticalBarPill: Component { Pill {} }

    component Act: DIconButton {
        size: "s"
        anchors.verticalCenter: parent ? parent.verticalCenter : undefined
    }

    popoutContent: Component {
        PopoutComponent {
            headerText: "Docker"
            detailsText: !root.ok ? root.error : root.runningCount + " running · " + (root.containers.length - root.runningCount) + " stopped"
            showCloseButton: false
            onVisibleChanged: root.popoutOpen = visible

            Column {
                width: parent.width
                spacing: Theme.spacingS

                StyledText {
                    visible: root.lastError !== ""
                    width: parent.width
                    text: root.lastError
                    color: Theme.error
                    font.pixelSize: Theme.fontSizeSmall
                    wrapMode: Text.Wrap
                }
                StyledText {
                    visible: root.ok && root.visibleContainers.length === 0
                    text: "No containers"
                    color: Theme.surfaceVariantText
                    topPadding: Theme.spacingL
                    bottomPadding: Theme.spacingL
                    anchors.horizontalCenter: parent.horizontalCenter
                }

                DButtonGroup {
                    visible: root.groupByProject && root.projectCount > 0 && root.looseCount > 0
                    width: parent.width
                    checkEnabled: false
                    arrowKeysSelect: false
                    model: [
                        { text: "Projects · " + root.projectCount, icon: "stacks" },
                        { text: "Containers · " + root.looseCount, icon: "deployed_code" }
                    ]
                    currentIndex: root.effectiveView === "projects" ? 0 : 1
                    onSelectionChanged: (index, selected) => { if (selected) root.view = index === 0 ? "projects" : "containers"; }
                }

                DFlickable {
                    width: parent.width
                    height: Math.min(contentHeight, 520)
                    contentHeight: groupsCol.implicitHeight
                    clip: true

                    Column {
                        id: groupsCol
                        width: parent.width
                        spacing: Theme.spacingS

                        Repeater {
                            model: root.shownGroups
                            delegate: StyledRect {
                                id: groupCard
                                required property var modelData
                                readonly property bool isProject: modelData.project !== ""
                                readonly property int up: modelData.items.filter(c => c.state === "running").length
                                readonly property bool open: !isProject || (root.expanded[modelData.project] ?? up > 0)
                                width: groupsCol.width
                                height: groupBody.implicitHeight + Theme.spacingS * 2
                                radius: Theme.cornerRadius
                                color: Theme.surfaceContainerHigh

                                Column {
                                    id: groupBody
                                    x: Theme.spacingS; y: Theme.spacingS
                                    width: parent.width - Theme.spacingS * 2
                                    spacing: 2

                                    // Project header
                                    Item {
                                        visible: groupCard.isProject
                                        width: parent.width
                                        height: 36
                                        MouseArea {
                                            anchors.fill: parent
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: {
                                                const e = Object.assign({}, root.expanded);
                                                e[groupCard.modelData.project] = !groupCard.open;
                                                root.expanded = e;
                                            }
                                        }
                                        Row {
                                            anchors.verticalCenter: parent.verticalCenter
                                            x: Theme.spacingXS
                                            spacing: Theme.spacingS
                                            DIcon { name: groupCard.open ? "expand_more" : "chevron_right"; size: 18; color: Theme.surfaceVariantText; anchors.verticalCenter: parent.verticalCenter }
                                            DIcon { name: "stacks"; size: 18; color: groupCard.up ? Theme.primary : Theme.surfaceVariantText; anchors.verticalCenter: parent.verticalCenter }
                                            StyledText { text: groupCard.modelData.project; font.weight: Font.Medium; color: Theme.surfaceText; anchors.verticalCenter: parent.verticalCenter }
                                            StyledText { text: groupCard.up + "/" + groupCard.modelData.items.length; font.pixelSize: Theme.fontSizeSmall; color: Theme.surfaceVariantText; anchors.verticalCenter: parent.verticalCenter }
                                        }
                                        Row {
                                            anchors.right: parent.right
                                            anchors.verticalCenter: parent.verticalCenter
                                            Act { iconName: "play_arrow"; tooltipText: "compose up -d"; visible: groupCard.up < groupCard.modelData.items.length; onClicked: root.compose(groupCard.modelData, "up") }
                                            Act { iconName: "restart_alt"; tooltipText: "compose restart"; visible: groupCard.up > 0; onClicked: root.compose(groupCard.modelData, "restart") }
                                            Act { iconName: "stop"; tooltipText: "compose stop"; visible: groupCard.up > 0; onClicked: root.compose(groupCard.modelData, "stop") }
                                        }
                                    }

                                    // Containers
                                    Repeater {
                                        model: groupCard.open ? groupCard.modelData.items : []
                                        delegate: Item {
                                            id: row
                                            required property var modelData
                                            readonly property var c: modelData
                                            readonly property bool running: c.state === "running"
                                            readonly property bool paused: c.state === "paused"
                                            readonly property var st: root.stats[c.id]
                                            readonly property bool busy: !!root.busyIds[c.id]
                                            width: groupBody.width
                                            height: 50

                                            Rectangle {
                                                id: dot
                                                x: Theme.spacingS + (groupCard.isProject ? 18 : 0)
                                                width: 8; height: 8; radius: 4
                                                anchors.verticalCenter: parent.verticalCenter
                                                color: root.stateColor(row.c)
                                            }
                                            Column {
                                                anchors.left: dot.right
                                                anchors.leftMargin: Theme.spacingS
                                                anchors.right: actions.left
                                                anchors.rightMargin: Theme.spacingXS
                                                anchors.verticalCenter: parent.verticalCenter
                                                spacing: 1
                                                StyledText {
                                                    width: parent.width
                                                    text: groupCard.isProject && row.c.service ? row.c.service : row.c.name
                                                    font.weight: Font.Medium
                                                    color: Theme.surfaceText
                                                    elide: Text.ElideRight
                                                }
                                                StyledText {
                                                    width: parent.width
                                                    text: {
                                                        const parts = [];
                                                        if (row.st) parts.push(row.st.cpu.toFixed(1) + "% · " + root.fmtBytes(row.st.mem));
                                                        else parts.push(row.c.status);
                                                        if (row.c.ports.length) parts.push(row.c.ports.slice(0, 2).join(", "));
                                                        return parts.join("  ·  ");
                                                    }
                                                    font.pixelSize: Theme.fontSizeSmall
                                                    font.features: { "tnum": 1 }
                                                    color: row.c.health === "unhealthy" ? Theme.error : Theme.surfaceVariantText
                                                    elide: Text.ElideRight
                                                }
                                            }
                                            Row {
                                                id: actions
                                                anchors.right: parent.right
                                                anchors.verticalCenter: parent.verticalCenter
                                                opacity: row.busy ? 0.4 : 1
                                                enabled: !row.busy
                                                Act { visible: row.running; iconName: "terminal"; tooltipText: "Shell"; onClicked: root.shell(row.c) }
                                                Act { iconName: "article"; tooltipText: "Logs"; onClicked: root.logs(row.c) }
                                                Act { visible: row.running || row.paused; iconName: row.paused ? "resume" : "pause"; tooltipText: row.paused ? "Resume" : "Pause"; onClicked: root.act(row.paused ? "unpause" : "pause", [row.c.id]) }
                                                Act { visible: row.running; iconName: "restart_alt"; tooltipText: "Restart"; onClicked: root.act("restart", [row.c.id]) }
                                                Act {
                                                    iconName: row.running || row.paused ? "stop" : "play_arrow"
                                                    tooltipText: row.running || row.paused ? "Stop" : "Start"
                                                    onClicked: root.act(row.running || row.paused ? "stop" : "start", [row.c.id])
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
