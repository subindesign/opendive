#!/usr/bin/env python3
"""A stand-in org.kde.StatusNotifierWatcher for the Linux smoke test.

Owns the watcher name on the session bus, records the item that registers,
reads its StatusNotifierItem properties over D-Bus, clicks the icon
(`Activate`), reads the dbusmenu layout and clicks "Quit OpenDive". Every
step is appended to the log file given as argv[1] so the shell can assert on
it; the script exits after the click (or after a 30 s watchdog).
"""

import sys

from gi.repository import Gio, GLib

LOG_PATH = sys.argv[1] if len(sys.argv) > 1 else "/tmp/sni-watcher.log"

WATCHER_XML = """
<node>
  <interface name="org.kde.StatusNotifierWatcher">
    <method name="RegisterStatusNotifierItem">
      <arg type="s" name="service" direction="in"/>
    </method>
    <method name="RegisterStatusNotifierHost">
      <arg type="s" name="service" direction="in"/>
    </method>
    <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
    <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
    <property name="ProtocolVersion" type="i" access="read"/>
  </interface>
</node>
"""


def log(line):
    with open(LOG_PATH, "a", encoding="utf-8") as handle:
        handle.write(line + "\n")


registered = []
loop = GLib.MainLoop()


def stop():
    loop.quit()
    return False


def call(client, service, path, interface, method, args, reply_type):
    return client.call_sync(
        service,
        path,
        interface,
        method,
        args,
        reply_type,
        Gio.DBusCallFlags.NONE,
        5000,
        None,
    )


def checks(service):
    client = Gio.DBusConnection.new_for_address_sync(
        Gio.dbus_address_get_for_bus_sync(Gio.BusType.SESSION, None),
        Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
        | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
        None,
        None,
    )
    props = call(
        client,
        service,
        "/StatusNotifierItem",
        "org.freedesktop.DBus.Properties",
        "GetAll",
        GLib.Variant("(s)", ("org.kde.StatusNotifierItem",)),
        GLib.VariantType.new("(a{sv})"),
    ).unpack()[0]
    log(f"title: {props.get('Title')}")
    log(f"status: {props.get('Status')}")
    log(f"menu: {props.get('Menu')}")
    pixmaps = props.get("IconPixmap") or []
    if pixmaps:
        width, height, data = pixmaps[0]
        opaque = sum(1 for at in range(0, len(data), 4) if data[at] > 0)
        log(f"icon: {width}x{height} {len(data)} bytes {opaque} opaque")
    tooltip = props.get("ToolTip")
    log(f"tooltip: {tooltip[2]} — {tooltip[3]}")
    call(
        client,
        service,
        "/StatusNotifierItem",
        "org.kde.StatusNotifierItem",
        "Activate",
        GLib.Variant("(ii)", (0, 0)),
        None,
    )
    log("activate: sent")
    revision, root = call(
        client,
        service,
        "/MenuBar",
        "com.canonical.dbusmenu",
        "GetLayout",
        GLib.Variant("(iias)", (0, -1, [])),
        GLib.VariantType.new("(u(ia{sv}av))"),
    ).unpack()
    labels = []
    for node in root[2]:
        label = node[1].get("label") or node[1].get("type", "?")
        labels.append(f"{node[0]} {label}")
    log(
        f"layout: rev {revision} root {root[0]} children {len(root[2])} "
        f"[{', '.join(labels)}]"
    )
    call(
        client,
        service,
        "/MenuBar",
        "com.canonical.dbusmenu",
        "Event",
        GLib.Variant("(isvu)", (3, "clicked", GLib.Variant("s", ""), 0)),
        None,
    )
    log("menu quit: sent")
    GLib.timeout_add(500, stop)


def on_call(connection, sender, path, interface, method, params, invocation):
    if method == "RegisterStatusNotifierItem":
        service = params.unpack()[0]
        registered.append(service)
        log(f"registered: {service}")
        invocation.return_value(None)
        GLib.timeout_add(300, lambda: checks(service) or False)
    elif method == "RegisterStatusNotifierHost":
        invocation.return_value(None)
    else:
        invocation.return_error_literal(
            Gio.dbus_error_quark(),
            Gio.DBusError.UNKNOWN_METHOD,
            f"no method {method}",
        )


def on_get_property(connection, sender, path, interface, name):
    if name == "RegisteredStatusNotifierItems":
        return GLib.Variant("as", registered)
    if name == "IsStatusNotifierHostRegistered":
        return GLib.Variant("b", True)
    if name == "ProtocolVersion":
        return GLib.Variant("i", 0)
    return None


def main():
    open(LOG_PATH, "w", encoding="utf-8").close()
    node = Gio.DBusNodeInfo.new_for_xml(WATCHER_XML)
    server = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    server.register_object(
        "/StatusNotifierWatcher", node.interfaces[0], on_call, on_get_property, None
    )

    def on_acquired(connection, name):
        log("ready")

    def on_lost(connection, name):
        log("lost")
        loop.quit()

    Gio.bus_own_name_on_connection(
        server,
        "org.kde.StatusNotifierWatcher",
        Gio.BusNameOwnerFlags.NONE,
        on_acquired,
        on_lost,
    )
    GLib.timeout_add_seconds(30, stop)
    loop.run()


if __name__ == "__main__":
    main()
