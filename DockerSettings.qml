import QtQuick
import qs.Common
import qs.Modules.Plugins
import qs.Widgets

PluginSettings {
    id: root
    pluginId: "dmsDocker"

    ToggleSetting { settingKey: "groupByProject"; label: "Group by compose project"; defaultValue: true }
    ToggleSetting { settingKey: "showStopped"; label: "Show stopped containers"; defaultValue: true }
    ToggleSetting { settingKey: "hideWhenIdle"; label: "Hide from the bar when nothing runs"; defaultValue: false }
    StringSetting { settingKey: "terminal"; label: "Terminal for logs and shell"; placeholder: "ghostty"; defaultValue: "" }
    StringSetting { settingKey: "helperPath"; label: "dms-docker helper path"; placeholder: "~/.local/bin/dms-docker"; defaultValue: "" }
}
