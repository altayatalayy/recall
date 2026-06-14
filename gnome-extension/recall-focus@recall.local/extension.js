import Gio from "gi://Gio";

const IFACE = `
<node>
  <interface name="org.recall.Focus">
    <method name="GetFocused">
      <arg type="u" direction="out" name="pid"/>
      <arg type="s" direction="out" name="wm_class"/>
    </method>
  </interface>
</node>`;

export default class RecallFocusExtension {
  enable() {
    if (this._impl) return;

    this._impl = Gio.DBusExportedObject.wrapJSObject(IFACE, this);
    this._impl.export(Gio.DBus.session, "/org/recall/Focus");

    this._ownerId = Gio.bus_own_name(
      Gio.BusType.SESSION,
      "org.recall.Focus",
      Gio.BusNameOwnerFlags.NONE,
      null,
      null,
      null,
    );
  }

  disable() {
    if (this._ownerId) {
      Gio.bus_unown_name(this._ownerId);
      this._ownerId = 0;
    }

    if (this._impl) {
      this._impl.unexport();
      this._impl = null;
    }
  }

  GetFocused() {
    const win = global.display.get_focus_window();
    if (!win) return [0, ""];

    const pid = win.get_pid();

    const wmClass =
      win.get_wm_class?.() ||
      win.get_gtk_application_id?.() ||
      win.get_sandboxed_app_id?.() ||
      "";

    return [pid > 0 ? pid >>> 0 : 0, wmClass];
  }
}
