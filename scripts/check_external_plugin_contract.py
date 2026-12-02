#!/usr/bin/env python3
"""验证宿主侧 Android 外部插件注册契约。

插件 APK 自身的发现入口、图片回传 provider 和桌面图标检查在插件目录仓
（packages/stevessr_generator）的构建工作流里执行；这里只校验宿主是否
声明了发现插件所需的可见性查询。
"""

from pathlib import Path
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
ANDROID = "{http://schemas.android.com/apk/res/android}"
ACTION = "com.github.lingyan000.fluxdo.action.PLUGIN"

host = ET.parse(ROOT / "android/app/src/main/AndroidManifest.xml").getroot()


def attrs(el, key):
    return el.get(ANDROID + key)


def has_action(filter_element, action):
    return any(attrs(a, "name") == action for a in filter_element.findall("action"))


assert any(
    has_action(query, ACTION) for query in host.findall("./queries/intent")
), "Fluxdo 必须声明插件可见性查询"
print("Android external plugin host contract OK")
